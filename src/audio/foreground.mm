#include "audio/audio.h"
#include "util.h"

#import <AppKit/AppKit.h>
#include <libproc.h>

#include <mutex>
#include <condition_variable>
#include <chrono>
#include <algorithm>

// ---------------------------------------------------------------------------
// The foreground application
//
// An application block can be pointed at whatever is in front rather than at a
// process by name. That sounds like one look at NSWorkspace's
// frontmostApplication, and it is not, for two reasons.
//
// The first is that by the time a session starts, FastRoute is very often what
// is in front: the user pressed Command-R in the FastRoute window. Sampling then
// gives the wrong answer every time. So the foreground is *tracked* as it
// changes, and what a block asks for is the last application that was in front
// and could actually be captured - which is exactly what someone means when
// they set this up, hide FastRoute, and start the session from a hotkey.
//
// The second is that a good deal of what comes to the front is not an
// application anyone is listening to. The Dock (which is also the application
// switcher), Spotlight, Notification Centre, Control Centre and the login
// window all become the active application, and treating them as the new
// target would mean losing the audio you were listening to every time you
// pressed a key. They are ignored, and the last real application stands.
// ---------------------------------------------------------------------------

namespace {

std::mutex g_lock;
unsigned long g_pid = 0;
std::wstring  g_name;
id g_observer = nil;

// The system's own surfaces, by bundle identifier. These come to the front
// constantly and are never what someone means by "the application I am
// listening to".
bool SystemBundle(const std::wstring& id)
{
    static const wchar_t* kSystem[] = {
        L"com.apple.dock",                       // the Dock, the app switcher, Mission Control
        L"com.apple.Spotlight",
        L"com.apple.loginwindow",
        L"com.apple.notificationcenterui",
        L"com.apple.controlcenter",
        L"com.apple.systemuiserver",             // the menu extras
        L"com.apple.ScreenSaver.Engine",
        L"com.apple.WindowManager",              // Stage Manager
        L"com.apple.SecurityAgent",              // password prompts
        L"com.apple.UserNotificationCenter",
        L"com.apple.coreservices.uiagent",
        L"com.apple.TextInputMenuAgent",
        L"com.apple.TextInputSwitcher",
        L"com.apple.PressAndHold",
        L"com.apple.screencaptureui",
        L"com.apple.VoiceOver",                  // its menus and rotor take the front
        L"com.apple.accessibility.universalAccessAuthWarn",
        L"com.apple.CoreLocationAgent",
        L"net.fastroute.FastRoute",              // and never ourselves
    };
    for (const wchar_t* s : kSystem) if (IEquals(id, s)) return true;
    return false;
}

// Likewise by executable, for the surfaces that turn up without a bundle
// identifier, and so that a renamed or unbundled FastRoute is still itself.
bool SystemProcess(const std::wstring& exe)
{
    static const wchar_t* kSystem[] = {
        L"Dock", L"Spotlight", L"loginwindow", L"NotificationCenter",
        L"ControlCenter", L"SystemUIServer", L"ScreenSaverEngine",
        L"WindowManager", L"SecurityAgent", L"UserNotificationCenter",
        L"CoreServicesUIAgent", L"screencaptureui", L"VoiceOver",
        L"FastRoute",
    };
    for (const wchar_t* s : kSystem) if (IEquals(exe, s)) return true;
    return false;
}

std::wstring W(NSString* s)
{
    return s ? Wide(s.UTF8String) : std::wstring();
}

std::wstring ExeNameOf(NSRunningApplication* app)
{
    std::wstring exe = W(app.executableURL.lastPathComponent);
    if (exe.empty())
    {
        char path[PROC_PIDPATHINFO_MAXSIZE];
        const int n = proc_pidpath(app.processIdentifier, path, sizeof(path));
        if (n > 0)
        {
            std::string p(path, (size_t)n);
            const size_t slash = p.find_last_of('/');
            exe = Wide(slash == std::string::npos ? p : p.substr(slash + 1));
        }
    }
    return exe;
}

// The process an application block should capture for `app`, with its exe
// name, or false when it is not an application this can capture.
bool TargetFor(NSRunningApplication* app, unsigned long* pidOut, std::wstring* nameOut)
{
    if (!app || app.processIdentifier <= 0) return false;
    if (app.activationPolicy == NSApplicationActivationPolicyProhibited) return false;

    const std::wstring name = ExeNameOf(app);
    if (!ForegroundCandidate(W(app.bundleIdentifier), name)) return false;
    // Never FastRoute, and never anything above it: a tree capture would take
    // this process with it and the session would capture its own output.
    const unsigned long pid = (unsigned long)app.processIdentifier;
    if (WouldCaptureSelf(pid)) return false;

    *pidOut = pid;
    *nameOut = name;
    return true;
}

void Note(NSRunningApplication* app)
{
    unsigned long pid = 0;
    std::wstring name;
    if (!TargetFor(app, &pid, &name)) return;    // not an application; keep the last

    std::lock_guard<std::mutex> g(g_lock);
    g_pid = pid;
    g_name = name;
}

}   // namespace

bool ForegroundCandidate(const std::wstring& bundleId, const std::wstring& exeName)
{
    if (exeName.empty()) return false;
    if (!bundleId.empty() && SystemBundle(bundleId)) return false;
    if (SystemProcess(exeName)) return false;
    return true;
}

void ForegroundSample()
{
    @autoreleasepool
    {
        Note([NSWorkspace sharedWorkspace].frontmostApplication);
    }
}

void ForegroundWatchStart()
{
    if (g_observer) return;
    // Delivered on the main queue, which is where NSWorkspace's own idea of
    // the running applications is kept up to date anyway.
    g_observer = [[NSWorkspace sharedWorkspace].notificationCenter
        addObserverForName:NSWorkspaceDidActivateApplicationNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification* n) {
                    Note(n.userInfo[NSWorkspaceApplicationKey]);
                }];
    // Whatever is in front right now counts too, so a session started before
    // the first switch still has something to work with.
    ForegroundSample();
}

void ForegroundWatchStop()
{
    if (!g_observer) return;
    [[NSWorkspace sharedWorkspace].notificationCenter removeObserver:g_observer];
    g_observer = nil;
}

bool ForegroundApp(unsigned long* pid, std::wstring* name)
{
    bool empty;
    {
        std::lock_guard<std::mutex> g(g_lock);
        empty = (g_pid == 0);
    }
    // Nothing recorded means the watch was never started, so take a reading
    // now. It is better than nothing: it fails only when FastRoute itself is
    // in front, which is the case the tracking exists for.
    if (empty) ForegroundSample();

    std::lock_guard<std::mutex> g(g_lock);
    if (!g_pid) return false;

    // A remembered process that has since exited is no target at all.
    if (!ProcessAlive(g_pid))
    {
        g_pid = 0;
        g_name.clear();
        return false;
    }

    if (pid) *pid = g_pid;
    if (name) *name = g_name;
    return true;
}

std::vector<AudioProcess> EnumWindowedApps()
{
    std::vector<AudioProcess> out;

    // This process and everything above it, worked out once from one snapshot
    // rather than by asking WouldCaptureSelf for every application.
    std::vector<unsigned long> ours;
    {
        const std::vector<ProcessEntry> all = EnumProcessTree();
        unsigned long cur = SelfPid();
        for (int hop = 0; hop < 64 && cur; ++hop)
        {
            ours.push_back(cur);
            unsigned long parent = 0;
            for (const ProcessEntry& e : all) if (e.pid == cur) { parent = e.parent; break; }
            if (!parent || parent == cur) break;
            cur = parent;
        }
    }

    @autoreleasepool
    {
        for (NSRunningApplication* app in [NSWorkspace sharedWorkspace].runningApplications)
        {
            // Regular is what the Dock shows: an application with windows and
            // a menu bar. Agents and background helpers are left to "show
            // every running program".
            if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
            if (app.processIdentifier <= 0) continue;
            const unsigned long pid = (unsigned long)app.processIdentifier;
            if (std::find(ours.begin(), ours.end(), pid) != ours.end()) continue;

            const std::wstring exe = ExeNameOf(app);
            if (!ForegroundCandidate(W(app.bundleIdentifier), exe)) continue;

            bool dup = false;
            for (const AudioProcess& e : out) if (e.pid == pid) dup = true;
            if (dup) continue;

            AudioProcess ap;
            ap.pid = pid;
            ap.exeName = exe;
            ap.displayName = W(app.localizedName);
            out.push_back(ap);
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// An application block pointed at the foreground rather than at a name.
//
// It owns an ordinary process tap capture and swaps it for another one when
// the target changes. Read() forwards straight through, so there is no second
// buffer and no latency beyond what the inner capture already has.
//
// Opening a capture takes milliseconds, so it is always done on the watcher
// thread with no lock held; the lock is taken only to exchange the pointer.
// Read() runs on the audio clock and must never wait for a device to open.
// ---------------------------------------------------------------------------
namespace {

class ForegroundCapture : public CaptureSource
{
public:
    ForegroundCapture(bool follow, int rate)
        : CaptureSource(rate), m_follow(follow) {}
    ~ForegroundCapture() override { Stop(); }

    bool Start(std::wstring* err) override
    {
        unsigned long pid = 0;
        std::wstring name;
        const bool have = ForegroundApp(&pid, &name);

        if (!have && !m_follow)
        {
            if (err) *err =
                L"There is no application to capture: nothing has been in front "
                L"of FastRoute since it started, or what is in front cannot be "
                L"captured. Switch to the application you want, then run the "
                L"session - a global hotkey is the usual way, so FastRoute "
                L"itself does not have to come to the front to do it.";
            return false;
        }

        m_stop = false;

        // The first target is resolved here rather than on the thread, so that
        // a session which cannot start says so instead of starting silent.
        if (have && !Retarget(pid, name, err) && !m_follow)
            return false;

        m_thread = std::thread([this] { WatchLoop(); });
        return true;
    }

    void Stop() override
    {
        {
            std::lock_guard<std::mutex> g(m_waitLock);
            m_stop = true;
        }
        m_wakeCv.notify_all();
        if (m_thread.joinable()) m_thread.join();

        std::unique_ptr<CaptureSource> dying;
        {
            std::lock_guard<std::mutex> g(m_lock);
            dying = std::move(m_inner);
        }
        dying.reset();
    }

    // Enabling a block is a fresh decision about what is in front, the same as
    // starting the session is. Following blocks are already keeping up.
    void Configure(const Block& b) override
    {
        const bool was = m_enabled;
        m_enabled = b.enabled;
        if (!m_follow && b.enabled && !was)
        {
            {
                std::lock_guard<std::mutex> g(m_waitLock);
                m_recheck = true;
            }
            m_wakeCv.notify_all();
        }
    }

    std::wstring TargetName() const override
    {
        std::lock_guard<std::mutex> g(m_lock);
        return m_inner ? m_name : std::wstring();
    }

    size_t Read(float* dst, size_t frames) override
    {
        std::lock_guard<std::mutex> g(m_lock);
        if (m_inner) return m_inner->Read(dst, frames);
        std::fill(dst, dst + frames * kChannels, 0.0f);
        return frames;
    }

    size_t Backlog() override
    {
        std::lock_guard<std::mutex> g(m_lock);
        return m_inner ? m_inner->Backlog() : 0;
    }

    unsigned PacketFrames() const override
    {
        std::lock_guard<std::mutex> g(m_lock);
        return m_inner ? m_inner->PacketFrames() : 0;
    }

    unsigned Glitches() const override
    {
        std::lock_guard<std::mutex> g(m_lock);
        // Only the current capture's. Retiring one capture and opening
        // another is a discontinuity by definition, and counting it as a
        // dropout would report a fault where there is only a decision.
        return m_inner ? m_inner->Glitches() : 0;
    }

    unsigned long long FramesIn() const override
    {
        std::lock_guard<std::mutex> g(m_lock);
        return m_inner ? m_inner->FramesIn() : 0;
    }

    unsigned long long FramesOut() const override
    {
        std::lock_guard<std::mutex> g(m_lock);
        return m_inner ? m_inner->FramesOut() : 0;
    }

    double Ratio() const override
    {
        std::lock_guard<std::mutex> g(m_lock);
        return m_inner ? m_inner->Ratio() : 1.0;
    }

    void Resync() override
    {
        std::lock_guard<std::mutex> g(m_lock);
        if (m_inner) m_inner->Resync();
    }

private:
    // Opens a capture on `pid` and puts it in place of whatever is there.
    bool Retarget(unsigned long pid, const std::wstring& name, std::wstring* err)
    {
        std::unique_ptr<CaptureSource> next = MakeProcessLoopback(pid, m_rate);
        std::wstring why;
        if (!next || !next->Start(&why))
        {
            if (err) *err = why.empty()
                ? FormatW(L"%s cannot be captured.", name.c_str()) : why;
            return false;
        }

        std::unique_ptr<CaptureSource> dying;
        {
            std::lock_guard<std::mutex> g(m_lock);
            dying = std::move(m_inner);
            m_inner = std::move(next);
            m_pid = pid;
            m_name = name;
        }
        dying.reset();      // joins its thread and destroys its tap, outside the lock
        return true;
    }

    void WatchLoop()
    {
        std::unique_lock<std::mutex> lk(m_waitLock);
        while (!m_stop.load())
        {
            // A following block looks again on a timer; a one-shot block only
            // wakes when it is told to, which is when it is switched back on.
            if (m_follow)
                m_wakeCv.wait_for(lk, std::chrono::milliseconds(kFollowIntervalMs),
                                  [this] { return m_stop.load(); });
            else
                m_wakeCv.wait(lk, [this] { return m_stop.load() || m_recheck; });
            if (m_stop.load()) break;
            if (!m_follow && !m_recheck) continue;
            m_recheck = false;
            lk.unlock();

            unsigned long pid = 0;
            std::wstring name;
            bool move = ForegroundApp(&pid, &name);       // nothing to move to if not
            if (move)
            {
                std::lock_guard<std::mutex> g(m_lock);
                if (m_inner && pid == m_pid) move = false; // already on it
            }
            if (move)
            {
                std::wstring err;
                if (!Retarget(pid, name, &err) && !err.empty())
                    LogError(FormatW(L"Could not capture %s: %s", name.c_str(), err.c_str()));
            }

            lk.lock();
        }
    }

    static constexpr unsigned kFollowIntervalMs = 250;

    const bool m_follow;
    bool m_enabled = true;
    bool m_recheck = false;                // guarded by m_waitLock

    std::unique_ptr<CaptureSource> m_inner;
    unsigned long m_pid = 0;
    std::wstring  m_name;
    mutable std::mutex m_lock;

    std::mutex m_waitLock;
    std::condition_variable m_wakeCv;
};

}   // namespace

std::unique_ptr<CaptureSource> MakeForegroundCapture(bool follow, int rate)
{
    return std::unique_ptr<CaptureSource>(new ForegroundCapture(follow, rate));
}
