// The decisions behind the dialogs: the schedule's date arithmetic, what the
// quit question says, the hotkey notes and refusals, Settings' notes, the
// names of the sheets' buttons, the action rows, the error log's text, export
// file names and the import report. No windows.
#include "harness.h"
#include "ui/dialogs_logic.h"
#include "keys.h"

using dlg::CivilTime;

static CivilTime At(int y, int mo, int d, int h, int mi)
{
    CivilTime t;
    t.year = y; t.month = mo; t.day = d; t.hour = h; t.minute = mi;
    return t;
}

static bool Same(const CivilTime& a, const CivilTime& b)
{
    return a.year == b.year && a.month == b.month && a.day == b.day &&
           a.hour == b.hour && a.minute == b.minute;
}

static bool Contains(const std::wstring& s, const wchar_t* part)
{
    return s.find(part) != std::wstring::npos;
}

static void Dates()
{
    // The calendar both ways, at the edges that catch people out.
    CHECK(dlg::DaysFromCivil(1970, 1, 1) == 0);
    CHECK(dlg::DaysFromCivil(2000, 3, 1) - dlg::DaysFromCivil(2000, 2, 28) == 2);  // leap
    CHECK(dlg::DaysFromCivil(1900, 3, 1) - dlg::DaysFromCivil(1900, 2, 28) == 1);  // not leap
    for (long long z = -800000; z < 800000; z += 997)
    {
        int y, m, d;
        dlg::CivilFromDays(z, &y, &m, &d);
        CHECK(dlg::DaysFromCivil(y, m, d) == z);
    }

    // Minutes from now, within the day and across every kind of boundary.
    CHECK(Same(dlg::AddMinutes(At(2026, 12, 12, 9, 0), 90), At(2026, 12, 12, 10, 30)));
    CHECK(Same(dlg::AddMinutes(At(2026, 12, 12, 23, 30), 45), At(2026, 12, 13, 0, 15)));
    CHECK(Same(dlg::AddMinutes(At(2026, 12, 31, 23, 59), 1), At(2027, 1, 1, 0, 0)));
    CHECK(Same(dlg::AddMinutes(At(2028, 2, 28, 22, 0), 180), At(2028, 2, 29, 1, 0)));
    CHECK(Same(dlg::AddMinutes(At(2026, 2, 28, 22, 0), 180), At(2026, 3, 1, 1, 0)));
    CHECK(Same(dlg::AddMinutes(At(2026, 4, 30, 12, 0), 24 * 60), At(2026, 5, 1, 12, 0)));
    // The longest the dialog allows: thirty days.
    CHECK(Same(dlg::AddMinutes(At(2026, 12, 12, 9, 0), dlg::kScheduleMaxMinutes),
               At(2027, 1, 11, 9, 0)));
    CHECK(Same(dlg::AddMinutes(At(2026, 1, 1, 0, 0), -1), At(2025, 12, 31, 23, 59)));

    // A one-off at a time of day: today if it is still to come, tomorrow if
    // it has gone - and this very minute has gone.
    CHECK(Same(dlg::NextTimeOfDay(At(2026, 12, 12, 9, 0), 14, 30), At(2026, 12, 12, 14, 30)));
    CHECK(Same(dlg::NextTimeOfDay(At(2026, 12, 12, 15, 0), 14, 30), At(2026, 12, 13, 14, 30)));
    CHECK(Same(dlg::NextTimeOfDay(At(2026, 12, 12, 14, 30), 14, 30), At(2026, 12, 13, 14, 30)));
    CHECK(Same(dlg::NextTimeOfDay(At(2026, 12, 12, 14, 29), 14, 30), At(2026, 12, 12, 14, 30)));
    CHECK(Same(dlg::NextTimeOfDay(At(2026, 12, 31, 23, 0), 6, 0), At(2027, 1, 1, 6, 0)));
    CHECK(Same(dlg::NextTimeOfDay(At(2027, 2, 28, 8, 0), 7, 0), At(2027, 3, 1, 7, 0)));
}

static void QuitQuestion()
{
    CHECK_EQ_W(dlg::RunningSessionLabel(L""), L"An unnamed session");
    CHECK_EQ_W(dlg::RunningSessionLabel(L"Podcast"), L"Podcast");

    std::wstring one = dlg::ConfirmExitText({ L"Podcast" }, false);
    CHECK(one.compare(0, 22, L"\"Podcast\" is running.\n") == 0);
    CHECK(Contains(one, L"Quitting FastRoute stops them."));
    CHECK(!Contains(one, L"Later"));

    std::wstring two = dlg::ConfirmExitText({ L"Podcast", L"Game" }, false);
    CHECK(two.compare(0, 25, L"2 sessions are running:\n\n") == 0);
    CHECK(Contains(two, L"    Podcast\n    Game\n"));

    std::wstring upd = dlg::ConfirmExitText({ L"Podcast" }, true);
    CHECK(Contains(upd, L"Installing the update stops them"));
    CHECK(Contains(upd, L"Later costs nothing"));
    CHECK(!Contains(upd, L"Quitting"));

    // The headline is the question, and it names what the buttons do.
    CHECK(Contains(dlg::ConfirmExitTitle(false), L"Quit FastRoute"));
    CHECK(Contains(dlg::ConfirmExitTitle(true), L"Install the update"));
}

static dlg::HotkeyFields Fields(bool on, int mods, const wchar_t* typed, bool global = true,
                                bool macKey = true)
{
    dlg::HotkeyFields f;
    f.key.enabled = on;
    f.key.mods = mods;
    f.typed = typed;
    f.key.vk = KeyFromName(typed);
    f.key.global = global;
    f.macKey = macKey;
    return f;
}

static void HotkeyNotes()
{
    const wchar_t* does = L"does it everywhere.";
    const wchar_t* off = L"Nothing set.";
    const wchar_t* win = L"does it here.";

    CHECK_EQ_W(dlg::HotkeyNote(Fields(false, HK_WIN, L"R"), does, off, win), off);
    CHECK(Contains(dlg::HotkeyNote(Fields(true, HK_WIN, L""), does, off, win),
                   L"Type the name of a key"));
    CHECK(Contains(dlg::HotkeyNote(Fields(true, HK_WIN, L"Banana"), does, off, win),
                   L"There is no key called Banana."));
    CHECK(Contains(dlg::HotkeyNote(Fields(true, HK_WIN, L"Insert", true, false), does, off, win),
                   L"Insert is not a key a Mac keyboard has."));
    CHECK(Contains(dlg::HotkeyNote(Fields(true, 0, L"R"), does, off, win),
                   L"Control, Option, Shift or Command"));
    CHECK_EQ_W(dlg::HotkeyNote(Fields(true, HK_WIN | HK_SHIFT, L"left arrow"), does, off, win),
               L"Shift+Command+Left Arrow does it everywhere.");
    CHECK_EQ_W(dlg::HotkeyNote(Fields(true, HK_WIN, L"f5", false), does, off, win),
               L"Command+F5 does it here.");
    // Settings offers no scope, so the global sentence stands either way.
    CHECK_EQ_W(dlg::HotkeyNote(Fields(true, HK_WIN, L"f5", false), does, off, nullptr),
               L"Command+F5 does it everywhere.");
    // Control with Option is VoiceOver's, and the note says so.
    CHECK(Contains(dlg::HotkeyNote(Fields(true, HK_CTRL | HK_ALT, L"R"), does, off, win),
                   L"VoiceOver"));
    CHECK(!Contains(dlg::HotkeyNote(Fields(true, HK_CTRL | HK_SHIFT, L"R"), does, off, win),
                    L"VoiceOver"));

    // Refusals on the way out.
    CHECK(dlg::HotkeyRefusal(Fields(false, 0, L""), true).empty());
    CHECK(dlg::HotkeyRefusal(Fields(true, HK_WIN | HK_ALT, L"Page Up"), false).empty());
    CHECK(Contains(dlg::HotkeyRefusal(Fields(true, HK_WIN, L""), false), L"Type the name"));
    CHECK(Contains(dlg::HotkeyRefusal(Fields(true, HK_WIN, L"zz top"), false),
                   L"There is no key called zz top."));
    CHECK(Contains(dlg::HotkeyRefusal(Fields(true, HK_WIN, L"Scroll Lock", true, false), false),
                   L"not a key a Mac keyboard has"));
    CHECK(Contains(dlg::HotkeyRefusal(Fields(true, 0, L"R"), true), L"global hotkey"));
    CHECK(!Contains(dlg::HotkeyRefusal(Fields(true, 0, L"R"), false), L"global"));
}

static void SettingsNotes()
{
    // Off is off, whatever the fields still remember; on compares everything
    // that decides what gets registered.
    Hotkey a, b;
    a.mods = HK_WIN; a.vk = 'R';
    CHECK(dlg::SameHotkey(a, b));
    a.enabled = b.enabled = true;
    CHECK(!dlg::SameHotkey(a, b));
    b.mods = HK_WIN; b.vk = 'R';
    CHECK(dlg::SameHotkey(a, b));
    b.global = false;
    CHECK(!dlg::SameHotkey(a, b));
    b.global = true;
    b.mods |= HK_SHIFT;
    CHECK(!dlg::SameHotkey(a, b));

    // Half a hotkey: what is missing, and which key still works meanwhile.
    Hotkey kept;
    kept.enabled = true; kept.mods = HK_WIN | HK_SHIFT; kept.vk = 'R';
    CHECK_EQ_W(dlg::PendingHotkeyNote(L"Choose a modifier.", kept),
               L"Choose a modifier. Until then, Shift+Command+R stays the hotkey.");
    CHECK_EQ_W(dlg::PendingHotkeyNote(L"Choose a modifier.", Hotkey()),
               L"Choose a modifier. Until then, there is no hotkey.");

    // Refused by the system: why, and that the old key is back.
    CHECK_EQ_W(dlg::RefusedHotkeyNote(L"Taken.", kept),
               L"Taken. Shift+Command+R is still the hotkey.");
    CHECK_EQ_W(dlg::RefusedHotkeyNote(L"", Hotkey()),
               L"That hotkey could not be registered. There is still no hotkey.");

    // The recording folder is only remarked on when it is not there.
    CHECK(dlg::RecordFolderNote(L"", false).empty());
    CHECK(dlg::RecordFolderNote(L"/Volumes/Rec", true).empty());
    CHECK(Contains(dlg::RecordFolderNote(L"/Volumes/Rec", false),
                   L"/Volumes/Rec does not exist at the moment."));

    CHECK(Contains(dlg::ScanResultText(0, 1), L"in 1 folder or among"));
    CHECK(Contains(dlg::ScanResultText(0, 3), L"in 3 folders"));
    CHECK(Contains(dlg::ScanResultText(1, 2), L"1 plugin found."));
    CHECK(Contains(dlg::ScanResultText(12, 2), L"12 plugins found."));
}

static void SheetButtons()
{
    // Named for what they do, from the caption the caller already gives.
    CHECK_EQ_W(dlg::NameActionTitle(L"New Session"), L"Create");
    CHECK_EQ_W(dlg::NameActionTitle(L"Rename Session"), L"Rename");
    CHECK_EQ_W(dlg::NameActionTitle(L"Rename Block"), L"Rename");
    CHECK_EQ_W(dlg::NameActionTitle(L"Add Application"), L"Add");
    CHECK_EQ_W(dlg::NameActionTitle(L"Exclude Application"), L"Add");
    CHECK_EQ_W(dlg::NameActionTitle(L"Name"), L"Save");
    CHECK_EQ_W(dlg::NameActionTitle(L""), L"Save");
    CHECK_EQ_W(dlg::NameActionTitle(L"Ne"), L"Save");
}

static void ActionsAndLog()
{
    Hotkey none;
    CHECK_EQ_W(dlg::ActionRowText(BA_REWIND, none), L"Rewind: none");
    Hotkey k;
    k.enabled = true; k.mods = HK_WIN | HK_SHIFT; k.vk = VK_LEFT;
    CHECK(dlg::ActionRowText(BA_REWIND, k).compare(0, 8, L"Rewind: ") == 0);
    CHECK(Contains(dlg::ActionRowText(BA_REWIND, k), L"Shift+Command+Left Arrow"));
    CHECK(Contains(dlg::ActionNote(BA_SAVE, k), L"Shift+Command+Left Arrow will write"));
    CHECK(!Contains(dlg::ActionNote(BA_SAVE, k), L"only works while"));
    k.global = false;
    CHECK(Contains(dlg::ActionNote(BA_SAVE, k), L"only works while a FastRoute window"));
    CHECK(dlg::ActionNote(BA_LIVE, none).compare(0, 30, L"No key is set, so nothing will") == 0);

    CHECK_EQ_W(dlg::ErrorLogText({}),
               L"No errors have been reported since FastRoute started.");
    std::vector<LogEntry> log = { { L"14:03:22", L"First." }, { L"14:05:00", L"Second." } };
    CHECK_EQ_W(dlg::ErrorLogText(log), L"14:03:22  First.\n\n14:05:00  Second.");
}

static void ExportImport()
{
    CHECK_EQ_W(dlg::SafeFileName(L"Podcast"), L"Podcast");
    CHECK_EQ_W(dlg::SafeFileName(L"Mic/Game: \"live\""), L"Mic-Game- -live-");
    CHECK_EQ_W(dlg::SafeFileName(L"..."), L"session");
    CHECK_EQ_W(dlg::SafeFileName(L".hidden"), L"hidden");
    CHECK_EQ_W(dlg::SafeFileName(L"trailing. "), L"trailing");
    CHECK_EQ_W(dlg::SafeFileName(L""), L"session");

    ImportReport clean;
    CHECK_EQ_W(dlg::ImportReportText(L"Podcast", 1, clean, false),
               L"\"Podcast\" was imported, with 1 block.");
    ImportReport rep;
    rep.rematched = 2;
    rep.unmatched = { L"Microphone (USB Audio)" };
    std::wstring said = dlg::ImportReportText(L"Podcast", 4, rep, true);
    CHECK(Contains(said, L"with 4 blocks."));
    CHECK(Contains(said, L"2 blocks' devices were found again by name"));
    CHECK(Contains(said, L"1 block is pointing at a device this Mac has not got, so it"));
    CHECK(Contains(said, L"\n    Microphone (USB Audio)"));
    CHECK(Contains(said, L"Another session is called that too."));
    rep.rematched = 1;
    rep.unmatched.push_back(L"Speakers");
    said = dlg::ImportReportText(L"Podcast", 4, rep, false);
    CHECK(Contains(said, L"One block's device was found again"));
    CHECK(Contains(said, L"2 blocks are pointing at a device this Mac has not got, so they"));
    CHECK(!Contains(said, L"Another session"));

    // The Windows build writes a byte order mark; it is not part of the JSON.
    CHECK_EQ_W(dlg::SessionFileText("\xEF\xBB\xBF{\"a\":1}"), L"{\"a\":1}");
    CHECK_EQ_W(dlg::SessionFileText("{}"), L"{}");

    // A session exported here reads back through the same path the import
    // takes, BOM or not.
    Session s;
    s.name = L"Round trip";
    Block b;
    b.typeId = BT_EFFECT_GAIN;
    s.blocks.push_back(b);
    const std::string bytes = Utf8(SessionToText(s));
    Session back;
    std::wstring err;
    CHECK(SessionFromText(dlg::SessionFileText(bytes), back, &err));
    CHECK_EQ_W(back.name, L"Round trip");
    CHECK(SessionFromText(dlg::SessionFileText("\xEF\xBB\xBF" + bytes), back, &err));
    // And anything else is refused with a sentence.
    CHECK(!SessionFromText(dlg::SessionFileText("RIFF....WAVEfmt "), back, &err));
    CHECK(!err.empty());
}

void RunTests()
{
    Dates();
    QuitQuestion();
    HotkeyNotes();
    SettingsNotes();
    SheetButtons();
    ActionsAndLog();
    ExportImport();
}
