// The Ring that a capture source buffers through, for the harnesses only.
//
// Ring belongs to the coreaudio area (src/audio/capture.mm, from the Windows
// capture.cpp), and while that area is still a stub there is none in the core
// library - so a harness that runs a real Net Receive block would call into
// nothing. This is the Windows implementation, word for word, with every
// member marked weak, so that it can never collide with the real one: if
// the real one is linked in, its definitions win.
//
// That is not a guarantee the real one is what runs - a static library member
// is only pulled in for a symbol nothing else has defined, and this defines
// them. So delete this file (and its mention in tests/CMakeLists.txt) once the
// coreaudio area has landed, and the harness then checks the real Ring.
#include "audio/audio.h"

#define FR_WEAK __attribute__((weak))

FR_WEAK void Ring::Write(const float* src, size_t frames)
{
    std::lock_guard<std::mutex> g(m_lock);

    // Once per call, not once per frame.
    //
    // This counted a glitch for every frame it had to drop, so one burst
    // arriving after a stall - which is a single event, and the ordinary shape
    // of a network catching up - was counted in the hundreds. That mattered
    // for more than the tally: the drift correction latches on at five
    // glitches, so a single overflow of five frames turned the resampler on
    // for the life of the stream, after which the pitch rode the buffer depth.
    // Twelve seconds of a stalling link was reporting three and a half
    // thousand glitches for six stalls.
    bool dropped = false;

    for (size_t i = 0; i < frames; ++i)
    {
        // Past the backlog ceiling the oldest frame goes. This is an emergency
        // valve, not an operating mechanism: reaching it means audio is being
        // discarded, and the newest is the audio worth keeping.
        if (m_count >= m_maxBacklog)
        {
            dropped = true;
            while (m_count >= m_maxBacklog)
            {
                m_read = (m_read + 1) % m_frames;
                --m_count;
            }
        }
        float* dst = &m_buf[m_write * kChannels];
        for (int c = 0; c < kChannels; ++c) dst[c] = src[i * kChannels + c];
        m_write = (m_write + 1) % m_frames;
        ++m_count;
    }

    if (dropped) m_glitches.fetch_add(1);
    m_framesIn.fetch_add(frames);
}

FR_WEAK void Ring::PrimeSilence(size_t frames)
{
    std::lock_guard<std::mutex> g(m_lock);
    for (size_t i = 0; i < frames && m_count < m_maxBacklog; ++i)
    {
        float* dst = &m_buf[m_write * kChannels];
        for (int c = 0; c < kChannels; ++c) dst[c] = 0.0f;
        m_write = (m_write + 1) % m_frames;
        ++m_count;
    }
}

// How far the drift correction is allowed to go, and how hard it pulls.
//
// A quarter of one percent is about four cents, which is not audible as pitch;
// the gain is scaled so that a depth error of one whole buffer asks for just
// about all of that and anything smaller asks for proportionally less. A
// correction that saturates would be a correction that oscillates.
static const double kMaxDriftRatio = 0.0025;
static const double kDepthGain = 0.0004;

// Catmull-Rom through p1..p2, with p0 and p3 as the surrounding points. At
// x == 0 it returns p1 exactly, so a ratio of 1.0 with no accumulated
// fraction is bit-for-bit passthrough.
static inline float Interp(float p0, float p1, float p2, float p3, double x)
{
    double a = 2.0 * p1;
    double b = p2 - p0;
    double c = 2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3;
    double d = 3.0 * (p1 - p2) + p3 - p0;
    return (float)(0.5 * (a + x * (b + x * (c + x * d))));
}

FR_WEAK size_t Ring::Read(float* dst, size_t frames)
{
    std::lock_guard<std::mutex> g(m_lock);
    m_depth.store(m_count);
    m_framesOut.fetch_add(frames);
    if (frames == 0) return 0;

    unsigned long long inNow = m_framesIn.load();
    unsigned long long arrived = inNow - m_lastIn;
    m_lastIn = inNow;

    // Truly idle means nothing in the ring and nothing arriving. A ring that
    // has run dry while audio is still coming in is not idle - it is a source
    // that stalled for a moment, which is what every wireless link does - and
    // leaving those reads out of the measurement below biased it upwards:
    // their output went uncounted while the audio that turned up immediately
    // afterwards was counted in. The measured ratio then climbed past the
    // threshold, the correction engaged, and the pitch rode the buffer depth
    // from then on. That was the wander.
    const bool idle = (m_count == 0 && arrived == 0);

    // Rate measurement.
    //
    // This has to be a ratio of totals over a window, never an average of
    // per-read ratios. Packets do not arrive on every read: some reads see
    // none, some see two. Averaging per-read ratios while discarding the empty
    // ones - which is what an "only learn when data arrived" guard does -
    // biases the estimate upwards by exactly the reads it threw away. The
    // converter then engages and pitch shifts the whole session by several
    // percent, wandering as the estimate wanders. Totals over the same span
    // cannot be biased that way.
    //
    // Idle stretches are skipped entirely, or a silent source would drag the
    // measured ratio towards zero.
    if (!idle)
    {
        m_measIn += arrived;
        m_measOut += frames;
        if (m_measOut >= (unsigned long long)m_target * 50)   // roughly a second
        {
            double measured = (double)m_measIn / (double)m_measOut;
            double prev = m_ratioEst.load();
            m_ratioEst.store(prev + 0.25 * (measured - prev));
            m_measIn = m_measOut = 0;
        }
    }

    const double est = m_ratioEst.load();
    const double want = (double)m_target + (double)frames * est;
    const double err = (double)m_count - want;

    // The converter stays latched off until this input has proved it needs
    // one, and once on it stays on for the life of the stream. A hiccup while
    // the graph is starting up is not proof of anything, so it takes several.
    //
    // At a ratio of exactly 1.0 with no accumulated fraction the interpolator
    // is bit-for-bit passthrough, so an input running at our rate is left
    // completely alone.
    if (!m_engaged && m_glitches.load() > 4 && (est < 0.99 || est > 1.01))
    {
        m_engaged = true;
        m_engagedFlag.store(true);
    }

    double ratio = 1.0;
    if (m_engaged)
    {
        ratio = est + kDepthGain * err / (double)frames;
        // What this corrects is two clocks differing, and real crystals differ
        // by tens of parts per million - a quarter of one percent is already
        // twenty times more authority than that needs, and is about four
        // cents, which is below hearing it as a pitch at all.
        //
        // It used to be allowed five percent, which is most of a semitone,
        // with a gain that let one packet's worth of depth move the pitch by
        // one and a half percent. On a packetised source the depth moves by a
        // packet all the time, so the correction rode it. The buffer is what
        // absorbs jitter; the resampler is only for drift, and it should be
        // too slow and too weak to be noticed doing it.
        if (ratio < 1.0 - kMaxDriftRatio) ratio = 1.0 - kMaxDriftRatio;
        if (ratio > 1.0 + kMaxDriftRatio) ratio = 1.0 + kMaxDriftRatio;
    }

    double pos = m_frac;
    size_t got = 0;
    bool starved = false;

    for (size_t i = 0; i < frames; ++i)
    {
        size_t i1 = (size_t)pos;
        if (i1 + 2 >= m_count)
        {
            // Ran dry. Mid-read that is a real discontinuity; an entirely
            // empty ring just means nothing is being played into it.
            if (!starved && !idle) { starved = true; m_glitches.fetch_add(1); }
            for (int c = 0; c < kChannels; ++c) dst[i * kChannels + c] = 0.0f;
            continue;
        }
        double x = pos - (double)i1;
        for (int c = 0; c < kChannels; ++c)
        {
            float p0 = (i1 == 0) ? m_hist[c] : *At(i1 - 1, c);
            dst[i * kChannels + c] =
                Interp(p0, *At(i1, c), *At(i1 + 1, c), *At(i1 + 2, c), x);
        }
        pos += ratio;
        ++got;
    }

    size_t consumed = (size_t)pos;
    if (consumed > m_count) consumed = m_count;
    if (consumed > 0)
    {
        for (int c = 0; c < kChannels; ++c) m_hist[c] = *At(consumed - 1, c);
        m_read = (m_read + consumed) % m_frames;
        m_count -= consumed;
    }
    m_frac = (starved || idle) ? 0.0 : pos - (double)consumed;
    return got;
}

// How much is in the ring right now, as opposed to Depth(), which is what the
// last read saw. A stream throttling itself against the mixer needs the live
// figure: it is filling the ring between reads, not at them.
FR_WEAK size_t Ring::Count()
{
    std::lock_guard<std::mutex> g(m_lock);
    return m_count;
}

FR_WEAK void Ring::Clear()
{
    std::lock_guard<std::mutex> g(m_lock);
    m_read = m_write = m_count = 0;
    m_depth.store(0);
    m_frac = 0.0;
    m_measIn = m_measOut = 0;
    m_engaged = false;
    m_engagedFlag.store(false);
    m_ratioEst.store(1.0);
    m_lastIn = 0;
    for (int c = 0; c < kChannels; ++c) m_hist[c] = 0.0f;
    // A deliberate flush is not a dropout, and the tallies restart with it.
    m_glitches.store(0);
    m_framesIn.store(0);
    m_framesOut.store(0);
}

