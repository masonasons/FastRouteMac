// The plugin hosts, against whatever CLAP, VST3 and Audio Unit effects are
// actually installed - because none of it can be faked: whether a module
// loads, whether it says it is an effect, whether it will run at 48 kHz and
// hand back finite numbers. A small, bounded sample of each format is loaded,
// started, asked for its parameters, fed silence and then a tone in odd sized
// chunks, checked for NaN, has a parameter set and read back, and is asked to
// describe a value. Then the same through the effect block, the path a running
// session takes, plus blocks whose plugin does not exist, which must leave the
// audio exactly alone.
//
// On a machine with nothing installed (CI) the per-plugin checks are skipped
// and only the parts that need no plugin run. No editor window is opened and
// no audio device is touched.
#include "harness.h"
#include "model.h"
#include "audio/audio.h"
#include "plugins/plugins.h"

#include <CoreFoundation/CoreFoundation.h>
#include <unistd.h>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <mutex>
#include <thread>
#include <vector>

namespace {

// ---- a watchdog -----------------------------------------------------------
// A plugin that hangs would hang the whole run. Each plugin gets a deadline;
// past it, the harness says which plugin and exits, since a thread stuck in
// someone else's code cannot be got back.
std::mutex g_wdLock;
std::string g_wdWhat;
std::atomic<unsigned long long> g_wdDeadline{ 0 };

void WatchdogArm(const std::wstring& what, unsigned seconds)
{
    {
        std::lock_guard<std::mutex> g(g_wdLock);
        g_wdWhat = Utf8(what);
    }
    g_wdDeadline.store(GetTickCount64() + seconds * 1000ull);
}

void WatchdogDisarm() { g_wdDeadline.store(0); }

void StartWatchdog()
{
    std::thread([]() {
        for (;;)
        {
            SleepMs(100);
            const unsigned long long d = g_wdDeadline.load();
            if (d && GetTickCount64() > d)
            {
                std::lock_guard<std::mutex> g(g_wdLock);
                std::fprintf(stderr, "FAIL: %s did not finish in time; giving up.\n",
                             g_wdWhat.c_str());
                std::fflush(stderr);
                _exit(2);
            }
        }
    }).detach();
}

// ---- signals --------------------------------------------------------------
const int kRate = 48000;
const int kMaxBlock = 512;
// Odd sizes, one of them bigger than kMaxBlock so the hosts' own chunking is
// used, and a single frame.
const size_t kChunks[] = { 1, 7, 333, 512, 129, 1000, 64, 441 };

void Tone(std::vector<float>& buf, size_t frames, double* phase)
{
    buf.resize(frames * 2);
    for (size_t i = 0; i < frames; ++i)
    {
        const float v = 0.25f * (float)std::sin(*phase);
        *phase += 2.0 * M_PI * 440.0 / kRate;
        buf[i * 2] = v;
        buf[i * 2 + 1] = -v;
    }
}

bool AllFinite(const std::vector<float>& b)
{
    for (float v : b) if (!std::isfinite(v)) return false;
    return true;
}

// Runs `seconds` of silence or tone through `process` in the odd chunks.
template <class Proc>
bool Feed(Proc process, double seconds, bool tone)
{
    double phase = 0.0;
    size_t total = 0, k = 0;
    const size_t want = (size_t)(seconds * kRate);
    std::vector<float> buf;
    bool finite = true;
    while (total < want)
    {
        const size_t n = kChunks[k++ % (sizeof(kChunks) / sizeof(kChunks[0]))];
        if (tone) Tone(buf, n, &phase);
        else buf.assign(n * 2, 0.0f);
        process(buf.data(), n);
        if (!AllFinite(buf)) finite = false;
        total += n;
    }
    return finite;
}

// ---- choosing what to try -------------------------------------------------
// Plugins that are known to load quietly - no licence nag, no authorisation
// window - are preferred, so the run does not put anything on screen. Others
// are only tried when none of those is installed.
bool Preferred(const PluginDesc& d)
{
    const std::wstring v = WLower(d.vendor), n = WLower(d.name);
    if (d.format == PlugFormat::Au) return v == L"apple";
    return v.find(L"surge") != std::wstring::npos || n.find(L"surge") != std::wstring::npos;
}

std::vector<PluginDesc> Sample(const std::vector<PluginDesc>& all, PlugFormat f, size_t most)
{
    std::vector<PluginDesc> out;
    for (const PluginDesc& d : all)
        if (d.format == f && Preferred(d) && out.size() < most) out.push_back(d);
    if (out.empty() && std::getenv("FR_TEST_ANY_PLUGIN"))
        for (const PluginDesc& d : all)
            if (d.format == f && out.size() < most) out.push_back(d);
    return out;
}

// ---- one plugin, directly -------------------------------------------------
void TryInstance(const PluginDesc& d)
{
    std::printf("  %s [%s]\n", Utf8(d.Label()).c_str(), Utf8(d.uid).c_str());
    std::wstring err;
    std::unique_ptr<PluginInstance> p = LoadPlugin(d, &err);
    CHECK(p != nullptr);
    if (!p) { std::fprintf(stderr, "    would not load: %s\n", Utf8(err).c_str()); return; }

    CHECK(p->Start(kRate, kMaxBlock, &err));
    const std::vector<PlugParam>& params = p->Params();
    std::printf("    %zu parameters, latency %d frames, editor %s\n", params.size(),
                p->LatencyFrames(), p->HasEditor() ? "yes" : "no");

    auto proc = [&](float* b, size_t n) { p->Process(b, n); };
    CHECK(Feed(proc, 0.25, false));
    CHECK(Feed(proc, 0.5, true));

    // One continuous parameter (or a stepped one, if that is all there is) is
    // set a quarter of the way up its range and read back.
    const PlugParam* pick = nullptr;
    for (const PlugParam& q : params) if (!q.stepped && q.maxValue > q.minValue) { pick = &q; break; }
    if (!pick) for (const PlugParam& q : params) if (q.maxValue > q.minValue) { pick = &q; break; }
    if (pick)
    {
        const double span = pick->maxValue - pick->minValue;
        double want = pick->minValue + 0.25 * span;
        if (pick->stepped && pick->steps > 0)
            want = pick->minValue + span * std::round(0.25 * pick->steps) / pick->steps;
        p->SetParam(pick->id, want);
        CHECK_NEAR(p->GetParam(pick->id), want, 0.02 * span);
        // And again after a buffer, by which time a host that hands values to
        // the audio thread has delivered it and is reading the plugin itself.
        CHECK(Feed(proc, 0.05, true));
        const double got = p->GetParam(pick->id);
        CHECK_NEAR(got, want, 0.02 * span);
        const std::wstring text = p->ParamText(pick->id, got);
        CHECK(!text.empty());
        std::printf("    %s set to %s\n", Utf8(pick->name).c_str(), Utf8(text).c_str());
    }
    p->Stop();
}

// ---- the same plugin as an effect block -----------------------------------
Block PluginBlock(const PluginDesc& d)
{
    Block b;
    b.typeId = BT_FX_PLUGIN;
    b.plugFormat = (int)d.format;
    b.plugPath = d.path;
    b.plugUid = d.uid;
    b.plugName = d.name;
    return b;
}

void TryBlock(const PluginDesc& d)
{
    Block b = PluginBlock(d);
    // A stored value, pushed in by Configure as a session start would.
    {
        std::wstring err;
        std::unique_ptr<PluginInstance> p = LoadPlugin(d, &err);
        if (p)
            for (const PlugParam& q : p->Params())
                if (!q.stepped && q.maxValue > q.minValue)
                {
                    b.plugParams.push_back({ q.id, q.minValue + 0.5 * (q.maxValue - q.minValue) });
                    break;
                }
    }
    std::unique_ptr<Effect> fx = MakePluginEffect();
    std::wstring err;
    CHECK(fx->Start(kRate, &err));
    const size_t logBefore = ErrorLogEntries().size();
    fx->Configure(b);
    CHECK(ErrorLogEntries().size() == logBefore);      // it loaded
    auto proc = [&](float* buf, size_t n) { fx->Process(buf, n); };
    CHECK(Feed(proc, 0.25, false));
    CHECK(Feed(proc, 0.5, true));
    // Applying the same block again is a parameter push, not a reload.
    fx->Configure(b);
    CHECK(Feed(proc, 0.05, true));
    CHECK(fx->StatusText().empty());                   // nothing non-finite
}

// A block whose plugin is not there: the audio comes through untouched and
// the error log says why.
void TryMissing(PlugFormat f, const std::wstring& path, const std::wstring& uid)
{
    PluginDesc d;
    d.format = f;
    d.path = path;
    d.uid = uid;
    d.name = L"Missing Test Plugin";
    Block b = PluginBlock(d);

    std::unique_ptr<Effect> fx = MakePluginEffect();
    std::wstring err;
    CHECK(fx->Start(kRate, &err));
    const size_t logBefore = ErrorLogEntries().size();
    fx->Configure(b);
    const std::vector<LogEntry> log = ErrorLogEntries();
    CHECK(log.size() == logBefore + 1);
    if (log.size() > logBefore)
    {
        CHECK(log.back().text.find(L"Missing Test Plugin") != std::wstring::npos);
        std::printf("  missing %s: %s\n", Utf8(PlugFormatName(f)).c_str(),
                    Utf8(log.back().text).c_str());
    }

    double phase = 0.0;
    std::vector<float> in, out;
    for (size_t n : kChunks)
    {
        Tone(in, n, &phase);
        out = in;
        fx->Process(out.data(), n);
        CHECK(out == in);
    }
}

}   // namespace

void RunTests()
{
    StartWatchdog();

    // ---- what needs no plugin -------------------------------------------
    CHECK(PlugFormatFromInt(0) == PlugFormat::Clap);
    CHECK(PlugFormatFromInt(1) == PlugFormat::Vst3);
    CHECK(PlugFormatFromInt(2) == PlugFormat::Au);
    CHECK(PlugFormatFromInt(7) == PlugFormat::Clap);

    PluginDesc au;
    au.format = PlugFormat::Au;
    au.name = L"AUDelay";
    CHECK_EQ_W(au.Label(), L"AUDelay (AU)");
    PluginEntry pe;
    pe.format = 2;
    pe.name = L"AUDelay";
    CHECK_EQ_W(pe.Label(), L"AUDelay (AU)");
    Block ab;
    ab.typeId = BT_FX_PLUGIN;
    ab.plugFormat = 2;
    ab.plugName = L"AUDelay";
    ab.plugPath = L"au:aufx dely appl";
    CHECK_EQ_W(ab.TypeName(), L"AUDelay (AU)");
    CHECK(ab.IsConfigured());

    for (const std::wstring& f : DefaultPluginFolders())
    {
        CHECK(DirectoryExists(f));
        CHECK(f.find(L"/Library/Audio/Plug-Ins/") != std::wstring::npos);
    }

    // A folder of things that look like plugins and are not: empty bundles,
    // a bundle with a "plugin" hidden inside it, nesting. Nothing is found and
    // nothing falls over.
    {
        const std::wstring root = TempDir() + FormatW(L"fr_plugscan_%lu", SelfPid());
        MakeDirs(root + L"/Broken.clap/Contents/MacOS");
        MakeDirs(root + L"/Broken.vst3/Contents/MacOS");
        MakeDirs(root + L"/Some.component/Contents/Inner.clap");
        MakeDirs(root + L"/a/b/c/d");
        if (FILE* f = WFopen(root + L"/a/b/NotAPlugin.clap", "wb")) { std::fputs("x", f); std::fclose(f); }
        CHECK(ScanPluginFolder(root).empty());
        CHECK(ScanPluginFolder(root + L"/does-not-exist").empty());
        CHECK(ScanPluginFolder(L"").empty());
        std::string cmd = "rm -rf '" + Utf8(root) + "'";
        CHECK(std::system(cmd.c_str()) == 0);
    }

    // Blocks whose plugin is not there, in every format.
    TryMissing(PlugFormat::Clap, L"/nonexistent/Nothing.clap", L"com.example.nothing");
    TryMissing(PlugFormat::Vst3, L"/nonexistent/Nothing.vst3",
               L"00112233445566778899AABBCCDDEEFF");
    TryMissing(PlugFormat::Au, L"au:aufx zzzz zzzz", L"aufx zzzz zzzz");
    TryMissing(PlugFormat::Au, L"au:nonsense", L"nonsense");

    // ---- the installed plugins ------------------------------------------
    // Scanning loads every module it finds, and some vendors' modules put up
    // windows of their own (licence and authorisation prompts) just for being
    // loaded. So by default only bundles known to load quietly are scanned -
    // through a folder of links to them, which exercises the same walk - and
    // the whole of the default folders only when FR_TEST_SCAN_ALL is set.
    // The Audio Unit list loads nothing, so it is always read in full.
    const unsigned long long t0 = GetTickCount64();
    const std::wstring home = HomeDir();
    const std::wstring quiet[] = {
        L"/Library/Audio/Plug-Ins/CLAP/Surge XT Effects.clap",
        L"/Library/Audio/Plug-Ins/CLAP/Surge XT.clap",           // a synth: must be left out
        L"/Library/Audio/Plug-Ins/VST3/Surge XT Effects.vst3",
        L"/Library/Audio/Plug-Ins/VST3/Surge XT.vst3",           // likewise
    };
    const std::wstring links = TempDir() + FormatW(L"fr_pluglinks_%lu", SelfPid());
    MakeDirs(links + L"/nested");
    size_t linked = 0;
    for (const std::wstring& q : quiet)
    {
        if (!FileExists(q)) continue;
        const std::wstring leaf = q.substr(q.rfind(L'/') + 1);
        const std::wstring at = links + (linked % 2 ? L"/nested/" : L"/") + leaf;
        if (symlink(Utf8(q).c_str(), Utf8(at).c_str()) == 0) ++linked;
    }

    std::vector<std::wstring> folders;
    if (std::getenv("FR_TEST_SCAN_ALL")) folders = DefaultPluginFolders();
    else if (linked) folders.push_back(links);

    std::vector<PluginDesc> all;
    for (const std::wstring& f : folders)
    {
        WatchdogArm(L"scanning " + f, 180);
        for (const PluginDesc& d : ScanPluginFolder(f)) all.push_back(d);
    }
    WatchdogArm(L"listing Audio Units", 30);
    const std::vector<PluginDesc> aus = ScanAudioUnits();
    WatchdogDisarm();
    all.insert(all.end(), aus.begin(), aus.end());

    size_t counts[3] = { 0, 0, 0 };
    for (const PluginDesc& d : all)
    {
        counts[(int)d.format]++;
        CHECK(!d.path.empty());
        CHECK(!d.uid.empty());
        CHECK(!d.name.empty());
        if (d.format == PlugFormat::Vst3) CHECK(d.uid.size() == 32);
        if (d.format == PlugFormat::Au)
        {
            CHECK(d.uid.size() == 14);
            CHECK(d.path == L"au:" + d.uid);
        }
    }
    std::printf("scan: %zu CLAP, %zu VST3, %zu AU in %llu ms\n", counts[0], counts[1],
                counts[2], GetTickCount64() - t0);

    // Instruments are left out: Surge XT is a synth, and only its effects
    // bundle belongs in the library.
    for (const PluginDesc& d : all)
    {
        if (d.format == PlugFormat::Au) continue;
        const std::wstring leaf = d.path.substr(d.path.rfind(L'/') + 1);
        CHECK(leaf != L"Surge XT.vst3" && leaf != L"Surge XT.clap");
    }

    // The scan as Settings runs it: the walk on a worker thread, each module
    // questioned on the main thread, which keeps its run loop turning.
    if (!folders.empty())
    {
        const std::wstring f = folders.front();
        std::atomic<bool> done{ false };
        size_t found = 0;
        WatchdogArm(L"scanning from a worker thread", 180);
        std::thread worker([&]() { found = ScanPluginFolder(f).size(); done.store(true); });
        while (!done.load()) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        worker.join();
        WatchdogDisarm();
        size_t direct = 0;
        for (const PluginDesc& d : all) if (d.path.compare(0, f.size() + 1, f + L"/") == 0) ++direct;
        CHECK(found == direct);
    }

    for (PlugFormat f : { PlugFormat::Clap, PlugFormat::Vst3, PlugFormat::Au })
    {
        const std::vector<PluginDesc> pick = Sample(all, f, 3);
        if (pick.empty())
        {
            std::printf("%s: nothing suitable installed; skipped\n", Utf8(PlugFormatName(f)).c_str());
            continue;
        }
        std::printf("%s:\n", Utf8(PlugFormatName(f)).c_str());
        for (const PluginDesc& d : pick)
        {
            WatchdogArm(d.Label(), 60);
            TryInstance(d);
            TryBlock(d);
            WatchdogDisarm();
        }
    }

    std::string rm = "rm -rf '" + Utf8(links) + "'";
    CHECK(std::system(rm.c_str()) == 0);
}
