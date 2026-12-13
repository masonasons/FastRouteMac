// The process side of Application and System Audio capture: which processes a
// tap takes or leaves out, checked against made-up process tables, the
// foreground filter, and a read-only look at the live process table.
//
// Nothing here creates a tap or an aggregate device - that would raise the
// System Audio Recording permission prompt - and nothing plays a sound.
#include "harness.h"
#include "audio/audio.h"
#include "audio/taps.h"

#include <unistd.h>
#include <algorithm>

namespace {

ProcessEntry P(unsigned long pid, unsigned long parent, const wchar_t* name)
{
    ProcessEntry e;
    e.pid = pid;
    e.parent = parent;
    e.exeName = name;
    return e;
}

AudioProcess A(unsigned long pid, const wchar_t* name = L"")
{
    AudioProcess a;
    a.pid = pid;
    a.exeName = name;
    return a;
}

bool Has(const std::vector<unsigned long>& v, unsigned long pid)
{
    return std::find(v.begin(), v.end(), pid) != v.end();
}

// A machine with a little of everything on it. FastRoute (pid 50) was started
// from a shell in Terminal, so Terminal and the shell are above it.
std::vector<ProcessEntry> Machine()
{
    return {
        P(1,   0,   L"launchd"),
        P(10,  1,   L"Terminal"),
        P(11,  10,  L"login"),
        P(12,  11,  L"zsh"),
        P(50,  12,  L"FastRoute"),
        P(51,  50,  L"FastRoute Plugin Scanner"),

        // Discord, the report on Windows: six processes of one name, the
        // browser process on top with the HIGHEST pid of them.
        P(905, 1,   L"Discord"),
        P(901, 905, L"Discord"),        // renderer
        P(902, 905, L"Discord"),        // GPU
        P(903, 905, L"Discord"),        // network service
        P(904, 905, L"Discord"),        // audio service

        // Chrome as it is on a Mac: helpers with names of their own.
        P(300, 1,   L"Google Chrome"),
        P(301, 300, L"Google Chrome Helper"),
        P(302, 300, L"Google Chrome Helper (Renderer)"),
        P(303, 300, L"Google Chrome Helper (GPU)"),

        // Steam starts the games, and its interface sounds come from a helper.
        P(400, 1,   L"steam_osx"),
        P(401, 400, L"steamwebhelper"),
        P(402, 400, L"Portal 2"),

        // Safari's audio comes out of an XPC service that launchd started;
        // EnumProcessTree files it under Safari by responsibility, so here it
        // already has Safari as its parent.
        P(600, 1,   L"Safari"),
        P(601, 600, L"com.apple.WebKit.WebContent"),
        P(602, 600, L"com.apple.WebKit.GPU"),
        P(603, 602, L"something the GPU process started"),
    };
}

void TestFoldParent()
{
    // An XPC helper: launchd is its parent, Safari is responsible for it.
    CHECK(FoldParent(602, 1, 600) == 600);
    // An application launchd started for itself keeps launchd.
    CHECK(FoldParent(600, 1, 600) == 1);
    // Responsibility unknown (the call is missing, or answered nothing).
    CHECK(FoldParent(602, 1, 0) == 1);
    // A real parent always wins: the shell is a better answer than Terminal.
    CHECK(FoldParent(50, 12, 10) == 12);
    // No parent at all, but somebody is responsible.
    CHECK(FoldParent(602, 0, 600) == 600);
    // launchd is never "responsible" in a way worth folding into.
    CHECK(FoldParent(602, 1, 1) == 1);
}

void TestSelectAppTarget()
{
    const std::vector<ProcessEntry> m = Machine();
    const std::vector<AudioProcess> quiet;

    // The top of the tree, although it has the highest pid of the six and
    // although the process playing is the audio service under it.
    CHECK(SelectAppCaptureTarget(m, quiet, L"Discord") == 905);
    CHECK(SelectAppCaptureTarget(m, { A(904) }, L"Discord") == 905);
    // Names are matched without regard to case.
    CHECK(SelectAppCaptureTarget(m, quiet, L"discord") == 905);
    CHECK(SelectAppCaptureTarget(m, quiet, L"GOOGLE CHROME") == 300);

    // A helper with a name of its own is its own root, and a different
    // capture: Steam takes every game; the web helper takes the interface.
    CHECK(SelectAppCaptureTarget(m, quiet, L"steam_osx") == 400);
    CHECK(SelectAppCaptureTarget(m, quiet, L"steamwebhelper") == 401);
    CHECK(SelectAppCaptureTarget(m, quiet, L"Google Chrome Helper (Renderer)") == 302);

    // Not running, and nothing asked.
    CHECK(SelectAppCaptureTarget(m, quiet, L"Spotify") == 0);
    CHECK(SelectAppCaptureTarget(m, quiet, L"") == 0);

    // Two separate copies of a program: the one with audio anywhere in its
    // tree, asked of the tree because the audio is in a helper.
    std::vector<ProcessEntry> two = {
        P(1, 0, L"launchd"),
        P(200, 1, L"Discord"), P(201, 200, L"Discord"),
        P(300, 1, L"Discord"), P(301, 300, L"Discord"),
    };
    CHECK(SelectAppCaptureTarget(two, { A(301) }, L"Discord") == 300);
    CHECK(SelectAppCaptureTarget(two, { A(201) }, L"Discord") == 200);
    // Neither playing: the lowest pid, which is at least a stable answer.
    CHECK(SelectAppCaptureTarget(two, quiet, L"Discord") == 200);

    // A table that contradicts itself (a loop) still gives an answer and does
    // not hang.
    std::vector<ProcessEntry> loop = { P(7, 8, L"x"), P(8, 7, L"x") };
    const unsigned long got = SelectAppCaptureTarget(loop, quiet, L"x");
    CHECK(got == 7 || got == 8);
}

void TestTrees()
{
    const std::vector<ProcessEntry> m = Machine();

    std::vector<unsigned long> t = ProcessTreeOf(m, 400);
    CHECK(t.size() == 3);
    CHECK(!t.empty() && t[0] == 400);
    CHECK(Has(t, 401) && Has(t, 402));

    // A child's tree is just the child: why the top is what gets captured.
    t = ProcessTreeOf(m, 401);
    CHECK(t.size() == 1);

    // Grandchildren, and helpers filed by responsibility.
    t = ProcessTreeOf(m, 600);
    CHECK(Has(t, 601) && Has(t, 602) && Has(t, 603));
    CHECK(!Has(t, 300));

    CHECK(ProcessTreeOf(m, 12345).empty());

    std::vector<ProcessEntry> loop = { P(7, 8, L"x"), P(8, 7, L"x") };
    CHECK(ProcessTreeOf(loop, 7).size() == 2);
}

void TestInclude()
{
    const std::vector<ProcessEntry> m = Machine();
    const unsigned long self = 50;

    std::vector<unsigned long> in = TapIncludePids(m, { 905 }, self);
    CHECK(in.size() == 5);
    CHECK(Has(in, 905) && Has(in, 904));

    // Two programs in one block, overlapping nowhere: both whole.
    in = TapIncludePids(m, { 300, 600 }, self);
    CHECK(in.size() == 8);

    // Naming the program FastRoute was started from takes everything in its
    // tree except FastRoute and what FastRoute started.
    in = TapIncludePids(m, { 10 }, self);
    CHECK(Has(in, 10) && Has(in, 12));
    CHECK(!Has(in, 50));
    CHECK(!Has(in, 51));

    // FastRoute itself named: nothing.
    CHECK(TapIncludePids(m, { 50 }, self).empty());
    // The same root twice is counted once.
    CHECK(TapIncludePids(m, { 400, 400 }, self).size() == 3);
}

void TestExclude()
{
    const std::vector<ProcessEntry> m = Machine();
    const unsigned long self = 50;

    // Nothing named: still FastRoute and what it started, always.
    std::vector<unsigned long> out = TapExcludePids(m, {}, self);
    CHECK(out.size() == 2);
    CHECK(Has(out, 50) && Has(out, 51));
    // But not what FastRoute was started from - Terminal's own sounds are
    // system audio like anybody else's.
    CHECK(!Has(out, 10));

    // Excluding an application excludes its children...
    out = TapExcludePids(m, { L"discord" }, self);
    for (unsigned long pid : { 901ul, 902ul, 903ul, 904ul, 905ul }) CHECK(Has(out, pid));
    CHECK(!Has(out, 300));

    // ...and the helpers it is responsible for, which is the macOS half of
    // the same rule.
    out = TapExcludePids(m, { L"Safari" }, self);
    CHECK(Has(out, 600) && Has(out, 602) && Has(out, 603));

    // Excluding a helper excludes the helper, not the program above it.
    out = TapExcludePids(m, { L"steamwebhelper" }, self);
    CHECK(Has(out, 401));
    CHECK(!Has(out, 400) && !Has(out, 402));

    // A self that is not in the table (it just started) is still left out.
    out = TapExcludePids(m, {}, 77777);
    CHECK(Has(out, 77777));
}

void TestSystemTargets()
{
    const std::vector<ProcessEntry> m = Machine();
    const unsigned long self = 50;

    // Discord's audio service, the Steam web helper, a game, FastRoute itself
    // and Terminal (above FastRoute) are all playing; Discord is excluded.
    std::vector<AudioProcess> audio = { A(904), A(401), A(402), A(50), A(10) };
    std::vector<unsigned long> t = SelectSystemCaptureTargets(audio, m, { L"Discord.EXE", L"discord" }, self);
    CHECK(!Has(t, 904));        // excluded with its parent
    CHECK(Has(t, 401) && Has(t, 402));
    CHECK(!Has(t, 50));         // never ourselves
    CHECK(!Has(t, 10));         // nor anything above us
    CHECK(t.size() == 2);

    // A process inside another target's tree is left to that capture.
    audio = { A(400), A(402), A(401) };
    t = SelectSystemCaptureTargets(audio, m, {}, self);
    CHECK(t.size() == 1 && Has(t, 400));

    // A duplicate and a pid of zero are ignored.
    audio = { A(300), A(300), A(0) };
    t = SelectSystemCaptureTargets(audio, m, {}, self);
    CHECK(t.size() == 1 && Has(t, 300));
}

void TestForegroundCandidate()
{
    struct Row { const wchar_t* bundle; const wchar_t* exe; bool ok; };
    static const Row rows[] = {
        { L"com.apple.Safari",               L"Safari",             true  },
        { L"com.google.Chrome",              L"Google Chrome",      true  },
        { L"com.hnc.Discord",                L"Discord",            true  },
        { L"com.apple.Music",                L"Music",              true  },
        { L"",                               L"some-unbundled-tool",true  },
        { L"com.apple.dock",                 L"Dock",               false },
        { L"com.apple.Dock",                 L"Dock",               false },   // case
        { L"com.apple.Spotlight",            L"Spotlight",          false },
        { L"com.apple.loginwindow",          L"loginwindow",        false },
        { L"com.apple.notificationcenterui", L"NotificationCenter", false },
        { L"com.apple.controlcenter",        L"ControlCenter",      false },
        { L"com.apple.systemuiserver",       L"SystemUIServer",     false },
        { L"com.apple.ScreenSaver.Engine",   L"ScreenSaverEngine",  false },
        { L"com.apple.WindowManager",        L"WindowManager",      false },
        { L"com.apple.SecurityAgent",        L"SecurityAgent",      false },
        { L"com.apple.VoiceOver",            L"VoiceOver",          false },
        { L"net.fastroute.FastRoute",        L"FastRoute",          false },
        { L"",                               L"FastRoute",          false },   // unbundled build
        { L"net.fastroute.FastRoute",        L"Renamed",            false },
        { L"",                               L"Dock",               false },
        { L"com.example.app",                L"",                   false },   // no name: nothing to capture
    };
    for (const Row& r : rows)
    {
        const bool got = ForegroundCandidate(r.bundle, r.exe);
        CHECK(got == r.ok);
        if (got != r.ok)
            std::fprintf(stderr, "  ForegroundCandidate(%s, %s)\n",
                         Utf8(r.bundle).c_str(), Utf8(r.exe).c_str());
    }
}

// Read only: the live process table, Core Audio's process list, NSWorkspace.
// None of these asks for any permission.
void TestLive()
{
    const unsigned long self = SelfPid();
    const std::vector<ProcessEntry> all = EnumProcessTree();
    CHECK(all.size() > 10);

    const ProcessEntry* me = nullptr;
    for (const ProcessEntry& e : all) if (e.pid == self) me = &e;
    CHECK(me != nullptr);
    if (me)
    {
        CHECK_EQ_W(me->exeName, L"test_taps");
        // A harness is started by ctest or a shell, never by launchd, so its
        // parent is its real one and is not replaced by responsibility.
        CHECK(me->parent == (unsigned long)getppid());
    }

    // Names are whole file names, not the kernel's sixteen characters.
    bool longName = false;
    for (const ProcessEntry& e : all) if (e.exeName.size() > 16) longName = true;
    std::printf("process table: %zu processes, a name longer than 16 characters %s\n",
                all.size(), longName ? "seen" : "not seen");

    CHECK(FindProcessIdByName(L"test_taps") == self);
    CHECK(FindProcessIdByName(L"TEST_TAPS") == self);
    CHECK(FindProcessIdByName(L"no such program, surely") == 0);

    CHECK(WouldCaptureSelf(self));
    CHECK(WouldCaptureSelf((unsigned long)getppid()));
    // Something that is neither us, above us, nor below us.
    unsigned long other = 0;
    {
        std::vector<unsigned long> above;
        for (unsigned long cur = self; cur; )
        {
            above.push_back(cur);
            unsigned long parent = 0;
            for (const ProcessEntry& e : all) if (e.pid == cur) parent = e.parent;
            if (parent == cur || Has(above, parent)) break;
            cur = parent;
        }
        for (const ProcessEntry& e : all)
            if (!Has(above, e.pid) && ProcessTreeOf(all, e.pid).size() == 1)
            { other = e.pid; break; }
    }
    CHECK(other != 0);
    if (other) CHECK(!WouldCaptureSelf(other));

    // Core Audio's process objects. Reading the list needs no permission; this
    // process has never opened audio, so it should not be among the playing.
    const std::vector<AudioProcess> playing = EnumAudioProcesses();
    for (const AudioProcess& p : playing) CHECK(p.pid != self);
    const std::vector<AudioProcess> onDefault = EnumAudioProcessesOn(L"");
    CHECK(onDefault.size() <= playing.size());
    CHECK(EnumAudioProcessesOn(L"no such device UID").empty());
    std::printf("playing: %zu (%zu on the default output)\n", playing.size(),
                onDefault.size());

    // How many XPC services launchd started were filed under the application
    // responsible for them. Machine dependent, so reported rather than checked.
    int folded = 0, xpc = 0;
    for (const ProcessEntry& e : all)
        if (e.exeName.compare(0, 16, L"com.apple.WebKit") == 0)
        {
            ++xpc;
            if (e.parent > 1) ++folded;
        }
    std::printf("WebKit services: %d, filed under their application: %d\n", xpc, folded);

    // The applications list never offers this process.
    const std::vector<AppCandidate> c =
        AppCandidates({ L"No Such Program", L"test_taps" }, true);
    bool sawMissing = false;
    for (const AppCandidate& a : c)
    {
        if (a.exeName == L"No Such Program") { sawMissing = true; CHECK(!a.running); }
        // Ticked, so it is listed - but only as a ticked name, and only after
        // the process table rows, where this process was left out.
        if (a.exeName == L"test_taps") CHECK(!a.playing);
    }
    CHECK(sawMissing);
    for (size_t i = 0; i + 1 < c.size(); ++i)
        if (c[i].exeName == L"test_taps") CHECK(i + 1 == c.size());

    for (const AudioProcess& w : EnumWindowedApps())
    {
        CHECK(!w.exeName.empty());
        CHECK(!IEquals(w.exeName, L"Dock"));
        CHECK(w.pid != self);
    }

    CHECK(ProcessTapsAvailable());
}

}   // namespace

void RunTests()
{
    TestFoldParent();
    TestSelectAppTarget();
    TestTrees();
    TestInclude();
    TestExclude();
    TestSystemTargets();
    TestForegroundCandidate();
    TestLive();
}
