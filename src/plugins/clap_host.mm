#include "plugins.h"
#include "../util.h"

#import <Cocoa/Cocoa.h>
#include <clap/clap.h>
#include <pthread.h>
#include <algorithm>
#include <atomic>
#include <cstring>
#include <mutex>

// ---------------------------------------------------------------------------
// CLAP hosting
//
// CLAP is a plain C ABI: a module exports one symbol, `clap_entry`, and
// everything else hangs off structures of function pointers. There is no COM,
// no reference counting and no registry, which is why this file is a good deal
// shorter than its VST3 counterpart for the same job.
//
// The host side of the contract is a `clap_host` with a handful of callbacks.
// Only what a plugin can reasonably expect is implemented; the rest are
// answered honestly with null, which the specification allows and plugins are
// required to cope with.
//
// On macOS a .clap is a bundle directory, loaded through CFBundle, and the
// editor is a Cocoa view. CLAP is also explicit about threads - every call is
// marked [main-thread] or [audio-thread] - and Mac plugins hold the host to
// it, so this file keeps to those marks where the Windows build could be
// relaxed about them: see SetParam, and the request_callback hop.
// ---------------------------------------------------------------------------

namespace {

// Which thread is running process() right now, for the thread-check extension.
// A plugin asks so it can assert it is being called from where it expects.
thread_local bool t_inProcess = false;

// Takes the audio-thread role for a call that the specification puts there
// but that is made when there is no audio thread: stopping after the audio
// thread has let go for good, or delivering a value to an active plugin that
// nothing is processing (the settings dialog's own copy). The role is about
// exclusivity - nothing else may be in process() at the time - and in both
// cases the calling thread is the only one there is, so it says so to a
// plugin that checks.
struct AudioRole
{
    bool was;
    AudioRole() : was(t_inProcess) { t_inProcess = true; }
    ~AudioRole() { t_inProcess = was; }
};

// A loaded .clap module. Modules are reference counted because two blocks may
// use two plugins out of the same bundle, and `clap_entry::deinit` must be
// called exactly once, after the last of them has gone.
struct Module
{
    CFBundleRef bundle = nullptr;
    const clap_plugin_entry_t* entry = nullptr;
    std::wstring path;
    int refs = 0;
};

std::mutex g_modLock;
std::vector<Module*> g_modules;

std::wstring CfErrorText(CFErrorRef e)
{
    if (!e) return std::wstring();
    CFStringRef s = CFErrorCopyDescription(e);
    std::wstring out = s ? Wide([(__bridge NSString*)s UTF8String]) : std::wstring();
    if (s) CFRelease(s);
    return out;
}

Module* AcquireModule(const std::wstring& path, std::wstring* err)
{
    std::lock_guard<std::mutex> g(g_modLock);
    for (Module* m : g_modules)
        if (m->path == path) { ++m->refs; return m; }

    const std::string u8 = Utf8(path);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        nullptr, (const UInt8*)u8.data(), (CFIndex)u8.size(), true);
    CFBundleRef bundle = url ? CFBundleCreate(nullptr, url) : nullptr;
    if (url) CFRelease(url);
    if (!bundle)
    {
        if (err) *err = FormatW(L"%s is not a plugin bundle.", path.c_str());
        return nullptr;
    }

    CFErrorRef cfErr = nullptr;
    if (!CFBundleLoadExecutableAndReturnError(bundle, &cfErr))
    {
        // The usual reason is architecture: an Intel-only plugin under Apple
        // silicon. CFBundle's own description says so in so many words.
        std::wstring why = CfErrorText(cfErr);
        if (cfErr) CFRelease(cfErr);
        CFRelease(bundle);
        if (err) *err = FormatW(L"%s could not be loaded. %s", path.c_str(), why.c_str());
        return nullptr;
    }

    auto entry = (const clap_plugin_entry_t*)CFBundleGetDataPointerForName(bundle, CFSTR("clap_entry"));
    if (!entry || !entry->init)
    {
        CFRelease(bundle);
        if (err) *err = FormatW(L"%s is not a CLAP plugin: it has no clap_entry.",
                                path.c_str());
        return nullptr;
    }
    if (!clap_version_is_compatible(entry->clap_version))
    {
        CFRelease(bundle);
        if (err) *err = FormatW(L"%s was built for a later version of CLAP than "
                                L"FastRoute understands.", path.c_str());
        return nullptr;
    }
    // A bundle's init is handed the path of the bundle itself, not of the
    // binary inside it: that is what the specification says on macOS, and how
    // a plugin finds its own resources.
    if (!entry->init(u8.c_str()))
    {
        CFRelease(bundle);
        if (err) *err = FormatW(L"%s refused to initialise.", path.c_str());
        return nullptr;
    }

    Module* m = new Module();
    m->bundle = bundle;
    m->entry = entry;
    m->path = path;
    m->refs = 1;
    g_modules.push_back(m);
    return m;
}

void ReleaseModule(Module* m)
{
    if (!m) return;
    std::lock_guard<std::mutex> g(g_modLock);
    if (--m->refs > 0) return;

    for (size_t i = g_modules.size(); i-- > 0; )
        if (g_modules[i] == m) g_modules.erase(g_modules.begin() + (ptrdiff_t)i);
    if (m->entry && m->entry->deinit) m->entry->deinit();
    // The executable is deliberately not unloaded (the bundle reference is
    // kept, and CFBundleUnloadExecutable never called). A plugin that has spun
    // up a worker thread, registered an Objective-C class or left a static
    // alive does not necessarily survive having its code unmapped, and the
    // cost of keeping it is some address space until FastRoute exits.
    delete m;
}

const clap_plugin_factory_t* FactoryOf(Module* m)
{
    if (!m || !m->entry || !m->entry->get_factory) return nullptr;
    return (const clap_plugin_factory_t*)m->entry->get_factory(CLAP_PLUGIN_FACTORY_ID);
}

// Whether a descriptor is something FastRoute can use as an effect block: it
// has to take audio in and give audio back. Instruments and note effects are
// left out of the library rather than added and then found to be silent.
bool IsAudioEffect(const clap_plugin_descriptor_t* d)
{
    if (!d || !d->features) return false;
    bool effect = false, instrument = false;
    for (const char* const* f = d->features; *f; ++f)
    {
        if (std::strcmp(*f, CLAP_PLUGIN_FEATURE_AUDIO_EFFECT) == 0) effect = true;
        if (std::strcmp(*f, CLAP_PLUGIN_FEATURE_INSTRUMENT) == 0) instrument = true;
        if (std::strcmp(*f, CLAP_PLUGIN_FEATURE_NOTE_EFFECT) == 0) instrument = true;
    }
    // A plugin that declares nothing useful is given the benefit of the doubt:
    // the feature list is advisory and some plugins fill it in poorly.
    return effect || !instrument;
}

// The most parameter events one process call carries. Edits arrive from a
// dialog being applied, a handful at a time; anything beyond this simply
// waits for the next call, so the audio thread never has to allocate.
const size_t kMaxEvents = 512;

// ---------------------------------------------------------------------------

class ClapInstance : public PluginInstance
{
public:
    ClapInstance()
    {
        m_host = MakeHost(this);
        m_token = std::make_shared<ClapInstance*>(this);
        m_pending.reserve(kMaxEvents);
        m_events.resize(kMaxEvents);
    }
    ~ClapInstance() override { Stop(); ReleaseModule(m_module); }

    bool Open(const PluginDesc& desc, std::wstring* err)
    {
        m_desc = desc;
        m_module = AcquireModule(desc.path, err);
        if (!m_module) return false;

        const clap_plugin_factory_t* f = FactoryOf(m_module);
        if (!f)
        {
            if (err) *err = FormatW(L"%s has no CLAP plugin factory.", desc.path.c_str());
            return false;
        }

        m_plugin = f->create_plugin(f, &m_host, Utf8(desc.uid).c_str());
        if (!m_plugin)
        {
            if (err) *err = FormatW(L"%s is not in %s any more. Scan the plugin "
                                    L"folders again.", desc.name.c_str(), desc.path.c_str());
            return false;
        }
        if (!m_plugin->init(m_plugin))
        {
            m_plugin->destroy(m_plugin);
            m_plugin = nullptr;
            if (err) *err = FormatW(L"%s refused to initialise.", desc.name.c_str());
            return false;
        }

        m_params = (const clap_plugin_params_t*)m_plugin->get_extension(m_plugin, CLAP_EXT_PARAMS);
        m_gui    = (const clap_plugin_gui_t*)m_plugin->get_extension(m_plugin, CLAP_EXT_GUI);
        m_latency= (const clap_plugin_latency_t*)m_plugin->get_extension(m_plugin, CLAP_EXT_LATENCY);
        m_ports  = (const clap_plugin_audio_ports_t*)m_plugin->get_extension(m_plugin, CLAP_EXT_AUDIO_PORTS);
        ReadParams();
        return true;
    }

    bool Start(int rate, int maxBlock, std::wstring* err) override
    {
        if (!m_plugin) { if (err) *err = L"This plugin is not loaded."; return false; }
        if (m_active) return true;

        m_rate = rate;
        m_maxBlock = maxBlock;
        ReadPorts();
        if (m_outChannels == 0)
        {
            if (err) *err = FormatW(L"%s has no audio output.", m_desc.name.c_str());
            return false;
        }

        m_inL.assign((size_t)maxBlock, 0.0f);
        m_inR.assign((size_t)maxBlock, 0.0f);
        m_outL.assign((size_t)maxBlock, 0.0f);
        m_outR.assign((size_t)maxBlock, 0.0f);

        if (!m_plugin->activate(m_plugin, (double)rate, 1, (uint32_t)maxBlock))
        {
            if (err) *err = FormatW(L"%s would not run at %d Hz.",
                                    m_desc.name.c_str(), rate);
            return false;
        }
        m_active = true;

        if (m_latency && m_latency->get) m_latencyFrames = (int)m_latency->get(m_plugin);

        // start_processing is an [audio-thread] call, and the audio thread has
        // not started yet. It is made from process() instead, the first time
        // round, which is where the specification wants it.
        m_needStart = true;
        m_processing = true;
        return true;
    }

    void Stop() override
    {
        *m_token = nullptr;      // whatever is queued for the main thread finds nobody
        if (!m_plugin) return;
        CloseEditor();
        // stop_processing is [audio-thread] too, but by the time Stop is
        // called the audio thread has let go of this instance for good, so the
        // thread calling Stop is the only one there is.
        if (m_processing && !m_needStart)
        {
            AudioRole role;
            m_plugin->stop_processing(m_plugin);
        }
        m_processing = false;
        m_needStart = false;
        if (m_active) { m_plugin->deactivate(m_plugin); m_active = false; }
        m_plugin->destroy(m_plugin);
        m_plugin = nullptr;
    }

    void Process(float* buf, size_t frames) override
    {
        if (!m_processing || m_inL.empty()) return;
        t_inProcess = true;

        if (m_needStart)
        {
            if (!m_plugin->start_processing(m_plugin))
            {
                // Refused: the block stays transparent rather than retrying
                // on every buffer.
                m_processing = false;
                t_inProcess = false;
                return;
            }
            m_needStart = false;
        }
        m_audioRunning.store(true, std::memory_order_release);

        // Whatever SetParam queued since last time. try_lock, because the
        // audio thread never waits: if the main thread is mid-push, these
        // events go next time, a few milliseconds later.
        uint32_t nEvents = 0;
        uint64_t lastSeq = 0;
        if (m_pendingLock.try_lock())
        {
            const size_t take = (std::min)(m_pending.size(), kMaxEvents);
            for (size_t i = 0; i < take; ++i)
            {
                m_events[i] = MakeParamEvent(m_pending[i].id, m_pending[i].value);
                lastSeq = m_pending[i].seq;
            }
            m_pending.erase(m_pending.begin(), m_pending.begin() + (ptrdiff_t)take);
            m_pendingLock.unlock();
            nEvents = (uint32_t)take;
        }

        EventList list{ m_events.data(), nEvents };
        clap_input_events_t in{};
        in.ctx = &list;
        in.size = [](const clap_input_events_t* e) -> uint32_t
            { return ((const EventList*)e->ctx)->count; };
        in.get = [](const clap_input_events_t* e, uint32_t i) -> const clap_event_header_t*
            {
                const EventList* l = (const EventList*)e->ctx;
                return i < l->count ? &l->events[i].header : nullptr;
            };

        clap_output_events_t out{};
        out.ctx = nullptr;
        out.try_push = [](const clap_output_events_t*, const clap_event_header_t*) -> bool { return true; };

        size_t done = 0;
        while (done < frames)
        {
            const size_t n = (std::min)(frames - done, (size_t)m_maxBlock);
            for (size_t i = 0; i < n; ++i)
            {
                const float l = buf[(done + i) * 2 + 0];
                const float r = buf[(done + i) * 2 + 1];
                if (m_inChannels == 1) m_inL[i] = 0.5f * (l + r);
                else { m_inL[i] = l; m_inR[i] = r; }
            }

            float* inChans[2]  = { m_inL.data(), m_inR.data() };
            float* outChans[2] = { m_outL.data(), m_outR.data() };
            clap_audio_buffer_t ain{}, aout{};
            ain.data32 = inChans;
            ain.channel_count = (uint32_t)m_inChannels;
            aout.data32 = outChans;
            aout.channel_count = (uint32_t)m_outChannels;

            clap_process_t p{};
            p.steady_time = m_steady;
            p.frames_count = (uint32_t)n;
            p.transport = nullptr;
            p.audio_inputs = m_inChannels ? &ain : nullptr;
            p.audio_inputs_count = m_inChannels ? 1 : 0;
            p.audio_outputs = &aout;
            p.audio_outputs_count = 1;
            p.in_events = &in;
            p.out_events = &out;

            const clap_process_status st = m_plugin->process(m_plugin, &p);
            // Parameter changes are delivered once, with the first chunk.
            list.count = 0;
            if (st != CLAP_PROCESS_ERROR)
            {
                // A plugin that errors leaves the audio as it was rather than
                // passing on whatever it left in the buffer.
                for (size_t i = 0; i < n; ++i)
                {
                    const float l = m_outL[i];
                    const float r = m_outChannels == 1 ? l : m_outR[i];
                    buf[(done + i) * 2 + 0] = l;
                    buf[(done + i) * 2 + 1] = r;
                }
            }
            done += n;
            m_steady += (int64_t)n;
        }
        if (lastSeq) m_deliveredSeq.store(lastSeq, std::memory_order_release);
        t_inProcess = false;
    }

    int LatencyFrames() const override { return m_latencyFrames; }

    const std::vector<PlugParam>& Params() const override { return m_paramList; }

    double GetParam(unsigned long long id) const override
    {
        if (!m_params || !m_plugin) return 0.0;
        // A value queued for the audio thread and not yet delivered is what
        // the plugin is about to be set to; reading the plugin would give the
        // value before the edit.
        {
            std::lock_guard<std::mutex> g(m_pendingLock);
            const uint64_t delivered = m_deliveredSeq.load(std::memory_order_acquire);
            for (const Shadow& s : m_shadow)
                if (s.id == id && s.seq > delivered) return s.value;
        }
        double v = 0.0;
        if (m_params->get_value(m_plugin, (clap_id)id, &v)) return v;
        return 0.0;
    }

    void SetParam(unsigned long long id, double value) override
    {
        // Setting a parameter means sending the plugin an event, and events
        // only arrive through process() - or through flush, which is a
        // main-thread call while the plugin is inactive and an audio-thread
        // one while it is active. So: once the audio thread has the plugin,
        // the event is queued for its next process call; before that, there
        // is no audio thread, and flush is made here, which is what puts a
        // stored value in place before a session's audio starts.
        if (!m_plugin || !m_params) return;

        if (m_audioRunning.load(std::memory_order_acquire))
        {
            std::lock_guard<std::mutex> g(m_pendingLock);
            const uint64_t seq = ++m_seq;
            bool merged = false;
            for (Pending& p : m_pending)
                if (p.id == id) { p.value = value; p.seq = seq; merged = true; break; }
            if (!merged) m_pending.push_back({ id, value, seq });
            for (Shadow& s : m_shadow)
                if (s.id == id) { s.value = value; s.seq = seq; return; }
            m_shadow.push_back({ id, value, seq });
            return;
        }

        if (!m_params->flush) return;
        clap_event_param_value_t ev = MakeParamEvent(id, value);
        EventList list{ &ev, 1 };
        clap_input_events_t in{};
        in.ctx = &list;
        in.size = [](const clap_input_events_t* e) -> uint32_t
            { return ((const EventList*)e->ctx)->count; };
        in.get = [](const clap_input_events_t* e, uint32_t i) -> const clap_event_header_t*
            {
                const EventList* l = (const EventList*)e->ctx;
                return i < l->count ? &l->events[i].header : nullptr;
            };
        clap_output_events_t out{};
        out.ctx = nullptr;
        out.try_push = [](const clap_output_events_t*, const clap_event_header_t*) -> bool { return true; };
        if (m_active)
        {
            AudioRole role;
            m_params->flush(m_plugin, &in, &out);
        }
        else m_params->flush(m_plugin, &in, &out);
    }

    std::wstring ParamText(unsigned long long id, double value) const override
    {
        if (m_params && m_plugin && m_params->value_to_text)
        {
            char buf[CLAP_NAME_SIZE] = { 0 };
            if (m_params->value_to_text(m_plugin, (clap_id)id, value, buf, sizeof(buf)))
            {
                std::wstring out = Wide(buf);
                if (!out.empty()) return out;
            }
        }
        return FormatW(L"%.3f", value);
    }

    bool HasEditor() const override
    {
        return m_gui && m_plugin && m_gui->is_api_supported &&
               m_gui->is_api_supported(m_plugin, CLAP_WINDOW_API_COCOA, false);
    }

    bool OpenEditor(WindowHandle parent, int* width, int* height, std::wstring* err) override
    {
        if (!m_gui || !m_plugin)
        {
            if (err) *err = L"This plugin has no editor.";
            return false;
        }
        if (m_guiOpen) return true;

        if (!m_gui->is_api_supported(m_plugin, CLAP_WINDOW_API_COCOA, false))
        {
            if (err) *err = L"This plugin's editor cannot be shown on macOS.";
            return false;
        }
        if (!m_gui->create(m_plugin, CLAP_WINDOW_API_COCOA, false))
        {
            if (err) *err = L"The plugin's editor would not open.";
            return false;
        }
        // No set_scale: under Cocoa the plugin reads the backing scale from
        // its own view, and the specification says the host should not send
        // one.

        uint32_t w = 0, h = 0;
        if (!m_gui->get_size(m_plugin, &w, &h) || w == 0 || h == 0) { w = 640; h = 400; }

        m_parent = (__bridge NSView*)parent;
        clap_window_t win{};
        win.api = CLAP_WINDOW_API_COCOA;
        win.cocoa = parent;
        if (!m_gui->set_parent(m_plugin, &win))
        {
            m_gui->destroy(m_plugin);
            m_parent = nil;
            if (err) *err = L"The plugin's editor would not attach to its window.";
            return false;
        }
        m_gui->show(m_plugin);
        m_guiOpen = true;
        if (width) *width = (int)w;
        if (height) *height = (int)h;
        return true;
    }

    void CloseEditor() override
    {
        if (!m_guiOpen || !m_gui || !m_plugin) return;
        m_gui->hide(m_plugin);
        m_gui->destroy(m_plugin);
        m_guiOpen = false;
        m_parent = nil;
    }

    bool EditorSize(int* width, int* height) override
    {
        if (!m_guiOpen || !m_gui || !m_plugin) return false;
        uint32_t w = 0, h = 0;
        if (!m_gui->get_size(m_plugin, &w, &h)) return false;
        if (width) *width = (int)w;
        if (height) *height = (int)h;
        return true;
    }

private:
    struct Pending { unsigned long long id; double value; uint64_t seq; };
    struct Shadow  { unsigned long long id; double value; uint64_t seq; };
    struct EventList { const clap_event_param_value_t* events; uint32_t count; };

    static clap_event_param_value_t MakeParamEvent(unsigned long long id, double value)
    {
        clap_event_param_value_t ev{};
        ev.header.size = sizeof(ev);
        ev.header.time = 0;
        ev.header.space_id = CLAP_CORE_EVENT_SPACE_ID;
        ev.header.type = CLAP_EVENT_PARAM_VALUE;
        ev.header.flags = 0;
        ev.param_id = (clap_id)id;
        ev.cookie = nullptr;
        ev.note_id = -1;
        ev.port_index = -1;
        ev.channel = -1;
        ev.key = -1;
        ev.value = value;
        return ev;
    }

    // The main input and output ports, mono or stereo. The Windows build took
    // stereo for granted; a mono plugin is fed the mid of the bus and its
    // output put on both sides, rather than being refused.
    void ReadPorts()
    {
        m_inChannels = 2;
        m_outChannels = 2;
        if (!m_ports || !m_ports->count || !m_ports->get) return;
        const uint32_t ins = m_ports->count(m_plugin, true);
        const uint32_t outs = m_ports->count(m_plugin, false);
        m_inChannels = 0;
        m_outChannels = 0;
        clap_audio_port_info_t info{};
        if (ins > 0 && m_ports->get(m_plugin, 0, true, &info))
            m_inChannels = info.channel_count >= 2 ? 2 : (int)info.channel_count;
        if (outs > 0 && m_ports->get(m_plugin, 0, false, &info))
            m_outChannels = info.channel_count >= 2 ? 2 : (int)info.channel_count;
    }

    void ReadParams()
    {
        m_paramList.clear();
        if (!m_params || !m_plugin) return;
        const uint32_t n = m_params->count(m_plugin);
        for (uint32_t i = 0; i < n; ++i)
        {
            clap_param_info_t info{};
            if (!m_params->get_info(m_plugin, i, &info)) continue;
            if (info.flags & CLAP_PARAM_IS_HIDDEN) continue;
            if (info.flags & CLAP_PARAM_IS_READONLY) continue;

            PlugParam p;
            p.id = info.id;
            p.name = Wide(info.name);
            if (p.name.empty()) p.name = FormatW(L"Parameter %u", i + 1);
            p.minValue = info.min_value;
            p.maxValue = info.max_value;
            p.defaultValue = info.default_value;
            p.stepped = (info.flags & CLAP_PARAM_IS_STEPPED) != 0;
            if (p.stepped) p.steps = (int)(info.max_value - info.min_value);
            m_paramList.push_back(p);
        }
    }

    // Resizes the window the editor sits in, around the size the plugin now
    // wants. Main thread.
    void ResizeEditor(uint32_t w, uint32_t h)
    {
        if (!m_guiOpen || !m_parent) return;
        NSWindow* win = m_parent.window;
        if (win) [win setContentSize:NSMakeSize(w, h)];
        [m_parent setFrameSize:NSMakeSize(w, h)];
        if (m_gui->set_size) m_gui->set_size(m_plugin, w, h);
    }

    // --- the host side of the contract -------------------------------------
    static ClapInstance* Self(const clap_host_t* h) { return (ClapInstance*)h->host_data; }

    // Runs `fn` on this instance on the main thread, later, if it still
    // exists by then. The token is cleared when the plugin is torn down, so a
    // late callback finds nothing rather than a freed instance.
    static void Later(ClapInstance* self, void (^fn)(ClapInstance*))
    {
        std::shared_ptr<ClapInstance*> token = self->m_token;
        dispatch_async(dispatch_get_main_queue(), ^{
            ClapInstance* me = *token;
            if (me && me->m_plugin) fn(me);
        });
    }

    static void HostRequestRestart(const clap_host_t*) {}
    static void HostRequestProcess(const clap_host_t*) {}
    // [thread-safe] The plugin wants on_main_thread called, on the main
    // thread. A plugin's GUI and parameter rescans hang off this.
    static void HostRequestCallback(const clap_host_t* h)
    {
        Later(Self(h), ^(ClapInstance* me) {
            if (me->m_plugin->on_main_thread) me->m_plugin->on_main_thread(me->m_plugin);
        });
    }

    static bool HostIsMainThread(const clap_host_t*) { return pthread_main_np() != 0; }
    static bool HostIsAudioThread(const clap_host_t*) { return t_inProcess; }

    static void HostLog(const clap_host_t* h, clap_log_severity sev, const char* msg)
    {
        // Warnings and worse only: plugins are chatty at the levels below,
        // and none of it is anything a listener could act on.
        if (sev < CLAP_LOG_WARNING || !msg) return;
        std::fprintf(stderr, "[plugin %s] %s\n", Utf8(Self(h)->m_desc.name).c_str(), msg);
    }

    static void HostLatencyChanged(const clap_host_t* h)
    {
        ClapInstance* me = Self(h);
        if (me->m_latency && me->m_latency->get && me->m_active)
            me->m_latencyFrames = (int)me->m_latency->get(me->m_plugin);
    }

    static void HostParamsRescan(const clap_host_t*, clap_param_rescan_flags) {}
    static void HostParamsClear(const clap_host_t*, clap_id, clap_param_clear_flags) {}
    // [thread-safe, !audio-thread] The plugin has something to say through
    // flush. With audio running, process() is about to be called anyway;
    // without it, flush is made on the main thread with nothing to deliver.
    static void HostParamsRequestFlush(const clap_host_t* h)
    {
        ClapInstance* me = Self(h);
        if (me->m_audioRunning.load()) return;
        Later(me, ^(ClapInstance* self) {
            if (!self->m_params || !self->m_params->flush) return;
            if (self->m_audioRunning.load()) return;
            clap_input_events_t in{};
            in.ctx = nullptr;
            in.size = [](const clap_input_events_t*) -> uint32_t { return 0; };
            in.get = [](const clap_input_events_t*, uint32_t) -> const clap_event_header_t* { return nullptr; };
            clap_output_events_t out{};
            out.ctx = nullptr;
            out.try_push = [](const clap_output_events_t*, const clap_event_header_t*) -> bool { return true; };
            self->m_params->flush(self->m_plugin, &in, &out);
        });
    }

    static void HostGuiResizeHintsChanged(const clap_host_t*) {}
    // [thread-safe] The editor wants to be a different size. The window is
    // resized on the main thread, and the plugin told once it has been.
    static bool HostGuiRequestResize(const clap_host_t* h, uint32_t w, uint32_t hgt)
    {
        ClapInstance* me = Self(h);
        if (!me->m_guiOpen) return false;
        Later(me, ^(ClapInstance* self) { self->ResizeEditor(w, hgt); });
        return true;
    }
    static bool HostGuiRequestShow(const clap_host_t*) { return false; }
    static bool HostGuiRequestHide(const clap_host_t*) { return false; }
    static void HostGuiClosed(const clap_host_t*, bool) {}

    static void HostStateMarkDirty(const clap_host_t*) {}

    static const void* HostExt(const clap_host_t*, const char* id)
    {
        static const clap_host_thread_check_t threadCheck = { HostIsMainThread, HostIsAudioThread };
        static const clap_host_log_t log = { HostLog };
        static const clap_host_latency_t latency = { HostLatencyChanged };
        static const clap_host_params_t params = { HostParamsRescan, HostParamsClear,
                                                   HostParamsRequestFlush };
        static const clap_host_gui_t gui = { HostGuiResizeHintsChanged, HostGuiRequestResize,
                                             HostGuiRequestShow, HostGuiRequestHide,
                                             HostGuiClosed };
        static const clap_host_state_t state = { HostStateMarkDirty };
        if (!id) return nullptr;
        if (!std::strcmp(id, CLAP_EXT_THREAD_CHECK)) return &threadCheck;
        if (!std::strcmp(id, CLAP_EXT_LOG)) return &log;
        if (!std::strcmp(id, CLAP_EXT_LATENCY)) return &latency;
        if (!std::strcmp(id, CLAP_EXT_PARAMS)) return &params;
        if (!std::strcmp(id, CLAP_EXT_GUI)) return &gui;
        if (!std::strcmp(id, CLAP_EXT_STATE)) return &state;
        return nullptr;
    }

    static clap_host_t MakeHost(ClapInstance* self)
    {
        clap_host_t h{};
        h.clap_version = CLAP_VERSION;
        h.host_data = self;
        h.name = "FastRoute";
        h.vendor = "FastRoute";
        h.url = "";
        h.version = "1.0";
        h.get_extension = HostExt;
        h.request_restart = HostRequestRestart;
        h.request_process = HostRequestProcess;
        h.request_callback = HostRequestCallback;
        return h;
    }

    Module* m_module = nullptr;
    clap_host_t m_host{};
    std::shared_ptr<ClapInstance*> m_token;
    const clap_plugin_t* m_plugin = nullptr;
    const clap_plugin_params_t* m_params = nullptr;
    const clap_plugin_gui_t* m_gui = nullptr;
    const clap_plugin_latency_t* m_latency = nullptr;
    const clap_plugin_audio_ports_t* m_ports = nullptr;
    __weak NSView* m_parent = nil;

    std::vector<PlugParam> m_paramList;
    std::vector<float> m_inL, m_inR, m_outL, m_outR;

    // Edits on their way to the audio thread, and what they were, for
    // GetParam until they have been delivered. Both under m_pendingLock;
    // the audio thread only ever try_locks it.
    mutable std::mutex m_pendingLock;
    std::vector<Pending> m_pending;
    std::vector<Shadow>  m_shadow;
    std::vector<clap_event_param_value_t> m_events;
    uint64_t m_seq = 0;
    std::atomic<uint64_t> m_deliveredSeq{ 0 };
    std::atomic<bool> m_audioRunning{ false };

    int  m_rate = 48000;
    int  m_maxBlock = 0;
    int  m_inChannels = 2, m_outChannels = 2;
    int  m_latencyFrames = 0;
    int64_t m_steady = 0;
    bool m_active = false, m_processing = false, m_needStart = false, m_guiOpen = false;
};

}   // namespace

// ---------------------------------------------------------------------------

std::vector<PluginDesc> ScanClapModule(const std::wstring& path)
{
    std::vector<PluginDesc> out;
    std::wstring err;
    Module* m = AcquireModule(path, &err);
    if (!m) return out;

    const clap_plugin_factory_t* f = FactoryOf(m);
    if (f)
    {
        const uint32_t n = f->get_plugin_count(f);
        for (uint32_t i = 0; i < n; ++i)
        {
            const clap_plugin_descriptor_t* d = f->get_plugin_descriptor(f, i);
            if (!d || !d->id) continue;
            if (!IsAudioEffect(d)) continue;

            PluginDesc pd;
            pd.format = PlugFormat::Clap;
            pd.path = path;
            pd.uid = Wide(d->id);
            pd.name = Wide(d->name ? d->name : "");
            pd.vendor = Wide(d->vendor ? d->vendor : "");
            if (pd.name.empty()) pd.name = pd.uid;
            out.push_back(pd);
        }
    }
    ReleaseModule(m);
    return out;
}

std::unique_ptr<PluginInstance> LoadClapPlugin(const PluginDesc& desc, std::wstring* err)
{
    std::unique_ptr<ClapInstance> p(new ClapInstance());
    if (!p->Open(desc, err)) return nullptr;
    return std::unique_ptr<PluginInstance>(p.release());
}
