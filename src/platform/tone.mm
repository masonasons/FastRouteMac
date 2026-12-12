// Short sine tones on the default output device: the macOS Beep().
//
// One AudioQueue per tone, built, played and disposed of. A queue rather than
// NSBeep because the tones carry meaning - 800 Hz for on, 400 Hz for off, the
// clipping monitor's 1200 - and the system alert sound is one sound, chosen by
// the user, for something else entirely. Never routed through a session: the
// recording, the stream and the far end of a call do not hear it.
#include "platform.h"
#include <AudioToolbox/AudioToolbox.h>
#include <cmath>
#include <thread>
#include <vector>

void PlayTone(int hz, int ms)
{
    if (hz <= 0 || ms <= 0) return;
    const double rate = 48000.0;
    AudioStreamBasicDescription f{};
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    f.mChannelsPerFrame = 1;
    f.mBitsPerChannel = 32;
    f.mBytesPerFrame = 4;
    f.mFramesPerPacket = 1;
    f.mBytesPerPacket = 4;

    AudioQueueRef q = nullptr;
    // No callback work: the one buffer is enqueued before starting, and the
    // queue is stopped synchronously after the tone's length has passed.
    OSStatus st = AudioQueueNewOutput(&f, [](void*, AudioQueueRef, AudioQueueBufferRef) {},
                                      nullptr, nullptr, nullptr, 0, &q);
    if (st != noErr || !q) return;

    const int frames = (int)(rate * ms / 1000.0);
    AudioQueueBufferRef buf = nullptr;
    if (AudioQueueAllocateBuffer(q, (UInt32)(frames * 4), &buf) != noErr)
    {
        AudioQueueDispose(q, true);
        return;
    }
    float* s = (float*)buf->mAudioData;
    // A few milliseconds of fade at each end, or the tone clicks on and off -
    // Beep() was a square-edged sine and clicked, which nobody needs copied.
    const int ramp = (int)(rate * 0.004);
    for (int i = 0; i < frames; ++i)
    {
        double g = 0.3;
        if (i < ramp) g *= (double)i / ramp;
        if (frames - i < ramp) g *= (double)(frames - i) / ramp;
        s[i] = (float)(g * std::sin(2.0 * M_PI * hz * i / rate));
    }
    buf->mAudioDataByteSize = (UInt32)(frames * 4);
    AudioQueueEnqueueBuffer(q, buf, 0, nullptr);
    if (AudioQueueStart(q, nullptr) == noErr)
    {
        // Played out, plus a little for the device's own latency.
        std::this_thread::sleep_for(std::chrono::milliseconds(ms + 60));
    }
    AudioQueueStop(q, true);
    AudioQueueDispose(q, true);
}

void PlayToneAsync(int hz, int ms)
{
    std::thread([hz, ms] { PlayTone(hz, ms); }).detach();
}
