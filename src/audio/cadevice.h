#pragma once
// ---------------------------------------------------------------------------
// Core Audio, as devices.mm, capture.mm and interface.mm share it
//
// Private to those three files and their harnesses: nothing else includes
// this. The harnesses are plain C++ and use only the property helpers and the
// converters; DeviceStream holds dispatch objects, which ARC manages in the
// Objective-C++ files that create one.
//
// Three things live here. A handful of property helpers, because the Core
// Audio property API is one function with five arguments and every call site
// would otherwise spell them all out. Two small rate converters that are safe
// on the audio thread, unlike the Converter in resample.h, which grows a
// vector as it goes. And DeviceStream, which is one IOProc on one device plus
// the watching that keeps it honest: a device that is unplugged, reclocked, or
// stops being the system default is noticed, reported, and reopened when it
// can be, and an output that was the session's clock keeps the clock going
// while it is away.
// ---------------------------------------------------------------------------
#include "audio.h"

#include <CoreAudio/CoreAudio.h>
#include <dispatch/dispatch.h>
#include <speex/speex_resampler.h>

#include <atomic>
#include <cstring>
#include <condition_variable>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace ca {

// --- properties ------------------------------------------------------------

bool GetProp(AudioObjectID obj, AudioObjectPropertySelector sel,
             AudioObjectPropertyScope scope, UInt32 size, void* data,
             AudioObjectPropertyElement element = kAudioObjectPropertyElementMain);

template <class T>
bool Get(AudioObjectID obj, AudioObjectPropertySelector sel,
         AudioObjectPropertyScope scope, T* out,
         AudioObjectPropertyElement element = kAudioObjectPropertyElementMain)
{
    return GetProp(obj, sel, scope, (UInt32)sizeof(T), out, element);
}

// A CFString property, converted. Empty when the object has none.
std::wstring StringProp(AudioObjectID obj, AudioObjectPropertySelector sel,
                        AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal,
                        AudioObjectPropertyElement element = kAudioObjectPropertyElementMain);

inline AudioObjectPropertyScope ScopeFor(bool input)
{
    return input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
}

std::vector<AudioObjectID> AllDevices();
AudioObjectID DefaultDevice(bool output);
// The live device with this UID, or kAudioObjectUnknown.
AudioObjectID DeviceByUID(const std::wstring& uid);
// A UID, or a device for an endpoint id ("" is the default in that direction).
AudioObjectID Resolve(const std::wstring& id, bool output);
std::wstring UIDOf(AudioObjectID dev);
std::wstring NameOf(AudioObjectID dev);
// The taps area's private aggregates, which are plumbing and never a choice.
bool IsPrivateUID(const std::wstring& uid);
int    ChannelCount(AudioObjectID dev, bool input);
double NominalRate(AudioObjectID dev);
bool   Alive(AudioObjectID dev);
UInt32 BufferFrameSize(AudioObjectID dev);

// Asks for a short I/O cycle on `dev` for this process: about 5 ms (256
// frames at 48 kHz), within what the device allows. The Core Audio default is
// usually 512 frames, nearly 11 ms, at every device a session passes through -
// in, out, and again at the next output - which is latency nobody chose. The
// setting is per process: other applications on the device keep their own,
// and the device runs at the smallest any of them asked for. Not used for the
// Audio Interface blocks, whose buffer size is the user's to set.
void RequestLowLatency(AudioObjectID dev);
// Frames between the IOProc and the converter at the device's edge, in that
// direction: the safety offset, the device's own latency and its first
// stream's. What a buffer frame size alone leaves out.
UInt32 EdgeLatencyFrames(AudioObjectID dev, bool input);
// "Analog 3", or "Input 3" when the device does not name its channels.
std::wstring ChannelName(AudioObjectID dev, bool input, int channel);

// Sets the nominal rate and waits for the device to report it, since the
// change is asynchronous. False, with a reason, if the device will not.
bool SetNominalRate(AudioObjectID dev, int rate, std::wstring* err);

// --- where a channel is in an IOProc's buffers -------------------------------
//
// An IOProc is handed one AudioBuffer per stream, each interleaved within
// itself. A channel number counts across all of them, so the third channel of
// a device with two stereo streams is the first channel of the second buffer.
struct ChannelSpot
{
    int buffer = -1;
    int offset = 0;
    int stride = 0;     // channels in that buffer
};

struct Layout
{
    std::vector<ChannelSpot> ch;
    int Channels() const { return (int)ch.size(); }
};

// The layout in one direction. Refuses a device whose IOProc format is not
// 32 bit float, which on macOS means a driver doing something very unusual:
// the HAL presents every ordinary device as float.
bool LayoutOf(AudioObjectID dev, bool input, Layout* out, std::wstring* err);

// The samples of one channel in this cycle's buffers, or null if the buffer
// list is not the shape the layout says - a device reconfigured under a
// running IOProc, which is treated as silence for the cycle rather than read.
inline const float* ChannelData(const AudioBufferList* list, const ChannelSpot& s,
                                UInt32 frames)
{
    if (!list || s.buffer < 0 || (UInt32)s.buffer >= list->mNumberBuffers) return nullptr;
    const AudioBuffer& b = list->mBuffers[s.buffer];
    if ((int)b.mNumberChannels != s.stride || !b.mData) return nullptr;
    if (b.mDataByteSize < frames * (UInt32)s.stride * sizeof(float)) return nullptr;
    return static_cast<const float*>(b.mData) + s.offset;
}

inline float* ChannelData(AudioBufferList* list, const ChannelSpot& s, UInt32 frames)
{
    return const_cast<float*>(
        ChannelData(static_cast<const AudioBufferList*>(list), s, frames));
}

inline void ZeroBuffers(AudioBufferList* list)
{
    if (!list) return;
    for (UInt32 i = 0; i < list->mNumberBuffers; ++i)
        if (list->mBuffers[i].mData)
            memset(list->mBuffers[i].mData, 0, list->mBuffers[i].mDataByteSize);
}

// Frames in this cycle, from the first buffer on either side that is really
// there. A stream switched off for this IOProc (an output on a device whose
// input is being captured, say) can still appear in the list with no data and
// no size, and taking the frame count from it would make every cycle empty.
inline UInt32 CycleFrames(const AudioBufferList* in, const AudioBufferList* out)
{
    const AudioBufferList* l[2] = { out, in };
    for (const AudioBufferList* list : l)
    {
        if (!list) continue;
        for (UInt32 i = 0; i < list->mNumberBuffers; ++i)
        {
            const AudioBuffer& b = list->mBuffers[i];
            if (!b.mData || b.mDataByteSize == 0 || b.mNumberChannels == 0) continue;
            return b.mDataByteSize / (b.mNumberChannels * (UInt32)sizeof(float));
        }
    }
    return 0;
}

// --- rate conversion that is safe on the audio thread ------------------------
//
// speex, as everywhere else in FastRoute, but with every buffer allocated in
// Prepare and the work cut into pieces that fit them, so no call on the audio
// thread can allocate.

// A device delivers, and its audio is converted on the way into a ring.
class PushResampler
{
public:
    ~PushResampler() { Reset(); }
    bool Prepare(int rateIn, int rateOut);
    void Reset();
    bool Engaged() const { return m_res != nullptr; }

    template <class Sink>
    void Push(const float* in, size_t frames, Sink&& sink)
    {
        if (!m_res) { sink(in, frames); return; }
        while (frames > 0)
        {
            const size_t n = frames < kChunk ? frames : kChunk;
            spx_uint32_t inLen = (spx_uint32_t)n;
            spx_uint32_t outLen = (spx_uint32_t)(m_out.size() / kChannels);
            speex_resampler_process_interleaved_float(m_res, in, &inLen,
                                                      m_out.data(), &outLen);
            if (outLen) sink(m_out.data(), (size_t)outLen);
            if (inLen == 0) break;          // cannot happen with room to spare
            in += (size_t)inLen * kChannels;
            frames -= inLen;
        }
    }

private:
    static const size_t kChunk = 1024;
    SpeexResamplerState* m_res = nullptr;
    std::vector<float> m_out;
};

// A device asks, and the audio it is given is converted on the way out of
// whatever produces it. Keeps what one conversion made beyond what was asked
// for, so the next cycle starts with it.
class PullResampler
{
public:
    ~PullResampler() { Reset(); }
    bool Prepare(int rateIn, int rateOut);
    void Reset();
    bool Engaged() const { return m_res != nullptr; }

    // `produce(float* dst, size_t frames)` fills that many frames at the
    // input rate. `out` gets exactly `frames` frames at the output rate.
    template <class Produce>
    void Pull(float* out, size_t frames, Produce&& produce)
    {
        if (!m_res) { produce(out, frames); return; }
        size_t done = 0;
        int dry = 0;
        while (done < frames)
        {
            if (m_have > 0)
            {
                size_t take = frames - done;
                if (take > m_have) take = m_have;
                memcpy(out + done * kChannels, m_fifo.data() + m_at * kChannels,
                       take * kChannels * sizeof(float));
                m_at += take;
                m_have -= take;
                done += take;
                continue;
            }
            // Enough input for what is still wanted, plus a frame for the
            // filter's own rounding, and no more than the buffers hold.
            size_t want = (size_t)((double)(frames - done) * m_in / m_outRate) + 2;
            if (want > kChunk) want = kChunk;
            produce(m_inBuf.data(), want);
            spx_uint32_t inLen = (spx_uint32_t)want;
            spx_uint32_t outLen = (spx_uint32_t)(m_fifo.size() / kChannels);
            speex_resampler_process_interleaved_float(m_res, m_inBuf.data(), &inLen,
                                                      m_fifo.data(), &outLen);
            m_at = 0;
            m_have = outLen;
            // The filter swallows its own length before it hands anything
            // back, so the first pulls can come up empty. Past a few of those
            // in a row something is wrong, and silence is the safe answer.
            if (outLen == 0 && ++dry > 8)
            {
                memset(out + done * kChannels, 0, (frames - done) * kChannels * sizeof(float));
                return;
            }
        }
    }

private:
    static const size_t kChunk = 1024;
    SpeexResamplerState* m_res = nullptr;
    int m_in = 0, m_outRate = 0;
    std::vector<float> m_inBuf, m_fifo;
    size_t m_at = 0, m_have = 0;
};

// --- one IOProc on one device, watched ----------------------------------------
class DeviceStream
{
public:
    class Client
    {
    public:
        virtual ~Client() {}
        // Off the audio thread, with no IOProc running: get ready for this
        // device - its layout, its rate, any conversion. Called on every
        // (re)open. False leaves the stream closed, and `why` says why.
        virtual bool Prepare(AudioObjectID dev, std::wstring* why) = 0;
        // The IOProc. Real time: no allocation, no locks anything else holds
        // for long, no Objective-C.
        virtual void Cycle(const AudioBufferList* in, AudioBufferList* out,
                           UInt32 frames) = 0;
        // While the device is away, this much time has passed at
        // StandbyRate(). An output that is the session's clock pulls the
        // graph here so recorders, other outputs and the network keep going.
        virtual int  StandbyRate() { return 0; }
        virtual void Standby(size_t frames) { (void)frames; }
    };

    DeviceStream() {}
    ~DeviceStream() { Stop(); }
    DeviceStream(const DeviceStream&) = delete;
    DeviceStream& operator=(const DeviceStream&) = delete;

    // `id` is a device UID, or "" for the system default output (`output`)
    // or input - in which case the stream follows the default as it changes.
    // `wantIn` and `wantOut` say which halves of the device the IOProc uses.
    // The other half is switched off for this IOProc, which matters more than
    // it looks: an output on an interface that also has inputs would
    // otherwise be reading the microphone, and asking for the permission to.
    bool Start(const std::wstring& id, bool output, bool wantIn, bool wantOut,
               Client* client, std::wstring* err);
    // Whether opening the device asks for a short I/O cycle (RequestLowLatency).
    // On by default; the Audio Interface blocks turn it off, since their
    // buffer size is a setting of their own. Set before Start.
    void SetLowLatency(bool on) { m_lowLatency = on; }
    void Stop();

    // The device the IOProc is on now; kAudioObjectUnknown while it is away.
    AudioObjectID Device() const { return m_dev.load(); }
    bool Open() const { return m_dev.load() != kAudioObjectUnknown; }

private:
    bool OpenOn(AudioObjectID dev, std::wstring* err);
    void Close();
    void Supervise();
    void Poke(bool lost, bool reopen, bool system);
    void DeviceChanged();
    void SystemChanged();
    void SwitchOff(AudioObjectID dev, bool input);
    static OSStatus IOProc(AudioObjectID dev, const AudioTimeStamp* now,
                           const AudioBufferList* in, const AudioTimeStamp* inTime,
                           AudioBufferList* out, const AudioTimeStamp* outTime,
                           void* self);

    std::wstring m_id;
    bool m_output = true;
    bool m_wantIn = false, m_wantOut = true;
    bool m_lowLatency = true;
    Client* m_client = nullptr;
    std::wstring m_name;            // for the log, kept from the last open
    std::atomic<double> m_openRate{ 0.0 };

    std::atomic<AudioObjectID> m_dev{ kAudioObjectUnknown };
    AudioDeviceIOProcID m_proc = nullptr;
    AudioObjectID m_procDev = kAudioObjectUnknown;
    std::atomic<bool> m_active{ false };

    std::thread m_thread;
    std::mutex m_lock;              // the flags below, and nothing else
    std::condition_variable m_cv;
    bool m_stop = false, m_lost = false, m_reopen = false, m_systemChanged = false;
    bool m_started = false;

    dispatch_queue_t m_queue = nullptr;
    AudioObjectPropertyListenerBlock m_devListener = nullptr;
    AudioObjectPropertyListenerBlock m_sysListener = nullptr;
};

}  // namespace ca
