#include "audio.h"
#include "cadevice.h"
#include "util.h"

#include <CoreFoundation/CoreFoundation.h>
#include <algorithm>
#include <chrono>
#include <cmath>

// ---------------------------------------------------------------------------
// Core Audio devices
//
// The endpoint half of the Windows devices.cpp. An endpoint id there was the
// MMDevice id string; here it is the device's UID, which is the one handle on
// a Core Audio device that survives a reboot and a replug. An AudioObjectID
// does not: it is handed out afresh every time the device appears.
//
// The process half - what is playing, the process table, which tree to
// capture - belongs to the taps area, beside the taps that use it.
// ---------------------------------------------------------------------------

namespace ca {

static std::wstring FromCF(CFStringRef s)
{
    if (!s) return std::wstring();
    const CFIndex len = CFStringGetLength(s);
    const CFIndex max = CFStringGetMaximumSizeForEncoding(len, kCFStringEncodingUTF8) + 1;
    std::string buf((size_t)max, '\0');
    if (!CFStringGetCString(s, &buf[0], max, kCFStringEncodingUTF8)) return std::wstring();
    buf.resize(strlen(buf.c_str()));
    return Wide(buf);
}

bool GetProp(AudioObjectID obj, AudioObjectPropertySelector sel,
             AudioObjectPropertyScope scope, UInt32 size, void* data,
             AudioObjectPropertyElement element)
{
    if (obj == kAudioObjectUnknown) return false;
    AudioObjectPropertyAddress a = { sel, scope, element };
    if (!AudioObjectHasProperty(obj, &a)) return false;
    UInt32 got = size;
    return AudioObjectGetPropertyData(obj, &a, 0, nullptr, &got, data) == noErr &&
           got == size;
}

std::wstring StringProp(AudioObjectID obj, AudioObjectPropertySelector sel,
                        AudioObjectPropertyScope scope, AudioObjectPropertyElement element)
{
    CFStringRef s = nullptr;
    if (!Get(obj, sel, scope, &s, element) || !s) return std::wstring();
    std::wstring w = FromCF(s);
    CFRelease(s);
    return w;
}

std::vector<AudioObjectID> AllDevices()
{
    std::vector<AudioObjectID> out;
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, nullptr, &size) != noErr)
        return out;
    out.resize(size / sizeof(AudioObjectID));
    if (out.empty()) return out;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &size,
                                   out.data()) != noErr)
        out.clear();
    else
        out.resize(size / sizeof(AudioObjectID));   // a device may have gone since
    return out;
}

AudioObjectID DefaultDevice(bool output)
{
    AudioObjectID dev = kAudioObjectUnknown;
    Get(kAudioObjectSystemObject,
        output ? kAudioHardwarePropertyDefaultOutputDevice
               : kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal, &dev);
    return dev;
}

AudioObjectID DeviceByUID(const std::wstring& uid)
{
    if (uid.empty()) return kAudioObjectUnknown;
    const std::string u = Utf8(uid);
    CFStringRef s = CFStringCreateWithCString(nullptr, u.c_str(), kCFStringEncodingUTF8);
    if (!s) return kAudioObjectUnknown;

    AudioObjectPropertyAddress a = { kAudioHardwarePropertyTranslateUIDToDevice,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    AudioObjectID dev = kAudioObjectUnknown;
    UInt32 size = sizeof(dev);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof(s), &s,
                                   &size, &dev) != noErr)
        dev = kAudioObjectUnknown;
    CFRelease(s);
    return dev;
}

AudioObjectID Resolve(const std::wstring& id, bool output)
{
    return id.empty() ? DefaultDevice(output) : DeviceByUID(id);
}

std::wstring UIDOf(AudioObjectID dev)
{
    return StringProp(dev, kAudioDevicePropertyDeviceUID);
}

std::wstring NameOf(AudioObjectID dev)
{
    std::wstring n = StringProp(dev, kAudioObjectPropertyName);
    return n.empty() ? UIDOf(dev) : n;
}

bool IsPrivateUID(const std::wstring& uid)
{
    static const std::wstring prefix = L"net.fastroute.";
    return uid.compare(0, prefix.size(), prefix) == 0;
}

int ChannelCount(AudioObjectID dev, bool input)
{
    if (dev == kAudioObjectUnknown) return 0;
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration,
                                     ScopeFor(input), kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, nullptr, &size) != noErr || size == 0)
        return 0;
    std::vector<unsigned char> raw(size);
    if (AudioObjectGetPropertyData(dev, &a, 0, nullptr, &size, raw.data()) != noErr)
        return 0;
    const AudioBufferList* list = reinterpret_cast<const AudioBufferList*>(raw.data());
    int n = 0;
    for (UInt32 i = 0; i < list->mNumberBuffers; ++i) n += (int)list->mBuffers[i].mNumberChannels;
    return n;
}

double NominalRate(AudioObjectID dev)
{
    Float64 r = 0.0;
    if (!Get(dev, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &r))
        return 0.0;
    return r;
}

bool Alive(AudioObjectID dev)
{
    UInt32 alive = 0;
    if (!Get(dev, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, &alive))
        return false;
    return alive != 0;
}

UInt32 BufferFrameSize(AudioObjectID dev)
{
    UInt32 n = 0;
    Get(dev, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, &n);
    return n;
}

void RequestLowLatency(AudioObjectID dev)
{
    Float64 rate = 0;
    Get(dev, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate);
    if (rate <= 0) rate = 48000;
    // About 5 ms, as a power of two: 256 at 44.1 or 48 kHz, 512 at 96 kHz.
    UInt32 want = 64;
    while (want < 8192 && (double)want * 2 <= rate * 0.0055) want *= 2;

    AudioValueRange range = {};
    if (Get(dev, kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeGlobal,
            &range))
    {
        if (want < (UInt32)range.mMinimum) want = (UInt32)range.mMinimum;
        if (range.mMaximum > 0 && want > (UInt32)range.mMaximum) want = (UInt32)range.mMaximum;
    }
    // Only ever down: a device something else has set shorter stays shorter.
    const UInt32 now = BufferFrameSize(dev);
    if (now && now <= want) return;
    AudioObjectPropertyAddress a = { kAudioDevicePropertyBufferFrameSize,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    AudioObjectSetPropertyData(dev, &a, 0, nullptr, sizeof(want), &want);
}

UInt32 EdgeLatencyFrames(AudioObjectID dev, bool input)
{
    const AudioObjectPropertyScope scope = ScopeFor(input);
    UInt32 safety = 0, latency = 0, stream = 0;
    Get(dev, kAudioDevicePropertySafetyOffset, scope, &safety);
    Get(dev, kAudioDevicePropertyLatency, scope, &latency);

    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreams, scope,
                                     kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, nullptr, &size) == noErr &&
        size >= sizeof(AudioObjectID))
    {
        std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
        if (AudioObjectGetPropertyData(dev, &a, 0, nullptr, &size, ids.data()) == noErr)
            Get(ids[0], kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal, &stream);
    }
    return safety + latency + stream;
}

std::wstring ChannelName(AudioObjectID dev, bool input, int channel)
{
    // Elements count channels from one; element zero is the device as a whole.
    std::wstring n = StringProp(dev, kAudioObjectPropertyElementName, ScopeFor(input),
                                (AudioObjectPropertyElement)(channel + 1));
    if (!n.empty()) return n;
    return FormatW(L"%s %d", input ? L"Input" : L"Output", channel + 1);
}

bool SetNominalRate(AudioObjectID dev, int rate, std::wstring* err)
{
    if (rate <= 0) { if (err) *err = L"That is not a sample rate."; return false; }
    if ((int)std::lround(NominalRate(dev)) == rate) return true;

    AudioObjectPropertyAddress a = { kAudioDevicePropertyNominalSampleRate,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    Boolean settable = false;
    if (AudioObjectIsPropertySettable(dev, &a, &settable) != noErr || !settable)
    {
        if (err) *err = FormatW(L"%s does not let its sample rate be changed.",
                                NameOf(dev).c_str());
        return false;
    }
    Float64 r = (Float64)rate;
    const OSStatus st = AudioObjectSetPropertyData(dev, &a, 0, nullptr, sizeof(r), &r);
    if (st != noErr)
    {
        if (err) *err = FormatW(L"%s would not change to %d Hz (%s).",
                                NameOf(dev).c_str(), rate, OSStatusText(st).c_str());
        return false;
    }
    // The change is asynchronous: the hardware reclocks, and the property
    // follows it. Two seconds is far longer than any real device takes.
    for (int i = 0; i < 40; ++i)
    {
        if ((int)std::lround(NominalRate(dev)) == rate) return true;
        SleepMs(50);
    }
    if (err) *err = FormatW(L"%s was asked for %d Hz and is still running at %.0f Hz. "
                            L"It may be locked to an external clock.",
                            NameOf(dev).c_str(), rate, NominalRate(dev));
    return false;
}

bool LayoutOf(AudioObjectID dev, bool input, Layout* out, std::wstring* err)
{
    out->ch.clear();
    const AudioObjectPropertyScope scope = ScopeFor(input);

    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration, scope,
                                     kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, nullptr, &size) != noErr || size == 0)
        return true;   // nothing in this direction, which is not an error here
    std::vector<unsigned char> raw(size);
    if (AudioObjectGetPropertyData(dev, &a, 0, nullptr, &size, raw.data()) != noErr)
        return true;
    const AudioBufferList* list = reinterpret_cast<const AudioBufferList*>(raw.data());

    // What the IOProc is handed is each stream's virtual format. The HAL
    // makes that 32 bit float for every ordinary device - the integer formats
    // are the physical side, converted before an IOProc sees them - so
    // anything else is a driver doing something exotic, and is refused here
    // rather than read as noise.
    AudioObjectPropertyAddress sa = { kAudioDevicePropertyStreams, scope,
                                      kAudioObjectPropertyElementMain };
    UInt32 ssize = 0;
    if (AudioObjectGetPropertyDataSize(dev, &sa, 0, nullptr, &ssize) == noErr && ssize)
    {
        std::vector<AudioObjectID> streams(ssize / sizeof(AudioObjectID));
        if (AudioObjectGetPropertyData(dev, &sa, 0, nullptr, &ssize, streams.data()) == noErr)
            for (AudioObjectID s : streams)
            {
                AudioStreamBasicDescription f = {};
                if (!Get(s, kAudioStreamPropertyVirtualFormat,
                         kAudioObjectPropertyScopeGlobal, &f))
                    continue;
                const bool isFloat = f.mFormatID == kAudioFormatLinearPCM &&
                                     (f.mFormatFlags & kAudioFormatFlagIsFloat) &&
                                     f.mBitsPerChannel == 32 &&
                                     !(f.mFormatFlags & kAudioFormatFlagIsBigEndian);
                if (!isFloat)
                {
                    if (err) *err = FormatW(
                        L"%s presents its %s in a format other than 32 bit float, "
                        L"which FastRoute cannot read. Audio MIDI Setup may offer "
                        L"another format for it.", NameOf(dev).c_str(),
                        input ? L"inputs" : L"outputs");
                    return false;
                }
            }
    }

    for (UInt32 b = 0; b < list->mNumberBuffers; ++b)
        for (UInt32 c = 0; c < list->mBuffers[b].mNumberChannels; ++c)
        {
            ChannelSpot s;
            s.buffer = (int)b;
            s.offset = (int)c;
            s.stride = (int)list->mBuffers[b].mNumberChannels;
            out->ch.push_back(s);
        }
    return true;
}

// --- rate conversion ---------------------------------------------------------

// speex's own scale, 0 to 10. Five is what the rest of FastRoute converts a
// live stream at; this runs inside an IOProc, where there is no more time to
// spend than that.
static const int kQuality = 5;

bool PushResampler::Prepare(int rateIn, int rateOut)
{
    Reset();
    if (rateIn == rateOut) return rateIn > 0;
    if (rateIn <= 0 || rateOut <= 0) return false;
    int e = 0;
    m_res = speex_resampler_init((spx_uint32_t)kChannels, (spx_uint32_t)rateIn,
                                 (spx_uint32_t)rateOut, kQuality, &e);
    if (!m_res) return false;
    // A chunk's worth at the ratio, plus the frame or two the filter can hand
    // back beyond it, with plenty over so the whole chunk is always consumed.
    m_out.assign(((size_t)((double)kChunk * rateOut / rateIn) + 64) * kChannels, 0.0f);
    speex_resampler_skip_zeros(m_res);
    return true;
}

void PushResampler::Reset()
{
    if (m_res) { speex_resampler_destroy(m_res); m_res = nullptr; }
}

bool PullResampler::Prepare(int rateIn, int rateOut)
{
    Reset();
    m_in = rateIn;
    m_outRate = rateOut;
    m_at = m_have = 0;
    if (rateIn == rateOut) return rateIn > 0;
    if (rateIn <= 0 || rateOut <= 0) return false;
    int e = 0;
    m_res = speex_resampler_init((spx_uint32_t)kChannels, (spx_uint32_t)rateIn,
                                 (spx_uint32_t)rateOut, kQuality, &e);
    if (!m_res) return false;
    m_inBuf.assign(kChunk * kChannels, 0.0f);
    m_fifo.assign(((size_t)((double)kChunk * rateOut / rateIn) + 64) * kChannels, 0.0f);
    return true;
}

void PullResampler::Reset()
{
    if (m_res) { speex_resampler_destroy(m_res); m_res = nullptr; }
    m_at = m_have = 0;
}

// ---------------------------------------------------------------------------
// DeviceStream
//
// One IOProc, plus a thread that watches it. Core Audio says what has happened
// to a device through property listeners, and those arrive on a dispatch queue
// of our own; all they do is set a flag. The watching thread acts on it, off
// the audio thread and off the listener's: closing an IOProc waits for the
// cycle in flight, and that is not something to do anywhere time matters.
//
// What it watches for:
//
//  * the device going away - unplugged, switched off, a Bluetooth headset
//    walking out of range. That is logged, the IOProc is closed, and the
//    device is looked for by its UID twice a second until it is back. A
//    stream on the system default looks for whatever the default now is.
//  * its nominal rate changing, because somebody changed it in Audio MIDI
//    Setup. The client is prepared again, so the conversion at its edge
//    follows.
//  * the system default changing, for a stream that was opened on the
//    default: it moves with it, as the Mac's own playback does.
//
// While the device is away an output that owns the session's clock would
// leave the whole graph stopped - recorders, network sends and every other
// output with it - so the watching thread stands in as the clock until the
// device is back. See Client::Standby.
// ---------------------------------------------------------------------------

bool DeviceStream::Start(const std::wstring& id, bool output, bool wantIn, bool wantOut,
                         Client* client, std::wstring* err)
{
    Stop();
    m_id = id;
    m_output = output;
    m_wantIn = wantIn;
    m_wantOut = wantOut;
    m_client = client;
    m_stop = m_lost = m_reopen = m_systemChanged = false;
    if (!m_queue)
        m_queue = dispatch_queue_create("net.fastroute.device-watch", DISPATCH_QUEUE_SERIAL);

    const AudioObjectID dev = Resolve(id, output);
    const bool present = dev != kAudioObjectUnknown && Alive(dev) &&
                         (!wantIn || ChannelCount(dev, true) > 0) &&
                         (!wantOut || ChannelCount(dev, false) > 0);
    if (!present)
    {
        if (err)
        {
            const wchar_t* kind = output ? L"output" : L"input";
            if (id.empty())
                *err = FormatW(L"There is no default %s device to open.", kind);
            else if (dev != kAudioObjectUnknown)
                *err = FormatW(L"%s has no %s channels.", NameOf(dev).c_str(),
                               wantOut ? L"output" : L"input");
            else
                *err = FormatW(L"The %s device this block uses is not connected. "
                               L"Connect it, or pick another device in the block.", kind);
        }
        return false;
    }
    if (!OpenOn(dev, err)) return false;

    // Listened to for the life of the stream, not of one open: these are how
    // a device that has gone is noticed coming back.
    DeviceStream* self = this;
    m_sysListener = ^(UInt32, const AudioObjectPropertyAddress*) { self->SystemChanged(); };
    AudioObjectPropertyAddress sys[2] = {
        { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
          kAudioObjectPropertyElementMain },
        { output ? kAudioHardwarePropertyDefaultOutputDevice
                 : kAudioHardwarePropertyDefaultInputDevice,
          kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
    };
    for (const AudioObjectPropertyAddress& a : sys)
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, m_queue,
                                            m_sysListener);

    m_started = true;
    m_thread = std::thread([this] { Supervise(); });
    return true;
}

void DeviceStream::Stop()
{
    if (m_started)
    {
        {
            std::lock_guard<std::mutex> g(m_lock);
            m_stop = true;
        }
        m_cv.notify_all();
        if (m_thread.joinable()) m_thread.join();

        AudioObjectPropertyAddress sys[2] = {
            { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
              kAudioObjectPropertyElementMain },
            { m_output ? kAudioHardwarePropertyDefaultOutputDevice
                       : kAudioHardwarePropertyDefaultInputDevice,
              kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
        };
        for (const AudioObjectPropertyAddress& a : sys)
            AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &a, m_queue,
                                                   m_sysListener);
        m_sysListener = nullptr;
        m_started = false;
    }
    Close();
}

void DeviceStream::SwitchOff(AudioObjectID dev, bool input)
{
    // Only this IOProc's use of those streams: another client of the device,
    // or another of our own IOProcs on it, is unaffected.
    if (ChannelCount(dev, input) <= 0) return;
    AudioObjectPropertyAddress a = { kAudioDevicePropertyIOProcStreamUsage,
                                     ScopeFor(input), kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, nullptr, &size) != noErr ||
        size < sizeof(AudioHardwareIOProcStreamUsage))
        return;
    std::vector<unsigned char> raw(size);
    AudioHardwareIOProcStreamUsage* u =
        reinterpret_cast<AudioHardwareIOProcStreamUsage*>(raw.data());
    u->mIOProc = (void*)m_proc;
    if (AudioObjectGetPropertyData(dev, &a, 0, nullptr, &size, u) != noErr) return;
    for (UInt32 i = 0; i < u->mNumberStreams; ++i) u->mStreamIsOn[i] = 0;
    AudioObjectSetPropertyData(dev, &a, 0, nullptr, size, u);
}

bool DeviceStream::OpenOn(AudioObjectID dev, std::wstring* err)
{
    // Before Prepare, which reads the buffer size to size the client's
    // conversion and to say what the latency is.
    if (m_lowLatency) RequestLowLatency(dev);
    std::wstring why;
    if (!m_client->Prepare(dev, &why))
    {
        if (err) *err = why.empty() ? FormatW(L"%s could not be opened.", NameOf(dev).c_str())
                                    : why;
        return false;
    }

    m_name = NameOf(dev);
    m_openRate.store(NominalRate(dev));

    OSStatus st = AudioDeviceCreateIOProcID(dev, &DeviceStream::IOProc, this, &m_proc);
    if (st != noErr || !m_proc)
    {
        m_proc = nullptr;
        if (err) *err = FormatW(L"%s could not be opened (%s).", m_name.c_str(),
                                OSStatusText(st).c_str());
        return false;
    }
    m_procDev = dev;
    if (!m_wantIn)  SwitchOff(dev, true);
    if (!m_wantOut) SwitchOff(dev, false);

    DeviceStream* self = this;
    m_devListener = ^(UInt32, const AudioObjectPropertyAddress*) { self->DeviceChanged(); };
    AudioObjectPropertyAddress watch[2] = {
        { kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal,
          kAudioObjectPropertyElementMain },
        { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
          kAudioObjectPropertyElementMain },
    };
    for (const AudioObjectPropertyAddress& a : watch)
        AudioObjectAddPropertyListenerBlock(dev, &a, m_queue, m_devListener);

    m_dev.store(dev);
    m_active.store(true);
    st = AudioDeviceStart(dev, m_proc);
    if (st != noErr)
    {
        Close();
        if (err) *err = FormatW(L"%s could not be started (%s).", m_name.c_str(),
                                OSStatusText(st).c_str());
        return false;
    }
    return true;
}

void DeviceStream::Close()
{
    m_active.store(false);
    if (m_proc)
    {
        // Called from outside the IO thread, AudioDeviceStop does not return
        // until the cycle in flight has, so after this nothing the client
        // owns is being touched by the audio thread. On a device that has
        // already gone both calls fail, which is fine: there is no cycle.
        AudioDeviceStop(m_procDev, m_proc);
        AudioDeviceDestroyIOProcID(m_procDev, m_proc);
        m_proc = nullptr;
    }
    if (m_devListener)
    {
        AudioObjectPropertyAddress watch[2] = {
            { kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal,
              kAudioObjectPropertyElementMain },
            { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
              kAudioObjectPropertyElementMain },
        };
        for (const AudioObjectPropertyAddress& a : watch)
            AudioObjectRemovePropertyListenerBlock(m_procDev, &a, m_queue, m_devListener);
        m_devListener = nullptr;
    }
    // A listener already running on the queue finishes before this returns,
    // so none can be left holding a stale idea of the device.
    if (m_queue) dispatch_sync(m_queue, ^{});
    m_procDev = kAudioObjectUnknown;
    m_dev.store(kAudioObjectUnknown);
}

void DeviceStream::Poke(bool lost, bool reopen, bool system)
{
    {
        std::lock_guard<std::mutex> g(m_lock);
        m_lost = m_lost || lost;
        m_reopen = m_reopen || reopen;
        m_systemChanged = m_systemChanged || system;
    }
    m_cv.notify_all();
}

// Listener queue.
void DeviceStream::DeviceChanged()
{
    const AudioObjectID dev = m_dev.load();
    if (dev == kAudioObjectUnknown) return;
    if (!Alive(dev)) { Poke(true, false, false); return; }
    if (NominalRate(dev) != m_openRate.load()) Poke(false, true, false);
}

// Listener queue.
void DeviceStream::SystemChanged()
{
    const AudioObjectID dev = m_dev.load();
    if (dev == kAudioObjectUnknown) { Poke(false, false, true); return; }
    // A device that has gone does not always say so itself before the list
    // changes, so the list changing is checked too.
    if (!Alive(dev)) { Poke(true, false, false); return; }
    if (m_id.empty() && DefaultDevice(m_output) != dev) Poke(false, true, false);
}

void DeviceStream::Supervise()
{
    using Clock = std::chrono::steady_clock;
    bool down = false, wasLost = false;
    std::wstring lastWhy;
    Clock::time_point lastTry = Clock::now(), lastTick = Clock::now();
    double owed = 0.0;

    std::unique_lock<std::mutex> lk(m_lock);
    while (!m_stop)
    {
        // Ten milliseconds while standing in for a clock, which is about the
        // period a device would have had; otherwise a slow heartbeat, in case
        // a device died without any listener hearing about it.
        m_cv.wait_for(lk, down ? std::chrono::milliseconds(10)
                               : std::chrono::milliseconds(1000));
        if (m_stop) break;
        bool lost = m_lost, reopen = m_reopen;
        const bool system = m_systemChanged;
        m_lost = m_reopen = m_systemChanged = false;
        lk.unlock();

        const Clock::time_point now = Clock::now();
        if (!down && !lost && !Alive(m_dev.load())) lost = true;

        if (!down && (lost || reopen))
        {
            Close();
            down = true;
            lastTick = now;
            owed = 0.0;
            lastTry = now - std::chrono::seconds(1);     // look again at once
            if (lost)
            {
                wasLost = true;
                LogError(FormatW(L"%s was disconnected or stopped responding. Its "
                                 L"block is silent until it comes back.",
                                 m_name.c_str()));
            }
        }

        if (down)
        {
            const int rate = m_client->StandbyRate();
            if (rate > 0)
            {
                double secs = std::chrono::duration<double>(now - lastTick).count();
                // Never more than half a second at once: a thread that was
                // held up should not try to make up all of it in one go.
                if (secs > 0.5) secs = 0.5;
                owed += secs * rate;
                size_t n = (size_t)owed;
                owed -= (double)n;
                while (n > 0)
                {
                    const size_t c = n < (size_t)kMaxRenderBlock ? n : (size_t)kMaxRenderBlock;
                    m_client->Standby(c);
                    n -= c;
                }
            }
            lastTick = now;

            if (system || now - lastTry >= std::chrono::milliseconds(500))
            {
                lastTry = now;
                const AudioObjectID dev = Resolve(m_id, m_output);
                std::wstring why;
                const bool there = dev != kAudioObjectUnknown && Alive(dev) &&
                                   (!m_wantIn || ChannelCount(dev, true) > 0) &&
                                   (!m_wantOut || ChannelCount(dev, false) > 0);
                if (there && OpenOn(dev, &why))
                {
                    down = false;
                    if (wasLost) LogError(FormatW(L"%s is back.", m_name.c_str()));
                    wasLost = false;
                    lastWhy.clear();
                }
                else if (!why.empty() && why != lastWhy)
                {
                    // Once per reason, not twice a second.
                    LogError(why);
                    lastWhy = why;
                }
            }
        }
        lk.lock();
    }
}

OSStatus DeviceStream::IOProc(AudioObjectID, const AudioTimeStamp*,
                              const AudioBufferList* in, const AudioTimeStamp*,
                              AudioBufferList* out, const AudioTimeStamp*, void* self)
{
    DeviceStream* s = static_cast<DeviceStream*>(self);
    if (!s->m_active.load(std::memory_order_acquire)) return noErr;
    const UInt32 frames = CycleFrames(in, out);
    if (frames) s->m_client->Cycle(in, out, frames);
    return noErr;
}

}  // namespace ca

// ---------------------------------------------------------------------------
// Endpoints, as the rest of FastRoute asks about them
// ---------------------------------------------------------------------------

std::vector<AudioEndpoint> EnumEndpoints(bool render)
{
    std::vector<AudioEndpoint> out;
    const AudioObjectID def = ca::DefaultDevice(render);
    for (AudioObjectID dev : ca::AllDevices())
    {
        // Only devices with something in the direction asked about: a
        // microphone is not an output, however it is plugged in.
        if (ca::ChannelCount(dev, !render) <= 0) continue;

        AudioEndpoint ep;
        ep.id = ca::UIDOf(dev);
        if (ep.id.empty() || ca::IsPrivateUID(ep.id)) continue;

        // A hidden device is one its own driver does not want offered - the
        // halves of somebody else's aggregate, as a rule.
        UInt32 hidden = 0;
        ca::Get(dev, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, &hidden);
        if (hidden) continue;

        ep.name = ca::NameOf(dev);
        ep.isDefault = (dev == def);
        out.push_back(ep);
    }
    return out;
}

unsigned int DeviceForEndpoint(const std::wstring& id, bool render)
{
    const AudioObjectID dev = ca::Resolve(id, render);
    if (dev == kAudioObjectUnknown || ca::ChannelCount(dev, !render) <= 0) return 0;
    return (unsigned int)dev;
}

bool QueryEndpointFormat(const std::wstring& id, bool render, int* rate, int* channels)
{
    const AudioObjectID dev = (AudioObjectID)DeviceForEndpoint(id, render);
    if (dev == kAudioObjectUnknown) return false;
    const double r = ca::NominalRate(dev);
    if (r < 1000.0) return false;
    if (rate) *rate = (int)std::lround(r);
    if (channels) *channels = ca::ChannelCount(dev, !render);
    return true;
}

std::wstring DefaultEndpointId(bool render)
{
    const AudioObjectID dev = ca::DefaultDevice(render);
    if (dev == kAudioObjectUnknown) return std::wstring();
    return ca::UIDOf(dev);
}

std::wstring EndpointNameById(const std::wstring& id, bool render)
{
    (void)render;
    if (id.empty()) return L"System default";
    const AudioObjectID dev = ca::DeviceByUID(id);
    if (dev == kAudioObjectUnknown) return L"";
    return ca::NameOf(dev);
}

bool BlockTypeAvailable(const std::wstring& typeId)
{
    // Application and System Audio blocks are process taps. Everything else
    // is plain Core Audio, or no audio API at all.
    if (typeId == BT_INPUT_APP || typeId == BT_INPUT_SYSTEM) return ProcessTapsAvailable();
    return true;
}
