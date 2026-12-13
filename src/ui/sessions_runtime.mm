// ---------------------------------------------------------------------------
// Running engines, keyed by the stable session id
//
// The Windows build's main.cpp, less the message loop: AppKit runs that. What
// is left is the table of running engines and the few functions everything
// else starts, stops and asks about sessions through. Main thread only, as it
// was on Windows - the table belongs to the thread the windows live on.
// ---------------------------------------------------------------------------
#include "app.h"
#include <algorithm>
#include <AudioToolbox/AUComponent.h>
#include "plugins/plugins.h"
#include <map>
#include <memory>

static std::map<int, std::unique_ptr<Engine>> g_engines;

bool SessionRunning(int sessionId)
{
    auto it = g_engines.find(sessionId);
    return it != g_engines.end() && it->second->Running();
}

bool AnySessionRunning()
{
    for (const auto& kv : g_engines)
        if (kv.second && kv.second->Running()) return true;
    return false;
}

// Remembers whether a session is running, in the document, for "Resume at
// Startup". Saved at once rather than at quit, so that a crash or a power cut
// leaves it saying what was running. Only somebody stopping a session clears
// it: StopAllSessions, which is what quitting does, does not come here.
static void NoteRunning(int sessionId, bool running)
{
    Session* s = g_store.ById(sessionId);
    if (!s || s->wasRunning == running) return;
    s->wasRunning = running;
    std::wstring err;
    if (!g_store.Save(&err))
        LogError(err.empty() ? L"The settings could not be saved." : err);
}

static bool StartSessionInto(int sessionId, std::wstring* err)
{
    Session* s = g_store.ById(sessionId);
    if (!s)
    {
        if (err) *err = L"That session no longer exists.";
        return false;
    }

    StopSession(sessionId);

    std::unique_ptr<Engine> e(new Engine());
    if (!e->Start(*s, err)) return false;

    g_engines[sessionId] = std::move(e);
    NoteRunning(sessionId, true);
    NotifySessionStateChanged(sessionId);
    return true;
}

bool StartSession(NSWindow* owner, int sessionId)
{
    std::wstring err;
    if (StartSessionInto(sessionId, &err)) return true;
    ErrorBox((__bridge WindowHandle)owner,
             err.empty() ? L"The session could not be started." : err);
    return false;
}

bool StartSessionSilently(int sessionId, std::wstring* err)
{
    return StartSessionInto(sessionId, err);
}

void StopSession(int sessionId)
{
    auto it = g_engines.find(sessionId);
    if (it == g_engines.end()) return;
    it->second->Stop();
    g_engines.erase(it);
    NoteRunning(sessionId, false);
    NotifySessionStateChanged(sessionId);
}

// Stopping an engine finalises its recorders, so this is also what makes sure
// no recording is left without its header when FastRoute quits.
void StopAllSessions()
{
    for (auto& kv : g_engines) kv.second->Stop();
    g_engines.clear();
}

bool SessionStatus(int sessionId, Engine::Status* st)
{
    auto it = g_engines.find(sessionId);
    if (it == g_engines.end()) return false;
    it->second->GetStatus(st);
    return true;
}

void ApplyLiveEditQuiet(int sessionId)
{
    auto it = g_engines.find(sessionId);
    Session* s = g_store.ById(sessionId);
    if (it == g_engines.end() || !s) return;

    std::wstring err;
    bool intact = true;
    if (it->second->ApplySession(*s, &err, &intact)) return;

    if (!intact) StopSession(sessionId);
    LogError(err.empty() ? L"A change could not be applied to a running session."
                         : err);
}

bool PerformBlockAction(int sessionId, int blockIndex, int action)
{
    auto it = g_engines.find(sessionId);
    if (it == g_engines.end()) return false;
    return it->second->PerformAction(blockIndex, action);
}

bool ApplyLiveEdit(NSWindow* owner, int sessionId)
{
    auto it = g_engines.find(sessionId);
    Session* s = g_store.ById(sessionId);
    if (it == g_engines.end() || !s) return true;      // not running, nothing to push

    std::wstring err;
    bool intact = true;
    if (it->second->ApplySession(*s, &err, &intact)) return true;

    // If the rebuild failed before touching anything, the session is still
    // playing the previous graph; otherwise it is in no fit state to continue.
    if (!intact) StopSession(sessionId);
    ErrorBox((__bridge WindowHandle)owner,
             err.empty() ? L"The change could not be applied." : err);
    return false;
}

void RunStartupSessions()
{
    for (const Session& s : g_store.sessions)
    {
        // Always, or only because it was running when FastRoute last quit.
        if (!StartsAtLaunch(s)) continue;

        std::unique_ptr<Engine> e(new Engine());
        std::wstring err;
        if (!e->Start(s, &err))
        {
            // No box: FastRoute can easily come up before the application a
            // session captures, and a dialog to dismiss at every login is the
            // wrong way to say so. It goes to the log, under Help.
            LogError(FormatW(s.autoRun ? L"%s is set to run at startup but did not: %s"
                                       : L"%s was running when FastRoute quit, but did "
                                         L"not start again: %s",
                             s.name.c_str(),
                             err.empty() ? L"it could not be started." : err.c_str()));
            continue;
        }
        g_engines[s.id] = std::move(e);
        NoteRunning(s.id, true);
    }
    RefreshMainList();
    // These started without going through NotifySessionStateChanged, and a
    // block action's hotkey is only registered while its session runs - so
    // without this a session that runs at startup would have none of its
    // action keys until it was next stopped and started.
    RefreshItemHotkeys();
}

void NotifySessionStateChanged(int sessionId)
{
    RefreshMainList();
    RefreshSessionWindow(sessionId);
    // A block action's hotkey is only registered while its session runs, so
    // the table has to be rebuilt when that changes.
    RefreshItemHotkeys();
    TrayUpdateTip();
}

bool SaveStore(NSWindow* owner)
{
    std::wstring err;
    const bool ok = g_store.Save(&err);
    if (!ok)
    {
        if (err.empty()) err = L"The sessions could not be saved.";
        if (owner) ErrorBox((__bridge WindowHandle)owner, err);
        else       LogError(err);
    }
    // The document decides which global hotkeys exist, so every change to it
    // rebuilds them. A binding then never points at a block that has moved.
    RefreshItemHotkeys();
    return ok;
}

// ---------------------------------------------------------------------------
// Audio Units in the blocks library, without a scan
//
// CLAP and VST3 plugins are files in folders, and finding them means loading
// each one - other people's code - so that waits for Scan in Settings, as on
// Windows. Audio Units are different: the system keeps a registry of them, and
// reading it loads nothing. So they are simply there - read when FastRoute
// opens, and again whenever the system says the registry has changed, which is
// what installing or removing one does - with no Scan to remember to press.
// ---------------------------------------------------------------------------

bool RefreshAudioUnits()
{
    std::vector<PluginEntry> next;
    for (const PluginEntry& e : g_store.settings.plugins)
        if (e.format != (int)PlugFormat::Au) next.push_back(e);
    for (const PluginDesc& d : ScanAudioUnits())
    {
        PluginEntry e;
        e.format = (int)d.format;
        e.path = d.path;
        e.uid = d.uid;
        e.name = d.name;
        e.vendor = d.vendor;
        next.push_back(e);
    }
    std::sort(next.begin(), next.end(), [](const PluginEntry& a, const PluginEntry& b) {
        const int c = LocaleCompare(a.name, b.name);
        if (c != 0) return c < 0;
        return a.format < b.format;
    });

    bool same = next.size() == g_store.settings.plugins.size();
    for (size_t i = 0; same && i < next.size(); ++i)
    {
        const PluginEntry& a = next[i];
        const PluginEntry& b = g_store.settings.plugins[i];
        same = a.format == b.format && a.path == b.path && a.uid == b.uid && a.name == b.name;
    }
    if (same) return false;
    g_store.settings.plugins = std::move(next);
    std::wstring err;
    if (!g_store.Save(&err)) LogError(err.empty() ? L"The settings could not be saved." : err);
    return true;
}

static void AudioUnitsChanged(CFNotificationCenterRef, void*, CFStringRef, const void*,
                              CFDictionaryRef)
{
    // Posted on whatever thread registered the change; the document belongs
    // to the main one. The session windows pick the new list up when they
    // next come to the front.
    PostToMain([] { RefreshAudioUnits(); });
}

void WatchAudioUnits()
{
    static bool watching = false;
    if (watching) return;
    watching = true;
    CFNotificationCenterAddObserver(CFNotificationCenterGetLocalCenter(), nullptr,
                                    AudioUnitsChanged,
                                    kAudioComponentRegistrationsChangedNotification,
                                    nullptr, CFNotificationSuspensionBehaviorDeliverImmediately);
}
