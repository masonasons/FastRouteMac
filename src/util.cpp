#include "util.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>
#include <xlocale.h>
#include <time.h>
#include <mutex>
#include <unistd.h>
#include <sys/stat.h>
#include <vector>

// Rewrites MSVC's wide printf dialect into C99's: %s and %c with no length
// modifier mean wide there, narrow here. %hs stays narrow (as %s), %ls and %lc
// are already right.
static std::wstring PortableFormat(const wchar_t* fmt)
{
    std::wstring out;
    for (const wchar_t* p = fmt; *p; ++p)
    {
        out += *p;
        if (*p != L'%') continue;
        ++p;
        if (*p == L'%') { out += *p; continue; }
        // flags, width, precision
        while (*p && wcschr(L"-+ #0123456789.*", *p)) out += *p++;
        if (!*p) break;
        if (*p == L'h' && (p[1] == L's' || p[1] == L'S')) { out += L's'; ++p; continue; }
        if (*p == L's' || *p == L'c') { out += L'l'; out += *p; continue; }
        if (*p == L'S') { out += L's'; continue; }  // MSVC: %S is the other width
        out += *p;
    }
    return out;
}

// The C locale's wide printf refuses any character above 127 - it returns -1
// for "é" - so a session called "Café" would format as nothing. A UTF-8
// character type fixes that; the numeric category is left as C so a decimal
// point is always a point, whatever the user's region, because these strings
// also go into the document.
static locale_t Utf8Locale()
{
    static locale_t loc = []
    {
        locale_t l = newlocale(LC_CTYPE_MASK, "UTF-8", nullptr);
        if (!l) l = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", nullptr);
        return l;
    }();
    return loc;
}

std::wstring FormatW(const wchar_t* fmt, ...)
{
    const std::wstring f = PortableFormat(fmt);
    locale_t loc = Utf8Locale();
    std::vector<wchar_t> buf(256);
    for (;;)
    {
        va_list ap;
        va_start(ap, fmt);
        int n = loc ? vswprintf_l(buf.data(), buf.size(), loc, f.c_str(), ap)
                    : vswprintf(buf.data(), buf.size(), f.c_str(), ap);
        va_end(ap);
        if (n >= 0 && (size_t)n < buf.size()) return std::wstring(buf.data(), (size_t)n);
        // vswprintf says -1 both for "too small" and for a real error, so
        // grow to a sane limit and then give up with what the format was.
        if (buf.size() > (1u << 20)) return std::wstring(fmt);
        buf.resize(buf.size() * 4);
    }
}

std::wstring AppDataDir()
{
    std::wstring dir = HomeDir() + L"/Library/Application Support/FastRoute";
    MakeDirs(dir);
    return dir;
}

std::wstring ExeDir()
{
    std::wstring b = BundlePath();
    size_t slash = b.find_last_of(L'/');
    if (slash == std::wstring::npos || slash == 0) return L"/";
    return b.substr(0, slash);
}

bool PortableMode()
{
    const std::wstring beside = ExeDir();
    // An app run from a translocated or read-only location cannot keep its
    // document beside itself, so only an existing, writable one counts.
    return !beside.empty() && FileExists(beside + L"/sessions.json") &&
           access(Utf8(beside).c_str(), W_OK) == 0;
}

std::wstring ConfigDir()
{
    static std::wstring dir;
    // FASTROUTE_CONFIG_DIR overrides both, for testing a build without
    // touching the real document. NSHomeDirectory() reads the password
    // database rather than $HOME, so pointing HOME elsewhere is not enough.
    if (dir.empty())
    {
        const char* env = getenv("FASTROUTE_CONFIG_DIR");
        if (env && *env) { dir = Wide(env); MakeDirs(dir); }
    }
    if (dir.empty()) dir = PortableMode() ? ExeDir() : AppDataDir();
    return dir;
}

std::wstring DurationText(int seconds)
{
    if (seconds < 0) seconds = 0;
    const int h = seconds / 3600;
    const int m = (seconds / 60) % 60;
    const int s = seconds % 60;
    if (h > 0) return FormatW(L"%d:%02d:%02d", h, m, s);
    return FormatW(L"%d:%02d", m, s);
}

std::wstring SizeText(unsigned long long bytes)
{
    if (bytes >= 1024ull * 1024ull * 1024ull)
        return FormatW(L"%.2f GB", (double)bytes / (1024.0 * 1024.0 * 1024.0));
    if (bytes >= 1024ull * 1024ull)
        return FormatW(L"%.1f MB", (double)bytes / (1024.0 * 1024.0));
    if (bytes >= 1024ull)
        return FormatW(L"%llu KB", bytes / 1024ull);
    return FormatW(L"%llu bytes", bytes);
}

std::wstring OSStatusText(int status)
{
    const unsigned u = (unsigned)status;
    char four[5] = { (char)(u >> 24), (char)(u >> 16), (char)(u >> 8), (char)u, 0 };
    bool printable = true;
    for (int i = 0; i < 4; ++i)
        if (four[i] < 32 || four[i] > 126) printable = false;
    if (printable) return FormatW(L"'%hs' (%d)", four, status);
    return FormatW(L"error %d", status);
}

// ---------------------------------------------------------------------------
// Error log
//
// Errors are shown once and then gone, which is no use when one arrives while
// you are reading something else, or when a session fails to start before you
// have even reached the window. Everything ErrorBox reports is kept here too.
// ---------------------------------------------------------------------------

static std::mutex g_logLock;
static std::vector<LogEntry> g_log;
static const size_t kMaxLogEntries = 200;

void LogError(const std::wstring& msg)
{
    time_t now = time(nullptr);
    struct tm t{};
    localtime_r(&now, &t);

    std::lock_guard<std::mutex> lock(g_logLock);
    LogEntry e;
    e.when = FormatW(L"%02d:%02d:%02d", t.tm_hour, t.tm_min, t.tm_sec);
    e.text = msg;
    g_log.push_back(e);
    // Bounded, so an error storm cannot grow without limit. The oldest go
    // first: the recent ones are what you came looking for.
    if (g_log.size() > kMaxLogEntries)
        g_log.erase(g_log.begin(), g_log.begin() + (g_log.size() - kMaxLogEntries));
}

std::vector<LogEntry> ErrorLogEntries()
{
    std::lock_guard<std::mutex> lock(g_logLock);
    return g_log;
}

void ClearErrorLog()
{
    std::lock_guard<std::mutex> lock(g_logLock);
    g_log.clear();
}

std::wstring Trim(const std::wstring& s)
{
    size_t a = s.find_first_not_of(L" \t\r\n");
    if (a == std::wstring::npos) return L"";
    size_t b = s.find_last_not_of(L" \t\r\n");
    return s.substr(a, b - a + 1);
}

bool IEquals(const std::wstring& a, const std::wstring& b)
{
    return a.size() == b.size() && WCaseCompare(a, b) == 0;
}

std::wstring ResolveRecordFolder(const std::wstring& folder)
{
    std::wstring dir = folder;
    if (dir.empty()) dir = MusicDir() + L"/FastRoute";
    // A leading ~ is how a Mac user writes their home folder, typed or pasted.
    if (dir == L"~" || dir.compare(0, 2, L"~/") == 0) dir = HomeDir() + dir.substr(1);
    while (dir.size() > 1 && dir.back() == L'/') dir.pop_back();
    if (dir.empty()) return dir;

    // Fully qualified, whatever was typed. Relative to the document's folder:
    // see the header for why that and not the working directory.
    if (dir[0] != L'/') dir = ConfigDir() + L"/" + dir;

    // Fold "." and ".." so the path an error message names is the real one.
    std::vector<std::wstring> parts;
    size_t i = 0;
    while (i <= dir.size())
    {
        size_t j = dir.find(L'/', i);
        if (j == std::wstring::npos) j = dir.size();
        std::wstring part = dir.substr(i, j - i);
        if (part == L"..") { if (!parts.empty()) parts.pop_back(); }
        else if (!part.empty() && part != L".") parts.push_back(part);
        i = j + 1;
    }
    std::wstring out;
    for (const auto& p : parts) out += L"/" + p;
    return out.empty() ? L"/" : out;
}

bool DirectoryExists(const std::wstring& path)
{
    if (path.empty()) return false;
    struct stat st{};
    return stat(Utf8(path).c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}
