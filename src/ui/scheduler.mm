// ---------------------------------------------------------------------------
// The scheduler
//
// Everything here works in whole minutes since 1601 of the local calendar,
// which is what the Windows build's SYSTEMTIME converts to and what makes "is
// this due yet" a comparison rather than a case analysis of dates rolling
// over. The same epoch is kept so that an event's lastFired, which is saved in
// sessions.json, means the same minute on either build.
//
// It is checked a few times a minute rather than on a precise alarm: a router
// starting a second late is nobody's problem, and a timer that has to survive
// sleep, clock changes and the machine being off is a great deal of machinery
// for that second.
//
// An occurrence that has been and gone is not started late. If FastRoute was
// not running at nine in the morning, starting the nine o'clock session when
// it opens at three in the afternoon is not what anybody meant; that goes to
// the error log instead.
//
// The functions taking a `struct tm` are the clock-free core, used by the
// timer with the local time and by tests/test_shell.cpp with made-up ones.
// ---------------------------------------------------------------------------
#include "app.h"
#include <time.h>
#include <vector>

static const long long kGraceMinutes = 5;

// A stop that is owed. Kept apart from the event so a single-use event can be
// deleted the moment it fires and still be stopped afterwards.
struct PendingStop
{
    int eventId = 0;
    int sessionId = 0;
    long long at = 0;
};
static std::vector<PendingStop> g_pending;

static bool IsLeap(int y) { return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0; }

static int DaysInMonth(int y, int m)
{
    static const int kDays[] = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return (m == 2 && IsLeap(y)) ? 29 : kDays[m - 1];
}

// Days from 1601-01-01 to the given date, in the proleptic Gregorian calendar
// Windows uses for FILETIME.
static long long DaysSince1601(int y, int m, int d)
{
    // Howard Hinnant's days_from_civil, shifted to 1601.
    y -= m <= 2;
    const long long era = (y >= 0 ? y : y - 399) / 400;
    const unsigned yoe = (unsigned)(y - era * 400);
    const unsigned doy = (153 * (unsigned)(m + (m > 2 ? -3 : 9)) + 2) / 5 + (unsigned)d - 1;
    const unsigned doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    const long long fromEpoch = era * 146097 + (long long)doe - 719468;   // since 1970
    return fromEpoch + 134774;                                            // 1601 to 1970
}

// The minute a local date and time falls on, or 0 for one that is not a real
// date - which is what SystemTimeToFileTime failing gave the Windows build.
long long ScheduleMinutesOf(int year, int month, int day, int hour, int minute)
{
    if (year < 1601 || year > 30827 || month < 1 || month > 12 || day < 1 ||
        day > DaysInMonth(year, month) || hour < 0 || hour > 23 || minute < 0 ||
        minute > 59)
        return 0;
    return DaysSince1601(year, month, day) * 24 * 60 + hour * 60 + minute;
}

static long long MinutesOf(const struct tm& t)
{
    return ScheduleMinutesOf(t.tm_year + 1900, t.tm_mon + 1, t.tm_mday,
                             t.tm_hour, t.tm_min);
}

static struct tm LocalNow()
{
    time_t now = time(nullptr);
    struct tm t{};
    localtime_r(&now, &t);
    return t;
}

long long ScheduleNowMinutes()
{
    return MinutesOf(LocalNow());
}

// The minute a time of day falls on, on the same day as `like`.
static long long MinuteOnDayOf(const struct tm& like, int hour, int minute)
{
    return ScheduleMinutesOf(like.tm_year + 1900, like.tm_mon + 1, like.tm_mday,
                             hour, minute);
}

long long ScheduleDueAt(const ScheduleEvent& e, const struct tm& now)
{
    if (e.repeat == SR_ONCE)
        return ScheduleMinutesOf(e.year, e.month, e.day, e.hour, e.minute);

    // tm_wday counts from Sunday, as SYSTEMTIME's wDayOfWeek and the
    // document's weekday bits both do.
    if (e.repeat == SR_WEEKDAYS && !(e.weekdays & (1 << now.tm_wday))) return 0;
    return MinuteOnDayOf(now, e.hour, e.minute);
}

// When the session this event started should be stopped, or 0 for never.
long long ScheduleStopAt(const ScheduleEvent& e, const struct tm& now, long long started)
{
    if (e.stopMode == SS_AFTER)
        return started + (e.afterMinutes > 0 ? e.afterMinutes : 1);

    if (e.stopMode == SS_AT_TIME)
    {
        long long at = MinuteOnDayOf(now, e.stopHour, e.stopMinute);
        // A stop time at or before the start means the following day, which is
        // how an overnight run is expressed.
        if (at <= started) at += 24 * 60;
        return at;
    }
    return 0;
}

// ---------------------------------------------------------------------------

void SchedulerTickAt(const struct tm& now)
{
    const long long minute = MinutesOf(now);
    if (minute == 0) return;

    bool changed = false;

    // Stops first: an event that starts a session this same minute should not
    // have last night's stop applied to it.
    for (size_t i = g_pending.size(); i-- > 0; )
    {
        if (minute < g_pending[i].at) continue;
        const int sessionId = g_pending[i].sessionId;
        g_pending.erase(g_pending.begin() + (ptrdiff_t)i);
        if (SessionRunning(sessionId)) StopSession(sessionId);
    }

    for (size_t i = g_store.events.size(); i-- > 0; )
    {
        ScheduleEvent& e = g_store.events[i];
        if (!e.enabled) continue;

        const long long due = ScheduleDueAt(e, now);
        if (due == 0 || minute < due || due <= e.lastFired) continue;

        e.lastFired = due;
        changed = true;

        Session* s = g_store.ById(e.sessionId);
        if (!s)
        {
            LogError(FormatW(L"A scheduled event was due at %02d:%02d but the "
                             L"session it names has been deleted.", e.hour, e.minute));
            continue;
        }

        if (minute - due > kGraceMinutes)
        {
            LogError(FormatW(
                L"%s was due to start at %02d:%02d but FastRoute was not there to "
                L"start it, and %lld minutes is too late to be what you meant. It "
                L"has been left alone.", s->name.c_str(), e.hour, e.minute,
                minute - due));
            continue;
        }

        // Copied out: starting a session refreshes lists that read the events,
        // and erasing a single-use event below would leave `e` dangling.
        const int sessionId = s->id;
        const std::wstring name = s->name;
        std::wstring err;
        if (SessionRunning(sessionId) || StartSessionSilently(sessionId, &err))
        {
            const long long stop = ScheduleStopAt(e, now, minute);
            if (stop)
            {
                PendingStop p;
                p.eventId = e.id;
                p.sessionId = sessionId;
                p.at = stop;
                g_pending.push_back(p);
            }
        }
        else
        {
            LogError(FormatW(L"%s was due to start now but did not: %s",
                             name.c_str(),
                             err.empty() ? L"no reason given." : err.c_str()));
        }

        if (g_store.events[i].singleUse)
            g_store.events.erase(g_store.events.begin() + (ptrdiff_t)i);
    }

    if (changed)
    {
        std::wstring err;
        if (!g_store.Save(&err)) LogError(err);
        RefreshScheduleList();
        RefreshMainList();
    }
}

void SchedulerTick()
{
    SchedulerTickAt(LocalNow());
}

void SchedulerForget(int eventId)
{
    for (size_t i = g_pending.size(); i-- > 0; )
        if (g_pending[i].eventId == eventId)
            g_pending.erase(g_pending.begin() + (ptrdiff_t)i);
}

// A newly written event should not look like it has already missed today's
// occurrence, so it starts out having "fired" at the present minute.
void ScheduleMarkCurrent(ScheduleEvent& e)
{
    e.lastFired = ScheduleNowMinutes();
}

std::wstring ScheduleNextTextAt(const ScheduleEvent& e, const struct tm& now)
{
    if (!e.enabled) return L"Disabled";

    const long long minute = MinutesOf(now);
    const long long due = ScheduleDueAt(e, now);

    if (e.repeat == SR_ONCE && due != 0 && due <= e.lastFired) return L"Done";
    if (due != 0 && minute < due)
    {
        const long long left = due - minute;
        if (left == 1) return L"In 1 minute";
        if (left < 60) return FormatW(L"In %lld minutes", left);
        if (left < 120) return L"In 1 hour";
        if (left < 24 * 60) return FormatW(L"In %lld hours", left / 60);
    }
    return L"Waiting";
}

std::wstring ScheduleNextText(const ScheduleEvent& e)
{
    return ScheduleNextTextAt(e, LocalNow());
}

// ---------------------------------------------------------------------------
// The clock
// ---------------------------------------------------------------------------

@interface FRSchedulerClock : NSObject
@end

@implementation FRSchedulerClock
- (void)tick:(NSTimer*)t
{
    SchedulerTick();
    // The Next column counts down in minutes, so it is redrawn as often as
    // the schedule is looked at.
    RefreshScheduleList();
}
- (void)woke:(NSNotification*)n
{
    // Straight after sleep, rather than up to twenty seconds later: an event
    // due during the sleep is then judged on how late it really is.
    [self tick:nil];
}
@end

void SchedulerStart()
{
    static FRSchedulerClock* clock = nil;
    if (clock) return;
    clock = [FRSchedulerClock new];
    // Three times a minute: the scheduler works in whole minutes, so this is
    // enough to catch every one of them without being a busy loop. In the
    // common modes, so that a menu held open or a modal dialog does not hold
    // a session's start back.
    NSTimer* t = [NSTimer timerWithTimeInterval:20.0 target:clock
                                       selector:@selector(tick:) userInfo:nil
                                        repeats:YES];
    t.tolerance = 2.0;
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    [[NSWorkspace sharedWorkspace].notificationCenter
        addObserver:clock selector:@selector(woke:)
               name:NSWorkspaceDidWakeNotification object:nil];
}
