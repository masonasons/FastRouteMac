// The recorder, round the loop: a 1 kHz tone is recorded in each of the six
// formats through a RecordSink exactly as a Recorder block drives one, each
// file is decoded again by something other than what wrote it where there is
// such a thing (ExtAudioFile for WAV, FLAC, MP3 and M4A), and the tone has to
// come back at 1000 Hz and the right length. Then the rate and depth variants,
// the name templates, the silence gate and the splitting.
//
// Everything is written under a scratch folder in the temporary directory and
// removed afterwards. No audio device is opened.
#include "harness.h"
#include "audiocheck.h"
#include "audio/audio.h"
#include "util.h"

#include <algorithm>
#include <cstring>
#include <ctime>
#include <sys/stat.h>
#include <unistd.h>

using namespace audiocheck;

static std::wstring g_root;

static std::wstring Scratch(const std::wstring& name)
{
    std::wstring d = g_root + name;
    MakeDirs(d);
    return d;
}

// Feeds `seconds` of tone (or silence, at amp 0) to a sink in the 10 ms pieces
// a mixer would hand it.
static void Feed(RecordSink& sink, int rate, double hz, double seconds, double amp,
                 double* phase)
{
    std::vector<float> all = Sine(rate, hz, seconds, amp, phase);
    const size_t chunk = (size_t)rate / 100;
    const size_t frames = all.size() / 2;
    for (size_t at = 0; at < frames; at += chunk)
        sink.Write(all.data() + at * 2, std::min(chunk, frames - at));
}

static Decoded DecodeAny(RecFormat fmt, const std::wstring& path)
{
    if (fmt == RecFormat::Ogg) return DecodeVorbis(path);
    if (fmt == RecFormat::Opus) return DecodeOpus(path);
    return DecodeWithExtAudioFile(path);
}

// Records two seconds of 1 kHz and checks what comes back. Returns the path.
static std::wstring RoundTrip(RecFormat fmt, int sessionRate, int rateHz, int bits,
                              int kbps, int expectRate, const wchar_t* tag)
{
    RecordSettings s;
    s.folder = Scratch(L"formats");
    s.nameTemplate = std::wstring(L"tone ") + tag;
    s.sessionName = L"Test";
    s.fmt = fmt;
    s.rateHz = rateHz;
    s.bits = bits;
    s.kbps = kbps;

    RecordSink sink;
    std::wstring err;
    const bool started = sink.Start(s, sessionRate, &err);
    CHECK(started);
    if (!started)
    {
        std::fprintf(stderr, "  %s: %s\n", Utf8(tag).c_str(), Utf8(err).c_str());
        return std::wstring();
    }
    const std::wstring path = sink.Path();
    double phase = 0;
    Feed(sink, sessionRate, 1000.0, 2.0, 0.5, &phase);
    sink.Stop();

    CHECK(FileExists(path));
    CHECK(path.size() > 4 && path.substr(path.size() - wcslen(RecFormatExt(fmt))) ==
                                 RecFormatExt(fmt));
    Decoded d = DecodeAny(fmt, path);
    CHECK(d.ok);
    if (!d.ok)
    {
        std::fprintf(stderr, "  %s: could not decode %s\n", Utf8(tag).c_str(),
                     Utf8(path).c_str());
        return path;
    }
    CHECK(d.rate == expectRate);
    CHECK(d.channels == 2);
    // Encoders pad to whole frames and some players trim the padding and some
    // do not; 60 ms either way is well under one AAC or MP3 granule's worth
    // of doubt at any rate offered.
    CHECK_NEAR(d.Seconds(), 2.0, 0.003);

    // The middle second, away from any encoder's ramp in or out.
    const size_t from = (size_t)(d.rate * 0.5), n = (size_t)d.rate;
    if (d.left.size() >= from + n)
    {
        const double hz = DominantHz(d.left.data() + from, n, d.rate);
        CHECK_NEAR(hz, 1000.0, 10.0);
        const double rms = Rms(d.left.data() + from, n);
        CHECK_NEAR(rms, 0.5 / std::sqrt(2.0), 0.03);
    }
    std::printf("  %-22s %6d Hz  %.3f s  -> %s\n", Utf8(tag).c_str(), d.rate,
                d.Seconds(), Utf8(path.substr(g_root.size())).c_str());
    return path;
}

// A WAV's header fields, for the depth checks.
static bool WavHeader(const std::wstring& path, int* formatTag, int* bits, int* rate,
                      unsigned* dataBytes)
{
    FILE* f = WFopen(path, "rb");
    if (!f) return false;
    unsigned char h[44];
    const bool ok = fread(h, 1, 44, f) == 44;
    fclose(f);
    if (!ok) return false;
    *formatTag = h[20] | (h[21] << 8);
    *rate = (int)(h[24] | (h[25] << 8) | (h[26] << 16) | ((unsigned)h[27] << 24));
    *bits = h[34] | (h[35] << 8);
    *dataBytes = h[40] | (h[41] << 8) | (h[42] << 16) | ((unsigned)h[43] << 24);
    return true;
}

static std::string ListText(const std::vector<int>& v)
{
    std::string s;
    for (int x : v) s += (s.empty() ? "" : ",") + std::to_string(x);
    return s.empty() ? "any" : s;
}

static void TestLists()
{
    for (int i = 0; i < kRecFormatCount; ++i)
    {
        const RecFormat f = (RecFormat)i;
        CHECK(RecFormatAvailable(f));
        std::printf("  %-12s rates %s; depths %s; bitrates at 48000 %s, at 22050 %s\n",
                    Utf8(RecFormatShortName(f)).c_str(),
                    ListText(RecFormatRates(f)).c_str(),
                    ListText(RecFormatDepths(f)).c_str(),
                    ListText(RecFormatBitrates(f, 48000)).c_str(),
                    ListText(RecFormatBitrates(f, 22050)).c_str());
    }
    auto has = [](const std::vector<int>& v, int x) {
        return std::find(v.begin(), v.end(), x) != v.end();
    };
    CHECK(RecFormatRates(RecFormat::Wav).empty());
    // FLAC is no longer limited to Windows' 44100 and up.
    CHECK(has(RecFormatRates(RecFormat::Flac), 32000));
    CHECK(has(RecFormatRates(RecFormat::Flac), 8000));
    CHECK(has(RecFormatRates(RecFormat::Flac), 192000));
    CHECK(RecFormatDepths(RecFormat::Flac) == std::vector<int>({ 16, 24 }));
    CHECK(RecFormatDepths(RecFormat::Wav) == std::vector<int>({ 16, 24, 32 }));
    CHECK(RecFormatDepths(RecFormat::Mp3).empty());
    // MP3 stops at 48000, and its MPEG-2 rates stop at 160 kbps.
    CHECK(!RecFormatRates(RecFormat::Mp3).empty() && RecFormatRates(RecFormat::Mp3).back() == 48000);
    CHECK(has(RecFormatRates(RecFormat::Mp3), 22050));
    CHECK(RecFormatBitrates(RecFormat::Mp3, 22050).back() == 160);
    CHECK(RecFormatBitrates(RecFormat::Mp3, 44100).back() == 320);
    CHECK(has(RecFormatRates(RecFormat::Aac), 44100) && has(RecFormatRates(RecFormat::Aac), 48000));
    CHECK(!RecFormatBitrates(RecFormat::Aac, 48000).empty());
    CHECK(RecFormatRates(RecFormat::Opus) == std::vector<int>({ 48000 }));
    // libvorbis is asked: no 192 at 22050, nothing above 48000.
    CHECK(!has(RecFormatBitrates(RecFormat::Ogg, 22050), 192));
    CHECK(!has(RecFormatRates(RecFormat::Ogg), 96000));

    // Resolving: an unusable rate falls back to the session's; a lossy format
    // has no depth; an MP3 bitrate MPEG-2 cannot carry becomes the nearest.
    RecordFormat rf = RecFileFormatFor(RecFormat::Mp3, 96000, 24, 320, 48000);
    CHECK(rf.rateHz == 48000 && rf.bits == 16 && rf.kbps == 320);
    rf = RecFileFormatFor(RecFormat::Mp3, 22050, 0, 320, 48000);
    CHECK(rf.rateHz == 22050 && rf.kbps == 160);
    rf = RecFileFormatFor(RecFormat::Opus, 44100, 0, 128, 44100);
    CHECK(rf.rateHz == 48000 && rf.inRate == 44100);
    rf = RecFileFormatFor(RecFormat::Flac, 32000, 24, 0, 48000);
    CHECK(rf.rateHz == 32000 && rf.bits == 24);
    rf = RecFileFormatFor(RecFormat::Wav, 0, 32, 0, 44100);
    CHECK(rf.rateHz == 44100 && rf.bits == 32);
}

static void TestFormats()
{
    std::printf("Six formats at the session's rate:\n");
    RoundTrip(RecFormat::Wav,  48000, 0, 0, 192, 48000, L"WAV");
    RoundTrip(RecFormat::Flac, 48000, 0, 0, 192, 48000, L"FLAC");
    RoundTrip(RecFormat::Mp3,  48000, 0, 0, 192, 48000, L"MP3");
    RoundTrip(RecFormat::Aac,  48000, 0, 0, 192, 48000, L"AAC");
    RoundTrip(RecFormat::Ogg,  48000, 0, 0, 192, 48000, L"Ogg Vorbis");
    RoundTrip(RecFormat::Opus, 48000, 0, 0, 128, 48000, L"Opus");

    std::printf("Rate and depth variants:\n");
    int tagv = 0, bits = 0, rate = 0;
    unsigned data = 0;
    std::wstring p = RoundTrip(RecFormat::Wav, 48000, 44100, 24, 0, 44100, L"WAV 44100 24");
    CHECK(WavHeader(p, &tagv, &bits, &rate, &data) && tagv == 1 && bits == 24 && rate == 44100);
    p = RoundTrip(RecFormat::Wav, 44100, 0, 32, 0, 44100, L"WAV 44100 32f");
    CHECK(WavHeader(p, &tagv, &bits, &rate, &data) && tagv == 3 && bits == 32);
    CHECK(data == 44100u * 2u * 2u * 4u);   // exactly two seconds, no conversion
    RoundTrip(RecFormat::Flac, 48000, 96000, 24, 0, 96000, L"FLAC 96000 24");
    RoundTrip(RecFormat::Flac, 48000, 32000, 16, 0, 32000, L"FLAC 32000 16");
    RoundTrip(RecFormat::Mp3,  48000, 22050, 0, 128, 22050, L"MP3 22050");
    RoundTrip(RecFormat::Mp3,  44100, 0, 0, 320, 44100, L"MP3 44100 320");
    RoundTrip(RecFormat::Aac,  48000, 44100, 0, 128, 44100, L"AAC 44100");
    RoundTrip(RecFormat::Aac,  48000, 24000, 0, 96, 24000, L"AAC 24000");
    RoundTrip(RecFormat::Ogg,  48000, 22050, 0, 128, 22050, L"Ogg 22050");
    RoundTrip(RecFormat::Opus, 44100, 0, 0, 96, 48000, L"Opus from 44100");
}

static std::wstring Leaf(const std::wstring& path)
{
    const size_t s = path.rfind(L'/');
    return s == std::wstring::npos ? path : path.substr(s + 1);
}

static void Touch(const std::wstring& path)
{
    FILE* f = WFopen(path, "wb");
    if (f) fclose(f);
}

static void TestTemplates()
{
    const std::wstring base = Scratch(L"names");

    // Either separator in the template makes a folder, and the folders are made.
    std::wstring p = ResolveRecordingPath(base, L"{session}/{block}", L"Show", RecFormat::Wav,
                                          L"Mic");
    CHECK_EQ_W(p, base + L"/Show/Mic.wav");
    CHECK(DirectoryExists(base + L"/Show"));
    p = ResolveRecordingPath(base, L"{session}\\{block}", L"Show2", RecFormat::Flac, L"Mic");
    CHECK_EQ_W(p, base + L"/Show2/Mic.flac");

    // Three levels, with a date in the middle.
    p = ResolveRecordingPath(base, L"{session}\\{date}\\{block}", L"Deep", RecFormat::Mp3, L"Game");
    {
        time_t now = time(nullptr);
        struct tm t{};
        localtime_r(&now, &t);
        char date[16];
        strftime(date, sizeof(date), "%Y-%m-%d", &t);
        CHECK_EQ_W(p, base + L"/Deep/" + Wide(date) + L"/Game.mp3");
    }

    // A slash in a name is somebody's text, not a path: it becomes a dash.
    p = ResolveRecordingPath(base, L"{session} - {block}", L"Rock/Pop", RecFormat::Ogg,
                             L"Left\\Right");
    CHECK_EQ_W(p, base + L"/Rock-Pop - Left-Right.ogg");
    p = ResolveRecordingPath(base, L"{session}/{block}", L"A/B", RecFormat::Wav, L"C");
    CHECK_EQ_W(p, base + L"/A-B/C.wav");

    // ".." is dropped rather than followed; "." too.
    p = ResolveRecordingPath(base, L"../../{block}", L"S", RecFormat::Wav, L"Escape");
    CHECK_EQ_W(p, base + L"/Escape.wav");
    p = ResolveRecordingPath(base, L"./x/../{block}", L"S", RecFormat::Wav, L"Dots");
    CHECK_EQ_W(p, base + L"/x/Dots.wav");

    // {index} is padded to the width the session needs; {blocknumber} is the same.
    p = ResolveRecordingPath(base, L"{index}. {block}", L"S", RecFormat::Flac, L"Mic", 3, 9);
    CHECK_EQ_W(Leaf(p), L"3. Mic.flac");
    p = ResolveRecordingPath(base, L"{index}. {block}", L"S", RecFormat::Flac, L"Mic", 3, 12);
    CHECK_EQ_W(Leaf(p), L"03. Mic.flac");
    p = ResolveRecordingPath(base, L"{blocknumber} {block}", L"S", RecFormat::Flac, L"Mic", 7, 120);
    CHECK_EQ_W(Leaf(p), L"007 Mic.flac");
    p = ResolveRecordingPath(base, L"[{index}]{block}", L"S", RecFormat::Flac, L"Mix");
    CHECK_EQ_W(Leaf(p), L"[]Mix.flac");

    // Never overwrite: " (2)" without {n}, the next number with it.
    p = ResolveRecordingPath(base, L"take", L"S", RecFormat::Wav);
    CHECK_EQ_W(p, base + L"/take.wav");
    Touch(p);
    p = ResolveRecordingPath(base, L"take", L"S", RecFormat::Wav);
    CHECK_EQ_W(p, base + L"/take (2).wav");
    Touch(p);
    p = ResolveRecordingPath(base, L"take", L"S", RecFormat::Wav);
    CHECK_EQ_W(p, base + L"/take (3).wav");
    p = ResolveRecordingPath(base, L"take {n}", L"S", RecFormat::Wav);
    CHECK_EQ_W(p, base + L"/take 001.wav");
    Touch(p);
    p = ResolveRecordingPath(base, L"take {n}", L"S", RecFormat::Wav);
    CHECK_EQ_W(p, base + L"/take 002.wav");
    // {n} in a folder's name works too.
    p = ResolveRecordingPath(base, L"run {n}/{block}", L"S", RecFormat::Wav, L"Mic");
    CHECK_EQ_W(p, base + L"/run 001/Mic.wav");

    // The mixed file of a "{session}/{block}" recorder has no block, so it
    // gets the empty template's name inside the session folder:
    // "Stream 2026-10-19 20-35-44".
    p = ResolveRecordingPath(base, L"{session}/{block}", L"Stream", RecFormat::Wav);
    const std::wstring dir = base + L"/Stream/";
    CHECK(p.compare(0, dir.size(), dir) == 0);
    const std::wstring leaf = Leaf(p);
    CHECK(leaf.size() == std::wstring(L"Stream 2026-10-19 20-35-44.wav").size());
    CHECK(leaf.compare(0, 9, L"Stream 20") == 0);
    CHECK(leaf[11] == L'-' && leaf[14] == L'-' && leaf[17] == L' ' && leaf[20] == L'-');

    // The empty template is "{session} {date} {time}".
    p = ResolveRecordingPath(base, L"", L"Plain", RecFormat::Opus);
    CHECK(Leaf(p).compare(0, 8, L"Plain 20") == 0);
    CHECK(p.substr(p.size() - 5) == L".opus");

    // Track settings: a template with no {block} has one appended, and the
    // gate and size splitting are not passed on.
    Block rb;
    rb.nameTemplate = L"{session}";
    rb.skipSilence = true;
    rb.splitMode = 2;
    RecordSettings ts = TrackSettingsFor(rb, L"S", L"Mic", 2, 3);
    CHECK_EQ_W(ts.nameTemplate, L"{session} - {block}");
    CHECK(!ts.skipSilence && ts.splitMode == 0);
    rb.nameTemplate = L"{index}";
    rb.splitMode = 1;
    ts = TrackSettingsFor(rb, L"S", L"Mic", 2, 3);
    CHECK_EQ_W(ts.nameTemplate, L"{index}");
    CHECK(ts.splitMode == 1);
}

static double WavSeconds(const std::wstring& path)
{
    int tagv = 0, bits = 0, rate = 0;
    unsigned data = 0;
    if (!WavHeader(path, &tagv, &bits, &rate, &data) || !rate || !bits) return -1;
    return (double)data / (rate * 2.0 * bits / 8.0);
}

static void TestSilence()
{
    const int rate = 16000;
    RecordSettings s;
    s.folder = Scratch(L"gate");
    s.nameTemplate = L"gated";
    s.sessionName = L"S";
    s.fmt = RecFormat::Wav;
    s.skipSilence = true;
    s.silenceDb = -40;
    s.holdSeconds = 1;

    RecordSink sink;
    std::wstring err;
    CHECK(sink.Start(s, rate, &err));
    const std::wstring path = sink.Path();
    double phase = 0;
    // One second of silence: nothing but the pre-roll is kept from it.
    Feed(sink, rate, 1000, 1.0, 0.0, &phase);
    // A second of tone opens the gate, and three of silence let it shut after
    // the one second hold.
    Feed(sink, rate, 1000, 1.0, 0.5, &phase);
    Feed(sink, rate, 1000, 3.0, 0.0, &phase);
    // Again, with a second of silence after it - the whole hold.
    Feed(sink, rate, 1000, 1.0, 0.5, &phase);
    Feed(sink, rate, 1000, 1.0, 0.0, &phase);
    SleepMs(200);
    const bool skipping = sink.Skipping();
    sink.Stop();

    // 0.3 pre-roll + 1 tone + the hold, twice. The hold is one 20 ms meter
    // block short of a second: the block that completes it is the one the
    // gate shuts on, and it goes to the pre-roll rather than the file.
    const double expect = 2 * (0.3 + 1.0 + 0.98);
    CHECK_NEAR((double)sink.RecordedFrames() / rate, expect, 0.03);
    CHECK_NEAR(WavSeconds(path), expect, 0.03);
    CHECK(skipping);
    CHECK(sink.Files() == 1);
    std::printf("Skip silence: %.3f s written of 7 s fed (expected %.1f)\n",
                WavSeconds(path), expect);

    // "Always" opens once and never shuts: everything from the first sound.
    s.nameTemplate = L"always";
    s.holdSeconds = kHoldAlways;
    RecordSink once;
    CHECK(once.Start(s, rate, &err));
    const std::wstring p2 = once.Path();
    Feed(once, rate, 1000, 2.0, 0.0, &phase);
    Feed(once, rate, 1000, 1.0, 0.5, &phase);
    Feed(once, rate, 1000, 3.0, 0.0, &phase);
    once.Stop();
    CHECK_NEAR(WavSeconds(p2), 0.3 + 1.0 + 3.0, 0.03);
}

static void TestSplitting()
{
    // By minutes: the boundary is exact, wherever it falls in a buffer.
    const int rate = 8000;
    RecordSettings s;
    s.folder = Scratch(L"split-min");
    s.nameTemplate = L"part";
    s.sessionName = L"S";
    s.fmt = RecFormat::Wav;
    s.splitMode = 1;
    s.splitMinutes = 1;

    RecordSink sink;
    std::wstring err;
    CHECK(sink.Start(s, rate, &err));
    double phase = 0;
    Feed(sink, rate, 1000, 150.0, 0.5, &phase);
    sink.Stop();
    CHECK(sink.Files() == 3);
    CHECK_NEAR(WavSeconds(s.folder + L"/part.wav"), 60.0, 1e-9);
    CHECK_NEAR(WavSeconds(s.folder + L"/part (2).wav"), 60.0, 1e-9);
    CHECK_NEAR(WavSeconds(s.folder + L"/part (3).wav"), 30.0, 1e-9);
    CHECK(!FileExists(s.folder + L"/part (4).wav"));

    // By minutes, in an encoded format at a rate of its own: the minute is
    // counted in audio, not in what the file happens to be written at.
    s.folder = Scratch(L"split-flac");
    s.fmt = RecFormat::Flac;
    s.rateHz = 44100;
    RecordSink flac;
    CHECK(flac.Start(s, 48000, &err));
    Feed(flac, 48000, 1000, 70.0, 0.5, &phase);
    flac.Stop();
    CHECK(flac.Files() == 2);
    Decoded a = DecodeWithExtAudioFile(s.folder + L"/part.flac");
    Decoded b = DecodeWithExtAudioFile(s.folder + L"/part (2).flac");
    CHECK(a.ok && b.ok && a.rate == 44100);
    CHECK_NEAR(a.Seconds() + b.Seconds(), 70.0, 0.02);
    CHECK_NEAR(a.Seconds(), 60.0, 0.02);

    // By size: 1 MB of 16 bit stereo at 8000 Hz is 32.768 seconds.
    s.folder = Scratch(L"split-mb");
    s.fmt = RecFormat::Wav;
    s.rateHz = 0;
    s.splitMode = 2;
    s.splitMb = 1;
    RecordSink mb;
    CHECK(mb.Start(s, rate, &err));
    Feed(mb, rate, 1000, 70.0, 0.5, &phase);
    mb.Stop();
    CHECK(mb.Files() == 3);
    const double one = WavSeconds(s.folder + L"/part.wav");
    const double two = WavSeconds(s.folder + L"/part (2).wav");
    const double three = WavSeconds(s.folder + L"/part (3).wav");
    // Checked every quarter second slice, so it overshoots by at most one.
    CHECK(one >= 32.7 && one <= 33.1);
    CHECK(two >= 32.7 && two <= 33.1);
    CHECK_NEAR(one + two + three, 70.0, 1e-6);
    std::printf("Splitting: 60+60+30 s by minutes; %.2f+%.2f+%.2f s by 1 MB\n",
                one, two, three);
}

// The Buffer block's Save drives a Recorder directly rather than through a
// sink: Start, a burst of Writes as fast as it can copy, Stop.
static void TestDirectRecorder()
{
    const std::wstring path = ResolveRecordingPath(Scratch(L"buffer"), L"saved", L"S",
                                                   RecFormat::Mp3);
    std::unique_ptr<Recorder> r = MakeRecorder(RecFormat::Mp3);
    std::wstring err;
    CHECK(r && r->Start(path, RecFileFormatFor(RecFormat::Mp3, 0, 0, 192, 48000), &err));
    double phase = 0;
    std::vector<float> all = Sine(48000, 1000, 4.0, 0.5, &phase);
    for (size_t at = 0; at < all.size() / 2; at += 4096)
        r->Write(all.data() + at * 2, std::min<size_t>(4096, all.size() / 2 - at));
    r->Stop();
    Decoded d = DecodeWithExtAudioFile(path);
    CHECK(d.ok);
    CHECK_NEAR(d.Seconds(), 4.0, 0.06);
}

// Ten seconds in one Write, as a Buffer block's save or a writer thread that
// has fallen behind hands over. libvorbis once overflowed the writer thread's
// stack on exactly this.
static void TestOneBigWrite()
{
    double phase = 0;
    std::vector<float> all = Sine(48000, 1000, 10.0, 0.5, &phase);
    for (int i = 0; i < kRecFormatCount; ++i)
    {
        const RecFormat fmt = (RecFormat)i;
        const std::wstring path = ResolveRecordingPath(Scratch(L"big"), L"big", L"S", fmt);
        std::unique_ptr<Recorder> r = MakeRecorder(fmt);
        std::wstring err;
        CHECK(r->Start(path, RecFileFormatFor(fmt, 44100, 16, 128, 48000), &err));
        r->Write(all.data(), all.size() / 2);
        r->Stop();
        Decoded d = DecodeAny(fmt, path);
        CHECK(d.ok);
        CHECK_NEAR(d.Seconds(), 10.0, 0.01);
    }
}

// Refusals are reasons, not crashes.
static void TestRefusals()
{
    std::unique_ptr<Recorder> r = MakeRecorder(RecFormat::Flac);
    std::wstring err;
    RecordFormat f;
    f.inRate = 48000;
    f.rateHz = 48000;
    CHECK(!r->Start(g_root + L"no/such/folder/x.flac", f, &err));
    CHECK(!err.empty());
    r = MakeRecorder(RecFormat::Aac);
    err.clear();
    f.rateHz = 192000;
    CHECK(!r->Start(g_root + L"aac192.m4a", f, &err));
    CHECK(err.find(L"44100") != std::wstring::npos);
}

static void RemoveTree(const std::wstring& dir)
{
    // The scratch folder is ours alone; rm -rf on it is safe and simplest.
    const std::string cmd = "rm -rf '" + Utf8(dir) + "'";
    if (system(cmd.c_str()) != 0) std::fprintf(stderr, "could not remove %s\n", cmd.c_str());
}

void RunTests()
{
    g_root = TempDir() + FormatW(L"fastroute-rec-%lu/", (unsigned long)SelfPid());
    RemoveTree(g_root);
    MakeDirs(g_root);

    TestLists();
    TestFormats();
    TestTemplates();
    TestSilence();
    TestSplitting();
    TestDirectRecorder();
    TestOneBigWrite();
    TestRefusals();

    for (const LogEntry& e : ErrorLogEntries())
        std::printf("  log: %s\n", Utf8(e.text).c_str());
    if (!getenv("FR_KEEP")) RemoveTree(g_root);
    else std::printf("kept %s\n", Utf8(g_root).c_str());
}
