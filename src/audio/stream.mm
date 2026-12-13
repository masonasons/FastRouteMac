#include "audio.h"
#include "resample.h"
#include "util.h"
#include "version.h"

#include <AudioToolbox/AudioToolbox.h>
#include <curl/curl.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <vector>

extern "C" {
#include <vorbis/vorbisfile.h>
#include <opusfile.h>
}

// ---------------------------------------------------------------------------
// Internet audio streams
//
// Two decoders, because no one of them covers the formats people actually
// stream. macOS decodes MP3, AAC, FLAC and the rest through AudioToolbox, fed
// a byte at a time by AudioFileStream; Ogg Vorbis and Opus it does not decode
// at all, so those go to libvorbis and libopus, which are built into
// FastRoute. Both are fed from one HTTP connection made here with libcurl -
// unlike Media Foundation on Windows, AudioToolbox does no fetching of its own.
//
// Which one is used is decided by looking at the first bytes rather than the
// file extension: an Icecast mount point rarely has one, and a Content-Type
// header is only as honest as the server sending it. Within the AudioToolbox
// path the bytes are asked first too, and the header and the extension are
// only hints for whatever the bytes do not settle.
// ---------------------------------------------------------------------------

namespace {

// A stream that has stopped and is waiting to be retried should notice being
// stopped promptly, so the wait is in small pieces.
static bool SleepUnlessStopped(std::atomic<bool>& stop, int ms)
{
    for (int left = ms; left > 0 && !stop.load(); left -= 100)
        SleepMs(left < 100 ? (unsigned)left : 100u);
    return !stop.load();
}

// ---------------------------------------------------------------------------
// HTTP
//
// libcurl's easy interface blocks for the whole transfer, so it runs on a
// thread of its own and hands what arrives to a byte queue; the decoders read
// from the other end of that queue as if it were a socket. The queue is
// bounded, and a full one makes the write callback wait: that stops reading
// the socket, TCP's own flow control slows the server, and a plain file over
// HTTP is not pulled into memory faster than it is played.
// ---------------------------------------------------------------------------
class HttpSource
{
public:
    explicit HttpSource(std::atomic<bool>* stop) : m_stop(stop) {}
    ~HttpSource() { Close(); }

    bool Open(const std::wstring& url, std::wstring* err)
    {
        Close();
        static std::once_flag once;
        std::call_once(once, [] { curl_global_init(CURL_GLOBAL_DEFAULT); });

        const std::string u8 = Utf8(url);
        const bool http = u8.compare(0, 7, "http://") == 0 || u8.compare(0, 8, "https://") == 0;
        if (!http)
        {
            if (err) *err = L"That is not an address FastRoute can open: " + url;
            return false;
        }

        m_url = url;
        m_abort = false;
        m_done = false;
        m_result = CURLE_OK;
        m_status = 0;
        m_type.clear();
        m_errBuf[0] = 0;
        m_queue.clear();
        m_thread = std::thread([this, u8] { Transfer(u8); });

        // Opening is complete once audio has started arriving, or the transfer
        // has ended without any - which is how every failure looks from here.
        std::unique_lock<std::mutex> g(m_lock);
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
        while (m_queue.empty() && !m_done && !m_stop->load())
        {
            if (m_data.wait_until(g, deadline) == std::cv_status::timeout) break;
        }
        if (!m_queue.empty()) return true;
        g.unlock();

        if (err)
        {
            if (m_stop->load())
                err->clear();
            else if (!m_done)
                *err = FormatW(L"%s did not answer within fifteen seconds.", url.c_str());
            else if (m_status >= 300)
                *err = FormatW(L"%s answered %ld rather than sending audio.",
                               url.c_str(), m_status);
            else if (m_result != CURLE_OK)
                *err = FormatW(L"%s could not be fetched: %hs", url.c_str(),
                               m_errBuf[0] ? m_errBuf : curl_easy_strerror((CURLcode)m_result));
            else
                *err = FormatW(L"%s sent nothing.", url.c_str());
        }
        Close();
        return false;
    }

    void Close()
    {
        {
            std::lock_guard<std::mutex> g(m_lock);
            m_abort = true;
        }
        m_space.notify_all();
        if (m_thread.joinable()) m_thread.join();
        std::lock_guard<std::mutex> g(m_lock);
        m_queue.clear();
    }

    // Blocking. 0 means the stream ended, which for a live source means it
    // dropped - or that the capture is being stopped. Never negative: every
    // reader of this treats the end and a failure alike, by reconnecting.
    int Read(void* buf, int n)
    {
        if (n <= 0) return 0;
        std::unique_lock<std::mutex> g(m_lock);
        while (m_queue.empty() && !m_done && !m_stop->load())
            m_data.wait_for(g, std::chrono::milliseconds(100));
        if (m_queue.empty()) return 0;

        const size_t take = std::min(m_queue.size(), (size_t)n);
        std::copy(m_queue.begin(), m_queue.begin() + (ptrdiff_t)take, (unsigned char*)buf);
        m_queue.erase(m_queue.begin(), m_queue.begin() + (ptrdiff_t)take);
        g.unlock();
        m_space.notify_all();
        return (int)take;
    }

    std::wstring ContentType()
    {
        std::lock_guard<std::mutex> g(m_lock);
        return Wide(m_type);
    }
    const std::wstring& Url() const { return m_url; }

    // Why the transfer ended, for the error log, or empty for a clean end.
    std::wstring EndReason()
    {
        std::lock_guard<std::mutex> g(m_lock);
        if (!m_done || m_result == CURLE_OK) return std::wstring();
        return Wide(m_errBuf[0] ? m_errBuf : curl_easy_strerror((CURLcode)m_result));
    }

private:
    // Half a megabyte: seconds of any compressed stream, so the decoder never
    // waits on the network while the network has something, and little enough
    // that a file served as fast as the link goes is held back by TCP rather
    // than by memory.
    static const size_t kMaxQueued = 512 * 1024;

    void Transfer(const std::string& url)
    {
        CURL* c = curl_easy_init();
        if (!c)
        {
            std::lock_guard<std::mutex> g(m_lock);
            m_done = true;
            m_result = CURLE_FAILED_INIT;
            m_data.notify_all();
            return;
        }

        curl_slist* headers = nullptr;
        // Shoutcast servers answer with metadata interleaved into the audio
        // unless asked not to. Not asking is how you get clicks every 8 KB.
        headers = curl_slist_append(headers, "Icy-MetaData: 0");

        curl_easy_setopt(c, CURLOPT_URL, url.c_str());
        curl_easy_setopt(c, CURLOPT_HTTPHEADER, headers);
        curl_easy_setopt(c, CURLOPT_USERAGENT, "FastRoute/" FASTROUTE_VERSION);
        curl_easy_setopt(c, CURLOPT_FOLLOWLOCATION, 1L);
        curl_easy_setopt(c, CURLOPT_MAXREDIRS, 8L);
        curl_easy_setopt(c, CURLOPT_FAILONERROR, 1L);
        curl_easy_setopt(c, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(c, CURLOPT_ERRORBUFFER, m_errBuf);
        // A stalled stream must not wedge the thread: fifteen seconds to
        // connect, and fifteen with nothing arriving at all, count as a
        // dropped connection, and the capture reconnects.
        curl_easy_setopt(c, CURLOPT_CONNECTTIMEOUT, 15L);
        curl_easy_setopt(c, CURLOPT_LOW_SPEED_LIMIT, 1L);
        curl_easy_setopt(c, CURLOPT_LOW_SPEED_TIME, 15L);
        curl_easy_setopt(c, CURLOPT_TCP_KEEPALIVE, 1L);
        curl_easy_setopt(c, CURLOPT_WRITEFUNCTION, &HttpSource::OnData);
        curl_easy_setopt(c, CURLOPT_WRITEDATA, this);
        curl_easy_setopt(c, CURLOPT_HEADERFUNCTION, &HttpSource::OnHeader);
        curl_easy_setopt(c, CURLOPT_HEADERDATA, this);
        curl_easy_setopt(c, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(c, CURLOPT_XFERINFOFUNCTION, &HttpSource::OnProgress);
        curl_easy_setopt(c, CURLOPT_XFERINFODATA, this);

        const CURLcode rc = curl_easy_perform(c);
        long status = 0;
        curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &status);
        curl_easy_cleanup(c);
        curl_slist_free_all(headers);

        std::lock_guard<std::mutex> g(m_lock);
        m_done = true;
        m_result = rc;
        if (status) m_status = status;
        m_data.notify_all();
    }

    static size_t OnData(char* p, size_t size, size_t n, void* user)
    {
        HttpSource* self = static_cast<HttpSource*>(user);
        const size_t bytes = size * n;
        std::unique_lock<std::mutex> g(self->m_lock);
        while (self->m_queue.size() >= kMaxQueued && !self->m_abort && !self->m_stop->load())
            self->m_space.wait_for(g, std::chrono::milliseconds(100));
        // Anything other than the byte count ends the transfer, which is the
        // way out when the capture is stopped while the queue is full.
        if (self->m_abort || self->m_stop->load()) return 0;
        self->m_queue.insert(self->m_queue.end(), (unsigned char*)p, (unsigned char*)p + bytes);
        g.unlock();
        self->m_data.notify_all();
        return bytes;
    }

    static size_t OnHeader(char* p, size_t size, size_t n, void* user)
    {
        HttpSource* self = static_cast<HttpSource*>(user);
        const size_t bytes = size * n;
        std::string line(p, bytes);
        while (!line.empty() && (line.back() == '\r' || line.back() == '\n')) line.pop_back();

        std::lock_guard<std::mutex> g(self->m_lock);
        // A redirect is followed, so there is a status line per response and
        // the last one is the one the audio comes with. "ICY 200 OK" is what
        // an old Shoutcast server says instead of HTTP.
        if (line.compare(0, 5, "HTTP/") == 0 || line.compare(0, 4, "ICY ") == 0)
        {
            const size_t sp = line.find(' ');
            self->m_status = (sp != std::string::npos) ? atol(line.c_str() + sp + 1) : 0;
            self->m_type.clear();
        }
        else if (line.size() > 13 && strncasecmp(line.c_str(), "content-type:", 13) == 0)
        {
            std::string v = line.substr(13);
            while (!v.empty() && v.front() == ' ') v.erase(0, 1);
            self->m_type = v;
        }
        return bytes;
    }

    static int OnProgress(void* user, curl_off_t, curl_off_t, curl_off_t, curl_off_t)
    {
        HttpSource* self = static_cast<HttpSource*>(user);
        return (self->m_abort || self->m_stop->load()) ? 1 : 0;
    }

    std::atomic<bool>* m_stop;
    std::wstring m_url;
    std::thread m_thread;
    std::mutex m_lock;
    std::condition_variable m_data, m_space;
    std::deque<unsigned char> m_queue;
    bool m_abort = false;
    bool m_done = false;
    int m_result = CURLE_OK;
    long m_status = 0;
    std::string m_type;
    char m_errBuf[CURL_ERROR_SIZE] = { 0 };
};

// ---------------------------------------------------------------------------

// What a Read gave back. Positive is a frame count.
enum { kNothingYet = 0, kFailed = -1, kEnded = -2 };

class Decoder
{
public:
    virtual ~Decoder() {}
    // Fills `out` with interleaved stereo at the session rate and returns the
    // frame count, or one of the three above. Nothing-yet and ended are worth
    // telling apart: a live stream hands back nothing all the time, and
    // treating that as the end would reconnect every few milliseconds.
    virtual int Read(std::vector<float>& out) = 0;
};

// Down to stereo: everything past the second channel is folded in, and mono
// is doubled, so the bus always gets two. `get(frame, channel)` reads the
// decoder's own layout, whichever it is.
template <class Get>
static void FoldToStereo(size_t frames, int channels, std::vector<float>& stereo, Get get)
{
    stereo.resize(frames * kChannels);
    for (size_t i = 0; i < frames; ++i)
    {
        float l = get(i, 0);
        float r = (channels > 1) ? get(i, 1) : l;
        for (int c = 2; c < channels; ++c)
        {
            const float extra = get(i, c) * 0.5f;
            l += extra;
            r += extra;
        }
        stereo[i * kChannels + 0] = l;
        stereo[i * kChannels + 1] = r;
    }
}

// The read callback both vorbisfile and opusfile take has the same shape.
static int OggRead(void* src, unsigned char* buf, int n)
{
    return static_cast<HttpSource*>(src)->Read(buf, n);   // 0 is the end to both
}

class VorbisDecoder : public Decoder
{
public:
    VorbisDecoder(HttpSource* http, int rateOut) : m_http(http), m_rateOut(rateOut) {}

    ~VorbisDecoder() override { if (m_open) ov_clear(&m_vf); }

    bool Start(const std::vector<char>& sniff, std::wstring* err)
    {
        ov_callbacks cb{};
        cb.read_func = [](void* p, size_t sz, size_t n, void* src) -> size_t {
            return (size_t)OggRead(src, (unsigned char*)p, (int)(sz * n));
        };
        // No seek, tell or close: this is a stream, not a file.
        int rc = ov_open_callbacks(m_http, &m_vf, sniff.data(), (long)sniff.size(), cb);
        if (rc < 0)
        {
            if (err) *err = FormatW(L"The Ogg Vorbis stream could not be read (%d).", rc);
            return false;
        }
        m_open = true;

        vorbis_info* vi = ov_info(&m_vf, -1);
        if (!vi) { if (err) *err = L"The Ogg Vorbis stream has no audio in it."; return false; }
        m_channels = vi->channels;
        m_conv.Prepare((int)vi->rate, m_rateOut);
        return true;
    }

    int Read(std::vector<float>& out) override
    {
        float** pcm = nullptr;
        int bs = 0;
        long got = ov_read_float(&m_vf, &pcm, 4096, &bs);
        if (got == 0) return kEnded;
        // A hole is a gap in the stream, not the end of it: keep going.
        if (got < 0)  return (got == OV_HOLE) ? kNothingYet : kFailed;

        // A chained stream - an Icecast server starting the next track - can
        // change the rate and the channel count between links.
        if (vorbis_info* vi = ov_info(&m_vf, -1))
        {
            m_channels = vi->channels;
            m_conv.Prepare((int)vi->rate, m_rateOut);
        }

        FoldToStereo((size_t)got, m_channels, m_stereo,
                     [&](size_t i, int c) { return pcm[c][i]; });
        out.clear();
        m_conv.Run(m_stereo.data(), (size_t)got, out);
        return (int)(out.size() / kChannels);
    }

private:
    HttpSource* m_http;
    int m_rateOut;
    OggVorbis_File m_vf{};
    bool m_open = false;
    int m_channels = 2;
    std::vector<float> m_stereo;
    Converter m_conv;
};

class OpusDecoder : public Decoder
{
public:
    OpusDecoder(HttpSource* http, int rateOut) : m_http(http), m_rateOut(rateOut) {}

    ~OpusDecoder() override { if (m_of) op_free(m_of); }

    bool Start(const std::vector<char>& sniff, std::wstring* err)
    {
        OpusFileCallbacks cb{};
        cb.read = [](void* src, unsigned char* buf, int n) -> int {
            return OggRead(src, buf, n);
        };
        int rc = 0;
        m_of = op_open_callbacks(m_http, &cb,
                                 (const unsigned char*)sniff.data(), sniff.size(), &rc);
        if (!m_of)
        {
            if (err) *err = FormatW(L"The Opus stream could not be read (%d).", rc);
            return false;
        }
        // Opus is always 48 kHz by definition, whatever went into it.
        m_conv.Prepare(48000, m_rateOut);
        return true;
    }

    int Read(std::vector<float>& out) override
    {
        m_stereo.resize(4096 * kChannels);
        int got = op_read_float_stereo(m_of, m_stereo.data(), (int)m_stereo.size());
        if (got == 0) return kEnded;
        if (got < 0)  return (got == OP_HOLE) ? kNothingYet : kFailed;

        out.clear();
        m_conv.Run(m_stereo.data(), (size_t)got, out);
        return (int)(out.size() / kChannels);
    }

private:
    HttpSource* m_http;
    int m_rateOut;
    OggOpusFile* m_of = nullptr;
    std::vector<float> m_stereo;
    Converter m_conv;
};

// ---------------------------------------------------------------------------
// Everything AudioToolbox decodes: MP3, AAC (ADTS, or MP4 with its index at
// the front), FLAC, ALAC, WAV, AIFF...
//
// AudioFileStream takes the bytes as they come and calls back with packets;
// an AudioConverter turns packets into float at the stream's own rate and
// channel count. The fold to stereo and the conversion to the session's rate
// are done here, by the same code the Ogg path uses, so every stream arrives at
// the bus the same way whatever decoded it.
// ---------------------------------------------------------------------------

// What the first bytes say the stream is, when they say anything at all.
static AudioFileTypeID TypeFromBytes(const std::vector<char>& b)
{
    const size_t n = b.size();
    const unsigned char* u = (const unsigned char*)b.data();
    if (n >= 4 && memcmp(u, "fLaC", 4) == 0) return kAudioFileFLACType;
    if (n >= 12 && memcmp(u, "RIFF", 4) == 0 && memcmp(u + 8, "WAVE", 4) == 0)
        return kAudioFileWAVEType;
    if (n >= 12 && memcmp(u, "FORM", 4) == 0) return kAudioFileAIFFType;
    if (n >= 8 && memcmp(u + 4, "ftyp", 4) == 0) return kAudioFileM4AType;
    if (n >= 4 && memcmp(u, "caff", 4) == 0) return kAudioFileCAFType;
    if (n >= 3 && memcmp(u, "ID3", 3) == 0) return kAudioFileMP3Type;
    if (n >= 2 && u[0] == 0xFF && (u[1] & 0xE0) == 0xE0)
    {
        // Both are a run of set sync bits. ADTS has layer bits of zero, which
        // MPEG audio reserves, so that is what tells them apart.
        return ((u[1] & 0x06) == 0) ? kAudioFileAAC_ADTSType : kAudioFileMP3Type;
    }
    return 0;
}

static AudioFileTypeID TypeFromHints(const std::wstring& contentType, const std::wstring& url)
{
    const std::wstring t = WLower(contentType);
    if (t.find(L"mpeg") != std::wstring::npos || t.find(L"mp3") != std::wstring::npos)
        return kAudioFileMP3Type;
    if (t.find(L"aac") != std::wstring::npos) return kAudioFileAAC_ADTSType;
    if (t.find(L"flac") != std::wstring::npos) return kAudioFileFLACType;
    if (t.find(L"mp4") != std::wstring::npos || t.find(L"m4a") != std::wstring::npos)
        return kAudioFileM4AType;
    if (t.find(L"wav") != std::wstring::npos) return kAudioFileWAVEType;
    if (t.find(L"aiff") != std::wstring::npos) return kAudioFileAIFFType;

    // The extension, with any query string taken off first.
    std::wstring path = WLower(url);
    const size_t q = path.find_first_of(L"?#");
    if (q != std::wstring::npos) path.resize(q);
    const size_t dot = path.rfind(L'.');
    const size_t slash = path.rfind(L'/');
    if (dot == std::wstring::npos || (slash != std::wstring::npos && dot < slash)) return 0;
    const std::wstring ext = path.substr(dot + 1);
    if (ext == L"mp3") return kAudioFileMP3Type;
    if (ext == L"aac") return kAudioFileAAC_ADTSType;
    if (ext == L"flac") return kAudioFileFLACType;
    if (ext == L"m4a" || ext == L"mp4" || ext == L"m4b") return kAudioFileM4AType;
    if (ext == L"wav") return kAudioFileWAVEType;
    if (ext == L"aif" || ext == L"aiff") return kAudioFileAIFFType;
    if (ext == L"caf") return kAudioFileCAFType;
    return 0;
}

class AtDecoder : public Decoder
{
public:
    AtDecoder(HttpSource* http, int rateOut) : m_http(http), m_rateOut(rateOut) {}

    ~AtDecoder() override
    {
        if (m_conv) AudioConverterDispose(m_conv);
        if (m_afs) AudioFileStreamClose(m_afs);
    }

    bool Start(const std::vector<char>& sniff, std::wstring* err)
    {
        AudioFileTypeID hint = TypeFromBytes(sniff);
        if (!hint) hint = TypeFromHints(m_http->ContentType(), m_http->Url());

        OSStatus st = AudioFileStreamOpen(this, &AtDecoder::OnProperty, &AtDecoder::OnPackets,
                                          hint, &m_afs);
        if (st != noErr)
        {
            if (err) *err = L"The stream decoder could not be started (" + OSStatusText(st) + L").";
            return false;
        }

        if (!Parse(sniff.data(), sniff.size())) return Refuse(err);

        // Read until the stream has said what it is. A few hundred kilobytes
        // is far more than any header needs; past that it is not audio.
        std::vector<char> buf(16384);
        size_t seen = sniff.size();
        while (!m_conv && !m_failed && seen < 1024 * 1024)
        {
            const int got = m_http->Read(buf.data(), (int)buf.size());
            if (got <= 0) break;
            seen += (size_t)got;
            if (!Parse(buf.data(), (size_t)got)) break;
        }
        if (!m_conv) return Refuse(err);
        return true;
    }

    int Read(std::vector<float>& out) override
    {
        if (m_failed) return kFailed;

        // Nothing waiting to be decoded: fetch some more, which may or may not
        // be a whole packet's worth.
        if (m_pending.empty())
        {
            char buf[16384];
            const int got = m_http->Read(buf, (int)sizeof(buf));
            if (got <= 0) return kEnded;
            if (!Parse(buf, (size_t)got)) return kFailed;
            if (m_pending.empty()) return kNothingYet;
        }

        const UInt32 capacity = 4096;
        m_float.resize((size_t)capacity * (size_t)m_channels);
        AudioBufferList abl{};
        abl.mNumberBuffers = 1;
        abl.mBuffers[0].mNumberChannels = (UInt32)m_channels;
        abl.mBuffers[0].mDataByteSize = (UInt32)(m_float.size() * sizeof(float));
        abl.mBuffers[0].mData = m_float.data();

        UInt32 frames = capacity;
        const OSStatus st = AudioConverterFillComplexBuffer(m_conv, &AtDecoder::OnInput, this,
                                                            &frames, &abl, nullptr);
        // Running out of input is the ordinary end of one call, said by
        // returning kNoMoreYet from the input callback; it is not a failure,
        // and whatever was decoded before it is good.
        if (st != noErr && st != kNoMoreYet && frames == 0)
        {
            LogError(FormatW(L"%s could not be decoded (%s).", m_http->Url().c_str(),
                             OSStatusText(st).c_str()));
            return kFailed;
        }
        if (frames == 0) return kNothingYet;

        const float* f = m_float.data();
        const int ch = m_channels;
        FoldToStereo(frames, ch, m_stereo, [&](size_t i, int c) { return f[i * ch + c]; });
        out.clear();
        m_resample.Run(m_stereo.data(), frames, out);
        return (int)(out.size() / kChannels);
    }

private:
    // Returned by the input callback when it has handed over everything there
    // is. Any non-zero status does; this one is ours so it cannot be mistaken
    // for one of Core Audio's.
    static const OSStatus kNoMoreYet = 'frNo';

    bool Refuse(std::wstring* err)
    {
        if (err && err->empty())
            *err = FormatW(L"%s is not a stream macOS can decode%s.",
                           m_http->Url().c_str(),
                           m_why.empty() ? L"" : (L" (" + m_why + L")").c_str());
        return false;
    }

    bool Parse(const void* p, size_t n)
    {
        if (!n) return true;
        const OSStatus st = AudioFileStreamParseBytes(m_afs, (UInt32)n, p, 0);
        if (st != noErr)
        {
            m_why = OSStatusText(st);
            m_failed = true;
            return false;
        }
        return !m_failed;
    }

    static void OnProperty(void* user, AudioFileStreamID afs,
                           AudioFileStreamPropertyID prop, AudioFileStreamPropertyFlags*)
    {
        if (prop == kAudioFileStreamProperty_ReadyToProducePackets)
            static_cast<AtDecoder*>(user)->MakeConverter(afs);
    }

    void MakeConverter(AudioFileStreamID afs)
    {
        if (m_conv) return;
        AudioStreamBasicDescription src{};
        UInt32 size = sizeof(src);
        OSStatus st = AudioFileStreamGetProperty(afs, kAudioFileStreamProperty_DataFormat,
                                                 &size, &src);
        if (st != noErr || src.mChannelsPerFrame == 0 || src.mSampleRate <= 0)
        {
            m_why = L"no audio format in it";
            m_failed = true;
            return;
        }
        m_src = src;
        m_channels = (int)src.mChannelsPerFrame;

        AudioStreamBasicDescription dst{};
        dst.mSampleRate = src.mSampleRate;
        dst.mFormatID = kAudioFormatLinearPCM;
        dst.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
        dst.mChannelsPerFrame = src.mChannelsPerFrame;
        dst.mBitsPerChannel = 32;
        dst.mBytesPerFrame = sizeof(float) * src.mChannelsPerFrame;
        dst.mFramesPerPacket = 1;
        dst.mBytesPerPacket = dst.mBytesPerFrame;

        st = AudioConverterNew(&src, &dst, &m_conv);
        if (st != noErr || !m_conv)
        {
            m_conv = nullptr;
            m_why = L"no decoder for its format, " + OSStatusText(st);
            m_failed = true;
            return;
        }

        // AAC in MP4, ALAC and FLAC carry their decoder configuration in a
        // cookie the converter has to have before the first packet.
        UInt32 cookieSize = 0;
        Boolean writable = false;
        if (AudioFileStreamGetPropertyInfo(afs, kAudioFileStreamProperty_MagicCookieData,
                                           &cookieSize, &writable) == noErr && cookieSize)
        {
            std::vector<char> cookie(cookieSize);
            if (AudioFileStreamGetProperty(afs, kAudioFileStreamProperty_MagicCookieData,
                                           &cookieSize, cookie.data()) == noErr)
                AudioConverterSetProperty(m_conv, kAudioConverterDecompressionMagicCookie,
                                          cookieSize, cookie.data());
        }
        m_resample.Prepare((int)(src.mSampleRate + 0.5), m_rateOut);
    }

    static void OnPackets(void* user, UInt32 bytes, UInt32 packets, const void* data,
                          AudioStreamPacketDescription* descs)
    {
        static_cast<AtDecoder*>(user)->TakePackets(bytes, packets, data, descs);
    }

    void TakePackets(UInt32 bytes, UInt32 packets, const void* data,
                     AudioStreamPacketDescription* descs)
    {
        if (!bytes || !packets) return;
        const size_t base = m_pending.size();
        m_pending.insert(m_pending.end(), (const char*)data, (const char*)data + bytes);
        if (descs)
        {
            for (UInt32 i = 0; i < packets; ++i)
            {
                AudioStreamPacketDescription d = descs[i];
                d.mStartOffset += (SInt64)base;
                m_pendingDescs.push_back(d);
            }
        }
    }

    // Hands the converter what it asked for and no more. Handing it more
    // packets than it asked for does not make it keep the rest - it drops
    // them, which on AAC was a gap every few packets. The data handed over has
    // to stay where it is until the converter next asks, so it is copied aside
    // into a buffer of its own rather than handed out of the queue that is
    // about to be refilled.
    static OSStatus OnInput(AudioConverterRef, UInt32* ioPackets, AudioBufferList* io,
                            AudioStreamPacketDescription** outDescs, void* user)
    {
        AtDecoder* self = static_cast<AtDecoder*>(user);
        const UInt32 want = *ioPackets ? *ioPackets : 1;
        if (self->m_pending.empty())
        {
            *ioPackets = 0;
            io->mBuffers[0].mDataByteSize = 0;
            io->mBuffers[0].mData = nullptr;
            return kNoMoreYet;
        }

        size_t bytes = 0;
        UInt32 packets = 0;
        self->m_handedDescs.clear();
        if (self->m_pendingDescs.empty())
        {
            // A constant bit rate format - PCM in a WAV - has no descriptions:
            // its packets are all one size, and a packet count is bytes over
            // that size.
            const size_t per = self->m_src.mBytesPerPacket ? self->m_src.mBytesPerPacket : 1;
            packets = (UInt32)std::min<size_t>(want, self->m_pending.size() / per);
            if (packets == 0) packets = 1;
            bytes = std::min(self->m_pending.size(), (size_t)packets * per);
        }
        else
        {
            packets = (UInt32)std::min<size_t>(want, self->m_pendingDescs.size());
            const AudioStreamPacketDescription& end = self->m_pendingDescs[packets - 1];
            bytes = (size_t)end.mStartOffset + end.mDataByteSize;
            self->m_handedDescs.assign(self->m_pendingDescs.begin(),
                                       self->m_pendingDescs.begin() + packets);
            self->m_pendingDescs.erase(self->m_pendingDescs.begin(),
                                       self->m_pendingDescs.begin() + packets);
            for (AudioStreamPacketDescription& d : self->m_pendingDescs)
                d.mStartOffset -= (SInt64)bytes;
        }
        self->m_handed.assign(self->m_pending.begin(), self->m_pending.begin() + (ptrdiff_t)bytes);
        self->m_pending.erase(self->m_pending.begin(), self->m_pending.begin() + (ptrdiff_t)bytes);

        io->mNumberBuffers = 1;
        io->mBuffers[0].mNumberChannels = self->m_src.mChannelsPerFrame;
        io->mBuffers[0].mDataByteSize = (UInt32)self->m_handed.size();
        io->mBuffers[0].mData = self->m_handed.data();
        *ioPackets = packets;
        if (outDescs)
            *outDescs = self->m_handedDescs.empty() ? nullptr : self->m_handedDescs.data();
        return noErr;
    }

    HttpSource* m_http;
    int m_rateOut;
    AudioFileStreamID m_afs = nullptr;
    AudioConverterRef m_conv = nullptr;
    AudioStreamBasicDescription m_src{};
    int m_channels = 2;
    bool m_failed = false;
    std::wstring m_why;

    std::vector<char> m_pending, m_handed;
    std::vector<AudioStreamPacketDescription> m_pendingDescs, m_handedDescs;

    std::vector<float> m_float, m_stereo;
    Converter m_resample;
};

// ---------------------------------------------------------------------------

class StreamCapture : public CaptureSource
{
public:
    StreamCapture(std::wstring url, int bufferMs, bool reconnect, int retrySeconds, int rate)
        : CaptureSource(rate, bufferMs), m_url(std::move(url)),
          m_reconnect(reconnect), m_retry(retrySeconds < 1 ? 1 : retrySeconds) {}

    ~StreamCapture() override { Stop(); }

    bool Start(std::wstring* err) override
    {
        m_stop = false;
        m_readyFlag = false;
        m_initOk = false;
        m_thread = std::thread([this] { ThreadMain(); });

        // Opening a network stream is not instant, and a session that says it
        // is running should be running. Wait, but not indefinitely.
        {
            std::unique_lock<std::mutex> g(m_readyLock);
            m_ready.wait_for(g, std::chrono::seconds(20), [this] { return m_readyFlag; });
        }
        if (!m_initOk)
        {
            if (err) *err = m_initErr.empty()
                ? FormatW(L"%s did not answer within fifteen seconds.", m_url.c_str())
                : m_initErr;
            Stop();
            return false;
        }
        return true;
    }

    void Stop() override
    {
        m_stop = true;
        if (m_thread.joinable()) m_thread.join();
    }

private:
    void SignalReady()
    {
        {
            std::lock_guard<std::mutex> g(m_readyLock);
            m_readyFlag = true;
        }
        m_ready.notify_all();
    }

    void ThreadMain()
    {
        m_ring.PrimeSilence(m_prime);

        bool first = true;
        while (!m_stop.load())
        {
            std::wstring err;
            HttpSource http(&m_stop);
            std::unique_ptr<Decoder> dec = Connect(http, &err);

            if (first)
            {
                // Only the first attempt decides whether the session starts.
                {
                    std::lock_guard<std::mutex> g(m_readyLock);
                    m_initOk = (dec != nullptr);
                    m_initErr = err;
                }
                SignalReady();
                first = false;
                if (!dec && !m_reconnect) break;
            }
            else if (!dec && !m_stop.load())
            {
                LogError(FormatW(L"%s could not be reached: %s", m_url.c_str(),
                                 err.empty() ? L"no reason given." : err.c_str()));
            }

            if (dec)
            {
                Pump(*dec);
                // A stream that drops is worth a line in the log: it is the
                // only trace of why there was a gap at three in the morning.
                const std::wstring why = http.EndReason();
                if (!m_stop.load() && !why.empty())
                    LogError(FormatW(L"%s dropped: %s", m_url.c_str(), why.c_str()));
            }
            dec.reset();
            http.Close();
            if (m_stop.load() || !m_reconnect) break;

            if (!SleepUnlessStopped(m_stop, m_retry * 1000)) break;
        }

        if (first) SignalReady();   // stopped before even the first attempt
    }

    // Reads the first bytes and picks the decoder from what is actually there.
    std::unique_ptr<Decoder> Connect(HttpSource& http, std::wstring* err)
    {
        if (!http.Open(m_url, err)) return nullptr;

        std::vector<char> sniff;
        sniff.reserve(4096);
        char buf[1024];
        while (sniff.size() < 64)
        {
            int got = http.Read(buf, sizeof(buf));
            if (got <= 0) break;
            sniff.insert(sniff.end(), buf, buf + got);
        }

        const bool ogg = sniff.size() >= 4 && memcmp(sniff.data(), "OggS", 4) == 0;
        if (ogg)
        {
            // The codec is named in the first page: Vorbis identifies itself
            // with a 0x01 packet type, Opus with "OpusHead".
            const char head[] = "OpusHead";
            const bool opus = sniff.end() !=
                std::search(sniff.begin(), sniff.end(), head, head + 8);
            if (opus)
            {
                std::unique_ptr<OpusDecoder> d(new OpusDecoder(&http, m_rate));
                if (!d->Start(sniff, err)) return nullptr;
                return std::unique_ptr<Decoder>(d.release());
            }
            std::unique_ptr<VorbisDecoder> d(new VorbisDecoder(&http, m_rate));
            if (!d->Start(sniff, err)) return nullptr;
            return std::unique_ptr<Decoder>(d.release());
        }

        // Not Ogg, so AudioToolbox can have it, through the same connection.
        std::unique_ptr<AtDecoder> d(new AtDecoder(&http, m_rate));
        if (!d->Start(sniff, err)) return nullptr;
        return std::unique_ptr<Decoder>(d.release());
    }

    void Pump(Decoder& dec)
    {
        std::vector<float> out;
        while (!m_stop.load())
        {
            int frames = dec.Read(out);
            if (frames == kFailed || frames == kEnded) return;   // caller reconnects
            if (frames == kNothingYet) { SleepMs(5); continue; }

            NotePacket((unsigned)frames);

            // A live stream paces itself, but a file over HTTP arrives as fast
            // as the link allows and would fill the ring in seconds. So it is
            // written a slice at a time, waiting for the mixer to take what is
            // already there.
            //
            // Waiting at the working depth rather than the ceiling matters: at
            // the ceiling, every burst that reaches it is discarded before the
            // throttle ever engages. Slicing matters for the same reason - a
            // decoder can hand back a whole second at once, which is more than
            // the headroom, and the wait between whole buffers would be too
            // late to help.
            const size_t slice = m_prime / 4 ? m_prime / 4 : 1;
            size_t at = 0;
            while (at < (size_t)frames && !m_stop.load())
            {
                while (!m_stop.load() && m_ring.Count() > m_prime) SleepMs(10);
                if (m_stop.load()) return;

                size_t take = (size_t)frames - at;
                if (take > slice) take = slice;
                m_ring.Write(out.data() + at * kChannels, take);
                at += take;
            }
        }
    }

    std::wstring m_url;
    bool m_reconnect;
    int m_retry;

    std::mutex m_readyLock;
    std::condition_variable m_ready;
    bool m_readyFlag = false;
    bool m_initOk = false;
    std::wstring m_initErr;
};

}   // namespace

std::unique_ptr<CaptureSource> MakeStreamCapture(const std::wstring& url, int bufferMs,
                                                 bool reconnect, int retrySeconds,
                                                 int rate)
{
    if (bufferMs < 200) bufferMs = 200;
    if (bufferMs > 10000) bufferMs = 10000;
    return std::unique_ptr<CaptureSource>(
        new StreamCapture(url, bufferMs, reconnect, retrySeconds, rate));
}
