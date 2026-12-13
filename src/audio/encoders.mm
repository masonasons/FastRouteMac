#include "audio.h"
#include "recbase.h"
#include "util.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>

#include <FLAC/format.h>
#include <FLAC/stream_encoder.h>
#include <lame.h>

#include <algorithm>
#include <map>
#include <mutex>
#include <stdio.h>
#include <vector>

// ---------------------------------------------------------------------------
// FLAC, MP3 and AAC
//
// On Windows all three went through Media Foundation's sink writer, which
// meant whatever encoders that release of Windows happened to ship. Here each
// has the library that suits it best:
//
//  * FLAC is libFLAC, which is already in the build for the net blocks and
//    writes a file directly - STREAMINFO patched on close, as it should be.
//  * MP3 is LAME. macOS decodes MP3 but has never shipped an encoder.
//  * AAC is AudioToolbox's own encoder, through ExtAudioFile, which also
//    writes the M4A container around it.
//
// Ogg Vorbis and Opus stay in oggout.cpp, where they were. Every encoder here
// runs on the recorder's writer thread (RecorderBase), never the audio thread.
// ---------------------------------------------------------------------------

namespace {

// The list of rates a recorder offers, put into words for an error message.
static std::wstring RateList(const std::vector<int>& rates)
{
    std::wstring out;
    for (int r : rates) out += (out.empty() ? L"" : L", ") + FormatW(L"%d", r);
    return out.empty() ? std::wstring(L"none at all") : out;
}

// ---------------------------------------------------------------------------
// FLAC
// ---------------------------------------------------------------------------
class FlacRecorder : public RecorderBase
{
public:
    ~FlacRecorder() override { Stop(); Close(); }

    bool Start(const std::wstring& path, const RecordFormat& f,
               std::wstring* err) override
    {
        m_path = path;
        SetFormat(f.inRate, f.rateHz, f.bits == 24 ? 24 : 16);

        if (!FLAC__format_sample_rate_is_subset((unsigned)m_rate))
        {
            if (err) *err = FormatW(
                L"FLAC cannot be written at %d Hz here. Set this block's sample "
                L"rate to one of these: %s.", m_rate,
                RateList(FlacEncoderRates()).c_str());
            return false;
        }

        m_enc = FLAC__stream_encoder_new();
        if (!m_enc)
        {
            if (err) *err = L"The FLAC encoder could not be created.";
            return false;
        }
        FLAC__stream_encoder_set_channels(m_enc, kChannels);
        FLAC__stream_encoder_set_bits_per_sample(m_enc, (unsigned)m_bits);
        FLAC__stream_encoder_set_sample_rate(m_enc, (unsigned)m_rate);
        // Five is libFLAC's own default and the flac tool's: nearly all of the
        // compression for a fraction of the time the higher levels take.
        FLAC__stream_encoder_set_compression_level(m_enc, 5);

        // libFLAC opens the file itself and, because it can seek, rewrites
        // STREAMINFO with the length and MD5 when it is finished.
        const FLAC__StreamEncoderInitStatus st = FLAC__stream_encoder_init_file(
            m_enc, Utf8(path).c_str(), nullptr, nullptr);
        if (st != FLAC__STREAM_ENCODER_INIT_STATUS_OK)
        {
            if (err)
            {
                const bool io = (st == FLAC__STREAM_ENCODER_INIT_STATUS_ENCODER_ERROR &&
                                 FLAC__stream_encoder_get_state(m_enc) ==
                                     FLAC__STREAM_ENCODER_IO_ERROR);
                *err = io ? L"Could not create " + path
                          : FormatW(L"The FLAC encoder would not start (%hs).",
                                    FLAC__StreamEncoderInitStatusString[st]);
            }
            FLAC__stream_encoder_delete(m_enc);
            m_enc = nullptr;
            return false;
        }

        RunWriter();
        return true;
    }

protected:
    void Encode(const float* buf, size_t frames) override
    {
        if (!m_enc || frames == 0) return;
        const float scale = (m_bits == 24) ? 8388607.0f : 32767.0f;
        m_pcm.resize(frames * kChannels);
        for (size_t i = 0; i < frames * kChannels; ++i)
            m_pcm[i] = (FLAC__int32)lrintf(Clamp1(buf[i]) * scale);
        if (!FLAC__stream_encoder_process_interleaved(m_enc, m_pcm.data(),
                                                      (unsigned)frames) && !m_failed)
        {
            // Said once: a full disk fails every block after the first, and
            // the log is for reading.
            m_failed = true;
            LogError(FormatW(L"The FLAC recording %s could not be written (%hs).",
                             m_path.c_str(),
                             FLAC__stream_encoder_get_resolved_state_string(m_enc)));
        }
    }

    void Close() override
    {
        if (!m_enc) return;
        FLAC__stream_encoder_finish(m_enc);
        FLAC__stream_encoder_delete(m_enc);
        m_enc = nullptr;
    }

private:
    FLAC__StreamEncoder* m_enc = nullptr;
    std::vector<FLAC__int32> m_pcm;
    bool m_failed = false;
};

// ---------------------------------------------------------------------------
// MP3, by LAME
// ---------------------------------------------------------------------------

// Sets LAME up for a rate and bitrate and reports what it settled on, which is
// how the lists below are asked of LAME rather than written from memory. LAME
// does not refuse a bitrate its MPEG layer cannot carry - it takes the nearest
// one - so "accepts" means "keeps the number it was given".
static bool LameSettles(int rate, int kbps, int* gotRate, int* gotKbps)
{
    lame_global_flags* gf = lame_init();
    if (!gf) return false;
    lame_set_num_channels(gf, kChannels);
    lame_set_in_samplerate(gf, rate);
    lame_set_out_samplerate(gf, rate);
    lame_set_brate(gf, kbps);
    lame_set_VBR(gf, vbr_off);
    lame_set_write_id3tag_automatic(gf, 0);
    const bool ok = lame_init_params(gf) >= 0;
    if (ok)
    {
        if (gotRate) *gotRate = lame_get_out_samplerate(gf);
        if (gotKbps) *gotKbps = lame_get_brate(gf);
    }
    lame_close(gf);
    return ok;
}

class Mp3Recorder : public RecorderBase
{
public:
    ~Mp3Recorder() override { Stop(); Close(); }

    bool Start(const std::wstring& path, const RecordFormat& f,
               std::wstring* err) override
    {
        m_path = path;
        // MP3 spends a bitrate rather than a sample width; the bits setting
        // means nothing to it.
        SetFormat(f.inRate, f.rateHz, 16);

        const std::vector<int> rates = Mp3EncoderRates();
        if (std::find(rates.begin(), rates.end(), m_rate) == rates.end())
        {
            if (err) *err = FormatW(
                L"The MP3 encoder cannot write %d Hz. Set this block's sample "
                L"rate to one of these: %s.", m_rate, RateList(rates).c_str());
            return false;
        }

        m_gf = lame_init();
        if (!m_gf)
        {
            if (err) *err = L"The MP3 encoder could not be created.";
            return false;
        }
        lame_set_num_channels(m_gf, kChannels);
        lame_set_in_samplerate(m_gf, m_rate);
        lame_set_out_samplerate(m_gf, m_rate);
        lame_set_mode(m_gf, JOINT_STEREO);
        lame_set_VBR(m_gf, vbr_off);
        lame_set_brate(m_gf, f.kbps);
        // 2 is LAME's "high quality" and what -h asks for: a real step up from
        // the default for a cost the writer thread can easily carry.
        lame_set_quality(m_gf, 2);
        // No ID3 tag, so the LAME tag frame written on close goes at offset
        // zero - the first frame of the file, where a decoder looks for it.
        lame_set_write_id3tag_automatic(m_gf, 0);
        lame_set_bWriteVbrTag(m_gf, 1);
        if (lame_init_params(m_gf) < 0)
        {
            if (err) *err = FormatW(L"The MP3 encoder would not take %d kbps at %d Hz "
                                    L"stereo.", f.kbps, m_rate);
            lame_close(m_gf);
            m_gf = nullptr;
            return false;
        }

        m_f = WFopen(path, "wb");
        if (!m_f)
        {
            if (err) *err = L"Could not create " + path;
            lame_close(m_gf);
            m_gf = nullptr;
            return false;
        }

        RunWriter();
        return true;
    }

protected:
    void Encode(const float* buf, size_t frames) override
    {
        if (!m_gf || !m_f || frames == 0) return;
        // LAME's own figure for the worst case: a quarter again, plus a frame.
        m_out.resize(frames * 5 / 4 + 7200);
        // LAME's float entry point expects full scale at 1.0 but does not
        // clamp; a sample past it would wrap inside the quantiser.
        m_in.resize(frames * kChannels);
        for (size_t i = 0; i < frames * kChannels; ++i) m_in[i] = Clamp1(buf[i]);
        const int n = lame_encode_buffer_interleaved_ieee_float(
            m_gf, m_in.data(), (int)frames, m_out.data(), (int)m_out.size());
        if (n > 0) fwrite(m_out.data(), 1, (size_t)n, m_f);
    }

    void Close() override
    {
        if (m_gf && m_f)
        {
            m_out.resize(7200);
            const int n = lame_encode_flush(m_gf, m_out.data(), (int)m_out.size());
            if (n > 0) fwrite(m_out.data(), 1, (size_t)n, m_f);

            // The LAME tag: the length, and the encoder delay and padding, so a
            // player can trim the silence LAME adds at both ends and the file
            // comes back exactly as long as what went in. It replaces the
            // placeholder frame written at the start.
            unsigned char tag[2880];
            const size_t len = lame_get_lametag_frame(m_gf, tag, sizeof(tag));
            if (len > 0 && len <= sizeof(tag) && fseek(m_f, 0, SEEK_SET) == 0)
                fwrite(tag, 1, len, m_f);
        }
        if (m_f) { fclose(m_f); m_f = nullptr; }
        if (m_gf) { lame_close(m_gf); m_gf = nullptr; }
    }

private:
    lame_global_flags* m_gf = nullptr;
    FILE* m_f = nullptr;
    std::vector<float> m_in;
    std::vector<unsigned char> m_out;
};

// ---------------------------------------------------------------------------
// AAC, by AudioToolbox
// ---------------------------------------------------------------------------

static AudioStreamBasicDescription FloatStereo(int rate)
{
    AudioStreamBasicDescription d{};
    d.mSampleRate = rate;
    d.mFormatID = kAudioFormatLinearPCM;
    d.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    d.mChannelsPerFrame = kChannels;
    d.mBitsPerChannel = 32;
    d.mBytesPerFrame = sizeof(float) * kChannels;
    d.mFramesPerPacket = 1;
    d.mBytesPerPacket = d.mBytesPerFrame;
    return d;
}

static AudioStreamBasicDescription AacStereo(int rate)
{
    // Everything else is the encoder's to fill in: it knows its own packet
    // size, and a compressed format has no bytes per frame.
    AudioStreamBasicDescription d{};
    d.mSampleRate = rate;
    d.mFormatID = kAudioFormatMPEG4AAC;
    d.mChannelsPerFrame = kChannels;
    return d;
}

// The bitrates the encoder will spend at one rate, in bits per second, as
// AudioToolbox reports them for a converter set up at that rate. Asked once a
// rate and remembered.
static std::vector<AudioValueRange> AacApplicableBitrates(int rate)
{
    static std::mutex lock;
    static std::map<int, std::vector<AudioValueRange>> cache;
    std::lock_guard<std::mutex> g(lock);
    auto it = cache.find(rate);
    if (it != cache.end()) return it->second;

    std::vector<AudioValueRange> out;
    AudioStreamBasicDescription in = FloatStereo(rate), aac = AacStereo(rate);
    UInt32 size = sizeof(aac);
    AudioConverterRef conv = nullptr;
    if (AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nullptr, &size, &aac) == noErr &&
        AudioConverterNew(&in, &aac, &conv) == noErr && conv)
    {
        UInt32 bytes = 0;
        if (AudioConverterGetPropertyInfo(conv, kAudioConverterApplicableEncodeBitRates,
                                          &bytes, nullptr) == noErr && bytes > 0)
        {
            out.resize(bytes / sizeof(AudioValueRange));
            if (AudioConverterGetProperty(conv, kAudioConverterApplicableEncodeBitRates,
                                          &bytes, out.data()) != noErr)
                out.clear();
            else
                out.resize(bytes / sizeof(AudioValueRange));
        }
        AudioConverterDispose(conv);
    }
    cache[rate] = out;
    return out;
}

static bool InRanges(const std::vector<AudioValueRange>& ranges, double v)
{
    for (const AudioValueRange& r : ranges)
        if (v >= r.mMinimum - 0.5 && v <= r.mMaximum + 0.5) return true;
    return false;
}

class AacRecorder : public RecorderBase
{
public:
    ~AacRecorder() override { Stop(); Close(); }

    bool Start(const std::wstring& path, const RecordFormat& f,
               std::wstring* err) override
    {
        m_path = path;
        SetFormat(f.inRate, f.rateHz, 16);

        const std::vector<int> rates = AacEncoderRates();
        if (std::find(rates.begin(), rates.end(), m_rate) == rates.end())
        {
            if (err) *err = FormatW(
                L"macOS has no AAC encoder that accepts %d Hz stereo. Set this "
                L"block's sample rate to one of these: %s.", m_rate,
                RateList(rates).c_str());
            return false;
        }

        AudioStreamBasicDescription aac = AacStereo(m_rate);
        UInt32 size = sizeof(aac);
        AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nullptr, &size, &aac);

        const std::string u8 = Utf8(path);
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(
            nullptr, (const UInt8*)u8.data(), (CFIndex)u8.size(), false);
        if (!url)
        {
            if (err) *err = L"Could not create " + path;
            return false;
        }
        OSStatus st = ExtAudioFileCreateWithURL(url, kAudioFileM4AType, &aac, nullptr,
                                                kAudioFileFlags_EraseFile, &m_file);
        CFRelease(url);
        if (st != noErr || !m_file)
        {
            m_file = nullptr;
            if (err) *err = L"Could not create " + path + L" (" + OSStatusText(st) + L").";
            return false;
        }

        // The bus goes in as it is - float stereo - and ExtAudioFile's own
        // converter does the rest on this thread.
        AudioStreamBasicDescription client = FloatStereo(m_rate);
        st = ExtAudioFileSetProperty(m_file, kExtAudioFileProperty_ClientDataFormat,
                                     sizeof(client), &client);
        if (st != noErr)
        {
            if (err) *err = L"The AAC encoder rejected float input (" + OSStatusText(st) + L").";
            Close();
            return false;
        }

        // The bitrate is set on the converter ExtAudioFile made, and the nearest
        // the encoder offers is taken, as Media Foundation's nearest type was.
        AudioConverterRef conv = nullptr;
        size = sizeof(conv);
        if (ExtAudioFileGetProperty(m_file, kExtAudioFileProperty_AudioConverter,
                                    &size, &conv) == noErr && conv)
        {
            UInt32 bps = (UInt32)NearestBitrate(m_rate, f.kbps) * 1000;
            if (AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate,
                                          sizeof(bps), &bps) == noErr)
            {
                // A null config tells ExtAudioFile to pick the change up.
                CFArrayRef none = nullptr;
                ExtAudioFileSetProperty(m_file, kExtAudioFileProperty_ConverterConfig,
                                        sizeof(none), &none);
            }
        }

        RunWriter();
        return true;
    }

protected:
    void Encode(const float* buf, size_t frames) override
    {
        if (!m_file || frames == 0) return;
        m_in.resize(frames * kChannels);
        for (size_t i = 0; i < frames * kChannels; ++i) m_in[i] = Clamp1(buf[i]);

        AudioBufferList abl{};
        abl.mNumberBuffers = 1;
        abl.mBuffers[0].mNumberChannels = kChannels;
        abl.mBuffers[0].mDataByteSize = (UInt32)(m_in.size() * sizeof(float));
        abl.mBuffers[0].mData = m_in.data();
        const OSStatus st = ExtAudioFileWrite(m_file, (UInt32)frames, &abl);
        if (st != noErr && !m_failed)
        {
            m_failed = true;
            LogError(FormatW(L"The AAC recording %s could not be written (%s).",
                             m_path.c_str(), OSStatusText(st).c_str()));
        }
    }

    void Close() override
    {
        if (!m_file) return;
        // Disposing is what flushes the encoder and writes the moov atom.
        ExtAudioFileDispose(m_file);
        m_file = nullptr;
    }

private:
    static int NearestBitrate(int rate, int kbps)
    {
        const std::vector<int> offered = AacEncoderBitrates(rate);
        if (offered.empty()) return kbps;
        int best = offered.front();
        for (int k : offered)
            if (std::abs(k - kbps) < std::abs(best - kbps)) best = k;
        return best;
    }

    ExtAudioFileRef m_file = nullptr;
    std::vector<float> m_in;
    bool m_failed = false;
};

}   // namespace

std::unique_ptr<Recorder> MakeFlacRecorder() { return std::unique_ptr<Recorder>(new FlacRecorder()); }
std::unique_ptr<Recorder> MakeMp3Recorder()  { return std::unique_ptr<Recorder>(new Mp3Recorder()); }
std::unique_ptr<Recorder> MakeAacRecorder()  { return std::unique_ptr<Recorder>(new AacRecorder()); }

// ---------------------------------------------------------------------------
// What each encoder takes
// ---------------------------------------------------------------------------

// libFLAC stores any rate up to 655350 Hz, but only rates in its "subset" can
// be described by a frame header on its own, which is what a player that
// starts mid-file needs. Every rate offered anywhere in FastRoute qualifies;
// asking is still cheaper than being wrong about it.
std::vector<int> FlacEncoderRates()
{
    std::vector<int> out;
    for (int i = 0; i < kRecCandidateRateCount; ++i)
        if (FLAC__format_sample_rate_is_subset((unsigned)kRecCandidateRates[i]))
            out.push_back(kRecCandidateRates[i]);
    return out;
}

// MPEG-1, 2 and 2.5 between them cover 8000 to 48000; LAME is asked which.
std::vector<int> Mp3EncoderRates()
{
    static std::vector<int> out;
    static std::once_flag once;
    std::call_once(once, [] {
        for (int i = 0; i < kRecCandidateRateCount; ++i)
        {
            const int r = kRecCandidateRates[i];
            int got = 0;
            if (LameSettles(r, 128, &got, nullptr) && got == r) out.push_back(r);
        }
    });
    return out;
}

std::vector<int> Mp3EncoderBitrates(int rateHz)
{
    static std::mutex lock;
    static std::map<int, std::vector<int>> cache;
    std::lock_guard<std::mutex> g(lock);
    auto it = cache.find(rateHz);
    if (it != cache.end()) return it->second;

    std::vector<int> out;
    for (int k = 0; k < kRecBitrateCount; ++k)
    {
        int got = 0;
        if (LameSettles(rateHz, kRecBitrates[k], nullptr, &got) && got == kRecBitrates[k])
            out.push_back(kRecBitrates[k]);
    }
    // A rate LAME has no layer for at all leaves nothing; the rate list does
    // not offer such a rate, so the whole list is the safer thing to show.
    if (out.empty()) out.assign(kRecBitrates, kRecBitrates + kRecBitrateCount);
    cache[rateHz] = out;
    return out;
}

// Asked of AudioToolbox once, as the Windows build asked Media Foundation.
std::vector<int> AacEncoderRates()
{
    static std::vector<int> out;
    static std::once_flag once;
    std::call_once(once, [] {
        UInt32 id = kAudioFormatMPEG4AAC;
        UInt32 size = 0;
        if (AudioFormatGetPropertyInfo(kAudioFormatProperty_AvailableEncodeSampleRates,
                                       sizeof(id), &id, &size) != noErr || size == 0)
            return;
        std::vector<AudioValueRange> ranges(size / sizeof(AudioValueRange));
        if (AudioFormatGetProperty(kAudioFormatProperty_AvailableEncodeSampleRates,
                                   sizeof(id), &id, &size, ranges.data()) != noErr)
            return;
        ranges.resize(size / sizeof(AudioValueRange));
        for (int i = 0; i < kRecCandidateRateCount; ++i)
            if (InRanges(ranges, kRecCandidateRates[i]))
                out.push_back(kRecCandidateRates[i]);
    });
    return out;
}

// The bitrates offered that the encoder will really spend at this rate. When
// none of the usual ones fit - AAC at 8 kHz tops out far below 96 kbps - the
// encoder's own figures are offered instead, so the list is never empty for a
// rate the encoder takes at all.
std::vector<int> AacEncoderBitrates(int rateHz)
{
    const std::vector<AudioValueRange> ranges = AacApplicableBitrates(rateHz);
    std::vector<int> out;
    if (ranges.empty()) return out;
    for (int k = 0; k < kRecBitrateCount; ++k)
        if (InRanges(ranges, kRecBitrates[k] * 1000.0)) out.push_back(kRecBitrates[k]);
    if (out.empty())
    {
        for (const AudioValueRange& r : ranges)
        {
            const int k = (int)(r.mMaximum / 1000.0 + 0.5);
            if (k > 0 && std::find(out.begin(), out.end(), k) == out.end())
                out.push_back(k);
        }
        std::sort(out.begin(), out.end());
    }
    return out;
}
