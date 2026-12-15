#include "recovery.h"
#include "util.h"

#include <algorithm>

namespace recovery {

// --- which present device a block means ---------------------------------------

static bool Fits(const PresentDevice& d, bool needIn, bool needOut)
{
    return (!needIn || d.ins > 0) && (!needOut || d.outs > 0);
}

static size_t CommonPrefix(const std::wstring& a, const std::wstring& b)
{
    size_t n = 0;
    while (n < a.size() && n < b.size() && a[n] == b[n]) ++n;
    return n;
}

Choice ChooseDevice(const std::wstring& savedUid, const std::wstring& savedName,
                    bool needIn, bool needOut, const std::vector<PresentDevice>& present,
                    const std::wstring& defaultUid, const std::vector<InUse>& inUse)
{
    Choice c;
    if (savedUid.empty())
    {
        // The system default, whatever it is now. A default with nothing in
        // the direction asked for is no default for this block.
        for (size_t i = 0; i < present.size(); ++i)
            if (!defaultUid.empty() && present[i].uid == defaultUid &&
                Fits(present[i], needIn, needOut))
            {
                c.index = (int)i;
                c.how = Match::Default;
                c.candidates = 1;
                return c;
            }
        return c;
    }

    // The saved UID, hidden or not: it was chosen once, so it is a choice.
    for (size_t i = 0; i < present.size(); ++i)
        if (present[i].uid == savedUid)
        {
            c.index = (int)i;
            c.how = Fits(present[i], needIn, needOut) ? Match::Exact : Match::NoChannels;
            c.candidates = 1;
            // A device that is here but has lost the channels this block
            // uses (an aggregate edited, a headset in another mode) is still
            // the device meant: standing another of the same name in for it
            // would be a surprise.
            return c;
        }

    if (savedName.empty()) return c;

    // By name: exactly, and failing that, ignoring case. Never a hidden
    // device, which is part of something else.
    for (int pass = 0; pass < 2 && c.index < 0; ++pass)
    {
        std::vector<size_t> found;
        for (size_t i = 0; i < present.size(); ++i)
        {
            const PresentDevice& d = present[i];
            if (d.hidden || d.uid.empty() || !Fits(d, needIn, needOut)) continue;
            const bool same = pass == 0 ? d.name == savedName : IEquals(d.name, savedName);
            if (same) found.push_back(i);
        }
        if (found.empty()) continue;
        c.candidates = (int)found.size();
        // Another unit of the same name, open here for a different block's
        // device, is not this block's device.
        std::vector<size_t> free;
        for (size_t i : found)
        {
            bool taken = false;
            for (const InUse& u : inUse)
                if (u.uid == present[i].uid && u.savedUid != savedUid) taken = true;
            if (taken) ++c.taken;
            else free.push_back(i);
        }
        if (free.empty()) return c;     // every namesake is somebody else's
        // One already open here for a block saved with this same UID is the
        // unit this block means - another session found it first - so it is
        // taken over any other namesake, however alike their UIDs look.
        std::vector<size_t> mine;
        for (size_t i : free)
            for (const InUse& u : inUse)
                if (u.uid == present[i].uid && u.savedUid == savedUid)
                {
                    mine.push_back(i);
                    break;
                }
        found.swap(mine.empty() ? free : mine);
        size_t best = found[0];
        for (size_t i : found)
        {
            const size_t pi = CommonPrefix(present[i].uid, savedUid);
            const size_t pb = CommonPrefix(present[best].uid, savedUid);
            if (pi > pb || (pi == pb && present[i].uid < present[best].uid)) best = i;
        }
        c.index = (int)best;
        c.how = Match::ByName;
    }
    return c;
}

// --- what a stream says about itself --------------------------------------------

void StreamHealth::Describe(const std::wstring& name, bool systemDefault, bool output)
{
    m_name = name;
    m_default = systemDefault;
    m_output = output;
}

std::wstring StreamHealth::Label(bool sentence) const
{
    if (!m_name.empty()) return m_name;
    return sentence ? std::wstring(L"The device this block uses")
                    : std::wstring(L"the device this block uses");
}

std::wstring StreamHealth::Opened(uint64_t nowMs)
{
    std::wstring line;
    if (m_announced)
    {
        // A block on the default may well come back on a different device
        // from the one it lost, so it says which.
        line = m_default ? FormatW(L"Now using %s, the default %s device.", Label(false).c_str(),
                                   m_output ? L"output" : L"input")
                         : FormatW(L"%s is back.", Label(true).c_str());
        m_back = true;
        m_backAt = nowMs;
    }
    m_announced = false;
    m_neverSeen = false;
    m_lastWhy.clear();
    m_why.clear();
    // Opened again after a stall is not yet running again: that is said when
    // cycles arrive (Flowing), since a device held by somebody else opens
    // perfectly well and then never calls.
    m_state = m_stallLogged ? State::Stalled : State::Open;
    return line;
}

std::wstring StreamHealth::Reopening()
{
    if (m_state == State::Open) m_state = State::Reopening;
    return std::wstring();
}

std::wstring StreamHealth::Lost()
{
    if (m_state == State::Waiting) return std::wstring();
    m_state = State::Waiting;
    m_back = false;
    m_stallLogged = false;
    if (m_announced) return std::wstring();     // already said, as a refusal
    m_announced = true;
    if (m_default)
        return FormatW(L"%s, the default %s device, went away and there is no other. The "
                       L"block is silent until there is one.", Label(true).c_str(),
                       m_output ? L"output" : L"input");
    return FormatW(L"%s was disconnected or stopped responding. Its block is silent until "
                   L"it comes back.", Label(true).c_str());
}

std::wstring StreamHealth::AbsentAtStart()
{
    m_state = State::Waiting;
    m_neverSeen = true;
    m_announced = true;
    m_back = false;
    if (m_default)
        return FormatW(L"There is no %s device. The session is running without one and "
                       L"will use the default as soon as there is one.",
                       m_output ? L"output" : L"input");
    return FormatW(L"%s is not connected. The session is running without it and will "
                   L"use it as soon as it is plugged in.", Label(true).c_str());
}

std::wstring StreamHealth::Refused(const std::wstring& why)
{
    m_state = State::Refused;
    m_why = why;
    m_back = false;
    if (why == m_lastWhy) return std::wstring();    // once per reason
    m_lastWhy = why;
    m_announced = true;
    return why;
}

std::wstring StreamHealth::Stalled(const std::wstring& detail)
{
    m_state = State::Stalled;
    m_stallDetail = detail;
    m_back = false;
    if (m_stallLogged) return std::wstring();
    m_stallLogged = true;
    return FormatW(L"%s stopped running%s. Restarting it.", Label(true).c_str(), detail.c_str());
}

std::wstring StreamHealth::Flowing()
{
    if (!m_stallLogged) return std::wstring();
    m_stallLogged = false;
    m_state = State::Open;
    return FormatW(L"%s is running again.", Label(true).c_str());
}

std::wstring StreamHealth::Status(uint64_t nowMs) const
{
    switch (m_state)
    {
    case State::Waiting:
        if (m_default)
            return FormatW(L"There is no %s device; waiting for one.",
                           m_output ? L"output" : L"input");
        if (m_neverSeen && !m_name.empty())
            return FormatW(L"No device called %s is connected; waiting for it.",
                           Label(false).c_str());
        return FormatW(L"%s is not connected; waiting for it.", Label(true).c_str());
    case State::Refused:
        return m_why;
    case State::Stalled:
        return FormatW(L"%s has stopped running%s; trying to restart it.", Label(true).c_str(),
                       m_stallDetail.c_str());
    case State::Open:
        if (m_back && nowMs - m_backAt < kBackShownMs)
            return FormatW(L"%s is back.", Label(true).c_str());
        return std::wstring();
    case State::Reopening:
        return std::wstring();
    }
    return std::wstring();
}

// --- noticing a stream that has stopped -----------------------------------------

void StallWatch::Arm(uint64_t cycles, uint64_t nowMs, uint64_t graceMs)
{
    m_armed = true;
    m_flowing = false;
    m_fired = false;
    m_last = cycles;
    m_since = nowMs;
    m_grace = graceMs;
    m_flowSince = nowMs;
}

bool StallWatch::Stalled(uint64_t cycles, uint64_t nowMs)
{
    if (!m_armed) return false;
    if (cycles != m_last)
    {
        // A gap longer than the grace that then recovered by itself still
        // restarts the measure of how long it has been flowing.
        if (!m_flowing || nowMs - m_since > m_grace) m_flowSince = nowMs;
        m_flowing = true;
        m_last = cycles;
        m_since = nowMs;
        m_fired = false;
        return false;
    }
    if (m_fired || nowMs - m_since < m_grace) return false;
    m_fired = true;
    m_flowing = false;
    return true;
}

// --- the stand-in clock ----------------------------------------------------------

void StandbyPacer::Start(uint64_t nowUs, int rate, uint64_t maxLagUs)
{
    m_t0 = nowUs;
    m_done = 0;
    m_skipped = 0;
    m_rate = rate;
    m_maxLag = maxLagUs;
}

size_t StandbyPacer::Due(uint64_t nowUs)
{
    if (m_rate <= 0 || nowUs <= m_t0) return 0;
    // Exact integer arithmetic: microseconds times a rate stays well inside
    // 64 bits for years of running.
    const uint64_t target = (nowUs - m_t0) * (uint64_t)m_rate / 1000000ull;
    if (target <= m_done) return 0;
    uint64_t due = target - m_done;
    const uint64_t most = m_maxLag * (uint64_t)m_rate / 1000000ull;
    if (due > most)
    {
        // Held up. What is beyond the most allowed is let go: counted as
        // accounted for, so it is not owed again on the next wake.
        m_skipped += due - most;
        m_done += due - most;
        due = most;
    }
    m_done += due;
    return (size_t)due;
}

}  // namespace recovery
