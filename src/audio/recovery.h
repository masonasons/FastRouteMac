#pragma once
// ---------------------------------------------------------------------------
// Device loss and recovery, as decisions
//
// Everything that holds a Core Audio device - a device block's IOProc, an
// audio interface's shared hub, the clock a recording-only session runs on -
// has to answer the same few questions when the hardware moves under it: which
// of the devices present now is the one this block means, whether what just
// happened is worth a line in the error log, what the session window should
// say about it, when a stream that has stopped being called has stopped for
// good, and how much audio a stand-in clock owes the graph. The answers are
// here, as plain C++ with no Core Audio in sight, so they can be checked
// without unplugging anything (tests/test_device_recovery.cpp). devices.mm
// and taps.mm do the asking and the acting.
// ---------------------------------------------------------------------------
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace recovery {

// --- which present device a block means ---------------------------------------

// One device as it is now: what a block could be pointed at.
struct PresentDevice
{
    std::wstring uid;
    std::wstring name;
    int ins = 0, outs = 0;
    bool hidden = false;    // the halves of an aggregate, as a rule; never a choice
};

enum class Match
{
    Exact,          // the saved UID is present, with channels in the direction
    ByName,         // the saved UID is gone; a device of the saved name stands in
    Default,        // the block asks for the system default, and there is one
    NoChannels,     // the saved UID is present but has nothing in that direction
    None,           // nothing present is this block's device
};

struct Choice
{
    int index = -1;         // into the list given, or -1
    Match how = Match::None;
    int candidates = 0;     // devices of the saved name that would do
    int taken = 0;          // of those, already open here for another block's device
};

// A device this process has open now, and the UID the block that opened it
// was saved with ("" for a block on the system default). Two blocks saved
// with the same UID mean the same physical device; two with different UIDs
// mean two different ones, even when the devices share a name.
struct InUse
{
    std::wstring uid;
    std::wstring savedUid;
};

// Which of `present` a block saved as (`savedUid`, `savedName`) means, in the
// direction(s) it needs. An empty UID asks for the system default, which is
// `defaultUid`.
//
// The UID first, because it is the one name for a device that survives a
// reboot. But many UIDs carry where the device is plugged in - a USB
// microphone's has the port's location in it - so the same microphone in the
// next socket along is a UID nobody has seen before. Then the saved name
// stands in: an exact match first, then one differing only in case. Several of
// the same name (two identical headsets) are chosen between deterministically,
// so a session comes up on the same one every time: the one whose UID shares
// most of its beginning with the saved UID (the same maker and model, as a
// rule, differing only in the location), and among equals the lowest UID.
//
// A device already open here for a block saved with a different UID is never
// stood in: it is another unit that happens to share the name, and taking it
// could mean playing into the microphone the session is recording from, or
// two audio interface blocks driving one interface. Only a device open for a
// block saved with the same UID (the same unit, used twice) can be shared,
// and is then preferred to any other namesake.
// When every namesake is taken there is no stand-in, and the block waits.
Choice ChooseDevice(const std::wstring& savedUid, const std::wstring& savedName,
                    bool needIn, bool needOut, const std::vector<PresentDevice>& present,
                    const std::wstring& defaultUid,
                    const std::vector<InUse>& inUse = std::vector<InUse>());

// --- what a stream says about itself --------------------------------------------
//
// One stream's history, reduced to what is worth telling anybody. Every event
// returns the line the error log should get, or an empty string - and the rule
// is one line when a device goes and one when it comes back, never a line per
// retry or per cycle. Status() is the line for the session window, or empty
// when there is nothing to add to the block's own parameters.
//
// Not thread safe: the caller keeps it behind its own lock.
class StreamHealth
{
public:
    enum class State
    {
        Open,           // the IOProc is running
        Reopening,      // closed on purpose, to be opened again at once
        Waiting,        // the device is not there; looking for it
        Refused,        // the device is there and will not do; `why` says why
        Stalled,        // the device is there but stopped calling the IOProc
    };

    // How to name the device. `systemDefault` is a block that follows the
    // system default rather than naming a device; `output` is its direction.
    void Describe(const std::wstring& name, bool systemDefault, bool output);
    const std::wstring& Name() const { return m_name; }

    std::wstring Opened(uint64_t nowMs);
    std::wstring Reopening();
    std::wstring Lost();
    // The session started without the device, and nothing present matches
    // it by UID or by name. Nothing here can tell a device unplugged since
    // yesterday from one this Mac has never had, so the status says plainly
    // that no such device is connected, rather than that it went away.
    std::wstring AbsentAtStart();
    std::wstring Refused(const std::wstring& why);
    std::wstring Stalled(const std::wstring& detail);
    // Cycles are arriving again after a stall.
    std::wstring Flowing();

    std::wstring Status(uint64_t nowMs) const;
    State Current() const { return m_state; }

    // How long "is back" stays in the session window after a return.
    static const uint64_t kBackShownMs = 15000;

private:
    std::wstring Label(bool sentence) const;

    State m_state = State::Reopening;
    std::wstring m_name;
    bool m_default = false, m_output = true;
    bool m_announced = false;   // a loss or a refusal was logged, so a return is too
    bool m_neverSeen = false;   // absent since the session started
    bool m_stallLogged = false;
    std::wstring m_why, m_lastWhy, m_stallDetail;
    uint64_t m_backAt = 0;
    bool m_back = false;
};

// --- noticing a stream that has stopped -----------------------------------------
//
// An IOProc counts its cycles; the watching thread looks at the count now and
// then. A device that is present and started but has not called for `grace`
// milliseconds has stopped - another process took it in hog mode, a driver
// hiccuped, or it did not start again after the Mac slept.
class StallWatch
{
public:
    void Arm(uint64_t cycles, uint64_t nowMs, uint64_t graceMs);
    void Disarm() { m_armed = false; }
    // True once per stop: the count has not moved for the grace period.
    bool Stalled(uint64_t cycles, uint64_t nowMs);
    // Whether any cycle has arrived since it was armed.
    bool Flowing() const { return m_flowing; }
    // How long cycles have been arriving without a pause longer than the
    // grace, which is how a restart is judged to have worked.
    uint64_t FlowingFor(uint64_t nowMs) const
    {
        return m_flowing && nowMs > m_flowSince ? nowMs - m_flowSince : 0;
    }

private:
    bool m_armed = false, m_flowing = false, m_fired = false;
    uint64_t m_last = 0, m_since = 0, m_grace = 0, m_flowSince = 0;
};

// Noticing that the Mac slept, from the watching thread's own ticks. A thread
// that ticks every half second and finds several seconds gone since its last
// tick was not running for them - the Mac was asleep, or the process stopped
// - and nothing about a device can be judged from that stretch. It may tick
// before NSWorkspace says the Mac woke, so it cannot wait to be told. Fed a
// clock that keeps counting through sleep (steady_clock); the watchdog itself
// runs on one that does not (see devices.mm), so this is the second guard.
class SleepGap
{
public:
    explicit SleepGap(uint64_t gapMs) : m_gap(gapMs) {}
    void Reset(uint64_t nowMs) { m_last = nowMs; m_any = true; }
    // True when this tick comes more than the gap after the last one.
    bool Slept(uint64_t nowMs)
    {
        const bool slept = m_any && nowMs > m_last && nowMs - m_last > m_gap;
        m_last = nowMs;
        m_any = true;
        return slept;
    }

private:
    uint64_t m_gap, m_last = 0;
    bool m_any = false;
};

// How long to wait before trying again something that did not work: doubling
// from `first` to `most`. A restart that does not help (a device held in hog
// mode by somebody else) is then tried now and then, not twice a second.
class Backoff
{
public:
    Backoff(uint64_t first, uint64_t most) : m_first(first), m_most(most), m_next(first) {}
    uint64_t Next()
    {
        const uint64_t d = m_next;
        m_next = m_next * 2 > m_most ? m_most : m_next * 2;
        return d;
    }
    void Reset() { m_next = m_first; }

private:
    uint64_t m_first, m_most, m_next;
};

// At most one line in `periodMs`, for things that can happen every cycle -
// a processor overload - and are worth knowing about, but not that often.
class RateLimit
{
public:
    explicit RateLimit(uint64_t periodMs) : m_period(periodMs) {}
    bool Allow(uint64_t nowMs)
    {
        if (m_any && nowMs - m_last < m_period) return false;
        m_any = true;
        m_last = nowMs;
        return true;
    }

private:
    uint64_t m_period, m_last = 0;
    bool m_any = false;
};

// --- the stand-in clock ----------------------------------------------------------
//
// While the output that clocks a session is away, the watching thread pulls
// the graph instead, so recorders, network sends and the other outputs keep
// going. How much to pull is worked out from a fixed starting point rather
// than by adding up the gaps between wakes, so the rounding of each wake never
// accumulates: after an hour it has pulled an hour, to the frame. A thread
// held up for longer than `maxLagUs` does not try to make all of it up at
// once - the excess is let go, and is not owed again afterwards.
class StandbyPacer
{
public:
    void Start(uint64_t nowUs, int rate, uint64_t maxLagUs = 250000);
    // Frames owed at `nowUs`, which are then counted as delivered.
    size_t Due(uint64_t nowUs);
    // Frames handed out, and frames let go after a hold-up; together they are
    // always the time since Start at the rate, to the frame.
    uint64_t Delivered() const { return m_done - m_skipped; }
    uint64_t Skipped() const { return m_skipped; }
    int Rate() const { return m_rate; }

private:
    uint64_t m_t0 = 0, m_done = 0, m_skipped = 0, m_maxLag = 250000;
    int m_rate = 0;
};

}  // namespace recovery
