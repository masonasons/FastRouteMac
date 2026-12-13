// The network layer: the two wire formats against their specifications, the
// hop limits, the refusals, a tone through Net Send and Net Receive on every
// codec and both protocols, the receiver asking a sender for its audio, and
// the jitter buffer mistreated on purpose.
//
// Nothing leaves this machine. net::SetLoopbackOnly is on for the whole run:
// every send to anything outside 127.0.0.0/8 fails as if there were no
// network, and no multicast group is joined, so the senders' beacons and the
// receivers' discovery listener go nowhere. Every link here is unicast to
// 127.0.0.1, which is also why macOS has nothing to ask about local network
// access. (The Windows harness sent over a group with a hop limit of zero;
// a group join is exactly what this one avoids.)
#include "harness.h"
#include "audio/net.h"
#include "audio/netcodec.h"
#include "model.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <thread>
#include <vector>

using namespace net;

namespace {

const double kPi = 3.14159265358979323846;
const int kRate = 48000;

// A port nothing is using just now, found by asking the system for one.
uint16_t FreePort()
{
    Udp u;
    if (!u.Open(nullptr) || !u.Bind(0, false, nullptr)) return 0;
    return u.LocalPort();
}

bool Contains(const std::wstring& hay, const wchar_t* needle)
{
    return hay.find(needle) != std::wstring::npos;
}

// ---------------------------------------------------------------------------
// The wire formats
// ---------------------------------------------------------------------------

void TestVbanHeader()
{
    // Written out by hand from VB-Audio's VBAN specification, not produced by
    // PackHeader: a pack and a parse that are wrong in the same way agree
    // with each other perfectly.
    //
    //   'V' 'B' 'A' 'N'
    //   format_SR   sub protocol in bits 5-7 | rate index in bits 0-4
    //   format_nbs  frames - 1
    //   format_nbc  channels - 1
    //   format_bit  codec in bits 4-7 | data type in bits 0-2
    //   streamname  16 bytes, null padded
    //   nuFrame     32 bit counter, little endian
    {
        const unsigned char want[28] = {
            'V', 'B', 'A', 'N',
            0x03,                   // audio (0x00) | 48000 Hz (index 3)
            0xFF,                   // 256 frames
            0x01,                   // 2 channels
            0x01,                   // PCM (0x00) | INT16 (0x01)
            'S', 't', 'r', 'e', 'a', 'm', '1', 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0x78, 0x56, 0x34, 0x12, // 0x12345678
        };
        vban::Header h;
        h.protocol = vban::PROTOCOL_AUDIO;
        h.rateIndex = (uint8_t)vban::RateIndex(48000);
        h.frames = 256;
        h.channels = 2;
        h.datatype = vban::DATATYPE_INT16;
        h.codec = vban::CODEC_PCM;
        h.name = L"Stream1";
        h.counter = 0x12345678u;
        unsigned char got[28];
        memset(got, 0xAA, sizeof(got));
        vban::PackHeader(h, got);
        CHECK(memcmp(got, want, 28) == 0);

        vban::Header back;
        CHECK(vban::ParseHeader(want, 28, &back));
        CHECK(back.protocol == vban::PROTOCOL_AUDIO);
        CHECK(back.rateIndex == 3);
        CHECK(back.frames == 256);
        CHECK(back.channels == 2);
        CHECK(back.datatype == vban::DATATYPE_INT16);
        CHECK(back.codec == vban::CODEC_PCM);
        CHECK_EQ_W(back.name, L"Stream1");
        CHECK(back.counter == 0x12345678u);
    }
    {
        // 44.1 kHz on the text sub protocol, one frame of one channel, 24 bit:
        // every field at a value that would show a misplaced bit.
        const unsigned char want[28] = {
            'V', 'B', 'A', 'N',
            0x50,                   // text (0x40) | 44100 Hz (index 16)
            0x00,                   // 1 frame
            0x00,                   // 1 channel
            0x02,                   // PCM | INT24
            'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 0,
            0x01, 0x00, 0x00, 0x00,
        };
        vban::Header h;
        h.protocol = vban::PROTOCOL_TXT;
        h.rateIndex = (uint8_t)vban::RateIndex(44100);
        h.frames = 1;
        h.channels = 1;
        h.datatype = vban::DATATYPE_INT24;
        // Sixteen bytes on the wire, and the last is always the terminator.
        h.name = L"abcdefghijklmnopqrstuvwxyz";
        h.counter = 1;
        unsigned char got[28];
        vban::PackHeader(h, got);
        CHECK(memcmp(got, want, 28) == 0);
    }
    {
        // An identification request: the service sub protocol, with the
        // count fields reused as service type and function.
        vban::Header h;
        h.protocol = vban::PROTOCOL_SERVICE;
        h.rateIndex = 0;
        h.frames = vban::SERVICE_IDENTIFICATION + 1;
        h.channels = vban::FNCT_REPLY + 1;
        h.datatype = 0;
        h.codec = 0;
        h.name = L"FastRoute";
        h.counter = 7;
        unsigned char got[28];
        vban::PackHeader(h, got);
        CHECK(got[4] == 0x60);
        CHECK(got[5] == 0x00);
        CHECK(got[6] == 0x80);
        CHECK(got[7] == 0x00);
    }

    // The rate table, and a rate it does not have.
    CHECK(vban::RateIndex(6000) == 0);
    CHECK(vban::RateIndex(48000) == 3);
    CHECK(vban::RateIndex(44100) == 16);
    CHECK(vban::RateIndex(705600) == 20);
    CHECK(vban::RateIndex(23000) == -1);
    CHECK(vban::RateAt(16) == 44100);
    CHECK(vban::RateAt(21) == 0);

    CHECK(!vban::ParseHeader((const unsigned char*)"VBAX0000", 8, nullptr));
}

void TestPing0()
{
    // The size matters more than any field: a host only answers a request
    // whose PING0 is present, even when every field of it is zero.
    CHECK(vban::kPing0Bytes == 676);

    vban::Ping0 p;
    p.bitType = vban::PING_TYPE_RECEPTOR;
    p.bitFeature = vban::PING_FEATURE_AUDIO;
    p.preferredRate = 48000;
    p.minRate = 8000;
    p.maxRate = 96000;
    p.version[0] = 1;
    p.version[3] = 9;
    p.deviceName = L"Desk mic";
    p.manufacturer = L"Maker";
    p.application = L"App";
    p.hostName = L"studio";
    p.userName = L"Zoë";
    p.userComment = L"été 中";

    // A guard after the structure: a pack that writes one byte too many
    // would be writing into the next packet.
    unsigned char buf[vban::kPing0Bytes + 16];
    memset(buf, 0xAA, sizeof(buf));
    vban::PackPing0(p, buf);
    bool guard = true;
    for (int i = vban::kPing0Bytes; i < (int)sizeof(buf); ++i) guard = guard && buf[i] == 0xAA;
    CHECK(guard);

    // The fixed offsets from the specification.
    CHECK(buf[0] == 1 && buf[1] == 0 && buf[2] == 0 && buf[3] == 0);
    CHECK(buf[12] == 0x80 && buf[13] == 0xBB);               // 48000
    CHECK(buf[28] == 1 && buf[31] == 9);                       // version
    CHECK(buf[48] == 'E' && buf[49] == 'N' && buf[50] == 0);   // language
    CHECK(memcmp(buf + 164, "Desk mic", 9) == 0);              // device name
    CHECK(memcmp(buf + 228, "Maker", 6) == 0);                 // manufacturer
    CHECK(memcmp(buf + 292, "App", 4) == 0);                   // application
    CHECK(memcmp(buf + 356, "studio", 7) == 0);                // host name
    CHECK(memcmp(buf + 420, "Zo\xc3\xab", 5) == 0);            // user name, UTF-8

    vban::Ping0 back;
    CHECK(vban::ParsePing0(buf, vban::kPing0Bytes, &back));
    CHECK(back.bitType == p.bitType);
    CHECK(back.preferredRate == 48000);
    CHECK(back.minRate == 8000 && back.maxRate == 96000);
    CHECK(back.version[0] == 1 && back.version[3] == 9);
    CHECK_EQ_W(back.deviceName, L"Desk mic");
    CHECK_EQ_W(back.manufacturer, L"Maker");
    CHECK_EQ_W(back.application, L"App");
    CHECK_EQ_W(back.hostName, L"studio");
    CHECK_EQ_W(back.userName, p.userName);
    CHECK_EQ_W(back.userComment, p.userComment);
    CHECK(!vban::ParsePing0(buf, vban::kPing0Bytes - 1, &back));

    // FastRoute's own answer names itself.
    const vban::Ping0 me = vban::OurPing0();
    CHECK_EQ_W(me.application, L"FastRoute");
    CHECK(!me.hostName.empty());
}

void TestOwnFormats()
{
    {
        Beacon b;
        b.streamId = 0xDEADBEEFu;
        b.group = kDataGroup;
        b.port = 6000;
        b.codec = NC_OPUS;
        b.channels = 2;
        b.rate = 44100;
        b.packetFrames = 960;
        b.name = L"Desk mic";
        b.host = L"STUDIO";
        unsigned char buf[kBeaconBytes];
        PackBeacon(b, buf);
        CHECK(memcmp(buf, "FRNB", 4) == 0);
        CHECK(buf[4] == 1);                              // version
        CHECK(buf[8] == 0xEF && buf[11] == 0xDE);        // stream id, little endian
        Beacon back;
        CHECK(ParseBeacon(buf, kBeaconBytes, &back));
        CHECK(back.streamId == b.streamId);
        CHECK(back.group == b.group);
        CHECK(back.port == 6000);
        CHECK(back.codec == NC_OPUS);
        CHECK(back.channels == 2);
        CHECK(back.rate == 44100);
        CHECK(back.packetFrames == 960);
        CHECK_EQ_W(back.name, L"Desk mic");
        CHECK_EQ_W(back.host, L"STUDIO");
        CHECK(!ParseBeacon(buf, kBeaconBytes - 1, &back));
        buf[4] = 2;                                      // a future version
        CHECK(!ParseBeacon(buf, kBeaconBytes, &back));
    }
    {
        Subscribe s;
        s.wantStreamId = 42;
        s.name = L"Desk mic";
        s.wantBeacon = true;
        unsigned char buf[kSubscribeBytes];
        PackSubscribe(s, buf);
        CHECK(memcmp(buf, "FRNS", 4) == 0);
        Subscribe back;
        CHECK(ParseSubscribe(buf, kSubscribeBytes, &back));
        CHECK(back.wantStreamId == 42);
        CHECK_EQ_W(back.name, L"Desk mic");
        CHECK(back.wantBeacon);
        s.wantBeacon = false;
        PackSubscribe(s, buf);
        CHECK(ParseSubscribe(buf, kSubscribeBytes, &back) && !back.wantBeacon);
    }
    {
        DataHeader h;
        h.codec = NC_FLAC;
        h.channels = 2;
        h.rate = 96000;
        h.streamId = 99;
        h.seq = 123456;
        h.frames = 0x0102030405060708ull;
        h.frameCount = 480;
        h.payloadBytes = 100;
        unsigned char buf[kDataHeaderBytes + 100] = {};
        PackDataHeader(h, buf);
        CHECK(memcmp(buf, "FRND", 4) == 0);
        CHECK(buf[20] == 0x08 && buf[27] == 0x01);       // frames, little endian
        DataHeader back;
        CHECK(ParseDataHeader(buf, (int)sizeof(buf), &back));
        CHECK(back.codec == NC_FLAC && back.rate == 96000 && back.streamId == 99);
        CHECK(back.seq == 123456 && back.frames == h.frames);
        CHECK(back.frameCount == 480 && back.payloadBytes == 100);
        // A header that claims more payload than arrived is refused.
        CHECK(!ParseDataHeader(buf, kDataHeaderBytes + 99, &back));
    }

    // The same stream id tomorrow, and never zero.
    CHECK(StreamIdFor(L"STUDIO", L"Desk mic") == StreamIdFor(L"studio", L"Desk mic"));
    CHECK(StreamIdFor(L"STUDIO", L"Desk mic") != StreamIdFor(L"STUDIO", L"Desk mic 2"));
    CHECK(StreamIdFor(L"", L"") != 0);
}

// ---------------------------------------------------------------------------
// Sockets
// ---------------------------------------------------------------------------

void TestHopLimits()
{
    // The two hop limits are separate. A block sending to a named host once
    // inherited the limit meant for keeping a group on the subnet, and one hop
    // does not survive the first router.
    Udp u;
    CHECK(u.Open(nullptr));
    const int unicast = u.UnicastTtl();
    CHECK(unicast > 1);
    CHECK(u.SetMulticastTtl(1));
    CHECK(u.MulticastTtl() == 1);
    CHECK(u.UnicastTtl() == unicast);
    CHECK(u.SetMulticastTtl(0));
    CHECK(u.MulticastTtl() == 0);
    CHECK(u.UnicastTtl() == unicast);
    CHECK(u.SetMulticastLoopback(true));

    // Several sockets share one port, as several blocks do.
    const uint16_t port = FreePort();
    Udp a, b;
    CHECK(a.Open(nullptr) && a.Bind(port, true, nullptr));
    CHECK(b.Open(nullptr) && b.Bind(port, true, nullptr));
    CHECK(a.LocalPort() == port && b.LocalPort() == port);

    // A timeout with nothing waiting is zero, not a failure.
    unsigned char buf[16];
    CHECK(a.Recv(buf, sizeof(buf), 20, nullptr, nullptr) == 0);

    // Unicast to this machine arrives, with where it came from.
    Udp tx;
    CHECK(tx.Open(nullptr) && tx.Bind(0, false, nullptr));
    Udp rx;
    CHECK(rx.Open(nullptr) && rx.Bind(0, false, nullptr));
    CHECK(tx.Send("hello", 5, 0x7F000001u, rx.LocalPort()) == 5);
    uint32_t from = 0;
    uint16_t fromPort = 0;
    CHECK(rx.Recv(buf, sizeof(buf), 1000, &from, &fromPort) == 5);
    CHECK(memcmp(buf, "hello", 5) == 0);
    CHECK(from == 0x7F000001u && fromPort == tx.LocalPort());

    // And while the harness keeps everything here, nothing else goes out.
    CHECK(tx.Send("x", 1, 0xC0A80001u, 9) < 0);
    CHECK(tx.Send("x", 1, kBeaconGroup, kBeaconPort) < 0);
    std::wstring err;
    CHECK(!rx.JoinGroup(kDataGroup, &err) && !err.empty());
    CHECK(!rx.JoinGroup(0x7F000001u, &err));

    // getifaddrs: no loopback, no zero.
    for (uint32_t a4 : LocalAddresses()) CHECK(a4 != 0 && (a4 >> 24) != 127);
    CHECK(!HostName().empty());
}

void TestAddresses()
{
    uint32_t v4 = 0;
    uint16_t port = 0;
    std::wstring err;
    CHECK(ParseHost(L" 192.168.1.40 ", 6982, &v4, &port, &err));
    CHECK(v4 == 0xC0A80128u && port == 6982);
    CHECK(ParseHost(L"10.0.0.1:6000", 6982, &v4, &port, &err));
    CHECK(v4 == 0x0A000001u && port == 6000);
    CHECK(!ParseHost(L"10.0.0.1:99999", 6982, &v4, &port, &err) && !err.empty());
    CHECK(!ParseHost(L"", 6982, &v4, &port, &err));
    CHECK_EQ_W(AddrText(0xC0A80128u, 6982), L"192.168.1.40:6982");
    CHECK(IsMulticast(kDataGroup) && !IsMulticast(0x7F000001u));
}

void TestRefusals()
{
    // Every way a block can be unusable says why rather than failing quietly.
    Settings s;
    std::wstring err;

    Block noName;
    noName.netMode = NM_UNICAST;
    CHECK(!Resolve(noName, true, &s, &err) && Contains(err, L"no stream name"));

    Block notGroup;
    notGroup.netMode = NM_MULTICAST;
    notGroup.netStreamName = L"x";
    notGroup.netAddress = L"192.168.1.40";
    err.clear();
    CHECK(!Resolve(notGroup, true, &s, &err) && Contains(err, L"not a group"));

    Block badPort;
    badPort.netStreamName = L"x";
    badPort.netAddress = L"192.168.1.40:0";
    badPort.netMode = NM_UNICAST;
    err.clear();
    CHECK(!Resolve(badPort, true, &s, &err) && !err.empty());

    Block vbanRate;
    vbanRate.netProtocol = NP_VBAN;
    vbanRate.netMode = NM_UNICAST;
    vbanRate.netAddress = L"127.0.0.1";
    vbanRate.netStreamName = L"x";
    std::unique_ptr<NetSink> tx = MakeNetSink();
    err.clear();
    CHECK(!tx->Start(vbanRate, 23000, &err) && Contains(err, L"23000"));

    // VBAN asked for Opus sends PCM, and its name is cut to fifteen.
    Block vb;
    vb.netProtocol = NP_VBAN;
    vb.netMode = NM_UNICAST;
    vb.netCodec = NC_OPUS;
    vb.netStreamName = L"a very long stream name";
    CHECK(Resolve(vb, true, &s, &err));
    CHECK(s.codec == NC_PCM16 && s.name.size() == 15 && s.port == vban::kPort);
}

// ---------------------------------------------------------------------------
// A tone through the pair
// ---------------------------------------------------------------------------

struct Level
{
    double peak = 0.0;
    double db = -200.0;          // the sine's level, from its RMS
    unsigned long long frames = 0;
    // Whether the receiver's drift correction was resampling. It engages only
    // after the stream has broken continuity several times, which a slow
    // shared CI runner can cause; its interpolator then softens a 1 kHz tone
    // by a few thousandths of a dB, which is the resampler and not the codec.
    bool resampled = false;
};

// The level a lossless codec must hand back to: exact, unless the drift
// correction was engaged, when its interpolation is allowed for too.
static double LosslessTolerance(const Level& l) { return l.resampled ? 0.01 : 0.001; }

// Sends a 1 kHz sine at half scale (-6.021 dB) through `tx` for `seconds`,
// reading `rx` in step, as a device period would. The level is measured over
// the last second, by which time the stream has long been flowing.
Level RunTone(NetSink* tx, CaptureSource* rx, double seconds)
{
    const int period = kRate / 100;                     // 10 ms
    const int periods = (int)(seconds * 100);
    std::vector<float> in((size_t)period * kChannels), out((size_t)period * kChannels);
    std::vector<float> got;
    got.reserve((size_t)periods * period * kChannels);

    long long n = 0;
    auto next = std::chrono::steady_clock::now();
    for (int p = 0; p < periods; ++p)
    {
        for (int i = 0; i < period; ++i, ++n)
        {
            const float v = (float)(0.5 * std::sin(2.0 * kPi * (double)(n % 48) / 48.0));
            in[(size_t)i * 2] = v;
            in[(size_t)i * 2 + 1] = v;
        }
        tx->Write(in.data(), (size_t)period);
        next += std::chrono::milliseconds(10);
        std::this_thread::sleep_until(next);
        rx->Read(out.data(), (size_t)period);
        got.insert(got.end(), out.begin(), out.end());
    }

    Level l;
    const size_t last = (size_t)kRate;                   // one second
    if (got.size() / kChannels < last) return l;
    const size_t start = got.size() / kChannels - last;
    // What this measures is whether a codec hands the level back intact - not
    // the machine's timing. The loop above is paced by sleep_until, and on a
    // shared CI runner a late wake-up now and then leaves the receiver dry for
    // a moment, which it fills with silence: correct behaviour, but it pulls
    // the RMS down and reads as a codec losing level. So a run of exact zeros
    // longer than a tone sample ever is (a 1 kHz sine at 48 kHz passes through
    // zero once, not for a millisecond) is a dropout and is left out of the
    // measurement, and counted instead.
    const size_t kGap = 48;
    std::vector<bool> skip(last, false);
    for (size_t i = 0; i < last; )
    {
        size_t j = i;
        while (j < last && got[(start + j) * 2] == 0.0f) ++j;
        if (j - i >= kGap) for (size_t k = i; k < j; ++k) skip[k] = true;
        i = (j == i) ? i + 1 : j;
    }
    double sum = 0.0;
    size_t counted = 0;
    for (size_t i = 0; i < last; ++i)
    {
        if (skip[i]) continue;
        const double v = got[(start + i) * 2];
        sum += v * v;
        ++counted;
        if (std::fabs(v) > l.peak) l.peak = std::fabs(v);
    }
    if (counted < last / 2) return l;    // mostly silence: a real failure
    if (counted < last)
        std::printf("  (%zu frames of dropout left out of the measurement)\n",
                    last - counted);
    const double rms = std::sqrt(sum / (double)counted);
    l.db = rms > 0 ? 20.0 * std::log10(rms * std::sqrt(2.0)) : -200.0;
    l.frames = rx->FramesIn();
    l.resampled = rx->Ratio() != 1.0;
    if (l.resampled) std::printf("  (drift correction engaged: ratio %.6f)\n", rx->Ratio());
    return l;
}

void TestToneFastRoute()
{
    const double want = 20.0 * std::log10(0.5);          // -6.0206
    for (int codec = 0; codec < kNetCodecCount; ++codec)
    {
        const uint16_t port = FreePort();

        // The sender is told nothing about any receiver: unicast, no address.
        Block sb;
        sb.netProtocol = NP_FASTROUTE;
        sb.netMode = NM_UNICAST;
        sb.netPort = port;
        sb.netStreamName = L"Tone";
        sb.netCodec = codec;
        sb.netPacketMs = 5;
        // The receiver is pointed at the machine sending, and asks.
        Block rb;
        rb.netProtocol = NP_FASTROUTE;
        rb.netAddress = FormatW(L"127.0.0.1:%u", (unsigned)port);
        rb.netStreamName = L"Tone";
        rb.netBufferMs = 60;

        std::unique_ptr<NetSink> tx = MakeNetSink();
        std::wstring err;
        CHECK(tx->Start(sb, kRate, &err));
        CHECK(Contains(tx->StatusText(), L"waiting on port"));
        std::unique_ptr<CaptureSource> rx = MakeNetCapture(rb, kRate);
        CHECK(rx->Start(&err));

        const Level l = RunTone(tx.get(), rx.get(), 2.5);
        std::printf("  %-32s peak %.6f, %.4f dB, %llu frames\n",
                    Utf8(NetCodecName(codec)).c_str(), l.peak, l.db, l.frames);
        if (NetCodecIsLossless(codec))
        {
            CHECK_NEAR(l.db, want, LosslessTolerance(l));
            // Within one 16 bit step: the PCM codecs scale by 32767 both
            // ways, and 0.5 x 32767 rounds to 16384, which reads back as
            // 0.500015. The level is still -6.021 dB to the third place.
            CHECK_NEAR(l.peak, 0.5, 1.0 / 32767.0);
        }
        else
        {
            CHECK_NEAR(l.db, want, 0.02);
        }
        CHECK(Contains(tx->StatusText(), L"to 1 receiver that asked"));
        CHECK(Contains(rx->TargetName(), L"Tone from 127.0.0.1"));

        rx->Stop();
        tx->Stop();
    }
}

void TestToneVban()
{
    const double want = 20.0 * std::log10(0.5);
    const uint16_t port = FreePort();

    Block sb;
    sb.netProtocol = NP_VBAN;
    sb.netMode = NM_UNICAST;
    sb.netAddress = FormatW(L"127.0.0.1:%u", (unsigned)port);
    sb.netStreamName = L"Tone";
    Block rb;
    rb.netProtocol = NP_VBAN;
    rb.netPort = port;
    rb.netStreamName = L"Tone";

    std::unique_ptr<NetSink> tx = MakeNetSink();
    std::wstring err;
    CHECK(tx->Start(sb, kRate, &err));
    std::unique_ptr<CaptureSource> rx = MakeNetCapture(rb, kRate);
    CHECK(rx->Start(&err));
    const Level l = RunTone(tx.get(), rx.get(), 2.0);
    std::printf("  %-32s peak %.6f, %.4f dB, %llu frames\n", "VBAN, 16 bit PCM",
                l.peak, l.db, l.frames);
    CHECK_NEAR(l.db, want, LosslessTolerance(l));
    CHECK_NEAR(l.peak, 0.5, 1.0 / 32767.0);
    rx->Stop();
    tx->Stop();

    // A stream with another name is left alone: one VoiceMeeter sends several
    // to one port.
    const uint16_t port2 = FreePort();
    sb.netAddress = FormatW(L"127.0.0.1:%u", (unsigned)port2);
    rb.netPort = port2;
    rb.netStreamName = L"Other";
    tx = MakeNetSink();
    CHECK(tx->Start(sb, kRate, &err));
    rx = MakeNetCapture(rb, kRate);
    CHECK(rx->Start(&err));
    const Level none = RunTone(tx.get(), rx.get(), 1.0);
    CHECK(none.frames == 0);
    CHECK(Contains(rx->TargetName(), L"waiting for Other"));
    rx->Stop();
    tx->Stop();
}

void TestWrongStreamAsked()
{
    // A sender asked for a stream it is not carrying stays quiet: one machine
    // can run several senders on one port, and the wrong one answering would
    // mix two streams together.
    const uint16_t port = FreePort();
    Block sb;
    sb.netMode = NM_UNICAST;
    sb.netPort = port;
    sb.netStreamName = L"Tone";
    Block rb;
    rb.netAddress = FormatW(L"127.0.0.1:%u", (unsigned)port);
    rb.netStreamName = L"Something else";

    std::unique_ptr<NetSink> tx = MakeNetSink();
    std::wstring err;
    CHECK(tx->Start(sb, kRate, &err));
    std::unique_ptr<CaptureSource> rx = MakeNetCapture(rb, kRate);
    CHECK(rx->Start(&err));
    const Level l = RunTone(tx.get(), rx.get(), 1.2);
    CHECK(l.frames == 0);
    CHECK(Contains(tx->StatusText(), L"waiting on port"));
    CHECK(Contains(rx->TargetName(), L"no answer yet"));
    rx->Stop();
    tx->Stop();
}

// ---------------------------------------------------------------------------
// The jitter buffer, mistreated
//
// Packets built by hand rather than by a Net Send block, because the point is
// to control the order and the gaps. The test plays the sender: it waits for
// the receiver's ask, and then sends to wherever the ask came from. The
// measurement is the frame count, because that is what the clock rides on -
// a known number of frames goes in, and exactly that many has to come out.
// ---------------------------------------------------------------------------

const int kJitterPackets = 42;
const int kJitterFrames = 200;                 // 42 x 200 = 8400
const uint32_t kJitterStream = 0x5EED;

std::vector<unsigned char> JitterPacket(int seq, int codec)
{
    std::vector<float> pcm((size_t)kJitterFrames * kChannels);
    for (int i = 0; i < kJitterFrames; ++i)
    {
        const long long n = (long long)seq * kJitterFrames + i;
        const float v = (float)(0.25 * std::sin(2.0 * kPi * 440.0 * (double)n / kRate));
        pcm[(size_t)i * 2] = v;
        pcm[(size_t)i * 2 + 1] = v;
    }
    const int bytes = kJitterFrames * PcmBytesPerFrame(codec);
    std::vector<unsigned char> p((size_t)(kDataHeaderBytes + bytes));
    DataHeader h;
    h.codec = (uint8_t)codec;
    h.channels = (uint8_t)kChannels;
    h.rate = kRate;
    h.streamId = kJitterStream;
    h.seq = (uint32_t)seq;
    h.frames = (unsigned long long)seq * kJitterFrames;
    h.frameCount = kJitterFrames;
    h.payloadBytes = (uint16_t)bytes;
    PackDataHeader(h, p.data());
    PcmFromFloat(codec, pcm.data(), kJitterFrames, p.data() + kDataHeaderBytes);
    return p;
}

struct JitterResult
{
    unsigned long long frames = 0;
    std::wstring status;
};

// `order` is the sequence numbers to send, in the order to send them; a
// number left out is a lost packet, and one given twice arrives twice.
// `codecAt` gives each packet's codec, for the mid-stream change.
JitterResult RunJitter(const std::vector<int>& order, int (*codecAt)(int))
{
    JitterResult r;
    Udp me;
    std::wstring err;
    if (!me.Open(&err) || !me.Bind(0, false, &err)) { CHECK(false); return r; }

    Block rb;
    rb.netProtocol = NP_FASTROUTE;
    rb.netAddress = FormatW(L"127.0.0.1:%u", (unsigned)me.LocalPort());
    rb.netBufferMs = 60;
    std::unique_ptr<CaptureSource> rx = MakeNetCapture(rb, kRate);
    CHECK(rx->Start(&err));

    // The receiver asks first; the answer goes back where the ask came from.
    unsigned char buf[2048];
    uint32_t from = 0;
    uint16_t fromPort = 0;
    Subscribe ask;
    bool asked = false;
    for (int i = 0; i < 20 && !asked; ++i)
    {
        const int got = me.Recv(buf, sizeof(buf), 200, &from, &fromPort);
        asked = got > 0 && ParseSubscribe(buf, got, &ask);
    }
    CHECK(asked);
    if (!asked) return r;
    CHECK(ask.wantStreamId == 0 && ask.wantBeacon);

    // A packet a millisecond, which is faster than real time - the whole run
    // lands well inside the receiver's half-buffer wait, so a reordering of
    // a dozen is still in time to be put right.
    for (int seq : order)
    {
        const std::vector<unsigned char> p = JitterPacket(seq, codecAt(seq));
        me.Send(p.data(), (int)p.size(), from, fromPort);
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    // Long enough for a gap's deadline to pass and the rest to be played.
    std::this_thread::sleep_for(std::chrono::milliseconds(600));
    r.frames = rx->FramesIn();
    r.status = rx->TargetName();
    rx->Stop();
    return r;
}

int AlwaysPcm16(int) { return NC_PCM16; }
int ChangeHalfway(int seq) { return seq < kJitterPackets / 2 ? NC_PCM16 : NC_PCM24; }

void TestJitter()
{
    const unsigned long long total = (unsigned long long)kJitterPackets * kJitterFrames;
    std::vector<int> straight;
    for (int i = 0; i < kJitterPackets; ++i) straight.push_back(i);

    struct Case { const char* name; std::vector<int> order; int (*codec)(int);
                  const wchar_t* mustSay; };
    std::vector<Case> cases;

    cases.push_back({ "clean", straight, AlwaysPcm16, nullptr });
    // The clean run reports nothing amiss; every other one is checked to
    // report what was done to it, or - a duplicate is not a fault worth a
    // figure of its own - merely to come out at the right length.

    std::vector<int> oneLost = straight;
    oneLost.erase(oneLost.begin() + 20);
    cases.push_back({ "one lost", oneLost, AlwaysPcm16, L"lost" });

    std::vector<int> fourLost;
    for (int i : straight) if (i != 5 && i != 17 && i != 18 && i != 30) fourLost.push_back(i);
    cases.push_back({ "four lost, two together", fourLost, AlwaysPcm16, L"lost" });

    std::vector<int> swapped = straight;
    std::swap(swapped[10], swapped[11]);
    std::swap(swapped[25], swapped[26]);
    cases.push_back({ "pairs swapped", swapped, AlwaysPcm16, L"out of order" });

    std::vector<int> backwards = straight;
    std::reverse(backwards.begin() + 10, backwards.begin() + 22);
    cases.push_back({ "a dozen backwards", backwards, AlwaysPcm16, L"out of order" });

    std::vector<int> twice;
    for (int i : straight) { twice.push_back(i); if (i % 5 == 2) twice.push_back(i); }
    cases.push_back({ "arriving twice", twice, AlwaysPcm16, nullptr });

    cases.push_back({ "codec change mid-stream", straight, ChangeHalfway, nullptr });

    for (const Case& c : cases)
    {
        const JitterResult r = RunJitter(c.order, c.codec);
        std::printf("  %-26s %llu frames of %llu; %s\n", c.name, r.frames, total,
                    Utf8(r.status).c_str());
        CHECK(r.frames == total);
        if (c.mustSay) CHECK(Contains(r.status, c.mustSay));
        if (c.order.size() == straight.size() && c.order == straight &&
            c.codec == AlwaysPcm16)
            CHECK(!Contains(r.status, L"lost"));
    }
}

}  // namespace

void RunTests()
{
    SetLoopbackOnly(true);

    TestVbanHeader();
    TestPing0();
    TestOwnFormats();
    TestAddresses();
    TestHopLimits();
    TestRefusals();
    std::printf("tone, FastRoute protocol, receiver asking:\n");
    TestToneFastRoute();
    std::printf("tone, VBAN:\n");
    TestToneVban();
    TestWrongStreamAsked();
    std::printf("jitter buffer:\n");
    TestJitter();
}
