// The device ring between two sound cards: that its depth - which is latency -
// stays at the cushion when the two clocks drift apart, instead of creeping to
// the ceiling or running dry; that a source which turns out to be jittery
// grows the cushion once rather than clicking for ever; and that a pair which
// agrees exactly is left completely alone. Simulated, no devices.
#include "harness.h"
#include "audio/audio.h"
#include <cmath>
#include <vector>

namespace {

const int kRate = 48000;
const size_t kCycle = 256;      // what the devices are asked for, about 5 ms

struct Result
{
    double avgMs = 0, maxMs = 0;    // depth over the last ten seconds
    unsigned glitches = 0;
    unsigned lateGlitches = 0;      // after the first twenty seconds
    double ratio = 1.0;
    size_t cushion = 0;
};

// `ppm` is how much faster the input's clock runs. `jitterEvery` delays one
// input cycle in that many by `jitterFrames`, the way a USB device or a
// scheduler hiccup does.
Result Run(double ppm, double seconds, int jitterEvery = 0, size_t jitterFrames = 0)
{
    Ring r((size_t)RingFramesFor(kRate), (size_t)MaxBacklogFor(kRate),
           (size_t)TargetBacklogFor(kRate));
    r.SetAdaptiveCushion((size_t)PrimeFramesFor(kRate), (size_t)CushionMostFor(kRate));
    r.PrimeSilence((size_t)PrimeFramesFor(kRate));

    std::vector<float> in(kCycle * 2), out(kCycle * 2);
    const double inRate = kRate * (1.0 + ppm * 1e-6);
    double inClock = 0.0;          // input frames owed
    size_t pending = 0;            // a delayed input cycle
    long long phase = 0;
    float v = 0.0f;
    Result res;
    double sum = 0; size_t n = 0;
    const long long cycles = (long long)(seconds * kRate / kCycle);
    for (long long c = 0; c < cycles; ++c)
    {
        // The input device delivers whole cycles as its clock produces them.
        inClock += (double)kCycle * inRate / kRate;
        while (inClock >= (double)kCycle)
        {
            inClock -= (double)kCycle;
            for (size_t i = 0; i < kCycle; ++i)
            {
                v = std::sin(0.13f * (float)(phase++));
                in[i * 2] = in[i * 2 + 1] = 0.5f * v;
            }
            // Every so often the device is late by `jitterFrames`: its
            // cycles are held back, then arrive together.
            const long long cyc = phase / (long long)kCycle;
            if (jitterEvery && cyc % jitterEvery < (long long)(jitterFrames / kCycle))
            {
                pending += kCycle;
                continue;
            }
            r.Write(in.data(), kCycle);
            while (pending) { r.Write(in.data(), kCycle); pending -= kCycle; }
        }
        r.Read(out.data(), kCycle);
        if ((double)c * kCycle / kRate > seconds - 10.0)
        {
            const double ms = 1000.0 * (double)r.Depth() / kRate;
            sum += ms; ++n;
            if (ms > res.maxMs) res.maxMs = ms;
        }
        if ((double)c * kCycle / kRate < 20.0) res.lateGlitches = r.Glitches();
    }
    res.avgMs = n ? sum / n : 0;
    res.glitches = r.Glitches();
    res.lateGlitches = res.glitches - res.lateGlitches;
    res.ratio = r.Ratio();
    res.cushion = r.Cushion();
    return res;
}

void Report(const char* what, const Result& r)
{
    std::printf("  %-30s depth avg %.1f ms, max %.1f ms; %u glitches (%u after 20 s); "
                "ratio %.6f; cushion %.1f ms\n", what, r.avgMs, r.maxMs, r.glitches,
                r.lateGlitches, r.ratio, 1000.0 * (double)r.cushion / kRate);
}

}  // namespace

void RunTests()
{
    // Two devices that agree exactly: nothing engages, nothing glitches, and
    // the latency is the cushion.
    Result same = Run(0.0, 60.0);
    Report("same clock", same);
    CHECK(same.glitches == 0);
    CHECK(same.ratio == 1.0);
    CHECK(same.maxMs < 15.0);

    // Two crystals apart, both ways round, for two minutes. Before this, the
    // depth crept to the 50 ms ceiling (fast input) or to nothing (slow),
    // because the correction only engaged for a whole percent.
    for (double ppm : { 200.0, -200.0 })
    {
        Result r = Run(ppm, 120.0);
        Report(ppm > 0 ? "input 200 ppm fast" : "input 200 ppm slow", r);
        CHECK(r.ratio != 1.0);                  // the correction engaged
        CHECK(r.avgMs < 15.0);                  // and holds the depth down
        CHECK(r.maxMs < 20.0);
        CHECK(r.lateGlitches == 0);             // with nothing heard after settling
    }

    // A source that is late by three cycles (16 ms, twice the cushion) every
    // couple of seconds: the first time is a dropout, the cushion grows to
    // cover it, and after that it stops clicking - latency paid once, for the
    // device that needs it, rather than by every session.
    Result j = Run(50.0, 60.0, 400, 3 * kCycle);
    Report("input late by 16 ms now and then", j);
    CHECK(j.glitches >= 1);
    CHECK(j.lateGlitches == 0);
    CHECK(j.cushion > (size_t)PrimeFramesFor(kRate));
    CHECK(j.maxMs < 40.0);
}
