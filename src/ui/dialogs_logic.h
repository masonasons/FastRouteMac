#pragma once
// ---------------------------------------------------------------------------
// The decisions behind the dialogs in dialogs.mm, kept apart from AppKit.
//
// Every function here is a sentence or a sum: what the exit question says,
// what a hotkey's note says while it is being typed, which day "in ninety
// minutes" lands on. None of them needs a window to be right, so they live
// where tests/test_dialogs_logic.cpp can check them without one. dialogs.mm
// reads the controls, hands the values to these, and puts the answer on
// screen.
//
// Header only, and plain C++, because the test harnesses link the core
// library and not the application.
// ---------------------------------------------------------------------------
#include <cwchar>
#include <string>
#include <vector>

#include "util.h"
#include "model.h"

namespace dlg {

// ---------------------------------------------------------------------------
// Dates, for the schedule dialog
//
// A time on the wall clock, to the minute. The schedule stores its one-off
// dates like this, so the dialog's arithmetic is done like this too: by the
// calendar, never by adding one to the day and hoping it is a real date.
// ---------------------------------------------------------------------------
struct CivilTime
{
    int year = 1970, month = 1, day = 1;
    int hour = 0, minute = 0;
};

// Days since 1970-01-01 for a proleptic Gregorian date, and back. Howard
// Hinnant's algorithms: exact for every date anyone will schedule anything on,
// and no time zone or C library in the way.
inline long long DaysFromCivil(int y, int m, int d)
{
    y -= m <= 2;
    const long long era = (y >= 0 ? y : y - 399) / 400;
    const unsigned yoe = (unsigned)(y - era * 400);
    const unsigned doy = (unsigned)((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1);
    const unsigned doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + (long long)doe - 719468;
}

inline void CivilFromDays(long long z, int* y, int* m, int* d)
{
    z += 719468;
    const long long era = (z >= 0 ? z : z - 146096) / 146097;
    const unsigned doe = (unsigned)(z - era * 146097);
    const unsigned yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const long long yy = (long long)yoe + era * 400;
    const unsigned doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const unsigned mp = (5 * doy + 2) / 153;
    *d = (int)(doy - (153 * mp + 2) / 5 + 1);
    *m = (int)(mp < 10 ? mp + 3 : mp - 9);
    *y = (int)(yy + (*m <= 2));
}

// `t` moved on by `minutes`, across midnight, month ends, leap days and year
// ends as the calendar has them. Wall clock arithmetic, as the Windows build's
// FILETIME sum on local time was: a start "in 90 minutes" across a change to
// summer time lands where the clock says, which is what the list then shows.
inline CivilTime AddMinutes(const CivilTime& t, long long minutes)
{
    long long total = DaysFromCivil(t.year, t.month, t.day) * 1440
                    + t.hour * 60 + t.minute + minutes;
    long long days = total / 1440;
    long long rem = total % 1440;
    if (rem < 0) { rem += 1440; --days; }
    CivilTime out;
    CivilFromDays(days, &out.year, &out.month, &out.day);
    out.hour = (int)(rem / 60);
    out.minute = (int)(rem % 60);
    return out;
}

// A one-off at a time of day means the next time that time comes round,
// which is today if it has not been yet and tomorrow if it has - including
// this very minute, which is already under way.
inline CivilTime NextTimeOfDay(const CivilTime& now, int hour, int minute)
{
    CivilTime at = now;
    if (now.hour > hour || (now.hour == hour && now.minute >= minute))
        at = AddMinutes(now, 24 * 60);
    at.hour = hour;
    at.minute = minute;
    return at;
}

// The longest anything may be put off or left running from the dialog: a
// month, as the Windows dialog allowed.
static const int kScheduleMaxMinutes = 60 * 24 * 30;

// ---------------------------------------------------------------------------
// Exiting while sessions are running
// ---------------------------------------------------------------------------

// A session as the exit question names it.
inline std::wstring RunningSessionLabel(const std::wstring& name)
{
    return name.empty() ? std::wstring(L"An unnamed session") : name;
}

// The exit question's headline: what NSAlert shows in bold and VoiceOver reads
// first, so it is the question itself, with the details under it.
inline std::wstring ConfirmExitTitle(bool forUpdate)
{
    return forUpdate ? L"Install the update while sessions are running?"
                     : L"Quit FastRoute while sessions are running?";
}

// What the exit question says. Names what is running, because "sessions are
// running" is not enough to decide on when the answer depends on which.
inline std::wstring ConfirmExitText(const std::vector<std::wstring>& names, bool forUpdate)
{
    std::wstring text;
    if (names.size() == 1)
        text = FormatW(L"\"%s\" is running.\n\n", names.front().c_str());
    else
    {
        text = FormatW(L"%zu sessions are running:\n\n", names.size());
        for (const std::wstring& n : names) text += L"    " + n + L"\n";
        text += L"\n";
    }

    if (forUpdate)
    {
        // An update is not a quit: FastRoute comes back by itself. What
        // somebody is being asked to accept is the gap, which for a
        // recording means one file ending and another beginning.
        text += L"Installing the update stops them, replaces FastRoute and "
                L"starts it again. Any recording in progress is closed "
                L"properly first, so nothing already recorded is lost - but "
                L"the sessions do not start themselves again unless they are "
                L"set to run at startup.\n\n"
                L"The download is kept either way, so Later costs nothing but "
                L"the wait.";
    }
    else
    {
        text += L"Quitting FastRoute stops them. Any recording in progress is "
                L"closed properly first, so no recording is lost.";
    }
    return text;
}

// ---------------------------------------------------------------------------
// Hotkey fields
// ---------------------------------------------------------------------------

// What the hotkey fields hold, read back. `typed` is the key field's text,
// trimmed; `macKey` is whether the key it names exists on a Mac keyboard,
// which only the hotkeys layer can say.
struct HotkeyFields
{
    Hotkey       key;
    std::wstring typed;
    bool         macKey = true;
};

static const wchar_t* const kKeyExamples =
    L"a letter or a digit, F1 to F20, Left Arrow, Home, Page Up, Num 7, or a "
    L"media key such as Media Play.";

// The running commentary under the fields. `does` completes "<hotkey> ...";
// `doesWindow` is the same sentence for a key that only works while a
// FastRoute window is in front, or null where there is no choice of scope.
inline std::wstring HotkeyNote(const HotkeyFields& f, const wchar_t* does,
                               const wchar_t* whenOff, const wchar_t* doesWindow)
{
    const Hotkey& h = f.key;
    if (!h.enabled)
        return whenOff;
    if (f.typed.empty())
        return L"Type the name of a key: a letter or a digit, F1 to F20, Left "
               L"Arrow, Right Arrow, Up Arrow, Down Arrow, Home, End, Page Up, "
               L"Page Down, Forward Delete, Space, Delete, Num 0 to Num 9, or a "
               L"media key such as Media Play or Volume Up.";
    if (h.vk == 0)
        return FormatW(L"There is no key called %s. Try %s", f.typed.c_str(), kKeyExamples);
    if (!f.macKey)
        return FormatW(L"%s is not a key a Mac keyboard has. Try %s",
                       KeyName(h.vk).c_str(), kKeyExamples);
    if (h.mods == 0)
        return L"Choose at least one of Control, Option, Shift or Command. A "
               L"hotkey with no modifier would take that key away from every "
               L"other program on the Mac.";

    std::wstring note = FormatW(L"%s %s", HotkeyText(h).c_str(),
                                (!h.global && doesWindow) ? doesWindow : does);
    // Control with Option is VoiceOver's own modifier. The key is not refused
    // - somebody not using VoiceOver may want it - but a VoiceOver user is
    // told before finding out the hard way that VoiceOver answers it first.
    if ((h.mods & HK_CTRL) && (h.mods & HK_ALT))
        note += L" Control with Option is VoiceOver's own modifier, so while "
                L"VoiceOver is running it may take this key first.";
    return note;
}

// Why the fields cannot be kept as they are, or empty when they can. A hotkey
// sheet says it when its Set button is pressed, and keeps the sheet open;
// Settings checks it before putting a key into effect. Either way a name that
// was not understood never becomes a key that is quietly unset, which is the
// worst of the outcomes. `showHide` is true for Settings' own key, whose
// sentence says it is global.
inline std::wstring HotkeyRefusal(const HotkeyFields& f, bool showHide)
{
    if (!f.key.enabled) return std::wstring();
    if (f.typed.empty())
        return FormatW(L"Type the name of a key - %s", kKeyExamples);
    if (f.key.vk == 0)
        return FormatW(L"There is no key called %s.\n\nTry %s", f.typed.c_str(),
                       kKeyExamples);
    if (!f.macKey)
        return FormatW(L"%s is not a key a Mac keyboard has.\n\nTry %s",
                       KeyName(f.key.vk).c_str(), kKeyExamples);
    if (f.key.mods == 0)
        return showHide
            ? std::wstring(L"Choose at least one of Control, Option, Shift or "
                           L"Command for the global hotkey.")
            : std::wstring(L"Choose at least one of Control, Option, Shift or "
                           L"Command for the hotkey.");
    return std::wstring();
}

// Whether two hotkeys would register the same thing. A key that is off is off,
// whatever its fields still remember.
inline bool SameHotkey(const Hotkey& a, const Hotkey& b)
{
    if (a.enabled != b.enabled) return false;
    if (!a.enabled) return true;
    return a.mods == b.mods && a.vk == b.vk && a.global == b.global;
}

// Settings puts its show and hide key into effect as the fields change, so
// while they hold half a hotkey - no key yet, or no modifier - the note says
// what is missing and which key is still the one that works.
inline std::wstring PendingHotkeyNote(const std::wstring& note, const Hotkey& inEffect)
{
    if (inEffect.Set())
        return note + FormatW(L" Until then, %s stays the hotkey.",
                              HotkeyText(inEffect).c_str());
    return note + L" Until then, there is no hotkey.";
}

// What Settings says when the system will not have a hotkey: why, and that
// the one before it has been put back.
inline std::wstring RefusedHotkeyNote(const std::wstring& err, const Hotkey& kept)
{
    std::wstring note = err.empty() ? std::wstring(L"That hotkey could not be registered.")
                                    : err;
    if (kept.Set())
        note += FormatW(L" %s is still the hotkey.", HotkeyText(kept).c_str());
    else
        note += L" There is still no hotkey.";
    return note;
}

// ---------------------------------------------------------------------------
// Settings' other notes
// ---------------------------------------------------------------------------

// Under the default recording folder. Nothing to say about a folder that is
// there (or about none, which means the Music folder). A folder that is not is
// said at once, beside the field, rather than when a recording fails to start,
// which is both later and further from the cause - and it is a remark, not a
// refusal: a folder on a drive that is not plugged in at the moment is a
// legitimate thing to want.
inline std::wstring RecordFolderNote(const std::wstring& folder, bool exists)
{
    if (folder.empty() || exists) return std::wstring();
    return FormatW(L"%s does not exist at the moment. New Recorder blocks are set "
                   L"to it all the same, and a recorder makes it when it first "
                   L"writes there.", folder.c_str());
}

// What a plugin scan found, said beside the folder list when it finishes.
inline std::wstring ScanResultText(size_t found, size_t folders)
{
    if (found == 0)
        return FormatW(L"No plugins were found in %zu folder%s or among the Audio "
                       L"Units.", folders, folders == 1 ? L"" : L"s");
    return FormatW(L"%zu plugin%s found. They are in the blocks library under "
                   L"External Effects.", found, found == 1 ? L"" : L"s");
}

// ---------------------------------------------------------------------------
// The buttons of the sheets
// ---------------------------------------------------------------------------

// A Mac sheet's action button says what it does. The name prompt is shared by
// several questions, and its caption already says which: "New Session" creates,
// "Rename Block" renames, "Add Application" and "Exclude Application" add to a
// list. Anything else saves what was typed.
inline std::wstring NameActionTitle(const std::wstring& caption)
{
    auto starts = [&caption](const wchar_t* p) {
        return caption.compare(0, wcslen(p), p) == 0;
    };
    if (starts(L"New"))                       return L"Create";
    if (starts(L"Rename"))                    return L"Rename";
    if (starts(L"Add") || starts(L"Exclude")) return L"Add";
    return L"Save";
}

// ---------------------------------------------------------------------------
// The action hotkeys list and its note
// ---------------------------------------------------------------------------

// One row: the action, then its key, so a screen reader gets both together
// rather than a column of names and a column of keys to hold in your head.
inline std::wstring ActionRowText(int action, const Hotkey& k)
{
    return FormatW(L"%s: %s", BlockActionName(action),
                   k.Set() ? HotkeyScopeText(k).c_str() : L"none");
}

inline std::wstring ActionNote(int action, const Hotkey& k)
{
    if (k.Set())
    {
        std::wstring note = FormatW(L"%s will %s", HotkeyText(k).c_str(),
                                    BlockActionDescription(action));
        if (!k.global) note += L" It only works while a FastRoute window is in front.";
        return note;
    }
    return FormatW(L"No key is set, so nothing will %s", BlockActionDescription(action));
}

// ---------------------------------------------------------------------------
// The error log
// ---------------------------------------------------------------------------

// Every entry as "14:03:22  text", oldest first, a blank line between them so
// that a paragraph of an error reads as one.
inline std::wstring ErrorLogText(const std::vector<LogEntry>& entries)
{
    if (entries.empty())
        return L"No errors have been reported since FastRoute started.";
    std::wstring out;
    for (const LogEntry& e : entries)
    {
        if (!out.empty()) out += L"\n\n";
        out += e.when + L"  " + e.text;
    }
    return out;
}

// ---------------------------------------------------------------------------
// Export and import
// ---------------------------------------------------------------------------

// A file name that cannot fail to be created, out of a session name that can
// hold anything the user typed. The Windows set of forbidden characters is
// kept as well as the Mac's own slash and colon, so a file made here can be
// sent to somebody on Windows and saved under the same name there.
inline std::wstring SafeFileName(const std::wstring& name)
{
    std::wstring out;
    for (wchar_t c : name)
    {
        if (wcschr(L"\\/:*?\"<>|", c)) out += L'-';
        else if (c >= L' ')            out += c;
    }
    while (!out.empty() && (out.back() == L'.' || out.back() == L' ')) out.pop_back();
    // A leading dot would make it a hidden file in the Finder.
    while (!out.empty() && out.front() == L'.') out.erase(out.begin());
    return out.empty() ? std::wstring(L"session") : out;
}

// What an import did, in full. The devices are the part worth reading: a
// session imported from another Mac may be pointing at nothing.
inline std::wstring ImportReportText(const std::wstring& name, size_t blocks,
                                     const ImportReport& rep, bool nameTaken)
{
    std::wstring said = FormatW(L"\"%s\" was imported, with %zu block%s.",
                                name.c_str(), blocks, blocks == 1 ? L"" : L"s");
    if (rep.rematched == 1)
        said += L"\n\nOne block's device was found again by name and re-pointed "
                L"at this Mac's copy of it.";
    else if (rep.rematched > 1)
        said += FormatW(L"\n\n%d blocks' devices were found again by name and "
                        L"re-pointed at this Mac's copies of them.", rep.rematched);
    if (!rep.unmatched.empty())
    {
        said += FormatW(L"\n\n%zu block%s pointing at a device this Mac has not "
                        L"got, so %s need setting before the session will run:",
                        rep.unmatched.size(),
                        rep.unmatched.size() == 1 ? L" is" : L"s are",
                        rep.unmatched.size() == 1 ? L"it" : L"they");
        for (const std::wstring& n : rep.unmatched) said += L"\n    " + n;
    }
    if (nameTaken)
        said += L"\n\nAnother session is called that too. Rename this one from "
                L"the Session menu.";
    return said;
}

// A file's bytes as the text of a session: UTF-8, with the byte order mark
// the Windows build writes taken off, and Windows line ends left to the JSON
// reader, which treats them as the white space they are.
inline std::wstring SessionFileText(const std::string& bytes)
{
    size_t from = 0;
    if (bytes.size() >= 3 && (unsigned char)bytes[0] == 0xEF &&
        (unsigned char)bytes[1] == 0xBB && (unsigned char)bytes[2] == 0xBF)
        from = 3;
    return Wide(bytes.substr(from));
}

} // namespace dlg
