#pragma once
// ---------------------------------------------------------------------------
// The words the block parameters windows say
//
// Every slider in a block's window says what it is set to - "hard left",
// "+3 dB, worked out", "10 ms asked, 350 frames (7.2 ms)" - and most windows
// have a note under them that changes with the settings. The wording is the
// Windows build's, and it is what a screen reader user actually hears, so it
// is kept here, apart from the AppKit code, where the harness can check it
// without a window (tests/test_block_dialogs.cpp).
//
// Nothing here calls into the audio, net or media areas: what those know is
// passed in as numbers.
// ---------------------------------------------------------------------------
#include <cmath>
#include <string>

#include "model.h"
#include "util.h"

namespace blocktext {

// ---- the parametric EQ's frequency slider ---------------------------------

// How many steps the frequency slider has. 200 keeps every arrow key press a
// change that is heard and read out: at a thousand, most presses near the
// bottom of the range round to the frequency they started from.
static const int kPeqFreqSteps = 200;

// A frequency slider has to be logarithmic. Half of what anyone listens to
// lives below 1 kHz, and a linear 20 Hz to 20 kHz slider puts all of it in the
// first twentieth of the travel.
inline int PeqHzToPos(int hz)
{
    if (hz <= kParaHzMin) return 0;
    if (hz >= kParaHzMax) return kPeqFreqSteps;
    const double span = std::log((double)kParaHzMax / (double)kParaHzMin);
    return (int)(kPeqFreqSteps * std::log((double)hz / (double)kParaHzMin) / span + 0.5);
}

inline int PeqPosToHz(int pos)
{
    if (pos <= 0) return kParaHzMin;
    if (pos >= kPeqFreqSteps) return kParaHzMax;
    const double span = std::log((double)kParaHzMax / (double)kParaHzMin);
    double hz = kParaHzMin * std::exp(span * (double)pos / (double)kPeqFreqSteps);
    // Rounded to something worth reading out. 4970 Hz is not a setting anyone
    // means, and a readout that says it is noise rather than precision.
    int step = 1;
    if (hz >= 10000) step = 100;
    else if (hz >= 1000) step = 50;
    else if (hz >= 100) step = 5;
    int v = (int)((hz / step) + 0.5) * step;
    if (v < kParaHzMin) v = kParaHzMin;
    if (v > kParaHzMax) v = kParaHzMax;
    return v;
}

// ---- slider readouts ------------------------------------------------------

// The dB sliders that run either side of zero carry an explicit sign: "0 dB"
// and "-0 dB" would otherwise be indistinguishable from "+3 dB" at a glance,
// and identical to a screen reader reading the row.
inline std::wstring DbText(int db) { return FormatW(L"%+d dB", db); }

// A plain number and its unit, which is what most sliders say: "-40 dB",
// "200 ms", "4:1", "100%".
inline std::wstring UnitText(int v, const wchar_t* suffix)
{
    return FormatW(L"%d%s", v, suffix);
}

// The top of the recorder's hold slider is not a duration, so it does not
// read as one.
inline std::wstring HoldText(int v)
{
    return v > kHoldMaxSec ? std::wstring(L"always") : FormatW(L"%d s", v);
}

// The clipping threshold reads as "full scale" at 0 rather than "0 dB", which
// is the same number said in the way people actually mean it.
inline std::wstring ClipThreshText(int db)
{
    return db == 0 ? std::wstring(L"full scale") : FormatW(L"%d dB", db);
}

// The compressor's makeup readout says the figure either way. On automatic it
// is the one worked out from the threshold and the ratio.
inline std::wstring CompMakeupText(bool automatic, int manualDb, int threshDb, int ratio)
{
    if (automatic)
        return FormatW(L"%+.0f dB, worked out",
                       AutoMakeupDb((double)threshDb, (double)ratio));
    return FormatW(L"%+d dB", manualDb);
}

inline std::wstring PeqQText(int tenths) { return FormatW(L"%.1f", (double)tenths / 10.0); }

// What a packet really holds. The asked-for length is a wish: a datagram has
// to arrive whole, so a long packet of deep samples gets cut down, and saying
// so is better than leaving somebody to wonder why 10 ms behaves like 7.
inline std::wstring PacketText(int askedMs, int frames, int rate)
{
    const int realMs10 = rate > 0 ? frames * 10000 / rate : 0;   // tenths of a ms
    return FormatW(L"%d ms asked, %d frames (%d.%d ms)", askedMs, frames,
                   realMs10 / 10, realMs10 % 10);
}

// The two pitch sliders are one number, so the line under them says what the
// number actually comes to. Reading "3 semitones" and "-50 cents" back
// separately leaves whoever is listening to work out that it is two and a half
// semitones up, every time either slider moves.
inline std::wstring PitchSummaryText(int semis, int cents, int quality)
{
    std::wstring line = PitchText(semis, cents);
    if (semis != 0 || cents != 0)
        line += FormatW(L", delaying by about %d ms",
                        PitchQualityMs(quality < 0 ? PQ_BEST : quality));
    else
        line += L", so the block does nothing and delays nothing";
    return line;
}

// ---- the application list -------------------------------------------------

// A row per program: what it is called, what the person using it calls it,
// and whether it is playing, merely running, or neither. The state is spelled
// out rather than left to the order of the rows, because the order of the
// rows is not something a screen reader conveys.
inline std::wstring AppRowText(const std::wstring& exeName, const std::wstring& displayName,
                               bool playing, bool running)
{
    std::wstring label = exeName;
    if (!displayName.empty() && !IEquals(displayName, exeName))
    {
        // A window title can be a whole sentence, and the part that says
        // which program this is comes at the start of it.
        std::wstring title = displayName;
        if (title.size() > 60) title = title.substr(0, 57) + L"...";
        label += L" (" + title + L")";
    }
    label += playing ? L" - playing audio"
           : running ? L" - running"
                     : L" - not running";
    return label;
}

// How many are ticked, said plainly, because a list of checkboxes does not
// tell you its own total and more than one is the point of the thing.
inline std::wstring AppNoteText(int mode, size_t ticked, bool wait)
{
    if (mode != AS_NAMED)
        return L"This block goes by whatever is in front, so the list above is "
               L"not used. A block that goes by what is in front ignores the "
               L"Dock, Spotlight, the application switcher and Notification "
               L"Centre, and never captures FastRoute itself.";
    if (ticked == 0)
        return L"Nothing ticked. The list is what is playing now, then what has "
               L"a window on screen. For a program with neither, tick Show "
               L"every running program; for one that is not started yet, use "
               L"Add Application and type its name.";
    if (ticked == 1)
        return wait
            ? L"One application, captured with its child processes. The session "
              L"will run whether or not it is started yet, and will pick it up "
              L"when it launches."
            : L"One application, captured with its child processes.";
    return FormatW(L"%zu applications, each captured with its child "
                   L"processes and mixed together in this one block. One "
                   L"of them not running is not a problem: it joins the "
                   L"mix when it starts.%s", ticked,
                   wait ? L" Nor is none of them running, since this block "
                          L"is set to wait."
                        : L"");
}

// ---- recorder -------------------------------------------------------------

// What the recording mode means, which is not obvious from three words in a
// list. The part worth knowing is that a track is not a slice of the mix: it
// is taken at the input block, so nothing below that block is in it.
inline const wchar_t* RecModeNoteText(int mode)
{
    return mode == RM_TRACKS
        ? L"A file per input block above this one, named after the block, taken "
          L"at that block's own volume and before any effect below it. No file "
          L"of the mix. Skipping silence and splitting by size are not applied "
          L"to tracks: they would cut each file in a different place, and "
          L"tracks are worth having because they line up."
        : mode == RM_BOTH
        ? L"The mix in one file, and a file per input block above this one as "
          L"well. The tracks are taken at each block's own volume, before any "
          L"effect below it, so they are not slices of the mixed file."
        : L"One file, of the audio reaching this block - every input above it, "
          L"through every effect above it.";
}

inline const wchar_t* SplitUnitsText(int split)
{
    return split == 1 ? L"minutes of recorded audio"
         : split == 2 ? L"megabytes on disk"
                      : L"";
}

// "16 bit, the default", "24 bit", "32 bit float".
inline std::wstring BitDepthText(int bits)
{
    if (bits == 0 || bits == 16) return L"16 bit, the default";
    if (bits == 32) return L"32 bit float";
    return FormatW(L"%d bit", bits);
}

// ---- buffer ---------------------------------------------------------------

inline std::wstring BufferKeysNote(int bound)
{
    return bound
        ? FormatW(L"%d of 4 actions have a key.", bound)
        : std::wstring(L"No action has a key yet, so there is no way to rewind "
                       L"this block while it is running.");
}

// ---- networked audio ------------------------------------------------------

inline std::wstring NetRecvNoteText(int protocol)
{
    std::wstring note;
    if (protocol == NP_VBAN)
        note = L"VBAN senders are found by being asked rather than by "
               L"announcing themselves, so the list holds the hosts that "
               L"answered. One host can send several streams to the same port, "
               L"and they are told apart by name, so the stream name is what "
               L"decides which one this block takes. Leave it blank to take "
               L"whatever arrives.";
    else
        note = L"A FastRoute sender announces itself twice a second, so the "
               L"list fills itself in. Choosing a row fills in the rest. The "
               L"name is what is followed rather than the address: a sender "
               L"that is restarted is still the same stream.";
    note += L" Name the machine that is sending and this block asks it for "
            L"the audio, so no port has to be opened on this side. Leave it "
            L"blank for a sender on a group, which is joined instead. The "
            L"buffer is how unevenly the network is allowed to deliver before "
            L"it is audible; more of it is more delay.";
    return note;
}

inline std::wstring NetOpusNoteText(int lossPct, bool dtx)
{
    std::wstring note;
    if (lossPct > 0)
        note = FormatW(L"Opus will put a low rate copy of each packet inside "
                       L"the next one, enough to survive %d%% of them going "
                       L"missing, and spend part of the bitrate on it. The "
                       L"receiver rebuilds a lost packet from its successor "
                       L"instead of guessing at it. ", lossPct);
    else
        note = L"With no protection, a lost packet is guessed at from the ones "
               L"before it, and none of the bitrate is spent on redundancy. "
               L"Right on a network that does not lose anything. ";

    if (dtx)
        note += L"Sending nothing during silence saves a great deal on a mostly "
                L"quiet microphone, but the silence then stops arriving rather "
                L"than arriving as silence, which anything measuring the far "
                L"end will notice.";
    else
        note += L"Complexity costs processor time on the sending machine only; "
                L"10 is Opus's own default and is not expensive next to the "
                L"rest of a session.";
    return note;
}

// What the Net Send settings come to, in kilobits and packets, and what the
// chosen mode means. `kbps` and `packetsPerSec` are worked out by the caller
// from the codec, which lives in the net area.
inline std::wstring NetSendNoteText(int kbps, int packetsPerSec, bool vban, bool opus,
                                    const Block& b, int mode)
{
    std::wstring note = FormatW(
        L"At 48 kHz this is about %d kbps, or %d packets a second. ",
        kbps, packetsPerSec);
    if (vban)
        note += L"VBAN carries PCM and two of VB-Audio's own codecs, neither of "
                L"which this can produce, so a VBAN stream goes out as 16 bit "
                L"PCM whatever the codec says. ";
    if (opus)
        note += FormatW(L"Opus is protecting against %d%% loss, at "
                        L"complexity %d, %s bitrate%s. ",
                        b.netOpusLossPct, b.netOpusComplexity,
                        NetOpusRateModeName(b.netOpusRateMode),
                        b.netOpusDtx ? L", silent when the input is" : L"");
    if (kbps > 1000)
        note += L"That is a lot for a wireless link; Opus or FLAC would be "
                L"kinder to one. ";
    if (mode == NM_MULTICAST)
        note += L"A group costs the sender the same however many are "
                L"listening, but it is a local network mechanism: no internet "
                L"provider carries multicast, and a group address has to be "
                L"between 224.0.0.0 and 239.255.255.255. To reach a machine "
                L"somewhere else, send to one host instead.";
    else
        note += L"Leave the address blank and this sender waits on its port for "
                L"receivers to ask, which is the usual way: start this, then "
                L"name this machine in a Net Receive block on the other one. "
                L"That works across subnets, over a VPN and over the internet, "
                L"and needs no port opened on the receiving side, because the "
                L"asking is outbound from there. This machine's port does have "
                L"to be reachable. An address pushes at a receiver instead, for "
                L"one that cannot ask. Nothing here is encrypted - anything "
                L"that finds the port can listen, and anything that reaches it "
                L"will be taken as a sender.";
    return note;
}

// ---- audio interface ------------------------------------------------------

// "256 frames (5.3 ms)", as the buffer size popup lists them.
inline std::wstring BufferFramesText(int frames, int rate)
{
    const double ms = rate > 0 ? (double)frames * 1000.0 / (double)rate : 0.0;
    return FormatW(L"%d frames (%.1f ms)", frames, ms);
}

// What the interface reports, in one line: "48000 Hz, 256 frames (5.3 ms),
// 2 in / 2 out". This is the only place the rate and the buffer are read back
// together, and both matter: the rate because a session clocked elsewhere has
// to match it, and the buffer because it is the session's latency.
inline std::wstring AsioReadbackText(int rate, int frames, int ins, int outs)
{
    return FormatW(L"%d Hz, %s, %d in / %d out", rate,
                   BufferFramesText(frames, rate).c_str(), ins, outs);
}

// Channels are numbered from one here and from zero inside. Every interface
// is labelled from one on its front panel, and the front panel is the thing
// somebody is looking at while they use this.
inline std::wstring AsioChannelText(int index, const std::wstring& name)
{
    if (name.empty()) return FormatW(L"Channel %d", index + 1);
    return FormatW(L"%d. %s", index + 1, name.c_str());
}

// ---- the live window --------------------------------------------------------

// "Microphone — Podcast": which block, in which session, so that VoiceOver
// says what a window is for when it is switched to, and two Gain blocks' windows
// are not both called "Gain".
inline std::wstring BlockWindowTitle(const std::wstring& blockName,
                                     const std::wstring& sessionName)
{
    if (sessionName.empty()) return blockName;
    return blockName + L" \x2014 " + sessionName;
}

// What Command-Z says it will undo, from the name of the control that was
// changed: "Threshold, below which the gate shuts" becomes "Threshold". The
// first clause is the name; the rest explains it, and an Edit menu item that
// long would be read out in full every time the menu was opened. A name that
// is still long, or none at all, is simply "Change".
inline std::wstring UndoNameFor(const std::wstring& controlName)
{
    std::wstring n = controlName;
    const size_t comma = n.find(L',');
    if (comma != std::wstring::npos) n.erase(comma);
    n = Trim(n);
    while (!n.empty() && (n.back() == L':' || n.back() == L'.')) n.pop_back();
    n = Trim(n);
    if (n.empty() || n.size() > 32) return L"Change";
    return n;
}

// A port field: blank is the protocol's own default, written as 0. False for
// anything that is not a port at all, which is left unapplied.
inline bool ParsePort(const std::wstring& text, int* port)
{
    const std::wstring t = Trim(text);
    if (t.empty()) { *port = 0; return true; }
    if (t.size() > 5) return false;
    int v = 0;
    for (wchar_t ch : t)
    {
        if (ch < L'0' || ch > L'9') return false;
        v = v * 10 + (ch - L'0');
    }
    if (v < 1 || v > 65535) return false;
    *port = v;
    return true;
}

inline std::wstring BadPortText(const std::wstring& typed)
{
    return FormatW(L"%s is not a port, so the port is still the one it was. Type "
                   L"a port from 1 to 65535, or leave it blank for the usual one.",
                   Trim(typed).c_str());
}

// Said when a window is changed, not when a recording fails to start, which is
// both later and further from the cause. Not a refusal: the recorder makes the
// folder when it first writes a file, and a folder on a drive that is not
// plugged in at the moment is a legitimate thing to want.
inline std::wstring FolderMissingText(const std::wstring& dir)
{
    return FormatW(L"%s does not exist at the moment. It is made when the first "
                   L"file is written there.", dir.c_str());
}

// An Application block pointed at a list with nothing ticked in it.
inline const wchar_t* NoAppTickedText()
{
    return L"No application is ticked, so this block will not start. Tick one or "
           L"more in the list, or use Add Application to name one that is not "
           L"playing anything yet. You can also point this block at whatever is in "
           L"front instead, which needs no list at all.";
}

}  // namespace blocktext
