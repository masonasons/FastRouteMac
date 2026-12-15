// Device loss and recovery, as decisions.
//
// Nothing can be unplugged from a test, so what happens when something is
// unplugged is decided by plain functions (src/audio/recovery.h) and checked
// here: which present device a block means when its saved UID has gone, what
// a stream says to the log and to the session window as its device goes and
// comes back, when a stream that has stopped being called counts as stopped,
// and how much audio the stand-in clock owes the graph.
//
// The last parts ask Core Audio which devices there are, read only, to check
// that a device can be found by its name when its UID is not the one saved;
// and start streams, renderers and a whole session on devices that do not
// exist, to check that a block waits for a missing device rather than
// refusing to start, says so once, and that the stand-in clock keeps time.
// No device is opened, started or changed: none of them is there to open.
#include "harness.h"
#include "audio/audio.h"
#include "audio/cadevice.h"
#include "audio/recovery.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <random>
#include <mach/mach.h>

using namespace recovery;

namespace {

PresentDevice Dev(const wchar_t* uid, const wchar_t* name, int ins, int outs,
                  bool hidden = false)
{
    PresentDevice d;
    d.uid = uid;
    d.name = name;
    d.ins = ins;
    d.outs = outs;
    d.hidden = hidden;
    return d;
}

std::wstring UidOf(const std::vector<PresentDevice>& v, const Choice& c)
{
    return c.index >= 0 ? v[(size_t)c.index].uid : std::wstring();
}

void TestChooseDevice()
{
    const std::vector<PresentDevice> here = {
        Dev(L"BuiltInSpeakerDevice", L"MacBook Pro Speakers", 0, 2),
        Dev(L"BuiltInMicrophoneDevice", L"MacBook Pro Microphone", 1, 0),
        // The microphone in another USB port: the location in the UID moved.
        Dev(L"AppleUSBAudioEngine:Kingston:HyperX Quadcast:4120:2", L"HyperX Quadcast", 2, 0),
        Dev(L"AppleUSBAudioEngine:Kingston:HyperX Quadcast:4120:1", L"HyperX Quadcast", 0, 2),
        Dev(L"Aggregate-1", L"Studio", 0, 0),
        Dev(L"hidden-half", L"USB Audio", 2, 2, true),
    };
    const std::wstring def = L"BuiltInSpeakerDevice";

    // The saved UID, present: that, whatever the name says now.
    Choice c = ChooseDevice(L"BuiltInMicrophoneDevice", L"Old name", true, false, here, def);
    CHECK(c.how == Match::Exact);
    CHECK_EQ_W(UidOf(here, c), L"BuiltInMicrophoneDevice");

    // Present, without channels in the direction: still that device, said so.
    c = ChooseDevice(L"Aggregate-1", L"Studio", false, true, here, def);
    CHECK(c.how == Match::NoChannels);
    c = ChooseDevice(L"BuiltInMicrophoneDevice", L"MacBook Pro Microphone", false, true, here, def);
    CHECK(c.how == Match::NoChannels);

    // The USB port case: the saved UID is gone, the name stands in, and the
    // direction decides between the input and output halves of the device.
    c = ChooseDevice(L"AppleUSBAudioEngine:Kingston:HyperX Quadcast:4110:2", L"HyperX Quadcast",
                     true, false, here, def);
    CHECK(c.how == Match::ByName);
    CHECK(c.candidates == 1);
    CHECK_EQ_W(UidOf(here, c), L"AppleUSBAudioEngine:Kingston:HyperX Quadcast:4120:2");
    c = ChooseDevice(L"AppleUSBAudioEngine:Kingston:HyperX Quadcast:4110:1", L"HyperX Quadcast",
                     false, true, here, def);
    CHECK(c.how == Match::ByName);
    CHECK_EQ_W(UidOf(here, c), L"AppleUSBAudioEngine:Kingston:HyperX Quadcast:4120:1");

    // A name that only exists in the other direction is no match.
    c = ChooseDevice(L"gone", L"MacBook Pro Speakers", true, false, here, def);
    CHECK(c.how == Match::None);
    CHECK(c.index < 0);

    // Case is forgiven, but only when nothing matches exactly.
    c = ChooseDevice(L"gone", L"hyperx quadcast", true, false, here, def);
    CHECK(c.how == Match::ByName);
    CHECK_EQ_W(UidOf(here, c), L"AppleUSBAudioEngine:Kingston:HyperX Quadcast:4120:2");

    // A hidden device is part of something else, and never stands in.
    c = ChooseDevice(L"gone", L"USB Audio", true, true, here, def);
    CHECK(c.how == Match::None);

    // Nothing to go on.
    c = ChooseDevice(L"gone", L"", true, false, here, def);
    CHECK(c.how == Match::None);
    c = ChooseDevice(L"gone", L"Never had one of these", true, false, here, def);
    CHECK(c.how == Match::None);

    // The system default, in the direction asked for.
    c = ChooseDevice(L"", L"System default", false, true, here, def);
    CHECK(c.how == Match::Default);
    CHECK_EQ_W(UidOf(here, c), def);
    c = ChooseDevice(L"", L"System default", true, false, here, def);
    CHECK(c.how == Match::None);           // the default output has no inputs
    c = ChooseDevice(L"", L"System default", false, true, here, L"");
    CHECK(c.how == Match::None);           // there is no default at all
}

void TestChooseAmongSeveral()
{
    // Two identical headsets: the one whose UID shares most with the saved
    // one, and among equals the lowest UID - the same answer whatever order
    // the system lists them in.
    std::vector<PresentDevice> here = {
        Dev(L"USB:Acme:Headset:2200:1", L"Acme Headset", 1, 2),
        Dev(L"USB:Acme:Headset:3100:1", L"Acme Headset", 1, 2),
        Dev(L"BT:00-11-22", L"Acme Headset", 1, 2),
        Dev(L"BuiltInSpeakerDevice", L"MacBook Pro Speakers", 0, 2),
    };
    std::mt19937 rng(7);
    for (int round = 0; round < 20; ++round)
    {
        std::shuffle(here.begin(), here.end(), rng);
        Choice c = ChooseDevice(L"USB:Acme:Headset:3000:1", L"Acme Headset", false, true, here,
                                L"");
        CHECK(c.how == Match::ByName);
        CHECK(c.candidates == 3);
        CHECK_EQ_W(UidOf(here, c), L"USB:Acme:Headset:3100:1");

        // Equal prefixes: the lowest UID.
        c = ChooseDevice(L"Something:else", L"Acme Headset", false, true, here, L"");
        CHECK_EQ_W(UidOf(here, c), L"BT:00-11-22");
    }
}

void TestChooseAvoidsInUse()
{
    // Two identical microphones. The session records from one (saved, and
    // open, as unit A); the other block's unit B was lost and comes back in
    // another port as B2. B2 is the stand-in, never A: taking A would be the
    // other block's device, perhaps the microphone it is recording.
    const std::vector<PresentDevice> here = {
        Dev(L"USB:Acme:Mic:1000:A", L"Acme Mic", 1, 0),
        Dev(L"USB:Acme:Mic:2000:B2", L"Acme Mic", 1, 0),
    };
    const std::vector<InUse> open = { { L"USB:Acme:Mic:1000:A", L"USB:Acme:Mic:1000:A" } };
    Choice c = ChooseDevice(L"USB:Acme:Mic:1000:B", L"Acme Mic", true, false, here, L"", open);
    CHECK(c.how == Match::ByName);
    CHECK(c.candidates == 2);
    CHECK(c.taken == 1);
    CHECK_EQ_W(UidOf(here, c), L"USB:Acme:Mic:2000:B2");

    // B not back at all: A alone matches the name, and it is somebody else's.
    // No stand-in; the block waits.
    const std::vector<PresentDevice> onlyA = { here[0] };
    c = ChooseDevice(L"USB:Acme:Mic:1000:B", L"Acme Mic", true, false, onlyA, L"", open);
    CHECK(c.how == Match::None);
    CHECK(c.index < 0);
    CHECK(c.taken == 1);

    // Open on the default counts as another block's too ("" is not B).
    c = ChooseDevice(L"USB:Acme:Mic:1000:B", L"Acme Mic", true, false, onlyA, L"",
                     { { L"USB:Acme:Mic:1000:A", L"" } });
    CHECK(c.how == Match::None);

    // The same unit used by two blocks saved with the same UID - two sessions
    // sharing a microphone that moved port - is shared: both mean it.
    const std::vector<InUse> sameUnit = { { L"USB:Acme:Mic:2000:B2", L"USB:Acme:Mic:1000:B" } };
    c = ChooseDevice(L"USB:Acme:Mic:1000:B", L"Acme Mic", true, false, here, L"", sameUnit);
    CHECK(c.how == Match::ByName);
    CHECK_EQ_W(UidOf(here, c), L"USB:Acme:Mic:2000:B2");

    // Both namesakes taken: none.
    c = ChooseDevice(L"USB:Acme:Mic:9", L"Acme Mic", true, false, here, L"",
                     { { L"USB:Acme:Mic:1000:A", L"x" }, { L"USB:Acme:Mic:2000:B2", L"y" } });
    CHECK(c.how == Match::None);
    CHECK(c.taken == 2);

    // Use never stops an exact UID: that is the block's own device.
    c = ChooseDevice(L"USB:Acme:Mic:1000:A", L"Acme Mic", true, false, here, L"",
                     { { L"USB:Acme:Mic:1000:A", L"other" } });
    CHECK(c.how == Match::Exact);
}

void TestSleepGap()
{
    // Ticks every half second, then nothing for a night: the first tick
    // after says so, once, and the ones after it are ordinary again.
    SleepGap g(3000);
    g.Reset(1000);
    for (uint64_t t = 1500; t <= 10000; t += 500) CHECK(!g.Slept(t));
    CHECK(g.Slept(10000 + 8ull * 3600 * 1000));
    CHECK(!g.Slept(10000 + 8ull * 3600 * 1000 + 500));
    // Exactly the gap is not a sleep; just past it is.
    SleepGap e(3000);
    e.Reset(0);
    CHECK(!e.Slept(3000));
    CHECK(e.Slept(6001));
    // Never reset: the first tick only starts the measure.
    SleepGap f(3000);
    CHECK(!f.Slept(999999));
}

void TestHealthNamedDevice()
{
    StreamHealth h;
    h.Describe(L"HyperX Quadcast", false, false);
    CHECK_EQ_W(h.Opened(1000), L"");                // a first open says nothing
    CHECK_EQ_W(h.Status(1000), L"");

    // Unplugged: one line, and the status says it is waiting.
    const std::wstring gone = h.Lost();
    CHECK(gone.find(L"HyperX Quadcast was disconnected") == 0);
    CHECK_EQ_W(h.Lost(), L"");                      // every retry after: nothing
    CHECK_EQ_W(h.Lost(), L"");
    CHECK_EQ_W(h.Status(2000), L"HyperX Quadcast is not connected; waiting for it.");
    CHECK(h.Current() == StreamHealth::State::Waiting);

    // Back: one line, and the status says so for a while, then nothing.
    CHECK_EQ_W(h.Opened(5000), L"HyperX Quadcast is back.");
    CHECK_EQ_W(h.Status(5000), L"HyperX Quadcast is back.");
    CHECK_EQ_W(h.Status(5000 + StreamHealth::kBackShownMs - 1), L"HyperX Quadcast is back.");
    CHECK_EQ_W(h.Status(5000 + StreamHealth::kBackShownMs), L"");

    // A reopen for a new rate or new channels says nothing either way.
    CHECK_EQ_W(h.Reopening(), L"");
    CHECK_EQ_W(h.Status(30000), L"");
    CHECK_EQ_W(h.Opened(30100), L"");
    CHECK_EQ_W(h.Status(30100), L"");

    // Lost again: said again, once.
    CHECK(!h.Lost().empty());
    CHECK_EQ_W(h.Lost(), L"");
}

void TestHealthAbsentAtStart()
{
    StreamHealth h;
    h.Describe(L"Scarlett 2i2", false, true);
    CHECK(h.AbsentAtStart().find(L"Scarlett 2i2 is not connected.") == 0);
    CHECK_EQ_W(h.Status(0), L"No device called Scarlett 2i2 is connected; waiting for it.");
    CHECK_EQ_W(h.Lost(), L"");                      // the retries are silent
    CHECK_EQ_W(h.Opened(9000), L"Scarlett 2i2 is back.");
    CHECK_EQ_W(h.Status(9000), L"Scarlett 2i2 is back.");

    // With no name saved, it still says something a person can follow.
    StreamHealth n;
    n.Describe(L"", false, true);
    n.AbsentAtStart();
    CHECK_EQ_W(n.Status(0), L"The device this block uses is not connected; waiting for it.");
}

void TestHealthDefault()
{
    StreamHealth h;
    h.Describe(L"AirPods Pro", true, true);
    h.Opened(0);
    // Lost with nothing to replace it.
    CHECK(h.Lost().find(L"AirPods Pro, the default output device, went away") == 0);
    CHECK_EQ_W(h.Status(10), L"There is no output device; waiting for one.");
    h.Describe(L"MacBook Pro Speakers", true, true);
    CHECK_EQ_W(h.Opened(20), L"Now using MacBook Pro Speakers, the default output device.");

    StreamHealth i;
    i.Describe(L"", true, false);
    CHECK(i.AbsentAtStart().find(L"There is no input device.") == 0);
    CHECK_EQ_W(i.Status(0), L"There is no input device; waiting for one.");
}

void TestHealthRefused()
{
    StreamHealth h;
    h.Describe(L"Babyface", false, true);
    h.Opened(0);
    const std::wstring why = L"Babyface is running at 44100 Hz and this session at 48000 Hz.";
    CHECK_EQ_W(h.Refused(why), why);
    CHECK_EQ_W(h.Refused(why), L"");                // once per reason
    CHECK_EQ_W(h.Status(1), why);
    CHECK_EQ_W(h.Refused(L"Another reason."), L"Another reason.");
    // Unplugged while refusing: the refusal was the announcement.
    CHECK_EQ_W(h.Lost(), L"");
    CHECK_EQ_W(h.Status(2), L"Babyface is not connected; waiting for it.");
    CHECK_EQ_W(h.Opened(3), L"Babyface is back.");
}

void TestHealthStalled()
{
    StreamHealth h;
    h.Describe(L"USB Codec", false, false);
    h.Opened(0);
    const std::wstring line = h.Stalled(L" (another application has it in exclusive use)");
    CHECK_EQ_W(line, L"USB Codec stopped running (another application has it in exclusive "
                     L"use). Restarting it.");
    CHECK(h.Status(1).find(L"USB Codec has stopped running") == 0);
    // Restarted, and still not running: nothing more in the log.
    CHECK_EQ_W(h.Opened(1000), L"");
    CHECK(h.Current() == StreamHealth::State::Stalled);
    CHECK_EQ_W(h.Stalled(L""), L"");
    CHECK_EQ_W(h.Opened(3000), L"");
    // Cycles again: one line.
    CHECK_EQ_W(h.Flowing(), L"USB Codec is running again.");
    CHECK_EQ_W(h.Flowing(), L"");
    CHECK(h.Current() == StreamHealth::State::Open);
    CHECK_EQ_W(h.Status(4000), L"");
}

void TestStallWatch()
{
    StallWatch w;
    w.Arm(100, 0, 4000);
    CHECK(!w.Flowing());
    unsigned long long cycles = 100;
    for (uint64_t t = 10; t <= 3000; t += 10) { ++cycles; CHECK(!w.Stalled(cycles, t)); }
    CHECK(w.Flowing());
    // Stops being called at 3 s; stalled once the grace has passed, once.
    CHECK(!w.Stalled(cycles, 6999));
    CHECK(w.Stalled(cycles, 7000));
    CHECK(!w.Stalled(cycles, 8000));
    CHECK(!w.Flowing());
    // Back by itself: flowing again, and the watch is live again.
    CHECK(!w.Stalled(cycles + 1, 8100));
    CHECK(w.Flowing());
    CHECK(w.FlowingFor(9100) == 1000);
    CHECK(w.Stalled(cycles + 1, 12100));

    // Never called at all after being opened.
    StallWatch n;
    n.Arm(0, 1000, 2500);
    CHECK(!n.Stalled(0, 3499));
    CHECK(n.Stalled(0, 3500));

    // Disarmed: never stalls.
    StallWatch d;
    d.Arm(0, 0, 100);
    d.Disarm();
    CHECK(!d.Stalled(0, 100000));
}

void TestBackoffAndLimit()
{
    Backoff b(1000, 30000);
    const uint64_t want[] = { 1000, 2000, 4000, 8000, 16000, 30000, 30000 };
    for (uint64_t w : want) CHECK(b.Next() == w);
    b.Reset();
    CHECK(b.Next() == 1000);

    RateLimit r(60000);
    CHECK(r.Allow(5));
    CHECK(!r.Allow(100));
    CHECK(!r.Allow(60004));
    CHECK(r.Allow(60005));
}

void TestStandbyPacer()
{
    // An hour at 48 kHz, woken every 5 ms give or take a lot: what it hands
    // out is the elapsed time at the rate, to the frame, however the wakes
    // fall.
    for (int rate : { 44100, 48000, 96000 })
    {
        StandbyPacer p;
        const uint64_t t0 = 123456789;
        p.Start(t0, rate);
        std::mt19937 rng((unsigned)rate);
        std::uniform_int_distribution<int> jitter(1000, 12000);    // 1 to 12 ms
        uint64_t t = t0, sum = 0, biggest = 0;
        while (t - t0 < 3600ull * 1000000ull)
        {
            t += (uint64_t)jitter(rng);
            const size_t n = p.Due(t);
            sum += n;
            if (n > biggest) biggest = n;
        }
        const uint64_t expect = (t - t0) * (uint64_t)rate / 1000000ull;
        CHECK(sum == expect);
        CHECK(p.Delivered() == expect);
        CHECK(p.Skipped() == 0);
        // No wake is asked for more than its own gap's worth.
        CHECK(biggest <= (uint64_t)rate * 12 / 1000 + 1);
    }

    // Held up for two seconds: a quarter of a second is made up, the rest is
    // let go and not owed afterwards.
    StandbyPacer p;
    p.Start(0, 48000);
    CHECK(p.Due(10000) == 480);
    const size_t burst = p.Due(2010000);
    CHECK(burst == 12000);
    CHECK(p.Skipped() == 96480 - 480 - 12000);
    CHECK(p.Due(2015000) == 240);
    CHECK(p.Delivered() + p.Skipped() == 2015000ull * 48000 / 1000000);

    // Not a clock: nothing owed.
    StandbyPacer z;
    z.Start(0, 0);
    CHECK(z.Due(1000000) == 0);
    // Time that has not moved, or moved backwards, owes nothing.
    StandbyPacer s;
    s.Start(5000, 48000);
    CHECK(s.Due(5000) == 0);
    CHECK(s.Due(4000) == 0);
}

// Read only: the devices on this machine, found by the name they were saved
// under when the UID saved with them is not theirs.
void TestFindByNameHere()
{
    const std::vector<PresentDevice> here = ca::PresentDevices();
    std::printf("%zu devices present\n", here.size());
    int tried = 0;
    for (const PresentDevice& d : here)
    {
        if (d.hidden || d.name.empty()) continue;
        const bool in = d.ins > 0, out = !in && d.outs > 0;
        if (!in && !out) continue;

        recovery::Choice how;
        std::wstring uid;
        const AudioObjectID exact = ca::FindDevice(d.uid, d.name, out, in, out, &how, &uid);
        CHECK(exact != kAudioObjectUnknown);
        CHECK(how.how == Match::Exact);
        CHECK_EQ_W(uid, d.uid);

        // The same device under a UID that no longer exists, as a USB device
        // in another port would be: found by its name, as a device of that
        // name (there may be two).
        const AudioObjectID moved = ca::FindDevice(d.uid + L":moved", d.name, out, in, out,
                                                   &how, &uid);
        CHECK(moved != kAudioObjectUnknown);
        CHECK(how.how == Match::ByName);
        CHECK_EQ_W(ca::NameOf(moved), d.name);
        ++tried;
    }
    std::printf("  %d found again by name\n", tried);

    recovery::Choice how;
    CHECK(ca::FindDevice(L"no.such.device.uid", L"No Such Device Anywhere", true, false, true,
                         &how) == kAudioObjectUnknown);
    CHECK(how.how == Match::None);

    // A clock device that is not here: the rate it last ran at, when known.
    CHECK(ClockRateFor(L"no.such.device.uid", L"No Such Device Anywhere") == 0);
    ca::NoteRate(L"no.such.device.uid", L"No Such Device Anywhere", 44100);
    CHECK(ClockRateFor(L"no.such.device.uid", L"No Such Device Anywhere") == 44100);
    CHECK(ca::LastKnownRate(L"another.uid", L"No Such Device Anywhere") == 44100);
}

size_t LogCount() { return ErrorLogEntries().size(); }

// Context switches of the whole process so far. getrusage's counts are not
// filled in on macOS; the task's event counters are.
long ContextSwitches()
{
    task_events_info_data_t e{};
    mach_msg_type_number_t n = TASK_EVENTS_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_EVENTS_INFO, (task_info_t)&e, &n) != KERN_SUCCESS)
        return 0;
    return (long)e.csw;
}

double SecondsSince(std::chrono::steady_clock::time_point t0)
{
    return std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
}

// A master output whose device is not there: it starts, says so once, and
// the stand-in clock pulls the graph in real time.
void TestMissingMaster()
{
    Block b;
    b.typeId = BT_OUTPUT_DEVICE;
    b.deviceId = L"net.fastroute.test.no-such-output";
    b.deviceName = L"FastRoute Test Output That Is Not There";

    std::atomic<unsigned long long> frames{ 0 };
    std::atomic<int> inside{ 0 }, overlapped{ 0 };
    DeviceRenderer r;
    r.Configure(b);
    Renderer::SourceFn src = [&](float* out, size_t n) {
        // Never pulled from two places at once.
        if (inside.fetch_add(1) != 0) overlapped.fetch_add(1);
        for (size_t i = 0; i < n * kChannels; ++i) out[i] = 0.0f;
        frames += n;
        inside.fetch_sub(1);
    };

    const size_t before = LogCount();
    std::wstring err;
    CHECK(r.Start(b.deviceId, 48000, src, &err));
    CHECK(err.empty());
    const auto t0 = std::chrono::steady_clock::now();
    SleepMs(300);
    const unsigned long long f0 = frames.load();
    const double s0 = SecondsSince(t0);
    SleepMs(2000);
    const unsigned long long f1 = frames.load();
    const double secs = SecondsSince(t0) - s0;
    const double perSec = (double)(f1 - f0) / secs;
    std::printf("stand-in clock: %.1f frames a second for 48000\n", perSec);
    CHECK_NEAR(perSec, 48000.0, 48000.0 * 0.02);
    CHECK(overlapped.load() == 0);

    // Two seconds of looking for it twice a second, and one line said.
    CHECK(LogCount() == before + 1);
    CHECK_EQ_W(r.StatusText(), L"No device called FastRoute Test Output That Is Not There "
                               L"is connected; waiting for it.");
    r.Stop();
    const unsigned long long f2 = frames.load();
    SleepMs(100);
    CHECK(frames.load() == f2);                 // stopped means stopped
    CHECK_EQ_W(r.StatusText(), L"");
}

// An input whose device is not there: it starts, plays silence, says so once.
void TestMissingInput()
{
    const size_t before = LogCount();
    std::unique_ptr<CaptureSource> c = MakeDeviceCapture(
        L"net.fastroute.test.no-such-input", 48000, L"FastRoute Test Input That Is Not There");
    std::wstring err;
    CHECK(c->Start(&err));
    std::vector<float> buf(480 * kChannels, 1.0f);
    for (int i = 0; i < 100; ++i)
    {
        c->Read(buf.data(), 480);
        SleepMs(10);
    }
    bool silent = true;
    for (float v : buf) if (v != 0.0f) silent = false;
    CHECK(silent);
    CHECK(LogCount() == before + 1);
    CHECK_EQ_W(c->StatusText(), L"No device called FastRoute Test Input That Is Not There "
                                L"is connected; waiting for it.");

    // Waiting is quiet. An input clocks nothing, so its watching thread
    // sleeps until its next look rather than waking every few milliseconds;
    // and a look for a device by name asks Core Audio about every device -
    // a round trip to coreaudiod each, and a context switch - so it is made
    // when the device list changes, and otherwise only every few seconds.
    // Counted as the process's context switches over two seconds with
    // nothing else running: one look at most is a hundred or so here, and
    // looking twice a second, as it did, was four hundred.
    const long c0 = ContextSwitches();
    SleepMs(2000);
    const long switches = ContextSwitches() - c0;
    std::printf("waiting input: %ld context switches in two seconds\n", switches);
    CHECK(switches < 200);
    c->Stop();
}

// An audio interface that is not there: both ends start and wait, and the
// one device is one status line.
void TestMissingInterface()
{
    Block in;
    in.typeId = BT_INPUT_ASIO;
    in.deviceId = L"net.fastroute.test.no-such-interface";
    in.deviceName = L"FastRoute Test Interface That Is Not There";
    in.asioInLeft = 0;
    in.asioInRight = 1;
    std::unique_ptr<CaptureSource> c = MakeAsioCapture(in, 48000);
    std::wstring err;
    CHECK(c->Start(&err));
    CHECK_EQ_W(c->StatusText(), L"No device called FastRoute Test Interface That Is Not There "
                                L"is connected; waiting for it.");
    c->Stop();
    CHECK_EQ_W(c->StatusText(), L"");
    AsioReleaseIfIdle();
}

// A whole session on devices that are not there: it starts, runs on the
// stand-in clock, and the status has a line for each missing device.
void TestMissingSession()
{
    Session s;
    s.name = L"Recovery test";
    Block in;
    in.typeId = BT_INPUT_DEVICE;
    in.deviceId = L"net.fastroute.test.session-input";
    in.deviceName = L"FastRoute Test Session Input";
    Block out;
    out.typeId = BT_OUTPUT_DEVICE;
    out.deviceId = L"net.fastroute.test.session-output";
    out.deviceName = L"FastRoute Test Session Output";
    s.blocks.push_back(in);
    s.blocks.push_back(out);

    const size_t before = LogCount();
    Engine e;
    std::wstring err;
    CHECK(e.Start(s, &err));
    if (!err.empty()) std::fprintf(stderr, "%s\n", Utf8(err).c_str());
    SleepMs(1200);
    Engine::Status st;
    e.GetStatus(&st);
    CHECK(st.rate == kDefaultRate);             // never seen: the default rate
    CHECK(st.blockStatus.size() == 2);
    CHECK(LogCount() == before + 2);
    for (const std::wstring& line : st.blockStatus)
        std::printf("  %s\n", Utf8(line).c_str());
    // Pulled in real time by the stand-in clock: the capture is being read.
    CHECK(st.framesOut > 40000);
    e.Stop();
}

}  // namespace

void RunTests()
{
    TestChooseDevice();
    TestChooseAmongSeveral();
    TestChooseAvoidsInUse();
    TestSleepGap();
    TestHealthNamedDevice();
    TestHealthAbsentAtStart();
    TestHealthDefault();
    TestHealthRefused();
    TestHealthStalled();
    TestStallWatch();
    TestBackoffAndLimit();
    TestStandbyPacer();
    TestFindByNameHere();
    TestMissingMaster();
    TestMissingInput();
    TestMissingInterface();
    TestMissingSession();
}
