// The words the block parameters windows say, checked against the Windows
// build's wording: slider readouts, the notes that change with the settings,
// and the parametric EQ's logarithmic frequency slider. And the runtime block
// identity those windows find their block by. No windows.
#include "harness.h"
#include "model.h"
#include "ui/block_text.h"

using namespace blocktext;

static void FrequencySlider()
{
    // The ends are the ends of the range.
    CHECK(PeqHzToPos(kParaHzMin) == 0);
    CHECK(PeqHzToPos(5) == 0);
    CHECK(PeqHzToPos(kParaHzMax) == kPeqFreqSteps);
    CHECK(PeqHzToPos(30000) == kPeqFreqSteps);
    CHECK(PeqPosToHz(0) == kParaHzMin);
    CHECK(PeqPosToHz(-3) == kParaHzMin);
    CHECK(PeqPosToHz(kPeqFreqSteps) == kParaHzMax);

    // Logarithmic: the middle of the travel is the geometric middle of the
    // range, about 632 Hz, and 1 kHz is past halfway rather than at 5%.
    CHECK(PeqPosToHz(kPeqFreqSteps / 2) == 630);
    CHECK(PeqHzToPos(1000) > kPeqFreqSteps / 2);
    CHECK(PeqHzToPos(1000) < kPeqFreqSteps * 2 / 3);

    // Moving up never goes down, and the readouts are rounded to something
    // worth reading out.
    int prev = 0;
    for (int p = 0; p <= kPeqFreqSteps; ++p)
    {
        const int hz = PeqPosToHz(p);
        CHECK(hz >= prev);
        if (hz >= 10000) CHECK(hz % 100 == 0);
        else if (hz >= 1000) CHECK(hz % 50 == 0);
        else if (hz >= 100) CHECK(hz % 5 == 0);
        prev = hz;
    }

    // Above the bottom octave almost every step is a frequency of its own, so
    // an arrow key says something new. The few that are not are where the
    // rounding coarsens, just above 100 Hz, 1 kHz and 10 kHz.
    int repeats = 0;
    for (int p = PeqHzToPos(40); p < kPeqFreqSteps; ++p)
        if (PeqPosToHz(p + 1) == PeqPosToHz(p)) ++repeats;
    CHECK(repeats <= 4);

    // The default bands land within a step of where they are.
    const Block def;
    for (int i = 0; i < kParaBands; ++i)
    {
        const int hz = def.paraHz[i];
        const int back = PeqPosToHz(PeqHzToPos(hz));
        CHECK(std::fabs((double)back - hz) / hz < 0.04);
    }

    CHECK_EQ_W(ParaHzText(PeqPosToHz(PeqHzToPos(20000))), L"20 kHz");
    CHECK_EQ_W(ParaHzText(PeqPosToHz(kPeqFreqSteps / 2)), L"630 Hz");
}

static void Readouts()
{
    CHECK_EQ_W(DbText(3), L"+3 dB");
    CHECK_EQ_W(DbText(0), L"+0 dB");
    CHECK_EQ_W(DbText(-6), L"-6 dB");
    CHECK_EQ_W(UnitText(100, L"%"), L"100%");
    CHECK_EQ_W(UnitText(4, L":1"), L"4:1");
    CHECK_EQ_W(UnitText(-40, L" dB"), L"-40 dB");
    CHECK_EQ_W(UnitText(1, L""), L"1");

    CHECK_EQ_W(HoldText(2), L"2 s");
    CHECK_EQ_W(HoldText(0), L"0 s");
    CHECK_EQ_W(HoldText(kHoldMaxSec), L"30 s");
    CHECK_EQ_W(HoldText(kHoldMaxSec + 1), L"always");

    CHECK_EQ_W(ClipThreshText(0), L"full scale");
    CHECK_EQ_W(ClipThreshText(-3), L"-3 dB");

    // -20 dB at 4:1 is worth 15 dB to bring a full scale peak back up.
    CHECK_EQ_W(CompMakeupText(true, 0, -20, 4), L"+15 dB, worked out");
    CHECK_EQ_W(CompMakeupText(true, 7, 0, 4), L"+0 dB, worked out");
    CHECK_EQ_W(CompMakeupText(false, 3, -20, 4), L"+3 dB");
    CHECK_EQ_W(CompMakeupText(false, 0, -20, 4), L"+0 dB");

    CHECK_EQ_W(PeqQText(10), L"1.0");
    CHECK_EQ_W(PeqQText(7), L"0.7");
    CHECK_EQ_W(PeqQText(100), L"10.0");

    CHECK_EQ_W(PanText(kChanPanMin), L"hard left");
    CHECK_EQ_W(PanText(kChanPanMax), L"hard right");
    CHECK_EQ_W(PanText(0), L"centre");

    CHECK_EQ_W(PacketText(10, 350, 48000), L"10 ms asked, 350 frames (7.2 ms)");
    CHECK_EQ_W(PacketText(5, 240, 48000), L"5 ms asked, 240 frames (5.0 ms)");

    CHECK_EQ_W(PitchSummaryText(2, 50, PQ_BALANCED),
               L"up 2 semitones and 50 cents, delaying by about 60 ms");
    CHECK_EQ_W(PitchSummaryText(-12, 0, PQ_BEST),
               L"down an octave, delaying by about 120 ms");
    CHECK_EQ_W(PitchSummaryText(0, 0, PQ_LOW_DELAY),
               L"no shift, so the block does nothing and delays nothing");

    CHECK_EQ_W(DurationText(60), L"1:00");
}

static void BandRows()
{
    Block b;
    b.paraGainDb[1] = 3;
    CHECK_EQ_W(ParaBandText(b, 1), L"Band 2: Peaking at 500 Hz, +3 dB, Q 1.0");
    b.paraType[0] = PT_HIGH_PASS;
    b.paraHz[0] = 80;
    CHECK_EQ_W(ParaBandText(b, 0), L"Band 1: High pass at 80 Hz, Q 1.0");
    b.paraType[3] = PT_OFF;
    CHECK_EQ_W(ParaBandText(b, 3), L"Band 4: off");
}

static void ApplicationList()
{
    CHECK_EQ_W(AppRowText(L"Safari", L"Safari", true, true), L"Safari - playing audio");
    CHECK_EQ_W(AppRowText(L"Discord", L"Discord - #general", false, true),
               L"Discord (Discord - #general) - running");
    CHECK_EQ_W(AppRowText(L"Game", L"", false, false), L"Game - not running");
    // A long window title is cut short with the start of it kept.
    const std::wstring longTitle(80, L'x');
    const std::wstring row = AppRowText(L"Notes", longTitle, false, true);
    CHECK_EQ_W(row, L"Notes (" + std::wstring(57, L'x') + L"...) - running");

    CHECK(AppNoteText(AS_FOLLOW, 3, false).find(L"whatever is in front") != std::wstring::npos);
    CHECK(AppNoteText(AS_NAMED, 0, false).find(L"Nothing ticked") == 0);
    CHECK_EQ_W(AppNoteText(AS_NAMED, 1, false),
               L"One application, captured with its child processes.");
    CHECK(AppNoteText(AS_NAMED, 1, true).find(L"pick it up when it launches") != std::wstring::npos);
    CHECK(AppNoteText(AS_NAMED, 3, false).find(L"3 applications, each captured") == 0);
    CHECK(AppNoteText(AS_NAMED, 3, true).find(L"since this block is set to wait.") !=
          std::wstring::npos);
}

static void Recording()
{
    CHECK(std::wstring(RecModeNoteText(RM_MIXED)).find(L"One file") == 0);
    CHECK(std::wstring(RecModeNoteText(RM_TRACKS)).find(L"No file of the mix") !=
          std::wstring::npos);
    CHECK(std::wstring(RecModeNoteText(RM_BOTH)).find(L"The mix in one file") == 0);
    CHECK_EQ_W(SplitUnitsText(0), L"");
    CHECK_EQ_W(SplitUnitsText(1), L"minutes of recorded audio");
    CHECK_EQ_W(SplitUnitsText(2), L"megabytes on disk");
    CHECK_EQ_W(BitDepthText(16), L"16 bit, the default");
    CHECK_EQ_W(BitDepthText(24), L"24 bit");
    CHECK_EQ_W(BitDepthText(32), L"32 bit float");
    CHECK_EQ_W(BufferKeysNote(2), L"2 of 4 actions have a key.");
    CHECK(BufferKeysNote(0).find(L"No action has a key yet") == 0);
}

static void Network()
{
    CHECK(NetRecvNoteText(NP_VBAN).find(L"VBAN senders are found") == 0);
    CHECK(NetRecvNoteText(NP_FASTROUTE).find(L"A FastRoute sender announces") == 0);
    CHECK(NetOpusNoteText(5, false).find(L"enough to survive 5% of them") != std::wstring::npos);
    CHECK(NetOpusNoteText(0, true).find(L"With no protection") == 0);
    CHECK(NetOpusNoteText(0, true).find(L"Sending nothing during silence") != std::wstring::npos);

    Block b;
    std::wstring n = NetSendNoteText(1536, 200, false, false, b, NM_MULTICAST);
    CHECK(n.find(L"At 48 kHz this is about 1536 kbps, or 200 packets a second. ") == 0);
    CHECK(n.find(L"That is a lot for a wireless link") != std::wstring::npos);
    CHECK(n.find(L"A group costs the sender") != std::wstring::npos);
    n = NetSendNoteText(128, 50, false, true, b, NM_UNICAST);
    CHECK(n.find(L"Opus is protecting against 5% loss, at complexity 10") != std::wstring::npos);
    CHECK(n.find(L"Leave the address blank") != std::wstring::npos);
    n = NetSendNoteText(1536, 200, true, false, b, NM_MULTICAST);
    CHECK(n.find(L"goes out as 16 bit PCM") != std::wstring::npos);
}

static void Interface()
{
    CHECK_EQ_W(AsioReadbackText(48000, 256, 2, 2), L"48000 Hz, 256 frames (5.3 ms), 2 in / 2 out");
    CHECK_EQ_W(AsioReadbackText(44100, 64, 18, 20), L"44100 Hz, 64 frames (1.5 ms), 18 in / 20 out");
    CHECK_EQ_W(BufferFramesText(512, 48000), L"512 frames (10.7 ms)");
    CHECK_EQ_W(AsioChannelText(0, L""), L"Channel 1");
    CHECK_EQ_W(AsioChannelText(2, L"Mic 3"), L"3. Mic 3");
}

static void LiveWindow()
{
    CHECK_EQ_W(BlockWindowTitle(L"Microphone", L"Podcast"), L"Microphone \x2014 Podcast");
    CHECK_EQ_W(BlockWindowTitle(L"Gain", L""), L"Gain");

    // The first clause of a control's name, and nothing long.
    CHECK_EQ_W(UndoNameFor(L"Threshold, below which the gate shuts"), L"Threshold");
    CHECK_EQ_W(UndoNameFor(L"Volume"), L"Volume");
    CHECK_EQ_W(UndoNameFor(L"Stream address:"), L"Stream address");
    CHECK_EQ_W(UndoNameFor(L""), L"Change");
    CHECK_EQ_W(UndoNameFor(L"Gain applied to everything above this block"), L"Change");

    // A port is applied only when it is one; blank is the usual port.
    int port = -1;
    CHECK(ParsePort(L"", &port) && port == 0);
    CHECK(ParsePort(L" 6980 ", &port) && port == 6980);
    CHECK(ParsePort(L"65535", &port) && port == 65535);
    port = 42;
    CHECK(!ParsePort(L"70000", &port) && port == 42);
    CHECK(!ParsePort(L"0", &port));
    CHECK(!ParsePort(L"12a", &port));
    CHECK(!ParsePort(L"-1", &port));
    CHECK(!ParsePort(L"0000080", &port));
    CHECK(BadPortText(L"70000").find(L"70000 is not a port") == 0);

    CHECK(FolderMissingText(L"/Volumes/Gone/Rec").find(L"/Volumes/Gone/Rec does not exist") == 0);
    CHECK(std::wstring(NoAppTickedText()).find(L"No application is ticked") == 0);
}

// The identity a parameters window finds its block by: never written, given
// on creation and on reading, kept by a copy, and unique within a session.
static void BlockIdentity()
{
    const unsigned int a = NewBlockUid();
    const unsigned int b = NewBlockUid();
    CHECK(a != 0 && b != 0 && a != b);

    // Made from the library: a new block, so a new uid each time.
    LibraryItem item;
    item.typeId = BT_EFFECT_GAIN;
    Block x, y;
    InitBlockFrom(x, item);
    InitBlockFrom(y, item);
    CHECK(x.uid != 0 && y.uid != 0 && x.uid != y.uid);

    // A copy keeps it, which is what an undo putting a block back relies on;
    // a paste asks for a new one.
    Block copy = x;
    CHECK(copy.uid == x.uid);
    Block pasted = x;
    pasted.uid = NewBlockUid();
    CHECK(pasted.uid != x.uid);

    // Not part of the settings, and not in the document.
    CHECK(SameBlockSettings(x, pasted));
    Block louder = x;
    louder.volumePct = 50;
    CHECK(!SameBlockSettings(x, louder));
    Session one, two;
    one.name = two.name = L"Same";
    one.blocks.push_back(x);
    two.blocks.push_back(pasted);
    CHECK(SessionToText(one) == SessionToText(two));
    CHECK(SessionToText(one).find(L"\"uid\"") == std::wstring::npos);

    // Read back, every block gets one of its own, and none of the old ones.
    Session back;
    std::wstring err;
    one.blocks.push_back(y);
    CHECK(SessionFromText(SessionToText(one), back, &err));
    CHECK(back.blocks.size() == 2);
    if (back.blocks.size() == 2)
    {
        CHECK(back.blocks[0].uid != 0 && back.blocks[1].uid != 0);
        CHECK(back.blocks[0].uid != back.blocks[1].uid);
        CHECK(back.blocks[0].uid != x.uid && back.blocks[1].uid != y.uid);
        CHECK(SameBlockSettings(back.blocks[0], x));
    }

    // Filling in: none and duplicates get fresh ones; the rest keep theirs.
    Session s;
    Block none;
    s.blocks = { x, none, x, y };
    CHECK(AssignBlockUids(s) == 2);
    CHECK(s.blocks[0].uid == x.uid);
    CHECK(s.blocks[1].uid != 0);
    CHECK(s.blocks[2].uid != x.uid && s.blocks[2].uid != 0);
    CHECK(s.blocks[3].uid == y.uid);
    CHECK(AssignBlockUids(s) == 0);

    // Found by uid wherever it has moved to.
    std::swap(s.blocks[0], s.blocks[3]);
    CHECK(FindBlockByUid(s, x.uid) == &s.blocks[3]);
    CHECK(FindBlockByUid(s, y.uid) == &s.blocks[0]);
    CHECK(FindBlockByUid(s, 0) == nullptr);
    s.blocks.erase(s.blocks.begin() + 3);
    CHECK(FindBlockByUid(s, x.uid) == nullptr);
}

void RunTests()
{
    FrequencySlider();
    Readouts();
    BandRows();
    ApplicationList();
    Recording();
    Network();
    Interface();
    LiveWindow();
    BlockIdentity();
}
