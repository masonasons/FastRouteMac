#include "audio.h"
#include "cadevice.h"
#include "util.h"

#include <algorithm>
#include <cmath>

// ---------------------------------------------------------------------------
// Device capture and the device renderer
//
// The Core Audio half of the Windows capture.cpp. The ring, which every
// capture in FastRoute reads through, is carried over from it unchanged; the
// process loopback captures that lived beside it are process taps here and
// belong to the taps area.
//
// The one real difference in shape is that Core Audio is a pull model all the
// way through. WASAPI handed out a buffer and left FastRoute to decide how
// full to keep it, which is what FillPolicy (audio.h) exists to judge. A Core
// Audio IOProc is called by the HAL when the device wants a buffer, for
// exactly the frames it wants, and how far ahead of the hardware that happens
// is the device's buffer frame size and safety offset - decided by the HAL,
// not by us. There is no padding to read and no fill level to choose, so
// FillPolicy has nothing to do here and is not used.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Ring buffer
// ---------------------------------------------------------------------------

void Ring::Write(const float* src, size_t frames)
{
    std::lock_guard<std::mutex> g(m_lock);

    // Once per call, not once per frame.
    //
    // This counted a glitch for every frame it had to drop, so one burst
    // arriving after a stall - which is a single event, and the ordinary shape
    // of a network catching up - was counted in the hundreds. That mattered
    // for more than the tally: the drift correction latches on at five
    // glitches, so a single overflow of five frames turned the resampler on
    // for the life of the stream, after which the pitch rode the buffer depth.
    // Twelve seconds of a stalling link was reporting three and a half
    // thousand glitches for six stalls.
    bool dropped = false;

    for (size_t i = 0; i < frames; ++i)
    {
        // Past the backlog ceiling the oldest frame goes. This is an emergency
        // valve, not an operating mechanism: reaching it means audio is being
        // discarded, and the newest is the audio worth keeping.
        if (m_count >= m_maxBacklog)
        {
            dropped = true;
            while (m_count >= m_maxBacklog)
            {
                m_read = (m_read + 1) % m_frames;
                --m_count;
            }
        }
        float* dst = &m_buf[m_write * kChannels];
        for (int c = 0; c < kChannels; ++c) dst[c] = src[i * kChannels + c];
        m_write = (m_write + 1) % m_frames;
        ++m_count;
    }

    if (dropped) m_glitches.fetch_add(1);
    m_framesIn.fetch_add(frames);
}

void Ring::PrimeSilence(size_t frames)
{
    std::lock_guard<std::mutex> g(m_lock);
    for (size_t i = 0; i < frames && m_count < m_maxBacklog; ++i)
    {
        float* dst = &m_buf[m_write * kChannels];
        for (int c = 0; c < kChannels; ++c) dst[c] = 0.0f;
        m_write = (m_write + 1) % m_frames;
        ++m_count;
    }
}

// How far the drift correction is allowed to go, and how hard it pulls.
//
// A quarter of one percent is about four cents, which is not audible as pitch;
// the gain is scaled so that a depth error of one whole buffer asks for just
// about all of that and anything smaller asks for proportionally less. A
// correction that saturates would be a correction that oscillates.
static const double kMaxDriftRatio = 0.0025;
static const double kDepthGain = 0.0004;

// Catmull-Rom through p1..p2, with p0 and p3 as the surrounding points. At
// x == 0 it returns p1 exactly, so a ratio of 1.0 with no accumulated
// fraction is bit-for-bit passthrough.
static inline float Interp(float p0, float p1, float p2, float p3, double x)
{
    double a = 2.0 * p1;
    double b = p2 - p0;
    double c = 2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3;
    double d = 3.0 * (p1 - p2) + p3 - p0;
    return (float)(0.5 * (a + x * (b + x * (c + x * d))));
}

size_t Ring::Read(float* dst, size_t frames)
{
    std::lock_guard<std::mutex> g(m_lock);
    m_depth.store(m_count);
    m_framesOut.fetch_add(frames);
    if (frames == 0) return 0;

    unsigned long long inNow = m_framesIn.load();
    unsigned long long arrived = inNow - m_lastIn;
    m_lastIn = inNow;

    // Truly idle means nothing in the ring and nothing arriving. A ring that
    // has run dry while audio is still coming in is not idle - it is a source
    // that stalled for a moment, which is what every wireless link does - and
    // leaving those reads out of the measurement below biased it upwards:
    // their output went uncounted while the audio that turned up immediately
    // afterwards was counted in. The measured ratio then climbed past the
    // threshold, the correction engaged, and the pitch rode the buffer depth
    // from then on. That was the wander.
    const bool idle = (m_count == 0 && arrived == 0);

    // Rate measurement.
    //
    // This has to be a ratio of totals over a window, never an average of
    // per-read ratios. Packets do not arrive on every read: some reads see
    // none, some see two. Averaging per-read ratios while discarding the empty
    // ones - which is what an "only learn when data arrived" guard does -
    // biases the estimate upwards by exactly the reads it threw away. The
    // converter then engages and pitch shifts the whole session by several
    // percent, wandering as the estimate wanders. Totals over the same span
    // cannot be biased that way.
    //
    // Idle stretches are skipped entirely, or a silent source would drag the
    // measured ratio towards zero.
    if (!idle)
    {
        m_measIn += arrived;
        m_measOut += frames;
        if (m_measOut >= (unsigned long long)m_target * 50)   // roughly a second
        {
            double measured = (double)m_measIn / (double)m_measOut;
            double prev = m_ratioEst.load();
            m_ratioEst.store(prev + 0.25 * (measured - prev));
            m_measIn = m_measOut = 0;
        }
    }

    const double est = m_ratioEst.load();
    const double want = (double)m_target + (double)frames * est;
    const double err = (double)m_count - want;

    // The converter stays latched off until this input has proved it needs
    // one, and once on it stays on for the life of the stream. A hiccup while
    // the graph is starting up is not proof of anything, so it takes several.
    //
    // At a ratio of exactly 1.0 with no accumulated fraction the interpolator
    // is bit-for-bit passthrough, so an input running at our rate is left
    // completely alone.
    if (!m_engaged && m_glitches.load() > 4 && (est < 0.99 || est > 1.01))
    {
        m_engaged = true;
        m_engagedFlag.store(true);
    }

    double ratio = 1.0;
    if (m_engaged)
    {
        ratio = est + kDepthGain * err / (double)frames;
        // What this corrects is two clocks differing, and real crystals differ
        // by tens of parts per million - a quarter of one percent is already
        // twenty times more authority than that needs, and is about four
        // cents, which is below hearing it as a pitch at all.
        //
        // It used to be allowed five percent, which is most of a semitone,
        // with a gain that let one packet's worth of depth move the pitch by
        // one and a half percent. On a packetised source the depth moves by a
        // packet all the time, so the correction rode it. The buffer is what
        // absorbs jitter; the resampler is only for drift, and it should be
        // too slow and too weak to be noticed doing it.
        if (ratio < 1.0 - kMaxDriftRatio) ratio = 1.0 - kMaxDriftRatio;
        if (ratio > 1.0 + kMaxDriftRatio) ratio = 1.0 + kMaxDriftRatio;
    }

    double pos = m_frac;
    size_t got = 0;
    bool starved = false;

    for (size_t i = 0; i < frames; ++i)
    {
        size_t i1 = (size_t)pos;
        if (i1 + 2 >= m_count)
        {
            // Ran dry. Mid-read that is a real discontinuity; an entirely
            // empty ring just means nothing is being played into it.
            if (!starved && !idle) { starved = true; m_glitches.fetch_add(1); }
            for (int c = 0; c < kChannels; ++c) dst[i * kChannels + c] = 0.0f;
            continue;
        }
        double x = pos - (double)i1;
        for (int c = 0; c < kChannels; ++c)
        {
            float p0 = (i1 == 0) ? m_hist[c] : *At(i1 - 1, c);
            dst[i * kChannels + c] =
                Interp(p0, *At(i1, c), *At(i1 + 1, c), *At(i1 + 2, c), x);
        }
        pos += ratio;
        ++got;
    }

    size_t consumed = (size_t)pos;
    if (consumed > m_count) consumed = m_count;
    if (consumed > 0)
    {
        for (int c = 0; c < kChannels; ++c) m_hist[c] = *At(consumed - 1, c);
        m_read = (m_read + consumed) % m_frames;
        m_count -= consumed;
    }
    m_frac = (starved || idle) ? 0.0 : pos - (double)consumed;
    return got;
}

// How much is in the ring right now, as opposed to Depth(), which is what the
// last read saw. A stream throttling itself against the mixer needs the live
// figure: it is filling the ring between reads, not at them.
size_t Ring::Count()
{
    std::lock_guard<std::mutex> g(m_lock);
    return m_count;
}

void Ring::Clear()
{
    std::lock_guard<std::mutex> g(m_lock);
    m_read = m_write = m_count = 0;
    m_depth.store(0);
    m_frac = 0.0;
    m_measIn = m_measOut = 0;
    m_engaged = false;
    m_engagedFlag.store(false);
    m_ratioEst.store(1.0);
    m_lastIn = 0;
    for (int c = 0; c < kChannels; ++c) m_hist[c] = 0.0f;
    // A deliberate flush is not a dropout, and the tallies restart with it.
    m_glitches.store(0);
    m_framesIn.store(0);
    m_framesOut.store(0);
}

// ---------------------------------------------------------------------------
// Capture from an input device (microphone, line in, an interface's first pair)
//
// The device's IOProc delivers whatever the device is: its own rate, its own
// channel count, as many streams as it has. The first two channels are taken
// as left and right - a mono device is heard in both - and converted from the
// device's rate to the session's on the way into the ring. Windows asked its
// own converter for our exact format (AUTOCONVERTPCM); Core Audio has no such
// flag for an IOProc, so the conversion is ours, done by speex in the IOProc
// itself with every buffer allocated beforehand.
// ---------------------------------------------------------------------------
namespace {

// The largest piece of a cycle converted at once. A cycle bigger than this
// is simply done in several pieces.
const size_t kScratchFrames = 4096;

class DeviceCapture : public CaptureSource, private ca::DeviceStream::Client
{
public:
    DeviceCapture(std::wstring id, int rate)
        : CaptureSource(rate), m_id(std::move(id)),
          m_scratch(kScratchFrames * kChannels, 0.0f) {}
    ~DeviceCapture() override { Stop(); }

    bool Start(std::wstring* err) override
    {
        m_stream.Stop();
        // Primed before the IOProc can run rather than after, so that the
        // first frames the device delivers land behind the cushion.
        m_ring.Clear();
        m_ring.PrimeSilence((size_t)PrimeFramesFor(m_rate));
        if (!m_stream.Start(m_id, false, true, false, this, err))
        {
            if (err && err->empty()) *err = L"Could not open the input device.";
            return false;
        }
        return true;
    }

    void Stop() override { m_stream.Stop(); }

private:
    // Watching thread, IOProc stopped.
    bool Prepare(AudioObjectID dev, std::wstring* why) override
    {
        if (!ca::LayoutOf(dev, true, &m_layout, why)) return false;
        if (m_layout.Channels() <= 0)
        {
            if (why) *why = FormatW(L"%s has no inputs.", ca::NameOf(dev).c_str());
            return false;
        }
        const int devRate = (int)std::lround(ca::NominalRate(dev));
        if (!m_conv.Prepare(devRate, m_rate))
        {
            if (why) *why = FormatW(L"%s reports a sample rate of %d Hz, which cannot be "
                                    L"converted.", ca::NameOf(dev).c_str(), devRate);
            return false;
        }
        m_left = m_layout.ch[0];
        m_right = m_layout.Channels() > 1 ? m_layout.ch[1] : m_layout.ch[0];
        return true;
    }

    // IOProc.
    void Cycle(const AudioBufferList* in, AudioBufferList*, UInt32 frames) override
    {
        NotePacket(frames);
        const float* l = ca::ChannelData(in, m_left, frames);
        const float* r = ca::ChannelData(in, m_right, frames);

        size_t done = 0;
        while (done < frames)
        {
            size_t n = frames - done;
            if (n > kScratchFrames) n = kScratchFrames;
            float* dst = m_scratch.data();
            if (l && r)
            {
                for (size_t i = 0; i < n; ++i)
                {
                    dst[i * 2]     = l[(done + i) * (size_t)m_left.stride];
                    dst[i * 2 + 1] = r[(done + i) * (size_t)m_right.stride];
                }
            }
            else
            {
                // Not the shape it was a moment ago: the device is being
                // reconfigured under us. Silence keeps time until the
                // watching thread reopens it.
                std::fill(dst, dst + n * kChannels, 0.0f);
            }
            m_conv.Push(dst, n, [this](const float* p, size_t k) { m_ring.Write(p, k); });
            done += n;
        }
    }

    std::wstring m_id;
    ca::Layout m_layout;
    ca::ChannelSpot m_left, m_right;
    ca::PushResampler m_conv;
    std::vector<float> m_scratch;
    ca::DeviceStream m_stream;      // last, so it is stopped before the rest go
};

}  // namespace

std::unique_ptr<CaptureSource> MakeDeviceCapture(const std::wstring& endpointId, int rate)
{
    return std::unique_ptr<CaptureSource>(new DeviceCapture(endpointId, rate));
}

// ---------------------------------------------------------------------------
// Renderer
//
// Master: the IOProc calls the source for exactly the frames the device
// asks for, so the graph runs at precisely the rate the hardware consumes and
// nothing at all is buffered between the mix and the device. The session
// runs at this device's nominal rate (engine.cpp asks QueryEndpointFormat), so
// there is ordinarily nothing to convert; if the device has been reclocked
// since, the same converter as ring mode makes up the difference rather than
// playing at the wrong speed.
//
// Ring mode: the IOProc drains a ring that the master fills. The ring's own
// drift correction absorbs the difference between the two clocks, and if this
// device's nominal rate is not the session's, a converter at its edge makes
// up the rest.
//
// The left and right of the bus go to the device's preferred stereo pair -
// what the Mac itself plays stereo through, set in Audio MIDI Setup - and to
// its one channel, averaged, for a mono device.
// ---------------------------------------------------------------------------

struct DeviceRenderer::Impl : public ca::DeviceStream::Client
{
    int rate = kDefaultRate;
    Renderer::SourceFn source;
    std::unique_ptr<Ring> ring;
    int ringRate = 0;

    ca::Layout layout;
    ca::ChannelSpot left, right;
    bool mono = false;
    ca::PullResampler conv;
    std::vector<float> mix;         // one piece of a cycle, interleaved stereo
    std::vector<float> standby;     // where a stand-in clock's audio goes

    std::atomic<unsigned> bufferFrames{ 0 };
    std::atomic<unsigned> periodFrames{ 0 };
    std::atomic<Ring*> live{ nullptr };     // what Write() feeds, if anything

    ca::DeviceStream stream;

    // What the device is fed from, at the session rate.
    void Produce(float* dst, size_t frames)
    {
        if (source) source(dst, frames);
        else if (ring) ring->Read(dst, frames);
        else std::fill(dst, dst + frames * kChannels, 0.0f);
    }

    bool Prepare(AudioObjectID dev, std::wstring* why) override
    {
        if (!ca::LayoutOf(dev, false, &layout, why)) return false;
        if (layout.Channels() <= 0)
        {
            if (why) *why = FormatW(L"%s has no outputs.", ca::NameOf(dev).c_str());
            return false;
        }

        // The preferred pair is numbered from one, and a device that has not
        // been told otherwise prefers its first two.
        UInt32 pair[2] = { 1, 2 };
        ca::Get(dev, kAudioDevicePropertyPreferredChannelsForStereo,
                kAudioObjectPropertyScopeOutput, &pair);
        const int count = layout.Channels();
        int l = (int)pair[0] - 1, r = (int)pair[1] - 1;
        if (l < 0 || l >= count) l = 0;
        if (r < 0 || r >= count) r = count > 1 ? 1 : 0;
        left = layout.ch[(size_t)l];
        right = layout.ch[(size_t)r];
        mono = (count == 1);

        const int devRate = (int)std::lround(ca::NominalRate(dev));
        if (!conv.Prepare(rate, devRate))
        {
            if (why) *why = FormatW(L"%s reports a sample rate of %d Hz, which cannot be "
                                    L"converted.", ca::NameOf(dev).c_str(), devRate);
            return false;
        }

        // What is queued between the mix and the air: the IO buffer the HAL
        // fills ahead of the hardware, its safety offset, and the device's and
        // stream's own latency. In session frames, which is what the status
        // line divides by the session rate.
        const UInt32 buffer = ca::BufferFrameSize(dev);
        const double scale = devRate > 0 ? (double)rate / devRate : 1.0;
        double queued = (double)(buffer + ca::EdgeLatencyFrames(dev, false)) * scale;
        if (!source) queued += (double)TargetBacklogFor(rate);   // the ring's working depth
        bufferFrames.store((unsigned)queued);
        periodFrames.store((unsigned)((double)buffer * scale));

        // Big enough that one call to the source covers a whole cycle at any
        // buffer size the device allows, so the master's graph runs once per
        // cycle rather than in pieces.
        UInt32 most = 0;
        AudioValueRange range = {};
        if (ca::Get(dev, kAudioDevicePropertyBufferFrameSizeRange,
                    kAudioObjectPropertyScopeGlobal, &range))
            most = (UInt32)range.mMaximum;
        size_t frames = std::max<size_t>((size_t)std::max(buffer, most), (size_t)kMaxRenderBlock);
        if (frames > 65536) frames = 65536;
        mix.assign(frames * kChannels, 0.0f);
        return true;
    }

    void Cycle(const AudioBufferList*, AudioBufferList* out, UInt32 frames) override
    {
        ca::ZeroBuffers(out);
        float* l = ca::ChannelData(out, left, frames);
        float* r = ca::ChannelData(out, right, frames);
        const size_t cap = mix.size() / kChannels;

        size_t done = 0;
        while (done < frames)
        {
            size_t n = frames - done;
            if (n > cap) n = cap;
            float* m = mix.data();
            conv.Pull(m, n, [this](float* dst, size_t k) { Produce(dst, k); });
            // The graph is pulled whether or not the buffers are usable, so
            // the clock keeps time through a reconfiguration.
            if (l && r)
            {
                const size_t ls = (size_t)left.stride, rs = (size_t)right.stride;
                if (mono)
                    for (size_t i = 0; i < n; ++i)
                        l[(done + i) * ls] = 0.5f * (m[i * 2] + m[i * 2 + 1]);
                else
                    for (size_t i = 0; i < n; ++i)
                    {
                        l[(done + i) * ls] = m[i * 2];
                        r[(done + i) * rs] = m[i * 2 + 1];
                    }
            }
            done += n;
        }
    }

    // The device has gone. A master keeps the session's clock going without
    // it, so that recorders and the other outputs carry on; a secondary
    // drains its ring so that it comes back to live audio, not to a backlog.
    int StandbyRate() override { return rate; }
    void Standby(size_t frames) override
    {
        if (standby.size() < frames * kChannels) return;   // sized in Start
        Produce(standby.data(), frames);
    }
};

DeviceRenderer::DeviceRenderer() : m_impl(new Impl()) {}
DeviceRenderer::~DeviceRenderer() { Stop(); }

bool DeviceRenderer::Start(const std::wstring& endpointId, int rate, SourceFn source,
                           std::wstring* err)
{
    // A renderer that is already running is being restarted, not started. That
    // happens when a secondary output is promoted to master - reordering the
    // blocks is enough to do it - and it has to be stopped first. On Windows
    // the cost of forgetting was std::terminate() from assigning to a joinable
    // std::thread; here it would be a second IOProc on the device and a source
    // swapped under a running one. Stop() is idempotent, so this costs nothing
    // on the ordinary path.
    Stop();

    Impl& d = *m_impl;
    d.rate = rate > 0 ? rate : kDefaultRate;
    d.source = std::move(source);
    d.standby.assign((size_t)kMaxRenderBlock * kChannels, 0.0f);

    if (!d.source)
    {
        // Ring mode. The ring is sized for the session's rate. It is kept
        // when the rate has not changed rather than rebuilt: the engine never
        // writes to a renderer it is starting, but the less that is freed
        // under a pointer another thread has seen, the better.
        if (!d.ring || d.ringRate != d.rate)
        {
            d.live.store(nullptr);
            d.ring.reset(new Ring((size_t)RingFramesFor(d.rate),
                                  (size_t)MaxBacklogFor(d.rate),
                                  (size_t)TargetBacklogFor(d.rate)));
            d.ringRate = d.rate;
        }
        d.ring->Clear();
        // A cushion to start from, so the first cycle is not a dropout.
        d.ring->PrimeSilence((size_t)PrimeFramesFor(d.rate));
        d.live.store(d.ring.get());
    }

    if (!d.stream.Start(endpointId, true, false, true, &d, err))
    {
        if (err && err->empty()) *err = L"Could not open the output device.";
        d.live.store(nullptr);
        d.source = nullptr;
        return false;
    }
    return true;
}

void DeviceRenderer::Stop()
{
    Impl& d = *m_impl;
    d.stream.Stop();
    d.live.store(nullptr);
    d.source = nullptr;
}

void DeviceRenderer::Write(const float* src, size_t frames)
{
    if (Ring* r = m_impl->live.load()) r->Write(src, frames);
}

unsigned DeviceRenderer::BufferFrames() const { return m_impl->bufferFrames.load(); }
unsigned DeviceRenderer::PeriodFrames() const { return m_impl->periodFrames.load(); }
