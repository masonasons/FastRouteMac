// Core Audio devices, read only.
//
// Asks the HAL what devices there are and what they are like, and checks that
// the answers hang together: every listed device resolves, the default is
// among them, names round-trip, the interface list covers the device lists.
// Nothing is opened, started or changed, so no device makes a sound and no
// permission is asked for. A machine with no audio devices at all passes with
// nothing to check, which is the honest result.
//
// Also checks the ring and the two IOProc-side converters, which need no
// device at all.
#include "harness.h"
#include "audio/audio.h"
#include "audio/cadevice.h"

#include <cstdio>
#include <set>
#include <vector>

static void CheckEndpoints(bool render)
{
    const char* dir = render ? "output" : "input";
    const std::vector<AudioEndpoint> eps = EnumEndpoints(render);
    std::printf("%zu %s devices\n", eps.size(), dir);

    int defaults = 0;
    std::set<std::wstring> ids;
    for (const AudioEndpoint& ep : eps)
    {
        std::printf("  %s%s  [%s]\n", Utf8(ep.name).c_str(), ep.isDefault ? " (default)" : "",
                    Utf8(ep.id).c_str());
        CHECK(!ep.id.empty());
        CHECK(!ep.name.empty());
        CHECK(ep.id.compare(0, 14, L"net.fastroute.") != 0);
        CHECK(ids.insert(ep.id).second);            // no device twice
        if (ep.isDefault) ++defaults;

        // Every listed device resolves, and in the direction it was listed.
        CHECK(DeviceForEndpoint(ep.id, render) != 0);

        int rate = 0, channels = 0;
        CHECK(QueryEndpointFormat(ep.id, render, &rate, &channels));
        CHECK(rate >= 8000 && rate <= 768000);
        CHECK(channels > 0);

        CHECK_EQ_W(EndpointNameById(ep.id, render), ep.name);
    }
    CHECK(defaults <= 1);

    const std::wstring def = DefaultEndpointId(render);
    if (!eps.empty() && !def.empty())
    {
        // The default device is normally one of those listed - unless it is
        // hidden, which a default device is not in practice.
        CHECK(ids.count(def) == 1);
        CHECK(defaults == 1);
        CHECK(DeviceForEndpoint(L"", render) == DeviceForEndpoint(def, render));
        int r1 = 0, r2 = 0;
        CHECK(QueryEndpointFormat(L"", render, &r1, nullptr));
        CHECK(QueryEndpointFormat(def, render, &r2, nullptr));
        CHECK(r1 == r2);
    }

    CHECK(DeviceForEndpoint(L"no.such.device.uid", render) == 0);
    CHECK(!QueryEndpointFormat(L"no.such.device.uid", render, nullptr, nullptr));
    CHECK_EQ_W(EndpointNameById(L"", render), L"System default");
    CHECK_EQ_W(EndpointNameById(L"no.such.device.uid", render), L"");
}

static void CheckInterfaces()
{
    const std::vector<AudioEndpoint> all = AsioDrivers(-1);
    const std::vector<AudioEndpoint> ins = AsioDrivers(1);
    const std::vector<AudioEndpoint> outs = AsioDrivers(0);
    std::printf("%zu interfaces (%zu with inputs, %zu with outputs)\n",
                all.size(), ins.size(), outs.size());

    std::set<std::wstring> any;
    for (const AudioEndpoint& ep : all) any.insert(ep.id);
    for (const AudioEndpoint& ep : ins) CHECK(any.count(ep.id) == 1);
    for (const AudioEndpoint& ep : outs) CHECK(any.count(ep.id) == 1);
    CHECK(all.size() <= ins.size() + outs.size());

    for (const AudioEndpoint& ep : all)
    {
        AsioFacts f;
        AsioQueryDriver(ep.id, &f);
        CHECK(f.ok);
        CHECK(f.rate >= 8000);
        CHECK(f.bufferFrames > 0);
        CHECK(f.bufferMin <= f.bufferFrames && f.bufferFrames <= f.bufferMax);
        CHECK(!f.inNames.empty() || !f.outNames.empty());
        for (const std::wstring& n : f.inNames) CHECK(!n.empty());
        for (const std::wstring& n : f.outNames) CHECK(!n.empty());
        // The rate it is running at is one it offers.
        bool offered = f.rates.empty();
        for (int r : f.rates) if (r == f.rate) offered = true;
        CHECK(offered);

        int rate = 0;
        CHECK(AsioQueryRate(ep.id, &rate));
        CHECK(rate == f.rate);
        std::printf("  %s: %d Hz, buffer %d (%d-%d), %zu in, %zu out\n",
                    Utf8(ep.name).c_str(), f.rate, f.bufferFrames, f.bufferMin,
                    f.bufferMax, f.inNames.size(), f.outNames.size());
    }

    AsioFacts none;
    AsioQueryDriver(L"no.such.device.uid", &none);
    CHECK(!none.ok);
    CHECK(!none.why.empty());
    int rate = 0;
    CHECK(!AsioQueryRate(L"no.such.device.uid", &rate));
}

static void CheckBlockTypes()
{
    // The two process tap types ask the taps area, which is checked there.
    CHECK(BlockTypeAvailable(BT_INPUT_DEVICE));
    CHECK(BlockTypeAvailable(BT_OUTPUT_DEVICE));
    CHECK(BlockTypeAvailable(BT_INPUT_ASIO));
    CHECK(BlockTypeAvailable(BT_OUT_ASIO));
    CHECK(BlockTypeAvailable(BT_INPUT_STREAM));
}

// A ring at ratio 1.0 is bit-for-bit passthrough, and a flood past its
// ceiling is one glitch, not one per frame.
static void CheckRing()
{
    Ring ring(1000, 500, 100);
    std::vector<float> in(300 * kChannels), out(200 * kChannels);
    for (size_t i = 0; i < in.size(); ++i) in[i] = (float)i;
    ring.Write(in.data(), 300);
    CHECK(ring.Count() == 300);
    CHECK(ring.Read(out.data(), 200) == 200);
    bool same = true;
    for (size_t i = 0; i < out.size(); ++i) if (out[i] != in[i]) same = false;
    CHECK(same);
    CHECK(ring.Glitches() == 0);

    std::vector<float> flood(1000 * kChannels, 0.5f);
    ring.Write(flood.data(), 1000);
    CHECK(ring.Count() == 500);
    CHECK(ring.Glitches() == 1);
    ring.Clear();
    CHECK(ring.Count() == 0);
    ring.PrimeSilence(50);
    CHECK(ring.Count() == 50);
}

// The converters run in an IOProc with everything allocated up front. What is
// checked is the arithmetic: a pull always hands back exactly what was asked
// for, and over a long run the input consumed is in the ratio of the rates.
static void CheckConverters()
{
    const int in = 44100, out = 48000;

    ca::PullResampler pull;
    CHECK(pull.Prepare(in, out));
    CHECK(pull.Engaged());
    size_t produced = 0;
    std::vector<float> buf(4096 * kChannels);
    const size_t sizes[] = { 512, 511, 1, 4096, 128, 333 };
    size_t asked = 0;
    for (int round = 0; round < 200; ++round)
        for (size_t n : sizes)
        {
            pull.Pull(buf.data(), n, [&](float* dst, size_t k) {
                for (size_t i = 0; i < k * kChannels; ++i) dst[i] = 0.25f;
                produced += k;
            });
            asked += n;
        }
    const double expect = (double)asked * in / out;
    std::printf("pull: asked %zu at %d, produced %zu at %d (expected %.0f)\n",
                asked, out, produced, in, expect);
    CHECK_NEAR((double)produced, expect, expect * 0.002 + 2048);
    // Settled DC comes through at its own level.
    CHECK_NEAR(buf[100], 0.25, 0.01);

    ca::PushResampler push;
    CHECK(push.Prepare(out, in));
    size_t got = 0;
    std::vector<float> block(4100 * kChannels, -0.5f);
    size_t fed = 0;
    float last = 0.0f;
    for (int round = 0; round < 100; ++round)
    {
        const size_t n = (round % 3 == 0) ? 4100 : 480;
        push.Push(block.data(), n, [&](const float* p, size_t k) {
            got += k;
            if (k) last = p[(k - 1) * kChannels];
        });
        fed += n;
    }
    const double want = (double)fed * in / out;
    std::printf("push: fed %zu at %d, got %zu at %d (expected %.0f)\n",
                fed, out, got, in, want);
    CHECK_NEAR((double)got, want, 64);
    CHECK_NEAR(last, -0.5, 0.01);

    // Equal rates are no conversion at all.
    ca::PullResampler same;
    CHECK(same.Prepare(48000, 48000));
    CHECK(!same.Engaged());
}

void RunTests()
{
    CheckRing();
    CheckConverters();
    CheckBlockTypes();
    CheckEndpoints(true);
    CheckEndpoints(false);
    CheckInterfaces();
}
