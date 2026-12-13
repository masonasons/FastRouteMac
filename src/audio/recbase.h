#pragma once
// ---------------------------------------------------------------------------
// What recorder.cpp and encoders.mm share, and nobody else needs.
//
// On Windows every encoded format but the two Ogg ones went through one Media
// Foundation sink writer, so the writer thread and the encoder lived in one
// file. Here FLAC, MP3 and AAC are three different libraries - libFLAC, LAME
// and AudioToolbox - and the AudioToolbox one is Objective-C++, so they live in
// encoders.mm while the rest of the recorder stays portable C++. This header
// is the seam between the two.
// ---------------------------------------------------------------------------
#include "audio.h"
#include "resample.h"

#include <cmath>
#include <condition_variable>
#include <deque>
#include <thread>
#include <vector>

// ---------------------------------------------------------------------------
// Writer thread
//
// Encoding must never happen on the mixer's thread: the file system and the
// encoders both block. Audio is queued and a writer thread drains it. The
// queue is deliberately unbounded - dropping a recording to save a few
// megabytes of RAM would be the wrong trade.
// ---------------------------------------------------------------------------
class RecorderBase : public Recorder
{
public:
    void Write(const float* buf, size_t frames) override
    {
        if (!m_running) return;
        {
            std::lock_guard<std::mutex> g(m_lock);
            m_queue.insert(m_queue.end(), buf, buf + frames * kChannels);
        }
        m_wake.notify_one();
    }

    void Stop() override
    {
        // Under the lock, for the same lost-wakeup reason as RecordSink::Stop.
        {
            std::lock_guard<std::mutex> g(m_lock);
            if (!m_running) return;
            m_running = false;
        }
        m_wake.notify_all();
        if (m_thread.joinable()) m_thread.join();
        Close();
    }

    std::wstring Path() const override { return m_path; }

protected:
    // Called by each subclass's Start once it knows what it has settled on -
    // which need not be what was asked for, since a format can refuse. After
    // this, m_rate is the rate going into the file and Encode is called at it.
    void SetFormat(int inRate, int fileRate, int bits)
    {
        m_rate = fileRate > 0 ? fileRate : inRate;
        m_bits = bits;
        // Quality 10 rather than the live default: this runs on the writer
        // thread, where the only thing waiting on it is the file.
        m_conv.Prepare(inRate > 0 ? inRate : m_rate, m_rate, 10);
    }

    void RunWriter()
    {
        m_running = true;
        m_thread = std::thread([this] {
            std::vector<float> chunk;
            for (;;)
            {
                {
                    std::unique_lock<std::mutex> g(m_lock);
                    m_wake.wait(g, [this] { return !m_queue.empty() || !m_running; });
                    if (m_queue.empty() && !m_running) break;
                    chunk.assign(m_queue.begin(), m_queue.end());
                    m_queue.clear();
                }
                if (chunk.empty()) continue;

                // Recording at a rate of its own is converted here rather
                // than anywhere nearer the audio clock. Latched off entirely
                // when the two rates agree, which is the ordinary case.
                if (!m_conv.Engaged())
                {
                    Encode(chunk.data(), chunk.size() / kChannels);
                    continue;
                }
                m_converted.clear();
                m_conv.Run(chunk.data(), chunk.size() / kChannels, m_converted);
                if (!m_converted.empty())
                    Encode(m_converted.data(), m_converted.size() / kChannels);
            }
        });
    }

    static inline float Clamp1(float v)
    {
        return v > 1.0f ? 1.0f : (v < -1.0f ? -1.0f : v);
    }

    // Converts the interleaved float bus to interleaved 16 bit PCM.
    static void ToPcm16(const float* src, size_t frames, std::vector<short>& dst)
    {
        dst.resize(frames * kChannels);
        for (size_t i = 0; i < frames * kChannels; ++i)
            dst[i] = (short)lrintf(Clamp1(src[i]) * 32767.0f);
    }

    // The same at 24 bit, three bytes per sample, little endian - which is a
    // byte stream rather than any integer type, so it is built as one.
    static void ToPcm24(const float* src, size_t frames,
                        std::vector<unsigned char>& dst)
    {
        dst.resize(frames * kChannels * 3);
        unsigned char* p = dst.data();
        for (size_t i = 0; i < frames * kChannels; ++i)
        {
            const long q = lrintf(Clamp1(src[i]) * 8388607.0f);
            const unsigned long u = (unsigned long)q;
            *p++ = (unsigned char)(u & 0xFF);
            *p++ = (unsigned char)((u >> 8) & 0xFF);
            *p++ = (unsigned char)((u >> 16) & 0xFF);
        }
    }

    virtual void Encode(const float* buf, size_t frames) = 0;
    virtual void Close() = 0;

    std::wstring m_path;
    int m_rate = 48000;     // the rate going into the file, after conversion
    int m_bits = 16;

private:
    Converter m_conv;
    std::vector<float> m_converted;
    std::deque<float> m_queue;
    std::mutex m_lock;
    std::condition_variable m_wake;
    std::thread m_thread;
    std::atomic<bool> m_running{ false };
};

// ---------------------------------------------------------------------------
// The three encoders in encoders.mm, and what each will take. recorder.cpp
// owns the lists the rest of the program sees (RecFormatRates and friends);
// these are where it gets the encoder-specific parts of them.
// ---------------------------------------------------------------------------
std::unique_ptr<Recorder> MakeFlacRecorder();
std::unique_ptr<Recorder> MakeMp3Recorder();
std::unique_ptr<Recorder> MakeAacRecorder();

// Every rate a block may be set to, before a format narrows it. Ascending.
extern const int kRecCandidateRates[];
extern const int kRecCandidateRateCount;

// The rates each encoder takes, ascending, from the candidates above.
std::vector<int> FlacEncoderRates();
std::vector<int> Mp3EncoderRates();
// Asked of AudioToolbox (kAudioFormatProperty_AvailableEncodeSampleRates).
// Empty when the question could not be answered, which is what makes AAC
// unavailable rather than offered and then refused.
std::vector<int> AacEncoderRates();
// The bitrates, in kbps, the encoder will really spend at this rate. LAME's
// MPEG-2 and 2.5 layers stop at 160; AudioToolbox's AAC encoder has a range
// that narrows as the rate falls, and is asked rather than assumed.
std::vector<int> Mp3EncoderBitrates(int rateHz);
std::vector<int> AacEncoderBitrates(int rateHz);
