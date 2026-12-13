#include "platform.h"
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <SystemConfiguration/SystemConfiguration.h>
#include <mach/mach_time.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <signal.h>
#include <errno.h>
#include <wctype.h>
#include <mach-o/dyld.h>
#include <vector>

unsigned long long GetTickCount64()
{
    // CLOCK_UPTIME_RAW stops while asleep, which GetTickCount64 does not;
    // CLOCK_MONOTONIC_RAW keeps counting, which is the reading wanted for a
    // running time.
    struct timespec ts{};
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return (unsigned long long)ts.tv_sec * 1000ull + (unsigned long long)ts.tv_nsec / 1000000ull;
}

void SleepMs(unsigned ms)
{
    struct timespec ts{ (time_t)(ms / 1000), (long)(ms % 1000) * 1000000L };
    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {}
}

std::string Utf8(const std::wstring& s)
{
    std::string out;
    out.reserve(s.size());
    for (wchar_t wc : s)
    {
        uint32_t c = (uint32_t)wc;
        if (c > 0x10FFFF || (c >= 0xD800 && c <= 0xDFFF)) c = 0xFFFD;
        if (c < 0x80) out += (char)c;
        else if (c < 0x800) { out += (char)(0xC0 | (c >> 6)); out += (char)(0x80 | (c & 0x3F)); }
        else if (c < 0x10000)
        {
            out += (char)(0xE0 | (c >> 12));
            out += (char)(0x80 | ((c >> 6) & 0x3F));
            out += (char)(0x80 | (c & 0x3F));
        }
        else
        {
            out += (char)(0xF0 | (c >> 18));
            out += (char)(0x80 | ((c >> 12) & 0x3F));
            out += (char)(0x80 | ((c >> 6) & 0x3F));
            out += (char)(0x80 | (c & 0x3F));
        }
    }
    return out;
}

std::wstring Wide(const std::string& s)
{
    std::wstring out;
    out.reserve(s.size());
    const unsigned char* p = (const unsigned char*)s.data();
    const unsigned char* end = p + s.size();
    while (p < end)
    {
        uint32_t c = *p++;
        int more = 0;
        if (c < 0x80) {}
        else if ((c & 0xE0) == 0xC0) { c &= 0x1F; more = 1; }
        else if ((c & 0xF0) == 0xE0) { c &= 0x0F; more = 2; }
        else if ((c & 0xF8) == 0xF0) { c &= 0x07; more = 3; }
        else { out += (wchar_t)0xFFFD; continue; }
        bool bad = false;
        for (int i = 0; i < more; ++i)
        {
            if (p >= end || (*p & 0xC0) != 0x80) { bad = true; break; }
            c = (c << 6) | (*p++ & 0x3F);
        }
        out += bad ? (wchar_t)0xFFFD : (wchar_t)c;
    }
    return out;
}

std::wstring Wide(const char* s) { return s ? Wide(std::string(s)) : std::wstring(); }

FILE* WFopen(const std::wstring& path, const char* mode)
{
    return fopen(Utf8(path).c_str(), mode);
}

bool FileExists(const std::wstring& path)
{
    struct stat st{};
    return !path.empty() && stat(Utf8(path).c_str(), &st) == 0;
}

bool MakeDirs(const std::wstring& path)
{
    if (path.empty()) return false;
    @autoreleasepool {
        NSString* p = [NSString stringWithUTF8String:Utf8(path).c_str()];
        NSError* e = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:p
                                  withIntermediateDirectories:YES attributes:nil error:&e];
    }
    struct stat st{};
    return stat(Utf8(path).c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

bool ReplaceFile(const std::wstring& from, const std::wstring& to)
{
    return rename(Utf8(from).c_str(), Utf8(to).c_str()) == 0;
}

unsigned long long FileSize(const std::wstring& path)
{
    struct stat st{};
    if (stat(Utf8(path).c_str(), &st) != 0) return 0;
    return (unsigned long long)st.st_size;
}

static std::wstring FromNS(NSString* s)
{
    return s ? Wide(std::string([s UTF8String])) : std::wstring();
}

std::wstring TempDir()
{
    @autoreleasepool {
        std::wstring t = FromNS(NSTemporaryDirectory());
        if (t.empty()) t = L"/tmp/";
        if (t.back() != L'/') t += L'/';
        return t;
    }
}

std::wstring HomeDir()
{
    @autoreleasepool { return FromNS(NSHomeDirectory()); }
}

std::wstring MusicDir()
{
    @autoreleasepool {
        NSArray* a = NSSearchPathForDirectoriesInDomains(NSMusicDirectory, NSUserDomainMask, YES);
        if (a.count) return FromNS(a[0]);
        return HomeDir() + L"/Music";
    }
}

std::wstring BundlePath()
{
    @autoreleasepool {
        NSBundle* b = [NSBundle mainBundle];
        NSString* p = b.bundlePath;
        if (p && [p.pathExtension isEqualToString:@"app"]) return FromNS(p);
        // Not a bundle: a test harness or a bare executable. Its own path,
        // so that ExeDir() is the folder it sits in.
        char buf[4096];
        uint32_t n = sizeof(buf);
        if (_NSGetExecutablePath(buf, &n) == 0)
        {
            char real[PATH_MAX];
            if (realpath(buf, real)) return Wide(real);
            return Wide(buf);
        }
        return FromNS(p);
    }
}

void RevealInFinder(const std::wstring& path)
{
    std::string p = Utf8(path);
    PostToMain(^{
        NSString* s = [NSString stringWithUTF8String:p.c_str()];
        BOOL isDir = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:s isDirectory:&isDir] && isDir)
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:s isDirectory:YES]];
        else
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ [NSURL fileURLWithPath:s] ]];
    });
}

void OpenUrl(const std::wstring& url)
{
    std::string u = Utf8(url);
    PostToMain(^{
        NSURL* n = [NSURL URLWithString:[NSString stringWithUTF8String:u.c_str()]];
        if (n) [[NSWorkspace sharedWorkspace] openURL:n];
    });
}

unsigned long SelfPid() { return (unsigned long)getpid(); }

bool ProcessAlive(unsigned long pid)
{
    if (pid == 0) return false;
    return kill((pid_t)pid, 0) == 0 || errno == EPERM;
}

std::wstring ComputerName()
{
    // The name set in System Settings > General > Sharing, which is what
    // GetComputerNameW gives on Windows and what other machines show for this
    // one. SCDynamicStore answers from memory; NSHost would do name lookups.
    std::wstring w;
    CFStringRef n = SCDynamicStoreCopyComputerName(nullptr, nullptr);
    if (n)
    {
        w = FromNS((__bridge NSString*)n);
        CFRelease(n);
    }
    if (w.empty())
    {
        @autoreleasepool { w = FromNS([[NSProcessInfo processInfo] hostName]); }
        size_t dot = w.find(L'.');
        if (dot != std::wstring::npos) w = w.substr(0, dot);
    }
    return w;
}

std::wstring MacOSVersionText()
{
    @autoreleasepool {
        NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
        char build[64] = { 0 };
        size_t n = sizeof(build);
        sysctlbyname("kern.osversion", build, &n, nullptr, 0);
        char buf[160];
        if (v.patchVersion)
            snprintf(buf, sizeof(buf), "macOS %ld.%ld.%ld (%s)", (long)v.majorVersion,
                     (long)v.minorVersion, (long)v.patchVersion, build);
        else
            snprintf(buf, sizeof(buf), "macOS %ld.%ld (%s)", (long)v.majorVersion,
                     (long)v.minorVersion, build);
        return Wide(buf);
    }
}

bool MacOSAtLeast(int major, int minor)
{
    NSOperatingSystemVersion v = { major, minor, 0 };
    return [[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:v];
}

std::wstring WLower(const std::wstring& s)
{
    std::wstring out(s);
    for (auto& c : out) c = (wchar_t)towlower((wint_t)c);
    return out;
}

int WCaseCompare(const std::wstring& a, const std::wstring& b)
{
    const size_t n = a.size() < b.size() ? a.size() : b.size();
    for (size_t i = 0; i < n; ++i)
    {
        wint_t x = towlower((wint_t)a[i]), y = towlower((wint_t)b[i]);
        if (x != y) return x < y ? -1 : 1;
    }
    if (a.size() == b.size()) return 0;
    return a.size() < b.size() ? -1 : 1;
}

int LocaleCompare(const std::wstring& a, const std::wstring& b)
{
    @autoreleasepool {
        NSString* x = [NSString stringWithUTF8String:Utf8(a).c_str()];
        NSString* y = [NSString stringWithUTF8String:Utf8(b).c_str()];
        NSComparisonResult r = [x localizedCaseInsensitiveCompare:y];
        return r == NSOrderedAscending ? -1 : (r == NSOrderedDescending ? 1 : 0);
    }
}

void PostToMain(std::function<void()> fn)
{
    CFRunLoopRef main = CFRunLoopGetMain();
    auto* f = new std::function<void()>(std::move(fn));
    CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
        (*f)();
        delete f;
    });
    CFRunLoopWakeUp(main);
}
