// The stream block, fed by the recorder: a 1 kHz tone is recorded in each
// format the stream block decodes, the files are served over HTTP from a tiny
// server inside this process bound to 127.0.0.1, and each is played through
// MakeStreamCapture exactly as the mixer would - Read() a period at a time, at
// real-time pace. The tone has to come out at 1000 Hz with no dropouts, which
// also proves the throttle: the server sends as fast as the loopback allows,
// and without the capture waiting on the mixer the ring would overflow.
//
// Nothing leaves the machine and no audio device is opened.
#include "harness.h"
#include "audiocheck.h"
#include "audio/audio.h"
#include "util.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <map>
#include <mutex>
#include <thread>

using namespace audiocheck;

static std::wstring g_root;

// ---------------------------------------------------------------------------
// A file server just big enough for this: GET only, one file per path, sent
// whole and as fast as the socket takes it, then the connection is closed.
// ---------------------------------------------------------------------------
class TinyServer
{
public:
    struct Item { std::string body; std::string type; };

    bool Start()
    {
        m_fd = socket(AF_INET, SOCK_STREAM, 0);
        if (m_fd < 0) return false;
        int one = 1;
        setsockopt(m_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        sockaddr_in a{};
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        a.sin_port = 0;
        if (bind(m_fd, (sockaddr*)&a, sizeof(a)) != 0 || listen(m_fd, 16) != 0) return false;
        socklen_t len = sizeof(a);
        getsockname(m_fd, (sockaddr*)&a, &len);
        m_port = ntohs(a.sin_port);
        m_thread = std::thread([this] { Loop(); });
        return true;
    }

    void Stop()
    {
        m_stop = true;
        if (m_thread.joinable()) m_thread.join();
        for (std::thread& t : m_conns) if (t.joinable()) t.join();
        if (m_fd >= 0) close(m_fd);
    }

    void Add(const std::string& path, std::string body, const std::string& type)
    {
        std::lock_guard<std::mutex> g(m_lock);
        m_items[path] = Item{ std::move(body), type };
    }

    std::wstring Url(const std::string& path) const
    {
        return Wide("http://127.0.0.1:" + std::to_string(m_port) + path);
    }

private:
    void Loop()
    {
        while (!m_stop)
        {
            pollfd p{ m_fd, POLLIN, 0 };
            if (poll(&p, 1, 100) <= 0) continue;
            int c = accept(m_fd, nullptr, nullptr);
            if (c < 0) continue;
            int one = 1;
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
            m_conns.emplace_back([this, c] { Serve(c); });
        }
    }

    void Serve(int c)
    {
        std::string req;
        char buf[2048];
        while (req.find("\r\n\r\n") == std::string::npos && req.size() < 16384)
        {
            ssize_t n = recv(c, buf, sizeof(buf), 0);
            if (n <= 0) { close(c); return; }
            req.append(buf, (size_t)n);
        }
        std::string path;
        const size_t sp = req.find(' ');
        if (sp != std::string::npos)
            path = req.substr(sp + 1, req.find(' ', sp + 1) - sp - 1);

        Item item;
        bool found = false;
        {
            std::lock_guard<std::mutex> g(m_lock);
            auto it = m_items.find(path);
            if (it != m_items.end()) { item = it->second; found = true; }
        }
        std::string head = found
            ? "HTTP/1.1 200 OK\r\nContent-Type: " + item.type +
              "\r\nContent-Length: " + std::to_string(item.body.size()) +
              "\r\nConnection: close\r\n\r\n"
            : std::string("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        std::string all = head + item.body;
        size_t at = 0;
        while (at < all.size() && !m_stop)
        {
            pollfd p{ c, POLLOUT, 0 };
            if (poll(&p, 1, 100) <= 0) continue;
            ssize_t n = send(c, all.data() + at, all.size() - at, 0);
            if (n <= 0) break;
            at += (size_t)n;
        }
        close(c);
    }

    int m_fd = -1;
    int m_port = 0;
    std::atomic<bool> m_stop{ false };
    std::thread m_thread;
    std::vector<std::thread> m_conns;
    std::mutex m_lock;
    std::map<std::string, Item> m_items;
};

static std::string Slurp(const std::wstring& path)
{
    std::string out;
    FILE* f = WFopen(path, "rb");
    if (!f) return out;
    char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) out.append(buf, n);
    fclose(f);
    return out;
}

// Records `seconds` of 1 kHz through the recorder, as a Buffer block's save
// does: straight into a Recorder.
static std::wstring Record(RecFormat fmt, int fileRate, int kbps, double seconds,
                           const std::wstring& name)
{
    const std::wstring path = g_root + name + L"." + RecFormatExt(fmt);
    std::unique_ptr<Recorder> r = MakeRecorder(fmt);
    std::wstring err;
    RecordFormat f = RecFileFormatFor(fmt, fileRate, 16, kbps, 48000);
    if (!r->Start(path, f, &err))
    {
        std::fprintf(stderr, "could not record %s: %s\n", Utf8(path).c_str(), Utf8(err).c_str());
        return std::wstring();
    }
    double phase = 0;
    std::vector<float> all = Sine(48000, 1000, seconds, 0.5, &phase);
    for (size_t at = 0; at < all.size() / 2; at += 480)
        r->Write(all.data() + at * 2, std::min<size_t>(480, all.size() / 2 - at));
    r->Stop();
    return path;
}

// AAC as an Icecast server sends it: ADTS frames, no container. Written by
// ExtAudioFile, which is the only thing here that writes ADTS.
static std::wstring RecordAdts(double seconds)
{
    const std::wstring path = g_root + L"tone.aac";
    const std::string u8 = Utf8(path);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        nullptr, (const UInt8*)u8.data(), (CFIndex)u8.size(), false);
    AudioStreamBasicDescription aac{};
    aac.mSampleRate = 44100;
    aac.mFormatID = kAudioFormatMPEG4AAC;
    aac.mChannelsPerFrame = 2;
    ExtAudioFileRef f = nullptr;
    OSStatus st = ExtAudioFileCreateWithURL(url, kAudioFileAAC_ADTSType, &aac, nullptr,
                                            kAudioFileFlags_EraseFile, &f);
    CFRelease(url);
    if (st != noErr) return std::wstring();
    AudioStreamBasicDescription client{};
    client.mSampleRate = 44100;
    client.mFormatID = kAudioFormatLinearPCM;
    client.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    client.mChannelsPerFrame = 2;
    client.mBitsPerChannel = 32;
    client.mBytesPerFrame = 8;
    client.mFramesPerPacket = 1;
    client.mBytesPerPacket = 8;
    ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof(client), &client);
    double phase = 0;
    std::vector<float> all = Sine(44100, 1000, seconds, 0.5, &phase);
    AudioBufferList abl{};
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = 2;
    abl.mBuffers[0].mDataByteSize = (UInt32)(all.size() * sizeof(float));
    abl.mBuffers[0].mData = all.data();
    ExtAudioFileWrite(f, (UInt32)(all.size() / 2), &abl);
    ExtAudioFileDispose(f);
    return path;
}

// Plays a URL through the stream capture for `seconds`, reading 10 ms at a
// time on a real-time clock as an output device would, and returns the left
// channel. `glitches` is the capture's own count of discontinuities.
static std::vector<float> Play(const std::wstring& url, double seconds, bool reconnect,
                               unsigned* glitches, std::wstring* err)
{
    const int rate = 48000;
    std::vector<float> left;
    std::unique_ptr<CaptureSource> cap = MakeStreamCapture(url, 300, reconnect, 1, rate);
    if (!cap->Start(err)) return left;
    // The engine flushes every capture once the graph is built, so the stream
    // starts at its cushion rather than at whatever piled up meanwhile.
    cap->Resync();

    const size_t period = rate / 100;
    std::vector<float> buf(period * kChannels);
    auto next = std::chrono::steady_clock::now();
    const size_t total = (size_t)(seconds * 100);
    for (size_t i = 0; i < total; ++i)
    {
        next += std::chrono::milliseconds(10);
        std::this_thread::sleep_until(next);
        cap->Read(buf.data(), period);
        for (size_t k = 0; k < period; ++k) left.push_back(buf[k * kChannels]);
    }
    if (glitches) *glitches = cap->Glitches();
    cap->Stop();
    return left;
}

// The tone, continuous from its first arrival to the end of the run: 1000 Hz,
// and no 10 ms stretch of it fallen away.
static void CheckTone(const char* what, const std::vector<float>& x, unsigned glitches,
                      double minSeconds)
{
    const int rate = 48000;
    size_t onset = 0;
    while (onset < x.size() && std::fabs(x[onset]) < 0.05f) ++onset;
    const double heard = (double)(x.size() - onset) / rate;
    CHECK(heard >= minSeconds);

    double hz = 0;
    if (x.size() > onset + (size_t)rate * 3 / 2)
        hz = DominantHz(x.data() + onset + rate / 4, (size_t)rate, rate);
    CHECK_NEAR(hz, 1000.0, 10.0);

    // Every 10 ms window after the first 50 ms, to the end of the run.
    double worst = 1.0;
    const size_t win = rate / 100;
    for (size_t at = onset + rate / 20; at + win <= x.size(); at += win)
        worst = std::min(worst, Rms(x.data() + at, win));
    CHECK(worst > 0.30);
    CHECK(glitches == 0);
    std::printf("  %-26s %.0f Hz, %.2f s of tone, quietest 10 ms at %.3f RMS, %u glitches\n",
                what, hz, heard, worst, glitches);
}

void RunTests()
{
    g_root = TempDir() + FormatW(L"fastroute-stream-%lu/", (unsigned long)SelfPid());
    MakeDirs(g_root);

    TinyServer srv;
    CHECK(srv.Start());

    // Files at 44100, so the stream's own rate conversion to the session's
    // 48000 is part of what is checked; Opus is 48000 whatever it is given.
    struct Case { const char* what; std::string path; std::wstring file; std::string type; };
    std::vector<Case> cases = {
        { "Ogg Vorbis", "/tone.ogg",  Record(RecFormat::Ogg,  44100, 160, 4.5, L"tone"), "audio/ogg" },
        { "Opus",       "/tone.opus", Record(RecFormat::Opus, 48000, 128, 4.5, L"tone"), "audio/ogg" },
        { "MP3",        "/tone.mp3",  Record(RecFormat::Mp3,  44100, 192, 4.5, L"tone"), "audio/mpeg" },
        { "AAC (ADTS)", "/tone.aac",  RecordAdts(4.5),                                   "audio/aac" },
        { "FLAC",       "/tone.flac", Record(RecFormat::Flac, 44100, 0,   4.5, L"tone"), "audio/flac" },
        { "AAC (M4A)",  "/tone.m4a",  Record(RecFormat::Aac,  44100, 192, 4.5, L"tone"), "audio/mp4" },
    };
    for (Case& c : cases)
    {
        CHECK(!c.file.empty());
        srv.Add(c.path, Slurp(c.file), c.type);
    }
    // The decoder is chosen by the bytes: an MP3 at an address with no
    // extension, served as something it is not, still plays.
    srv.Add("/live", Slurp(cases[2].file), "application/octet-stream");
    srv.Add("/vorbis-live", Slurp(cases[0].file), "audio/mpeg");
    srv.Add("/text", "this is not audio, it is a web page about audio\n", "text/html");

    std::printf("Streams, 300 ms buffer, read at real time:\n");
    for (const Case& c : cases)
    {
        unsigned glitches = 99;
        std::wstring err;
        std::vector<float> x = Play(srv.Url(c.path), 3.5, false, &glitches, &err);
        CHECK(!x.empty());
        if (x.empty())
        {
            std::fprintf(stderr, "  %s: %s\n", c.what, Utf8(err).c_str());
            continue;
        }
        CheckTone(c.what, x, glitches, 3.0);
    }
    {
        unsigned glitches = 99;
        std::wstring err;
        std::vector<float> x = Play(srv.Url("/live"), 2.5, false, &glitches, &err);
        CHECK(!x.empty());
        if (!x.empty()) CheckTone("MP3, no extension", x, glitches, 2.0);
        x = Play(srv.Url("/vorbis-live"), 2.5, false, &glitches, &err);
        CHECK(!x.empty());
        if (!x.empty()) CheckTone("Vorbis labelled MP3", x, glitches, 2.0);
    }

    // Refusals arrive as reasons.
    {
        std::wstring err;
        std::unique_ptr<CaptureSource> cap = MakeStreamCapture(srv.Url("/missing"), 300,
                                                               false, 1, 48000);
        CHECK(!cap->Start(&err));
        CHECK(err.find(L"404") != std::wstring::npos);
        std::printf("  404: %s\n", Utf8(err).c_str());

        err.clear();
        cap = MakeStreamCapture(srv.Url("/text"), 300, false, 1, 48000);
        CHECK(!cap->Start(&err));
        CHECK(!err.empty());
        std::printf("  text: %s\n", Utf8(err).c_str());

        err.clear();
        cap = MakeStreamCapture(L"ftp://127.0.0.1/x", 300, false, 1, 48000);
        CHECK(!cap->Start(&err));
        CHECK(!err.empty());
    }

    // Reconnect: a one second file ends, the capture waits its second and
    // comes back for more.
    {
        srv.Add("/short.ogg", Slurp(Record(RecFormat::Ogg, 48000, 128, 1.0, L"short")),
                "audio/ogg");
        std::wstring err;
        unsigned glitches = 0;
        std::vector<float> x = Play(srv.Url("/short.ogg"), 4.0, true, &glitches, &err);
        CHECK(x.size() == 4 * 48000);
        // Count the separate bursts of tone: the file once, then again after
        // the reconnect.
        int bursts = 0;
        bool in = false;
        const size_t win = 480;
        for (size_t at = 0; at + win <= x.size(); at += win)
        {
            const bool loud = Rms(x.data() + at, win) > 0.2;
            if (loud && !in) ++bursts;
            in = loud;
        }
        CHECK(bursts >= 2);
        std::printf("  reconnect: %d bursts of tone in 4 s of a 1 s file\n", bursts);
    }

    srv.Stop();
    for (const LogEntry& e : ErrorLogEntries())
        std::printf("  log: %s\n", Utf8(e.text).c_str());
    if (!getenv("FR_KEEP"))
    {
        const std::string cmd = "rm -rf '" + Utf8(g_root) + "'";
        if (system(cmd.c_str()) != 0) std::fprintf(stderr, "could not remove %s\n", cmd.c_str());
    }
}
