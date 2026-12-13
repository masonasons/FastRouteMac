// The updater, without a network. The two decisions that can be wrong without
// anybody noticing - reading the version and commit out of a release body, and
// ordering two version strings - and then the script that replaces the bundle,
// run for real against a scratch folder holding a fake FastRoute.app. Never
// against the real application, and nothing is fetched from GitHub.
#include "harness.h"
#include "updater.h"
#include "version.h"

#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <unistd.h>

#include <chrono>
#include <cstdlib>
#include <string>

extern char** environ;

namespace {

// The body .github/workflows/build.yml writes, as GitHub hands it back: the
// literal text, not a convenient sample. A parser that disagrees with it finds
// no version and then silently never offers an update again.
const wchar_t* kBody =
    L"Automated build from commit 3f2a9c1d0e8b7a6f5e4d3c2b1a0f9e8d7c6b5a49\n"
    L"\n"
    L"**Version:** 0.6\n"
    L"**Commit:** 3f2a9c1d0e8b7a6f5e4d3c2b1a0f9e8d7c6b5a49\n"
    L"**Built:** 2026-12-12T09:41:07Z\n"
    L"\n"
    L"Port the network layer\n"
    L"\n"
    L"This release is replaced on every push to main, and is what the\n"
    L"updater inside FastRoute checks.\n"
    L"\n"
    L"## Download\n"
    L"\n"
    L"**FastRoute-macOS.zip** - unpack it and move FastRoute.app to the\n"
    L"Applications folder, or anywhere else you like.\n";

void TestReleaseField()
{
    CHECK_EQ_W(ReleaseField(kBody, L"Version"), L"0.6");
    CHECK_EQ_W(ReleaseField(kBody, L"Commit"), L"3f2a9c1d0e8b7a6f5e4d3c2b1a0f9e8d7c6b5a49");
    CHECK_EQ_W(ReleaseField(kBody, L"Built"), L"2026-12-12T09:41:07Z");
    CHECK_EQ_W(ReleaseField(kBody, L"Nothing"), L"");

    // The same body with Windows line ends, which is what GitHub returns for
    // a release whose text was ever edited in the browser.
    std::wstring crlf;
    for (const wchar_t* p = kBody; *p; ++p)
    {
        if (*p == L'\n') crlf += L'\r';
        crlf += *p;
    }
    CHECK_EQ_W(ReleaseField(crlf, L"Version"), L"0.6");
    CHECK_EQ_W(ReleaseField(crlf, L"Commit"), L"3f2a9c1d0e8b7a6f5e4d3c2b1a0f9e8d7c6b5a49");

    // A value at the very end, with nothing after it.
    CHECK_EQ_W(ReleaseField(L"**Version:** 1.2", L"Version"), L"1.2");
    CHECK_EQ_W(ReleaseField(L"**Version:**\t0.7 beta", L"Version"), L"0.7");
}

void TestCompareVersions()
{
    CHECK(CompareVersions(L"0.10", L"0.6") > 0);
    CHECK(CompareVersions(L"0.6", L"0.10") < 0);
    CHECK(CompareVersions(L"0.6", L"0.6") == 0);
    CHECK(CompareVersions(L"0.6", L"0.6.1") < 0);
    CHECK(CompareVersions(L"1.0", L"0.99") > 0);
    CHECK(CompareVersions(L"2", L"10") < 0);
    CHECK(CompareVersions(L"", L"") == 0);

    CHECK_EQ_W(RunningVersion(), FASTROUTE_VERSION_W);
    CHECK(CompareVersions(RunningVersion(), ReleaseField(kBody, L"Version")) == 0);
}

// --- the script, for real ----------------------------------------------------

bool WriteText(const std::string& path, const std::string& text)
{
    FILE* f = fopen(path.c_str(), "wb");
    if (!f) return false;
    const bool ok = fwrite(text.data(), 1, text.size(), f) == text.size();
    return fclose(f) == 0 && ok;
}

std::string ReadText(const std::string& path)
{
    FILE* f = fopen(path.c_str(), "rb");
    if (!f) return std::string();
    std::string out;
    char buf[4096];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) out.append(buf, n);
    fclose(f);
    return out;
}

bool Exists(const std::string& path)
{
    struct stat st;
    return stat(path.c_str(), &st) == 0;
}

int Run(const std::vector<std::string>& args)
{
    std::vector<char*> argv;
    for (const std::string& a : args) argv.push_back(const_cast<char*>(a.c_str()));
    argv.push_back(nullptr);
    pid_t pid = 0;
    if (posix_spawn(&pid, argv[0], nullptr, nullptr, argv.data(), environ) != 0) return -1;
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

// A process id that was real a moment ago and has gone: what FastRoute's own
// id is by the time the script looks for it.
unsigned long ExitedPid()
{
    char* argv[] = { const_cast<char*>("/usr/bin/true"), nullptr };
    pid_t pid = 0;
    if (posix_spawn(&pid, argv[0], nullptr, nullptr, argv, environ) != 0) return 0;
    int status = 0;
    waitpid(pid, &status, 0);
    return (unsigned long)pid;
}

struct Scratch
{
    std::string root;          // holds everything, removed at the end
    std::string apps;          // the folder FastRoute.app is in
    std::string app;
    std::string zip;
    std::string tmp;           // the unpacked update
    std::string script;
    std::string relaunched;    // written by the stand-in for `open`
    std::string openCmd;
};

// A fake installation and a fake unpacked update. The folder names have a
// space and a single quote in them, because a real path can, and the script
// quotes every one of them.
Scratch MakeScratch(const std::string& base, const char* name)
{
    Scratch s;
    s.root = base + "/" + name;
    s.apps = s.root + "/It's Applications";
    s.app = s.apps + "/FastRoute.app";
    s.zip = s.root + "/FastRoute-update.zip";
    s.tmp = s.root + "/unpacked update";
    s.script = s.root + "/update.sh";
    s.relaunched = s.root + "/relaunched";

    Run({ "/bin/mkdir", "-p", s.app + "/Contents/MacOS", s.apps + "/docs",
          s.tmp + "/FastRoute.app/Contents/MacOS", s.tmp + "/docs" });
    WriteText(s.app + "/Contents/MacOS/FastRoute", "old build");
    WriteText(s.app + "/Contents/Info.plist", "old plist");
    WriteText(s.apps + "/docs/readme.txt", "old docs");
    WriteText(s.apps + "/sessions.json", "{\"settings\":\"kept\"}");
    WriteText(s.tmp + "/FastRoute.app/Contents/MacOS/FastRoute", "new build");
    WriteText(s.tmp + "/docs/readme.txt", "new docs");
    WriteText(s.zip, "PK\x03\x04 stand-in");

    // The new bundle came out of a download, so it is quarantined.
    const char* q = "0081;00000000;FastRoute;";
    setxattr((s.tmp + "/FastRoute.app").c_str(), "com.apple.quarantine", q, strlen(q), 0, 0);

    // `open` would launch whatever it was given. This writes down what it was
    // given instead.
    const std::string fakeOpen = s.root + "/fake-open.sh";
    WriteText(fakeOpen, "#!/bin/sh\nprintf '%s' \"$1\" > \"$(dirname \"$0\")/relaunched\"\n");
    chmod(fakeOpen.c_str(), 0755);
    s.openCmd = "/bin/sh " + fakeOpen;
    return s;
}

// The script's single-quoted open command has to survive the quote in the
// scratch path too, so it is built with the same escaping the script uses.
std::string ShellQuote(const std::string& s)
{
    std::string out = "'";
    for (char c : s) out += (c == '\'') ? std::string("'\\''") : std::string(1, c);
    return out + "'";
}

void RunScript(const Scratch& s, unsigned long pid, int waitSeconds)
{
    const std::wstring text = UpdateScriptFor(pid, Wide(s.app), Wide(s.zip), Wide(s.tmp),
                                              Wide(s.openCmd), waitSeconds);
    CHECK(WriteText(s.script, Utf8(text)));
    Run({ "/bin/sh", s.script });
}

void TestScriptSwap(const std::string& base)
{
    Scratch s = MakeScratch(base, "swap");
    s.openCmd = "/bin/sh " + ShellQuote(s.root + "/fake-open.sh");
    RunScript(s, ExitedPid(), 120);

    // The new bundle is where the old one was, and the old one is gone.
    CHECK(ReadText(s.app + "/Contents/MacOS/FastRoute") == "new build");
    CHECK(!Exists(s.app + "/Contents/Info.plist"));
    CHECK(!Exists(s.app + ".updating-old"));
    // Settings beside it are untouched; the docs beside it are refreshed.
    CHECK(ReadText(s.apps + "/sessions.json") == "{\"settings\":\"kept\"}");
    CHECK(ReadText(s.apps + "/docs/readme.txt") == "new docs");
    // Quarantine cleared, download and unpacked copy removed, script gone.
    char q[64];
    CHECK(getxattr(s.app.c_str(), "com.apple.quarantine", q, sizeof(q), 0, 0) < 0);
    CHECK(!Exists(s.zip));
    CHECK(!Exists(s.tmp));
    CHECK(!Exists(s.script));
    // And it was started again, by its own path.
    CHECK(ReadText(s.relaunched) == s.app);
}

void TestScriptNoDocs(const std::string& base)
{
    // An app in Applications has no docs folder beside it, and none is made.
    Scratch s = MakeScratch(base, "nodocs");
    Run({ "/bin/rm", "-rf", s.apps + "/docs" });
    s.openCmd = "/bin/sh " + ShellQuote(s.root + "/fake-open.sh");
    RunScript(s, ExitedPid(), 120);
    CHECK(ReadText(s.app + "/Contents/MacOS/FastRoute") == "new build");
    CHECK(!Exists(s.apps + "/docs"));
}

void TestScriptGivesUp(const std::string& base)
{
    // The process never goes - this harness is the process - so after the
    // wait it gives up having changed nothing, and keeps the download.
    Scratch s = MakeScratch(base, "giveup");
    s.openCmd = "/bin/sh " + ShellQuote(s.root + "/fake-open.sh");
    const auto t0 = std::chrono::steady_clock::now();
    RunScript(s, (unsigned long)getpid(), 2);
    const double took = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
    CHECK(took >= 1.0 && took < 10.0);
    CHECK(ReadText(s.app + "/Contents/MacOS/FastRoute") == "old build");
    CHECK(ReadText(s.apps + "/docs/readme.txt") == "old docs");
    CHECK(Exists(s.zip));
    CHECK(!Exists(s.script));
    CHECK(!Exists(s.relaunched));
}

void TestScriptRestores(const std::string& base)
{
    // The new bundle cannot be moved into place - its folder is read-only, so
    // it cannot be taken out of it - and the old one is put back and started
    // again rather than leaving no FastRoute at all.
    Scratch s = MakeScratch(base, "restore");
    s.openCmd = "/bin/sh " + ShellQuote(s.root + "/fake-open.sh");
    chmod(s.tmp.c_str(), 0555);
    RunScript(s, ExitedPid(), 120);
    chmod(s.tmp.c_str(), 0755);
    CHECK(ReadText(s.app + "/Contents/MacOS/FastRoute") == "old build");
    CHECK(ReadText(s.app + "/Contents/Info.plist") == "old plist");
    CHECK(!Exists(s.app + ".updating-old"));
    CHECK(Exists(s.zip));                    // kept for another try
    CHECK(ReadText(s.relaunched) == s.app);
}

void TestScriptNothingUnpacked(const std::string& base)
{
    // No bundle in the unpacked folder: nothing is touched, and the copy that
    // was there is started again.
    Scratch s = MakeScratch(base, "empty");
    Run({ "/bin/rm", "-rf", s.tmp + "/FastRoute.app" });
    s.openCmd = "/bin/sh " + ShellQuote(s.root + "/fake-open.sh");
    RunScript(s, ExitedPid(), 120);
    CHECK(ReadText(s.app + "/Contents/MacOS/FastRoute") == "old build");
    CHECK(Exists(s.zip));
    CHECK(ReadText(s.relaunched) == s.app);
}

}  // namespace

void RunTests()
{
    TestReleaseField();
    TestCompareVersions();

    // Everything the script touches is under one scratch folder in the
    // temporary directory, removed at the end.
    std::string tmpl = Utf8(TempDir()) + "fr-updater-test-XXXXXX";
    std::vector<char> buf(tmpl.begin(), tmpl.end());
    buf.push_back(0);
    if (!mkdtemp(buf.data())) { CHECK(false); return; }
    const std::string base = buf.data();

    TestScriptSwap(base);
    TestScriptNoDocs(base);
    TestScriptGivesUp(base);
    TestScriptRestores(base);
    TestScriptNothingUnpacked(base);

    Run({ "/bin/chmod", "-R", "u+w", base });
    Run({ "/bin/rm", "-rf", base });

    // The script's own defaults: the real `open`, and two minutes.
    const std::wstring real = UpdateScriptFor(1, L"/Applications/FastRoute.app",
                                              L"/tmp/z.zip", L"/tmp/u");
    CHECK(real.find(L"/usr/bin/open \"$app\"") != std::wstring::npos);
    CHECK(real.find(L"-ge 120") != std::wstring::npos);
    CHECK(real.find(L"/usr/bin/xattr -dr com.apple.quarantine") != std::wstring::npos);
}
