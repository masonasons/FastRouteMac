#include "audio.h"
#include "cadevice.h"
#include "util.h"

#import <AppKit/AppKit.h>
#include <CoreFoundation/CoreFoundation.h>
#include <time.h>
#include <unistd.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <map>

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
// Finding a block's device, and what it was last seen doing
// ---------------------------------------------------------------------------

std::vector<recovery::PresentDevice> PresentDevices()
{
    std::vector<recovery::PresentDevice> out;
    for (AudioObjectID dev : AllDevices())
    {
        recovery::PresentDevice d;
        d.uid = UIDOf(dev);
        if (d.uid.empty() || IsPrivateUID(d.uid)) continue;
        d.name = NameOf(dev);
        d.ins = ChannelCount(dev, true);
        d.outs = ChannelCount(dev, false);
        UInt32 hidden = 0;
        Get(dev, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, &hidden);
        d.hidden = hidden != 0;
        out.push_back(d);
    }
    return out;
}

namespace {
// Which devices this process's streams have open, and the UID each one's
// block was saved with, so that a stand-in by name never takes another
// block's device (recovery::ChooseDevice).
std::mutex g_openLock;
std::map<const void*, recovery::InUse> g_open;
}

void NoteOpen(const void* who, const std::wstring& uid, const std::wstring& savedUid)
{
    std::lock_guard<std::mutex> g(g_openLock);
    if (uid.empty()) g_open.erase(who);
    else g_open[who] = recovery::InUse{ uid, savedUid };
}

static std::vector<recovery::InUse> OpenNow()
{
    std::lock_guard<std::mutex> g(g_openLock);
    std::vector<recovery::InUse> out;
    for (const auto& kv : g_open) out.push_back(kv.second);
    return out;
}

AudioObjectID FindDevice(const std::wstring& uid, const std::wstring& name, bool output,
                         bool needIn, bool needOut, recovery::Choice* how,
                         std::wstring* foundUid)
{
    recovery::Choice none;
    if (how) *how = none;
    if (foundUid) foundUid->clear();

    // The cheap answers first: the default, or the UID straight off. Only a
    // UID that has gone costs a walk of every device.
    if (uid.empty())
    {
        const AudioObjectID dev = DefaultDevice(output);
        if (dev == kAudioObjectUnknown || !Alive(dev)) return kAudioObjectUnknown;
        if ((needIn && ChannelCount(dev, true) <= 0) || (needOut && ChannelCount(dev, false) <= 0))
            return kAudioObjectUnknown;
        if (how) { how->how = recovery::Match::Default; how->candidates = 1; how->index = 0; }
        if (foundUid) *foundUid = UIDOf(dev);
        return dev;
    }
    const AudioObjectID direct = DeviceByUID(uid);
    if (direct != kAudioObjectUnknown && Alive(direct))
    {
        const bool fits = (!needIn || ChannelCount(direct, true) > 0) &&
                          (!needOut || ChannelCount(direct, false) > 0);
        if (how)
        {
            how->how = fits ? recovery::Match::Exact : recovery::Match::NoChannels;
            how->candidates = 1;
            how->index = 0;
        }
        if (foundUid) *foundUid = uid;
        return fits ? direct : kAudioObjectUnknown;
    }

    const std::vector<recovery::PresentDevice> present = PresentDevices();
    const recovery::Choice c = recovery::ChooseDevice(uid, name, needIn, needOut, present,
                                                      std::wstring(), OpenNow());
    if (how) *how = c;
    if (c.index < 0 || c.how != recovery::Match::ByName) return kAudioObjectUnknown;
    const std::wstring& got = present[(size_t)c.index].uid;
    if (foundUid) *foundUid = got;
    const AudioObjectID dev = DeviceByUID(got);
    return (dev != kAudioObjectUnknown && Alive(dev)) ? dev : kAudioObjectUnknown;
}

namespace {
std::mutex g_rateLock;
std::map<std::wstring, int> g_rateByUid, g_rateByName;
}

int LastKnownRate(const std::wstring& uid, const std::wstring& name)
{
    std::lock_guard<std::mutex> g(g_rateLock);
    auto u = g_rateByUid.find(uid);
    if (!uid.empty() && u != g_rateByUid.end()) return u->second;
    auto n = g_rateByName.find(name);
    if (!name.empty() && n != g_rateByName.end()) return n->second;
    return 0;
}

void NoteRate(const std::wstring& uid, const std::wstring& name, int rate)
{
    if (rate < 4000) return;
    std::lock_guard<std::mutex> g(g_rateLock);
    if (!uid.empty()) g_rateByUid[uid] = rate;
    if (!name.empty()) g_rateByName[name] = rate;
}

// ---------------------------------------------------------------------------
// Sleep and wake
//
// A Mac that sleeps takes its audio devices with it, and they do not always
// come back the way they went: a USB device re-enumerates, a Bluetooth headset
// reconnects later or not at all, and now and then an IOProc that was running
// simply is not called again. Each stream is told when the Mac wakes, and
// checks that it really is running (DeviceStream::Tick).
// ---------------------------------------------------------------------------

namespace {
std::mutex g_wakeLock;
std::map<int, std::function<void()>> g_wake;
int g_wakeNext = 1;
}

int OnWake(std::function<void()> fn)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Delivered on the main thread, where NSWorkspace posts it. All the
        // callbacks do is raise a flag, under a lock that nothing holds for
        // longer than that.
        [[[NSWorkspace sharedWorkspace] notificationCenter]
            addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:nil
                    usingBlock:^(NSNotification*) {
                        std::lock_guard<std::mutex> g(g_wakeLock);
                        for (auto& kv : g_wake) kv.second();
                    }];
    });
    std::lock_guard<std::mutex> g(g_wakeLock);
    const int token = g_wakeNext++;
    g_wake[token] = std::move(fn);
    return token;
}

void CancelWake(int token)
{
    // Under the same lock the notification calls through, so once this has
    // returned the callback is not running and never will again.
    std::lock_guard<std::mutex> g(g_wakeLock);
    g_wake.erase(token);
}

// ---------------------------------------------------------------------------
// DeviceStream
//
// One IOProc, plus a thread that watches it. Core Audio says what has happened
// to a device through property listeners, and those arrive on a dispatch queue
// of our own; all they do is set a flag. The watching thread reads the
// properties and acts, off the audio thread and off the listener's: closing an
// IOProc waits for the cycle in flight, and that is not something to do
// anywhere time matters.
//
// What it watches for, and what it does:
//
//  * the device going away - unplugged, switched off, a Bluetooth headset
//    walking out of range. The IOProc is closed, and the device is looked for
//    whenever the device list changes (and every few seconds besides) by its
//    UID, then by the name the block saved (a USB device plugged into another
//    port comes back under a new UID). The loss is logged once, and the
//    return once. A stream on the system default follows whatever the
//    default now is, and only says anything if there is none.
//  * the device not being there when the session starts. The same: the
//    session runs, the block waits, and the log says so once.
//  * its nominal rate or its channels changing - Audio MIDI Setup, an
//    aggregate edited, a Bluetooth headset switching between its music and
//    its call modes. The client is prepared again, so the conversion at its
//    edge and the channels it reads follow.
//  * the system default changing, for a stream opened on the default: it
//    moves with it, as the Mac's own playback does.
//  * Core Audio's own service restarting, which invalidates every device id
//    there is. Everything is closed and found again from its UID.
//  * the device staying present but no longer calling the IOProc - another
//    application took it in hog mode, a driver hiccup, an IOProc that did not
//    resume after the Mac slept. A watchdog notices no cycles for a while and
//    restarts the IOProc, logging once, and then less and less often.
//  * processor overloads, which are counted and reported at most once a
//    minute.
//
// While the device is away an output that owns the session's clock would
// leave the whole graph stopped - recorders, network sends and every other
// output with it - so the watching thread stands in as the clock until the
// device is back (Client::Standby, paced by recovery::StandbyPacer). Only the
// watching thread ever opens the IOProc or pulls the standby clock, and it
// closes the one before it starts the other, so the graph is never pulled
// from two places at once.
// ---------------------------------------------------------------------------

namespace {

// The watching thread's clock: one that stops while the Mac sleeps
// (CLOCK_UPTIME_RAW, which is mach_absolute_time). steady_clock keeps
// counting through sleep, so on waking the watchdog would see the whole
// night as a device that had stopped calling, and restart every stream - and
// it may tick before NSWorkspace says the Mac has woken. The stand-in clock is
// paced by it too: no audio is owed for time the Mac spent asleep.
uint64_t NowUs() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000ull; }
uint64_t NowMs() { return NowUs() / 1000ull; }

// A clock that does count through sleep, for noticing that it happened
// (recovery::SleepGap), as a second guard beside the one above.
uint64_t SteadyMs()
{
    return (uint64_t)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

void Say(const std::wstring& line)
{
    if (!line.empty()) LogError(line);
}

// How long a running device may go without a cycle before it is restarted. A
// Bluetooth device can take a second or two to start delivering, so this is
// well beyond that; after a wake, devices are given less, because they were
// running before and should simply be running again.
const uint64_t kStallGraceMs = 4000;
const uint64_t kWakeGraceMs = 2500;

// How long a reopen waits after the change that asked for it, so that a
// device in the middle of reconfiguring itself - which says so in several
// notifications - is opened once, settled, rather than several times.
const uint64_t kSettleMs = 150;
// How long a device that has gone is given before the loss is announced.
// Long enough for macOS to pick a new default, so that a block on the default
// moves without a word; short enough that nobody is left wondering.
const uint64_t kLossGraceMs = 300;
const uint64_t kRetryMs = 500;
// How often a device that is not there is looked for when nothing has said
// the device list changed. Looking by name asks Core Audio about every
// device, each a round trip to its server, so it is not done twice a second
// for as long as a device is away: a device appearing changes the list, and
// the list's listener brings the next look forward (Tick). This is only in
// case that notification is ever missed.
const uint64_t kAbsentRetryMs = 5000;

}  // namespace

template <class F>
void DeviceStream::Health(F&& f)
{
    std::wstring line;
    {
        std::lock_guard<std::mutex> g(m_statusLock);
        line = f(m_health);
    }
    Say(line);      // outside the lock: the log takes locks of its own
}

std::wstring DeviceStream::StatusText() const
{
    std::lock_guard<std::mutex> g(m_statusLock);
    return m_health.Status(NowMs());
}

bool DeviceStream::Start(const std::wstring& id, bool output, bool wantIn, bool wantOut,
                         Client* client, std::wstring* err)
{
    Stop();
    m_id = id;
    m_output = output;
    m_wantIn = wantIn;
    m_wantOut = wantOut;
    m_client = client;
    m_stop = m_check = m_systemChanged = m_restarted = m_woke = false;
    m_down = m_pendingLoss = false;
    m_draining = m_drainStale = false;
    m_everOpened = false;
    m_gap.Reset(SteadyMs());
    // Fresh until it has been opened: a device absent at start that appears
    // before the first retry is as new to this session as one found now, so
    // the interface hub may ask it for the session's rate (Fresh()).
    m_fresh = true;
    m_pickSaid.clear();
    m_stallBackoff.Reset();
    m_refuseBackoff.Reset();
    m_overloads.store(0);
    m_overloadsSaid = 0;
    if (!m_queue)
        m_queue = dispatch_queue_create("net.fastroute.device-watch", DISPATCH_QUEUE_SERIAL);
    {
        std::lock_guard<std::mutex> g(m_statusLock);
        m_health = recovery::StreamHealth();
        m_health.Describe(m_savedName.empty() || id.empty() ? std::wstring() : m_savedName,
                          id.empty(), output);
    }

    recovery::Choice how;
    std::wstring uid;
    const AudioObjectID dev = FindDevice(id, m_savedName, output, wantIn, wantOut, &how, &uid);
    const uint64_t now = NowMs();
    if (dev != kAudioObjectUnknown)
    {
        // A device that is here and will not open is said at once, in the
        // box that starting a session shows: that is a setting to change, not
        // something to wait out.
        if (!OpenOn(dev, err)) return false;
        m_fresh = false;
        m_everOpened = true;
        NoteChoice(how, uid);
        Health([&](recovery::StreamHealth& h) {
            h.Describe(m_name, id.empty(), output);
            return h.Opened(now);
        });
        m_stall.Arm(m_cycles.load(), now, kStallGraceMs);
    }
    else
    {
        // Not here. The session starts anyway and the block waits for it:
        // a USB interface still waking up at login, or a headset not yet
        // connected, should not stop everything else in the session.
        m_down = true;
        m_pacer.Start(NowUs(), m_client->StandbyRate());
        m_nextTry = now + kAbsentRetryMs;
        if (how.how == recovery::Match::NoChannels)
        {
            const std::wstring name = NameOf(DeviceByUID(id));
            Health([&](recovery::StreamHealth& h) {
                h.Describe(name, false, output);
                return h.Refused(FormatW(L"%s has no %s channels at the moment; waiting "
                                         L"for them.", name.c_str(),
                                         wantOut ? L"output" : L"input"));
            });
        }
        else
            Health([](recovery::StreamHealth& h) { return h.AbsentAtStart(); });
    }

    // Listened to for the life of the stream, not of one open: these are how
    // a device that has gone is noticed coming back.
    DeviceStream* self = this;
    m_sysListener = ^(UInt32 n, const AudioObjectPropertyAddress* a) {
        bool restarted = false;
        for (UInt32 i = 0; i < n; ++i)
            if (a[i].mSelector == kAudioHardwarePropertyServiceRestarted) restarted = true;
        self->Poke(false, true, restarted, false);
    };
    Listen(true);
    m_wakeToken = OnWake([self] { self->Poke(false, false, false, true); });

    m_started = true;
    m_thread = std::thread([this] { Supervise(); });
    return true;
}

// The system object's listeners: the device list, the default in this
// stream's direction, and the service restarting.
void DeviceStream::Listen(bool on)
{
    if (!m_sysListener) return;
    const AudioObjectPropertyAddress sys[3] = {
        { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
          kAudioObjectPropertyElementMain },
        { m_output ? kAudioHardwarePropertyDefaultOutputDevice
                   : kAudioHardwarePropertyDefaultInputDevice,
          kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
        { kAudioHardwarePropertyServiceRestarted, kAudioObjectPropertyScopeGlobal,
          kAudioObjectPropertyElementMain },
    };
    for (const AudioObjectPropertyAddress& a : sys)
    {
        if (on)
            AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, m_queue,
                                                m_sysListener);
        else
            AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &a, m_queue,
                                                   m_sysListener);
    }
}

void DeviceStream::Stop()
{
    if (m_started)
    {
        // Wake first: once this returns, nothing from outside can poke.
        CancelWake(m_wakeToken);
        m_wakeToken = 0;
        {
            std::lock_guard<std::mutex> g(m_lock);
            m_stop = true;
        }
        m_cv.notify_all();
        if (m_thread.joinable()) m_thread.join();
        Listen(false);
        m_sysListener = nullptr;
        m_started = false;
    }
    // Stops the IOProc, destroys it, takes the device's listeners off and
    // drains the listener queue, in that order - so no IOProc and no listener
    // can still be running once this returns. It waits for a cycle in flight
    // however long that takes: the client is destroyed after this, and a
    // cycle still inside it would be using freed memory. (One left over from
    // a stall the watching thread was still draining is finished off here.)
    Close(true, m_drainStale);
    m_draining = m_drainStale = false;
    std::lock_guard<std::mutex> g(m_statusLock);
    m_health = recovery::StreamHealth();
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

namespace {
// What a device's own listener watches. The overload is only counted.
const AudioObjectPropertyAddress kDeviceWatch[5] = {
    { kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain },
    { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain },
    { kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput,
      kAudioObjectPropertyElementMain },
    { kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput,
      kAudioObjectPropertyElementMain },
    { kAudioDeviceProcessorOverload, kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain },
};
}  // namespace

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
    m_openUid = UIDOf(dev);
    m_openRate = NominalRate(dev);
    m_openIns = ChannelCount(dev, true);
    m_openOuts = ChannelCount(dev, false);
    NoteRate(m_openUid, m_name, (int)std::lround(m_openRate));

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

    // Listeners only raise a flag; the watching thread reads the device.
    // Reading properties inside a listener is allowed, but anything slow
    // there holds up every other listener on the queue.
    DeviceStream* self = this;
    m_devListener = ^(UInt32 n, const AudioObjectPropertyAddress* a) {
        bool other = false;
        for (UInt32 i = 0; i < n; ++i)
        {
            if (a[i].mSelector == kAudioDeviceProcessorOverload) self->m_overloads.fetch_add(1);
            else other = true;
        }
        if (other) self->Poke(true, false, false, false);
    };
    for (const AudioObjectPropertyAddress& a : kDeviceWatch)
        AudioObjectAddPropertyListenerBlock(dev, &a, m_queue, m_devListener);

    m_dev.store(dev);
    m_active.store(true);
    st = AudioDeviceStart(dev, m_proc);
    if (st != noErr)
    {
        Close(true, false);
        if (err) *err = FormatW(L"%s could not be started (%s).", m_name.c_str(),
                                OSStatusText(st).c_str());
        return false;
    }
    NoteOpen(this, m_openUid, m_id);
    return true;
}

bool DeviceStream::Close(bool wait, bool stale)
{
    // The IOProc checks this on the way in and raises m_inCycle first, so
    // once it is seen clear after this store, no cycle is inside the client
    // and none will enter it. AudioDeviceStop waits for the cycle in flight
    // on a live device anyway; this also covers a device that is dying,
    // where the stop can fail and return at once with a cycle still running.
    //
    // Nothing goes on until it is clear: what comes next is the standby clock
    // pulling the graph and Prepare rebuilding the client's buffers, and
    // either under a cycle still inside the client would be pulling the graph
    // twice or freeing what it is using. Without `wait`, a cycle still there
    // after half a second leaves the stream closing, and the watching thread
    // looks again on its next tick (m_draining) rather than going on.
    m_active.store(false);
    for (int i = 0; m_inCycle.load(); ++i)
    {
        if (!wait && i >= 500) return false;
        SleepMs(1);
    }
    if (m_proc)
    {
        // On a device that has already gone both calls fail, which is fine:
        // there is no cycle. After Core Audio's service has restarted
        // (`stale`) they are not made at all: the ids belonged to the old
        // service, and the new one may have given the same numbers to
        // somebody else's device.
        if (!stale)
        {
            AudioDeviceStop(m_procDev, m_proc);
            AudioDeviceDestroyIOProcID(m_procDev, m_proc);
        }
        m_proc = nullptr;
    }
    if (m_devListener)
    {
        if (!stale)
            for (const AudioObjectPropertyAddress& a : kDeviceWatch)
                AudioObjectRemovePropertyListenerBlock(m_procDev, &a, m_queue, m_devListener);
        m_devListener = nullptr;
    }
    // A listener already running on the queue finishes before this returns,
    // so none can be left holding a stale idea of the device.
    if (m_queue) dispatch_sync(m_queue, ^{});
    m_procDev = kAudioObjectUnknown;
    m_dev.store(kAudioObjectUnknown);
    NoteOpen(this, std::wstring(), std::wstring());
    return true;
}

void DeviceStream::Poke(bool check, bool system, bool restarted, bool woke)
{
    {
        std::lock_guard<std::mutex> g(m_lock);
        m_check = m_check || check;
        m_systemChanged = m_systemChanged || system;
        m_restarted = m_restarted || restarted;
        m_woke = m_woke || woke;
    }
    m_cv.notify_all();
}

void DeviceStream::Supervise()
{
    std::unique_lock<std::mutex> lk(m_lock);
    while (!m_stop)
    {
        // Every five milliseconds while standing in for a clock, which keeps
        // what each pull hands the graph near a device's own cycle. A stream
        // that is down and clocks nothing (an input, say) sleeps until its
        // next look is due: a device appearing wakes it anyway, through the
        // device list's listener. Open, twice a second, for the watchdog and
        // in case a device died without any listener hearing of it.
        uint64_t waitMs = 500;
        if (m_draining) waitMs = 10;
        else if (m_down && m_pacer.Rate() > 0) waitMs = 5;
        else if (m_down)
        {
            const uint64_t now = NowMs();
            waitMs = m_nextTry > now ? m_nextTry - now : 1;
        }
        m_cv.wait_for(lk, std::chrono::milliseconds(waitMs));
        if (m_stop) break;
        const bool check = m_check, system = m_systemChanged;
        const bool restarted = m_restarted, woke = m_woke;
        m_check = m_systemChanged = m_restarted = m_woke = false;
        lk.unlock();
        Tick(check, system, restarted, woke);
        lk.lock();
    }
}

void DeviceStream::GoDown(Down why, uint64_t nowMs)
{
    const bool stale = why == Down::Restart;
    if (!Close(false, stale))
    {
        m_draining = true;
        m_drainStale = stale;
    }
    m_down = true;
    m_pacer.Start(NowUs(), m_client->StandbyRate());
    m_stall.Disarm();
    switch (why)
    {
    case Down::Lost:
    case Down::Restart:
        // Not announced yet: the first look decides. A device id gone stale
        // under a service restart, or a default that macOS replaces at once,
        // comes straight back without anybody needing to hear of it.
        m_pendingLoss = true;
        m_fresh = true;
        m_nextTry = nowMs + (why == Down::Lost ? kLossGraceMs : kSettleMs);
        break;
    case Down::Reopen:
        Health([](recovery::StreamHealth& h) { return h.Reopening(); });
        m_fresh = false;
        m_nextTry = nowMs + kSettleMs;
        break;
    case Down::Stall:
        m_fresh = false;
        m_nextTry = nowMs + m_stallBackoff.Next();
        break;
    }
}

void DeviceStream::NoteChoice(const recovery::Choice& how, const std::wstring& uid)
{
    // A stand-in by name is worth one line - it is not the device the block
    // was saved with - and two of the same name are worth saying which.
    if (how.how != recovery::Match::ByName || uid == m_pickSaid) return;
    m_pickSaid = uid;
    if (how.candidates > 1)
        LogError(FormatW(L"The device this block was set to is not connected, and %d "
                         L"connected devices are called %s. Using the one whose ID is %s.",
                         how.candidates, m_savedName.c_str(), uid.c_str()));
    else
        LogError(FormatW(L"%s is connected under a different ID from the one this block "
                         L"was set to - plugged into another port, most likely. Using it.",
                         m_savedName.c_str()));
}

void DeviceStream::TryReopen(uint64_t nowMs)
{
    m_nextTry = nowMs + kRetryMs;
    recovery::Choice how;
    std::wstring uid;
    const AudioObjectID dev = FindDevice(m_id, m_savedName, m_output, m_wantIn, m_wantOut,
                                         &how, &uid);
    if (dev == kAudioObjectUnknown)
    {
        if (how.how == recovery::Match::NoChannels)
        {
            const std::wstring name = NameOf(DeviceByUID(m_id));
            Health([&](recovery::StreamHealth& h) {
                return h.Refused(FormatW(L"%s has no %s channels at the moment; waiting "
                                         L"for them.", name.c_str(),
                                         m_wantOut ? L"output" : L"input"));
            });
        }
        else
        {
            // Gone, and staying gone: now it is said. A stream that was
            // only being reopened and finds nothing has lost it too.
            Health([](recovery::StreamHealth& h) { return h.Lost(); });
        }
        m_pendingLoss = false;
        m_fresh = true;     // whatever comes back next has come back
        m_nextTry = nowMs + kAbsentRetryMs;
        return;
    }

    std::wstring why;
    if (OpenOn(dev, &why))
    {
        m_down = false;
        m_pendingLoss = false;
        m_fresh = false;
        m_everOpened = true;
        m_refuseBackoff.Reset();
        NoteChoice(how, uid);
        Health([&](recovery::StreamHealth& h) {
            h.Describe(m_name, m_id.empty(), m_output);
            return h.Opened(nowMs);
        });
        m_stall.Arm(m_cycles.load(), nowMs, kStallGraceMs);
        return;
    }
    // Here, and will not open. Said once per reason, and tried again less and
    // less often: what will not open now seldom opens half a second later.
    m_pendingLoss = false;
    m_nextTry = nowMs + m_refuseBackoff.Next();
    const std::wstring name = NameOf(dev);
    Health([&](recovery::StreamHealth& h) {
        h.Describe(name, m_id.empty(), m_output);
        return h.Refused(why.empty() ? FormatW(L"%s could not be opened.", name.c_str()) : why);
    });
}

void DeviceStream::Tick(bool check, bool system, bool restarted, bool woke)
{
    const uint64_t now = NowMs();
    // A long gap since the last tick is the Mac having slept, whether or not
    // NSWorkspace has said so yet: nothing is judged from that stretch.
    if (m_gap.Slept(SteadyMs())) woke = true;

    if (restarted)
    {
        // Every device id there was is now meaningless. The listeners on the
        // system object are put back as well: the system object is the one
        // id that survives, but nothing promises its listeners do, and
        // adding them again costs nothing.
        Listen(false);
        Listen(true);
        if (m_draining) m_drainStale = true;
        if (!m_down) GoDown(Down::Restart, now);
        else m_nextTry = now + kSettleMs;
    }

    if (m_draining)
    {
        // A cycle was still inside the client when the IOProc was closed.
        // Until it has left, nothing may pull the graph or prepare the client.
        if (m_inCycle.load()) return;
        Close(true, m_drainStale);
        m_draining = m_drainStale = false;
        m_pacer.Start(NowUs(), m_client->StandbyRate());
    }

    if (!m_down)
    {
        const AudioObjectID dev = m_dev.load();
        if (!Alive(dev))
            GoDown(Down::Lost, now);
        else if (check || system || woke)
        {
            // Something about the device or the system changed. Whether it
            // matters to this stream is decided here rather than in the
            // listener: a new rate or new channels mean the client has to be
            // prepared again; a new default moves a stream on the default; and
            // a stream standing in by name moves back to the device it was
            // saved with when that comes back.
            bool reopen = NominalRate(dev) != m_openRate ||
                          ChannelCount(dev, true) != m_openIns ||
                          ChannelCount(dev, false) != m_openOuts;
            if (m_id.empty() && DefaultDevice(m_output) != dev) reopen = true;
            if (!m_id.empty() && m_openUid != m_id)
            {
                const AudioObjectID saved = DeviceByUID(m_id);
                if (saved != kAudioObjectUnknown && saved != dev && Alive(saved)) reopen = true;
            }
            if (reopen) GoDown(Down::Reopen, now);
        }
    }

    if (!m_down)
    {
        if (woke) m_stall.Arm(m_cycles.load(), now, kWakeGraceMs);
        if (m_stall.Stalled(m_cycles.load(), now))
        {
            // Present, started, and not being called. Somebody holding the
            // device in hog mode is the one cause worth naming, because it is
            // the one somebody can do something about.
            std::wstring detail;
            pid_t hog = -1;
            if (Get(m_dev.load(), kAudioDevicePropertyHogMode, kAudioObjectPropertyScopeGlobal,
                    &hog) && hog != -1 && hog != getpid())
                detail = L" (another application has it in exclusive use)";
            Health([&](recovery::StreamHealth& h) { return h.Stalled(detail); });
            GoDown(Down::Stall, now);
        }
        else if (m_stall.Flowing())
        {
            Health([](recovery::StreamHealth& h) { return h.Flowing(); });
            // Running steadily again: the next stall starts the backoff over.
            if (m_stall.FlowingFor(now) > 10000) m_stallBackoff.Reset();
        }

        const unsigned over = m_overloads.load();
        if (over != m_overloadsSaid && m_overloadLog.Allow(now))
        {
            LogError(FormatW(L"%s reported %u processing overload%s: the audio thread did "
                             L"not finish in time, which is heard as a click. A larger "
                             L"buffer, or fewer effects, would help.", m_name.c_str(),
                             over - m_overloadsSaid, over - m_overloadsSaid == 1 ? L"" : L"s"));
            m_overloadsSaid = over;
        }
        return;
    }

    // Down. Stand in for the clock, if this stream is one.
    size_t n = m_pacer.Due(NowUs());
    while (n > 0)
    {
        const size_t c = n < (size_t)kMaxRenderBlock ? n : (size_t)kMaxRenderBlock;
        m_client->Standby(c);
        n -= c;
    }

    // A change in the device list is worth a look at once (after letting a
    // device that has just appeared settle); otherwise at the next try.
    if (system && m_nextTry > now + kSettleMs && !m_pendingLoss) m_nextTry = now + kSettleMs;
    if (now >= m_nextTry) TryReopen(now);
}

OSStatus DeviceStream::IOProc(AudioObjectID, const AudioTimeStamp*,
                              const AudioBufferList* in, const AudioTimeStamp*,
                              AudioBufferList* out, const AudioTimeStamp*, void* self)
{
    DeviceStream* s = static_cast<DeviceStream*>(self);
    // Raised before m_active is read, so Close, which clears m_active and
    // then waits for this to fall, can never miss a cycle on its way in.
    s->m_inCycle.store(1);
    if (s->m_active.load())
    {
        s->m_cycles.fetch_add(1, std::memory_order_relaxed);
        const UInt32 frames = CycleFrames(in, out);
        if (frames) s->m_client->Cycle(in, out, frames);
    }
    s->m_inCycle.store(0);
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

namespace {
std::mutex g_watchLock;
std::map<int, std::function<void()>> g_watchers;
int g_watchNext = 1;
}

int WatchDevices(std::function<void()> fn)
{
    // One listener for the process, put on the first time anybody asks and
    // left on: it costs nothing while nobody is watching, and a listener
    // taken off and put back as windows come and go is a listener that can
    // miss the change it was put back for.
    static dispatch_once_t once;
    static dispatch_queue_t q;
    static AudioObjectPropertyListenerBlock b;
    static void (^listen)(bool);
    dispatch_once(&once, ^{
        q = dispatch_queue_create("net.fastroute.device-list", DISPATCH_QUEUE_SERIAL);
        listen = ^(bool on) {
            const AudioObjectPropertySelector sels[4] = {
                kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
                kAudioHardwarePropertyDefaultOutputDevice,
                kAudioHardwarePropertyServiceRestarted };
            for (AudioObjectPropertySelector s : sels)
            {
                AudioObjectPropertyAddress a = { s, kAudioObjectPropertyScopeGlobal,
                                                 kAudioObjectPropertyElementMain };
                if (on) AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, q, b);
                else AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &a, q, b);
            }
        };
        b = ^(UInt32 n, const AudioObjectPropertyAddress* addrs) {
            // Under the lock, so UnwatchDevices returning means the watcher
            // is not being called. Each one only posts itself elsewhere.
            {
                std::lock_guard<std::mutex> g(g_watchLock);
                for (auto& kv : g_watchers) kv.second();
            }
            // After a service restart the listeners are put back, as every
            // device stream puts back its own: nothing promises they
            // survived. From another queue, not from inside this listener.
            for (UInt32 i = 0; i < n; ++i)
                if (addrs[i].mSelector == kAudioHardwarePropertyServiceRestarted)
                {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        listen(false);
                        listen(true);
                    });
                    break;
                }
        };
        listen(true);
    });
    std::lock_guard<std::mutex> g(g_watchLock);
    const int token = g_watchNext++;
    g_watchers[token] = std::move(fn);
    return token;
}

void UnwatchDevices(int token)
{
    std::lock_guard<std::mutex> g(g_watchLock);
    g_watchers.erase(token);
}

int ClockRateFor(const std::wstring& id, const std::wstring& name)
{
    const AudioObjectID dev = ca::FindDevice(id, name, true, false, true);
    if (dev != kAudioObjectUnknown)
    {
        const int r = (int)std::lround(ca::NominalRate(dev));
        if (r >= 4000) return r;
    }
    // Not here. What it ran at the last time this FastRoute saw it is the
    // best guess at what it will come back at, so the conversion at its edge
    // has nothing to do when it does.
    if (!id.empty()) return ca::LastKnownRate(id, name);
    return 0;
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
