#include "plugins.h"
#include "../util.h"

#import <Cocoa/Cocoa.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioToolbox/AUCocoaUIView.h>
#import <CoreAudioKit/CoreAudioKit.h>
#include <pthread.h>
#include <unistd.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <map>
#include <memory>

// ---------------------------------------------------------------------------
// Audio Unit hosting
//
// The macOS addition to the plugin formats. Audio Units are the platform's
// own: every Mac has a couple of dozen of Apple's, and most commercial
// plugins install one beside their VST3. It is also the format a Mac user is
// most likely to already own a plugin in.
//
// An Audio Unit is not a file the host loads but a component the system
// registers, found by a description - type, subtype, manufacturer, four
// characters each - so there are no folders to scan: the registry is read,
// which loads nothing. That description is the block's uid, and "au:" plus
// the uid stands in for the path the other formats have and the document
// expects.
//
// Both generations are handled. A version 2 unit is a component in a bundle,
// opened in process with AudioComponentInstanceNew. A version 3 unit is an app
// extension, usually running in a process of its own; it is opened with
// AudioComponentInstantiate, which hands back the same C interface by way of
// the system's bridge, so everything after opening is shared. Its editor is a
// view controller, asked for through kAudioUnitProperty_RequestViewController.
//
// Audio goes in through a render callback: the unit pulls its input when it
// is rendered, and the callback hands it the block's buffer.
// ---------------------------------------------------------------------------

namespace {

const wchar_t* kAuPrefix = L"au:";

// How long a version 3 unit gets to appear, or to hand over its editor. Both
// are out-of-process launches that normally take a fraction of a second; a
// unit that has not answered in this time is not going to.
const double kInstantiateTimeout = 10.0;
const double kViewTimeout = 5.0;

std::wstring FourCC(OSType v)
{
    std::wstring s;
    for (int shift = 24; shift >= 0; shift -= 8)
        s += (wchar_t)((v >> shift) & 0xFF);
    return s;
}

bool ParseFourCC(const std::wstring& s, size_t at, OSType* out)
{
    if (s.size() < at + 4) return false;
    OSType v = 0;
    for (size_t i = 0; i < 4; ++i)
    {
        const wchar_t c = s[at + i];
        if ((unsigned)c > 0xFF) return false;
        v = (v << 8) | (OSType)c;
    }
    *out = v;
    return true;
}

// "aufx dely appl": the three codes at fixed places, so a code with a space
// in it (they exist) still reads back exactly.
std::wstring UidOf(const AudioComponentDescription& d)
{
    return FourCC(d.componentType) + L" " + FourCC(d.componentSubType) + L" " +
           FourCC(d.componentManufacturer);
}

bool DescFromUid(const std::wstring& uid, AudioComponentDescription* d)
{
    if (uid.size() != 14 || uid[4] != L' ' || uid[9] != L' ') return false;
    *d = AudioComponentDescription{};
    return ParseFourCC(uid, 0, &d->componentType) &&
           ParseFourCC(uid, 5, &d->componentSubType) &&
           ParseFourCC(uid, 10, &d->componentManufacturer);
}

std::wstring FromCF(CFStringRef s)
{
    if (!s) return std::wstring();
    NSString* ns = (__bridge NSString*)s;
    const char* u8 = ns.UTF8String;
    return u8 ? Wide(u8) : std::wstring();
}

// Waits for `done`, for at most `seconds`. On the main thread the run loop is
// turned meanwhile, because what is being waited for - an extension launching,
// a view controller being made - is very often delivered there.
template <class Done>
bool WaitFor(Done done, double seconds)
{
    const unsigned long long until = GetTickCount64() + (unsigned long long)(seconds * 1000.0);
    const bool main = pthread_main_np() != 0;
    while (!done())
    {
        if (GetTickCount64() >= until) return false;
        if (main) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        else      usleep(2000);
    }
    return true;
}

std::wstring StatusText(OSStatus st)
{
    // Most Audio Unit errors are four printable characters; the rest are
    // small negative numbers that only the headers can explain.
    const OSType v = (OSType)st;
    bool printable = true;
    for (int shift = 24; shift >= 0; shift -= 8)
    {
        const int c = (int)((v >> shift) & 0xFF);
        if (c < 32 || c > 126) printable = false;
    }
    if (printable) return FormatW(L"(error '%s')", FourCC(v).c_str());
    return FormatW(L"(error %d)", (int)st);
}

// ---------------------------------------------------------------------------

class AuInstance : public PluginInstance
{
public:
    ~AuInstance() override { Stop(); }

    bool Open(const PluginDesc& desc, std::wstring* err)
    {
        m_desc = desc;
        const std::wstring who = desc.name.empty() ? desc.uid : desc.name;

        AudioComponentDescription want{};
        if (!DescFromUid(desc.uid, &want))
        {
            if (err) *err = FormatW(L"%s has no usable Audio Unit identifier.", who.c_str());
            return false;
        }
        AudioComponent comp = AudioComponentFindNext(nullptr, &want);
        if (!comp)
        {
            if (err) *err = FormatW(L"The Audio Unit %s is not installed any more. "
                                    L"Scan for plugins again.", who.c_str());
            return false;
        }
        AudioComponentDescription full{};
        AudioComponentGetDescription(comp, &full);
        m_v3 = (full.componentFlags & kAudioComponentFlag_IsV3AudioUnit) != 0;

        OSStatus st = noErr;
        if (!m_v3)
        {
            st = AudioComponentInstanceNew(comp, &m_au);
        }
        else
        {
            // Asynchronous by nature, waited for here with a limit. The state
            // is shared with the completion handler, which may yet arrive after
            // the wait has given up: it then disposes of what it was given.
            struct Pending
            {
                std::atomic<bool> done{ false };
                std::atomic<bool> abandoned{ false };
                AudioComponentInstance inst = nullptr;
                OSStatus status = noErr;
            };
            auto pending = std::make_shared<Pending>();
            AudioComponentInstantiate(comp, kAudioComponentInstantiation_LoadOutOfProcess,
                ^(AudioComponentInstance inst, OSStatus s) {
                    if (pending->abandoned.load())
                    {
                        if (inst) AudioComponentInstanceDispose(inst);
                        return;
                    }
                    pending->inst = inst;
                    pending->status = s;
                    pending->done.store(true);
                });
            if (!WaitFor([&]() { return pending->done.load(); }, kInstantiateTimeout))
            {
                pending->abandoned.store(true);
                // It may have landed between the last look and now.
                if (pending->done.load() && pending->inst)
                    AudioComponentInstanceDispose(pending->inst);
                if (err) *err = FormatW(L"%s did not start within %d seconds.",
                                        who.c_str(), (int)kInstantiateTimeout);
                return false;
            }
            m_au = pending->inst;
            st = pending->status;
        }
        if (st != noErr || !m_au)
        {
            m_au = nullptr;
            if (err) *err = FormatW(L"%s could not be opened. %s", who.c_str(),
                                    StatusText(st).c_str());
            return false;
        }

        ReadParams();
        return true;
    }

    bool Start(int rate, int maxBlock, std::wstring* err) override
    {
        if (!m_au) { if (err) *err = L"This plugin is not loaded."; return false; }
        if (m_initialised) return true;

        m_rate = rate;
        m_maxBlock = maxBlock;

        UInt32 inputs = 1, size = sizeof(inputs);
        if (AudioUnitGetProperty(m_au, kAudioUnitProperty_ElementCount, kAudioUnitScope_Input,
                                 0, &inputs, &size) != noErr)
            inputs = 1;
        m_hasInput = inputs > 0;

        // Stereo, 32 bit float, one buffer per channel: the canonical Audio
        // Unit format, which every effect is required to accept. A unit that
        // will only run in mono is fed the mid of the bus and its output put
        // on both sides.
        m_outChannels = SetFormat(kAudioUnitScope_Output);
        if (m_outChannels == 0)
        {
            if (err) *err = FormatW(L"%s would not run at %d Hz.", m_desc.name.c_str(), rate);
            return false;
        }
        if (m_hasInput)
        {
            m_inChannels = SetFormat(kAudioUnitScope_Input);
            if (m_inChannels == 0)
            {
                if (err) *err = FormatW(L"%s would not take audio in at %d Hz.",
                                        m_desc.name.c_str(), rate);
                return false;
            }
        }

        UInt32 maxFrames = (UInt32)maxBlock;
        AudioUnitSetProperty(m_au, kAudioUnitProperty_MaximumFramesPerSlice,
                             kAudioUnitScope_Global, 0, &maxFrames, sizeof(maxFrames));

        if (m_hasInput)
        {
            AURenderCallbackStruct cb{ RenderInput, this };
            const OSStatus st = AudioUnitSetProperty(m_au, kAudioUnitProperty_SetRenderCallback,
                                                     kAudioUnitScope_Input, 0, &cb, sizeof(cb));
            if (st != noErr)
            {
                if (err) *err = FormatW(L"%s would not take audio in. %s",
                                        m_desc.name.c_str(), StatusText(st).c_str());
                return false;
            }
        }

        m_inL.assign((size_t)maxBlock, 0.0f);
        m_inR.assign((size_t)maxBlock, 0.0f);
        m_outL.assign((size_t)maxBlock, 0.0f);
        m_outR.assign((size_t)maxBlock, 0.0f);

        const OSStatus st = AudioUnitInitialize(m_au);
        if (st != noErr)
        {
            if (err) *err = FormatW(L"%s would not start. %s", m_desc.name.c_str(),
                                    StatusText(st).c_str());
            return false;
        }
        m_initialised = true;

        Float64 latency = 0.0;
        size = sizeof(latency);
        if (AudioUnitGetProperty(m_au, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0,
                                 &latency, &size) == noErr && latency > 0.0)
            m_latencyFrames = (int)std::lround(latency * rate);

        m_sampleTime = 0.0;
        m_processing = true;
        return true;
    }

    void Stop() override
    {
        CloseEditor();
        m_processing = false;
        if (!m_au) return;
        if (m_initialised) { AudioUnitUninitialize(m_au); m_initialised = false; }
        AudioComponentInstanceDispose(m_au);
        m_au = nullptr;
    }

    void Process(float* buf, size_t frames) override
    {
        if (!m_processing || m_outL.empty()) return;

        size_t done = 0;
        while (done < frames)
        {
            const size_t n = (std::min)(frames - done, (size_t)m_maxBlock);
            for (size_t i = 0; i < n; ++i)
            {
                const float l = buf[(done + i) * 2 + 0];
                const float r = buf[(done + i) * 2 + 1];
                if (m_inChannels == 1) m_inL[i] = 0.5f * (l + r);
                else { m_inL[i] = l; m_inR[i] = r; }
            }

            m_abl.list.mNumberBuffers = (UInt32)m_outChannels;
            m_abl.list.mBuffers[0].mNumberChannels = 1;
            m_abl.list.mBuffers[0].mDataByteSize = (UInt32)(n * sizeof(float));
            m_abl.list.mBuffers[0].mData = m_outL.data();
            m_abl.second.mNumberChannels = 1;
            m_abl.second.mDataByteSize = (UInt32)(n * sizeof(float));
            m_abl.second.mData = m_outR.data();

            AudioTimeStamp ts{};
            ts.mSampleTime = m_sampleTime;
            ts.mFlags = kAudioTimeStampSampleTimeValid;
            AudioUnitRenderActionFlags flags = 0;

            const OSStatus st = AudioUnitRender(m_au, &flags, &ts, 0, (UInt32)n, &m_abl.list);
            if (st == noErr)
            {
                // A unit may hand back buffers of its own rather than fill
                // ours, which the list then points at.
                const float* l = (const float*)m_abl.list.mBuffers[0].mData;
                const float* r = m_outChannels == 2 ? (const float*)m_abl.second.mData : l;
                if (l && r)
                    for (size_t i = 0; i < n; ++i)
                    {
                        buf[(done + i) * 2 + 0] = l[i];
                        buf[(done + i) * 2 + 1] = r[i];
                    }
            }
            // On an error the audio is left as it was, as the other hosts do.
            done += n;
            m_sampleTime += (Float64)n;
        }
    }

    int LatencyFrames() const override { return m_latencyFrames; }

    const std::vector<PlugParam>& Params() const override { return m_paramList; }

    double GetParam(unsigned long long id) const override
    {
        if (!m_au) return 0.0;
        AudioUnitParameterValue v = 0.0f;
        if (AudioUnitGetParameter(m_au, (AudioUnitParameterID)id, kAudioUnitScope_Global, 0, &v) != noErr)
            return 0.0;
        return (double)v;
    }

    void SetParam(unsigned long long id, double value) override
    {
        // Audio Unit parameters are made to be set while the unit renders -
        // it is how every host's automation reaches them - so there is no
        // queue here, unlike CLAP and VST3.
        if (!m_au) return;
        auto it = m_ranges.find(id);
        if (it != m_ranges.end())
        {
            if (value < it->second.first) value = it->second.first;
            if (value > it->second.second) value = it->second.second;
        }
        // AUParameterSet rather than AudioUnitSetParameter: the same set,
        // plus the notification that an open editor listens for, so the
        // plugin's own window moves when the dialog's slider does.
        AudioUnitParameter param{ m_au, (AudioUnitParameterID)id, kAudioUnitScope_Global, 0 };
        AUParameterSet(nullptr, nullptr, &param, (AudioUnitParameterValue)value, 0);
    }

    std::wstring ParamText(unsigned long long id, double value) const override
    {
        if (!m_au) return FormatW(L"%.3f", value);

        // The unit's own words, when it has any.
        AudioUnitParameterValue v = (AudioUnitParameterValue)value;
        AudioUnitParameterStringFromValue sv{};
        sv.inParamID = (AudioUnitParameterID)id;
        sv.inValue = &v;
        sv.outString = nullptr;
        UInt32 size = sizeof(sv);
        if (AudioUnitGetProperty(m_au, kAudioUnitProperty_ParameterStringFromValue,
                                 kAudioUnitScope_Global, 0, &sv, &size) == noErr && sv.outString)
        {
            std::wstring out = FromCF(sv.outString);
            CFRelease(sv.outString);
            if (!out.empty()) return out + UnitSuffix(id);
        }

        auto it = m_info.find(id);
        if (it == m_info.end()) return FormatW(L"%.3f", value);
        const Info& info = it->second;

        // A choice names its values in a list, by index.
        if (info.unit == kAudioUnitParameterUnit_Indexed)
        {
            CFArrayRef names = nullptr;
            size = sizeof(names);
            if (AudioUnitGetProperty(m_au, kAudioUnitProperty_ParameterValueStrings,
                                     kAudioUnitScope_Global, (AudioUnitElement)id,
                                     &names, &size) == noErr && names)
            {
                const long at = std::lround(value - info.minValue);
                std::wstring out;
                if (at >= 0 && at < CFArrayGetCount(names))
                    out = FromCF((CFStringRef)CFArrayGetValueAtIndex(names, at));
                CFRelease(names);
                if (!out.empty()) return out;
            }
            return FormatW(L"%ld", std::lround(value));
        }

        // Otherwise the number, in the unit the parameter says it is in.
        switch (info.unit)
        {
        case kAudioUnitParameterUnit_Boolean:
            return value >= 0.5 ? L"on" : L"off";
        case kAudioUnitParameterUnit_Percent:
        case kAudioUnitParameterUnit_EqualPowerCrossfade:
            return FormatW(L"%.0f%%", value);
        case kAudioUnitParameterUnit_Decibels:
            return FormatW(L"%.1f dB", value);
        case kAudioUnitParameterUnit_Hertz:
            return std::fabs(value) >= 1000.0 ? FormatW(L"%.2f kHz", value / 1000.0)
                                              : FormatW(L"%.0f Hz", value);
        case kAudioUnitParameterUnit_Milliseconds:
            return FormatW(L"%.1f ms", value);
        case kAudioUnitParameterUnit_Seconds:
            return FormatW(L"%.2f s", value);
        case kAudioUnitParameterUnit_Cents:
            return FormatW(L"%.0f cents", value);
        case kAudioUnitParameterUnit_RelativeSemiTones:
            return FormatW(L"%.1f semitones", value);
        case kAudioUnitParameterUnit_Ratio:
            return FormatW(L"%.2f to 1", value);
        case kAudioUnitParameterUnit_Degrees:
            return FormatW(L"%.0f degrees", value);
        case kAudioUnitParameterUnit_BPM:
            return FormatW(L"%.1f BPM", value);
        case kAudioUnitParameterUnit_Pan:
            return FormatW(L"%.2f", value);
        case kAudioUnitParameterUnit_CustomUnit:
            return FormatW(L"%.2f", value) + UnitSuffix(id);
        default:
            return FormatW(L"%.3f", value);
        }
    }

    bool HasEditor() const override { return m_au != nullptr; }

    bool OpenEditor(WindowHandle parent, int* width, int* height, std::wstring* err) override
    {
        if (!m_au) { if (err) *err = L"This plugin has no editor."; return false; }
        if (m_view) return true;
        NSView* host = (__bridge NSView*)parent;
        if (!host) { if (err) *err = L"There is no window to put the editor in."; return false; }

        NSView* view = m_v3 ? RequestV3View() : CocoaView(host.bounds.size);
        if (!view)
        {
            // A unit with no editor of its own still gets one: the system's
            // generic view, a column of sliders for its parameters. It is what
            // every Mac host shows, and it shows nothing the list does not -
            // but someone who asked for the plugin's window gets a window.
            AUGenericView* g = [[AUGenericView alloc] initWithAudioUnit:m_au
                displayFlags:AUViewTitleDisplayFlag | AUViewParametersDisplayFlag];
            view = g;
        }
        if (!view)
        {
            if (err) *err = L"The plugin's editor would not open.";
            return false;
        }

        NSSize sz = view.frame.size;
        if (m_viewController && (sz.width < 1 || sz.height < 1))
            sz = m_viewController.preferredContentSize;
        if (sz.width < 1 || sz.height < 1) sz = NSMakeSize(640, 400);
        [view setFrame:NSMakeRect(0, 0, sz.width, sz.height)];
        [host addSubview:view];
        m_view = view;
        m_host = host;

        // An Audio Unit's view resizes itself rather than asking; the window
        // follows it.
        view.postsFrameChangedNotifications = YES;
        __weak NSView* weakView = view;
        __weak NSView* weakHost = host;
        m_frameObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSViewFrameDidChangeNotification object:view queue:nil
                    usingBlock:^(NSNotification*) {
                NSView* v = weakView;
                NSView* h = weakHost;
                if (!v || !h || !h.window) return;
                const NSSize want = v.frame.size;
                if (NSEqualSizes(want, h.frame.size)) return;
                [h.window setContentSize:want];
            }];

        if (width) *width = (int)sz.width;
        if (height) *height = (int)sz.height;
        return true;
    }

    void CloseEditor() override
    {
        if (m_frameObserver)
        {
            [[NSNotificationCenter defaultCenter] removeObserver:m_frameObserver];
            m_frameObserver = nil;
        }
        if (m_view) [m_view removeFromSuperview];
        m_view = nil;
        m_viewController = nil;
        m_host = nil;
        // The Cocoa view factory is let go of last: some views call back into
        // it as they are torn down.
        m_factory = nil;
    }

    bool EditorSize(int* width, int* height) override
    {
        if (!m_view) return false;
        if (width) *width = (int)m_view.frame.size.width;
        if (height) *height = (int)m_view.frame.size.height;
        return true;
    }

private:
    struct Info
    {
        AudioUnitParameterUnit unit = kAudioUnitParameterUnit_Generic;
        double minValue = 0.0;
        std::wstring unitName;
    };

    // An AudioBufferList with room for two buffers. The header declares one;
    // the second sits straight after it, which is how the list is meant to be
    // extended.
    struct TwoBufferList
    {
        AudioBufferList list;
        AudioBuffer second;
    };

    // Sets the stream format on one side: stereo if the unit takes it, mono
    // if that is all it will do. Returns the channel count, 0 for neither.
    int SetFormat(AudioUnitScope scope)
    {
        for (UInt32 ch : { 2u, 1u })
        {
            AudioStreamBasicDescription f{};
            f.mSampleRate = (Float64)m_rate;
            f.mFormatID = kAudioFormatLinearPCM;
            f.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
            f.mBytesPerPacket = sizeof(float);
            f.mFramesPerPacket = 1;
            f.mBytesPerFrame = sizeof(float);
            f.mChannelsPerFrame = ch;
            f.mBitsPerChannel = 32;
            if (AudioUnitSetProperty(m_au, kAudioUnitProperty_StreamFormat, scope, 0,
                                     &f, sizeof(f)) == noErr)
                return (int)ch;
        }
        return 0;
    }

    // The unit pulling its input: the block's audio, already split into
    // channels by Process. Audio thread.
    static OSStatus RenderInput(void* ref, AudioUnitRenderActionFlags*, const AudioTimeStamp*,
                                UInt32, UInt32 frames, AudioBufferList* io)
    {
        AuInstance* self = (AuInstance*)ref;
        if (!io) return noErr;
        const size_t n = (std::min)((size_t)frames, self->m_inL.size());
        for (UInt32 b = 0; b < io->mNumberBuffers; ++b)
        {
            float* src = (b == 0 || self->m_inChannels == 1) ? self->m_inL.data()
                                                             : self->m_inR.data();
            AudioBuffer& ab = io->mBuffers[b];
            if (!ab.mData)
            {
                // The unit asked to be lent a buffer rather than given a copy.
                ab.mData = src;
                ab.mDataByteSize = (UInt32)(n * sizeof(float));
                continue;
            }
            const size_t room = ab.mDataByteSize / sizeof(float);
            memcpy(ab.mData, src, (std::min)(room, n) * sizeof(float));
        }
        return noErr;
    }

    void ReadParams()
    {
        m_paramList.clear();
        m_info.clear();
        m_ranges.clear();

        UInt32 size = 0;
        if (AudioUnitGetPropertyInfo(m_au, kAudioUnitProperty_ParameterList,
                                     kAudioUnitScope_Global, 0, &size, nullptr) != noErr || !size)
            return;
        std::vector<AudioUnitParameterID> ids(size / sizeof(AudioUnitParameterID));
        if (AudioUnitGetProperty(m_au, kAudioUnitProperty_ParameterList,
                                 kAudioUnitScope_Global, 0, ids.data(), &size) != noErr)
            return;
        ids.resize(size / sizeof(AudioUnitParameterID));

        for (size_t i = 0; i < ids.size(); ++i)
        {
            AudioUnitParameterInfo info{};
            UInt32 isz = sizeof(info);
            if (AudioUnitGetProperty(m_au, kAudioUnitProperty_ParameterInfo,
                                     kAudioUnitScope_Global, ids[i], &info, &isz) != noErr)
                continue;

            std::wstring name;
            if ((info.flags & kAudioUnitParameterFlag_HasCFNameString) && info.cfNameString)
            {
                name = FromCF(info.cfNameString);
                if (info.flags & kAudioUnitParameterFlag_CFNameRelease) CFRelease(info.cfNameString);
            }
            if (name.empty())
            {
                info.name[sizeof(info.name) - 1] = 0;
                name = Wide(info.name);
            }
            std::wstring unitName;
            if (info.unit == kAudioUnitParameterUnit_CustomUnit && info.unitName)
                unitName = FromCF(info.unitName);

            // A meter is something to read, not to set, and a parameter that
            // cannot be written is not one the dialog can do anything with.
            if (!(info.flags & kAudioUnitParameterFlag_IsWritable)) continue;
            if (info.flags & kAudioUnitParameterFlag_MeterReadOnly) continue;

            PlugParam p;
            p.id = ids[i];
            p.name = name.empty() ? FormatW(L"Parameter %zu", i + 1) : name;
            p.minValue = info.minValue;
            p.maxValue = info.maxValue;
            p.defaultValue = info.defaultValue;
            p.stepped = info.unit == kAudioUnitParameterUnit_Indexed ||
                        info.unit == kAudioUnitParameterUnit_Boolean;
            if (p.stepped) p.steps = (int)std::lround(info.maxValue - info.minValue);
            m_paramList.push_back(p);

            Info in;
            in.unit = info.unit;
            in.minValue = info.minValue;
            in.unitName = unitName;
            m_info[p.id] = in;
            m_ranges[p.id] = { info.minValue, info.maxValue };
        }
    }

    std::wstring UnitSuffix(unsigned long long id) const
    {
        auto it = m_info.find(id);
        if (it == m_info.end() || it->second.unitName.empty()) return std::wstring();
        return L" " + it->second.unitName;
    }

    // A version 2 unit's own Cocoa view, from the view factory class in the
    // bundle it names. nil when it has none.
    NSView* CocoaView(NSSize preferred)
    {
        UInt32 size = 0;
        Boolean writable = false;
        if (AudioUnitGetPropertyInfo(m_au, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global,
                                     0, &size, &writable) != noErr || size < sizeof(AudioUnitCocoaViewInfo))
            return nil;
        std::vector<unsigned char> raw(size);
        AudioUnitCocoaViewInfo* info = (AudioUnitCocoaViewInfo*)raw.data();
        if (AudioUnitGetProperty(m_au, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global,
                                 0, info, &size) != noErr)
            return nil;
        const size_t classes = (size - sizeof(CFURLRef)) / sizeof(CFStringRef);

        NSView* view = nil;
        NSURL* url = (__bridge NSURL*)info->mCocoaAUViewBundleLocation;
        NSBundle* bundle = url ? [NSBundle bundleWithURL:url] : nil;
        if (bundle && classes > 0 && info->mCocoaAUViewClass[0])
        {
            Class cls = [bundle classNamed:(__bridge NSString*)info->mCocoaAUViewClass[0]];
            if (cls && [cls conformsToProtocol:@protocol(AUCocoaUIBase)])
            {
                id<AUCocoaUIBase> factory = [[cls alloc] init];
                view = [factory uiViewForAudioUnit:m_au withSize:preferred];
                if (view) m_factory = factory;
            }
        }
        if (info->mCocoaAUViewBundleLocation) CFRelease(info->mCocoaAUViewBundleLocation);
        for (size_t i = 0; i < classes; ++i)
            if (info->mCocoaAUViewClass[i]) CFRelease(info->mCocoaAUViewClass[i]);
        return view;
    }

    // A version 3 unit's view controller, asked for through the bridge and
    // waited for. nil when it has none, or did not answer in time.
    NSView* RequestV3View()
    {
        struct Pending
        {
            std::atomic<bool> done{ false };
            NSViewController* vc = nil;
        };
        auto pending = std::make_shared<Pending>();
        void (^request)(AUViewControllerBase*) = ^(AUViewControllerBase* vc) {
            pending->vc = vc;
            pending->done.store(true);
        };
        if (AudioUnitSetProperty(m_au, kAudioUnitProperty_RequestViewController,
                                 kAudioUnitScope_Global, 0, &request, sizeof(request)) != noErr)
            return nil;
        if (!WaitFor([&]() { return pending->done.load(); }, kViewTimeout)) return nil;
        m_viewController = pending->vc;
        return m_viewController ? m_viewController.view : nil;
    }

    AudioComponentInstance m_au = nullptr;
    bool m_v3 = false;
    bool m_initialised = false;
    bool m_hasInput = true;
    std::atomic<bool> m_processing{ false };

    std::vector<PlugParam> m_paramList;
    std::map<unsigned long long, Info> m_info;
    std::map<unsigned long long, std::pair<double, double>> m_ranges;

    std::vector<float> m_inL, m_inR, m_outL, m_outR;
    TwoBufferList m_abl{};
    Float64 m_sampleTime = 0.0;
    int m_rate = 48000;
    int m_maxBlock = 0;
    int m_inChannels = 2, m_outChannels = 2;
    int m_latencyFrames = 0;

    NSView* m_view = nil;
    __weak NSView* m_host = nil;
    NSViewController* m_viewController = nil;
    id m_factory = nil;
    id m_frameObserver = nil;
};

}   // namespace

// ---------------------------------------------------------------------------

std::vector<PluginDesc> ScanAudioUnits()
{
    std::vector<PluginDesc> out;
    // Effects, and music effects - which take MIDI as well as audio but are
    // effects all the same. Instruments and generators make no sound from an
    // audio input, so they are left out, as they are for the other formats.
    for (OSType type : { kAudioUnitType_Effect, kAudioUnitType_MusicEffect })
    {
        AudioComponentDescription want{};
        want.componentType = type;
        AudioComponent c = nullptr;
        while ((c = AudioComponentFindNext(c, &want)) != nullptr)
        {
            AudioComponentDescription d{};
            if (AudioComponentGetDescription(c, &d) != noErr) continue;

            // "Apple: AUDelay" - the manufacturer, then the unit.
            CFStringRef cfName = nullptr;
            std::wstring full;
            if (AudioComponentCopyName(c, &cfName) == noErr && cfName)
            {
                full = FromCF(cfName);
                CFRelease(cfName);
            }
            PluginDesc pd;
            pd.format = PlugFormat::Au;
            pd.uid = UidOf(d);
            pd.path = std::wstring(kAuPrefix) + pd.uid;
            const size_t colon = full.find(L": ");
            if (colon != std::wstring::npos)
            {
                pd.vendor = full.substr(0, colon);
                pd.name = full.substr(colon + 2);
            }
            else pd.name = full;
            if (pd.name.empty()) pd.name = pd.uid;

            bool dup = false;
            for (const PluginDesc& o : out) if (o.Same(pd)) dup = true;
            if (!dup) out.push_back(pd);
        }
    }
    return out;
}

std::unique_ptr<PluginInstance> LoadAuPlugin(const PluginDesc& desc, std::wstring* err)
{
    std::unique_ptr<AuInstance> p(new AuInstance());
    if (!p->Open(desc, err)) return nullptr;
    return std::unique_ptr<PluginInstance>(p.release());
}
