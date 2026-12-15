#include "audio.h"
#include "cadevice.h"
#include "util.h"

#import <AppKit/AppKit.h>

#include <algorithm>
#include <cmath>
#include <map>
#include <mutex>

// ---------------------------------------------------------------------------
// Audio interface blocks, as the graph sees them
//
// The Windows build's ASIO Input and ASIO Output blocks, kept under their type
// ids so a document carries across. On a Mac there is no ASIO to speak of:
// every device is already low latency and multichannel, which is what ASIO
// existed to add. What the blocks keep is the shape that made ASIO worth
// using - a device by UID, which two of its channels are the left and the
// right, the device's own buffer size and rate, and above all one clock for
// both directions.
//
// That last part is arranged the way asioio.cpp arranged it. An interface
// input block and an interface output block on the same device are not two
// devices - they are two views of one IOProc, so audio in and audio out share
// a clock exactly: there is nothing to resample and nothing to drift. The hub
// below is what they share. Whichever is built first opens the device; the
// other joins it. Neither owns it, so neither closing order is wrong.
//
// Mixing these blocks with the ordinary device blocks needs no special
// arrangement at all. The engine already lets the first output own the clock
// and runs the rest in ring mode, so an interface input feeding a device
// output, or the other way about, goes through the same ring and drift
// correction as any other pair of unrelated clocks. Only input and output on
// one interface escape that, and they escape it completely.
//
// Where this is freer than ASIO: Core Audio has no one-driver-per-process
// rule, so each device gets a hub of its own, and a session can use two
// interfaces at once - they are simply two clocks, like any two devices.
//
// Where it is just as strict: the rate. An ordinary device block converts at
// its edge; an interface block does not, because not converting is the point
// of it. So the device is asked to change to the session's rate, and if it
// will not - locked to an external clock, as a rule - that is said plainly
// rather than played back at the wrong speed.
// ---------------------------------------------------------------------------

namespace {

// How much the input side holds. An interface input read by an output on the
// same device needs none of this, because they are the same IOProc - but it
// costs one buffer and it is what makes the input also usable by an output on
// a different device, which is a different clock.
const int kInputBufferMs = 20;

// The largest piece of a cycle moved at once; a bigger cycle is done in
// several pieces.
const size_t kScratchFrames = 4096;

int ClampChannel(int ch, int count)
{
    if (count <= 0) return 0;
    return (ch < 0) ? 0 : (ch >= count ? count - 1 : ch);
}

std::wstring DeviceLabel(const std::wstring& uid, const std::wstring& name)
{
    if (!name.empty()) return name;
    const AudioObjectID dev = ca::DeviceByUID(uid);
    if (dev != kAudioObjectUnknown) return ca::NameOf(dev);
    return uid.empty() ? std::wstring(L"The audio interface") : uid;
}

std::wstring PairName(const std::vector<std::wstring>& names, int l, int r)
{
    if (names.empty()) return std::wstring();
    l = ClampChannel(l, (int)names.size());
    r = ClampChannel(r, (int)names.size());
    if (l == r) return names[(size_t)l];
    return names[(size_t)l] + L" and " + names[(size_t)r];
}

class InterfaceCapture;
class InterfaceRenderer;
void PushCapture(InterfaceCapture* c, const AudioBufferList* in, UInt32 frames);
void FillOutput(InterfaceRenderer* r, AudioBufferList* out, UInt32 frames);
void StandbyOutput(InterfaceRenderer* r, size_t frames);

// ---------------------------------------------------------------------------
// What the two ends of one device share
//
// The hub's stream is a DeviceStream like any other, so an interface that is
// unplugged, replugged, moved to another USB port, reclocked or restarted is
// handled exactly as a device block's device is - and because both ends are
// views of the one stream, they go and come back together. The layout of
// each end (which buffers its two channels are in) is read again on every
// open, in Prepare, since a device that comes back is not promised to come
// back the same shape.
// ---------------------------------------------------------------------------
bool RelayoutCapture(InterfaceCapture* c, AudioObjectID dev, std::wstring* why);
bool RelayoutOutput(InterfaceRenderer* r, AudioObjectID dev, std::wstring* why);

struct Hub;

// Which hub has which physical device, by the UID it actually opened. Hubs
// are kept by the UID their blocks were saved with, but a hub that found its
// interface by name (plugged into another port) opens it under another UID -
// one that a second hub, saved with exactly that UID, could open too. Two
// IOProcs driving one interface, each setting its rate, is what the in-use
// checks at Start exist to prevent, so the second is refused here instead.
// A lock of its own, because Prepare runs both with g_lock held (on a
// session's thread) and without it (on the watching thread).
std::mutex g_claimLock;
std::map<std::wstring, Hub*> g_claims;

// True if `h` may have `uid`, which it then holds; false if another hub has
// it. Any other device `h` held is let go.
bool Claim(Hub* h, const std::wstring& uid)
{
    std::lock_guard<std::mutex> g(g_claimLock);
    auto it = g_claims.find(uid);
    if (it != g_claims.end() && it->second != h) return false;
    for (auto i = g_claims.begin(); i != g_claims.end(); )
        i = (i->second == h && i->first != uid) ? g_claims.erase(i) : std::next(i);
    g_claims[uid] = h;
    return true;
}

void Unclaim(Hub* h)
{
    std::lock_guard<std::mutex> g(g_claimLock);
    for (auto i = g_claims.begin(); i != g_claims.end(); )
        i = i->second == h ? g_claims.erase(i) : std::next(i);
}

struct Hub : public ca::DeviceStream::Client
{
    // The stream first, so no Prepare is running; then the claim.
    ~Hub()
    {
        stream.Stop();
        Unclaim(this);
    }

    std::wstring uid;
    std::wstring name;          // as the blocks saved it, to find a moved device by
    int sessionRate = 0;

    // Who is attached. Read by the IOProc without a lock; changed by Attach
    // and Detach, which wait for the cycle in flight before they let go.
    std::atomic<InterfaceCapture*> capture{ nullptr };
    std::atomic<InterfaceRenderer*> output{ nullptr };
    std::atomic<int> busy{ 0 };

    // What the stream was opened for. An output alone does not open the
    // inputs: that would hold the microphone, and ask for the permission to.
    bool running = false, openIn = false, openOut = false;
    ca::DeviceStream stream;

    // Watching thread (or the starting thread, for the first open), with no
    // IOProc running.
    bool Prepare(AudioObjectID dev, std::wstring* why) override
    {
        if (!Claim(this, ca::UIDOf(dev)))
        {
            if (why) *why = FormatW(L"%s is already in use by another Audio Interface "
                                    L"block in a running session.", ca::NameOf(dev).c_str());
            return false;
        }
        const int devRate = (int)std::lround(ca::NominalRate(dev));
        if (devRate != sessionRate)
        {
            // Not converting is the point of these blocks, so the device has
            // to be at the session's rate. Opened for the first time, or
            // plugged in again (and come back at its own default, as USB
            // interfaces do), it is asked to change - what starting a session
            // has always done, and what ASIO did. Reclocked under a running
            // session by somebody in Audio MIDI Setup, it is not argued with:
            // the stream stays shut rather than playing at the wrong speed,
            // and opens again by itself once the rate is put back.
            std::wstring ignored;
            if (!stream.Fresh() || !ca::SetNominalRate(dev, sessionRate, &ignored))
            {
                if (why) *why = FormatW(
                    L"%s is running at %d Hz and this session is running at %d Hz. Set "
                    L"%d Hz for it in Audio MIDI Setup, or make its output the first "
                    L"output block in the session so that the session follows it.",
                    ca::NameOf(dev).c_str(), devRate, sessionRate, sessionRate);
                return false;
            }
        }
        // `busy` is raised, as a cycle raises it, only while the members are
        // read - so a member being detached is not let go while its layout is
        // being read, and Quiesce, which a session's thread waits in holding
        // g_lock, is never kept waiting through a rate change above.
        busy.store(1);
        InterfaceCapture* c = capture.load();
        InterfaceRenderer* o = output.load();
        const bool ok = (!c || RelayoutCapture(c, dev, why)) &&
                        (!o || RelayoutOutput(o, dev, why));
        busy.store(0);
        return ok;
    }

    // The IOProc. Input first, so that an output on the same device clocking
    // the session hears this cycle's input in this cycle.
    void Cycle(const AudioBufferList* in, AudioBufferList* out, UInt32 frames) override
    {
        busy.store(1);
        InterfaceCapture* c = capture.load();
        InterfaceRenderer* o = output.load();
        if (c && in) PushCapture(c, in, frames);
        if (out)
        {
            ca::ZeroBuffers(out);
            if (o) FillOutput(o, out, frames);
        }
        busy.store(0);
    }

    // The device has gone. If its output is the session's clock, the clock
    // carries on without it, exactly as a device output's does.
    int StandbyRate() override { return output.load() ? sessionRate : 0; }
    void Standby(size_t frames) override
    {
        busy.store(1);
        if (InterfaceRenderer* o = output.load()) StandbyOutput(o, frames);
        busy.store(0);
    }

    // Waits for a cycle that may have seen a member just detached. The flag
    // is raised before the members are read, so once it is seen clear after
    // the detach, no cycle can still be holding the old pointer.
    void Quiesce()
    {
        while (busy.load()) SleepMs(1);
    }
};

std::mutex g_lock;                                      // the registry, and attaching
std::map<std::wstring, std::unique_ptr<Hub>> g_hubs;    // by device UID

// Brings a hub's stream into line with who is attached: opened for the
// directions somebody wants, closed when nobody wants any. The caller holds
// g_lock.
bool SyncLocked(Hub& h, std::wstring* err)
{
    const bool wantIn = h.capture.load() != nullptr;
    const bool wantOut = h.output.load() != nullptr;
    if (h.running && wantIn == h.openIn && wantOut == h.openOut) return true;

    // Changing directions means a new IOProc: the halves it uses are fixed
    // when it is made. An output that is clocking the session misses a
    // cycle or two while that happens, which only adding or removing the
    // input block on the same device ever causes.
    h.stream.Stop();
    h.running = false;
    h.openIn = wantIn;
    h.openOut = wantOut;
    if (!wantIn && !wantOut) return true;
    // The buffer size is the block's own setting (AsioSetBufferFrames), as it
    // was the driver's on Windows, so the stream leaves it alone.
    h.stream.SetLowLatency(false);
    h.stream.SetSavedName(h.name);
    // A device that is not connected starts the stream waiting for it: the
    // session runs, and the interface is opened when it appears.
    h.running = h.stream.Start(h.uid, wantOut, wantIn, wantOut, &h, err);
    return h.running;
}

// Erases a hub nobody is using. The caller holds g_lock.
void DropIfIdleLocked(const std::wstring& uid)
{
    auto it = g_hubs.find(uid);
    if (it == g_hubs.end()) return;
    Hub& h = *it->second;
    if (h.capture.load() || h.output.load()) return;
    h.stream.Stop();
    g_hubs.erase(it);
}

// The hub for a device, made if need be. The caller holds g_lock.
Hub& HubLocked(const std::wstring& uid, const std::wstring& name)
{
    std::unique_ptr<Hub>& slot = g_hubs[uid];
    if (!slot) { slot.reset(new Hub()); slot->uid = uid; }
    if (slot->name.empty()) slot->name = name;
    return *slot;
}

// ---------------------------------------------------------------------------
// The input end
//
// A ring, like every other capture, so that the rest of the graph cannot tell
// an interface input from a microphone. When an output on the same device is
// clocking the session the ring is written and read in the same IOProc and
// never grows past a buffer; when some other output is the clock, the ring and
// its drift correction are doing real work, because those are two clocks.
// ---------------------------------------------------------------------------
class InterfaceCapture : public CaptureSource
{
public:
    InterfaceCapture(const Block& b, int rate)
        : CaptureSource(rate, kInputBufferMs),
          m_uid(b.deviceId), m_name(b.deviceName),
          m_left(b.asioInLeft), m_right(b.asioInRight),
          m_scratch(kScratchFrames * kChannels, 0.0f) {}

    ~InterfaceCapture() override { Stop(); }

    bool Start(std::wstring* err) override
    {
        Stop();
        const std::wstring label = DeviceLabel(m_uid, m_name);
        if (m_uid.empty())
        {
            if (err) *err = L"This block has no audio interface chosen. Press Enter "
                            L"on it to pick one.";
            return false;
        }

        // Held from here to the end: the conflicts are checked with nobody
        // else able to attach in between. The device's rate and channels are
        // the hub's business, on every open (Hub::Prepare).
        std::lock_guard<std::mutex> g(g_lock);
        auto found = g_hubs.find(m_uid);
        Hub* existing = found == g_hubs.end() ? nullptr : found->second.get();
        if (existing && existing->capture.load())
        {
            if (err) *err = FormatW(L"The inputs of %s are already in use by another "
                                    L"running session.", label.c_str());
            return false;
        }
        if (existing && existing->running && existing->sessionRate != m_rate)
        {
            if (err) *err = FormatW(L"%s is already in use by a session running at %d Hz.",
                                    label.c_str(), existing->sessionRate);
            return false;
        }

        Hub& h = HubLocked(m_uid, m_name);
        h.sessionRate = m_rate;
        h.capture.store(this);
        if (!SyncLocked(h, err))
        {
            h.capture.store(nullptr);
            h.Quiesce();
            std::wstring ignored;
            SyncLocked(h, &ignored);        // put back what was there
            DropIfIdleLocked(m_uid);
            return false;
        }
        m_hub.store(&h);
        m_attached = true;
        return true;
    }

    void Stop() override
    {
        std::lock_guard<std::mutex> g(g_lock);
        if (!m_attached) return;
        m_attached = false;
        m_hub.store(nullptr);
        auto it = g_hubs.find(m_uid);
        if (it == g_hubs.end()) return;
        Hub& h = *it->second;
        if (h.capture.load() == this)
        {
            h.capture.store(nullptr);
            h.Quiesce();
        }
        // The output end may still be using the device, so it is only let go
        // when neither end is.
        std::wstring ignored;
        SyncLocked(h, &ignored);
        DropIfIdleLocked(m_uid);
    }

    std::wstring TargetName() const override
    {
        std::lock_guard<std::mutex> g(m_namesLock);
        return PairName(m_names, m_left, m_right);
    }

    // The hub's, which is the device's: both ends say the same thing, and the
    // engine says it once.
    std::wstring StatusText() const override
    {
        Hub* h = m_hub.load();
        return h ? h->stream.StatusText() : std::wstring();
    }

    // Watching thread, IOProc stopped: which buffers this end's two channels
    // are in, on the device as it is now.
    bool Relayout(AudioObjectID dev, std::wstring* why)
    {
        ca::Layout layout;
        if (!ca::LayoutOf(dev, true, &layout, why)) return false;
        if (layout.Channels() <= 0)
        {
            if (why) *why = FormatW(L"%s has no inputs, so there is nothing for an Audio "
                                    L"Interface Input block to record.",
                                    ca::NameOf(dev).c_str());
            return false;
        }
        const int count = layout.Channels();
        m_l = layout.ch[(size_t)ClampChannel(m_left, count)];
        m_r = layout.ch[(size_t)ClampChannel(m_right, count)];
        std::vector<std::wstring> names;
        for (int i = 0; i < count; ++i) names.push_back(ca::ChannelName(dev, true, i));
        {
            std::lock_guard<std::mutex> g(m_namesLock);
            m_names.swap(names);
        }
        m_packetFrames.store(ca::BufferFrameSize(dev));
        // Back to the cushion on every open, so a device that has come back
        // does not bring a backlog with it.
        Resync();
        return true;
    }

    // IOProc.
    void Push(const AudioBufferList* in, UInt32 frames)
    {
        NotePacket(frames);
        const float* l = ca::ChannelData(in, m_l, frames);
        const float* r = ca::ChannelData(in, m_r, frames);
        size_t done = 0;
        while (done < frames)
        {
            size_t n = frames - done;
            if (n > kScratchFrames) n = kScratchFrames;
            float* dst = m_scratch.data();
            if (l && r)
                for (size_t i = 0; i < n; ++i)
                {
                    dst[i * 2]     = l[(done + i) * (size_t)m_l.stride];
                    dst[i * 2 + 1] = r[(done + i) * (size_t)m_r.stride];
                }
            else
                std::fill(dst, dst + n * kChannels, 0.0f);
            m_ring.Write(dst, n);
            done += n;
        }
    }

private:
    std::wstring m_uid, m_name;
    int m_left, m_right;
    ca::ChannelSpot m_l, m_r;
    mutable std::mutex m_namesLock;     // m_names: read by the status, set on open
    std::vector<std::wstring> m_names;
    std::vector<float> m_scratch;
    std::atomic<Hub*> m_hub{ nullptr };
    bool m_attached = false;
};

void PushCapture(InterfaceCapture* c, const AudioBufferList* in, UInt32 frames)
{
    c->Push(in, frames);
}

bool RelayoutCapture(InterfaceCapture* c, AudioObjectID dev, std::wstring* why)
{
    return c->Relayout(dev, why);
}

// ---------------------------------------------------------------------------
// The output end
// ---------------------------------------------------------------------------
class InterfaceRenderer : public Renderer
{
public:
    ~InterfaceRenderer() override { Stop(); }

    void Configure(const Block& b) override
    {
        m_left = b.asioOutLeft;
        m_right = b.asioOutRight;
        m_name = b.deviceName;
    }

    bool Start(const std::wstring& uid, int rate, SourceFn source,
               std::wstring* err) override
    {
        // Already running means being restarted - promoted to master, or
        // demoted from it - and that has to stop first, as a device renderer
        // does and for the same reason.
        Stop();

        const std::wstring label = DeviceLabel(uid, m_name);
        if (uid.empty())
        {
            if (err) *err = L"This block has no audio interface chosen. Press Enter "
                            L"on it to pick one.";
            return false;
        }
        m_rate = rate;

        // Capped at what the graph is ever asked for at once; a bigger device
        // cycle is rendered in pieces (see DeviceRenderer's Prepare).
        m_scratch.assign((size_t)kMaxRenderBlock * kChannels, 0.0f);

        m_source = std::move(source);
        if (!m_source)
        {
            // Ring mode: fed by whichever output owns the clock. Primed with
            // silence so the first read is a cushion rather than a gap.
            m_ring.reset(new Ring((size_t)RingFramesFor(rate), (size_t)MaxBacklogFor(rate),
                                  (size_t)TargetBacklogFor(rate)));
            m_ring->SetAdaptiveCushion((size_t)PrimeFramesFor(rate),
                                       (size_t)CushionMostFor(rate));
            m_ring->PrimeSilence((size_t)PrimeFramesFor(rate));
        }

        std::lock_guard<std::mutex> g(g_lock);
        auto found = g_hubs.find(uid);
        Hub* existing = found == g_hubs.end() ? nullptr : found->second.get();
        std::wstring refusal;
        if (existing && existing->output.load())
            refusal = FormatW(L"The outputs of %s are already in use by another "
                              L"running session.", label.c_str());
        else if (existing && existing->running && existing->sessionRate != rate)
            refusal = FormatW(L"%s is already in use by a session running at %d Hz.",
                              label.c_str(), existing->sessionRate);
        if (!refusal.empty())
        {
            if (err) *err = refusal;
            m_source = nullptr;
            m_ring.reset();
            return false;
        }
        // The master was asked for its rate before the session chose one
        // (ClockRateFor), so for it the hub's rate check only fails if
        // somebody reclocked the device in between. Anything else is asked
        // to follow the session, and refuses with a reason if it will not.
        Hub& h = HubLocked(uid, m_name);
        h.sessionRate = rate;
        m_live.store(m_ring.get());
        h.output.store(this);
        if (!SyncLocked(h, err))
        {
            h.output.store(nullptr);
            h.Quiesce();
            std::wstring ignored;
            SyncLocked(h, &ignored);
            DropIfIdleLocked(uid);
            m_live.store(nullptr);
            m_source = nullptr;
            m_ring.reset();
            return false;
        }
        m_uid = uid;
        m_hub.store(&h);
        m_attached = true;
        return true;
    }

    void Stop() override
    {
        std::lock_guard<std::mutex> g(g_lock);
        if (!m_attached) return;
        m_attached = false;
        m_hub.store(nullptr);
        m_live.store(nullptr);
        auto it = g_hubs.find(m_uid);
        if (it != g_hubs.end())
        {
            Hub& h = *it->second;
            if (h.output.load() == this)
            {
                h.output.store(nullptr);
                h.Quiesce();
            }
            std::wstring ignored;
            SyncLocked(h, &ignored);
            DropIfIdleLocked(m_uid);
        }
        m_source = nullptr;
        m_ring.reset();
    }

    void Write(const float* src, size_t frames) override
    {
        if (Ring* r = m_live.load()) r->Write(src, frames);
    }

    unsigned BufferFrames() const override { return m_buffer.load(); }
    // Core Audio has one number where WASAPI had two, as ASIO did: the buffer
    // the IOProc is called with is also the period it is called at.
    unsigned PeriodFrames() const override { return m_period.load(); }

    std::wstring StatusText() const override
    {
        Hub* h = m_hub.load();
        return h ? h->stream.StatusText() : std::wstring();
    }

    // Watching thread (or the starting one), IOProc stopped: this end's two
    // channels on the device as it is now, and what it holds.
    bool Relayout(AudioObjectID dev, std::wstring* why)
    {
        ca::Layout layout;
        if (!ca::LayoutOf(dev, false, &layout, why)) return false;
        if (layout.Channels() <= 0)
        {
            if (why) *why = FormatW(L"%s has no outputs, so there is nothing for an Audio "
                                    L"Interface Output block to play to.",
                                    ca::NameOf(dev).c_str());
            return false;
        }
        const int count = layout.Channels();
        m_l = layout.ch[(size_t)ClampChannel(m_left, count)];
        m_r = layout.ch[(size_t)ClampChannel(m_right, count)];

        const UInt32 buffer = ca::BufferFrameSize(dev);
        m_period.store(buffer);
        m_buffer.store(buffer + ca::EdgeLatencyFrames(dev, false) +
                       (m_source ? 0u : (unsigned)TargetBacklogFor(m_rate)));
        // A secondary starts again at its cushion, so one that has come back
        // plays live audio rather than a backlog.
        if (m_ring)
        {
            m_ring->Clear();
            const size_t c = m_ring->Cushion();
            m_ring->PrimeSilence(c ? c : (size_t)PrimeFramesFor(m_rate));
        }
        return true;
    }

    // IOProc.
    void Fill(AudioBufferList* out, UInt32 frames)
    {
        float* l = ca::ChannelData(out, m_l, frames);
        float* r = ca::ChannelData(out, m_r, frames);
        const size_t cap = m_scratch.size() / kChannels;
        size_t done = 0;
        while (done < frames)
        {
            size_t n = frames - done;
            if (n > cap) n = cap;
            float* m = m_scratch.data();
            Produce(m, n);
            if (l && r)
            {
                const size_t ls = (size_t)m_l.stride, rs = (size_t)m_r.stride;
                if (l == r)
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

    // Watching thread, while the device is away.
    void Standby(size_t frames)
    {
        if (frames * kChannels <= m_scratch.size()) Produce(m_scratch.data(), frames);
    }

private:
    void Produce(float* dst, size_t frames)
    {
        if (m_source) m_source(dst, frames);
        else if (m_ring) m_ring->Read(dst, frames);
        else std::fill(dst, dst + frames * kChannels, 0.0f);
    }

    std::wstring m_uid, m_name;
    int m_left = 0, m_right = 1;
    int m_rate = 0;
    ca::ChannelSpot m_l, m_r;
    SourceFn m_source;
    std::unique_ptr<Ring> m_ring;
    std::atomic<Ring*> m_live{ nullptr };
    std::vector<float> m_scratch;
    std::atomic<unsigned> m_buffer{ 0 }, m_period{ 0 };
    std::atomic<Hub*> m_hub{ nullptr };
    bool m_attached = false;
};

void FillOutput(InterfaceRenderer* r, AudioBufferList* out, UInt32 frames)
{
    r->Fill(out, frames);
}

bool RelayoutOutput(InterfaceRenderer* r, AudioObjectID dev, std::wstring* why)
{
    return r->Relayout(dev, why);
}

void StandbyOutput(InterfaceRenderer* r, size_t frames)
{
    r->Standby(frames);
}

// The rates worth offering out of a device's ranges. A device that offers a
// continuous range (some do, 8 kHz to 192 kHz in one) is offered the standard
// rates within it rather than every integer.
std::vector<int> RatesOf(AudioObjectID dev)
{
    static const int kStandard[] = { 8000, 11025, 16000, 22050, 32000, 44100, 48000,
                                     88200, 96000, 176400, 192000, 352800, 384000 };
    std::vector<int> out;
    AudioObjectPropertyAddress a = { kAudioDevicePropertyAvailableNominalSampleRates,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, nullptr, &size) != noErr || !size)
        return out;
    std::vector<AudioValueRange> ranges(size / sizeof(AudioValueRange));
    if (AudioObjectGetPropertyData(dev, &a, 0, nullptr, &size, ranges.data()) != noErr)
        return out;
    for (const AudioValueRange& r : ranges)
    {
        if (r.mMaximum - r.mMinimum < 1.0)
            out.push_back((int)std::lround(r.mMinimum));
        else
            for (int s : kStandard)
                if (s >= r.mMinimum - 0.5 && s <= r.mMaximum + 0.5) out.push_back(s);
    }
    std::sort(out.begin(), out.end());
    out.erase(std::unique(out.begin(), out.end()), out.end());
    return out;
}

}  // namespace

std::unique_ptr<Renderer> MakeAsioRenderer()
{
    return std::unique_ptr<Renderer>(new InterfaceRenderer());
}

std::unique_ptr<CaptureSource> MakeAsioCapture(const Block& b, int rate)
{
    return std::unique_ptr<CaptureSource>(new InterfaceCapture(b, rate));
}

bool AsioQueryRate(const std::wstring& device, int* rate)
{
    // Nothing is opened to ask: the nominal rate is a property of the device,
    // and it is what the session should follow when this is the clock.
    const AudioObjectID dev = ca::DeviceByUID(device);
    if (dev == kAudioObjectUnknown) return false;
    const int got = (int)std::lround(ca::NominalRate(dev));
    if (got < 4000) return false;
    if (rate) *rate = got;
    return true;
}

void AsioReleaseIfIdle()
{
    std::lock_guard<std::mutex> g(g_lock);
    for (auto it = g_hubs.begin(); it != g_hubs.end(); )
    {
        Hub& h = *it->second;
        if (h.capture.load() || h.output.load()) { ++it; continue; }
        h.stream.Stop();
        it = g_hubs.erase(it);
    }
}

void AsioQueryDriver(const std::wstring& device, AsioFacts* out)
{
    if (!out) return;
    *out = AsioFacts();

    // Unlike ASIO, asking opens nothing: these are all properties, readable
    // while another program - or a running session - is using the device.
    const AudioObjectID dev = ca::DeviceByUID(device);
    if (dev == kAudioObjectUnknown)
    {
        out->why = device.empty() ? std::wstring(L"No audio interface is chosen.")
                                  : FormatW(L"%s is not connected.", device.c_str());
        return;
    }

    out->ok = true;
    out->rate = (int)std::lround(ca::NominalRate(dev));
    out->bufferFrames = (int)ca::BufferFrameSize(dev);
    AudioValueRange range = {};
    if (ca::Get(dev, kAudioDevicePropertyBufferFrameSizeRange,
                kAudioObjectPropertyScopeGlobal, &range))
    {
        out->bufferMin = (int)range.mMinimum;
        out->bufferMax = (int)range.mMaximum;
    }
    out->rates = RatesOf(dev);
    const int ins = ca::ChannelCount(dev, true), outs = ca::ChannelCount(dev, false);
    for (int i = 0; i < ins; ++i)  out->inNames.push_back(ca::ChannelName(dev, true, i));
    for (int i = 0; i < outs; ++i) out->outNames.push_back(ca::ChannelName(dev, false, i));
}

std::vector<AudioEndpoint> AsioDrivers(int input)
{
    std::vector<AudioEndpoint> out;
    const AudioObjectID def = ca::DefaultDevice(input != 1);
    for (AudioObjectID dev : ca::AllDevices())
    {
        const int ins = ca::ChannelCount(dev, true), outs = ca::ChannelCount(dev, false);
        const bool fits = input < 0 ? (ins > 0 || outs > 0)
                                    : (input ? ins > 0 : outs > 0);
        if (!fits) continue;

        AudioEndpoint ep;
        ep.id = ca::UIDOf(dev);
        if (ep.id.empty() || ca::IsPrivateUID(ep.id)) continue;
        UInt32 hidden = 0;
        ca::Get(dev, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, &hidden);
        if (hidden) continue;
        ep.name = ca::NameOf(dev);
        ep.isDefault = (dev == def);
        out.push_back(ep);
    }
    return out;
}

bool AsioSetBufferFrames(const std::wstring& device, int frames, std::wstring* err)
{
    const AudioObjectID dev = ca::DeviceByUID(device);
    if (dev == kAudioObjectUnknown)
    {
        if (err) *err = FormatW(L"%s is not connected.", device.c_str());
        return false;
    }
    AudioValueRange range = {};
    if (ca::Get(dev, kAudioDevicePropertyBufferFrameSizeRange,
                kAudioObjectPropertyScopeGlobal, &range) &&
        (frames < (int)range.mMinimum || frames > (int)range.mMaximum))
    {
        if (err) *err = FormatW(L"%s takes a buffer of %d to %d frames, not %d.",
                                ca::NameOf(dev).c_str(), (int)range.mMinimum,
                                (int)range.mMaximum, frames);
        return false;
    }

    // The buffer size is this process's own, not the device's for everybody:
    // the HAL runs each client at the size it asked for. So it holds for as
    // long as FastRoute is running and costs nobody else anything.
    AudioObjectPropertyAddress a = { kAudioDevicePropertyBufferFrameSize,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    UInt32 n = (UInt32)frames;
    const OSStatus st = AudioObjectSetPropertyData(dev, &a, 0, nullptr, sizeof(n), &n);
    if (st != noErr)
    {
        if (err) *err = FormatW(L"%s would not take a buffer of %d frames (%s).",
                                ca::NameOf(dev).c_str(), frames, OSStatusText(st).c_str());
        return false;
    }
    return true;
}

bool AsioSetRate(const std::wstring& device, int rate, std::wstring* err)
{
    const AudioObjectID dev = ca::DeviceByUID(device);
    if (dev == kAudioObjectUnknown)
    {
        if (err) *err = FormatW(L"%s is not connected.", device.c_str());
        return false;
    }
    return ca::SetNominalRate(dev, rate, err);
}

void AsioShowControlPanel(const std::wstring& device)
{
    // There is no per-driver panel on a Mac. Audio MIDI Setup is where every
    // device's clock source, formats and aggregates live, and it is where any
    // other Mac application sends people.
    (void)device;
    PostToMain(^{
        NSURL* url = [NSURL fileURLWithPath:@"/System/Applications/Utilities/Audio MIDI Setup.app"];
        [[NSWorkspace sharedWorkspace]
            openApplicationAtURL:url
                   configuration:[NSWorkspaceOpenConfiguration configuration]
               completionHandler:nil];
    });
}
