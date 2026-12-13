#pragma once
// What the recorder and stream harnesses both need: a tone to put in, a way
// to read a file back whatever wrote it, and a way to say what frequency came
// out. Header only, since each harness is its own executable.
#include <AudioToolbox/AudioToolbox.h>
#include <cmath>
#include <string>
#include <vector>

extern "C" {
#include <vorbis/vorbisfile.h>
#include <opusfile.h>
}

#include "platform/platform.h"

namespace audiocheck {

// Interleaved stereo, `seconds` of a sine at `hz`, continuing from `phase`
// so that a tone generated in pieces has no joins in it.
inline std::vector<float> Sine(int rate, double hz, double seconds, double amp,
                               double* phase)
{
    const size_t frames = (size_t)(rate * seconds + 0.5);
    std::vector<float> out(frames * 2);
    const double step = 2.0 * M_PI * hz / rate;
    for (size_t i = 0; i < frames; ++i)
    {
        const float v = (float)(amp * std::sin(*phase));
        out[i * 2] = out[i * 2 + 1] = v;
        *phase += step;
        if (*phase > 2.0 * M_PI) *phase -= 2.0 * M_PI;
    }
    return out;
}

// One file, decoded: the left channel, and the rate it is at.
struct Decoded
{
    bool ok = false;
    int rate = 0;
    int channels = 0;
    std::vector<float> left;
    double Seconds() const { return rate ? (double)left.size() / rate : 0.0; }
};

// WAV, FLAC, MP3 and M4A through ExtAudioFile - which is to say through what
// any other program on a Mac will read them with.
inline Decoded DecodeWithExtAudioFile(const std::wstring& path)
{
    Decoded d;
    const std::string u8 = Utf8(path);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        nullptr, (const UInt8*)u8.data(), (CFIndex)u8.size(), false);
    if (!url) return d;
    ExtAudioFileRef f = nullptr;
    OSStatus st = ExtAudioFileOpenURL(url, &f);
    CFRelease(url);
    if (st != noErr || !f) return d;

    AudioStreamBasicDescription fmt{};
    UInt32 size = sizeof(fmt);
    ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &size, &fmt);
    d.rate = (int)(fmt.mSampleRate + 0.5);
    d.channels = (int)fmt.mChannelsPerFrame;

    AudioStreamBasicDescription client{};
    client.mSampleRate = fmt.mSampleRate;
    client.mFormatID = kAudioFormatLinearPCM;
    client.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    client.mChannelsPerFrame = fmt.mChannelsPerFrame;
    client.mBitsPerChannel = 32;
    client.mBytesPerFrame = 4 * fmt.mChannelsPerFrame;
    client.mFramesPerPacket = 1;
    client.mBytesPerPacket = client.mBytesPerFrame;
    if (ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat,
                                sizeof(client), &client) != noErr)
    {
        ExtAudioFileDispose(f);
        return d;
    }

    std::vector<float> buf(4096 * d.channels);
    for (;;)
    {
        AudioBufferList abl{};
        abl.mNumberBuffers = 1;
        abl.mBuffers[0].mNumberChannels = (UInt32)d.channels;
        abl.mBuffers[0].mDataByteSize = (UInt32)(buf.size() * sizeof(float));
        abl.mBuffers[0].mData = buf.data();
        UInt32 frames = 4096;
        if (ExtAudioFileRead(f, &frames, &abl) != noErr) break;
        if (frames == 0) break;
        for (UInt32 i = 0; i < frames; ++i) d.left.push_back(buf[i * d.channels]);
    }
    ExtAudioFileDispose(f);
    d.ok = !d.left.empty();
    return d;
}

inline Decoded DecodeVorbis(const std::wstring& path)
{
    Decoded d;
    OggVorbis_File vf;
    if (ov_fopen(Utf8(path).c_str(), &vf) != 0) return d;
    vorbis_info* vi = ov_info(&vf, -1);
    d.rate = (int)vi->rate;
    d.channels = vi->channels;
    for (;;)
    {
        float** pcm = nullptr;
        int bs = 0;
        long got = ov_read_float(&vf, &pcm, 4096, &bs);
        if (got <= 0) break;
        d.left.insert(d.left.end(), pcm[0], pcm[0] + got);
    }
    ov_clear(&vf);
    d.ok = !d.left.empty();
    return d;
}

inline Decoded DecodeOpus(const std::wstring& path)
{
    Decoded d;
    int err = 0;
    OggOpusFile* of = op_open_file(Utf8(path).c_str(), &err);
    if (!of) return d;
    d.rate = 48000;
    d.channels = op_channel_count(of, -1);
    std::vector<float> buf(5760 * 2);
    for (;;)
    {
        int got = op_read_float_stereo(of, buf.data(), (int)buf.size());
        if (got <= 0) break;
        for (int i = 0; i < got; ++i) d.left.push_back(buf[i * 2]);
    }
    op_free(of);
    d.ok = !d.left.empty();
    return d;
}

// Power at one frequency, by Goertzel, normalised so a full scale sine at that
// frequency is about 0.25 whatever the length.
inline double Goertzel(const float* x, size_t n, int rate, double hz)
{
    const double w = 2.0 * M_PI * hz / rate;
    const double c = 2.0 * std::cos(w);
    double s1 = 0, s2 = 0;
    for (size_t i = 0; i < n; ++i)
    {
        const double s0 = x[i] + c * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    const double p = s1 * s1 + s2 * s2 - c * s1 * s2;
    return p / ((double)n * (double)n);
}

// The strongest frequency between 100 Hz and 8 kHz, to the nearest 10 Hz.
// A sweep rather than one bin, so a tone that has come back an octave out or
// at a resampling ratio's worth of wrong is reported as what it is.
inline double DominantHz(const float* x, size_t n, int rate)
{
    double best = 0, bestHz = 0;
    const double top = std::min(8000.0, rate / 2.0 - 100);
    for (double hz = 100; hz <= top; hz += 10)
    {
        const double p = Goertzel(x, n, rate, hz);
        if (p > best) { best = p; bestHz = hz; }
    }
    return bestHz;
}

inline double Rms(const float* x, size_t n)
{
    double s = 0;
    for (size_t i = 0; i < n; ++i) s += (double)x[i] * x[i];
    return n ? std::sqrt(s / n) : 0.0;
}

}   // namespace audiocheck
