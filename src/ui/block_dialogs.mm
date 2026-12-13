// ---------------------------------------------------------------------------
// Every block's parameters dialog
//
// The Windows build's ui_dialogs.cpp, from the slider helpers through
// EditBlockParams, rebuilt on the toolkit in controls.h. Each dialog asks the
// same questions in the same order with the same words as its Windows
// counterpart in fastroute.rc, and every slider says what it is set to in the
// words the Windows readout used - the readout text is the slider's
// accessibilityValue, set in the same call, so the two cannot disagree.
//
// The words themselves are in block_text.h, where the harness can check them.
// ---------------------------------------------------------------------------
#import "controls.h"
#include "app.h"
#include "audio/net.h"
#include "audio/netcodec.h"
#include "ui/block_text.h"

#include <objc/runtime.h>
#include <algorithm>
#include <memory>
#include <strings.h>
#include <wchar.h>

using namespace blocktext;

// ---------------------------------------------------------------------------
// Small AppKit helpers
// ---------------------------------------------------------------------------

// A control's action as a block. The target is kept alive by the control it
// belongs to, since a control holds its target only weakly.
@interface FRBlockDialogAction : NSObject
@property (nonatomic, copy) void (^block)(void);
- (void)fire:(id)sender;
@end

@implementation FRBlockDialogAction
- (void)fire:(id)sender { if (_block) _block(); }
@end

static char kActionKey;

static void OnAction(NSControl* c, void (^block)(void))
{
    if (!c) return;
    FRBlockDialogAction* t = [FRBlockDialogAction new];
    t.block = block;
    objc_setAssociatedObject(c, &kActionKey, t, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    c.target = t;
    c.action = @selector(fire:);
}

// Radio buttons are a group because they share a superview and an action, so
// a set of them gets one target between them rather than one each.
static void OnRadios(NSArray<NSButton*>* radios, void (^block)(void))
{
    FRBlockDialogAction* t = [FRBlockDialogAction new];
    t.block = block;
    for (NSButton* r in radios)
    {
        objc_setAssociatedObject(r, &kActionKey, t, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        r.target = t;
        r.action = @selector(fire:);
    }
}

// Buttons whose actions go through OnAction rather than FRDialog's own block
// targets, so that ReleaseBlocks can let go of them: an action that mentions
// the dialog would otherwise keep it alive for good.
static NSButton* Button(FRDialog* d, NSString* title, void (^block)(void))
{
    NSButton* b = [d makeButton:title action:nil];
    OnAction(b, block);
    return b;
}

static NSButton* RowButton(FRDialog* d, NSString* title, void (^block)(void))
{
    NSButton* b = [d addButton:title action:nil];
    OnAction(b, block);
    return b;
}

static BOOL IsOn(NSButton* b) { return b.state == NSControlStateValueOn; }
static void SetOn(NSButton* b, bool on)
{
    b.state = on ? NSControlStateValueOn : NSControlStateValueOff;
}

// The row a labelled control sits in, and the label at the front of it. FRDialog
// builds every labelled row as a horizontal stack with the label first.
static NSStackView* RowOf(NSView* control)
{
    NSView* s = control.superview;
    return [s isKindOfClass:[NSStackView class]] ? (NSStackView*)s : nil;
}

static NSTextField* RowLabel(NSView* control)
{
    NSStackView* row = RowOf(control);
    if (!row || row.arrangedSubviews.count < 2) return nil;
    NSView* first = row.arrangedSubviews[0];
    if (first == control || ![first isKindOfClass:[NSTextField class]]) return nil;
    NSTextField* t = (NSTextField*)first;
    return t.editable ? nil : t;
}

// Something more on a control's own row: a Browse button beside a folder, a
// Refresh button beside a device.
static void AddToRow(NSView* control, NSView* extra)
{
    if (NSStackView* row = RowOf(control)) [row addArrangedSubview:extra];
}

// Unavailable rather than hidden, as on Windows: tabbing past a control that
// does not apply still says the choice is there. The label and a slider's
// readout are greyed with it.
static void SetAvailable(NSControl* c, bool on)
{
    if (!c) return;
    c.enabled = on;
    NSColor* col = on ? [NSColor labelColor] : [NSColor disabledControlTextColor];
    if (NSTextField* l = RowLabel(c)) l.textColor = col;
    if ([c isKindOfClass:[FRSlider class]])
        if (NSTextField* r = ((FRSlider*)c).readout) r.textColor = col;
}

// Retitles the label in front of a control, and the control's spoken name.
static void SetRowLabel(NSView* control, NSString* text)
{
    if (NSTextField* l = RowLabel(control)) l.stringValue = text;
    control.accessibilityLabel = [text stringByTrimmingCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@": "]];
}

// A popup whose rows stand for numbers, carried in the item tags. Added one at
// a time because addItemsWithTitles: drops rows whose titles repeat.
static void FillPopup(NSPopUpButton* p, const std::vector<std::wstring>& titles,
                      const std::vector<int>& values, int select)
{
    [p removeAllItems];
    for (size_t i = 0; i < titles.size(); ++i)
    {
        NSMenuItem* it = [p.menu addItemWithTitle:NS(titles[i]) action:nil keyEquivalent:@""];
        it.tag = i < values.size() ? values[i] : (NSInteger)i;
    }
    if (p.numberOfItems == 0) return;
    const NSInteger at = [p indexOfItemWithTag:select];
    [p selectItemAtIndex:at >= 0 ? at : 0];
}

static int PopupValue(NSPopUpButton* p, int fallback)
{
    NSMenuItem* it = p.selectedItem;
    return it ? (int)it.tag : fallback;
}

static NSPopUpButton* AddPopup(FRDialog* d, NSString* label,
                               const std::vector<std::wstring>& titles,
                               const std::vector<int>& values, int select)
{
    NSPopUpButton* p = [d addPopup:label items:@[] selected:-1];
    FillPopup(p, titles, values, select);
    return p;
}

// A popup over a fixed list of names whose position is the stored value.
static NSPopUpButton* AddIndexPopup(FRDialog* d, NSString* label, int count,
                                    const wchar_t* (*name)(int), int select)
{
    std::vector<std::wstring> titles;
    std::vector<int> values;
    for (int i = 0; i < count; ++i) { titles.push_back(name(i)); values.push_back(i); }
    if (select < 0 || select >= count) select = 0;
    return AddPopup(d, label, titles, values, select);
}

// What a slider reads as, from a C++ function of its value.
typedef NSString* (^SliderFormat)(int);

static SliderFormat Unit(const wchar_t* suffix)
{
    return ^NSString*(int v) { return NS(UnitText(v, suffix)); };
}

static SliderFormat SignedDb()
{
    return ^NSString*(int v) { return NS(DbText(v)); };
}

static FRSlider* AddVolume(FRDialog* d, NSString* label, int value)
{
    return [d addSlider:label min:0 max:150 value:value page:10 format:Unit(L"%")];
}

static NSButton* AddEnabled(FRDialog* d, const Block& b)
{
    return [d addCheckbox:@"Block enabled" checked:b.enabled];
}

static std::wstring FieldText(NSTextField* f) { return Trim(WS(f.stringValue)); }

static void Refuse(FRDialog* d, NSView* focus, const std::wstring& msg)
{
    ShowAlert(d.window, NS(msg), YES);
    if (focus) [d.window makeFirstResponder:focus];
}

// Breaks the reference cycles the dialog's blocks make with its controls - a
// slider whose format reads another slider, a list whose callbacks fill it -
// once the dialog is finished with.
static void ReleaseBlocks(NSView* v)
{
    if ([v isKindOfClass:[FRSlider class]])
    {
        FRSlider* s = (FRSlider*)v;
        s.onChange = nil;
        s.format = nil;
    }
    if ([v isKindOfClass:[FRList class]])
    {
        FRList* l = (FRList*)v;
        l.onSelect = nil;
        l.onActivate = nil;
        l.onDelete = nil;
        l.onToggle = nil;
        l.menuForRow = nil;
    }
    if ([v isKindOfClass:[NSControl class]] &&
        objc_getAssociatedObject(v, &kActionKey))
    {
        ((NSControl*)v).target = nil;
        objc_setAssociatedObject(v, &kActionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (NSView* sub in v.subviews) ReleaseBlocks(sub);
}

// ---------------------------------------------------------------------------
// OK, Apply and Cancel on a block's parameters
//
// Every parameter dialog collects its fields in one place, its read block, and
// Apply runs that same block. What differs is only what happens at the end of
// it: OK closes, Apply pushes the block into the running session and stays
// where it is. There is deliberately no second copy of the reading that could
// drift out of step with the first.
//
// Applied changes stick. Cancel afterwards undoes what was done since the last
// Apply, not the Apply itself. That is what these three buttons mean in every
// Windows dialog, and it is the only reading under which Apply is worth
// having: the point of it is to hear a change against live audio and keep the
// ones that were right.
//
// And it beeps. The change is meant to be heard, but a setting that was
// already where you wanted it makes no audible difference, and a button that
// might have done nothing is indistinguishable from one that is broken.
//
// The dialog works on a copy. Nothing reaches the caller's block until OK, or
// until a Cancel that follows an Apply puts back what was applied - which is
// also what makes the parametric EQ's live editing safe: its bands are written
// into the copy as the sliders move, so a Cancel throws them away.
// ---------------------------------------------------------------------------

struct EditCtx
{
    Block* target = nullptr;    // the caller's block
    Block  e;                   // what the dialog is editing
    Block  applied;             // what a Cancel goes back to, once applied
    bool   didApply = false;
    BlockApplyFn apply;
};
using Ctx = std::shared_ptr<EditCtx>;

static Ctx MakeCtx(Block& b, const BlockApplyFn& apply)
{
    Ctx c = std::make_shared<EditCtx>();
    c->target = &b;
    c->e = b;
    c->applied = b;
    c->apply = apply;
    return c;
}

// Runs a block's dialog. `read` copies every field into c->e, or says why it
// cannot and returns NO to keep the dialog open.
static bool RunBlockDialog(FRDialog* d, NSWindow* parent, const Ctx& ctx,
                           BOOL (^read)(void))
{
    Ctx c = ctx;
    d.hasApply = YES;
    d.onCommit = ^BOOL(BOOL applying) {
        if (!read()) return NO;
        if (applying)
        {
            // What has been applied is no longer something Cancel can take back.
            c->applied = c->e;
            c->didApply = true;
            if (c->apply && c->apply(c->e)) ApplyBeep();
        }
        return YES;
    };

    const BOOL ok = [d runModal:parent];

    d.onCommit = nil;
    d.onCancel = nil;
    ReleaseBlocks(d.window.contentView);

    if (ok)
    {
        *c->target = c->e;
        return true;
    }
    // Cancel after Apply: the block is what was last applied, which the
    // session already holds. Saying so lets the caller bring its list up to
    // date, rather than leaving it showing the block from before the Apply.
    if (c->didApply)
    {
        *c->target = c->applied;
        return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Application input block
// ---------------------------------------------------------------------------

static bool EditApplication(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Application Input Block"];

    const int startMode = c->e.appSource == AS_FOLLOW     ? 2
                        : c->e.appSource == AS_FOREGROUND ? 1 : 0;
    NSArray<NSButton*>* modes = [d addRadios:@"" items:@[
        @"Capture the application chosen below",
        @"Capture whatever is in front when this block starts",
        @"Follow whatever is in front, switching as it changes",
    ] selected:startMode];

    FRList* list = [d addList:@"Capture these applications:" rows:7];
    list.checkable = YES;

    __block NSButton* all = nil;
    __block NSButton* wait = nil;
    __block NSTextField* note = nil;
    auto apps = std::make_shared<std::vector<AppCandidate>>();

    int (^modeOf)(void) = ^int {
        if (IsOn(modes[2])) return AS_FOLLOW;
        if (IsOn(modes[1])) return AS_FOREGROUND;
        return AS_NAMED;
    };

    // The ticked names, in the order the rows are in.
    std::vector<std::wstring> (^readList)(void) = ^std::vector<std::wstring> {
        std::vector<std::wstring> out;
        for (size_t i = 0; i < apps->size(); ++i)
            if ([list isChecked:(NSInteger)i]) out.push_back((*apps)[i].exeName);
        return out;
    };

    void (^fill)(const std::vector<std::wstring>&) = ^(const std::vector<std::wstring>& ticked) {
        *apps = AppCandidates(ticked, all && IsOn(all));
        NSMutableArray<NSString*>* rows = [NSMutableArray array];
        NSMutableArray<NSNumber*>* checks = [NSMutableArray array];
        for (const AppCandidate& a : *apps)
        {
            [rows addObject:NS(AppRowText(a.exeName, a.displayName, a.playing, a.running))];
            bool on = false;
            for (const std::wstring& t : ticked) if (IEquals(t, a.exeName)) on = true;
            [checks addObject:@(on)];
        }
        [list setItems:rows checked:checks];
    };

    void (^updateNote)(void) = ^{
        note.stringValue = NS(AppNoteText(modeOf(), readList().size(), wait && IsOn(wait)));
    };

    // The application list only means anything when the block is pointed at a
    // name. In the other two modes it is left unavailable rather than hidden,
    // so tabbing past it still says the choice is there and why it is not in
    // use.
    __block NSButton* addBtn = nil;
    __block NSButton* refreshBtn = nil;
    void (^modeState)(void) = ^{
        const bool named = modeOf() == AS_NAMED;
        list.table.enabled = named;
        addBtn.enabled = named;
        refreshBtn.enabled = named;
        all.enabled = named;
        wait.enabled = named;
    };

    addBtn = Button(d, @"Add Application...", ^{
        // For something that is not playing anything yet, which is the
        // ordinary case for a games block: none of them is running when the
        // session is being put together.
        std::wstring name;
        if (!PromptForName(d.window, @"Add Application",
                           @"Application name, such as Google Chrome:", name))
            return;
        std::vector<std::wstring> keep = readList();
        bool dup = false;
        for (const std::wstring& e : keep) if (IEquals(e, name)) dup = true;
        if (!dup) keep.push_back(name);
        fill(keep);
        updateNote();
        [d.window makeFirstResponder:list.table];
    });
    refreshBtn = Button(d, @"Refresh", ^{
        // The ticks are what is kept, not the highlighted row: refreshing must
        // not quietly drop a choice because its program stopped.
        fill(readList());
        updateNote();
        [d.window makeFirstResponder:list.table];
    });
    all = [NSButton checkboxWithTitle:@"Show every running program" target:nil action:nil];
    [d addRow:@[ addBtn, refreshBtn, all ]];

    note = [d addNote:@""];
    wait = [d addCheckbox:@"Wait for them to start rather than refusing to run"
                  checked:c->e.appWaitForStart];
    NSButton* enabled = AddEnabled(d, c->e);
    FRSlider* vol = AddVolume(d, @"Volume:", c->e.volumePct);

    // Focus stays on the checkbox that was just toggled. The list is next
    // along, and being moved there instead would make it hard to tell what
    // the checkbox had done.
    OnAction(all, ^{ fill(readList()); updateNote(); });
    // Only the note changes: what to wait for is the list, and the list is
    // the same either way.
    OnAction(wait, ^{ updateNote(); });
    OnRadios(modes, ^{ modeState(); updateNote(); });
    list.onToggle = ^(NSInteger row, BOOL on) { (void)row; (void)on; updateNote(); };

    fill(AppTargets(c->e));
    modeState();
    updateNote();

    return RunBlockDialog(d, parent, c, ^BOOL {
        const int mode = modeOf();
        const std::vector<std::wstring> picked = readList();

        // Only a block that goes by name needs any. The other two work it out
        // for themselves, and refusing them here would mean an empty list
        // stopping a block that never reads it.
        if (picked.empty() && mode == AS_NAMED)
        {
            Refuse(d, list.table,
                   L"No application is ticked. Tick one or more in the list, or use "
                   L"Add Application to name one that is not playing anything yet. "
                   L"You can also point this block at whatever is in front instead, "
                   L"which needs no list at all.");
            return NO;
        }

        // Kept whichever mode is chosen, so switching back to the list finds
        // what was picked before. processName stays as the first of them: it
        // is what a FastRoute without this feature would read.
        if (!picked.empty())
        {
            c->e.appNames = picked;
            c->e.processName = picked[0];
            c->e.processId = 0;
        }
        c->e.appSource = mode;
        c->e.appWaitForStart = IsOn(wait);
        c->e.enabled = IsOn(enabled);
        c->e.volumePct = vol.value;
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Input / output device block
// ---------------------------------------------------------------------------

// "System default" first, then every device, the current default marked. The
// rows' tags index `endpoints`; -1 is the default.
static void FillDevicePopup(NSPopUpButton* p, std::vector<AudioEndpoint>& endpoints,
                            bool render, const std::wstring& keepId)
{
    endpoints = EnumEndpoints(render);
    std::vector<std::wstring> titles{ L"System default" };
    std::vector<int> values{ -1 };
    int select = -1;
    for (size_t i = 0; i < endpoints.size(); ++i)
    {
        std::wstring label = endpoints[i].name;
        if (endpoints[i].isDefault) label += L" (current default)";
        titles.push_back(label);
        values.push_back((int)i);
        if (!keepId.empty() && endpoints[i].id == keepId) select = (int)i;
    }
    FillPopup(p, titles, values, select);
}

static void ReadDevicePopup(NSPopUpButton* p, const std::vector<AudioEndpoint>& endpoints,
                            Block& b)
{
    const int d = PopupValue(p, -1);
    if (d < 0 || (size_t)d >= endpoints.size())
    {
        b.deviceId.clear();
        b.deviceName = L"System default";
    }
    else
    {
        b.deviceId = endpoints[(size_t)d].id;
        b.deviceName = endpoints[(size_t)d].name;
    }
}

static bool EditDevice(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    const bool render = c->e.typeId == BT_OUTPUT_DEVICE;
    FRDialog* d = [[FRDialog alloc] initWithTitle:render ? @"Output Device Block"
                                                         : @"Input Device Block"];
    auto endpoints = std::make_shared<std::vector<AudioEndpoint>>();

    NSPopUpButton* dev = [d addPopup:render ? @"Output device:" : @"Input device:"
                               items:@[] selected:-1];
    FillDevicePopup(dev, *endpoints, render, c->e.deviceId);
    NSButton* refresh = Button(d, @"Refresh", ^{
        FillDevicePopup(dev, *endpoints, render, c->e.deviceId);
        [d.window makeFirstResponder:dev];
    });
    AddToRow(dev, refresh);

    NSButton* enabled = AddEnabled(d, c->e);
    FRSlider* vol = AddVolume(d, @"Volume:", c->e.volumePct);

    return RunBlockDialog(d, parent, c, ^BOOL {
        ReadDevicePopup(dev, *endpoints, c->e);
        c->e.enabled = IsOn(enabled);
        c->e.volumePct = vol.value;
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Stream URL block
// ---------------------------------------------------------------------------

static bool EditStream(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Stream URL Block"];

    NSTextField* url = [d addTextField:@"Stream address:" value:NS(c->e.url)];
    // Which decoder takes which format is worth saying, because the two
    // halves are different code and fail differently.
    [d addNote:@"Ogg Vorbis and Opus are decoded by FastRoute; MP3, AAC, FLAC and "
               @"the rest by macOS. An http or https address."];

    FRSlider* buffer = [d addSlider:@"Buffer:" min:200 max:10000 value:c->e.bufferMs
                               page:500 format:Unit(L" ms")];
    [d addNote:@"A bigger buffer rides out a worse connection, and is that much more delay."];

    NSButton* reconnect = [d addCheckbox:@"Reconnect automatically if the stream drops"
                                 checked:c->e.reconnect];
    NSTextField* retry = [d addNumberField:@"Wait this long before trying again, in seconds:"
                                       min:1 max:3600 value:c->e.retrySeconds];
    FRSlider* vol = AddVolume(d, @"Volume:", c->e.volumePct);
    NSButton* enabled = AddEnabled(d, c->e);

    void (^sync)(void) = ^{ SetAvailable(retry, IsOn(reconnect)); };
    OnAction(reconnect, sync);
    sync();

    return RunBlockDialog(d, parent, c, ^BOOL {
        const std::wstring want = FieldText(url);
        if (want.empty())
        {
            Refuse(d, url, L"Type the address of the stream, starting with "
                           L"http:// or https://.");
            return NO;
        }
        if (wcsncasecmp(want.c_str(), L"http://", 7) != 0 &&
            wcsncasecmp(want.c_str(), L"https://", 8) != 0)
        {
            Refuse(d, url, L"FastRoute opens http:// and https:// addresses. "
                           L"For a file already on this Mac, use a player "
                           L"application and capture it with an Application block.");
            return NO;
        }

        const std::wstring retryText = FieldText(retry);
        const int r = retry.intValue;
        const bool got = !retryText.empty();
        if (IsOn(reconnect) && (!got || r < 1 || r > 3600))
        {
            Refuse(d, retry, L"Type how long to wait before trying again, from "
                             L"1 to 3600 seconds.");
            return NO;
        }

        c->e.url = want;
        c->e.bufferMs = buffer.value;
        c->e.reconnect = IsOn(reconnect);
        if (got && r >= 1 && r <= 3600) c->e.retrySeconds = r;
        c->e.enabled = IsOn(enabled);
        c->e.volumePct = vol.value;
        return YES;
    });
}

// ---------------------------------------------------------------------------
// System audio block
//
// The exclusions are a real list with checkboxes rather than a text box of
// names: Space toggles a row, the checked state is part of what VoiceOver
// reads out, and the applications currently making sound are already in the
// list to be picked from.
// ---------------------------------------------------------------------------

static bool EditSystem(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"System Audio Block"];
    auto endpoints = std::make_shared<std::vector<AudioEndpoint>>();
    auto names = std::make_shared<std::vector<std::wstring>>();   // one per row

    NSPopUpButton* dev = [d addPopup:@"Capture what is playing on this device:"
                               items:@[] selected:-1];
    FillDevicePopup(dev, *endpoints, true, c->e.deviceId);

    FRList* list = [d addList:@"Exclude these applications:" rows:7];
    list.checkable = YES;

    std::vector<std::wstring> (^readList)(void) = ^std::vector<std::wstring> {
        std::vector<std::wstring> out;
        for (size_t i = 0; i < names->size(); ++i)
            if ([list isChecked:(NSInteger)i]) out.push_back((*names)[i]);
        return out;
    };

    // Everything playing to the chosen device right now, plus any name already
    // excluded that is not - an application you excluded yesterday should not
    // vanish off the list because it happens not to be running today.
    void (^fill)(const std::vector<std::wstring>&) = ^(const std::vector<std::wstring>& checked) {
        names->clear();
        const int at = PopupValue(dev, -1);
        const std::wstring id = (at >= 0 && (size_t)at < endpoints->size())
            ? (*endpoints)[(size_t)at].id : std::wstring();
        for (const AudioProcess& p : EnumAudioProcessesOn(id))
        {
            bool dup = false;
            for (const std::wstring& n : *names) if (IEquals(n, p.exeName)) dup = true;
            if (!dup && !p.exeName.empty()) names->push_back(p.exeName);
        }
        for (const std::wstring& e : checked)
        {
            bool dup = false;
            for (const std::wstring& n : *names) if (IEquals(n, e)) dup = true;
            if (!dup) names->push_back(e);
        }
        NSMutableArray<NSString*>* rows = [NSMutableArray array];
        NSMutableArray<NSNumber*>* checks = [NSMutableArray array];
        for (const std::wstring& n : *names)
        {
            [rows addObject:NS(n)];
            bool on = false;
            for (const std::wstring& e : checked) if (IEquals(e, n)) on = true;
            [checks addObject:@(on)];
        }
        [list setItems:rows checked:checks];
    };

    NSButton* refresh = Button(d, @"Refresh", ^{
        // Keep what is ticked: refreshing is for picking up an application
        // that has started since, not for starting again.
        std::vector<std::wstring> keep = readList();
        const int at = PopupValue(dev, -1);
        const std::wstring keepId = (at >= 0 && (size_t)at < endpoints->size())
            ? (*endpoints)[(size_t)at].id : std::wstring();
        FillDevicePopup(dev, *endpoints, true, keepId);
        fill(keep);
        [d.window makeFirstResponder:list.table];
    });
    AddToRow(dev, refresh);
    // A different device has different applications playing to it.
    OnAction(dev, ^{ fill(readList()); });

    NSButton* add = RowButton(d, @"Add Application...", ^{
        std::wstring name;
        if (!PromptForName(d.window, @"Exclude Application",
                           @"Application name, such as Google Chrome:", name))
            return;
        std::vector<std::wstring> keep = readList();
        bool dup = false;
        for (const std::wstring& e : keep) if (IEquals(e, name)) dup = true;
        if (!dup) keep.push_back(name);
        fill(keep);
        [d.window makeFirstResponder:list.table];
    });

    // Excluding anything at all needs process taps. A build that runs at all
    // has them, but the question is kept in one place, and if it is ever no
    // the dialog says so before the block is tried rather than after.
    if (ProcessTapsAvailable())
        [d addNote:@"With nothing excluded, everything playing to this device is "
                   @"captured. Excluding an application leaves it out, together "
                   @"with its child processes. The list is what is playing to this "
                   @"device now, and anything already excluded."];
    else
    {
        [d addNote:@"Excluding applications needs macOS 14.2 or later. This device "
                   @"can still be captured whole."];
        list.table.enabled = NO;
        add.enabled = NO;
    }

    FRSlider* vol = AddVolume(d, @"Volume:", c->e.volumePct);
    NSButton* enabled = AddEnabled(d, c->e);

    fill(c->e.excludeApps);

    return RunBlockDialog(d, parent, c, ^BOOL {
        ReadDevicePopup(dev, *endpoints, c->e);
        c->e.excludeApps = readList();
        c->e.enabled = IsOn(enabled);
        c->e.volumePct = vol.value;
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Gain effect block
// ---------------------------------------------------------------------------

static bool EditGain(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Gain Effect Block"];
    FRSlider* vol = AddVolume(d, @"Gain applied to everything above this block:",
                              c->e.volumePct);
    NSButton* enabled = AddEnabled(d, c->e);
    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.enabled = IsOn(enabled);
        c->e.volumePct = vol.value;
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Denoise blocks
// ---------------------------------------------------------------------------

static bool EditDenoise(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    const bool speex = c->e.typeId == BT_FX_SPEEX;
    FRDialog* d = [[FRDialog alloc] initWithTitle:speex ? @"Speex Denoise Block"
                                                        : @"RNNoise Denoise Block"];

    // RNNoise has no strength control of its own: the model decides how much
    // to remove, so only the mix is meaningful there.
    FRSlider* sup = nil;
    if (speex)
        sup = [d addSlider:@"Noise suppression:" min:3 max:45 value:c->e.suppressDb
                      page:10 format:Unit(L" dB")];
    FRSlider* mix = [d addSlider:@"Mix, dry to fully denoised:" min:0 max:100
                           value:c->e.mixPct page:10 format:Unit(L"%")];
    NSButton* enabled = AddEnabled(d, c->e);

    return RunBlockDialog(d, parent, c, ^BOOL {
        if (sup) c->e.suppressDb = sup.value;
        c->e.mixPct = mix.value;
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

// ---------------------------------------------------------------------------
// The file fields, shared by the Recorder and the Buffer
//
// The folder, template, format, bitrate, rate and depth. The recorder and the
// buffer ask exactly the same question about where a file goes and what it
// is, so they ask it with the same controls and the same code.
// ---------------------------------------------------------------------------

struct FileFields
{
    NSTextField*   folder = nil;
    NSTextField*   tmpl = nil;
    NSPopUpButton* format = nil;
    NSPopUpButton* kbps = nil;
    NSPopUpButton* rate = nil;
    NSPopUpButton* bits = nil;
};
using Files = std::shared_ptr<FileFields>;

static const wchar_t* kTokenHelp =
    L"Use {session}, {block}, {index}, {date}, {time}, {datetime} and {n}. "
    L"{index} is the block's place in the pipeline. A slash in the template "
    L"makes a folder. Leave the folder blank for your Music folder.";

static int SelectedFormat(const Files& f, int fallback)
{
    return PopupValue(f->format, fallback);
}

// Which rate and depth the two popups are on. Nothing is read from a popup
// that the format has made unavailable: it still holds whatever the last
// format put there, and storing that would quietly change a setting nobody
// touched.
static int SelectedRecRate(const Files& f)
{
    return f->rate.enabled ? PopupValue(f->rate, 0) : 0;
}

static int SelectedRecBits(const Files& f)
{
    return f->bits.enabled ? PopupValue(f->bits, 0) : 0;
}

static int SelectedBitrate(const Files& f)
{
    return PopupValue(f->kbps, 192);
}

// The sample rate and bit depth, which depend on the format: some encoders
// take only some rates, and the lossy formats have no bit depth at all.
// Refilled whenever the format changes, so what is in the list is always
// something the file can actually be written as rather than something that
// fails when you press run.
static void FillRateAndDepth(const Files& f, int wantRate, int wantBits)
{
    const RecFormat fmt = (RecFormat)SelectedFormat(f, 0);

    const std::vector<int>& offered = RecFormatRates(fmt);
    // Empty means the format takes anything, so the choice is ours to make.
    static const int kAnyRates[] = { 8000, 11025, 16000, 22050, 24000, 32000,
                                     44100, 48000, 88200, 96000, 176400, 192000 };
    std::vector<int> rates = offered;
    if (rates.empty())
        rates.assign(kAnyRates, kAnyRates + sizeof(kAnyRates) / sizeof(kAnyRates[0]));

    std::vector<std::wstring> titles{ L"The session's own rate" };
    std::vector<int> values{ 0 };
    for (int hz : rates) { titles.push_back(FormatW(L"%d Hz", hz)); values.push_back(hz); }
    FillPopup(f->rate, titles, values, wantRate);
    // One rate on offer is not a choice: Opus writes 48 kHz whatever it is
    // handed, and a popup that can only be set to what it already says would
    // be a control that does nothing.
    SetAvailable(f->rate, rates.size() > 1);

    const std::vector<int>& depths = RecFormatDepths(fmt);
    titles.assign(1, BitDepthText(16));
    values.assign(1, 0);
    for (int bits : depths)
    {
        if (bits == 16) continue;      // already there, as the default
        titles.push_back(BitDepthText(bits));
        values.push_back(bits);
    }
    FillPopup(f->bits, titles, values, wantBits);
    SetAvailable(f->bits, !depths.empty());
}

// The bitrates the chosen format can be written at, at the chosen rate.
// libvorbis refuses 192 kbps at 22050 Hz, so for Ogg this list shortens as
// the rate comes down - and a bitrate that cannot be written must not be
// something the dialog let you pick.
static void FillBitrate(const Files& f, int want)
{
    const RecFormat fmt = (RecFormat)SelectedFormat(f, 0);
    const std::vector<int> kbps = RecFormatBitrates(fmt, SelectedRecRate(f));

    std::vector<std::wstring> titles;
    std::vector<int> values;
    int sel = -1, bestDelta = -1;
    for (int k : kbps)
    {
        titles.push_back(FormatW(L"%d kbps", k));
        values.push_back(k);
        // Nearest to what the block asked for, so narrowing the list moves the
        // selection as little as it can rather than back to the start of it.
        const int delta = k > want ? k - want : want - k;
        if (bestDelta < 0 || delta < bestDelta) { bestDelta = delta; sel = k; }
    }
    FillPopup(f->kbps, titles, values, sel);
    SetAvailable(f->kbps, !kbps.empty());
}

// Rebuilt from what is selected now rather than from the block, so a rate
// still on offer after the format changed stays chosen and one that is not
// falls back to the session's rather than to something silently different.
// The bitrate follows, because changing the rate can shorten its list.
static void RefillRateAndDepth(const Files& f)
{
    const int rate = SelectedRecRate(f);
    const int bits = SelectedRecBits(f);
    const int kbps = SelectedBitrate(f);
    FillRateAndDepth(f, rate, bits);
    FillBitrate(f, kbps);
}

// Which formats this Mac can actually encode. A format with no encoder here
// is left out of the list entirely rather than offered and then refused at run
// time, so the row is not the stored value: the tag is.
static Files AddFileFields(FRDialog* d, const Block& b, NSString* folderLabel,
                           NSString* browseTitle)
{
    Files f = std::make_shared<FileFields>();

    f->folder = [d addTextField:folderLabel value:NS(b.folder)];
    NSTextField* folderField = f->folder;
    __weak FRDialog* wd = d;
    NSButton* browse = Button(d, @"Browse...", ^{
        std::wstring folder = Trim(WS(folderField.stringValue));
        if (PickFolder(wd.window, browseTitle, folder))
            folderField.stringValue = NS(folder);
        [wd.window makeFirstResponder:folderField];
    });
    AddToRow(f->folder, browse);

    f->tmpl = [d addTextField:@"File name template:"
                        value:b.nameTemplate.empty() ? @"{session} {date} {time}"
                                                     : NS(b.nameTemplate)];
    [d addNote:NS(kTokenHelp)];

    std::vector<std::wstring> titles;
    std::vector<int> values;
    for (int i = 0; i < kRecFormatCount; ++i)
    {
        RecFormat fmt = (RecFormat)i;
        if (!RecFormatAvailable(fmt)) continue;
        titles.push_back(RecFormatName(fmt));
        values.push_back(i);
    }
    f->format = AddPopup(d, @"Format:", titles, values, b.recFormat);
    f->kbps = [d addPopup:@"Bitrate:" items:@[] selected:-1];
    f->rate = [d addPopup:@"Sample rate:" items:@[] selected:-1];
    f->bits = [d addPopup:@"Bit depth:" items:@[] selected:-1];

    FillRateAndDepth(f, b.recRateHz, b.recBits);
    FillBitrate(f, b.bitrateKbps);

    // The callbacks share the fields; ReleaseBlocks lets go of them, and so of
    // the fields, when the dialog ends.
    Files keep = f;
    OnAction(f->format, ^{ RefillRateAndDepth(keep); });
    // Changing the rate can shorten what bitrates are left, for Ogg.
    OnAction(f->rate, ^{ FillBitrate(keep, SelectedBitrate(keep)); });
    return f;
}

static void ReadFileFields(const Files& f, Block& b)
{
    b.folder = Trim(WS(f->folder.stringValue));
    b.nameTemplate = Trim(WS(f->tmpl.stringValue));
    b.recFormat = SelectedFormat(f, b.recFormat);

    // Left alone when the format has no bitrate, so switching a block to WAV
    // and back does not lose the bitrate it was set to.
    if (f->kbps.enabled) b.bitrateKbps = SelectedBitrate(f);

    b.recRateHz = SelectedRecRate(f);
    b.recBits = SelectedRecBits(f);
}

// ---------------------------------------------------------------------------
// Recorder block
// ---------------------------------------------------------------------------

static bool EditRecorder(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Recorder Block"];

    Files files = AddFileFields(d, c->e, @"Save recordings to:",
                                @"Choose where recordings are saved");

    // Position is the value, which is why the RM_ constants are 0, 1 and 2 in
    // that order.
    const int startMode = (c->e.recMode >= RM_MIXED && c->e.recMode <= RM_BOTH)
        ? c->e.recMode : RM_MIXED;
    NSPopUpButton* mode = AddPopup(d, @"Recording mode:",
        { L"The mix, in one file", L"Each input block, in a file of its own",
          L"Both: the mix, and each input block" },
        { RM_MIXED, RM_TRACKS, RM_BOTH }, startMode);
    NSTextField* modeNote = [d addNote:@""];

    NSButton* gate = [d addCheckbox:@"Skip silence, writing nothing while it is quiet"
                            checked:c->e.skipSilence];
    // The gate only ever cuts, so the top of its range is -20 dB.
    const int level = std::min(-20, std::max(-80, c->e.silenceDb));
    FRSlider* gateLevel = [d addSlider:@"Level:" min:-80 max:-20 value:level page:3
                                format:SignedDb()];
    // One past the seconds range is "always": the gate opens once and never
    // shuts, so the threshold only decides when to start.
    FRSlider* hold = [d addSlider:@"Keep going for:" min:0 max:kHoldMaxSec + 1
                            value:c->e.silenceHoldSec == kHoldAlways ? kHoldMaxSec + 1
                                                                     : c->e.silenceHoldSec
                             page:10 format:^NSString*(int v) { return NS(HoldText(v)); }];

    const int startSplit = (c->e.splitMode >= 0 && c->e.splitMode <= 2) ? c->e.splitMode : 0;
    NSPopUpButton* split = AddPopup(d, @"Start new file:",
        { L"Never", L"After a number of minutes", L"After a number of megabytes" },
        { 0, 1, 2 }, startSplit);
    NSTextField* every = [d addNumberField:@"Every:" min:1 max:4000
                                     value:startSplit == 2 ? c->e.splitMb : c->e.splitMinutes];
    NSTextField* units = [NSTextField labelWithString:@""];
    // The units belong to the field's name, which is where VoiceOver reads
    // them; on screen they sit after it, as on Windows.
    units.accessibilityElement = NO;
    AddToRow(every, units);

    FRSlider* vol = AddVolume(d, @"Volume:", c->e.volumePct);
    NSButton* enabled = AddEnabled(d, c->e);

    void (^sync)(void) = ^{
        const int m = PopupValue(mode, RM_MIXED);
        modeNote.stringValue = NS(RecModeNoteText(m));

        // The gate and splitting by size do not reach the tracks, so with no
        // mixed file to apply them to there is nothing for them to do.
        const bool anyMix = m != RM_TRACKS;
        gate.enabled = anyMix;
        const bool on = anyMix && IsOn(gate);
        SetAvailable(gateLevel, on);
        SetAvailable(hold, on);

        const int s = PopupValue(split, 0);
        SetAvailable(every, s > 0);
        units.stringValue = NS(SplitUnitsText(s));
        every.accessibilityLabel = s > 0
            ? [NSString stringWithFormat:@"Every, %@", NS(SplitUnitsText(s))] : @"Every";
    };
    OnAction(mode, sync);
    OnAction(gate, sync);
    OnAction(split, sync);
    sync();

    return RunBlockDialog(d, parent, c, ^BOOL {
        const int s = PopupValue(split, 0);
        int v = 0;
        if (s)
        {
            const int hi = (s == 1) ? 1440 : 4000;
            v = every.intValue;
            if (FieldText(every).empty() || v < 1 || v > hi)
            {
                Refuse(d, every, FormatW(L"Type how many %s each file should hold, "
                                         L"from %d to %d.",
                                         s == 1 ? L"minutes" : L"megabytes", 1, hi));
                return NO;
            }
        }

        ReadFileFields(files, c->e);
        c->e.recMode = PopupValue(mode, RM_MIXED);
        c->e.skipSilence = IsOn(gate);
        c->e.silenceDb = gateLevel.value;
        c->e.silenceHoldSec = hold.value > kHoldMaxSec ? kHoldAlways : hold.value;
        c->e.splitMode = s;
        if (s == 1) c->e.splitMinutes = v;
        else if (s == 2) c->e.splitMb = v;
        c->e.volumePct = vol.value;
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Tone, EQ and channel blocks
// ---------------------------------------------------------------------------

static bool EditTone(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Bass and Treble Block"];
    FRSlider* bass = [d addSlider:@"Bass, low shelf at 100 Hz:" min:-15 max:15
                            value:c->e.bassDb page:3 format:SignedDb()];
    FRSlider* treb = [d addSlider:@"Treble, high shelf at 4 kHz:" min:-15 max:15
                            value:c->e.trebleDb page:3 format:SignedDb()];
    NSButton* enabled = AddEnabled(d, c->e);
    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.bassDb = bass.value;
        c->e.trebleDb = treb.value;
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

static bool EditEq10(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"10 Band EQ Block"];
    [d addNote:@"Gain for each band, from -12 to +12 dB:"];

    NSMutableArray<FRSlider*>* bands = [NSMutableArray array];
    for (int i = 0; i < kEqBands; ++i)
        [bands addObject:[d addSlider:NS(EqBandLabel(i) + L":") min:-12 max:12
                                value:c->e.eqDb[i] page:3 format:SignedDb()]];

    RowButton(d, @"Reset to Flat", ^{
        for (FRSlider* s in bands) s.value = 0;
        [d.window makeFirstResponder:bands[0]];
    });
    NSButton* enabled = AddEnabled(d, c->e);

    return RunBlockDialog(d, parent, c, ^BOOL {
        for (int i = 0; i < kEqBands; ++i) c->e.eqDb[i] = bands[(NSUInteger)i].value;
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

static bool EditChannels(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Channel Mixer Block"];

    // Pan gets its own words because a position is a place, not a number.
    // PanText is the model's spelling, so the slider and the block's one-line
    // summary say the same thing.
    SliderFormat pan = ^NSString*(int v) { return NS(PanText(v)); };
    NSArray<NSString*>* volLabels = @[ @"Left channel volume:", @"Right channel volume:" ];
    NSArray<NSString*>* panLabels = @[ @"Left channel pan:", @"Right channel pan:" ];

    NSMutableArray<FRSlider*>* vols = [NSMutableArray array];
    NSMutableArray<FRSlider*>* pans = [NSMutableArray array];
    for (int ch = 0; ch < kMixChannels; ++ch)
    {
        [vols addObject:[d addSlider:volLabels[(NSUInteger)ch] min:kChanGainMin max:kChanGainMax
                               value:c->e.chanGainDb[ch] page:6 format:Unit(L" dB")]];
        [pans addObject:[d addSlider:panLabels[(NSUInteger)ch] min:kChanPanMin max:kChanPanMax
                               value:c->e.chanPan[ch] page:10 format:pan]];
    }
    [d addNote:@"The defaults - each channel hard over on its own side - change nothing."];
    RowButton(d, @"Reset channels", ^{
        // Back to the identity, which is the setting somebody who has got lost
        // in four sliders is trying to find their way back to.
        Block def;
        for (int ch = 0; ch < kMixChannels; ++ch)
        {
            vols[(NSUInteger)ch].value = def.chanGainDb[ch];
            pans[(NSUInteger)ch].value = def.chanPan[ch];
        }
        [d.window makeFirstResponder:vols[0]];
    });

    FRSlider* width = [d addSlider:@"Stereo width:" min:0 max:200 value:c->e.widthPct
                              page:10 format:Unit(L"%")];
    [d addNote:@"0% is mono, 100% leaves the channels as they are, and 200% doubles "
               @"the difference between them."];
    NSButton* swap = [d addCheckbox:@"Reverse the left and right channels"
                            checked:c->e.swapChannels];
    NSButton* centre = [d addCheckbox:@"Cancel the centre, which removes most lead vocals"
                              checked:c->e.centreCancel];
    [d addNote:@"What centre cancel leaves behind is out of phase between the two "
               @"channels, so it disappears if the audio is later summed to mono."];
    NSButton* enabled = AddEnabled(d, c->e);

    return RunBlockDialog(d, parent, c, ^BOOL {
        for (int ch = 0; ch < kMixChannels; ++ch)
        {
            c->e.chanGainDb[ch] = vols[(NSUInteger)ch].value;
            c->e.chanPan[ch] = pans[(NSUInteger)ch].value;
        }
        c->e.widthPct = width.value;
        c->e.swapChannels = IsOn(swap);
        c->e.centreCancel = IsOn(centre);
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Four band parametric EQ
//
// One band at a time rather than sixteen controls at once. Each row of the
// list is a whole band written out - "Band 2: Peaking at 500 Hz, +3 dB, Q 1.0"
// - so a reader gets the setting from the row instead of having to visit four
// controls to find out what it says, and the four controls below edit whatever
// is selected.
//
// The bands are written into the block being edited as the controls move, so
// the rows are always the truth; Cancel throws the copy away.
// ---------------------------------------------------------------------------

static bool EditParametric(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"4 Band Parametric EQ Block"];

    FRList* list = [d addList:@"Bands:" rows:4];
    NSPopUpButton* type = AddIndexPopup(d, @"Shape:", PT_COUNT, ParaTypeName, PT_PEAK);
    FRSlider* freq = [d addSlider:@"Frequency:" min:0 max:kPeqFreqSteps value:0
                             page:kPeqFreqSteps / 20
                           format:^NSString*(int v) { return NS(ParaHzText(PeqPosToHz(v))); }];
    FRSlider* gain = [d addSlider:@"Gain:" min:kParaGainMin max:kParaGainMax value:0
                             page:3 format:SignedDb()];
    FRSlider* q = [d addSlider:@"Q, how narrow the band is:" min:kParaQMin max:kParaQMax
                         value:10 page:5
                        format:^NSString*(int v) { return NS(PeqQText(v)); }];

    // Which band the controls are showing, and whether they are being set
    // from it - in which case moving them is not an edit.
    __block int band = 0;
    __block bool syncing = false;

    void (^fillList)(int) = ^(int select) {
        NSMutableArray<NSString*>* rows = [NSMutableArray array];
        for (int i = 0; i < kParaBands; ++i) [rows addObject:NS(ParaBandText(c->e, i))];
        syncing = true;
        list.items = rows;
        list.selectedRow = select;
        syncing = false;
    };

    // Rewrites one row in place, keeping the selection.
    void (^refreshRow)(int) = ^(int i) {
        [list setText:NS(ParaBandText(c->e, i)) row:i];
    };

    // Shows the selected band in the four controls, and greys out what does
    // not apply: a pass filter has no gain, and an off band has nothing at all.
    void (^syncControls)(void) = ^{
        const int i = band;
        const int t = c->e.paraType[i];
        const bool on = t != PT_OFF;
        syncing = true;
        [type selectItemWithTag:t];
        freq.value = PeqHzToPos(c->e.paraHz[i]);
        // The stored frequency rather than the slider position's, which can
        // round to a neighbour of it.
        [freq setReadoutText:NS(ParaHzText(c->e.paraHz[i]))];
        gain.value = c->e.paraGainDb[i];
        q.value = c->e.paraQ[i];
        syncing = false;
        SetAvailable(freq, on);
        SetAvailable(q, on);
        SetAvailable(gain, on && ParaTypeUsesGain(t));
    };

    __weak FRList* wlist = list;
    list.onSelect = ^(NSInteger row) {
        if (syncing) return;
        // A list with nothing selected would leave the controls editing a band
        // nobody can see, so the selection is put back instead.
        if (row < 0 || row >= kParaBands)
        {
            syncing = true;
            wlist.selectedRow = band;
            syncing = false;
            return;
        }
        band = (int)row;
        syncControls();
    };
    freq.onChange = ^{
        if (syncing) return;
        c->e.paraHz[band] = PeqPosToHz(freq.value);
        refreshRow(band);
    };
    gain.onChange = ^{
        if (syncing) return;
        c->e.paraGainDb[band] = gain.value;
        refreshRow(band);
    };
    q.onChange = ^{
        if (syncing) return;
        c->e.paraQ[band] = q.value;
        refreshRow(band);
    };
    OnAction(type, ^{
        c->e.paraType[band] = PopupValue(type, PT_PEAK);
        syncControls();
        refreshRow(band);
    });

    RowButton(d, @"Reset all bands", ^{
        Block fresh;
        for (int i = 0; i < kParaBands; ++i)
        {
            c->e.paraType[i]   = fresh.paraType[i];
            c->e.paraHz[i]     = fresh.paraHz[i];
            c->e.paraGainDb[i] = fresh.paraGainDb[i];
            c->e.paraQ[i]      = fresh.paraQ[i];
        }
        band = 0;
        fillList(0);
        syncControls();
        [d.window makeFirstResponder:list.table];
    });
    NSButton* enabled = AddEnabled(d, c->e);

    fillList(0);
    syncControls();

    return RunBlockDialog(d, parent, c, ^BOOL {
        // The bands were written as they were edited, so there is nothing to
        // collect here but the enabled flag.
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Noise gate
// ---------------------------------------------------------------------------

static bool EditGate(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Noise Gate Block"];
    FRSlider* thresh = [d addSlider:@"Threshold, below which the gate shuts:"
                                min:kGateThreshMin max:kGateThreshMax
                              value:c->e.gateThreshDb page:3 format:Unit(L" dB")];
    FRSlider* range = [d addSlider:@"Cut applied while it is shut:"
                               min:kGateRangeMin max:kGateRangeMax
                             value:c->e.gateRangeDb page:3 format:Unit(L" dB")];
    FRSlider* attack = [d addSlider:@"Attack, how fast it opens:"
                                min:kGateAttackMin max:kGateAttackMax
                              value:c->e.gateAttackMs page:5 format:Unit(L" ms")];
    FRSlider* hold = [d addSlider:@"Hold, how long it stays open after the sound stops:"
                              min:kGateHoldMin max:kGateHoldMax
                            value:c->e.gateHoldMs page:50 format:Unit(L" ms")];
    FRSlider* release = [d addSlider:@"Release, how fast it shuts afterwards:"
                                 min:kGateReleaseMin max:kGateReleaseMax
                               value:c->e.gateReleaseMs page:50 format:Unit(L" ms")];
    FRSlider* look = [d addSlider:@"Lookahead, how early it starts opening:"
                              min:kGateLookaheadMin max:kGateLookaheadMax
                            value:c->e.gateLookaheadMs page:5 format:Unit(L" ms")];
    [d addNote:@"The gate opens at the threshold but does not shut until the sound has "
               @"fallen 3 dB below it, so a signal sitting on the line does not switch "
               @"it on and off. A cut of 0 dB turns the gate off. The lookahead delays "
               @"the audio by its own length, which is how the gate can be open before "
               @"the sound arrives; set it at least as long as the attack, or the attack "
               @"will still be running when the sound gets there."];
    NSButton* enabled = AddEnabled(d, c->e);

    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.gateThreshDb = thresh.value;
        c->e.gateRangeDb = range.value;
        c->e.gateAttackMs = attack.value;
        c->e.gateHoldMs = hold.value;
        c->e.gateReleaseMs = release.value;
        c->e.gateLookaheadMs = look.value;
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Compressor
// ---------------------------------------------------------------------------

static bool EditCompressor(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Compressor Block"];

    __block FRSlider* makeup = nil;
    FRSlider* thresh = [d addSlider:@"Threshold, the level reduction starts at:"
                                min:kCompThreshMin max:kCompThreshMax
                              value:c->e.compThreshDb page:3 format:Unit(L" dB")];
    FRSlider* ratio = [d addSlider:@"Ratio, how much of what is over it gets through:"
                               min:kCompRatioMin max:kCompRatioMax
                             value:c->e.compRatio page:1 format:Unit(L":1")];
    FRSlider* attack = [d addSlider:@"Attack, how fast it takes hold:"
                                min:kCompAttackMin max:kCompAttackMax
                              value:c->e.compAttackMs page:5 format:Unit(L" ms")];
    FRSlider* release = [d addSlider:@"Release, how fast it lets go again:"
                                 min:kCompReleaseMin max:kCompReleaseMax
                               value:c->e.compReleaseMs page:50 format:Unit(L" ms")];
    NSButton* autoMakeup = [d addCheckbox:@"Automatic makeup gain" checked:c->e.compAutoMakeup];

    // The makeup readout says the figure either way. On automatic the slider
    // is unavailable rather than hidden, so tabbing past it still says what
    // the setting is instead of the control simply not being there.
    __weak NSButton* wAuto = autoMakeup;
    __weak FRSlider* wThresh = thresh;
    __weak FRSlider* wRatio = ratio;
    makeup = [d addSlider:@"Makeup gain, added after the reduction:"
                      min:0 max:kCompMakeupMax value:c->e.compMakeupDb page:3
                   format:^NSString*(int v) {
                       return NS(CompMakeupText(wAuto && IsOn(wAuto), v,
                                                wThresh.value, wRatio.value));
                   }];
    NSButton* enabled = AddEnabled(d, c->e);

    void (^state)(void) = ^{
        SetAvailable(makeup, !IsOn(autoMakeup));
        [makeup refreshReadout];
    };
    // Threshold and ratio are what the automatic figure is worked out from,
    // so it is refreshed on either of them.
    thresh.onChange = ^{ [makeup refreshReadout]; };
    ratio.onChange = ^{ [makeup refreshReadout]; };
    OnAction(autoMakeup, state);
    state();

    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.compThreshDb = thresh.value;
        c->e.compRatio = ratio.value;
        c->e.compAttackMs = attack.value;
        c->e.compReleaseMs = release.value;
        c->e.compMakeupDb = makeup.value;
        c->e.compAutoMakeup = IsOn(autoMakeup);
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Limiter, normaliser and clipping monitor
// ---------------------------------------------------------------------------

static bool EditLimiter(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Limiter Block"];
    FRSlider* ceil = [d addSlider:@"Ceiling, which nothing is allowed above:"
                              min:kLimCeilingMin max:kLimCeilingMax
                            value:c->e.limCeilingDb page:1 format:Unit(L" dB")];
    FRSlider* release = [d addSlider:@"Release, how fast the level comes back:"
                                 min:kLimReleaseMin max:kLimReleaseMax
                               value:c->e.limReleaseMs page:25 format:Unit(L" ms")];
    FRSlider* look = [d addSlider:@"Lookahead, which is also the delay it adds:"
                              min:kLimLookaheadMin max:kLimLookaheadMax
                            value:c->e.limLookaheadMs page:1 format:Unit(L" ms")];
    [d addNote:@"Lookahead holds the audio back so the level is already down when a peak "
               @"arrives. At zero there is nothing to look ahead at and the ceiling is "
               @"enforced by clipping."];
    NSButton* enabled = AddEnabled(d, c->e);

    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.limCeilingDb = ceil.value;
        c->e.limReleaseMs = release.value;
        c->e.limLookaheadMs = look.value;
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

static bool EditNormaliser(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Normaliser Block"];
    FRSlider* target = [d addSlider:@"Target level, which the loudest part is brought to:"
                                min:kNormTargetMin max:kNormTargetMax
                              value:c->e.normTargetDb page:2 format:Unit(L" dB")];
    FRSlider* look = [d addSlider:@"Lookahead, which is also the delay it adds:"
                              min:kNormLookaheadMin max:kNormLookaheadMax
                            value:c->e.normLookaheadMs page:10 format:Unit(L" ms")];
    FRSlider* maxGain = [d addSlider:@"Maximum boost, the most it will ever turn up:"
                                 min:kNormMaxGainMin max:kNormMaxGainMax
                               value:c->e.normMaxGainDb page:2 format:Unit(L" dB")];
    FRSlider* release = [d addSlider:@"Release, how fast the gain comes back up:"
                                 min:kNormReleaseMin max:kNormReleaseMax
                               value:c->e.normReleaseMs page:250 format:Unit(L" ms")];
    [d addNote:@"The gain follows the signal so the loudest part sits on the target. "
               @"Lookahead holds the audio back so the level is already down when a peak "
               @"arrives. Maximum boost is what stops a quiet passage being lifted until "
               @"the room tone is loud."];
    NSButton* enabled = AddEnabled(d, c->e);

    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.normTargetDb = target.value;
        c->e.normLookaheadMs = look.value;
        c->e.normMaxGainDb = maxGain.value;
        c->e.normReleaseMs = release.value;
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

static bool EditClipMonitor(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Clipping Monitor Block"];
    FRSlider* thresh = [d addSlider:@"Level that counts as clipping:"
                                min:kClipThreshMin max:kClipThreshMax
                              value:c->e.clipThreshDb page:1
                             format:^NSString*(int v) { return NS(ClipThreshText(v)); }];
    FRSlider* interval = [d addSlider:@"Least time between beeps:"
                                  min:kClipIntervalMin max:kClipIntervalMax
                                value:c->e.clipIntervalS page:1 format:Unit(L" s")];
    // On a Mac the beep is FastRoute's own sound, and FastRoute always leaves
    // itself out of what it captures - so unlike on Windows, not even a
    // session capturing system audio hears it.
    [d addNote:@"This block does not change the audio: it listens and beeps. The beep "
               @"goes to the default output device, not into this session, so nothing "
               @"downstream hears it - and since FastRoute always leaves itself out of "
               @"what it captures, not even a session capturing system audio picks it up."];
    NSButton* enabled = AddEnabled(d, c->e);

    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.clipThreshDb = thresh.value;
        c->e.clipIntervalS = interval.value;
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Buffer block
// ---------------------------------------------------------------------------

static bool EditBuffer(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Buffer Block"];

    FRSlider* secs = [d addSlider:@"How much audio to keep:" min:kBufSecondsMin
                              max:kBufSecondsMax value:c->e.bufSeconds page:30
                           format:^NSString*(int v) { return NS(DurationText(v)); }];
    FRSlider* step = [d addSlider:@"How far one rewind or fast forward moves:"
                              min:kBufStepMin max:kBufStepMax value:c->e.bufStepSec
                             page:5 format:Unit(L" s")];

    Files files = AddFileFields(d, c->e, @"Save the buffer to:",
                                @"Choose where the buffer is saved");

    __block NSTextField* note = nil;
    void (^syncNote)(void) = ^{
        int bound = 0;
        for (int a = 0; a < BA_COUNT; ++a) if (c->e.actionKey[a].Set()) ++bound;
        note.stringValue = NS(BufferKeysNote(bound));
    };
    NSButton* keys = RowButton(d, @"Action Hotkeys...", ^{
        // Edits the copy, so the keys are kept or dropped with everything
        // else in this dialog.
        if (EditBlockActions(d.window, c->e)) syncNote();
    });
    (void)keys;
    note = [d addNote:@""];
    NSButton* enabled = AddEnabled(d, c->e);
    syncNote();

    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.bufSeconds = secs.value;
        c->e.bufStepSec = step.value;
        ReadFileFields(files, c->e);
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Net Receive
//
// The list is the point of this dialog. A sender announces itself, so nobody
// should have to know an address to listen to one: the list fills itself in
// while the dialog is open, and choosing a row fills in everything underneath
// it. The address and port are still there for a sender that does not
// announce - a VBAN host, or one across a subnet where multicast does not
// reach - but they are the fallback rather than the way in.
// ---------------------------------------------------------------------------

// A port field: blank is the protocol's own default, written as 0.
static bool ReadPort(NSTextField* f, int* port)
{
    const std::wstring t = FieldText(f);
    if (t.empty()) { *port = 0; return true; }
    for (wchar_t ch : t) if (ch < L'0' || ch > L'9') return false;
    if (t.size() > 5) return false;
    const int v = (int)wcstol(t.c_str(), nullptr, 10);
    if (v < 1 || v > 65535) return false;
    *port = v;
    return true;
}

// What net::Resolve makes of the block, which is the same judgement the
// session will make when it starts. A name that does not resolve may only be
// a machine that is switched off, so this asks rather than refuses.
static BOOL CheckNetSettings(FRDialog* d, const Block& b, bool sending, NSView* focus)
{
    net::Settings s;
    std::wstring err;
    if (net::Resolve(b, sending, &s, &err)) return YES;
    const int r = AskQuestion(d.window, @"FastRoute",
                              [NSString stringWithFormat:@"%@\n\nKeep these settings anyway?",
                                                         NS(err)],
                              @[ @"Go Back", @"Keep Them" ]);
    if (r == 1) return YES;
    if (focus) [d.window makeFirstResponder:focus];
    return NO;
}

struct NetRecvState
{
    std::shared_ptr<net::Listener> listener;
    std::vector<net::Peer> shown;
    unsigned int chosenId = 0;
    bool filling = false;
};

static bool EditNetReceive(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    auto st = std::make_shared<NetRecvState>();
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Net Receive Block"];

    NSPopUpButton* protocol = AddIndexPopup(d, @"Protocol:", kNetProtocolCount,
                                            NetProtocolName, c->e.netProtocol);
    FRList* found = [d addList:@"Senders found on the network:" rows:5];
    NSButton* again = [d addButton:@"Search again" action:nil];
    NSTextField* address = [d addTextField:@"Machine sending it, if it is not in the list:"
                                     value:NS(c->e.netAddress)];
    NSTextField* port = [d addTextField:@"Port:"
                                  value:c->e.netPort > 0
                                      ? [NSString stringWithFormat:@"%d", c->e.netPort] : @""];
    NSTextField* name = [d addTextField:@"Stream name:" value:NS(c->e.netStreamName)];
    FRSlider* buffer = [d addSlider:@"Buffer, how much it holds back before playing:"
                                min:kNetBufferMsMin max:kNetBufferMsMax
                              value:c->e.netBufferMs page:25 format:Unit(L" ms")];
    NSTextField* note = [d addNote:@""];
    NSButton* enabled = AddEnabled(d, c->e);

    // Rebuilt rather than patched, because peers come and go. What has to
    // survive a rebuild is the selection: a list that reshuffled under
    // somebody reading it by arrow key would be unusable, which is why
    // Listener::Peers sorts.
    void (^fill)(void) = ^{
        unsigned int selectedId = 0;
        const NSInteger sel = found.selectedRow;
        if (sel >= 0 && (size_t)sel < st->shown.size())
            selectedId = st->shown[(size_t)sel].streamId;
        if (!selectedId) selectedId = st->chosenId;

        std::vector<net::Peer> peers = st->listener ? st->listener->Peers()
                                                    : std::vector<net::Peer>();
        // Nothing changed, so nothing is touched. Rewriting an identical list
        // every second would interrupt a reader mid-row.
        if (peers.size() == st->shown.size() && found.items.count > 0)
        {
            bool same = true;
            for (size_t i = 0; i < peers.size(); ++i)
                if (peers[i].streamId != st->shown[i].streamId ||
                    peers[i].from != st->shown[i].from ||
                    peers[i].codec != st->shown[i].codec ||
                    peers[i].rate != st->shown[i].rate)
                    same = false;
            if (same) return;
        }

        st->shown = peers;
        NSMutableArray<NSString*>* rows = [NSMutableArray array];
        NSInteger reselect = -1;
        for (size_t i = 0; i < peers.size(); ++i)
        {
            [rows addObject:NS(peers[i].Label())];
            if (selectedId && peers[i].streamId == selectedId) reselect = (NSInteger)i;
        }
        if (peers.empty()) [rows addObject:@"nothing has announced itself yet"];

        // Selecting a row from here is putting back what was there, not a
        // choice, so it must not overwrite what has been typed underneath.
        st->filling = true;
        found.items = rows;
        found.selectedRow = reselect;
        st->filling = false;
    };

    // Choosing a row fills in everything under it, so that the address, the
    // port and the name all say what was chosen rather than having to be
    // copied across by hand.
    found.onSelect = ^(NSInteger row) {
        if (st->filling || row < 0 || (size_t)row >= st->shown.size()) return;
        const net::Peer& p = st->shown[(size_t)row];
        st->chosenId = p.streamId;
        name.stringValue = NS(p.name);
        // A sender on a group is joined on that group; one that offered no
        // group can only be taken from wherever it was heard.
        address.stringValue = NS(net::AddrText(p.group ? p.group : p.from));
        port.stringValue = [NSString stringWithFormat:@"%d",
                            (int)(p.port ? p.port : net::kDataPort)];
    };

    OnAction(again, ^{
        if (st->listener)
        {
            st->listener->Poke();
            fill();
        }
        [d.window makeFirstResponder:found.table];
    });
    void (^syncNote)(void) = ^{
        note.stringValue = NS(NetRecvNoteText(PopupValue(protocol, NP_FASTROUTE)));
    };
    OnAction(protocol, syncNote);

    // The listener owns a thread and a socket, and the dialog is the only
    // reason either exists, so it lives exactly as long as the dialog.
    st->chosenId = c->e.netSourceId;
    st->listener = std::make_shared<net::Listener>();
    fill();
    syncNote();

    // Every second, in the common modes so that it runs inside the modal
    // dialog's own run loop mode as well.
    NSTimer* timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES
                                              block:^(NSTimer* t) { (void)t; fill(); }];
    [[NSRunLoop currentRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];

    const bool ok = RunBlockDialog(d, parent, c, ^BOOL {
        int p = 0;
        if (!ReadPort(port, &p))
        {
            Refuse(d, port, L"Type a port from 1 to 65535, or leave it blank for "
                            L"the usual one.");
            return NO;
        }
        Block probe = c->e;
        probe.netProtocol = PopupValue(protocol, NP_FASTROUTE);
        probe.netAddress = FieldText(address);
        probe.netStreamName = FieldText(name);
        probe.netPort = p;
        probe.netBufferMs = buffer.value;
        probe.netSourceId = st->chosenId;
        probe.enabled = IsOn(enabled);
        if (!CheckNetSettings(d, probe, false, address)) return NO;
        c->e = probe;
        return YES;
    });

    [timer invalidate];
    st->listener.reset();
    return ok;
}

// ---------------------------------------------------------------------------
// Opus, in more detail
//
// On a dialog of its own rather than six more rows on the Net Send block's,
// which already has eleven controls on it. Bitrate stays out there because it
// is the one anybody changes; these are the ones that are set once for a
// particular link and then left alone.
// ---------------------------------------------------------------------------

static bool EditNetOpus(NSWindow* parent, Block& b)
{
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Opus Settings"];
    FRSlider* loss = [d addSlider:@"Protect against loss of:" min:kNetOpusLossMin
                              max:kNetOpusLossMax value:b.netOpusLossPct page:5
                           format:Unit(L"%")];
    FRSlider* cplx = [d addSlider:@"Complexity, quality against processor time:"
                              min:kNetOpusComplexityMin max:kNetOpusComplexityMax
                            value:b.netOpusComplexity page:1 format:Unit(L"")];
    NSPopUpButton* signal = AddIndexPopup(d, @"What it is carrying:", kNetOpusSignalCount,
                                          NetOpusSignalName, b.netOpusSignal);
    NSPopUpButton* mode = AddIndexPopup(d, @"Bitrate mode:", kNetOpusRateModeCount,
                                        NetOpusRateModeName, b.netOpusRateMode);
    NSButton* dtx = [d addCheckbox:@"Send almost nothing while the input is silent"
                           checked:b.netOpusDtx];
    NSTextField* note = [d addNote:@""];

    void (^sync)(void) = ^{ note.stringValue = NS(NetOpusNoteText(loss.value, IsOn(dtx))); };
    loss.onChange = sync;
    cplx.onChange = sync;
    OnAction(dtx, sync);
    sync();

    Block* target = &b;
    d.onCommit = ^BOOL(BOOL applying) {
        (void)applying;
        target->netOpusLossPct = loss.value;
        target->netOpusComplexity = cplx.value;
        target->netOpusSignal = PopupValue(signal, NOS_AUTO);
        target->netOpusRateMode = PopupValue(mode, NOR_VBR);
        target->netOpusDtx = IsOn(dtx);
        return YES;
    };
    const BOOL ok = [d runModal:parent];
    d.onCommit = nil;
    ReleaseBlocks(d.window.contentView);
    return ok;
}

// ---------------------------------------------------------------------------
// Net Send
// ---------------------------------------------------------------------------

static bool EditNetSend(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Net Send Block"];

    NSPopUpButton* protocol = AddIndexPopup(d, @"Protocol:", kNetProtocolCount,
                                            NetProtocolName, c->e.netProtocol);
    NSPopUpButton* mode = AddIndexPopup(d, @"Send to:", kNetModeCount,
                                        NetModeName, c->e.netMode);
    NSTextField* address = [d addTextField:@"Address:" value:NS(c->e.netAddress)];
    NSTextField* port = [d addTextField:@"Port:"
                                  value:c->e.netPort > 0
                                      ? [NSString stringWithFormat:@"%d", c->e.netPort] : @""];
    NSTextField* name = [d addTextField:@"Stream name:" value:NS(c->e.netStreamName)];
    NSPopUpButton* codec = AddIndexPopup(d, @"Codec:", net::kNetCodecCount,
                                         // Called through a lambda rather than
                                         // named, so the symbol is bound on its
                                         // first call rather than at load.
                                         [](int i) { return net::NetCodecName(i); },
                                         c->e.netCodec >= 0 && c->e.netCodec < net::kNetCodecCount
                                             ? c->e.netCodec : net::NC_PCM16);

    // What a packet really holds, at the codec chosen now. VBAN always sends
    // 16 bit PCM, whatever the codec popup said before it was disabled.
    int (^codecNow)(void) = ^int {
        if (PopupValue(protocol, NP_FASTROUTE) == NP_VBAN) return net::NC_PCM16;
        return PopupValue(codec, net::NC_PCM16);
    };
    FRSlider* packet = [d addSlider:@"Packet length:" min:kNetPacketMsMin max:kNetPacketMsMax
                              value:c->e.netPacketMs page:2
                             format:^NSString*(int v) {
        const int frames = net::FramesPerPacketFor(codecNow(), kDefaultRate, v);
        return NS(PacketText(v, frames, kDefaultRate));
    }];
    FRSlider* kbps = [d addSlider:@"Opus bitrate:" min:kNetOpusKbpsMin max:kNetOpusKbpsMax
                            value:c->e.netOpusKbps page:32 format:Unit(L" kbps")];
    __block void (^sync)(void) = nil;
    NSButton* more = Button(d, @"Opus settings...", ^{
        EditNetOpus(d.window, c->e);
        if (sync) sync();
    });
    AddToRow(kbps, more);
    FRSlider* ttl = [d addSlider:@"Hops a group packet may cross:" min:kNetTtlMin
                             max:kNetTtlMax value:c->e.netTtl page:1 format:Unit(L"")];
    NSTextField* note = [d addNote:@""];
    NSButton* enabled = AddEnabled(d, c->e);

    // Which controls mean anything depends on the other controls, so this is
    // one function rather than scattered enabling: VBAN can only carry PCM, a
    // bitrate is only Opus's business, and the note has to say what the
    // settings actually come to in packets and kilobits.
    sync = ^{
        const bool vban = PopupValue(protocol, NP_FASTROUTE) == NP_VBAN;
        const int m = PopupValue(mode, NM_MULTICAST);
        if (vban)
        {
            // Not merely disabled: shown as what it will actually send, so the
            // dialog never reads back something untrue.
            [codec selectItemWithTag:net::NC_PCM16];
        }
        const int cd = codecNow();
        const bool opus = cd == net::NC_OPUS;

        // The hop limit is a multicast setting. Sending to a named host uses
        // the system's own TTL, so showing the control as live would be
        // promising something it does not do.
        SetAvailable(ttl, m == NM_MULTICAST);
        SetAvailable(codec, !vban);
        SetAvailable(kbps, opus);
        more.enabled = opus;

        SetRowLabel(address, m == NM_UNICAST
                                 ? @"Address to push to, or blank to let receivers ask:"
                                 : @"Group address, or blank for the usual one:");

        [packet refreshReadout];
        const int frames = net::FramesPerPacketFor(cd, kDefaultRate, packet.value);
        const int rateKbps = net::NetCodecKbps(cd, kDefaultRate, kbps.value);
        note.stringValue = NS(NetSendNoteText(rateKbps, frames > 0 ? kDefaultRate / frames : 0,
                                              vban, opus, c->e, m));
    };
    void (^syncCopy)(void) = sync;
    OnAction(protocol, syncCopy);
    OnAction(mode, syncCopy);
    OnAction(codec, syncCopy);
    packet.onChange = syncCopy;
    kbps.onChange = syncCopy;
    syncCopy();

    const bool ok = RunBlockDialog(d, parent, c, ^BOOL {
        int p = 0;
        if (!ReadPort(port, &p))
        {
            Refuse(d, port, L"Type a port from 1 to 65535, or leave it blank for "
                            L"the usual one.");
            return NO;
        }
        Block probe = c->e;
        probe.netProtocol = PopupValue(protocol, NP_FASTROUTE);
        probe.netMode = PopupValue(mode, NM_MULTICAST);
        probe.netCodec = PopupValue(codec, net::NC_PCM16);
        probe.netAddress = FieldText(address);
        probe.netStreamName = FieldText(name);
        probe.netPort = p;
        probe.netPacketMs = packet.value;
        probe.netOpusKbps = kbps.value;
        probe.netTtl = ttl.value;
        probe.enabled = IsOn(enabled);
        if (!CheckNetSettings(d, probe, true, address)) return NO;
        c->e = probe;
        return YES;
    });
    sync = nil;
    return ok;
}

// ---------------------------------------------------------------------------
// Pitch shifter
// ---------------------------------------------------------------------------

static bool EditPitch(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    FRDialog* d = [[FRDialog alloc] initWithTitle:@"Pitch Shifter Block"];
    FRSlider* semis = [d addSlider:@"Semitones, whole notes up or down:"
                               min:kPitchSemitonesMin max:kPitchSemitonesMax
                             value:c->e.pitchSemitones page:12 format:Unit(L" semitones")];
    FRSlider* cents = [d addSlider:@"Cents, the hundredths in between:"
                               min:kPitchCentsMin max:kPitchCentsMax
                             value:c->e.pitchCents page:10 format:Unit(L" cents")];
    NSPopUpButton* quality = AddIndexPopup(d, @"Quality, which is also the delay it adds:",
                                           kPitchQualityCount, PitchQualityName,
                                           c->e.pitchQuality);
    NSTextField* summary = [d addNote:@""];
    [d addNote:@"Moving the pitch without moving the speed means working a window at a "
               @"time, and the block cannot say anything about a sound until it has a "
               @"whole window of it - so the delay is the window, and the quality setting "
               @"is really a choice of how much delay to spend. At no shift at all nothing "
               @"is built and nothing is delayed."];
    NSButton* enabled = AddEnabled(d, c->e);

    void (^sync)(void) = ^{
        summary.stringValue = NS(PitchSummaryText(semis.value, cents.value,
                                                  PopupValue(quality, PQ_BEST)));
    };
    semis.onChange = sync;
    cents.onChange = sync;
    OnAction(quality, sync);
    sync();

    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.pitchSemitones = semis.value;
        c->e.pitchCents = cents.value;
        c->e.pitchQuality = PopupValue(quality, PQ_BEST);
        c->e.enabled = IsOn(enabled);
        return YES;
    });
}

// ---------------------------------------------------------------------------
// Audio interface blocks (the Windows build's ASIO blocks)
//
// One dialog for both directions, because the questions are the same and only
// the word changes: which interface, and which two of its channels.
//
// On Windows the buffer size and the rate were the driver's, changed in its
// own control panel. A Mac keeps them on the device, so they are offered here
// directly, from what the device says it will accept, and set on it the
// moment they are chosen - exactly as the control panel would have. They are
// not part of the block: they belong to the interface, and every application
// using it sees the change. Audio MIDI Setup is still a button away for the
// rest of an interface's settings - its clock source, its formats.
// ---------------------------------------------------------------------------

struct IfaceState
{
    bool input = true;
    std::vector<AudioEndpoint> devices;   // indexed by the popup's tags
    AsioFacts facts;
};

static bool EditInterface(NSWindow* parent, Block& b, const BlockApplyFn& apply)
{
    Ctx c = MakeCtx(b, apply);
    auto st = std::make_shared<IfaceState>();
    st->input = c->e.typeId == BT_INPUT_ASIO;
    const bool input = st->input;
    FRDialog* d = [[FRDialog alloc] initWithTitle:input ? @"Audio Interface Input Block"
                                                        : @"Audio Interface Output Block"];

    NSPopUpButton* device = [d addPopup:@"Audio interface:" items:@[] selected:-1];
    NSButton* again = [d makeButton:@"Look again" action:nil];
    AddToRow(device, again);
    NSPopUpButton* left = [d addPopup:input ? @"Left input channel:" : @"Left output channel:"
                                items:@[] selected:-1];
    NSPopUpButton* right = [d addPopup:input ? @"Right input channel:" : @"Right output channel:"
                                 items:@[] selected:-1];
    NSPopUpButton* bufferSize = [d addPopup:@"Buffer size:" items:@[] selected:-1];
    NSPopUpButton* rate = [d addPopup:@"Sample rate:" items:@[] selected:-1];
    NSButton* midi = [d addButton:@"Audio MIDI Setup..." action:nil];
    NSTextField* note = [d addNote:@""];
    FRSlider* vol = AddVolume(d, @"Volume:", c->e.volumePct);
    NSButton* enabled = AddEnabled(d, c->e);

    std::wstring (^deviceId)(void) = ^std::wstring {
        const int i = PopupValue(device, -1);
        return (i >= 0 && (size_t)i < st->devices.size()) ? st->devices[(size_t)i].id
                                                          : std::wstring();
    };
    std::wstring (^deviceName)(void) = ^std::wstring {
        const int i = PopupValue(device, -1);
        return (i >= 0 && (size_t)i < st->devices.size()) ? st->devices[(size_t)i].name
                                                          : std::wstring();
    };

    // An interface named in a saved session that is not connected now is kept
    // in the list rather than silently dropped, because the block still refers
    // to it and somebody should be able to see what is missing.
    void (^fillDevices)(const std::wstring&, const std::wstring&) =
        ^(const std::wstring& keep, const std::wstring& keepName) {
        st->devices = AsioDrivers(input ? 1 : 0);
        std::vector<std::wstring> titles{ L"(none chosen)" };
        std::vector<int> values{ -1 };
        int select = -1;
        for (size_t i = 0; i < st->devices.size(); ++i)
        {
            titles.push_back(st->devices[i].name);
            values.push_back((int)i);
            if (!keep.empty() && st->devices[i].id == keep) select = (int)i;
        }
        if (select < 0 && !keep.empty())
        {
            AudioEndpoint gone;
            gone.id = keep;
            gone.name = keepName.empty() ? keep : keepName;
            st->devices.push_back(gone);
            titles.push_back(FormatW(L"%s (not connected)", gone.name.c_str()));
            values.push_back((int)st->devices.size() - 1);
            select = (int)st->devices.size() - 1;
        }
        FillPopup(device, titles, values, select);
    };

    void (^fillChannels)(void) = ^{
        const std::vector<std::wstring>& names = input ? st->facts.inNames : st->facts.outNames;
        const int wantL = input ? c->e.asioInLeft : c->e.asioOutLeft;
        const int wantR = input ? c->e.asioInRight : c->e.asioOutRight;
        // With nothing to say how many channels exist, a plain stereo pair is
        // offered, and a wider interface fills the list properly the moment
        // it is picked.
        const int count = names.empty() ? 2 : (int)names.size();
        std::vector<std::wstring> titles;
        std::vector<int> values;
        for (int i = 0; i < count; ++i)
        {
            titles.push_back(AsioChannelText(i, names.empty() ? std::wstring()
                                                              : names[(size_t)i]));
            values.push_back(i);
        }
        FillPopup(left, titles, values, (wantL >= 0 && wantL < count) ? wantL : 0);
        FillPopup(right, titles, values, (wantR >= 0 && wantR < count) ? wantR
                                                                        : std::min(1, count - 1));
    };

    // The sizes worth offering are the powers of two the device accepts, and
    // whatever it is on now if that is not one of them.
    void (^fillClock)(void) = ^{
        const AsioFacts& f = st->facts;
        std::vector<int> sizes;
        if (f.ok)
        {
            for (int n = 16; n <= 8192; n *= 2)
                if ((f.bufferMin <= 0 || n >= f.bufferMin) &&
                    (f.bufferMax <= 0 || n <= f.bufferMax) &&
                    (f.bufferMin > 0 || f.bufferMax > 0))
                    sizes.push_back(n);
            if (f.bufferFrames > 0 &&
                std::find(sizes.begin(), sizes.end(), f.bufferFrames) == sizes.end())
                sizes.push_back(f.bufferFrames);
            std::sort(sizes.begin(), sizes.end());
        }
        std::vector<std::wstring> titles;
        for (int n : sizes) titles.push_back(BufferFramesText(n, f.rate));
        FillPopup(bufferSize, titles, sizes, f.bufferFrames);
        SetAvailable(bufferSize, sizes.size() > 1);

        std::vector<int> rates = f.ok ? f.rates : std::vector<int>();
        if (f.ok && f.rate > 0 && std::find(rates.begin(), rates.end(), f.rate) == rates.end())
            rates.push_back(f.rate);
        std::sort(rates.begin(), rates.end());
        titles.clear();
        for (int r : rates) titles.push_back(FormatW(L"%d Hz", r));
        FillPopup(rate, titles, rates, f.rate);
        SetAvailable(rate, rates.size() > 1);
    };

    // What the device had to say, in a line somebody can read. This is the
    // only place the rate and the buffer are read back, and both matter: the
    // rate because a session clocked elsewhere has to match it, and the buffer
    // because it is the session's latency.
    void (^updateNote)(void) = ^{
        const std::wstring id = deviceId();
        midi.enabled = !id.empty();
        if (id.empty())
        {
            note.stringValue = @"No interface chosen. Unlike a device block there is no "
                               @"system default to fall back on, so this block will not "
                               @"start until one is picked.";
            return;
        }
        const AsioFacts& f = st->facts;
        if (!f.ok)
        {
            note.stringValue = f.why.empty()
                ? [NSString stringWithFormat:@"%@ could not be asked about its channels.",
                                             NS(deviceName())]
                : NS(f.why);
            return;
        }
        const size_t have = input ? f.inNames.size() : f.outNames.size();
        if (have == 0)
        {
            note.stringValue = NS(FormatW(
                L"%s has no %s, so there is nothing for this block to use. It has "
                L"%d inputs and %d outputs.", deviceName().c_str(),
                input ? L"inputs" : L"outputs",
                (int)f.inNames.size(), (int)f.outNames.size()));
            return;
        }
        note.stringValue = NS(AsioReadbackText(f.rate, f.bufferFrames,
                                               (int)f.inNames.size(),
                                               (int)f.outNames.size()) +
            L". The buffer size and the sample rate belong to the interface rather "
            L"than to this block, so changing them here changes them for everything "
            L"using it. A session takes its rate from this interface when an "
            L"interface output is its first output block; otherwise the interface "
            L"has to be set to the rate the session is already using.");
    };

    void (^query)(void) = ^{
        st->facts = AsioFacts();
        const std::wstring id = deviceId();
        if (!id.empty()) AsioQueryDriver(id, &st->facts);
    };

    OnAction(device, ^{
        query();
        // A different interface has different channels, so the choices start
        // again rather than keeping numbers that meant something on the last.
        if (input) { c->e.asioInLeft = 0; c->e.asioInRight = 1; }
        else       { c->e.asioOutLeft = 0; c->e.asioOutRight = 1; }
        fillChannels();
        fillClock();
        updateNote();
    });
    OnAction(again, ^{
        fillDevices(deviceId(), deviceName());
        query();
        fillChannels();
        fillClock();
        updateNote();
        [d.window makeFirstResponder:device];
    });

    // Set on the device as soon as it is chosen, as the control panel did, and
    // then asked again: what the device settled on is what is shown, which is
    // not always what was asked for.
    void (^setClock)(bool) = ^(bool isRate) {
        const std::wstring id = deviceId();
        if (id.empty()) return;
        std::wstring err;
        const bool ok = isRate
            ? AsioSetRate(id, PopupValue(rate, st->facts.rate), &err)
            : AsioSetBufferFrames(id, PopupValue(bufferSize, st->facts.bufferFrames), &err);
        if (!ok)
            ShowAlert(d.window, NS(err.empty() ? std::wstring(L"The interface refused the change.")
                                               : err), YES);
        query();
        fillClock();
        updateNote();
    };
    OnAction(bufferSize, ^{ setClock(false); });
    OnAction(rate, ^{ setClock(true); });

    OnAction(midi, ^{
        const std::wstring id = deviceId();
        if (!id.empty()) AsioShowControlPanel(id);
    });

    fillDevices(c->e.deviceId, c->e.deviceName);
    // The interface named in the block is asked about straight away, because
    // it is already this block's interface.
    query();
    fillChannels();
    fillClock();
    updateNote();

    return RunBlockDialog(d, parent, c, ^BOOL {
        c->e.deviceId = deviceId();
        c->e.deviceName = deviceName();
        const int l = PopupValue(left, 0);
        const int r = PopupValue(right, 1);
        if (input) { c->e.asioInLeft = l;  c->e.asioInRight = r; }
        else       { c->e.asioOutLeft = l; c->e.asioOutRight = r; }
        c->e.enabled = IsOn(enabled);
        c->e.volumePct = vol.value;
        return YES;
    });
}

// ---------------------------------------------------------------------------
// The way in
// ---------------------------------------------------------------------------

bool EditBlockParams(NSWindow* parent, Block& b, BlockApplyFn apply)
{
    const std::wstring& t = b.typeId;
    if (t == BT_INPUT_APP)                              return EditApplication(parent, b, apply);
    if (t == BT_INPUT_STREAM)                           return EditStream(parent, b, apply);
    if (t == BT_INPUT_SYSTEM)                           return EditSystem(parent, b, apply);
    if (t == BT_INPUT_ASIO || t == BT_OUT_ASIO)         return EditInterface(parent, b, apply);
    if (t == BT_INPUT_DEVICE || t == BT_OUTPUT_DEVICE)  return EditDevice(parent, b, apply);
    if (t == BT_EFFECT_GAIN)                            return EditGain(parent, b, apply);
    if (t == BT_FX_SPEEX || t == BT_FX_RNNOISE)         return EditDenoise(parent, b, apply);
    if (t == BT_FX_TONE)                                return EditTone(parent, b, apply);
    if (t == BT_FX_PARA)                                return EditParametric(parent, b, apply);
    if (t == BT_FX_EQ10)                                return EditEq10(parent, b, apply);
    if (t == BT_FX_CHANNELS)                            return EditChannels(parent, b, apply);
    if (t == BT_FX_COMP)                                return EditCompressor(parent, b, apply);
    if (t == BT_FX_GATE)                                return EditGate(parent, b, apply);
    if (t == BT_FX_LIMIT)                               return EditLimiter(parent, b, apply);
    if (t == BT_FX_PITCH)                               return EditPitch(parent, b, apply);
    if (t == BT_INPUT_NET)                              return EditNetReceive(parent, b, apply);
    if (t == BT_OUT_NET)                                return EditNetSend(parent, b, apply);
    if (t == BT_FX_NORM)                                return EditNormaliser(parent, b, apply);
    if (t == BT_FX_BUFFER)                              return EditBuffer(parent, b, apply);
    if (t == BT_FX_CLIPMON)                             return EditClipMonitor(parent, b, apply);
    if (t == BT_FX_PLUGIN)                              return EditPluginBlock(parent, b, apply);
    if (t == BT_OUT_RECORDER)                           return EditRecorder(parent, b, apply);
    ShowAlert(parent, @"This block has no parameters.", NO);
    return false;
}
