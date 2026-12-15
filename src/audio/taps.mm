#include "audio/audio.h"
#include "audio/taps.h"
#include "audio/cadevice.h"
#include "util.h"

#import <AppKit/AppKit.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#include <speex/speex_resampler.h>

#include <libproc.h>
#include <sys/sysctl.h>
#include <dlfcn.h>
#include <errno.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <map>
#include <set>
#include <chrono>

// ---------------------------------------------------------------------------
// Application and system audio, by Core Audio process taps
//
// What Windows calls process loopback, macOS 14.2 calls a process tap: a
// description of which processes' output to take (CATapDescription), turned
// into a tap object, which is read by putting it in a private aggregate device
// and running an IOProc on that. Everything here is the macOS counterpart of
// the process half of devices.cpp and capture.cpp, and keeps their decisions.
//
// The one real difference is the shape of the thing captured. Windows process
// loopback names one process and takes its whole tree, including children that
// start later. A tap names a list of Core Audio process objects and takes
// exactly those. So the tree is worked out here, and worked out again every
// half second, and the tap's list brought up to date - which is how a Chromium
// audio service that restarts, or a program that launches after the session,
// is still captured.
// ---------------------------------------------------------------------------

static const int kScanIntervalMs = 500;

// ---------------------------------------------------------------------------
// The process table
// ---------------------------------------------------------------------------

namespace {

// responsibility_get_pid_responsible_for_pid is not in the public headers, so
// it is looked up at run time. Without it the tree is the parent chain alone,
// which still covers every Chromium application (their helpers are children)
// and loses only the XPC helpers launchd starts.
typedef pid_t (*ResponsibleFn)(pid_t);

ResponsibleFn Responsible()
{
    static ResponsibleFn fn = (ResponsibleFn)dlsym(
        RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid");
    return fn;
}

// The executable's file name, from its full path. proc_name would be cheaper,
// but it is the kernel's p_comm, cut off at sixteen characters - "Google Chrome
// He" - and a name that cannot be typed back in is no use as a durable key.
std::wstring ExeNameOfPid(pid_t pid)
{
    char path[PROC_PIDPATHINFO_MAXSIZE];
    const int n = proc_pidpath(pid, path, sizeof(path));
    if (n <= 0) return std::wstring();
    std::string p(path, (size_t)n);
    const size_t slash = p.find_last_of('/');
    if (slash != std::string::npos) p = p.substr(slash + 1);
    return Wide(p);
}

// What is worth remembering about a process between two scans. The table is
// read twice a second while a tap session runs, and its names and its
// responsible process do not change for the life of a process, so they are
// asked once per process rather than once per scan. A process is known by its
// pid and its start time together, so a recycled pid is a new process.
struct Known
{
    unsigned long long start = 0;
    std::wstring name;
    unsigned long responsible = 0;
};

std::mutex g_procLock;
std::map<pid_t, Known> g_known;

bool ReadProcTable(std::vector<kinfo_proc>& out)
{
    int mib[3] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL };
    // The table can grow between asking its size and reading it, so the read
    // is given room to spare and tried again if even that was not enough.
    for (int attempt = 0; attempt < 4; ++attempt)
    {
        size_t size = 0;
        if (sysctl(mib, 3, nullptr, &size, nullptr, 0) != 0) return false;
        size += size / 8 + sizeof(kinfo_proc) * 16;
        out.resize(size / sizeof(kinfo_proc));
        size_t got = out.size() * sizeof(kinfo_proc);
        if (sysctl(mib, 3, out.data(), &got, nullptr, 0) == 0)
        {
            out.resize(got / sizeof(kinfo_proc));
            return true;
        }
        if (errno != ENOMEM) return false;
    }
    return false;
}

}   // namespace

unsigned long FoldParent(unsigned long pid, unsigned long ppid, unsigned long responsible)
{
    if (ppid > 1) return ppid;
    if (responsible > 1 && responsible != pid) return responsible;
    return ppid;
}

std::vector<ProcessEntry> EnumProcessTree()
{
    std::vector<ProcessEntry> out;
    std::vector<kinfo_proc> procs;
    if (!ReadProcTable(procs)) return out;

    ResponsibleFn resp = Responsible();
    std::lock_guard<std::mutex> g(g_procLock);
    std::set<pid_t> seen;
    out.reserve(procs.size());

    for (const kinfo_proc& kp : procs)
    {
        const pid_t pid = kp.kp_proc.p_pid;
        if (pid <= 0) continue;     // the kernel is nobody's application
        seen.insert(pid);

        const unsigned long long start =
            (unsigned long long)kp.kp_proc.p_starttime.tv_sec * 1000000ull +
            (unsigned long long)kp.kp_proc.p_starttime.tv_usec;
        Known& k = g_known[pid];
        if (k.start != start || k.name.empty())
        {
            k.start = start;
            k.name = ExeNameOfPid(pid);
            // A process this one may not look at (another user's, or a
            // protected one) still has its short name, which is better than
            // leaving a hole in the tree.
            if (k.name.empty()) k.name = Wide(kp.kp_proc.p_comm);
            const pid_t r = resp ? resp(pid) : 0;
            k.responsible = r > 0 ? (unsigned long)r : 0;
        }

        ProcessEntry e;
        e.pid = (unsigned long)pid;
        e.parent = FoldParent(e.pid, (unsigned long)kp.kp_eproc.e_ppid, k.responsible);
        e.exeName = k.name;
        out.push_back(e);
    }

    for (auto it = g_known.begin(); it != g_known.end(); )
        it = seen.count(it->first) ? std::next(it) : g_known.erase(it);
    return out;
}

// ---------------------------------------------------------------------------
// Trees
// ---------------------------------------------------------------------------

namespace {

unsigned long ParentOf(const std::vector<ProcessEntry>& all, unsigned long pid)
{
    for (const ProcessEntry& e : all) if (e.pid == pid) return e.parent;
    return 0;
}

// The name of one pid, out of a snapshot already taken.
std::wstring NameOfPid(const std::vector<ProcessEntry>& all, unsigned long pid)
{
    for (const ProcessEntry& e : all) if (e.pid == pid) return e.exeName;
    return std::wstring();
}

// Is any process above `pid` called `exeName`? That is what makes `pid` a
// helper inside somebody else's application rather than the application.
bool HasAncestorNamed(const std::vector<ProcessEntry>& all,
                      unsigned long pid, const std::wstring& exeName)
{
    unsigned long cur = pid;
    // A snapshot taken while processes are starting and stopping can describe
    // a loop that never existed, and walking it forever would hang the session
    // start - hence the hop limit, here and everywhere a chain is walked.
    for (int hop = 0; hop < 64 && cur; ++hop)
    {
        const unsigned long parent = ParentOf(all, cur);
        if (!parent || parent == cur) return false;
        if (IEquals(NameOfPid(all, parent), exeName)) return true;
        cur = parent;
    }
    return false;
}

// Is `pid` the root of a tree, or somewhere inside it?
bool InTreeOf(const std::vector<ProcessEntry>& all, unsigned long root, unsigned long pid)
{
    if (root == pid) return true;
    unsigned long cur = pid;
    for (int hop = 0; hop < 64 && cur; ++hop)
    {
        const unsigned long parent = ParentOf(all, cur);
        if (!parent || parent == cur) return false;
        if (parent == root) return true;
        cur = parent;
    }
    return false;
}

// This process and everything it was started from.
std::vector<unsigned long> SelfAndAbove(const std::vector<ProcessEntry>& all,
                                        unsigned long self)
{
    std::vector<unsigned long> out;
    unsigned long cur = self;
    for (int hop = 0; hop < 64 && cur; ++hop)
    {
        out.push_back(cur);
        const unsigned long parent = ParentOf(all, cur);
        if (!parent || parent == cur) break;
        cur = parent;
    }
    return out;
}

bool Contains(const std::vector<unsigned long>& v, unsigned long pid)
{
    for (unsigned long x : v) if (x == pid) return true;
    return false;
}

}   // namespace

std::vector<unsigned long> ProcessTreeOf(const std::vector<ProcessEntry>& tree,
                                         unsigned long root)
{
    std::vector<unsigned long> out;
    bool present = false;
    for (const ProcessEntry& e : tree) if (e.pid == root) present = true;
    if (!present || root == 0) return out;

    std::multimap<unsigned long, unsigned long> children;
    for (const ProcessEntry& e : tree)
        if (e.parent != e.pid) children.insert({ e.parent, e.pid });

    // Breadth first, with a visited set, so a snapshot that describes a loop
    // still ends.
    std::set<unsigned long> seen{ root };
    out.push_back(root);
    for (size_t i = 0; i < out.size(); ++i)
    {
        auto range = children.equal_range(out[i]);
        for (auto it = range.first; it != range.second; ++it)
            if (seen.insert(it->second).second) out.push_back(it->second);
    }
    return out;
}

std::vector<unsigned long> TapIncludePids(const std::vector<ProcessEntry>& tree,
                                          const std::vector<unsigned long>& roots,
                                          unsigned long self)
{
    const std::vector<unsigned long> ours = ProcessTreeOf(tree, self);
    std::vector<unsigned long> out;
    for (unsigned long root : roots)
        for (unsigned long pid : ProcessTreeOf(tree, root))
            if (pid != self && !Contains(ours, pid) && !Contains(out, pid))
                out.push_back(pid);
    return out;
}

std::vector<unsigned long> TapExcludePids(const std::vector<ProcessEntry>& tree,
                                          const std::vector<std::wstring>& excludeNames,
                                          unsigned long self)
{
    std::vector<unsigned long> out;
    auto add = [&](unsigned long root) {
        for (unsigned long pid : ProcessTreeOf(tree, root))
            if (!Contains(out, pid)) out.push_back(pid);
    };

    // Always this process, whatever else is or is not excluded. It is what
    // makes capturing a device and playing back to it safe: the session's own
    // output is never in what it captures.
    add(self);
    if (!Contains(out, self)) out.push_back(self);

    for (const ProcessEntry& e : tree)
        for (const std::wstring& x : excludeNames)
            if (!x.empty() && IEquals(e.exeName, x)) { add(e.pid); break; }
    return out;
}

std::vector<unsigned long> SelectSystemCaptureTargets(
    const std::vector<AudioProcess>& audio,
    const std::vector<ProcessEntry>& tree,
    const std::vector<std::wstring>& exclude,
    unsigned long self)
{
    // The Windows rule, kept as it was so that it can be asked and checked the
    // same way. The macOS System Audio block does not need it - a tap leaves
    // processes out directly, see TapExcludePids - but the answer to "which
    // trees would be captured" is the same question either way.
    std::map<unsigned long, const ProcessEntry*> byPid;
    for (const ProcessEntry& e : tree) byPid[e.pid] = &e;

    auto excluded = [&](unsigned long pid) {
        auto it = byPid.find(pid);
        if (it == byPid.end()) return false;
        for (const std::wstring& x : exclude)
            if (IEquals(it->second->exeName, x)) return true;
        return false;
    };

    // True when this process or anything above it is excluded. Excluding an
    // application excludes its children, so a tree under an excluded process
    // is out even if its own name is not on the list.
    auto blocked = [&](unsigned long pid) {
        unsigned long cur = pid;
        for (int hop = 0; hop < 64 && cur != 0; ++hop)
        {
            if (excluded(cur)) return true;
            auto it = byPid.find(cur);
            if (it == byPid.end()) break;
            cur = it->second->parent;
        }
        return false;
    };

    // Everything above us, plus us. Capturing any of those takes in this
    // process, and the session would capture its own output.
    std::vector<unsigned long> ours;
    {
        unsigned long cur = self;
        for (int hop = 0; hop < 64 && cur != 0; ++hop)
        {
            ours.push_back(cur);
            auto it = byPid.find(cur);
            if (it == byPid.end()) break;
            cur = it->second->parent;
        }
    }

    std::vector<unsigned long> playing;
    for (const AudioProcess& a : audio)
    {
        if (a.pid == 0 || Contains(ours, a.pid) || blocked(a.pid)) continue;
        if (!Contains(playing, a.pid)) playing.push_back(a.pid);
    }

    // Drop anything already inside another candidate's tree: a tree capture
    // takes the whole tree, so keeping both counts it twice.
    std::vector<unsigned long> out;
    for (unsigned long pid : playing)
    {
        bool covered = false;
        auto it = byPid.find(pid);
        unsigned long cur = (it == byPid.end()) ? 0 : it->second->parent;
        for (int hop = 0; hop < 64 && cur != 0 && !covered; ++hop)
        {
            if (Contains(playing, cur)) covered = true;
            auto pit = byPid.find(cur);
            if (pit == byPid.end()) break;
            cur = pit->second->parent;
        }
        if (!covered) out.push_back(pid);
    }
    return out;
}

// Which process a capture of a named program should be pointed at.
//
// A capture takes the target and its whole tree, so for a program that is
// several processes - which every Chromium application is, and that covers
// Discord, Chrome, Edge, Teams, Slack and most of the rest - the one to point
// at is the topmost one. Point at a child instead and you capture that child
// alone, its own tree being just itself, and most of those children never play
// a sound.
//
// Discord on Windows was the report, and it is worth keeping because it breaks
// both of the obvious answers at once. Six processes all called Discord.exe:
// the browser process on top, with a renderer, a GPU process, a network
// service, a crash handler and an audio service under it.
//
//   * "the first one found" picked a renderer, because the browser process had
//     the HIGHEST process id of the six - a snapshot is in no useful order, and
//     Chromium starts its children after itself.
//   * "whichever owns an audio session" picked the audio service, which is torn
//     down and restarted under Chromium's own rules, and does not exist at all
//     while Discord is quiet - which is how a chat program usually is when you
//     start a session.
//
// On macOS the helpers mostly have names of their own ("Discord Helper
// (Renderer)"), but not always, and two copies of one program are possible
// either way; the rule is the same. Among the processes of this name, the ones
// with no ancestor of the same name are the real instances and the rest are
// helpers inside them. One root is the answer. Several means separate copies
// of the program really are running, and then the one with audio anywhere in
// its tree is the one meant - asked of the tree, not of the process, because
// the audio usually is coming out of a helper.
unsigned long SelectAppCaptureTarget(const std::vector<ProcessEntry>& tree,
                                     const std::vector<AudioProcess>& audio,
                                     const std::wstring& exeName)
{
    if (exeName.empty()) return 0;

    std::vector<unsigned long> mine;
    for (const ProcessEntry& e : tree)
        if (IEquals(e.exeName, exeName)) mine.push_back(e.pid);
    if (mine.empty()) return 0;

    std::vector<unsigned long> roots;
    for (unsigned long pid : mine)
        if (!HasAncestorNamed(tree, pid, exeName)) roots.push_back(pid);

    // Every one of them being inside another is not a shape a real table has,
    // but a snapshot that disagrees with itself could describe it. Falling
    // back to the whole set keeps an answer rather than none at all.
    if (roots.empty()) roots = mine;

    if (roots.size() == 1) return roots[0];

    for (const AudioProcess& ap : audio)
        for (unsigned long root : roots)
            if (InTreeOf(tree, root, ap.pid)) return root;

    // Nothing playing anywhere, so there is nothing to choose on. The lowest
    // id is a stable answer rather than whichever the snapshot listed first.
    return *std::min_element(roots.begin(), roots.end());
}

// ---------------------------------------------------------------------------
// Core Audio's process objects
//
// Core Audio keeps an object for every process connected to it, and a tap is
// a list of those objects rather than of pids. A process that has never
// touched audio has no object, which is why a tap's list is rebuilt as the
// session runs: the object appears when the program first makes a sound.
// ---------------------------------------------------------------------------

namespace {

AudioObjectPropertyAddress Addr(AudioObjectPropertySelector sel,
                                AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal)
{
    AudioObjectPropertyAddress a = { sel, scope, kAudioObjectPropertyElementMain };
    return a;
}

template <typename T>
bool GetValue(AudioObjectID obj, AudioObjectPropertySelector sel, T* out,
              AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal)
{
    AudioObjectPropertyAddress a = Addr(sel, scope);
    UInt32 size = sizeof(T);
    return AudioObjectGetPropertyData(obj, &a, 0, nullptr, &size, out) == noErr &&
           size == sizeof(T);
}

std::vector<AudioObjectID> GetIdList(AudioObjectID obj, AudioObjectPropertySelector sel,
                                     AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal)
{
    std::vector<AudioObjectID> out;
    AudioObjectPropertyAddress a = Addr(sel, scope);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(obj, &a, 0, nullptr, &size) != noErr || !size)
        return out;
    out.resize(size / sizeof(AudioObjectID));
    if (AudioObjectGetPropertyData(obj, &a, 0, nullptr, &size, out.data()) != noErr)
        out.clear();
    else
        out.resize(size / sizeof(AudioObjectID));
    return out;
}

struct ProcObj
{
    unsigned long pid = 0;
    AudioObjectID obj = kAudioObjectUnknown;
};

std::vector<ProcObj> ProcessObjects()
{
    std::vector<ProcObj> out;
    for (AudioObjectID o : GetIdList(kAudioObjectSystemObject,
                                     kAudioHardwarePropertyProcessObjectList))
    {
        pid_t pid = 0;
        if (!GetValue(o, kAudioProcessPropertyPID, &pid) || pid <= 0) continue;
        ProcObj p;
        p.pid = (unsigned long)pid;
        p.obj = o;
        out.push_back(p);
    }
    return out;
}

bool RunningOutput(AudioObjectID proc)
{
    UInt32 v = 0;
    return GetValue(proc, kAudioProcessPropertyIsRunningOutput, &v) && v != 0;
}

bool PlaysTo(AudioObjectID proc, AudioObjectID device)
{
    for (AudioObjectID d : GetIdList(proc, kAudioProcessPropertyDevices,
                                     kAudioObjectPropertyScopeOutput))
        if (d == device) return true;
    return false;
}

AudioObjectID DefaultOutputDevice()
{
    AudioObjectID dev = kAudioObjectUnknown;
    if (!GetValue(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, &dev))
        return kAudioObjectUnknown;
    return dev;
}

NSString* DeviceUIDOf(AudioObjectID dev)
{
    if (dev == kAudioObjectUnknown) return nil;
    CFStringRef uid = nullptr;
    AudioObjectPropertyAddress a = Addr(kAudioDevicePropertyDeviceUID);
    UInt32 size = sizeof(uid);
    if (AudioObjectGetPropertyData(dev, &a, 0, nullptr, &size, &uid) != noErr || !uid)
        return nil;
    return (__bridge_transfer NSString*)uid;
}

AudioObjectID DeviceForUID(NSString* uid)
{
    if (uid.length == 0) return kAudioObjectUnknown;
    CFStringRef q = (__bridge CFStringRef)uid;
    AudioObjectID dev = kAudioObjectUnknown;
    AudioObjectPropertyAddress a = Addr(kAudioHardwarePropertyTranslateUIDToDevice);
    UInt32 size = sizeof(dev);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof(q), &q,
                                   &size, &dev) != noErr)
        return kAudioObjectUnknown;
    return dev;
}

// An endpoint id ("" == the default output) as a device, or unknown.
AudioObjectID OutputDeviceFor(const std::wstring& endpointId)
{
    if (endpointId.empty()) return DefaultOutputDevice();
    return DeviceForUID([NSString stringWithUTF8String:Utf8(endpointId).c_str()]);
}

// The pids that are playing now, on `device` or (unknown) anywhere. The
// light version, for the scan thread: no names, no Objective-C.
std::vector<AudioProcess> PlayingProcesses(AudioObjectID device, bool anyDevice)
{
    std::vector<AudioProcess> out;
    for (const ProcObj& p : ProcessObjects())
    {
        if (!RunningOutput(p.obj)) continue;
        if (!anyDevice && !PlaysTo(p.obj, device)) continue;
        AudioProcess ap;
        ap.pid = p.pid;
        out.push_back(ap);
    }
    return out;
}

// Names the processes found, the way the application list shows them: the
// executable's name as the key, and the application's own name if it is one.
std::vector<AudioProcess> Named(std::vector<AudioProcess> v)
{
    std::vector<AudioProcess> out;
    @autoreleasepool
    {
        for (AudioProcess& ap : v)
        {
            ap.exeName = ExeNameOfPid((pid_t)ap.pid);
            if (ap.exeName.empty()) continue;
            NSRunningApplication* app =
                [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)ap.pid];
            if (app.localizedName) ap.displayName = Wide(app.localizedName.UTF8String);
            out.push_back(ap);
        }
    }
    return out;
}

}   // namespace

std::vector<AudioProcess> EnumAudioProcesses()
{
    return Named(PlayingProcesses(kAudioObjectUnknown, true));
}

std::vector<AudioProcess> EnumAudioProcessesOn(const std::wstring& endpointId)
{
    const AudioObjectID dev = OutputDeviceFor(endpointId);
    if (dev == kAudioObjectUnknown) return std::vector<AudioProcess>();
    return Named(PlayingProcesses(dev, false));
}

unsigned long FindProcessIdByName(const std::wstring& exeName)
{
    if (exeName.empty()) return 0;
    return SelectAppCaptureTarget(EnumProcessTree(),
                                  PlayingProcesses(kAudioObjectUnknown, true), exeName);
}

bool WouldCaptureSelf(unsigned long pid)
{
    const unsigned long self = SelfPid();
    if (pid == self) return true;
    // Walk our own ancestry, responsible processes included: if the target is
    // anywhere above us, a tree capture takes in this process too, and the
    // session captures its own output back into itself.
    return Contains(SelfAndAbove(EnumProcessTree(), self), pid);
}

bool ProcessTapsAvailable()
{
    // The deployment target is 14.2, so this is true in any build that runs at
    // all. Asked anyway, so that the day the floor moves, this is still right.
    if (@available(macOS 14.2, *)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// What an application block offers to capture
// ---------------------------------------------------------------------------

namespace {

// Each group is put in order within itself, so arrowing down a long list is
// predictable, while the groups stay in the order that puts the likeliest
// answer at the top.
void SortRange(std::vector<AppCandidate>& v, size_t from)
{
    std::sort(v.begin() + (ptrdiff_t)from, v.end(),
              [](const AppCandidate& a, const AppCandidate& b)
              { return WCaseCompare(a.exeName, b.exeName) < 0; });
}

// One row per program, so a second instance of something already listed adds
// what it knows rather than a duplicate row: the copy with a window supplies
// the name, the copy that is playing supplies "playing".
void AddCandidate(std::vector<AppCandidate>& out, const std::wstring& exe,
                  const std::wstring& display, bool playing, bool running)
{
    if (exe.empty()) return;
    for (AppCandidate& c : out)
        if (IEquals(c.exeName, exe))
        {
            c.playing = c.playing || playing;
            c.running = c.running || running;
            if (c.displayName.empty()) c.displayName = display;
            return;
        }

    AppCandidate c;
    c.exeName = exe;
    c.displayName = display;
    c.playing = playing;
    c.running = running;
    out.push_back(c);
}

// The top of the tree `pid` is in: the last process before launchd. For a
// helper that is the application it works for, which is what a person means
// when they say "Safari is playing" - Safari's own process never is.
unsigned long TopOf(const std::vector<ProcessEntry>& all, unsigned long pid)
{
    unsigned long cur = pid;
    for (int hop = 0; hop < 64 && cur; ++hop)
    {
        const unsigned long parent = ParentOf(all, cur);
        if (parent <= 1 || parent == cur) return cur;
        cur = parent;
    }
    return cur;
}

}   // namespace

std::vector<AppCandidate> AppCandidates(const std::vector<std::wstring>& ticked,
                                        bool everything)
{
    std::vector<AppCandidate> out;
    const std::vector<ProcessEntry> all = EnumProcessTree();
    const std::vector<unsigned long> ours = SelfAndAbove(all, SelfPid());
    const std::vector<AudioProcess> windowed = EnumWindowedApps();

    // What is playing, which is what someone looking for a program they can
    // hear will look for first.
    //
    // On a Mac the process making the sound is very seldom the one with the
    // window - WebKit plays from its GPU process, Chromium from its audio
    // service - so the application that process works for is marked as
    // playing too, when that application is one with a window. Both rows are
    // right: the helper is a capture of just that helper, the application a
    // capture of the whole of it, the helper included.
    for (const AudioProcess& p : EnumAudioProcesses())
    {
        if (Contains(ours, p.pid)) continue;
        AddCandidate(out, p.exeName, p.displayName, true, true);

        const unsigned long top = TopOf(all, p.pid);
        if (top == p.pid || Contains(ours, top)) continue;
        for (const AudioProcess& w : windowed)
            if (w.pid == top) AddCandidate(out, w.exeName, w.displayName, true, true);
    }
    SortRange(out, 0);

    // Then what is on screen. EnumWindowedApps has left us out already.
    size_t mark = out.size();
    for (const AudioProcess& p : windowed)
        AddCandidate(out, p.exeName, p.displayName, false, true);
    SortRange(out, mark);

    if (everything)
    {
        mark = out.size();
        for (const ProcessEntry& e : all)
        {
            if (Contains(ours, e.pid)) continue;
            AddCandidate(out, e.exeName, std::wstring(), false, true);
        }
        SortRange(out, mark);
    }

    // And last the block's own choices, whether or not they are anywhere to be
    // found. One that is running without a window or a sound is still running,
    // and saying so is the difference between "wait for it" and "check the
    // name".
    for (const std::wstring& t : ticked)
    {
        bool runs = false;
        for (const ProcessEntry& e : all) if (IEquals(e.exeName, t)) runs = true;
        AddCandidate(out, t, std::wstring(), false, runs);
    }

    return out;
}

// ---------------------------------------------------------------------------
// The tap capture
//
// One tap, in one private aggregate device, read by one IOProc into the ring.
// The tap is either inclusive - these processes, wherever they play - which is
// an Application block, or exclusive - everything on this device except these
// processes - which is a System Audio block. Which processes those are is
// asked again every half second, on a thread of its own, and the tap's list
// changed in place when the answer moves.
//
// The tap is never muted: CATapUnmuted means the application goes on playing
// to its own device exactly as before, and FastRoute takes a copy. Silencing
// what someone is listening to because a session happens to be recording it
// would be a surprise of the worst kind.
// ---------------------------------------------------------------------------
namespace {

// The most an IOProc is converted in one go. The aggregate's buffer is a few
// hundred frames; a larger one is simply taken in pieces.
static const size_t kChunk = 4096;

class TapCapture : public CaptureSource
{
public:
    enum class Mode { Include, Exclude };
    // Works out which pids the tap names: the processes to take for Include,
    // the ones to leave out for Exclude. Called on the scan thread.
    using Targets = std::function<std::vector<unsigned long>()>;

    TapCapture(Mode mode, std::wstring endpointId, Targets targets,
               std::wstring what, int rate, std::wstring deviceName = std::wstring())
        : CaptureSource(rate), m_mode(mode), m_endpointId(std::move(endpointId)),
          m_deviceName(std::move(deviceName)),
          m_targets(std::move(targets)), m_what(std::move(what)) {}
    ~TapCapture() override { Stop(); }

    // While a System Audio block's device is away, the session window says
    // so; the tap itself has nothing else worth saying.
    std::wstring StatusText() const override
    {
        std::lock_guard<std::mutex> g(m_statusLock);
        return m_status;
    }

    bool Start(std::wstring* err) override
    {
        if (!ProcessTapsAvailable())
        {
            if (err) *err = FormatW(
                L"Capturing applications and the system audio needs macOS 14.2 or "
                L"later, and this is %s.", MacOSVersionText().c_str());
            return false;
        }

        // A System Audio block whose device is not connected starts anyway
        // and waits for it, as every device block does: Refresh builds the
        // tap when the device appears (and says so in the status line).
        m_stop = false;

        // Core Audio's service restarting invalidates every object id there
        // is, the tap's and the aggregate's included - and may hand the same
        // numbers to other objects afterwards, so the old ones must not even
        // be destroyed. The listener only raises a flag; the scan acts on it.
        if (!m_listenQueue)
            m_listenQueue = dispatch_queue_create("net.fastroute.tap-watch",
                                                  DISPATCH_QUEUE_SERIAL);
        TapCapture* self = this;
        m_restartListener = ^(UInt32, const AudioObjectPropertyAddress*) {
            self->m_serviceRestarted.store(true);    // seen at the next scan
        };
        const AudioObjectPropertyAddress restart = Addr(kAudioHardwarePropertyServiceRestarted);
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &restart, m_listenQueue,
                                            m_restartListener);
        // Waking from sleep, heard the same way DeviceStream hears it.
        m_gap.Reset(SteadyMs());
        m_wakeToken = ca::OnWake([self] { self->m_woke.store(true); });
        std::wstring why;
        bool ok;
        @autoreleasepool { ok = Refresh(&why); }
        if (!ok)
        {
            Teardown();
            if (err) *err = why;
            return false;
        }

        m_ring.PrimeSilence(m_prime);
        m_thread = std::thread([this] { ScanLoop(); });
        return true;
    }

    void Stop() override
    {
        {
            std::lock_guard<std::mutex> g(m_waitLock);
            m_stop = true;
        }
        if (m_wakeToken) { ca::CancelWake(m_wakeToken); m_wakeToken = 0; }
        m_wake.notify_all();
        if (m_thread.joinable()) m_thread.join();
        if (m_restartListener)
        {
            const AudioObjectPropertyAddress restart =
                Addr(kAudioHardwarePropertyServiceRestarted);
            AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &restart,
                                                   m_listenQueue, m_restartListener);
            m_restartListener = nullptr;
            // One already running finishes before this goes on.
            dispatch_sync(m_listenQueue, ^{});
        }
        Teardown();
    }

private:
    // -- the scan thread --------------------------------------------------

    void ScanLoop()
    {
        std::unique_lock<std::mutex> lk(m_waitLock);
        while (!m_stop.load())
        {
            m_wake.wait_for(lk, std::chrono::milliseconds(kScanIntervalMs),
                            [this] { return m_stop.load(); });
            if (m_stop.load()) break;
            lk.unlock();

            std::wstring why;
            bool ok;
            @autoreleasepool { ok = Refresh(&why); }
            // Said once, not twice a second: a tap that cannot be made now is
            // not going to be made on the next scan either, and the error log
            // filling up with one line is no help to anybody.
            if (!ok && !m_reported)
            {
                LogError(FormatW(L"Could not capture %s: %s", m_what.c_str(), why.c_str()));
                m_reported = true;
            }
            else if (ok) m_reported = false;

            lk.lock();
        }
    }

    // Brings the tap up to date with what it should be holding. Called from
    // Start, then from the scan thread; never both at once.
    bool Refresh(std::wstring* err)
    {
        // After a service restart the ids are not ours any more: let go of
        // them without a word to Core Audio, and build afresh below.
        if (m_serviceRestarted.exchange(false)) Forget();

        // The device first: an exclusive tap belongs to one device, and a block
        // on the default output follows the default when it changes.
        NSString* deviceUID = nil;
        if (m_mode == Mode::Exclude)
        {
            // By UID, or by the saved name when the UID has gone (a USB
            // device in another port), or the default for an empty id.
            const AudioObjectID dev = ca::FindDevice(m_endpointId, m_deviceName, true,
                                                     false, true);
            deviceUID = DeviceUIDOf(dev);
            if (!deviceUID)
            {
                // Unplugged. Nothing to capture until it comes back.
                if (m_tap != kAudioObjectUnknown) Teardown();
                NoteDevice(false);
                return true;
            }
            NoteDevice(true);
            if (m_tap != kAudioObjectUnknown && ![deviceUID isEqualToString:m_deviceUID])
                Teardown();
        }

        // The aggregate's clock, which the process lists say nothing about. An
        // application block is clocked by the default output as it was when
        // the tap was built: if that has changed, or the clock device has
        // gone, or something has reclocked it (Audio MIDI Setup, another
        // application), the aggregate is built again - otherwise the block
        // goes silent, or plays at the wrong speed through a converter set up
        // for the old rate, until the process list happens to change.
        //
        // An aggregate that cannot be asked at all is stale too: that is what
        // every object id looks like after Core Audio's service restarts, and
        // what a clock device unplugged and plugged straight back in (a new
        // id under the same UID) leaves behind. So is a clock device that has
        // gone, and an inclusive tap built with no clock at all (there was no
        // output device then) once there is one.
        //
        // And one whose IOProc has stopped being called - the Mac slept and
        // it did not start again, or a driver hiccuped - is rebuilt, once a
        // while has gone by without a cycle; less and less often if that
        // does not help, and said once.
        if (m_tap != kAudioObjectUnknown && m_agg != kAudioObjectUnknown)
        {
            bool stale = false;
            if (m_mode == Mode::Include)
            {
                NSString* now = DeviceUIDOf(DefaultOutputDevice());
                if (now ? !(m_clockUID && [now isEqualToString:m_clockUID]) : m_clockUID != nil)
                    stale = true;
            }
            if (m_clockUID && DeviceForUID(m_clockUID) == kAudioObjectUnknown) stale = true;
            UInt32 alive = 1;
            if (!GetValue(m_agg, kAudioDevicePropertyDeviceIsAlive, &alive) || !alive)
                stale = true;
            Float64 rate = 0;
            if (GetValue(m_agg, kAudioDevicePropertyNominalSampleRate, &rate) && rate > 0 &&
                (int)rate != m_srcRate)
                stale = true;
            const uint64_t nowMs = NowMs();
            // The Mac slept since the last scan - NSWorkspace said so, or the
            // scans themselves show a gap it could only have slept through.
            // Nothing is judged from that stretch: the watch starts again,
            // with the shorter grace a device that was running is given.
            const bool slept = m_gap.Slept(SteadyMs());
            if (m_woke.exchange(false) || slept)
                if (m_clockUID) m_stall.Arm(m_cycles.load(), nowMs, kTapWakeGraceMs);
            if (!stale && m_stall.Stalled(m_cycles.load(), nowMs))
            {
                if (!m_stallSaid)
                {
                    LogError(FormatW(L"The capture of %s stopped delivering audio. "
                                     L"Rebuilding it.", m_what.c_str()));
                    m_stallSaid = true;
                }
                m_rebuildAfter = nowMs + m_stallBackoff.Next();
                stale = true;
            }
            else if (m_stall.FlowingFor(nowMs) > 10000)
            {
                if (m_stallSaid)
                    LogError(FormatW(L"The capture of %s is running again.", m_what.c_str()));
                m_stallSaid = false;
                m_stallBackoff.Reset();
            }
            if (stale) Teardown();
        }
        // Rebuilt after a stall only when the backoff says so, so a tap that
        // will not run is not rebuilt twice a second.
        if (m_tap == kAudioObjectUnknown && NowMs() < m_rebuildAfter) return true;

        const std::vector<AudioObjectID> objs = ObjectsFor(m_targets());

        // An inclusive tap with nothing to include is no tap. Every process it
        // named has gone, or none has made a sound yet; when one does, the
        // next scan builds it again.
        if (m_mode == Mode::Include && objs.empty())
        {
            if (m_tap != kAudioObjectUnknown) Teardown();
            return true;
        }

        if (m_tap != kAudioObjectUnknown)
        {
            if (objs == m_objs) return true;
            if (UpdateTap(objs, deviceUID)) { m_objs = objs; return true; }
            // The tap would not take its new list. Building it again is a
            // moment of silence, which is better than holding on to a list
            // that leaves a new process out.
            Teardown();
        }
        if (!Build(objs, deviceUID, err))
        {
            // Whatever half of it was made goes, so the next scan starts from
            // nothing rather than "updating" a tap with no device behind it.
            Teardown();
            return false;
        }
        m_objs = objs;
        // Built again after it went: the ring starts again at its cushion,
        // rather than filling up from empty - which the ring would take for
        // a device that cannot keep up, and grow its cushion for good.
        if (m_builtOnce)
        {
            m_ring.Clear();
            const size_t c = m_ring.Cushion();
            m_ring.PrimeSilence(c ? c : m_prime);
        }
        m_builtOnce = true;
        // Only an aggregate with a clock device is sure to call its IOProc
        // whatever is playing. One built with none (there was no output
        // device) may never call, and watching it would rebuild it forever;
        // it is rebuilt with a clock as soon as there is one (the stale
        // checks above).
        if (m_clockUID) m_stall.Arm(m_cycles.load(), NowMs(), kTapStallMs);
        else m_stall.Disarm();
        return true;
    }

    // The scan thread's clock for the watchdog: one that stops while the Mac
    // sleeps (CLOCK_UPTIME_RAW), so a night asleep is not a stalled tap. The
    // same reasoning as DeviceStream's, in devices.mm.
    static uint64_t NowMs() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ull; }
    // One that counts through sleep, for noticing that it happened.
    static uint64_t SteadyMs()
    {
        return (uint64_t)std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }

    // A System Audio block's device, there or not: one line in the log when
    // it goes and one when it comes back, and the status line meanwhile.
    void NoteDevice(bool present)
    {
        const std::wstring name = m_endpointId.empty()
            ? std::wstring(L"The default output device")
            : (m_deviceName.empty() ? std::wstring(L"The output device this block captures")
                                    : m_deviceName);
        if (present == m_devicePresent) return;
        m_devicePresent = present;
        std::lock_guard<std::mutex> g(m_statusLock);
        if (!present)
        {
            m_status = m_endpointId.empty()
                ? std::wstring(L"There is no output device to capture; waiting for one.")
                : FormatW(L"%s is not connected; waiting for it.", name.c_str());
            LogError(FormatW(L"%s is not connected, so there is no system audio to capture "
                             L"from it. The block is silent until it is.", name.c_str()));
        }
        else
        {
            m_status.clear();
            if (m_deviceWasAway)
                LogError(FormatW(L"%s is back; capturing its audio again.", name.c_str()));
        }
        m_deviceWasAway = !present;
    }

    // The Core Audio process objects for a list of pids, sorted, so that two
    // scans can be compared.
    static std::vector<AudioObjectID> ObjectsFor(const std::vector<unsigned long>& pids)
    {
        std::vector<AudioObjectID> out;
        if (pids.empty()) return out;
        const std::set<unsigned long> want(pids.begin(), pids.end());
        for (const ProcObj& p : ProcessObjects())
            if (want.count(p.pid)) out.push_back(p.obj);
        std::sort(out.begin(), out.end());
        return out;
    }

    CATapDescription* Describe(const std::vector<AudioObjectID>& objs, NSString* deviceUID)
    {
        NSMutableArray<NSNumber*>* list = [NSMutableArray arrayWithCapacity:objs.size()];
        for (AudioObjectID o : objs) [list addObject:@(o)];

        CATapDescription* d = nil;
        if (m_mode == Mode::Include)
            d = [[CATapDescription alloc] initStereoMixdownOfProcesses:list];
        else
            d = [[CATapDescription alloc] initExcludingProcesses:list
                                                    andDeviceUID:deviceUID
                                                      withStream:0];
        d.name = @"FastRoute";
        d.privateTap = YES;
        d.muteBehavior = CATapUnmuted;
        if (m_uuid) d.UUID = m_uuid;
        return d;
    }

    // Changes the list of an existing tap. The tap keeps running and the
    // aggregate never notices, so a helper joining the capture costs nothing
    // that can be heard.
    bool UpdateTap(const std::vector<AudioObjectID>& objs, NSString* deviceUID)
    {
        CATapDescription* d = Describe(objs, deviceUID);
        AudioObjectPropertyAddress a = Addr(kAudioTapPropertyDescription);
        // The property's value is the description object itself, passed by
        // reference the way every CF-typed property is.
        const void* ref = (__bridge const void*)d;
        const OSStatus st = AudioObjectSetPropertyData(m_tap, &a, 0, nullptr,
                                                       sizeof(ref), &ref);
        return st == noErr;
    }

    bool Build(const std::vector<AudioObjectID>& objs, NSString* deviceUID,
               std::wstring* err)
    {
        m_uuid = [NSUUID UUID];
        CATapDescription* d = Describe(objs, deviceUID);

        AudioObjectID tap = kAudioObjectUnknown;
        OSStatus st = AudioHardwareCreateProcessTap(d, &tap);
        if (st != noErr || tap == kAudioObjectUnknown)
        {
            if (err) *err = FormatW(
                L"macOS would not make an audio tap for %s (%s). Check that "
                L"FastRoute is allowed under System Settings, Privacy and "
                L"Security, Screen and System Audio Recording.",
                m_what.c_str(), OSStatusText((int)st).c_str());
            return false;
        }
        m_tap = tap;
        m_deviceUID = deviceUID;

        // The aggregate needs a clock, and the device the audio is going to is
        // the natural one: an exclusive tap's own device, or for an inclusive
        // tap the default output, which is where most applications are
        // playing. The tap is drift compensated against it either way.
        NSString* clockUID = deviceUID ? deviceUID : DeviceUIDOf(DefaultOutputDevice());
        m_clockUID = clockUID;

        NSString* aggUID = [NSString stringWithFormat:@"net.fastroute.tap.%@",
                                                      m_uuid.UUIDString];
        NSMutableDictionary* desc = [@{
            @kAudioAggregateDeviceNameKey:      @"FastRoute Tap",
            @kAudioAggregateDeviceUIDKey:       aggUID,
            @kAudioAggregateDeviceIsPrivateKey: @YES,
            @kAudioAggregateDeviceIsStackedKey: @NO,
            // Not auto start: that makes AudioDeviceStart wait for the first
            // tapped audio, and a session must start whether or not the
            // application is making a sound at that moment.
            @kAudioAggregateDeviceTapAutoStartKey: @NO,
            @kAudioAggregateDeviceTapListKey: @[ @{
                @kAudioSubTapUIDKey: m_uuid.UUIDString,
                @kAudioSubTapDriftCompensationKey: @YES,
            } ],
        } mutableCopy];
        if (clockUID)
        {
            desc[@kAudioAggregateDeviceMainSubDeviceKey] = clockUID;
            desc[@kAudioAggregateDeviceSubDeviceListKey] =
                @[ @{ @kAudioSubDeviceUIDKey: clockUID } ];
        }

        AudioObjectID agg = kAudioObjectUnknown;
        st = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)desc, &agg);
        if (st != noErr || agg == kAudioObjectUnknown)
        {
            if (err) *err = FormatW(L"The device to read %s through could not be "
                                    L"made (%s).", m_what.c_str(),
                                    OSStatusText((int)st).c_str());
            return false;
        }
        m_agg = agg;

        // A short cycle on the aggregate, for the same reason as every device
        // FastRoute opens (ca::RequestLowLatency): its default is the clock
        // device's, often 512 frames, and all of it is latency.
        ca::RequestLowLatency(m_agg);

        if (!Layout(err)) return false;

        st = AudioDeviceCreateIOProcID(m_agg, &TapCapture::IOProc, this, &m_proc);
        if (st == noErr)
        {
            // The clock device is a sub-device, so its own inputs and outputs
            // are in the aggregate too. Left on, a headset's or an
            // interface's microphone would be opened - the orange indicator,
            // and quite possibly a microphone permission prompt - for a block
            // that only ever wanted the tap. Only the tap's streams stay on.
            KeepOnlyStreams(true, true);      // the tap: the last input stream
            KeepOnlyStreams(false, false);    // nothing is played through it
            st = AudioDeviceStart(m_agg, m_proc);
        }
        if (st != noErr)
        {
            if (err) *err = FormatW(L"%s could not be started (%s).",
                                    m_what.c_str(), OSStatusText((int)st).c_str());
            return false;
        }
        return true;
    }

    // Switches off this IOProc's use of the aggregate's streams in one
    // direction, keeping the last one on when `keepLast` - the tap's stream,
    // which comes after the clock device's own. Counted in streams rather than
    // buffers: a non-interleaved stream is several buffers. Another client of
    // the devices underneath is not affected.
    void KeepOnlyStreams(bool input, bool keepLast)
    {
        AudioObjectPropertyAddress a = Addr(kAudioDevicePropertyIOProcStreamUsage,
                                            input ? kAudioObjectPropertyScopeInput
                                                  : kAudioObjectPropertyScopeOutput);
        UInt32 size = 0;
        if (AudioObjectGetPropertyDataSize(m_agg, &a, 0, nullptr, &size) != noErr ||
            size < sizeof(AudioHardwareIOProcStreamUsage))
            return;
        std::vector<unsigned char> raw(size);
        auto* u = reinterpret_cast<AudioHardwareIOProcStreamUsage*>(raw.data());
        u->mIOProc = (void*)m_proc;
        if (AudioObjectGetPropertyData(m_agg, &a, 0, nullptr, &size, u) != noErr) return;
        for (UInt32 i = 0; i < u->mNumberStreams; ++i)
            u->mStreamIsOn[i] = (keepLast && i + 1 == u->mNumberStreams) ? 1 : 0;
        AudioObjectSetPropertyData(m_agg, &a, 0, nullptr, size, u);
    }

    // Where in the aggregate's input the tap's audio is, and at what rate, and
    // what it takes to turn that into this session's stereo.
    bool Layout(std::wstring* err)
    {
        AudioStreamBasicDescription fmt{};
        UInt32 tapChannels = 2;
        if (GetValue(m_tap, kAudioTapPropertyFormat, &fmt) && fmt.mChannelsPerFrame)
            tapChannels = fmt.mChannelsPerFrame;

        AudioObjectPropertyAddress a = Addr(kAudioDevicePropertyStreamConfiguration,
                                            kAudioObjectPropertyScopeInput);
        UInt32 size = 0;
        std::vector<unsigned char> raw;
        if (AudioObjectGetPropertyDataSize(m_agg, &a, 0, nullptr, &size) == noErr && size)
        {
            raw.resize(size);
            if (AudioObjectGetPropertyData(m_agg, &a, 0, nullptr, &size, raw.data()) != noErr)
                raw.clear();
        }
        const AudioBufferList* abl =
            raw.size() >= sizeof(AudioBufferList)
                ? reinterpret_cast<const AudioBufferList*>(raw.data()) : nullptr;
        if (!abl || abl->mNumberBuffers == 0)
        {
            if (err) *err = FormatW(L"The device reading %s has no input.", m_what.c_str());
            return false;
        }

        // The clock device's own inputs, if it has any, come first and the
        // tap's stream last. One interleaved buffer is the usual shape; a
        // buffer per channel is allowed for.
        const UInt32 n = abl->mNumberBuffers;
        m_firstBuf = n - 1;
        m_planar = false;
        if (tapChannels > 1 && abl->mBuffers[n - 1].mNumberChannels == 1 && n >= tapChannels)
        {
            bool allMono = true;
            for (UInt32 i = n - tapChannels; i < n; ++i)
                if (abl->mBuffers[i].mNumberChannels != 1) allMono = false;
            if (allMono) { m_firstBuf = n - tapChannels; m_planar = true; }
        }

        Float64 srcRate = 0;
        if (!GetValue(m_agg, kAudioDevicePropertyNominalSampleRate, &srcRate) || srcRate <= 0)
            srcRate = fmt.mSampleRate > 0 ? fmt.mSampleRate : (Float64)m_rate;

        m_srcRate = (int)srcRate;
        if (m_res) { speex_resampler_destroy(m_res); m_res = nullptr; }
        m_stereo.assign(kChunk * kChannels, 0.0f);
        if ((int)srcRate != m_rate)
        {
            int e = 0;
            m_res = speex_resampler_init((spx_uint32_t)kChannels, (spx_uint32_t)srcRate,
                                         (spx_uint32_t)m_rate, 5, &e);
            if (!m_res)
            {
                if (err) *err = FormatW(L"%s plays at %d Hz, which could not be "
                                        L"converted to %d Hz.", m_what.c_str(),
                                        (int)srcRate, m_rate);
                return false;
            }
            m_convFrames = (size_t)((double)kChunk * m_rate / srcRate) + 64;
            m_conv.assign(m_convFrames * kChannels, 0.0f);
        }
        return true;
    }

    // Teardown for ids that are no longer valid: the IOProc, the aggregate
    // and the tap went with the service that made them, and nothing is to be
    // stopped or destroyed under numbers that may now be somebody else's.
    void Forget()
    {
        m_proc = nullptr;
        m_agg = kAudioObjectUnknown;
        m_tap = kAudioObjectUnknown;
        Teardown();
    }

    void Teardown()
    {
        if (m_agg != kAudioObjectUnknown)
        {
            if (m_proc)
            {
                // Stopping from outside the IO thread waits for the IOProc to
                // return, so nothing below is pulled from under it.
                AudioDeviceStop(m_agg, m_proc);
                AudioDeviceDestroyIOProcID(m_agg, m_proc);
                m_proc = nullptr;
            }
            AudioHardwareDestroyAggregateDevice(m_agg);
            m_agg = kAudioObjectUnknown;
        }
        if (m_tap != kAudioObjectUnknown)
        {
            AudioHardwareDestroyProcessTap(m_tap);
            m_tap = kAudioObjectUnknown;
        }
        if (m_res) { speex_resampler_destroy(m_res); m_res = nullptr; }
        m_objs.clear();
        m_deviceUID = nil;
        m_stall.Disarm();
    }

    // -- the IO thread ----------------------------------------------------

    static OSStatus IOProc(AudioObjectID, const AudioTimeStamp*,
                           const AudioBufferList* in, const AudioTimeStamp*,
                           AudioBufferList*, const AudioTimeStamp*, void* ctx)
    {
        static_cast<TapCapture*>(ctx)->OnInput(in);
        return noErr;
    }

    // Real time: no allocation, no Objective-C, nothing that waits on anything
    // but the ring's own short lock. Everything it touches was sized in
    // Layout, before the device was started.
    void OnInput(const AudioBufferList* in)
    {
        m_cycles.fetch_add(1, std::memory_order_relaxed);
        if (!in || in->mNumberBuffers == 0) return;
        const UInt32 n = in->mNumberBuffers;
        const UInt32 first = m_firstBuf < n ? m_firstBuf : n - 1;
        const bool planar = m_planar && first + 1 < n;
        const AudioBuffer& b0 = in->mBuffers[first];
        if (!b0.mData) return;

        const UInt32 ch = planar ? 1 : (b0.mNumberChannels ? b0.mNumberChannels : 1);
        const size_t frames = b0.mDataByteSize / (sizeof(float) * ch);
        if (!frames) return;
        NotePacket((unsigned)frames);

        const float* L = static_cast<const float*>(b0.mData);
        const float* R = planar ? static_cast<const float*>(in->mBuffers[first + 1].mData)
                                : nullptr;
        if (planar && (!R || in->mBuffers[first + 1].mDataByteSize / sizeof(float) < frames))
            R = L;

        for (size_t done = 0; done < frames; )
        {
            const size_t now = (frames - done) < kChunk ? (frames - done) : kChunk;
            float* s = m_stereo.data();
            if (planar)
            {
                for (size_t i = 0; i < now; ++i)
                {
                    s[i * 2]     = L[done + i];
                    s[i * 2 + 1] = R[done + i];
                }
            }
            else
            {
                // A device stream of more than two channels gives its first
                // two, which is what the device itself calls left and right.
                const size_t right = ch > 1 ? 1 : 0;
                for (size_t i = 0; i < now; ++i)
                {
                    const float* f = L + (done + i) * ch;
                    s[i * 2]     = f[0];
                    s[i * 2 + 1] = f[right];
                }
            }
            Emit(s, now);
            done += now;
        }
    }

    void Emit(const float* s, size_t frames)
    {
        if (!m_res)
        {
            m_ring.Write(s, frames);
            return;
        }
        while (frames)
        {
            spx_uint32_t inLen = (spx_uint32_t)frames;
            spx_uint32_t outLen = (spx_uint32_t)m_convFrames;
            speex_resampler_process_interleaved_float(m_res, s, &inLen,
                                                      m_conv.data(), &outLen);
            if (outLen) m_ring.Write(m_conv.data(), outLen);
            if (inLen == 0) break;      // cannot happen; never spin on the IO thread
            s += (size_t)inLen * kChannels;
            frames -= inLen;
        }
    }

    const Mode m_mode;
    const std::wstring m_endpointId;
    const std::wstring m_deviceName;     // as the block saved it, to find a moved device by
    const Targets m_targets;
    const std::wstring m_what;

    AudioObjectID m_tap = kAudioObjectUnknown;
    AudioObjectID m_agg = kAudioObjectUnknown;
    AudioDeviceIOProcID m_proc = nullptr;
    NSUUID* m_uuid = nil;
    NSString* m_deviceUID = nil;
    NSString* m_clockUID = nil;          // the aggregate's clock device
    int m_srcRate = 0;                   // the rate m_res was set up for
    std::vector<AudioObjectID> m_objs;     // what the tap names now
    bool m_reported = false;

    // The watchdog. Counted by the IOProc, read by the scan thread.
    static const uint64_t kTapStallMs = 4000;
    static const uint64_t kTapWakeGraceMs = 2500;
    recovery::SleepGap m_gap{ 3000 };
    std::atomic<bool> m_woke{ false };
    int m_wakeToken = 0;
    std::atomic<unsigned long long> m_cycles{ 0 };
    recovery::StallWatch m_stall;
    recovery::Backoff m_stallBackoff{ 1000, 30000 };
    uint64_t m_rebuildAfter = 0;
    bool m_stallSaid = false, m_builtOnce = false;
    // A System Audio block's device, for the log and the status line.
    bool m_devicePresent = true, m_deviceWasAway = false;
    mutable std::mutex m_statusLock;
    std::wstring m_status;
    // Core Audio's service restarting, heard on a queue of our own.
    std::atomic<bool> m_serviceRestarted{ false };
    dispatch_queue_t m_listenQueue = nullptr;
    AudioObjectPropertyListenerBlock m_restartListener = nullptr;

    // Set before the device starts, read only by the IO thread after.
    UInt32 m_firstBuf = 0;
    bool m_planar = false;
    SpeexResamplerState* m_res = nullptr;
    std::vector<float> m_stereo, m_conv;
    size_t m_convFrames = 0;

    std::mutex m_waitLock;
    std::condition_variable m_wake;
};

std::wstring NameForPid(unsigned long pid)
{
    const std::wstring name = ExeNameOfPid((pid_t)pid);
    return name.empty() ? FormatW(L"process %lu", pid) : name;
}

}   // namespace

std::unique_ptr<CaptureSource> MakeProcessLoopback(unsigned long pid, int rate)
{
    // The tree is asked for afresh on every scan, because it is not fixed: a
    // browser starts and stops renderers, and Chromium restarts its audio
    // service whenever it likes. Taking the pids once would capture the
    // process that happened to be playing when the session started.
    auto targets = [pid]() {
        return TapIncludePids(EnumProcessTree(), { pid }, SelfPid());
    };
    return std::unique_ptr<CaptureSource>(new TapCapture(
        TapCapture::Mode::Include, std::wstring(), targets, NameForPid(pid), rate));
}

std::unique_ptr<CaptureSource> MakeLoopbackCapture(const std::wstring& endpointId, int rate)
{
    // Everything on the device. "Everything" still leaves FastRoute out, as
    // every tap here does: it costs nothing and it means no session can feed
    // its own output back into itself.
    return MakeSystemCapture(endpointId, std::vector<std::wstring>(), rate);
}

std::unique_ptr<CaptureSource> MakeSystemCapture(const std::wstring& endpointId,
                                                 const std::vector<std::wstring>& exclude,
                                                 int rate, const std::wstring& deviceName)
{
    // Unlike Windows this is one capture with or without exclusions: a tap can
    // be told "this device, without these processes" directly. The exclusion
    // list is still rescanned, because an excluded application that starts
    // after the session - or a helper of one that restarts - is a new process
    // the tap has never heard of.
    auto targets = [exclude]() {
        return TapExcludePids(EnumProcessTree(), exclude, SelfPid());
    };
    return std::unique_ptr<CaptureSource>(new TapCapture(
        TapCapture::Mode::Exclude, endpointId, targets, L"the system audio", rate,
        deviceName));
}

std::unique_ptr<CaptureSource> MakeMultiAppCapture(const std::vector<std::wstring>& names,
                                                   int rate)
{
    // One tap for all of them, rather than Windows' one capture per program
    // summed: a tap is a mix of whatever processes it is given, so the
    // summing is Core Audio's. Each program is still found by the same rule a
    // single-program block uses, and taken with its whole tree.
    auto targets = [names]() {
        const std::vector<ProcessEntry> tree = EnumProcessTree();
        const std::vector<AudioProcess> audio = PlayingProcesses(kAudioObjectUnknown, true);
        std::vector<unsigned long> roots;
        for (const std::wstring& name : names)
        {
            const unsigned long pid = SelectAppCaptureTarget(tree, audio, name);
            if (pid && !Contains(roots, pid)) roots.push_back(pid);   // not running; maybe later
        }
        return TapIncludePids(tree, roots, SelfPid());
    };

    std::wstring what;
    for (const std::wstring& n : names)
        what += (what.empty() ? L"" : L", ") + n;
    if (what.empty()) what = L"the applications in this block";
    return std::unique_ptr<CaptureSource>(new TapCapture(
        TapCapture::Mode::Include, std::wstring(), targets, what, rate));
}
