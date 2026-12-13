#pragma once
#include "platform/platform.h"
#include <functional>
#include <memory>
#include <string>
#include <vector>

// ---------------------------------------------------------------------------
// External effect plugins: CLAP, VST3 and Audio Units
//
// FastRoute hosts plugins; it does not write them. Every format is reduced to
// the same three questions here - what is in this folder, what parameters does
// this one have, and process this buffer - because everything above this file
// should not have to care which format a block happens to be.
//
// Plugins are other people's code running inside FastRoute, so every call into
// one is treated as able to fail or hang. A plugin that will not load is left
// out with a line in the error log; a session does not refuse to start over it.
//
// Threads. Mac plugins assume, far more than Windows ones do, that they are
// created, started, stopped, asked about their parameters and shown on the
// main thread - CLAP and VST3 both say so, and an Audio Unit's Cocoa view is
// AppKit. So the rule here is:
//
//   * Process() is called on the audio thread, and only there.
//   * Everything else on a PluginInstance - LoadPlugin, Start, Stop, the
//     parameter calls, the editor, and destroying the instance - is main
//     thread. The engine already does all of that from the UI thread (Start
//     and Configure from ApplySession, destruction from Stop), so nothing
//     there has to change. LoadPlugin hops to the main thread itself when it
//     is called from elsewhere, as the scanners do.
//   * SetParam on an instance that is running audio is the one call that
//     meets the audio thread. The engine makes it with the graph lock held,
//     the lock Render() takes, and each host passes the value across the way
//     its format asks (CLAP and VST3 as events in the next process call)
//     rather than poking the plugin from the wrong thread.
// ---------------------------------------------------------------------------

// The stored value, so the order is fixed once written: Block::plugFormat and
// PluginEntry::format hold exactly these numbers. Audio Units are the macOS
// addition; a Windows document never contains a 2.
enum class PlugFormat { Clap = 0, Vst3 = 1, Au = 2 };

const wchar_t* PlugFormatName(PlugFormat f);      // "CLAP" / "VST3" / "AU"
// The stored number back to a format. Anything unknown reads as CLAP, which is
// what a document written before the field existed meant.
PlugFormat PlugFormatFromInt(int v);

// One plugin, as found by a scan. `path` and `uid` together are what a block
// stores: a module can hold several plugins, and the index is not stable
// across versions of the module the way the identifier is.
//
// An Audio Unit has no file a host can name - the system finds it by its
// component description - so its `path` is "au:" followed by the uid. That
// keeps `path` non-empty (which is how the document tells a configured plugin
// block from an empty one) and keeps two AUs apart in Same().
struct PluginDesc
{
    PlugFormat   format = PlugFormat::Clap;
    std::wstring path;        // the .clap or .vst3 bundle on disk, or "au:<uid>"
    // CLAP plugin id; the VST3 class id as 32 hex digits; for an Audio Unit
    // its type, subtype and manufacturer codes, four characters each with a
    // space between: "aufx dely appl".
    std::wstring uid;
    std::wstring name;
    std::wstring vendor;

    bool Same(const PluginDesc& o) const { return path == o.path && uid == o.uid; }
    // What the blocks library shows: "TAL Reverb 4 (VST3)".
    std::wstring Label() const;
};

// One parameter a plugin exposes.
struct PlugParam
{
    unsigned long long id = 0;      // clap_id, VST3 ParamID, or AudioUnitParameterID
    std::wstring name;
    double minValue = 0.0;
    double maxValue = 1.0;
    double defaultValue = 0.0;
    // A stepped parameter is a choice, not a quantity: a filter type, an on
    // and off switch. It gets a popup rather than a slider, because a slider
    // that reads "2" tells a listener nothing.
    bool   stepped = false;
    int    steps = 0;               // number of steps - 1, when stepped
};

// A loaded plugin. One of these per running block; never shared.
class PluginInstance
{
public:
    virtual ~PluginInstance() {}

    // `maxBlock` is the largest buffer Process will ever be handed. Every
    // format wants to know in advance so it can size its own scratch.
    virtual bool Start(int rate, int maxBlock, std::wstring* err) = 0;
    virtual void Stop() = 0;
    // In place on the interleaved stereo bus, like every other effect here.
    // Audio thread only.
    virtual void Process(float* buf, size_t frames) = 0;
    virtual int  LatencyFrames() const { return 0; }

    virtual const std::vector<PlugParam>& Params() const = 0;
    virtual double GetParam(unsigned long long id) const = 0;
    virtual void   SetParam(unsigned long long id, double value) = 0;
    // What the plugin calls that value: "-6.0 dB", "Low pass". Falls back to
    // the number when the plugin has nothing to say.
    virtual std::wstring ParamText(unsigned long long id, double value) const = 0;

    // The plugin's own editor window, for the parts of a plugin its parameter
    // list does not describe. Optional: plenty have none.
    virtual bool HasEditor() const { return false; }
    // `parent` is an NSView* the editor is attached to (CLAP_WINDOW_API_COCOA,
    // VST3 kPlatformTypeNSView, an Audio Unit's Cocoa view or view
    // controller). The UI sizes its window to what comes back; when the
    // plugin later asks to be a different size, the host resizes the parent's
    // window itself, so the UI need not listen for it.
    virtual bool OpenEditor(WindowHandle parent, int* width, int* height, std::wstring* err)
    { (void)parent; (void)width; (void)height; if (err) *err = L"This plugin has no editor."; return false; }
    virtual void CloseEditor() {}
    virtual bool EditorSize(int* width, int* height) { (void)width; (void)height; return false; }

    const PluginDesc& Desc() const { return m_desc; }

protected:
    PluginDesc m_desc;
};

// Loads one plugin. Returns nullptr with `err` set rather than throwing: the
// caller is usually the audio graph being built, and it has somewhere to put
// the message. Runs on the main thread (see above); called from another
// thread it waits for the main thread to do it.
std::unique_ptr<PluginInstance> LoadPlugin(const PluginDesc& desc, std::wstring* err);

// ---------------------------------------------------------------------------
// Scanning
//
// How the Settings dialog runs a scan - the macOS form of the Windows worker
// thread that posts WM_SCAN_DONE:
//
//     std::thread([paths]() {
//         std::vector<PluginDesc> found;
//         for (const std::wstring& p : paths)
//             for (const PluginDesc& d : ScanPluginFolder(p)) found.push_back(d);
//         for (const PluginDesc& d : ScanAudioUnits()) found.push_back(d);
//         ... de-duplicate and sort as on Windows ...
//         dispatch_async(dispatch_get_main_queue(), ^{ ... show the result ... });
//     }).detach();
//
// The walk runs on that thread; each module is then loaded and questioned on
// the main thread, one at a time, by a hop to the main queue. That is why the
// dialog stays answerable: between modules the main thread is free, and the
// modal dialog's run loop is what services those hops. So the one thing the
// caller must not do is block the main thread waiting for the scan (join the
// thread, wait on a semaphore): the scan would wait for the main thread and
// the main thread for the scan. Called on the main thread itself, everything
// runs inline and the UI simply waits.
//
// Audio Units need no folders - the system keeps their list - so a scan always
// includes ScanAudioUnits(), even with no folders listed. It loads nothing and
// is safe from any thread.
//
// When converting to PluginEntry, store the format as (int)d.format: the
// Windows dialog's `Vst3 ? 1 : 0` would turn every AU into a CLAP plugin.
// ---------------------------------------------------------------------------

// Everything in one folder, and the folders below it - but never inside a
// bundle: a .clap or .vst3 is a directory on macOS, and it is a plugin, not a
// place to look for more. A module that will not load, or that holds no audio
// effect, is skipped rather than reported: a plugin folder normally has a good
// deal in it that is not for us.
std::vector<PluginDesc> ScanPluginFolder(const std::wstring& folder);

// Every effect Audio Unit the system knows about (kAudioUnitType_Effect and
// kAudioUnitType_MusicEffect), from the component registry, without loading
// any of them.
std::vector<PluginDesc> ScanAudioUnits();

// The per format scanners, which the folder walk hands each module to. Public
// so a single module can be re-examined without walking anything. Main thread
// only (ScanPluginFolder makes the hop for them).
std::vector<PluginDesc> ScanClapModule(const std::wstring& path);
std::vector<PluginDesc> ScanVst3Module(const std::wstring& path);

// Where plugins are normally installed, offered when the paths list is empty
// so nobody has to know these by heart: /Library/Audio/Plug-Ins/CLAP and VST3,
// and the same under ~/Library. Only folders that exist are returned.
std::vector<std::wstring> DefaultPluginFolders();

// Runs `fn` on the main thread and waits for it: at once when already there,
// otherwise through the main queue. Shared by the hosts; see the rules above
// about not blocking the main thread on a caller of this.
void RunOnMainThread(const std::function<void()>& fn);
