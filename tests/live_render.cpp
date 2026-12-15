// Live renderer check: NOT part of ctest, because it opens the default output
// device. Run it by hand: build/tests/live_render
//
// Every renderer here is fed silence - exact zeros - so nothing is audible,
// and nothing captures: no input device is opened and no permission is asked
// for. It checks that a master renderer's IOProc pulls the graph at the
// device's own rate, that a ring-mode renderer can be fed by it, that a master
// asked to run at a rate other than the device's is converted to it, that a
// renderer started while running restarts cleanly, and that the reported
// buffer and period are sensible.
#include "harness.h"
#include "audio/audio.h"
#include "audio/cadevice.h"

#include <atomic>
#include <chrono>
#include <cstdio>
#include <vector>

namespace {

using Clock = std::chrono::steady_clock;

struct Counter
{
    std::atomic<unsigned long long> frames{ 0 };
    std::atomic<unsigned long long> calls{ 0 };
};

// Runs a master renderer at `rate` for `seconds` and reports frames per second
// of wall clock. `secondary`, if given, is fed what the master produces.
double RunMaster(const std::wstring& id, int rate, double seconds, Renderer* secondary,
                 unsigned* buffer, unsigned* period)
{
    Counter c;
    std::vector<float> zeros((size_t)kMaxRenderBlock * kChannels, 0.0f);
    DeviceRenderer r;
    Renderer::SourceFn src = [&](float* out, size_t frames) {
        for (size_t i = 0; i < frames * kChannels; ++i) out[i] = 0.0f;
        if (secondary)
        {
            // A real engine writes the bus; the bus here is silence.
            size_t done = 0;
            while (done < frames)
            {
                size_t n = frames - done;
                if (n > (size_t)kMaxRenderBlock) n = (size_t)kMaxRenderBlock;
                secondary->Write(zeros.data(), n);
                done += n;
            }
        }
        c.frames += frames;
        c.calls += 1;
    };

    std::wstring err;
    if (!r.Start(id, rate, src, &err))
    {
        std::fprintf(stderr, "master would not start: %s\n", Utf8(err).c_str());
        CHECK(false);
        return 0.0;
    }
    // Let the device get going before measuring: the first cycles can come
    // in a burst.
    SleepMs(300);
    const unsigned long long f0 = c.frames.load();
    const Clock::time_point t0 = Clock::now();
    SleepMs((unsigned)(seconds * 1000));
    const unsigned long long f1 = c.frames.load();
    const double secs = std::chrono::duration<double>(Clock::now() - t0).count();
    if (buffer) *buffer = r.BufferFrames();
    if (period) *period = r.PeriodFrames();
    r.Stop();
    std::printf("  %llu calls, %.1f frames per call\n", c.calls.load(),
                c.calls.load() ? (double)c.frames.load() / (double)c.calls.load() : 0.0);
    return (double)(f1 - f0) / secs;
}

}  // namespace

void RunTests()
{
    // The default output, unless it also has inputs - a headset, an
    // interface. The renderer switches the inputs off for its own IOProc, but
    // this harness promised not to go near an input device at all, so it
    // takes the first output that has no inputs instead.
    std::wstring id;
    AudioObjectID dev = ca::DefaultDevice(true);
    if (dev != kAudioObjectUnknown && ca::ChannelCount(dev, true) > 0)
    {
        std::printf("The default output (%s) also has inputs; looking for one that "
                    "does not.\n", Utf8(ca::NameOf(dev)).c_str());
        dev = kAudioObjectUnknown;
        for (const AudioEndpoint& ep : EnumEndpoints(true))
        {
            const AudioObjectID d = ca::DeviceByUID(ep.id);
            if (d != kAudioObjectUnknown && ca::ChannelCount(d, true) == 0)
            {
                dev = d;
                id = ep.id;
                break;
            }
        }
    }
    if (dev == kAudioObjectUnknown)
    {
        std::printf("No output device without inputs; nothing to check.\n");
        return;
    }

    int rate = 0;
    CHECK(QueryEndpointFormat(id, true, &rate, nullptr));
    std::printf("Output: %s at %d Hz%s\n", Utf8(ca::NameOf(dev)).c_str(), rate,
                id.empty() ? " (the default)" : "");

    // 1. Master at the device's own rate: no conversion, one pull per cycle.
    std::printf("Master at %d Hz:\n", rate);
    unsigned buffer = 0, period = 0;
    double got = RunMaster(id, rate, 2.0, nullptr, &buffer, &period);
    std::printf("  %.0f frames/s; buffer %u frames (%.1f ms), period %u\n", got, buffer,
                buffer * 1000.0 / rate, period);
    CHECK_NEAR(got, rate, rate * 0.03);
    CHECK(period > 0);
    CHECK(buffer >= period);

    // 2. A ring-mode renderer fed by it, as a second output would be.
    std::printf("Master feeding a ring-mode renderer:\n");
    {
        DeviceRenderer second;
        std::wstring err;
        const bool ok = second.Start(id, rate, nullptr, &err);
        if (!ok) std::fprintf(stderr, "ring renderer: %s\n", Utf8(err).c_str());
        CHECK(ok);
        got = RunMaster(id, rate, 2.0, &second, nullptr, nullptr);
        std::printf("  %.0f frames/s; secondary buffer %u frames\n", got,
                    second.BufferFrames());
        CHECK_NEAR(got, rate, rate * 0.03);
        CHECK(second.BufferFrames() > 0);
        // Started again while running: stops itself first. On Windows this
        // was the std::terminate crash.
        CHECK(second.Start(id, rate, nullptr, &err));
        SleepMs(200);
        second.Stop();
        second.Stop();      // idempotent
    }

    // 3. A master at a rate the device is not at is converted at its edge,
    // so the graph is pulled at the session's rate, not the device's.
    const int other = (rate == 44100) ? 48000 : 44100;
    std::printf("Master at %d Hz on a %d Hz device:\n", other, rate);
    got = RunMaster(id, other, 2.0, nullptr, nullptr, nullptr);
    std::printf("  %.0f frames/s\n", got);
    CHECK_NEAR(got, other, other * 0.03);

    // 4. Restart in master mode, as promoting a block does.
    {
        DeviceRenderer r;
        std::wstring err;
        std::atomic<unsigned long long> n{ 0 };
        auto src = [&](float* out, size_t frames) {
            for (size_t i = 0; i < frames * kChannels; ++i) out[i] = 0.0f;
            n += frames;
        };
        CHECK(r.Start(id, rate, src, &err));
        SleepMs(200);
        CHECK(r.Start(id, rate, src, &err));
        SleepMs(200);
        r.Stop();
        CHECK(n.load() > 0);
    }

    // 5. A device that is running steadily is left alone: well past the
    // watchdog's grace, nothing has been restarted, logged or put in the
    // status line, and the graph was pulled at the device's rate throughout.
    {
        DeviceRenderer r;
        std::wstring err;
        std::atomic<unsigned long long> n{ 0 };
        auto src = [&](float* out, size_t frames) {
            for (size_t i = 0; i < frames * kChannels; ++i) out[i] = 0.0f;
            n += frames;
        };
        std::printf("Running for 6 s, past the watchdog's grace:\n");
        CHECK(r.Start(id, rate, src, &err));
        SleepMs(500);
        const unsigned long long n0 = n.load();
        SleepMs(6000);
        const double perSec = (double)(n.load() - n0) / 6.0;
        std::printf("  %.0f frames/s, status \"%s\"\n", perSec, Utf8(r.StatusText()).c_str());
        CHECK_NEAR(perSec, rate, rate * 0.03);
        CHECK(r.StatusText().empty());
        r.Stop();
    }

    const std::vector<LogEntry> log = ErrorLogEntries();
    for (const LogEntry& e : log) std::printf("log: %s\n", Utf8(e.text).c_str());
    CHECK(log.empty());
}
