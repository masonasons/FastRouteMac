#include "updater.h"
#include "version.h"
#include "json.h"
#include "util.h"

#include <curl/curl.h>

#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include <cstdio>
#include <cstring>
#include <mutex>
#include <vector>

extern char** environ;

// ---------------------------------------------------------------------------
// Where the builds are
//
// One constant each, and nowhere else: the workflow publishes to this
// repository, under this tag, an asset of exactly this name. The Mac build has
// a repository of its own so that its release and the Windows one are never
// the same release, and neither updater can pick up the other's zip.
// ---------------------------------------------------------------------------
namespace {

const char* kRepo = "masonasons/FastRouteMac";
const char* kTag = "latest";
const wchar_t* kAsset = L"FastRoute-macOS.zip";
// What the zip holds at its top level, beside docs/.
const wchar_t* kAppInZip = L"FastRoute.app";
// GitHub refuses a request without one, so this is not decoration.
const char* kAgent = "FastRoute-Updater";

std::string ReleaseUrl()
{
    return std::string("https://api.github.com/repos/") + kRepo +
           "/releases/tags/" + kTag;
}

std::wstring UnpackDir()  { return TempDir() + L"FastRoute-update"; }
std::wstring ScriptPath() { return TempDir() + L"FastRoute-update.sh"; }

// --- a blocking HTTPS GET --------------------------------------------------
//
// Small and on its own rather than borrowing the stream block's HTTP source:
// that one is built to keep a connection open and hand back audio forever,
// and this wants a whole file and then to stop. libcurl rather than
// NSURLSession because this file is the core's and stays plain C++; it is the
// same library the stream block uses, so nothing new is linked.

std::once_flag g_curlInit;

struct Fetch
{
    // Where the body goes: a string for the release document, a file for
    // the zip.
    std::string* text = nullptr;
    FILE* file = nullptr;
    size_t textLimit = 0;
    bool overflow = false;
    bool writeFailed = false;

    UpdateProgressFn progress;
    bool cancelled = false;
};

size_t OnData(char* data, size_t size, size_t n, void* user)
{
    Fetch* f = static_cast<Fetch*>(user);
    const size_t bytes = size * n;
    if (f->text)
    {
        // A release document is a few kilobytes. Far past that means
        // something other than what was asked for.
        if (f->text->size() + bytes > f->textLimit) { f->overflow = true; return 0; }
        f->text->append(data, bytes);
        return bytes;
    }
    if (f->file)
    {
        if (fwrite(data, 1, bytes, f->file) != bytes) { f->writeFailed = true; return 0; }
        return bytes;
    }
    return bytes;
}

int OnProgress(void* user, curl_off_t total, curl_off_t now, curl_off_t, curl_off_t)
{
    Fetch* f = static_cast<Fetch*>(user);
    if (!f->progress) return 0;
    if (!f->progress((unsigned long long)(now > 0 ? now : 0),
                     (unsigned long long)(total > 0 ? total : 0)))
    {
        f->cancelled = true;
        return 1;          // non-zero aborts the transfer
    }
    return 0;
}

// The GET itself. False with a sentence in *err when it did not come back as
// a 200; the 404 case is worded separately because, for the release, it is
// the ordinary answer before anything has been published.
bool Get(const std::string& url, bool json, Fetch& f, std::wstring* err)
{
    std::call_once(g_curlInit, [] { curl_global_init(CURL_GLOBAL_DEFAULT); });

    CURL* c = curl_easy_init();
    if (!c)
    {
        if (err) *err = L"Could not start a network session.";
        return false;
    }

    curl_slist* headers = nullptr;
    if (json)
    {
        headers = curl_slist_append(headers, "Accept: application/vnd.github+json");
        headers = curl_slist_append(headers, "X-GitHub-Api-Version: 2022-11-28");
    }

    char errbuf[CURL_ERROR_SIZE] = {};
    curl_easy_setopt(c, CURLOPT_URL, url.c_str());
    curl_easy_setopt(c, CURLOPT_USERAGENT, kAgent);
    if (headers) curl_easy_setopt(c, CURLOPT_HTTPHEADER, headers);
    // The asset lives on a different host from the API, and redirects again
    // from there, so redirects are followed rather than treated as an answer.
    curl_easy_setopt(c, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(c, CURLOPT_MAXREDIRS, 10L);
    curl_easy_setopt(c, CURLOPT_PROTOCOLS_STR, "https");
    curl_easy_setopt(c, CURLOPT_REDIR_PROTOCOLS_STR, "https");
    // Long enough for a slow link, short enough that a dead one does not
    // leave a thread sitting there for the rest of the session. A total
    // timeout would cut off a slow but working download, so a stall is what
    // is timed instead: under a byte a second for thirty seconds.
    curl_easy_setopt(c, CURLOPT_CONNECTTIMEOUT, 15L);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_TIME, 30L);
    curl_easy_setopt(c, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(c, CURLOPT_ERRORBUFFER, errbuf);
    curl_easy_setopt(c, CURLOPT_WRITEFUNCTION, OnData);
    curl_easy_setopt(c, CURLOPT_WRITEDATA, &f);
    curl_easy_setopt(c, CURLOPT_XFERINFOFUNCTION, OnProgress);
    curl_easy_setopt(c, CURLOPT_XFERINFODATA, &f);
    curl_easy_setopt(c, CURLOPT_NOPROGRESS, 0L);
    // An error status ends the transfer before its body is written anywhere,
    // so a 404 page is never saved as though it were the zip.
    curl_easy_setopt(c, CURLOPT_FAILONERROR, 1L);

    const CURLcode r = curl_easy_perform(c);
    long status = 0;
    curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_cleanup(c);
    if (headers) curl_slist_free_all(headers);

    if (r == CURLE_OK) return true;
    if (!err) return false;

    if (f.cancelled)
        *err = L"The download was cancelled.";
    else if (status == 404)
        *err = L"No release was found: there is no build published yet.";
    else if (r == CURLE_HTTP_RETURNED_ERROR)
        *err = FormatW(L"The server answered %ld.", status);
    else if (f.writeFailed)
        *err = L"The download could not be written to disk.";
    else if (f.overflow)
        *err = L"The server sent back far more than a release description.";
    else if (r == CURLE_COULDNT_RESOLVE_HOST || r == CURLE_COULDNT_CONNECT)
        *err = L"GitHub could not be reached. Check the network connection.";
    else if (r == CURLE_OPERATION_TIMEDOUT)
        *err = L"GitHub stopped answering.";
    else
        *err = FormatW(L"The request failed: %hs.",
                       errbuf[0] ? errbuf : curl_easy_strerror(r));
    return false;
}

// Single quotes for the shell: nothing inside them is special except another
// single quote, which is closed, escaped and reopened.
std::wstring Sq(const std::wstring& s)
{
    std::wstring out = L"'";
    for (wchar_t c : s)
    {
        if (c == L'\'') out += L"'\\''";
        else out += c;
    }
    out += L"'";
    return out;
}

std::wstring ParentOf(const std::wstring& path)
{
    std::wstring p = path;
    while (p.size() > 1 && p.back() == L'/') p.pop_back();
    const size_t slash = p.find_last_of(L'/');
    if (slash == std::wstring::npos) return L".";
    if (slash == 0) return L"/";
    return p.substr(0, slash);
}

// Runs a program and waits for it, with its output thrown away. For ditto.
int RunAndWait(const std::vector<std::string>& args)
{
    std::vector<char*> argv;
    for (const std::string& a : args) argv.push_back(const_cast<char*>(a.c_str()));
    argv.push_back(nullptr);

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
    pid_t pid = 0;
    const int r = posix_spawn(&pid, argv[0], &fa, nullptr, argv.data(), environ);
    posix_spawn_file_actions_destroy(&fa);
    if (r != 0) return -1;
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

}  // namespace

// ---------------------------------------------------------------------------
// Reading the release
// ---------------------------------------------------------------------------

// Pulls "**Version:** 0.6" and "**Commit:** abc123" out of the release body.
// The continuous build writes both, in those shapes, for exactly this.
std::wstring ReleaseField(const std::wstring& body, const wchar_t* label)
{
    const std::wstring tag = std::wstring(L"**") + label + L":**";
    size_t at = body.find(tag);
    if (at == std::wstring::npos) return std::wstring();
    at += tag.size();
    while (at < body.size() && (body[at] == L' ' || body[at] == L'\t')) ++at;
    size_t end = at;
    while (end < body.size() && body[end] != L'\r' && body[end] != L'\n' &&
           body[end] != L' ')
        ++end;
    return body.substr(at, end - at);
}

// "0.6" against "0.10" the way a person means it, rather than the way strcmp
// does - which would have 0.10 as older than 0.6.
int CompareVersions(const std::wstring& a, const std::wstring& b)
{
    size_t i = 0, j = 0;
    for (;;)
    {
        long x = 0, y = 0;
        bool hasX = false, hasY = false;
        while (i < a.size() && a[i] >= L'0' && a[i] <= L'9')
        { x = x * 10 + (a[i++] - L'0'); hasX = true; }
        while (j < b.size() && b[j] >= L'0' && b[j] <= L'9')
        { y = y * 10 + (b[j++] - L'0'); hasY = true; }

        if (!hasX && !hasY) return 0;
        if (x != y) return x < y ? -1 : 1;

        while (i < a.size() && (a[i] < L'0' || a[i] > L'9')) ++i;
        while (j < b.size() && (b[j] < L'0' || b[j] > L'9')) ++j;
        if (i >= a.size() && j >= b.size()) return 0;
    }
}

std::wstring RunningVersion() { return FASTROUTE_VERSION_W; }

std::wstring RunningCommit()
{
    const std::string c = FASTROUTE_BUILD_COMMIT;
    return std::wstring(c.begin(), c.end());
}

// ---------------------------------------------------------------------------
// Asking what is out there
// ---------------------------------------------------------------------------
UpdateInfo CheckForUpdates()
{
    UpdateInfo info;

    std::string body;
    Fetch f;
    f.text = &body;
    f.textLimit = 4u * 1024u * 1024u;
    if (!Get(ReleaseUrl(), true, f, &info.error)) return info;
    if (body.empty())
    {
        info.error = L"The server sent nothing back.";
        return info;
    }

    Json doc;
    if (!Json::Parse(Wide(body), doc))
    {
        info.error = L"The server's answer could not be read.";
        return info;
    }

    const std::wstring notes = doc.AsString(L"body");
    info.notes = notes;
    info.version = ReleaseField(notes, L"Version");
    info.commit = ReleaseField(notes, L"Commit");

    // The Mac zip, by its exact name rather than by position or by shape, so
    // that adding another asset later cannot make this pick up the wrong
    // thing.
    const Json* assets = doc.Find(L"assets");
    if (assets && assets->IsArray())
    {
        for (const Json& a : assets->Items())
        {
            if (a.AsString(L"name") != kAsset) continue;
            info.zipUrl = a.AsString(L"browser_download_url");
            const double size = a.AsNumberAt(L"size", 0.0);
            info.zipBytes = size > 0 ? (unsigned long long)size : 0;
            break;
        }
    }
    if (info.zipUrl.empty())
    {
        info.error = L"That build has nothing in it to download.";
        return info;
    }

    // Which is newer. A commit is exact, and between releases it is the only
    // thing that distinguishes two builds of the same version - so it is used
    // when both ends have one, and the version is the fallback.
    const std::wstring mine = RunningCommit();
    if (!mine.empty() && !info.commit.empty())
    {
        // The release carries the full hash and the build a short one, so the
        // comparison is by prefix, in whichever direction is shorter.
        const size_t n = mine.size() < info.commit.size() ? mine.size()
                                                          : info.commit.size();
        info.available = WCaseCompare(mine.substr(0, n), info.commit.substr(0, n)) != 0;
    }
    else if (!info.version.empty())
    {
        info.available = CompareVersions(RunningVersion(), info.version) < 0;
    }
    return info;
}

// ---------------------------------------------------------------------------
// Fetching it
// ---------------------------------------------------------------------------
std::wstring UpdateZipPath() { return TempDir() + L"FastRoute-update.zip"; }

bool UpdateDownloaded() { return FileExists(UpdateZipPath()); }

bool DownloadUpdate(const std::wstring& url, UpdateProgressFn progress,
                    std::wstring* err, unsigned long long expectBytes)
{
    if (err) err->clear();
    const std::wstring to = UpdateZipPath();
    // Written beside the final name and renamed into it, so that a download
    // cut short never leaves something at UpdateZipPath() that a later
    // ApplyUpdate would take for a finished one.
    const std::wstring part = to + L".part";
    FILE* file = WFopen(part, "wb");
    if (!file)
    {
        if (err) *err = FormatW(L"%s could not be written.", part.c_str());
        return false;
    }

    Fetch f;
    f.file = file;
    f.progress = progress;
    const bool ok = Get(Utf8(url), false, f, err);
    const bool closed = (fclose(file) == 0);

    if (!ok || !closed)
    {
        unlink(Utf8(part).c_str());
        if (err && err->empty()) *err = L"The download did not finish.";
        return false;
    }

    const unsigned long long got = FileSize(part);
    if (expectBytes > 0 && got != expectBytes)
    {
        unlink(Utf8(part).c_str());
        if (err) *err = FormatW(L"The download was %llu bytes where the release "
                                L"says %llu, so it has been thrown away.",
                                got, expectBytes);
        return false;
    }

    // Every zip begins "PK". Anything else is an error page, a captive portal
    // or a proxy's idea of a helpful message, saved under the zip's name.
    unsigned char magic[2] = {};
    FILE* check = WFopen(part, "rb");
    const size_t n = check ? fread(magic, 1, 2, check) : 0;
    if (check) fclose(check);
    if (n != 2 || magic[0] != 'P' || magic[1] != 'K')
    {
        unlink(Utf8(part).c_str());
        if (err) *err = L"What came back is not a zip file, so it has been "
                        L"thrown away.";
        return false;
    }

    if (!ReplaceFile(part, to))
    {
        unlink(Utf8(part).c_str());
        if (err) *err = FormatW(L"%s could not be written.", to.c_str());
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Putting it in place
//
// A running bundle could in fact be replaced underneath itself - macOS does
// not lock an executable the way Windows does - but the old process would go
// on running the old code with the new resources beside it, which is the
// half-updated install the Windows comments warn about, reached by another
// route. So, as there, a script does it once FastRoute has gone: wait, swap
// the bundle, tidy up, start the new one and delete itself. Nothing in the
// bundle is a settings file, so sessions.json and the rest are left where
// they are.
// ---------------------------------------------------------------------------
std::wstring UpdateScriptFor(unsigned long pid, const std::wstring& app,
                             const std::wstring& zip, const std::wstring& tmp,
                             const std::wstring& openCmd, int waitSeconds)
{
    // It waits for the process to actually go rather than guessing at how long
    // it takes. What takes the time is stopping the sessions, and closing a
    // recording means finalising an encoder, which on a long file easily
    // outlasts any fixed pause.
    //
    // `kill -0` asks whether the process is there without doing anything to
    // it. It answers for this user's processes, which FastRoute is one of.
    //
    // Two minutes is the limit, after which it gives up having changed
    // nothing: only the unpacked copy and the script itself are removed. The
    // download is left where it is, so the next attempt has nothing to fetch
    // again.
    //
    // The swap is two renames inside one folder, each of them atomic, so at
    // every moment there is a complete bundle under one of the two names: the
    // old one goes aside, the new one goes in, and only then is the old one
    // removed. If the second rename fails the old one is put back, so a failed
    // update leaves the copy that was there rather than none at all.
    //
    // The quarantine flag is cleared on the new bundle because it came out of
    // a download, and Gatekeeper would otherwise question it on the restart
    // as though it had just been fetched by a browser.
    //
    // PATH is set to the system's own folders, so that a tool of the same
    // name installed elsewhere - Homebrew has an xattr with different options
    // - cannot stand in for the one this was written against.
    //
    // A docs folder beside the bundle is the portable layout - the zip
    // unpacked as it came - and is refreshed when it is there. An app in
    // /Applications has none, and none is put there.
    //
    // The restart is guarded on the bundle being there, for the reason the
    // Windows script guards its `start`: opening something that is not there
    // puts up an error nobody can do anything about.
    return FormatW(
        L"#!/bin/sh\n"
        L"# FastRoute update. Written by FastRoute, and deletes itself.\n"
        L"PATH=/usr/bin:/bin:/usr/sbin:/sbin\n"
        L"export PATH\n"
        L"pid=%lu\n"
        L"app=%s\n"
        L"zip=%s\n"
        L"tmp=%s\n"
        L"new=\"$tmp/%s\"\n"
        L"old=\"$app.updating-old\"\n"
        L"tries=0\n"
        L"while kill -0 \"$pid\" 2>/dev/null; do\n"
        L"    tries=$((tries + 1))\n"
        L"    if [ \"$tries\" -ge %d ]; then\n"
        L"        rm -rf \"$tmp\"\n"
        L"        rm -f \"$0\"\n"
        L"        exit 1\n"
        L"    fi\n"
        L"    sleep 1\n"
        L"done\n"
        L"if [ -d \"$new\" ]; then\n"
        L"    rm -rf \"$old\"\n"
        L"    if mv \"$app\" \"$old\"; then\n"
        L"        if mv \"$new\" \"$app\" 2>/dev/null; then\n"
        L"            rm -rf \"$old\"\n"
        L"            rm -f \"$zip\"\n"
        L"            docs=\"$(dirname \"$app\")/docs\"\n"
        L"            if [ -d \"$docs\" ] && [ -d \"$tmp/docs\" ]; then\n"
        L"                rm -rf \"$docs\" && mv \"$tmp/docs\" \"$docs\"\n"
        L"            fi\n"
        L"        else\n"
        L"            mv \"$old\" \"$app\"\n"
        L"        fi\n"
        L"    fi\n"
        L"    /usr/bin/xattr -dr com.apple.quarantine \"$app\" 2>/dev/null\n"
        L"fi\n"
        L"rm -rf \"$tmp\" 2>/dev/null\n"
        L"if [ -d \"$app\" ]; then %s \"$app\"; fi\n"
        L"rm -f \"$0\"\n",
        pid, Sq(app).c_str(), Sq(zip).c_str(), Sq(tmp).c_str(), kAppInZip,
        waitSeconds, openCmd.c_str());
}

bool CanReplaceBundle(std::wstring* err)
{
    const std::wstring app = BundlePath();
    if (app.size() < 4 || app.substr(app.size() - 4) != L".app")
    {
        if (err) *err = L"This copy of FastRoute is not running from an "
                        L"application bundle, so there is nothing to replace.";
        return false;
    }
    if (app.find(L"/AppTranslocation/") != std::wstring::npos)
    {
        if (err) *err = L"macOS is running this copy of FastRoute from a "
                        L"read-only place, because it was opened straight "
                        L"from where it was downloaded. Move FastRoute to the "
                        L"Applications folder, open it from there, and check "
                        L"for updates again.";
        return false;
    }
    const std::wstring dir = ParentOf(app);
    if (access(Utf8(dir).c_str(), W_OK) != 0)
    {
        if (err) *err = FormatW(L"FastRoute cannot replace itself, because this "
                                L"account cannot write to %s. Download the "
                                L"update from the release page and install it "
                                L"as an administrator.", dir.c_str());
        return false;
    }
    return true;
}

bool LaunchUpdateScript(std::wstring* err)
{
    const std::wstring zip = UpdateZipPath();
    if (!FileExists(zip))
    {
        if (err) *err = L"The downloaded update has gone missing, so nothing "
                        L"has been changed.";
        return false;
    }

    // Unpacked now, while FastRoute is still running and can say something if
    // it goes wrong, rather than by the script after it has gone. ditto is
    // what the Finder uses, and keeps the bundle's symlinks, permissions and
    // extended attributes - which a signed bundle needs to stay signed.
    const std::wstring tmp = UnpackDir();
    RunAndWait({ "/bin/rm", "-rf", Utf8(tmp) });
    if (RunAndWait({ "/usr/bin/ditto", "-x", "-k", Utf8(zip), Utf8(tmp) }) != 0)
    {
        RunAndWait({ "/bin/rm", "-rf", Utf8(tmp) });
        // A zip that does not unpack will not unpack next time either.
        unlink(Utf8(zip).c_str());
        if (err) *err = L"The downloaded update could not be unpacked, so "
                        L"nothing has been changed. It has been deleted, and "
                        L"the next check will fetch it again.";
        return false;
    }
    const std::wstring app = tmp + L"/" + kAppInZip;
    if (!FileExists(app + L"/Contents/MacOS/FastRoute"))
    {
        RunAndWait({ "/bin/rm", "-rf", Utf8(tmp) });
        unlink(Utf8(zip).c_str());
        if (err) *err = L"The downloaded update does not contain FastRoute, so "
                        L"nothing has been changed.";
        return false;
    }

    const std::wstring script = ScriptPath();
    const std::wstring text = UpdateScriptFor(SelfPid(), BundlePath(), zip, tmp);
    FILE* f = WFopen(script, "wb");
    if (!f)
    {
        if (err) *err = FormatW(L"%s could not be written, so the update has "
                                L"not been applied.", script.c_str());
        return false;
    }
    const std::string bytes = Utf8(text);
    const bool wrote = fwrite(bytes.data(), 1, bytes.size(), f) == bytes.size();
    if (fclose(f) != 0 || !wrote)
    {
        if (err) *err = FormatW(L"%s could not be written, so the update has "
                                L"not been applied.", script.c_str());
        return false;
    }
    chmod(Utf8(script).c_str(), 0700);

    // Started in a session of its own, with nothing of this process's open:
    // it has to outlive FastRoute, and must not keep a socket or an audio
    // device's descriptor alive past it.
    const std::string sh = "/bin/sh";
    const std::string path = Utf8(script);
    char* argv[] = { const_cast<char*>(sh.c_str()), const_cast<char*>(path.c_str()),
                     nullptr };
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
    pid_t pid = 0;
    const int r = posix_spawn(&pid, sh.c_str(), &fa, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    if (r != 0)
    {
        unlink(path.c_str());
        if (err) *err = L"The update script could not be started, so nothing "
                        L"has been changed.";
        return false;
    }
    return true;
}
