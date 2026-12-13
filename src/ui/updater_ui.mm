#import "app.h"
#import "controls.h"
#include "updater.h"

#include <atomic>
#include <memory>
#include <thread>

// ---------------------------------------------------------------------------
// Asking, telling, and doing it on a timer
//
// The check and the download both block, so both happen on threads of their
// own; everything that puts something on screen, or looks at the document or
// the running sessions, comes back to the main thread to do it. That is the
// macOS shape of what the Windows build did with a worker thread and a
// SendMessage to the main window.
//
// One difference from Windows: there, a download had no progress window,
// because the zip was about a megabyte. A Mac bundle is several times that,
// so an update somebody asked for shows how far it has got, in a window of its
// own that can be cancelled. An update nobody asked for still shows nothing at
// all. The question before it is an alert whose buttons say what they do:
// Download and Install, or Not Now.
// ---------------------------------------------------------------------------

namespace {

// One check at a time. Two overlapping ones would download the same build
// twice and then race to install it.
std::atomic<bool> g_busy{ false };

NSTimer* g_timer = nil;
unsigned long long g_lastCheck = 0;      // GetTickCount64 of the last start

// Which build ApplyUpdate is being asked to put in, for the log when it holds
// off. Main thread only.
std::wstring g_applying;

NSWindow* Owner()
{
    NSWindow* w = MainWindow();
    return (w && w.visible) ? w : nil;
}

std::wstring Describe(const UpdateInfo& info)
{
    std::wstring what = info.version.empty()
        ? std::wstring(L"a newer build")
        : FormatW(L"FastRoute %s", info.version.c_str());
    if (!info.commit.empty() && !info.version.empty())
        what += FormatW(L" (%s)", info.commit.substr(0, 7).c_str());
    return what;
}

// --- the download that is kept ---------------------------------------------
//
// An install that holds off keeps its download, and the next attempt should
// not fetch it again. A note beside the zip says which build it is, so a zip
// left from an older release is never installed in place of a newer one.

std::wstring IdPath() { return UpdateZipPath() + L".id"; }

std::wstring IdFor(const UpdateInfo& info)
{
    return FormatW(L"%s %s %llu", info.commit.c_str(), info.version.c_str(),
                   info.zipBytes);
}

void RememberDownload(const UpdateInfo& info)
{
    FILE* f = WFopen(IdPath(), "wb");
    if (!f) return;
    const std::string s = Utf8(IdFor(info));
    fwrite(s.data(), 1, s.size(), f);
    fclose(f);
}

bool AlreadyDownloaded(const UpdateInfo& info)
{
    if (!UpdateDownloaded()) return false;
    if (info.zipBytes == 0 || FileSize(UpdateZipPath()) != info.zipBytes) return false;
    FILE* f = WFopen(IdPath(), "rb");
    if (!f) return false;
    char buf[512] = {};
    const size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    fclose(f);
    return Wide(std::string(buf, n)) == IdFor(info);
}

// --- installing ------------------------------------------------------------

void Fail(bool silent, const std::wstring& msg)
{
    if (silent) LogError(msg);
    else        ErrorBox((__bridge WindowHandle)Owner(), msg);
}

void Install(const UpdateInfo& info, bool silent)
{
    g_applying = Describe(info);
    ApplyUpdate(!silent);
    g_applying.clear();
}

// --- the progress window ---------------------------------------------------
//
// An ordinary window, not a modal one: the download is on a thread of its own
// and nothing else has to wait for it. g_busy stays set until it is over, so
// a second check cannot start a second download meanwhile. Its one button is
// Cancel (Escape, Command-W and the close box cancel too). The bar is for the
// eye; the line of text under it is for VoiceOver, and changes at most once a
// second so that reading it is not a race against it changing.

struct DownloadState
{
    std::atomic<bool> cancel{ false };
    bool finished = false;               // main thread only
    unsigned long long lastShown = 0;    // GetTickCount64, download thread only
};

std::wstring ProgressText(unsigned long long done, unsigned long long total)
{
    if (total > 0)
        return FormatW(L"%d%% downloaded, %s of %s.",
                       (int)(done * 100 / total), SizeText(done).c_str(),
                       SizeText(total).c_str());
    return FormatW(L"%s downloaded.", SizeText(done).c_str());
}

// Starts the download and returns; it installs when it has finished, and
// lets go of g_busy whichever way it ends.
void DownloadWithProgress(const UpdateInfo& info)
{
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Downloading the Update"];
    [d addNote:NS(FormatW(L"Downloading %s.", Describe(info).c_str()))];

    NSProgressIndicator* bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0, 0, 440, 20)];
    bar.style = NSProgressIndicatorStyleBar;
    bar.indeterminate = (info.zipBytes == 0);
    bar.minValue = 0;
    bar.maxValue = 100;
    bar.doubleValue = 0;
    bar.accessibilityLabel = @"Download progress";
    [bar.widthAnchor constraintGreaterThanOrEqualToConstant:440].active = YES;
    if (bar.indeterminate) [bar startAnimation:nil];
    [d addView:bar];

    NSTextField* line = [d addNote:NS(L"Starting the download.")];
    line.accessibilityLabel = @"Progress";

    auto st = std::make_shared<DownloadState>();
    __weak FRDialog* wd = d;
    NSButton* cancel = [d makeButton:@"Cancel" action:^{ [wd closeLive]; }];
    cancel.keyEquivalent = @"\033";
    [d addRow:@[ cancel ]];
    d.initialFocus = line;

    // However the window goes - Cancel, Escape, the close box - before the
    // download has finished, that is a cancel. The thread notices at its next
    // progress call, and the half-written file is removed by DownloadUpdate on
    // its way out.
    d.onClose = ^{
        if (!st->finished) st->cancel.store(true);
    };
    [d showLive:Owner()];

    const UpdateInfo copy = info;
    std::thread([st, copy, d, bar, line] {
        auto progress = [st, bar, line](unsigned long long done, unsigned long long total) {
            if (st->cancel.load()) return false;
            const unsigned long long now = GetTickCount64();
            if (now - st->lastShown >= 1000 || (total > 0 && done == total))
            {
                st->lastShown = now;
                NSString* text = NS(ProgressText(done, total));
                const double pct = total > 0 ? (double)done * 100.0 / (double)total : 0.0;
                const bool known = total > 0;
                PostToMain(^{
                    if (known)
                    {
                        if (bar.indeterminate)
                        {
                            [bar stopAnimation:nil];
                            bar.indeterminate = NO;
                        }
                        bar.doubleValue = pct;
                    }
                    line.stringValue = text;
                });
            }
            return true;
        };
        std::wstring err;
        const bool ok = DownloadUpdate(copy.zipUrl, progress, &err, copy.zipBytes);
        PostToMain(^{
            st->finished = true;
            const bool cancelled = st->cancel.load();
            [d closeLive];
            if (!cancelled)
            {
                if (!ok)
                    Fail(false, err.empty() ? std::wstring(L"The update could not be "
                                                           L"downloaded.")
                                            : err);
                else
                {
                    RememberDownload(copy);
                    Install(copy, false);
                }
            }
            g_busy.store(false);
        });
    }).detach();
}

// --- one check, start to finish --------------------------------------------

// On the main thread, with the answer.
// `asked` is whether somebody chose Check for Updates; `silent` is whether to
// install without asking first, which is the setting. Two questions: a check
// nobody asked for says nothing unless there is an update, whichever way the
// setting is, and a check somebody asked for always answers.
void Answered(const UpdateInfo& info, bool silent, bool asked)
{
    // A check nobody asked for does not put anything over a dialog that is
    // open, nor quit underneath one: it is tried again on the next tick.
    if (!asked && NSApp.modalWindow)
    {
        g_lastCheck = 0;
        g_busy.store(false);
        return;
    }

    if (!info.error.empty())
    {
        // A failed check is not worth a box when nobody asked: a laptop that
        // was asleep, or a network that is not there yet, is the usual cause.
        if (!asked) LogError(L"Checking for an update failed: " + info.error);
        else        ErrorBox((__bridge WindowHandle)Owner(), info.error);
        g_busy.store(false);
        return;
    }

    if (!info.available)
    {
        if (asked)
            ShowAlert(Owner(), NS(FormatW(L"FastRoute %s is the latest build.",
                                          RunningVersion().c_str())), NO);
        g_busy.store(false);
        return;
    }

    // Silent means get on with it, with nothing on screen. The download is on
    // a thread; installing comes back here. The program restarts itself.
    if (silent)
    {
        if (AlreadyDownloaded(info))
        {
            Install(info, true);
            g_busy.store(false);
            return;
        }
        const UpdateInfo copy = info;
        std::thread([copy] {
            std::wstring err;
            const bool ok = DownloadUpdate(copy.zipUrl, nullptr, &err, copy.zipBytes);
            PostToMain(^{
                if (!ok)
                {
                    LogError(FormatW(L"An update to %s could not be downloaded: %s",
                                     Describe(copy).c_str(),
                                     err.empty() ? L"no reason given." : err.c_str()));
                }
                else
                {
                    RememberDownload(copy);
                    Install(copy, true);
                }
                g_busy.store(false);
            });
        }).detach();
        return;
    }

    const std::wstring ask = FormatW(
        L"%s is available. This copy is %s.\n\n"
        L"Downloading it takes a moment, after which FastRoute quits, "
        L"replaces itself and opens again. Your sessions and settings are "
        L"left alone.\n\nDownload and install it now?",
        Describe(info).c_str(), RunningVersion().c_str());
    const int answer = AskQuestion(Owner(), @"Update available", NS(ask),
                                   @[ @"Download and Install", @"Not Now" ]);
    if (answer == 0)
    {
        if (!AlreadyDownloaded(info))
        {
            DownloadWithProgress(info);     // lets go of g_busy when it is over
            return;
        }
        Install(info, false);
    }
    g_busy.store(false);
}

void Start(bool silent, bool asked)
{
    bool expected = false;
    if (!g_busy.compare_exchange_strong(expected, true))
    {
        // Somebody asked while a check of either kind was already running.
        // Saying nothing would look like the menu item did nothing.
        if (asked)
            ShowAlert(Owner(), @"FastRoute is already checking for an update.", NO);
        return;
    }
    g_lastCheck = GetTickCount64();
    std::thread([silent, asked] {
        const UpdateInfo info = CheckForUpdates();
        PostToMain(^{ Answered(info, silent, asked); });
    }).detach();
}

int IntervalMinutes(int setting)
{
    switch (setting)
    {
    case UC_HOURLY: return 60;
    case UC_DAILY:  return 60 * 24;
    default:        return 0;      // never, or startup only
    }
}

}  // namespace

// ---------------------------------------------------------------------------
// Putting it in place
// ---------------------------------------------------------------------------
bool ApplyUpdate(bool mayAsk)
{
    const std::wstring what = g_applying.empty() ? std::wstring(L"a newer build")
                                                 : g_applying;
    std::wstring err;

    if (!UpdateDownloaded())
    {
        Fail(!mayAsk, L"The downloaded update has gone missing, so nothing has "
                      L"been changed.");
        return false;
    }

    // Whether it can go in at all, before anybody is asked to stop anything
    // for it.
    if (!CanReplaceBundle(&err))
    {
        Fail(!mayAsk, mayAsk ? err
                             : FormatW(L"An update to %s was downloaded but not "
                                       L"installed: %s", what.c_str(), err.c_str()));
        return false;
    }

    // Settled before anything is written, because the script cannot be called
    // back once it has started: it waits for this process to go and then
    // replaces the bundle, whatever was said in between.
    if (mayAsk)
    {
        // Says which sessions are running and offers Update or Later; true
        // at once when nothing is running or the question is switched off.
        if (!ConfirmExitWhileRunning(Owner(), true)) return false;
    }
    else if (g_store.settings.confirmExit && AnySessionRunning())
    {
        // No question allowed, so this is an update installing itself
        // quietly. It holds off while anything is running rather than
        // stopping a recording nobody was told about - unless the setting
        // that protects running sessions is switched off, in which case the
        // user has already said this does not matter to them.
        LogError(FormatW(
            L"An update to %s was downloaded but not installed, because a "
            L"session is running and installing it would stop it. It will be "
            L"installed at the next check once nothing is running, or now from "
            L"FastRoute > Check for Updates.", what.c_str()));
        return false;
    }

    if (!LaunchUpdateScript(&err))
    {
        Fail(!mayAsk, err);
        return false;
    }

    // And now go, so that the bundle can be replaced. The quit has already
    // been agreed to, so applicationShouldTerminate does not ask about the
    // running sessions a second time; it stops them, closing any recording
    // properly, and the script takes over once the process has gone.
    g_quitAgreed = true;
    [NSApp terminate:nil];
    return true;
}

// ---------------------------------------------------------------------------
// The UI's way in
// ---------------------------------------------------------------------------
void ShowCheckForUpdates(bool silent)
{
    // From the menu, somebody asked; `silent` false asks before installing.
    Start(silent, !silent);
}

void CheckForUpdatesOnStartup()
{
    // Startup covers the periodic settings too: somebody who asked for hourly
    // wants one when the program opens as well, not fifty-nine minutes later.
    if (g_store.settings.updateCheck == UC_NEVER) return;
    Start(g_store.settings.updateSilent, false);
}

void StartUpdateChecks()
{
    // A timer that looks once a minute at whether a check is due, rather
    // than one set for the interval itself. The setting can change at any
    // time, and this reads it afresh on every tick - so turning it on, off,
    // or from daily to hourly needs nothing restarted. The interval is
    // counted from the last check of any kind, the startup one included.
    if (g_timer) return;
    if (g_lastCheck == 0) g_lastCheck = GetTickCount64();
    g_timer = [NSTimer timerWithTimeInterval:60.0 repeats:YES block:^(NSTimer*) {
        const int minutes = IntervalMinutes(g_store.settings.updateCheck);
        if (minutes <= 0) return;
        const unsigned long long now = GetTickCount64();
        if (now - g_lastCheck < (unsigned long long)minutes * 60ull * 1000ull) return;
        if (NSApp.modalWindow) return;          // next minute, once it has closed
        Start(g_store.settings.updateSilent, false);
    }];
    g_timer.tolerance = 10.0;
    [[NSRunLoop mainRunLoop] addTimer:g_timer forMode:NSRunLoopCommonModes];
}

void StopUpdateChecks()
{
    [g_timer invalidate];
    g_timer = nil;
}
