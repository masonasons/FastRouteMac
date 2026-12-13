#include "plugins.h"
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include "../util.h"

#include <dirent.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <sys/stat.h>
#include <algorithm>
#include <cwchar>

// ---------------------------------------------------------------------------
// Finding plugins
//
// A plugin folder is walked for .clap and .vst3 bundles, and each one is
// loaded far enough to ask what is inside it. That means running other
// people's initialisation code, so a scan is done deliberately - from the Scan
// button in Settings - rather than every time FastRoute starts. What it finds
// is written into the document, and that is what the blocks library reads.
//
// A module that fails is skipped in silence. A plugin folder normally contains
// a good deal that is not a plugin, and a scan that reported each one would be
// a scan nobody ever got to the end of.
//
// Audio Units are not in here: the system keeps their list, and au_host.mm
// reads it.
// ---------------------------------------------------------------------------

const wchar_t* PlugFormatName(PlugFormat f)
{
    switch (f)
    {
    case PlugFormat::Vst3: return L"VST3";
    case PlugFormat::Au:   return L"AU";
    default:               return L"CLAP";
    }
}

PlugFormat PlugFormatFromInt(int v)
{
    if (v == 1) return PlugFormat::Vst3;
    if (v == 2) return PlugFormat::Au;
    return PlugFormat::Clap;
}

std::wstring PluginDesc::Label() const
{
    return FormatW(L"%s (%s)", name.c_str(), PlugFormatName(format));
}

std::unique_ptr<PluginInstance> LoadClapPlugin(const PluginDesc& desc, std::wstring* err);
std::unique_ptr<PluginInstance> LoadVst3Plugin(const PluginDesc& desc, std::wstring* err);
std::unique_ptr<PluginInstance> LoadAuPlugin(const PluginDesc& desc, std::wstring* err);

namespace {

void CallFunction(void* ctx)
{
    (*static_cast<const std::function<void()>*>(ctx))();
}

}   // namespace

void RunOnMainThread(const std::function<void()>& fn)
{
    if (pthread_main_np()) { fn(); return; }
    // Not dispatch_sync to the main queue: that queue is drained only when the
    // main run loop is in its default mode, and a scan is started from the
    // Settings dialog, which runs the loop modally - so the hop would wait for
    // the dialog to close, and the dialog would be waiting for the scan. A
    // block performed in the common modes runs in the modal panel mode too.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    const std::function<void()>* f = &fn;
    CFRunLoopRef main = CFRunLoopGetMain();
    CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
        (*f)();
        dispatch_semaphore_signal(done);
    });
    CFRunLoopWakeUp(main);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    dispatch_release(done);
}

std::unique_ptr<PluginInstance> LoadPlugin(const PluginDesc& desc, std::wstring* err)
{
    if (desc.path.empty())
    {
        if (err) *err = L"This block has no plugin set. Press Return on it to choose one.";
        return nullptr;
    }
    std::unique_ptr<PluginInstance> out;
    std::wstring why;
    RunOnMainThread([&]() {
        if (desc.format == PlugFormat::Vst3)    out = LoadVst3Plugin(desc, &why);
        else if (desc.format == PlugFormat::Au) out = LoadAuPlugin(desc, &why);
        else                                    out = LoadClapPlugin(desc, &why);
    });
    if (!out && err) *err = why;
    return out;
}

namespace {

bool EndsWith(const std::wstring& s, const wchar_t* suffix)
{
    const size_t n = wcslen(suffix);
    if (s.size() < n) return false;
    return IEquals(s.substr(s.size() - n), suffix);
}

// Other kinds of bundle that turn up in plugin folders - an AU component, a
// VST2 plugin, an installer's helper app. None of them is ours, and looking
// inside one would only find its resources.
bool IsOtherBundle(const std::wstring& name)
{
    static const wchar_t* kinds[] = { L".component", L".vst", L".app", L".bundle",
                                      L".framework", L".aaxplugin", L".plugin" };
    for (const wchar_t* k : kinds)
        if (EndsWith(name, k)) return true;
    return false;
}

std::vector<PluginDesc> ScanModuleOnMain(const std::wstring& path, bool vst3)
{
    std::vector<PluginDesc> out;
    RunOnMainThread([&]() {
        out = vst3 ? ScanVst3Module(path) : ScanClapModule(path);
    });
    return out;
}

// Recursion is bounded: plugin folders nest a few levels at most, and a depth
// limit is a second guard, behind not following symbolic links to folders,
// against a folder that contains itself.
void Walk(const std::wstring& folder, int depth, std::vector<PluginDesc>* out)
{
    if (depth > 6) return;

    DIR* d = opendir(Utf8(folder).c_str());
    if (!d) return;

    std::vector<std::wstring> names;
    while (dirent* e = readdir(d))
    {
        const std::string n = e->d_name;
        if (n.empty() || n[0] == '.') continue;      // ".", "..", and hidden files
        names.push_back(Wide(n));
    }
    closedir(d);
    // Directory order is the file system's; sorted, a scan reads the same way
    // every time, which makes "it stopped after X" a useful thing to say.
    std::sort(names.begin(), names.end());

    for (const std::wstring& name : names)
    {
        const std::wstring full = folder + L"/" + name;
        const std::string u8 = Utf8(full);
        struct stat lst{}, st{};
        if (lstat(u8.c_str(), &lst) != 0) continue;
        const bool isLink = S_ISLNK(lst.st_mode);
        // A plugin installed as a link to its bundle is still a plugin; the
        // link is followed for that, and only for that.
        if (stat(u8.c_str(), &st) != 0) continue;
        const bool isDir = S_ISDIR(st.st_mode);

        if (EndsWith(name, L".clap"))
        {
            for (PluginDesc& p : ScanModuleOnMain(full, false)) out->push_back(p);
            continue;      // a bundle is a plugin, not a folder to look in
        }
        if (EndsWith(name, L".vst3"))
        {
            for (PluginDesc& p : ScanModuleOnMain(full, true)) out->push_back(p);
            continue;
        }
        if (isDir && !isLink && !IsOtherBundle(name))
            Walk(full, depth + 1, out);
    }
}

}   // namespace

std::vector<PluginDesc> ScanPluginFolder(const std::wstring& folder)
{
    std::vector<PluginDesc> out;
    if (folder.empty() || !DirectoryExists(folder)) return out;
    std::wstring f = folder;
    while (f.size() > 1 && f.back() == L'/') f.pop_back();
    Walk(f, 0, &out);
    return out;
}

std::vector<std::wstring> DefaultPluginFolders()
{
    std::vector<std::wstring> out;
    // Where each format's own specification says installers put things: the
    // machine wide folder, then the user's own.
    const std::wstring home = HomeDir();
    const std::wstring cands[] = {
        L"/Library/Audio/Plug-Ins/CLAP",
        home + L"/Library/Audio/Plug-Ins/CLAP",
        L"/Library/Audio/Plug-Ins/VST3",
        home + L"/Library/Audio/Plug-Ins/VST3",
    };
    for (const std::wstring& p : cands)
        if (!p.empty() && DirectoryExists(p)) out.push_back(p);
    return out;
}
