// ---------------------------------------------------------------------------
// The application's other dialogs: names, hotkeys, action hotkeys, scheduled
// events, the recording folder, export and import, about, the error log,
// settings, and the question asked before quitting.
//
// The Windows build's ui_dialogs.cpp (from the error log to the end, plus the
// action hotkeys and name dialogs) and the export and import half of
// ui_sessions.cpp, rebuilt on the toolkit in controls.h. Each dialog has the
// same controls in the same order as its resource in fastroute.rc, with the
// Windows words changed only where the Mac's are different: Control, Option,
// Shift and Command; the menu bar rather than the notification area; the
// Finder rather than Explorer; Quit rather than Exit.
//
// The sentences and sums the dialogs are built on - what a note says, which
// day a start lands on - are in dialogs_logic.h, where they can be checked
// without a window.
// ---------------------------------------------------------------------------
#import "controls.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "app.h"
#include "dialogs_logic.h"
#include "version.h"
#include "audio/audio.h"
#include "plugins/plugins.h"

#include <algorithm>
#include <ctime>
#include <memory>
#include <thread>

// ---------------------------------------------------------------------------
// Wiring
//
// The toolkit lays the controls out; what happens when one of them changes is
// said here, with a block. The targets are kept in an array that lives as
// long as the dialog's function does, which is as long as the modal loop.
// ---------------------------------------------------------------------------

@interface FRDlgAction : NSObject
@property (nonatomic, copy) void (^block)(void);
- (void)fire:(id)sender;
@end

@implementation FRDlgAction
- (void)fire:(id)sender { if (_block) _block(); }
@end

static void OnChange(NSControl* c, NSMutableArray* keep, void (^block)(void))
{
    FRDlgAction* a = [FRDlgAction new];
    a.block = block;
    [keep addObject:a];
    c.target = a;
    c.action = @selector(fire:);
}

// Several controls answering to one target, which is what keeps radio buttons
// a group: AppKit groups radios that share a superview and an action.
static void OnChangeAll(NSArray<NSButton*>* cs, NSMutableArray* keep, void (^block)(void))
{
    FRDlgAction* a = [FRDlgAction new];
    a.block = block;
    [keep addObject:a];
    for (NSButton* b in cs)
    {
        b.target = a;
        b.action = @selector(fire:);
    }
}

// Told about every keystroke in a text field, for a note that follows what is
// being typed. The observer is handed back so it can be removed afterwards.
static id OnTyping(NSTextField* f, void (^block)(void))
{
    return [[NSNotificationCenter defaultCenter]
        addObserverForName:NSControlTextDidChangeNotification object:f queue:nil
                usingBlock:^(NSNotification*) { block(); }];
}

static void StopTyping(id observer)
{
    if (observer) [[NSNotificationCenter defaultCenter] removeObserver:observer];
}

static BOOL On(NSButton* b) { return b.state == NSControlStateValueOn; }
static void SetOn(NSButton* b, bool on)
{
    b.state = on ? NSControlStateValueOn : NSControlStateValueOff;
}

// A row's control enabled or not, together with the label and stepper the
// toolkit put beside it, so a field that does not apply looks it.
static void EnableRow(NSControl* c, BOOL on)
{
    c.enabled = on;
    for (NSView* v in c.superview.subviews)
    {
        if (v == c) continue;
        if ([v isKindOfClass:[NSStepper class]]) ((NSStepper*)v).enabled = on;
        else if ([v isKindOfClass:[NSTextField class]])
            ((NSTextField*)v).textColor = on ? NSColor.labelColor
                                             : NSColor.disabledControlTextColor;
    }
}

static void Focus(FRDialog* d, NSView* v)
{
    if (v) [d.window makeFirstResponder:v];
}

// A whole number typed into a field, within range. Read from the text rather
// than from intValue, which reads "12abc" as 12 and nothing as 0.
static bool ReadInt(NSTextField* f, int lo, int hi, int* out)
{
    const std::wstring s = Trim(WS(f.stringValue));
    if (s.empty() || s.size() > 9) return false;
    long v = 0;
    for (wchar_t c : s)
    {
        if (c < L'0' || c > L'9') return false;
        v = v * 10 + (c - L'0');
    }
    if (v < lo || v > hi) return false;
    *out = (int)v;
    return true;
}

static void Error(NSWindow* owner, const std::wstring& msg)
{
    ErrorBox((__bridge WindowHandle)owner, msg);
}

// A dialog with nothing to cancel: one button, Close, which Return presses.
// Escape closes it too, as it does every dialog here; the toolkit gives
// Escape to Cancel, and there is no Cancel, so it is caught on its way in.
static void RunCloseOnly(FRDialog* d, NSWindow* parent)
{
    d.okTitle = @"Close";
    d.cancelTitle = nil;
    __weak FRDialog* wd = d;
    id monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
        handler:^NSEvent*(NSEvent* e) {
            FRDialog* sd = wd;
            const NSEventModifierFlags mods = e.modifierFlags &
                (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                 NSEventModifierFlagControl | NSEventModifierFlagShift);
            if (sd && e.window == sd.window && e.keyCode == 53 && mods == 0)
            {
                [sd endWith:NO];
                return nil;
            }
            return e;
        }];
    [d runModal:parent];
    [NSEvent removeMonitor:monitor];
}

// ---------------------------------------------------------------------------
// A name
// ---------------------------------------------------------------------------

bool PromptForName(NSWindow* parent, NSString* caption, NSString* label,
                   std::wstring& name)
{
    // A label written for Windows may carry its mnemonic; a Mac label has none.
    NSString* l = [label stringByReplacingOccurrencesOfString:@"&" withString:@""];
    FRDialog* d = [[FRDialog alloc] initWithTitle:caption ? caption : @"Name"];
    NSTextField* field = [d addTextField:l.length ? l : @"Name:" value:NS(name)];
    d.initialFocus = field;

    __block std::wstring value;
    __weak FRDialog* wd = d;
    d.onCommit = ^BOOL(BOOL) {
        std::wstring v = Trim(WS(field.stringValue));
        if (v.empty())
        {
            Error(wd.window, L"Please type a name.");
            Focus(wd, field);
            return NO;
        }
        value = v;
        return YES;
    };
    if (![d runModal:parent]) return false;
    name = value;
    return true;
}

// ---------------------------------------------------------------------------
// The hotkey fields
//
// The hotkey is four checkboxes and a key name rather than a "press the
// combination" box. A box that captures keystrokes wants you to press the
// combination and then shows it back as drawn text, which is exactly the
// arrangement a screen reader has the most trouble with. Checkboxes and a
// named key read correctly, and there is no moment where you have to press a
// key to find out what it does.
//
// The key field is the name of the key, typed. It used to be a list of the
// keys somebody thought to offer, which quietly ruled out every arrow, Home
// and End, the numeric keypad and the media keys. A name has no list to be
// left off. Typing rather than pressing is deliberate as well: a field that
// captured keystrokes would have to swallow Tab to let you bind it, and a
// field you cannot leave without a mouse is not one this application is going
// to ship. KeyFromName is forgiving about case, spaces and the word "arrow",
// and KeyName's own output always reads back, so a field filled from the
// document is always holding something it will accept again.
// ---------------------------------------------------------------------------

struct HotkeyControls
{
    NSButton*    enabled = nil;
    NSButton*    ctrl = nil;
    NSButton*    alt = nil;
    NSButton*    shift = nil;
    NSButton*    cmd = nil;
    NSTextField* key = nil;
    NSButton*    scopeGlobal = nil;      // nil in Settings, whose key is global
    NSButton*    scopeWindow = nil;
    NSTextField* note = nil;
};

static void AddHotkeyControls(FRDialog* d, HotkeyControls& c, NSString* useTitle,
                              bool withScope)
{
    c.enabled = [d addCheckbox:useTitle checked:NO];

    // In the order a Mac menu shows them, which is also the order HotkeyText
    // spells them in.
    c.ctrl  = [NSButton checkboxWithTitle:@"Control" target:nil action:nil];
    c.alt   = [NSButton checkboxWithTitle:@"Option" target:nil action:nil];
    c.shift = [NSButton checkboxWithTitle:@"Shift" target:nil action:nil];
    c.cmd   = [NSButton checkboxWithTitle:@"Command" target:nil action:nil];
    [d addRow:@[ c.ctrl, c.alt, c.shift, c.cmd ]];

    c.key = [d addTextField:@"Key, type its name:" value:@""];

    if (withScope)
    {
        NSArray<NSButton*>* scope = [d addRadios:@"" items:@[
            @"Works in any application",
            @"Only while a FastRoute window is in front" ] selected:0];
        c.scopeGlobal = scope[0];
        c.scopeWindow = scope[1];
    }
    c.note = [d addNote:@""];
}

// Reads the dialog back, so the same code decides what the note says and what
// OK stores.
static dlg::HotkeyFields ReadHotkeyFields(const HotkeyControls& c)
{
    dlg::HotkeyFields f;
    f.key.enabled = On(c.enabled);
    f.key.mods = 0;
    if (On(c.ctrl))  f.key.mods |= HK_CTRL;
    if (On(c.alt))   f.key.mods |= HK_ALT;
    if (On(c.shift)) f.key.mods |= HK_SHIFT;
    if (On(c.cmd))   f.key.mods |= HK_WIN;
    f.typed = Trim(WS(c.key.stringValue));
    f.key.vk = KeyFromName(f.typed);
    // The document's keys are Windows virtual-key codes, and a few of them -
    // Insert, Scroll Lock, the Applications key - have nothing on a Mac
    // keyboard to press. Only the hotkeys layer knows the mapping.
    f.macKey = f.key.vk == 0 || MacKeyCodeForVk(f.key.vk) >= 0;
    // Settings has no scope radios: its show and hide key has to be global,
    // because when the window is gone there is nothing to press a key in.
    f.key.global = !(c.scopeWindow && On(c.scopeWindow));
    return f;
}

static void FillHotkeyFields(HotkeyControls& c, const Hotkey& h)
{
    SetOn(c.enabled, h.enabled);
    SetOn(c.ctrl,  h.mods & HK_CTRL);
    SetOn(c.alt,   h.mods & HK_ALT);
    SetOn(c.shift, h.mods & HK_SHIFT);
    SetOn(c.cmd,   h.mods & HK_WIN);
    // Written back in the spelling this field will read again, so that opening
    // a hotkey and pressing OK without touching anything cannot change it.
    c.key.stringValue = h.vk ? NS(KeyName(h.vk)) : @"";
    if (c.scopeGlobal)
    {
        SetOn(c.scopeGlobal, h.global);
        SetOn(c.scopeWindow, !h.global);
    }
}

// Enables the fields the checkbox governs and writes the running commentary
// underneath.
static void SyncHotkeyFields(const HotkeyControls& c, const wchar_t* does,
                             const wchar_t* whenOff, const wchar_t* doesWindow)
{
    const BOOL on = On(c.enabled);
    for (NSControl* ctl : { (NSControl*)c.ctrl, (NSControl*)c.alt, (NSControl*)c.shift,
                            (NSControl*)c.cmd, (NSControl*)c.scopeGlobal,
                            (NSControl*)c.scopeWindow })
        if (ctl) ctl.enabled = on;
    EnableRow(c.key, on);
    c.note.stringValue = NS(dlg::HotkeyNote(ReadHotkeyFields(c), does, whenOff, doesWindow));
}

// Everything in the fields that would change the note.
static void WatchHotkeyFields(const HotkeyControls& c, NSMutableArray* keep,
                              void (^sync)(void))
{
    for (NSButton* b : { c.enabled, c.ctrl, c.alt, c.shift, c.cmd })
        OnChange(b, keep, sync);
    if (c.scopeGlobal) OnChangeAll(@[ c.scopeGlobal, c.scopeWindow ], keep, sync);
}

// Refuses what cannot be kept, saying why and putting the focus where the
// fault is. True when the fields can be stored.
static bool CheckHotkeyFields(FRDialog* d, const HotkeyControls& c, bool showHide)
{
    const dlg::HotkeyFields f = ReadHotkeyFields(c);
    const std::wstring why = dlg::HotkeyRefusal(f, showHide);
    if (why.empty()) return true;
    Error(d.window, why);
    Focus(d, f.key.vk != 0 && f.macKey ? (NSView*)c.ctrl : (NSView*)c.key);
    return false;
}

// ---------------------------------------------------------------------------
// One session's, one block's or one action's hotkey
//
// The same fields as Settings, because it is the same question. What differs
// is the sentence above them, which is the only thing telling you which of
// possibly several hotkeys you are looking at - and the note below, because
// the three kinds do three different things, and an action key is also the
// only one whose registration comes and goes.
// ---------------------------------------------------------------------------

static void SyncItemHotkeyFields(const HotkeyControls& c, int forWhat)
{
    if (forWhat == HF_SESSION)
    {
        SyncHotkeyFields(c,
            L"will start the session from whatever you are using at the time, "
                L"and stop it again when it is running, with a high tone for "
                L"started and a low one for stopped. It is taken from every "
                L"other program for as long as FastRoute is running.",
            L"This has no hotkey, so the session can only be started from "
                L"FastRoute's own window.",
            L"will start and stop the session while a FastRoute window is in "
                L"front, with a high tone for started and a low one for "
                L"stopped. Every other program keeps that key.");
        return;
    }

    if (forWhat == HF_ACTION)
    {
        SyncHotkeyFields(c,
            L"will do it while the session is running, with a high tone if it "
                L"was done and a low one if there was nothing to do it to. "
                L"Because there is nothing to act on while the session is "
                L"stopped, the key is only taken from other programs while "
                L"that session runs - so the same key can do the same thing in "
                L"every session you have, as long as one of them is running at "
                L"a time.",
            L"This has no hotkey, so it can only be done from FastRoute's own "
                L"window.",
            L"will do it while a FastRoute window is in front and the session "
                L"is running, with a high tone if it was done and a low one if "
                L"there was nothing to do it to. Every other program keeps that "
                L"key, and so does every session of yours that is not running.");
        return;
    }

    SyncHotkeyFields(c,
        L"will switch it on and off from whatever you are using at the time, "
            L"with a high tone for on and a low one for off. It is taken from "
            L"every other program for as long as FastRoute is running, whether "
            L"or not the session is.",
        L"This has no hotkey, so it can only be changed from FastRoute's own "
            L"window.",
        L"will switch it on and off while a FastRoute window is in front, with "
            L"a high tone for on and a low one for off. Every other program "
            L"keeps that key.");
}

bool EditHotkey(NSWindow* parent, const std::wstring& what, Hotkey& hk, int forWhat)
{
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Hotkey"];
    NSMutableArray* keep = [NSMutableArray array];
    [d addNote:NS(FormatW(L"Hotkey for %s.", what.c_str()))];

    HotkeyControls c;
    AddHotkeyControls(d, c, @"Use a hotkey", true);
    FillHotkeyFields(c, hk);
    SyncItemHotkeyFields(c, forWhat);

    void (^sync)(void) = ^{ SyncItemHotkeyFields(c, forWhat); };
    WatchHotkeyFields(c, keep, sync);
    id typing = OnTyping(c.key, sync);
    d.initialFocus = c.enabled;

    __block Hotkey want;
    __weak FRDialog* wd = d;
    d.onCommit = ^BOOL(BOOL) {
        if (!CheckHotkeyFields(wd, c, false)) return NO;
        want = ReadHotkeyFields(c).key;
        return YES;
    };
    const BOOL ok = [d runModal:parent];
    StopTyping(typing);
    if (!ok) return false;
    hk = want;
    return true;
}

// ---------------------------------------------------------------------------
// Action hotkeys
//
// The list is the whole dialog: one row per action the block has, each row
// carrying the action and the key that does it. A row reads as a pair - the
// action, then its key - so a screen reader gets both together rather than a
// column of names and a column of keys to hold in your head at once.
// ---------------------------------------------------------------------------

bool EditBlockActions(NSWindow* parent, Block& b)
{
    const std::vector<int> actions = BlockActionsFor(b.typeId);
    if (actions.empty()) return false;

    // The keys being edited, apart from the block until OK.
    __block std::vector<Hotkey> keys(b.actionKey, b.actionKey + BA_COUNT);
    const std::wstring typeName = b.TypeName();

    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Action Hotkeys"];
    FRList* list = [d addList:@"Actions on this block, and the keys that do them:" rows:5];
    __block NSTextField* note = nil;

    auto selectedAction = [list, &actions]() -> int {
        const NSInteger row = list.selectedRow;
        if (row < 0 || row >= (NSInteger)actions.size()) return -1;
        return actions[(size_t)row];
    };
    void (^fill)(void) = ^{
        NSMutableArray* rows = [NSMutableArray array];
        for (int a : actions) [rows addObject:NS(dlg::ActionRowText(a, keys[(size_t)a]))];
        list.items = rows;
        if (list.selectedRow < 0 && rows.count) list.selectedRow = 0;
    };
    void (^syncNote)(void) = ^{
        const int a = selectedAction();
        note.stringValue = a < 0 ? @"" : NS(dlg::ActionNote(a, keys[(size_t)a]));
    };

    __weak FRDialog* wd = d;
    void (^set)(void) = ^{
        const int a = selectedAction();
        if (a < 0) return;
        Hotkey want = keys[(size_t)a];
        if (EditHotkey(wd.window, FormatW(L"%s on the %s block", BlockActionName(a),
                                          typeName.c_str()),
                       want, HF_ACTION))
        {
            keys[(size_t)a] = want;
            fill();
            syncNote();
        }
        Focus(wd, list.table);
    };
    void (^clear)(void) = ^{
        const int a = selectedAction();
        if (a < 0) return;
        keys[(size_t)a] = Hotkey();
        fill();
        syncNote();
        Focus(wd, list.table);
    };

    [d addRow:@[ [d makeButton:@"Set Hotkey…" action:set],
                 [d makeButton:@"Clear" action:clear] ]];
    note = [d addNote:@""];

    list.onSelect = ^(NSInteger) { syncNote(); };
    list.onActivate = ^(NSInteger) { set(); };
    list.onDelete = ^(NSInteger) { clear(); };
    fill();
    syncNote();
    d.initialFocus = list.table;

    if (![d runModal:parent]) return false;
    for (int a = 0; a < BA_COUNT; ++a) b.actionKey[a] = keys[(size_t)a];
    return true;
}

// ---------------------------------------------------------------------------
// A scheduled event
//
// The two ways of saying when are radio buttons rather than a popup: the
// second one ("in twenty minutes") is not a variant of a time of day, it is a
// different question, and reading them one after the other says so.
//
// Times are two number fields each, an hour and a minute, as the Windows
// dialog had, rather than an NSDatePicker. VoiceOver reads a date picker's
// hour and minute as parts of one element that have to be interacted with
// and walked with the arrow keys, and whether it shows 24 or 12 hours follows
// the system; a labelled field reads "Hour, 9" and Up and Down step it, which
// is the same thing every other number in FastRoute does.
// ---------------------------------------------------------------------------

static dlg::CivilTime LocalNow()
{
    time_t now = time(nullptr);
    struct tm t{};
    localtime_r(&now, &t);
    dlg::CivilTime c;
    c.year = t.tm_year + 1900;
    c.month = t.tm_mon + 1;
    c.day = t.tm_mday;
    c.hour = t.tm_hour;
    c.minute = t.tm_min;
    return c;
}

bool EditScheduleEvent(NSWindow* parent, ScheduleEvent& e)
{
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Scheduled Event"];
    NSMutableArray* keep = [NSMutableArray array];

    std::vector<int> sessionIds;
    NSMutableArray* names = [NSMutableArray array];
    NSInteger sel = 0;
    for (size_t i = 0; i < g_store.sessions.size(); ++i)
    {
        [names addObject:NS(g_store.sessions[i].name)];
        sessionIds.push_back(g_store.sessions[i].id);
        if (g_store.sessions[i].id == e.sessionId) sel = (NSInteger)i;
    }
    NSPopUpButton* session = [d addPopup:@"Session to run:" items:names selected:sel];

    NSArray<NSButton*>* mode = [d addRadios:@"Start:" items:@[
        @"At a time of day",
        @"In this many minutes from now" ] selected:0];
    NSTextField* hour = [d addNumberField:@"Hour:" min:0 max:23 value:e.hour];
    NSTextField* minute = [d addNumberField:@"Minute:" min:0 max:59 value:e.minute];
    NSTextField* inMin = [d addNumberField:@"Minutes from now:" min:1
                                       max:dlg::kScheduleMaxMinutes value:60];
    hour.accessibilityLabel = @"Start hour";
    minute.accessibilityLabel = @"Start minute";

    NSPopUpButton* repeat = [d addPopup:@"Repeat:" items:@[
        @"Once", @"Every day", @"On chosen days of the week" ]
        selected:(e.repeat >= 0 && e.repeat <= 2) ? e.repeat : 0];

    // The week in the order this Mac's calendar starts it, named in its own
    // language. The bits stay Sunday first, as the document has them.
    NSDateFormatter* df = [[NSDateFormatter alloc] init];
    NSArray<NSString*>* shortDays = df.shortStandaloneWeekdaySymbols;
    NSArray<NSString*>* longDays = df.standaloneWeekdaySymbols;
    const NSInteger first = [NSCalendar currentCalendar].firstWeekday - 1;  // 0 Sunday
    // Indexed by the document's bit, Sunday first, whatever order they show in.
    NSMutableArray<NSButton*>* dayBox = [NSMutableArray array];
    for (int k = 0; k < 7; ++k) [dayBox addObject:(NSButton*)[NSNull null]];
    NSMutableArray* dayRow = [NSMutableArray array];
    for (int k = 0; k < 7; ++k)
    {
        const int dayIndex = (int)((first + k) % 7);
        NSButton* b = [NSButton checkboxWithTitle:shortDays[(NSUInteger)dayIndex]
                                           target:nil action:nil];
        b.accessibilityLabel = longDays[(NSUInteger)dayIndex];
        SetOn(b, e.weekdays & (1 << dayIndex));
        dayBox[(NSUInteger)dayIndex] = b;
        [dayRow addObject:b];
    }
    NSTextField* daysLabel = [d addNote:@"On these days:"];
    [d addRow:dayRow];

    NSPopUpButton* stop = [d addPopup:@"Stop:" items:@[
        @"Leave it running", @"At a time of day", @"After a number of minutes" ]
        selected:(e.stopMode >= 0 && e.stopMode <= 2) ? e.stopMode : 0];
    NSTextField* stopHour = [d addNumberField:@"Stop hour:" min:0 max:23 value:e.stopHour];
    NSTextField* stopMinute = [d addNumberField:@"Stop minute:" min:0 max:59
                                          value:e.stopMinute];
    NSTextField* after = [d addNumberField:@"Run for this many minutes:" min:1
                                       max:dlg::kScheduleMaxMinutes
                                     value:e.afterMinutes > 0 ? e.afterMinutes : 60];
    NSTextField* stopNote = [d addNote:@"A stop time at or before the start time "
                                       @"means the following day, which is how an "
                                       @"overnight run is set."];

    NSButton* single = [d addCheckbox:@"Remove this event once it has run"
                              checked:e.singleUse];
    NSButton* enabled = [d addCheckbox:@"Event enabled" checked:e.enabled];

    void (^sync)(void) = ^{
        const BOOL atTime = On(mode[0]);
        EnableRow(hour, atTime);
        EnableRow(minute, atTime);
        EnableRow(inMin, !atTime);

        // Starting a set number of minutes from now happens once, by
        // definition.
        EnableRow(repeat, atTime);
        const NSInteger rep = atTime ? repeat.indexOfSelectedItem : SR_ONCE;
        const BOOL days = rep == SR_WEEKDAYS;
        daysLabel.textColor = days ? NSColor.labelColor : NSColor.disabledControlTextColor;
        for (NSButton* b : dayBox) b.enabled = days;

        const NSInteger st = stop.indexOfSelectedItem;
        EnableRow(stopHour, st == SS_AT_TIME);
        EnableRow(stopMinute, st == SS_AT_TIME);
        stopNote.textColor = st == SS_AT_TIME ? NSColor.labelColor
                                              : NSColor.disabledControlTextColor;
        EnableRow(after, st == SS_AFTER);
    };
    OnChangeAll(mode, keep, sync);
    OnChange(repeat, keep, sync);
    OnChange(stop, keep, sync);
    sync();
    d.initialFocus = session;

    const ScheduleEvent original = e;
    __block ScheduleEvent want = e;
    __weak FRDialog* wd = d;
    d.onCommit = ^BOOL(BOOL) {
        ScheduleEvent w = original;
        const NSInteger s = session.indexOfSelectedItem;
        if (s < 0 || (size_t)s >= sessionIds.size())
        {
            Error(wd.window, L"Choose the session this event should run. If the "
                             L"list is empty, make a session first.");
            Focus(wd, session);
            return NO;
        }
        w.sessionId = sessionIds[(size_t)s];

        if (On(mode[0]))
        {
            if (!ReadInt(hour, 0, 23, &w.hour) || !ReadInt(minute, 0, 59, &w.minute))
            {
                Error(wd.window, L"Type the hour as 0 to 23 and the minute as 0 to 59.");
                Focus(wd, hour);
                return NO;
            }
            w.repeat = (int)repeat.indexOfSelectedItem;
            if (w.repeat < 0) w.repeat = SR_ONCE;

            w.weekdays = 0;
            for (int k = 0; k < 7; ++k)
                if (On(dayBox[(NSUInteger)k])) w.weekdays |= (1 << k);
            if (w.repeat == SR_WEEKDAYS && w.weekdays == 0)
            {
                Error(wd.window, L"Tick at least one day of the week, or choose a "
                                 L"different kind of repeat.");
                Focus(wd, dayRow.firstObject);
                return NO;
            }

            // A one-off at a time of day means the next time that time comes
            // round, which is today if it has not been yet.
            if (w.repeat == SR_ONCE)
            {
                const dlg::CivilTime at = dlg::NextTimeOfDay(LocalNow(), w.hour, w.minute);
                w.year = at.year;
                w.month = at.month;
                w.day = at.day;
            }
        }
        else
        {
            int mins = 0;
            if (!ReadInt(inMin, 1, dlg::kScheduleMaxMinutes, &mins))
            {
                Error(wd.window, L"Type how many minutes from now it should start, "
                                 L"from 1 upwards.");
                Focus(wd, inMin);
                return NO;
            }
            // Turned into a real date and time now, so it means the same thing
            // tomorrow as it does while the dialog is open.
            const dlg::CivilTime at = dlg::AddMinutes(LocalNow(), mins);
            w.repeat = SR_ONCE;
            w.year = at.year;
            w.month = at.month;
            w.day = at.day;
            w.hour = at.hour;
            w.minute = at.minute;
        }

        w.stopMode = (int)stop.indexOfSelectedItem;
        if (w.stopMode < 0) w.stopMode = SS_NONE;
        if (w.stopMode == SS_AT_TIME &&
            (!ReadInt(stopHour, 0, 23, &w.stopHour) ||
             !ReadInt(stopMinute, 0, 59, &w.stopMinute)))
        {
            Error(wd.window, L"Type the stopping hour as 0 to 23 and the minute as "
                             L"0 to 59.");
            Focus(wd, stopHour);
            return NO;
        }
        if (w.stopMode == SS_AFTER &&
            !ReadInt(after, 1, dlg::kScheduleMaxMinutes, &w.afterMinutes))
        {
            Error(wd.window, L"Type how many minutes it should run for, from 1 "
                             L"upwards.");
            Focus(wd, after);
            return NO;
        }

        w.singleUse = On(single);
        w.enabled = On(enabled);

        // An event just written has not missed anything, whatever the clock
        // says about today's occurrence.
        ScheduleMarkCurrent(w);
        want = w;
        return YES;
    };

    if (![d runModal:parent]) return false;
    e = want;
    return true;
}

// ---------------------------------------------------------------------------
// Command-Shift-O: the recording folder
//
// A recorder's folder is a setting several dialogs deep, and the whole point
// of recording is the files at the end of it. This opens the folder in the
// Finder from either window, without going looking for the block first.
// ---------------------------------------------------------------------------

void OpenRecordFolder(NSWindow* owner, int sessionId, int preferBlock)
{
    Session* sn = g_store.ById(sessionId);
    if (!sn) return;

    std::vector<int> recorders;
    for (size_t i = 0; i < sn->blocks.size(); ++i)
        if (sn->blocks[i].typeId == BT_OUT_RECORDER) recorders.push_back((int)i);

    if (recorders.empty())
    {
        Error(owner, FormatW(L"%s has no Recorder block, so it is not recording "
                             L"anywhere. Add one from the blocks library to give "
                             L"it somewhere to write.", sn->name.c_str()));
        return;
    }

    // The selected block wins if it is itself a recorder: with several in one
    // session, the one under the cursor is the one being asked about.
    int which = recorders[0];
    for (int i : recorders) if (i == preferBlock) which = i;

    const std::wstring dir = ResolveRecordFolder(sn->blocks[(size_t)which].folder);
    if (dir.empty())
    {
        Error(owner, L"The recording folder could not be worked out.");
        return;
    }

    if (!DirectoryExists(dir))
    {
        // Not created until something is actually written, so this is the
        // ordinary state of a recorder that has never run rather than a fault.
        // It is not created here: asking where a folder is should not make one.
        Error(owner, FormatW(L"%s does not exist yet.\n\nIt is made when the "
                             L"recorder first writes a file, so this is what a "
                             L"session that has not recorded anything looks like.",
                             dir.c_str()));
        return;
    }
    RevealInFinder(dir);
}

// ---------------------------------------------------------------------------
// Export and import one session
//
// A session as a file somebody can send to somebody else, which is what makes
// "set this up for me" a thing one person can do for another. The file is the
// same JSON a saved session is, so nothing here describes a block a second
// time and nothing can fall behind the document format.
//
// The one thing that does not travel is which devices a session points at: a
// device's UID is made by the Mac it was plugged into. The name is saved
// beside it, so an import looks for the name and adopts the UID it finds here
// - and says plainly which blocks it could not place.
// ---------------------------------------------------------------------------

static NSString* const kSessionExt = @"fastroute";

static UTType* SessionFileType()
{
    // Declared by extension: FastRoute does not export a type of its own, and
    // asking by extension gives a dynamic type that the panels filter on.
    return [UTType typeWithFilenameExtension:kSessionExt];
}

void ExportSession(NSWindow* owner, const Session& s)
{
    NSSavePanel* p = [NSSavePanel savePanel];
    p.title = @"Export the Session to a File";
    p.message = [NSString stringWithFormat:@"Export \"%@\" as a FastRoute session.",
                                           NS(s.name)];
    p.prompt = @"Export";
    if (UTType* t = SessionFileType()) p.allowedContentTypes = @[ t ];
    p.nameFieldStringValue = [NS(dlg::SafeFileName(s.name))
                              stringByAppendingPathExtension:kSessionExt];
    p.canCreateDirectories = YES;
    const NSModalResponse r = [p runModal];
    if (owner && owner.visible) [owner makeKeyAndOrderFront:nil];
    if (r != NSModalResponseOK || !p.URL) return;

    const std::wstring path = WS(p.URL.path);
    const std::string bytes = Utf8(SessionToText(s));

    FILE* f = WFopen(path, "wb");
    if (!f)
    {
        Error(owner, L"That file could not be written: " + path);
        return;
    }
    const bool wrote = fwrite(bytes.data(), 1, bytes.size(), f) == bytes.size();
    const bool closed = fclose(f) == 0;
    if (!wrote || !closed)
    {
        Error(owner, L"That file could not be written: " + path);
        return;
    }

    // Said rather than left silent: a dialog that closes with nothing on
    // screen is a dialog you cannot tell worked.
    ShowAlert(owner, NS(FormatW(L"\"%s\" was exported to:\n\n%s\n\nIt holds %zu "
                                L"block%s. Anyone with FastRoute can import it with "
                                L"Command-I.",
                                s.name.c_str(), path.c_str(), s.blocks.size(),
                                s.blocks.size() == 1 ? L"" : L"s")), NO);
}

// Every device on this Mac, both directions, as UID and name. The one place
// this needs Core Audio, which is why RepointDevices takes the list rather
// than going and getting it.
static std::vector<std::pair<std::wstring, std::wstring>> EndpointsHere()
{
    std::vector<std::pair<std::wstring, std::wstring>> out;
    for (bool render : { true, false })
        for (const AudioEndpoint& e : EnumEndpoints(render))
            out.push_back({ e.id, e.name });
    return out;
}

int ImportSession(NSWindow* owner)
{
    NSOpenPanel* p = [NSOpenPanel openPanel];
    p.title = @"Import a Session from a File";
    p.prompt = @"Import";
    p.canChooseFiles = YES;
    p.canChooseDirectories = NO;
    p.allowsMultipleSelection = NO;
    if (UTType* t = SessionFileType()) p.allowedContentTypes = @[ t ];
    const NSModalResponse r = [p runModal];
    if (owner && owner.visible) [owner makeKeyAndOrderFront:nil];
    if (r != NSModalResponseOK || !p.URL) return 0;
    const std::wstring path = WS(p.URL.path);

    // A session is a few kilobytes; one with a great many plugin parameters
    // a few hundred. Anything this size is not one, and reading it to find
    // that out would only be slow.
    if (FileSize(path) > 64ull * 1024 * 1024)
    {
        Error(owner, L"That file is not a FastRoute session: it is far too large "
                     L"to be one.");
        return 0;
    }
    FILE* f = WFopen(path, "rb");
    if (!f)
    {
        Error(owner, L"That file could not be read: " + path);
        return 0;
    }
    std::string bytes;
    char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f)) > 0) bytes.append(buf, n);
    fclose(f);

    Session s;
    std::wstring err;
    if (!SessionFromText(dlg::SessionFileText(bytes), s, &err))
    {
        Error(owner, err);
        return 0;
    }

    const ImportReport rep = RepointDevices(s, EndpointsHere());

    // A name already in use is not refused: two sessions may legitimately be
    // called the same thing, and renaming behind the user's back would be
    // worse than a duplicate they can see and rename.
    bool nameTaken = false;
    for (const Session& other : g_store.sessions)
        if (other.name == s.name) nameTaken = true;

    s.id = g_store.NewId();
    g_store.sessions.push_back(s);
    g_store.SortSessions();
    SaveStore(owner);
    RefreshMainList();
    SelectSessionInMainList(s.id);

    // What happened, in full. The devices are the part worth reading.
    ShowAlert(owner, NS(dlg::ImportReportText(s.name, s.blocks.size(), rep, nameTaken)), NO);
    OpenSessionWindow(s.id);
    return s.id;
}

// ---------------------------------------------------------------------------
// About
// ---------------------------------------------------------------------------

// A file the bundle carries in Resources, as text, or empty.
static std::wstring BundledText(NSString* name, NSString* ext)
{
    NSString* path = [[NSBundle mainBundle] pathForResource:name ofType:ext];
    if (!path) return std::wstring();
    NSString* text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding
                                                  error:nil];
    return text ? WS(text) : std::wstring();
}

// The licence and every third party notice, in a field that can be walked by
// line - the notices run to several hundred lines, and reading them is the
// point of opening them.
static void ShowNotices(NSWindow* parent)
{
    std::wstring text = BundledText(@"Third-party notices", @"txt");
    const std::wstring licence = BundledText(@"LICENSE", nil);
    if (text.empty())
        text = L"The third party notices are in \"Third-party notices.txt\", in "
               L"the docs folder of FastRoute's source.";
    if (!licence.empty())
        text += L"\n\n\nFastRoute's own licence\n=======================\n\n" + licence;

    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Licence and Notices"];
    FRReadout* r = [d addReadout:@"FastRoute's licence, and the notices of the "
                                 @"libraries it is built with:" rows:24];
    [r setText:NS(text)];
    r.textView.selectedRange = NSMakeRange(0, 0);
    d.initialFocus = r.textView;
    RunCloseOnly(d, parent);
}

void ShowAboutDialog()
{
    std::wstring version = FormatW(L"FastRoute %hs", FASTROUTE_VERSION);
    const char* commit = FASTROUTE_BUILD_COMMIT;
    if (commit[0]) version += FormatW(L", built from commit %hs", commit);

    const std::wstring text = version +
        L".\n\n"
        L"Per-session audio routing: input blocks feed effects blocks, which "
        L"feed output blocks.\n\n"
        L"Sessions are stored in:\n" + g_store.Path() + L"\n\n"
        L"FastRoute is free software under the GNU General Public License, "
        L"version 3. It is built with RNNoise, SpeexDSP, Signalsmith Stretch, "
        L"libFLAC, libogg, libvorbis, libopus, opusfile, and the CLAP and VST3 "
        L"plugin interfaces, which are under BSD and MIT licences; and with "
        L"LAME, which writes MP3 recordings and is under the GNU Lesser General "
        L"Public License. Licence and Notices has the full text of each.";

    FRDialog* d = [[FRDialog alloc] initWithTitle:@"About FastRoute"];
    FRReadout* r = [d addReadout:@"" rows:12];
    r.textView.accessibilityLabel = @"About FastRoute";
    [r setText:NS(text)];
    r.textView.selectedRange = NSMakeRange(0, 0);
    __weak FRDialog* wd = d;
    [d addButton:@"Licence and Notices…" action:^{ ShowNotices(wd.window); }];
    d.initialFocus = r.textView;
    RunCloseOnly(d, NSApp.keyWindow);
}

// ---------------------------------------------------------------------------
// Error log
//
// A read-only text view rather than a list: an error is often a paragraph,
// and a text view wraps it, lets it be selected and copied, and lets a screen
// reader walk it by line, word or character like any other text. It is kept
// up to date while it is open, because the errors worth reading are often the
// ones a session is producing right now.
// ---------------------------------------------------------------------------

void ShowErrorLogDialog()
{
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Error Log"];
    FRReadout* r = [d addReadout:@"Errors reported since FastRoute started, oldest first:"
                            rows:16];
    __block NSButton* copy = nil;
    __block NSButton* clear = nil;
    __block size_t shown = (size_t)-1;

    // Puts the log on screen if it has changed. The caret is left where the
    // reader put it, unless it was at the end - where the newest entry is -
    // in which case it stays at the end and so follows what arrives.
    void (^fill)(BOOL) = ^(BOOL toEnd) {
        const std::vector<LogEntry> entries = ErrorLogEntries();
        NSTextView* tv = r.textView;
        const BOOL atEnd = toEnd || tv.selectedRange.location >= tv.string.length;
        [r setText:NS(dlg::ErrorLogText(entries))];
        if (atEnd && entries.size() != shown)
        {
            tv.selectedRange = NSMakeRange(tv.string.length, 0);
            [tv scrollRangeToVisible:tv.selectedRange];
        }
        shown = entries.size();
        copy.enabled = !entries.empty();
        clear.enabled = !entries.empty();
    };

    copy = [d makeButton:@"Copy" action:^{
        NSPasteboard* pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:NS(dlg::ErrorLogText(ErrorLogEntries())) forType:NSPasteboardTypeString];
        Announce(@"Copied");
    }];
    __weak FRDialog* wd = d;
    clear = [d makeButton:@"Clear" action:^{
        ClearErrorLog();
        fill(YES);
        Focus(wd, r.textView);
    }];
    [d addRow:@[ copy, clear ]];
    fill(YES);
    d.initialFocus = r.textView;

    // Common modes include the modal panel mode the dialog's loop runs in.
    NSTimer* timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES
                                              block:^(NSTimer*) { fill(NO); }];
    [[NSRunLoop currentRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    RunCloseOnly(d, NSApp.keyWindow);
    [timer invalidate];
}

// ---------------------------------------------------------------------------
// Settings
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Plugin folders
//
// Scanning means loading every module in these folders far enough to ask what
// is inside, which is other people's code and takes as long as it takes. It
// runs on its own thread so the dialog stays answerable, and reports back on
// the main thread rather than touching any control from off it.
//
// Each folder goes through ScanFolder, which is the one place that decides
// which thread a scan happens on. If the plugin layer finds that some modules
// must be loaded on the main thread (a VST3 that touches AppKit while its
// factory is made, say), set kScanOnMainThread: each folder is then scanned on
// the main queue, one at a time, and the dialog still answers between them.
// To get that down to one module at a time, ScanFolder is where to walk the
// folder and hand each module to ScanClapModule or ScanVst3Module the same way.
// ---------------------------------------------------------------------------

static const bool kScanOnMainThread = false;

// Runs a block on the main thread while a dialog is up. Not dispatch_async to
// the main queue: that queue is drained only when the run loop runs in its
// default mode, and a modal dialog runs it in the modal panel mode, so the
// block would wait until the dialog had closed - which was found the hard way,
// with the scan's result arriving after Settings had gone. The common modes
// include the modal panel mode.
static void OnMainWhileModal(void (^block)(void))
{
    CFRunLoopRef main = CFRunLoopGetMain();
    CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, block);
    CFRunLoopWakeUp(main);
}

static std::vector<PluginDesc> ScanFolder(const std::wstring& folder)
{
    if (!kScanOnMainThread) return ScanPluginFolder(folder);
    // Waited for here, on the scan's own thread; the main thread runs it
    // between events, so the dialog answers again as soon as it returns.
    __block std::vector<PluginDesc> out;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    OnMainWhileModal(^{
        out = ScanPluginFolder(folder);
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return out;
}

static std::vector<PluginEntry> ScanFolders(const std::vector<std::wstring>& paths)
{
    std::vector<PluginEntry> found;
    // Audio Units are registered with the system rather than kept in a folder,
    // so every scan includes them, folders or none. Listing them loads nothing.
    std::vector<std::vector<PluginDesc>> lists;
    for (const std::wstring& p : paths) lists.push_back(ScanFolder(p));
    lists.push_back(ScanAudioUnits());
    for (const std::vector<PluginDesc>& list : lists)
    {
        for (const PluginDesc& d : list)
        {
            // The same plugin can sit in two folders that both got added.
            bool known = false;
            for (const PluginEntry& e : found)
                if (e.uid == d.uid && e.path == d.path) known = true;
            if (known) continue;

            PluginEntry e;
            // The format's own number: a two-way test here would make every
            // Audio Unit a CLAP plugin.
            e.format = (int)d.format;
            e.path = d.path;
            e.uid = d.uid;
            e.name = d.name;
            e.vendor = d.vendor;
            found.push_back(e);
        }
    }
    std::sort(found.begin(), found.end(), [](const PluginEntry& a, const PluginEntry& b) {
        const int c = LocaleCompare(a.name, b.name);
        if (c != 0) return c < 0;
        return a.format < b.format;
    });
    return found;
}

// Whether a scan is under way, and whether there is still a dialog to report
// back to. Shared between the dialog and the scan's completion.
@interface FRScanState : NSObject
@property (nonatomic) BOOL scanning;
@property (nonatomic) BOOL closed;
@end
@implementation FRScanState
@end

static std::vector<std::wstring> ListPaths(FRList* list)
{
    std::vector<std::wstring> out;
    for (NSString* s in list.items) out.push_back(WS(s));
    return out;
}

void ShowSettingsDialog(NSWindow* parent)
{
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"FastRoute Settings"];
    NSMutableArray* keep = [NSMutableArray array];
    __weak FRDialog* wd = d;
    const AppSettings& cur = g_store.settings;

    // ---- the show and hide hotkey ----
    [d addNote:@"FastRoute hides to the menu bar with Command-H or the Hide to "
               @"Menu Bar menu item. This is the key that brings it back, and it "
               @"works from any application."];
    HotkeyControls hk;
    AddHotkeyControls(d, hk, @"Use a global show and hide hotkey", false);
    FillHotkeyFields(hk, cur.showHide);
    void (^syncKey)(void) = ^{
        SyncHotkeyFields(hk,
            L"will show FastRoute when it is hidden, and hide it when it is not, "
                L"from whatever you are using at the time.",
            L"With no global hotkey, FastRoute can only be brought back from its "
                L"item in the menu bar, or by opening it again.",
            nullptr);
    };
    syncKey();
    WatchHotkeyFields(hk, keep, syncKey);
    id typing = OnTyping(hk.key, syncKey);

    // ---- plugin folders ----
    FRList* plugList = [d addList:@"Plugin folders, searched for CLAP and VST3 effects:"
                             rows:4];
    // An empty list is not helpful when the answer is the same folders on
    // almost every Mac, so those are offered to begin with.
    std::vector<std::wstring> paths = cur.pluginPaths;
    bool offered = false;
    if (paths.empty()) { paths = DefaultPluginFolders(); offered = !paths.empty(); }
    {
        NSMutableArray* rows = [NSMutableArray array];
        for (const std::wstring& p : paths) [rows addObject:NS(p)];
        plugList.items = rows;
        if (rows.count) plugList.selectedRow = 0;
    }

    __block NSTextField* found = nil;
    // Said aloud as well as shown: it changes in answer to a button, and a
    // VoiceOver user is on the button, not on the text.
    void (^setFound)(NSString*) = ^(NSString* t) {
        found.stringValue = t;
        Announce(t);
    };

    FRScanState* scan = [FRScanState new];
    __block NSButton* addBtn = nil;
    __block NSButton* removeBtn = nil;
    __block NSButton* scanBtn = nil;
    void (^enablePluginButtons)(BOOL) = ^(BOOL on) {
        addBtn.enabled = on;
        removeBtn.enabled = on;
        scanBtn.enabled = on;
    };

    void (^addFolder)(void) = ^{
        std::wstring folder;
        if (PickFolder(wd.window, @"Choose a folder to search for plugins", folder) &&
            !folder.empty())
        {
            NSString* f = NS(folder);
            NSUInteger at = [plugList.items indexOfObject:f];
            if (at == NSNotFound)
            {
                plugList.items = [plugList.items arrayByAddingObject:f];
                at = plugList.items.count - 1;
            }
            plugList.selectedRow = (NSInteger)at;
            setFound(@"Choose Scan to look in it.");
        }
        Focus(wd, plugList.table);
    };
    void (^removeFolder)(void) = ^{
        const NSInteger sel = plugList.selectedRow;
        if (sel < 0 || scan.scanning) return;
        NSMutableArray* rows = [plugList.items mutableCopy];
        [rows removeObjectAtIndex:(NSUInteger)sel];
        plugList.items = rows;
        if (rows.count)
            plugList.selectedRow = sel < (NSInteger)rows.count ? sel : (NSInteger)rows.count - 1;
        setFound(@"Choose Scan to bring the plugin list up to date.");
        Focus(wd, plugList.table);
    };
    void (^startScan)(void) = ^{
        const std::vector<std::wstring> scanPaths = ListPaths(plugList);
        scan.scanning = YES;
        enablePluginButtons(NO);
        setFound(scanPaths.empty()
                     ? @"Scanning Audio Units..."
                     : NS(FormatW(L"Scanning %zu folder%s and Audio Units...",
                                  scanPaths.size(), scanPaths.size() == 1 ? L"" : L"s")));

        std::thread([scan, scanPaths, setFound, enablePluginButtons, plugList, wd]() {
            auto result = std::make_shared<std::vector<PluginEntry>>(ScanFolders(scanPaths));
            const size_t folders = scanPaths.size();
            OnMainWhileModal(^{
                scan.scanning = NO;
                // Cancelled while it ran: there is nobody to tell, and the
                // settings it would have changed were not kept.
                if (scan.closed) return;
                g_store.settings.plugins = *result;
                enablePluginButtons(YES);
                setFound(result->empty()
                    ? NS(FormatW(L"No CLAP or VST3 effects were found in %zu folder%s.",
                                 folders, folders == 1 ? L"" : L"s"))
                    : NS(FormatW(L"%zu plugin%s found. They are in the blocks library "
                                 L"under External Effects.", result->size(),
                                 result->size() == 1 ? L"" : L"s")));
                Focus(wd, plugList.table);
            });
        }).detach();
    };

    addBtn = [d makeButton:@"Add…" action:addFolder];
    removeBtn = [d makeButton:@"Remove" action:removeFolder];
    scanBtn = [d makeButton:@"Scan" action:startScan];
    [d addRow:@[ addBtn, removeBtn, scanBtn ]];
    plugList.onDelete = ^(NSInteger) { removeFolder(); };

    const size_t nPlugins = cur.plugins.size();
    found = [d addNote:offered
        ? @"These are where plugins are usually installed. Choose Scan to see what "
          @"is in them."
        : nPlugins ? NS(FormatW(L"%zu plugin%s from the last scan.", nPlugins,
                                nPlugins == 1 ? L"" : L"s"))
                   : @"Nothing has been scanned yet."];

    // ---- recording ----
    [d addNote:@"Default folder for new Recorder blocks. Leave it empty for the "
               @"Music folder."];
    NSTextField* recField = [NSTextField textFieldWithString:NS(cur.recFolder)];
    recField.accessibilityLabel = @"Default folder for new Recorder blocks";
    [recField.widthAnchor constraintGreaterThanOrEqualToConstant:320].active = YES;
    NSButton* browse = [d makeButton:@"Browse…" action:^{
        std::wstring folder = Trim(WS(recField.stringValue));
        if (PickFolder(wd.window, @"Choose where new Recorder blocks save to", folder))
            recField.stringValue = NS(folder);
        Focus(wd, recField);
    }];
    [d addRow:@[ recField, browse ]];

    // ---- updates, quitting, starting ----
    NSMutableArray* whenItems = [NSMutableArray array];
    for (int i = 0; i < kUpdateCheckCount; ++i) [whenItems addObject:NS(UpdateCheckName(i))];
    int when = cur.updateCheck;
    if (when < 0 || when >= kUpdateCheckCount) when = UC_NEVER;
    NSPopUpButton* update = [d addPopup:@"Look for a new version of FastRoute:"
                                  items:whenItems selected:when];
    NSButton* silent = [d addCheckbox:@"Install it quietly, without asking first"
                              checked:cur.updateSilent];
    // The checkbox follows the interval, so that "never, quietly" cannot be
    // set: there is nothing to be quiet about when it is never going to look.
    void (^syncUpdate)(void) = ^{ silent.enabled = update.indexOfSelectedItem != UC_NEVER; };
    OnChange(update, keep, syncUpdate);
    syncUpdate();

    NSButton* confirmExit = [d addCheckbox:@"Ask before quitting while sessions are running"
                                   checked:cur.confirmExit];
    NSButton* startHidden = [d addCheckbox:@"Start with the main window hidden in the menu bar"
                                   checked:cur.startHidden];
    d.initialFocus = hk.enabled;

    d.onCommit = ^BOOL(BOOL) {
        if (scan.scanning)
        {
            ShowAlert(wd.window, @"The plugin scan is still running. Wait for it to "
                                 @"finish, or choose Cancel.", NO);
            return NO;
        }
        if (!CheckHotkeyFields(wd, hk, true)) return NO;
        const Hotkey want = ReadHotkeyFields(hk).key;

        const std::wstring rec = Trim(WS(recField.stringValue));
        // Said now rather than when a recording fails to start, which is both
        // later and further from the thing that caused it. It is a question
        // and not a refusal: a folder on a drive that is not plugged in at the
        // moment is a legitimate thing to want.
        if (!rec.empty() && !DirectoryExists(ResolveRecordFolder(rec)))
        {
            if (AskQuestion(wd.window, @"FastRoute",
                    NS(FormatW(L"%s does not exist at the moment.\n\nNew Recorder "
                               L"blocks will still be set to it. Keep it anyway?",
                               rec.c_str())),
                    @[ @"Keep It", @"Cancel" ]) != 0)
            {
                Focus(wd, recField);
                return NO;
            }
        }

        const AppSettings previous = g_store.settings;
        const NSInteger w = update.indexOfSelectedItem;
        if (w >= 0) g_store.settings.updateCheck = (int)w;
        g_store.settings.updateSilent = On(silent);
        g_store.settings.confirmExit = On(confirmExit);
        g_store.settings.startHidden = On(startHidden);
        g_store.settings.showHide = want;
        g_store.settings.pluginPaths = ListPaths(plugList);
        g_store.settings.recFolder = rec;

        // Try it before keeping it: a hotkey another program already owns
        // would otherwise be saved and silently do nothing.
        std::wstring err;
        if (!ApplyAppHotkey(&err))
        {
            g_store.settings = previous;
            ApplyAppHotkey(nullptr);
            Error(wd.window, err.empty() ? std::wstring(L"That hotkey could not be "
                                                        L"registered.") : err);
            Focus(wd, hk.key);
            return NO;
        }
        return YES;
    };

    const BOOL ok = [d runModal:parent];
    scan.closed = YES;
    StopTyping(typing);
    if (ok) SaveStore(parent);
}

// ---------------------------------------------------------------------------
// Quitting while sessions are running
//
// Quitting stops every session, and a running session is usually the whole
// reason FastRoute is open - somebody recording an hour of a game does not
// want to find that Command-Q in the wrong window ended it. So it asks, and
// names what is running, because "sessions are running" is not enough to
// decide on when the answer depends on which.
//
// The box to stop it asking is the point of asking at all: a confirmation
// nobody can turn off becomes a key people learn to press without reading,
// which is worse than not asking. It is in Settings too, so it can be turned
// back on by somebody who regrets it.
// ---------------------------------------------------------------------------

bool ConfirmExitWhileRunning(NSWindow* owner, bool forUpdate)
{
    if (!g_store.settings.confirmExit) return true;

    std::vector<std::wstring> running;
    for (const Session& s : g_store.sessions)
        if (SessionRunning(s.id)) running.push_back(dlg::RunningSessionLabel(s.name));
    if (running.empty()) return true;

    FRDialog* d = [[FRDialog alloc] initWithTitle:forUpdate ? @"Install the Update"
                                                            : @"Quit FastRoute"];
    // A text view rather than a label, because a label cannot take the focus
    // and the question is what VoiceOver has to start on.
    FRReadout* text = [d addReadout:@"" rows:(int)std::min<size_t>(running.size(), 6) + 7];
    text.textView.accessibilityLabel = forUpdate ? @"Install the update" : @"Quit FastRoute";
    [text setText:NS(dlg::ConfirmExitText(running, forUpdate))];
    text.textView.selectedRange = NSMakeRange(0, 0);
    NSButton* dontAsk = [d addCheckbox:@"Don't ask this again" checked:NO];
    d.okTitle = forUpdate ? @"Update" : @"Quit";
    d.cancelTitle = forUpdate ? @"Later" : @"Cancel";
    // The question first, so that VoiceOver reads what is being asked rather
    // than starting at the checkbox below it.
    d.initialFocus = text.textView;

    if (![d runModal:owner]) return false;

    // Only on the way out, and deliberately not when the answer was Cancel:
    // ticking the box and then changing your mind about quitting should not
    // quietly change a setting as well.
    if (On(dontAsk))
    {
        g_store.settings.confirmExit = false;
        std::wstring err;
        g_store.Save(&err);     // the quit path has its own reasons to fail
    }
    return true;
}
