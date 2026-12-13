// The shell's offline parts: the Windows virtual-key to Mac key code mapping
// and the scheduler's clock. hotkeys.mm and scheduler.mm are compiled in as
// they are; what they call in the rest of the application is stood in for
// here. No window is made, no hotkey is registered with the system, and the
// document goes to a temporary folder.
#include "harness.h"
#include "app.h"
#include "keys.h"
#import <Carbon/Carbon.h>
#include <stdlib.h>
#include <time.h>
#include <set>

// ---- scheduler.mm's clock-free core ----------------------------------------
long long ScheduleMinutesOf(int year, int month, int day, int hour, int minute);
long long ScheduleDueAt(const ScheduleEvent& e, const struct tm& now);
long long ScheduleStopAt(const ScheduleEvent& e, const struct tm& now, long long started);
void SchedulerTickAt(const struct tm& now);
std::wstring ScheduleNextTextAt(const ScheduleEvent& e, const struct tm& now);

// ---- stand-ins for the rest of the application -----------------------------
static std::set<int> g_running;
static int g_starts = 0, g_stops = 0, g_tones = 0;
static bool g_failStart = false;

void HotkeyTone(bool) { ++g_tones; }
void ToggleTray() {}
bool SessionRunning(int id) { return g_running.count(id) != 0; }
void StopSession(int id) { if (g_running.erase(id)) ++g_stops; }
bool StartSessionSilently(int id, std::wstring* err)
{
    if (g_failStart) { if (err) *err = L"refused"; return false; }
    g_running.insert(id);
    ++g_starts;
    return true;
}
bool PerformBlockAction(int, int, int) { return false; }
void RefreshSessionWindow(int) {}
bool SaveStore(NSWindow*) { return g_store.Save(); }
void ApplyLiveEditQuiet(int) {}
void RefreshMainList() {}
void RefreshScheduleList() {}

// A local time, with its day of the week worked out.
static struct tm At(int y, int mo, int d, int h, int mi)
{
    struct tm t{};
    t.tm_year = y - 1900;
    t.tm_mon = mo - 1;
    t.tm_mday = d;
    t.tm_hour = h;
    t.tm_min = mi;
    time_t s = timegm(&t);
    struct tm out{};
    gmtime_r(&s, &out);
    return out;
}

static bool LogHas(const wchar_t* text)
{
    for (const LogEntry& e : ErrorLogEntries())
        if (e.text.find(text) != std::wstring::npos) return true;
    return false;
}

static NSEvent* KeyEvent(int macKey, NSEventModifierFlags flags)
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
                       modifierFlags:flags timestamp:0 windowNumber:0 context:nil
                          characters:@"" charactersIgnoringModifiers:@""
                           isARepeat:NO keyCode:(unsigned short)macKey];
}

static void TestKeys()
{
    CHECK(MacKeyCodeForVk('A') == kVK_ANSI_A);
    CHECK(MacKeyCodeForVk('R') == kVK_ANSI_R);
    CHECK(MacKeyCodeForVk('0') == kVK_ANSI_0);
    CHECK(MacKeyCodeForVk(VK_F1) == kVK_F1);
    CHECK(MacKeyCodeForVk(VK_F1 + 11) == kVK_F12);
    CHECK(MacKeyCodeForVk(VK_F1 + 19) == kVK_F20);
    CHECK(MacKeyCodeForVk(VK_F24) == -1);
    CHECK(MacKeyCodeForVk(VK_LEFT) == kVK_LeftArrow);
    CHECK(MacKeyCodeForVk(VK_PRIOR) == kVK_PageUp);
    CHECK(MacKeyCodeForVk(VK_BACK) == kVK_Delete);
    CHECK(MacKeyCodeForVk(VK_DELETE) == kVK_ForwardDelete);
    CHECK(MacKeyCodeForVk(VK_INSERT) == kVK_Help);
    CHECK(MacKeyCodeForVk(VK_NUMPAD0 + 7) == kVK_ANSI_Keypad7);
    CHECK(MacKeyCodeForVk(VK_DIVIDE) == kVK_ANSI_KeypadDivide);
    CHECK(MacKeyCodeForVk(VK_OEM_COMMA) == kVK_ANSI_Comma);
    CHECK(MacKeyCodeForVk(VK_OEM_7) == kVK_ANSI_Quote);
    CHECK(MacKeyCodeForVk(VK_SNAPSHOT) == kVK_F13);
    // Keys a Mac cannot have as a hotkey.
    CHECK(MacKeyCodeForVk(VK_VOLUME_UP) == -1);
    CHECK(MacKeyCodeForVk(VK_MEDIA_PLAY_PAUSE) == -1);
    CHECK(MacKeyCodeForVk(VK_BROWSER_BACK) == -1);
    CHECK(MacKeyCodeForVk(VK_CAPITAL) == -1);
    CHECK(MacKeyCodeForVk(VK_APPS) == -1);
    CHECK(MacKeyCodeForVk(0) == -1);

    // No two keys land on one Mac key, but for the three PC keys that are
    // deliberately the extended keyboard's F13 to F15.
    std::set<int> seen;
    for (int vk = 1; vk < 256; ++vk)
    {
        const int mac = MacKeyCodeForVk(vk);
        if (mac < 0 || vk == VK_SNAPSHOT || vk == VK_SCROLL || vk == VK_PAUSE) continue;
        CHECK(seen.insert(mac).second);
    }

    // Every key read back from an event is a key that maps to that event.
    for (int vk = 1; vk < 256; ++vk)
    {
        const int mac = MacKeyCodeForVk(vk);
        if (mac < 0) continue;
        int mods = -1, back = 0;
        CHECK(HotkeyFromEvent(KeyEvent(mac, 0), &mods, &back));
        CHECK(MacKeyCodeForVk(back) == mac);
        CHECK(mods == 0);
        if (vk != VK_SNAPSHOT && vk != VK_SCROLL && vk != VK_PAUSE) CHECK(back == vk);
    }
    int mods = 0, vk = 0;
    CHECK(HotkeyFromEvent(KeyEvent(kVK_ANSI_R, NSEventModifierFlagCommand |
                                   NSEventModifierFlagOption | NSEventModifierFlagShift),
                          &mods, &vk));
    CHECK(vk == 'R' && mods == (HK_WIN | HK_ALT | HK_SHIFT));
    CHECK(HotkeyFromEvent(KeyEvent(kVK_ANSI_KeypadEnter, NSEventModifierFlagControl),
                          &mods, &vk));
    CHECK(vk == VK_RETURN && mods == HK_CTRL);
    CHECK(!HotkeyFromEvent(KeyEvent(kVK_CapsLock, 0), &mods, &vk));

    // The clash report: two window keys alike, and a media key. Neither is
    // ever handed to the system, so nothing is registered by this.
    g_store.sessions.clear();
    Session a; a.id = 1; a.name = L"Alpha";
    a.hotkey = { true, HK_WIN | HK_SHIFT, 'K', false };
    Session b; b.id = 2; b.name = L"Beta";
    b.hotkey = { true, HK_WIN | HK_SHIFT, 'K', false };
    Session c; c.id = 3; c.name = L"Gamma";
    c.hotkey = { true, HK_CTRL, VK_MEDIA_PLAY_PAUSE, true };
    g_store.sessions = { a, b, c };
    ClearErrorLog();
    RefreshItemHotkeys();
    CHECK(LogHas(L"for running Beta"));
    CHECK(!LogHas(L"for running Alpha"));
    CHECK(LogHas(L"for running Gamma (a media key"));
    // Said once, not on every rebuild.
    const size_t n = ErrorLogEntries().size();
    RefreshItemHotkeys();
    CHECK(ErrorLogEntries().size() == n);
    ClearItemHotkeys();
    g_store.sessions.clear();
}

static void TestClock()
{
    // The same minutes the Windows build's FILETIME arithmetic gives: seconds
    // since 1970 plus the 11644473600 between 1601 and 1970.
    const int dates[][5] = {
        { 1970, 1, 1, 0, 0 }, { 2000, 2, 29, 12, 30 }, { 2026, 12, 31, 23, 59 },
        { 2027, 1, 1, 0, 0 }, { 2100, 3, 1, 6, 7 },
    };
    for (const auto& d : dates)
    {
        struct tm t = At(d[0], d[1], d[2], d[3], d[4]);
        const long long want = ((long long)timegm(&t) + 11644473600LL) / 60;
        CHECK(ScheduleMinutesOf(d[0], d[1], d[2], d[3], d[4]) == want);
    }
    // timegm cannot reach back to 1601, so the start of the epoch directly.
    CHECK(ScheduleMinutesOf(1601, 1, 2, 0, 1) == 24 * 60 + 1);
    CHECK(ScheduleMinutesOf(2023, 2, 29, 9, 0) == 0);
    CHECK(ScheduleMinutesOf(2024, 2, 29, 9, 0) != 0);
    CHECK(ScheduleMinutesOf(2026, 4, 31, 9, 0) == 0);
    CHECK(ScheduleMinutesOf(2026, 13, 1, 9, 0) == 0);
    CHECK(ScheduleMinutesOf(2026, 1, 1, 24, 0) == 0);
    CHECK(ScheduleMinutesOf(1600, 12, 31, 0, 0) == 0);

    const struct tm tue = At(2026, 3, 10, 9, 2);      // a Tuesday
    CHECK(tue.tm_wday == 2);

    ScheduleEvent daily;
    daily.repeat = SR_DAILY;
    daily.hour = 9; daily.minute = 0;
    CHECK(ScheduleDueAt(daily, tue) == ScheduleMinutesOf(2026, 3, 10, 9, 0));

    ScheduleEvent wk = daily;
    wk.repeat = SR_WEEKDAYS;
    wk.weekdays = 1 << 2;
    CHECK(ScheduleDueAt(wk, tue) == ScheduleMinutesOf(2026, 3, 10, 9, 0));
    wk.weekdays = (1 << 1) | (1 << 3);
    CHECK(ScheduleDueAt(wk, tue) == 0);

    ScheduleEvent once;
    once.repeat = SR_ONCE;
    once.year = 2026; once.month = 8; once.day = 24; once.hour = 14; once.minute = 0;
    CHECK(ScheduleDueAt(once, tue) == ScheduleMinutesOf(2026, 8, 24, 14, 0));
    once.day = 32;
    CHECK(ScheduleDueAt(once, tue) == 0);

    // Stops: after a while, at a time later today, and at a time that has
    // already passed, which means tomorrow.
    const long long started = ScheduleMinutesOf(2026, 3, 10, 22, 0);
    const struct tm night = At(2026, 3, 10, 22, 0);
    ScheduleEvent stop = daily;
    stop.stopMode = SS_AFTER; stop.afterMinutes = 90;
    CHECK(ScheduleStopAt(stop, night, started) == started + 90);
    stop.afterMinutes = 0;
    CHECK(ScheduleStopAt(stop, night, started) == started + 1);
    stop.stopMode = SS_AT_TIME; stop.stopHour = 23; stop.stopMinute = 30;
    CHECK(ScheduleStopAt(stop, night, started) == started + 90);
    stop.stopHour = 8; stop.stopMinute = 0;
    CHECK(ScheduleStopAt(stop, night, started) == ScheduleMinutesOf(2026, 3, 11, 8, 0));
    stop.stopHour = 22; stop.stopMinute = 0;
    CHECK(ScheduleStopAt(stop, night, started) == started + 24 * 60);
    stop.stopMode = SS_NONE;
    CHECK(ScheduleStopAt(stop, night, started) == 0);

    // What the Next column says.
    ScheduleEvent ten = daily;
    ten.hour = 10;
    CHECK_EQ_W(ScheduleNextTextAt(ten, At(2026, 3, 10, 9, 0)), L"In 1 hour");
    CHECK_EQ_W(ScheduleNextTextAt(ten, At(2026, 3, 10, 9, 30)), L"In 30 minutes");
    CHECK_EQ_W(ScheduleNextTextAt(ten, At(2026, 3, 10, 9, 59)), L"In 1 minute");
    CHECK_EQ_W(ScheduleNextTextAt(ten, At(2026, 3, 10, 3, 0)), L"In 7 hours");
    CHECK_EQ_W(ScheduleNextTextAt(ten, At(2026, 3, 10, 11, 0)), L"Waiting");
    ten.enabled = false;
    CHECK_EQ_W(ScheduleNextTextAt(ten, At(2026, 3, 10, 9, 0)), L"Disabled");
    ScheduleEvent done = once;
    done.day = 24;
    done.lastFired = ScheduleMinutesOf(2026, 8, 24, 14, 0);
    CHECK_EQ_W(ScheduleNextTextAt(done, At(2026, 8, 24, 15, 0)), L"Done");
}

static void TestTick()
{
    g_store.sessions.clear();
    g_store.events.clear();
    Session s; s.id = 7; s.name = L"Radio";
    g_store.sessions.push_back(s);
    Session t; t.id = 8; t.name = L"Late";
    g_store.sessions.push_back(t);

    // Starts at nine, stops half an hour later.
    ScheduleEvent e;
    e.id = 1; e.sessionId = 7; e.repeat = SR_DAILY; e.hour = 9; e.minute = 0;
    e.stopMode = SS_AFTER; e.afterMinutes = 30;
    g_store.events.push_back(e);

    // Due at eight: an hour overdue by nine, so left alone and logged.
    ScheduleEvent late;
    late.id = 2; late.sessionId = 8; late.repeat = SR_DAILY; late.hour = 8; late.minute = 0;
    g_store.events.push_back(late);

    ClearErrorLog();
    SchedulerTickAt(At(2026, 3, 10, 8, 59));
    CHECK(g_starts == 0);
    SchedulerTickAt(At(2026, 3, 10, 9, 0));
    CHECK(g_starts == 1 && SessionRunning(7) && !SessionRunning(8));
    CHECK(LogHas(L"Late was due to start at 08:00"));
    CHECK(g_store.events[1].lastFired == ScheduleMinutesOf(2026, 3, 10, 8, 0));
    // Once per occurrence, however often it is looked at.
    SchedulerTickAt(At(2026, 3, 10, 9, 1));
    SchedulerTickAt(At(2026, 3, 10, 9, 4));
    CHECK(g_starts == 1);
    SchedulerTickAt(At(2026, 3, 10, 9, 29));
    CHECK(SessionRunning(7));
    SchedulerTickAt(At(2026, 3, 10, 9, 30));
    CHECK(!SessionRunning(7) && g_stops == 1);

    // Within the five minutes' grace it still starts; and a single-use event
    // is gone at once but its stop is still kept.
    g_store.events.clear();
    ScheduleEvent one;
    one.id = 3; one.sessionId = 8; one.repeat = SR_ONCE;
    one.year = 2026; one.month = 3; one.day = 11; one.hour = 7; one.minute = 0;
    one.singleUse = true;
    one.stopMode = SS_AT_TIME; one.stopHour = 7; one.stopMinute = 20;
    g_store.events.push_back(one);
    SchedulerTickAt(At(2026, 3, 11, 7, 4));
    CHECK(SessionRunning(8));
    CHECK(g_store.events.empty());
    SchedulerTickAt(At(2026, 3, 11, 7, 20));
    CHECK(!SessionRunning(8));

    // Forgetting an event drops the stop it was owed.
    ScheduleEvent f = e;
    f.id = 4; f.lastFired = 0;
    g_store.events = { f };
    SchedulerTickAt(At(2026, 3, 12, 9, 0));
    CHECK(SessionRunning(7));
    SchedulerForget(4);
    SchedulerTickAt(At(2026, 3, 12, 9, 45));
    CHECK(SessionRunning(7));
    StopSession(7);

    // A start that fails is logged, and the event still counts as fired.
    g_failStart = true;
    ClearErrorLog();
    SchedulerTickAt(At(2026, 3, 13, 9, 0));
    CHECK(LogHas(L"Radio was due to start now but did not: refused"));
    CHECK(g_store.events[0].lastFired == ScheduleMinutesOf(2026, 3, 13, 9, 0));
    g_failStart = false;

    // A session that has been deleted.
    g_store.events[0].sessionId = 99;
    ClearErrorLog();
    SchedulerTickAt(At(2026, 3, 14, 9, 0));
    CHECK(LogHas(L"the session it names has been deleted"));

    g_store.sessions.clear();
    g_store.events.clear();
}

void RunTests()
{
    // The scheduler saves the document; it goes somewhere disposable.
    char dir[] = "/tmp/fr_test_shell.XXXXXX";
    if (mkdtemp(dir)) setenv("FASTROUTE_CONFIG_DIR", dir, 1);

    @autoreleasepool {
        TestKeys();
        TestClock();
        TestTick();
    }

    std::wstring path = g_store.Path();
    CHECK(path.find(Wide(dir)) == 0);
    remove(Utf8(path).c_str());
    rmdir(dir);
}
