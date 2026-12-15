// ---------------------------------------------------------------------------
// Every block's parameters window
//
// The Windows build's ui_dialogs.cpp, from the slider helpers through
// EditBlockParams, rebuilt on the toolkit in controls.h. Each window asks the
// same questions in the same order with the same words as its Windows
// counterpart in fastroute.rc, and every slider says what it is set to in the
// words the Windows readout used - the readout text is the slider's
// accessibilityValue, set in the same call, so the two cannot disagree.
//
// What is not the Windows build's is how a change takes effect. A Mac window
// that edits something does not have OK, Apply and Cancel: it is live. Every
// change is written into the session, saved, and pushed into the running
// session as it is made, so it is heard while the slider is still under the
// finger; Command-Z takes it back; Escape or Command-W closes the window; and
// the session window stays usable beside it. Audio Hijack's inspectors work
// this way, and so does everything else on the Mac that edits in place.
//
// The words themselves are in block_text.h, where the harness can check them.
// ---------------------------------------------------------------------------
#import "controls.h"
#include "app.h"
#include "audio/net.h"
#include "audio/netcodec.h"
#include "ui/block_live.h"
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

// A control of the dialog's own whose action this file takes over. Taking it
// over means the dialog no longer hears of the change by itself, so it is told
// after `block` has run - which is also the order that matters: the readouts
// and the rows that depend on this control are brought up to date first, and
// the change is read from them afterwards.
static void OnChange(FRDialog* d, NSControl* c, void (^block)(void))
{
    __weak FRDialog* wd = d;
    OnAction(c, ^{
        if (block) block();
        [wd noteChange];
    });
}

// Radio buttons are a group because they share a superview and an action, so
// a set of them gets one target between them rather than one each.
static void OnRadios(FRDialog* d, NSArray<NSButton*>* radios, void (^block)(void))
{
    __weak FRDialog* wd = d;
    FRBlockDialogAction* t = [FRBlockDialogAction new];
    t.block = ^{
        if (block) block();
        [wd noteChange];
    };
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

// The volume and the enabled flag are on almost every block, and are the two
// things that can be changed from outside the window - Option-Up in the list,
// Space, a hotkey - so the window keeps hold of them to show such a change in
// place.
static FRSlider* AddVolume(FRBlockWindow* w, NSString* label, int value)
{
    FRSlider* s = [w.dialog addSlider:label min:0 max:150 value:value page:10
                               format:Unit(L"%")];
    w.volumeSlider = s;
    return s;
}

static NSButton* AddEnabled(FRBlockWindow* w, const Block& b)
{
    NSButton* box = [w.dialog addCheckbox:@"Block enabled" checked:b.enabled];
    w.enabledBox = box;
    return box;
}

static std::wstring FieldText(NSTextField* f) { return Trim(WS(f.stringValue)); }

// One more sentence for the window's note line.
static void Say(std::wstring& why, const std::wstring& more)
{
    if (more.empty()) return;
    if (!why.empty()) why += L" ";
    why += more;
}

// A control's watch on the device list (RefreshOnDeviceChange): what to run,
// and the audio side's token for it, so that letting go of the one also stops
// the other at once rather than on the next device change.
@interface FRDeviceWatch : NSObject
@property (nonatomic, copy) void (^block)(void);
@property (nonatomic) int token;
@end
@implementation FRDeviceWatch
@end

static char kDeviceWatchKey;

// Breaks the reference cycles a build's blocks make with its controls - a
// slider whose format reads another slider, a list whose callbacks fill it, a
// device list's refresh that fills its own popup - once its rows are finished
// with: before a rebuild, and as the window closes.
static void ReleaseBlocks(NSView* v)
{
    if (FRDeviceWatch* w = objc_getAssociatedObject(v, &kDeviceWatchKey))
    {
        UnwatchDevices(w.token);
        w.block = nil;
        objc_setAssociatedObject(v, &kDeviceWatchKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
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
// Where the focus is, by position
//
// An undo, or a change made from outside, rebuilds the window's rows from the
// block - which controls make sense can change with it. The control that had
// the focus is gone with the old rows, and leaving VoiceOver to land at the top
// of the window would lose the reader's place. So the focus is remembered as a
// position among the controls that can take it, and put back at the same
// position in the new rows: the same control, in every case where the rows
// came back the same shape.
// ---------------------------------------------------------------------------

static void Focusables(NSView* v, NSMutableArray<NSView*>* out)
{
    if (v.hidden) return;
    if (v != v.window.contentView && v.acceptsFirstResponder) [out addObject:v];
    // A text field's insides are its field editor while it is being edited,
    // and a list's are its cells: neither is a stop of its own.
    if ([v isKindOfClass:[NSTextField class]] || [v isKindOfClass:[NSTableView class]])
        return;
    for (NSView* sub in v.subviews) Focusables(sub, out);
}

static NSView* FocusedView(NSWindow* win)
{
    NSResponder* r = win.firstResponder;
    // While a field is being typed in, the first responder is the window's
    // shared field editor; the field is what it is editing.
    if ([r isKindOfClass:[NSTextView class]] && ((NSTextView*)r).isFieldEditor)
    {
        id del = ((NSTextView*)r).delegate;
        if ([del isKindOfClass:[NSView class]]) return (NSView*)del;
    }
    return [r isKindOfClass:[NSView class]] ? (NSView*)r : nil;
}

static NSInteger FocusPosition(NSWindow* win)
{
    NSView* f = FocusedView(win);
    if (!f) return -1;
    NSMutableArray<NSView*>* all = [NSMutableArray array];
    Focusables(win.contentView, all);
    const NSUInteger at = [all indexOfObjectIdenticalTo:f];
    if (at != NSNotFound) return (NSInteger)at;
    for (NSUInteger i = 0; i < all.count; ++i)
        if ([f isDescendantOf:all[i]]) return (NSInteger)i;
    return -1;
}

static void FocusAt(NSWindow* win, NSInteger at)
{
    if (at < 0) return;
    NSMutableArray<NSView*>* all = [NSMutableArray array];
    Focusables(win.contentView, all);
    if (all.count == 0) return;
    [win makeFirstResponder:all[std::min((NSUInteger)at, all.count - 1)]];
}

// ---------------------------------------------------------------------------
// The live window
//
// One per block, found by session id and block uid, never by position or
// pointer: the list can be reordered, cut from, pasted into and undone while
// the window is open, and a hotkey or the scheduler can change the block
// underneath it. Every time the window reads or writes, it looks its block up
// again, and when the block is no longer there it closes.
//
// Every change takes one path. The builder's read function copies every
// field into a copy of the block as the document has it now - there is still
// exactly one place per block type that reads its fields - and that copy is
// written back by uid, saved, pushed into the running session, and the
// session window redrawn. An undo action holding the block as it was is
// registered on the window's own undo manager, which is where Command-Z in
// this window goes; undoing writes the old block back by the same path and
// rebuilds the rows from it.
//
// Nothing here puts up a message box. A field that cannot be used, a host
// that does not resolve, a running session that would not take the change -
// all of it is said in a note line at the bottom of the window, announced to
// VoiceOver, and logged, because a box on every keystroke would make the
// window unusable at exactly the moment it is being used.
// ---------------------------------------------------------------------------

typedef FRReadFields (*FRBuildFn)(FRBlockWindow* w, const Block& b);
static FRBuildFn BuilderFor(const std::wstring& typeId);

// The windows that are open, keyed by session and block. This is what keeps a
// window's controller alive; the dialog keeps itself alive while on screen.
static NSMutableDictionary<NSString*, FRBlockWindow*>* OpenWindows()
{
    static NSMutableDictionary<NSString*, FRBlockWindow*>* map = [NSMutableDictionary dictionary];
    return map;
}

static NSString* WindowKey(int sessionId, unsigned int uid)
{
    return [NSString stringWithFormat:@"%d:%u", sessionId, uid];
}

// What one block is called: its own name when it has been given one, and its
// type when it has not.
static std::wstring NameOf(const Block& b)
{
    return b.label.empty() ? b.TypeName() : b.label;
}

// Pushes the document into a running session and says, in words, what went
// wrong if it did not take. ApplyLiveEditQuiet rather than ApplyLiveEdit
// because the latter puts a box up; the quiet one logs instead, so what it
// logged is read back from the log to put in the window.
static std::wstring PushToSession(int sessionId)
{
    if (!SessionRunning(sessionId)) return L"";

    const std::vector<LogEntry> before = ErrorLogEntries();
    ApplyLiveEditQuiet(sessionId);
    const std::vector<LogEntry> after = ErrorLogEntries();

    // The log is bounded, so a new entry does not always make it longer; the
    // last one changing says so too.
    const bool logged = !after.empty() &&
        (after.size() != before.size() ||
         after.back().text != before.back().text ||
         after.back().when != before.back().when);

    std::wstring out;
    if (logged)
        out = L"The running session could not take this change. " + after.back().text;
    if (!SessionRunning(sessionId))
        Say(out, L"The session has stopped; Command-R in its window runs it again.");
    return out;
}

@implementation FRBlockWindow
{
    FRDialog* _dialog;
    int _sessionId;
    unsigned int _uid;
    FRBuildFn _build;
    FRReadFields _read;
    // The block as this window last wrote it or was built from. A document
    // that no longer matches it has been changed by something else.
    Block _known;
    NSTextField* _note;             // what could not be used, or went wrong
    std::wstring _noteText;
    std::wstring _lastLogged;       // so one problem is logged once, not per change
    NSMutableArray* _teardown;      // this build's
    NSMutableArray* _closers;       // the window's
    BOOL _closing;
    BOOL _quiet;                    // reading is not to happen: see rebuildFrom
}

- (instancetype)initWithSession:(int)sessionId uid:(unsigned int)uid build:(FRBuildFn)build
{
    if (!(self = [super init])) return nil;
    _sessionId = sessionId;
    _uid = uid;
    _build = build;
    _dialog = [[FRDialog alloc] initWithTitle:@""];
    _teardown = [NSMutableArray array];
    _closers = [NSMutableArray array];
    return self;
}

- (FRDialog*)dialog { return _dialog; }
- (int)sessionId { return _sessionId; }
- (unsigned int)uid { return _uid; }

- (Block*)find
{
    Session* s = g_store.ById(_sessionId);
    return s ? FindBlockByUid(*s, _uid) : nullptr;
}

- (bool)current:(Block*)out
{
    Block* b = [self find];
    if (b && out) *out = *b;
    return b != nullptr;
}

- (void)onTeardown:(void (^)(void))block { if (block) [_teardown addObject:[block copy]]; }
- (void)onClose:(void (^)(void))block    { if (block) [_closers addObject:[block copy]]; }

- (void)retitle
{
    Session* s = g_store.ById(_sessionId);
    Block* b = [self find];
    if (!s || !b) return;
    _dialog.window.title = NS(BlockWindowTitle(NameOf(*b), s->name));
}

// Sized to what the rows need, keeping the top left where it is: the window
// is not to wander about the screen because a note appeared in it.
- (void)fit
{
    NSWindow* win = _dialog.window;
    const NSPoint topLeft = NSMakePoint(NSMinX(win.frame), NSMaxY(win.frame));
    [win layoutIfNeeded];
    const NSSize fit = win.contentView.fittingSize;
    [win setContentSize:NSMakeSize(std::max(fit.width, (CGFloat)500), fit.height)];
    if (win.visible) [win setFrameTopLeftPoint:topLeft];
}

- (void)endBuild
{
    for (void (^t)(void) in _teardown) t();
    [_teardown removeAllObjects];
    ReleaseBlocks(_dialog.window.contentView);
}

// The rows, from scratch, for `b`; and the note line under them, which keeps
// saying whatever it was saying.
- (void)buildFrom:(const Block&)b
{
    [self endBuild];
    [_dialog removeAllRows];
    self.enabledBox = nil;
    self.volumeSlider = nil;
    _read = _build(self, b);
    _note = [_dialog addNote:NS(_noteText)];
    _note.hidden = _noteText.empty();
    _known = b;
}

- (void)rebuildFrom:(const Block&)b
{
    const NSInteger at = FocusPosition(_dialog.window);
    [self buildFrom:b];
    [self fit];
    FocusAt(_dialog.window, at);
    // Building sets controls, and a slider reports being set from code just
    // as it reports being moved. Read, that would be a "change" back to what
    // the block already is - or, for a plugin whose values round on the way
    // in, not quite - and registering it after an undo would throw the redo
    // away. So whatever building left pending is let go unread.
    _quiet = YES;
    [_dialog flushChange];
    _quiet = NO;
}

- (void)openNear:(NSWindow*)near
{
    Block b;
    if (![self current:&b]) return;
    [self buildFrom:b];
    [self retitle];
    // Only now: building sets controls, and that is not a change.
    __weak FRBlockWindow* ws = self;
    _dialog.onChange = ^{ [ws changed]; };
    _dialog.onClose = ^{ [ws closed]; };
    [_dialog showLive:near];
}

// The note line. Hidden when there is nothing to say, so that it is not a
// silent stop for VoiceOver; announced when it says something new, because
// the focus is on the control that was changed rather than on the note.
- (void)showNote:(const std::wstring&)text
{
    if (text == _noteText) return;
    _noteText = text;
    _note.stringValue = NS(text);
    _note.hidden = text.empty();
    [self fit];
    if (!text.empty() && !_closing) Announce(NS(text));
}

- (void)logProblem:(const std::wstring& )why
{
    if (why.empty() || why == _lastLogged) return;
    _lastLogged = why;
    Session* s = g_store.ById(_sessionId);
    Block* b = [self find];
    const std::wstring where = (s && b) ? BlockWindowTitle(NameOf(*b), s->name) : std::wstring();
    LogError(where.empty() ? why : where + L": " + why);
}

- (void)tell:(const std::wstring&)text
{
    [self logProblem:text];
    [self showNote:text];
}

// Saving and pushing into the running session. What went wrong, in words.
- (std::wstring)persist
{
    std::wstring out;
    // nil: a failed save is logged rather than boxed, and said in the note.
    if (!SaveStore(nil))
        out = L"This change could not be saved. Help > Error Log says why.";
    Say(out, PushToSession(_sessionId));
    return out;
}

// The control that was changed, which is where the focus is, names the undo.
- (NSString*)changeName
{
    NSView* v = FocusedView(_dialog.window);
    NSString* label = v.accessibilityLabel;
    if (!label.length && [v isKindOfClass:[NSButton class]]) label = ((NSButton*)v).title;
    return NS(UndoNameFor(WS(label ? label : @"")));
}

// Typing in a field registers its own undo actions on this same undo manager,
// against the field editor. Once the field's value is a change in the block,
// they are actions on text that is no longer being edited, and undoing past
// the change into them would edit whatever field the shared field editor is
// in now. The change's own undo puts the field back.
- (void)dropTypingUndo
{
    NSText* fe = [_dialog.window fieldEditor:NO forObject:nil];
    if (!fe) return;
    [_dialog.undoManager removeAllActionsWithTarget:fe];
    if ([fe isKindOfClass:[NSTextView class]])
        [_dialog.undoManager removeAllActionsWithTarget:((NSTextView*)fe).textStorage];
}

- (void)closeSoon
{
    if (_closing) return;
    _closing = YES;
    // Not now: this is reached from inside the dialog's own callbacks, and
    // closing a window from inside its own change or close is re-entrant.
    FRDialog* d = _dialog;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (d.window.visible) [d closeLive];
        else                  [d.window close];
    });
}

// `nb` into the document as a change, if it is one.
- (void)write:(Block)nb why:(std::wstring)why named:(NSString*)name
{
    Block* pb = [self find];
    if (!pb) { [self closeSoon]; return; }
    nb.uid = _uid;

    [self logProblem:why];
    if (!SameBlockSettings(*pb, nb))
    {
        const Block before = *pb;
        *pb = nb;
        _known = nb;
        Say(why, [self persist]);

        NSUndoManager* um = _dialog.undoManager;
        [self dropTypingUndo];
        [um registerUndoWithTarget:self handler:^(FRBlockWindow* me) {
            [me restore:before named:name];
        }];
        [um setActionName:name];

        RefreshSessionWindow(_sessionId);
        RefreshMainList();
    }
    [self showNote:why];
}

// onChange: the dialog has controls that were changed.
- (void)changed
{
    if (_quiet) return;
    Block* pb = [self find];
    if (!pb) { [self closeSoon]; return; }
    Block e = *pb;
    std::wstring why;
    if (_read) _read(e, why);
    [self write:e why:why named:[self changeName]];
}

- (void)commit:(const Block&)b named:(NSString*)what
{
    [self write:b why:L"" named:what];
}

// Undo, and redo: the block as it was is written back the same way, and the
// rows are rebuilt from it. The whole block, as it was before that change,
// which is what the menu item promises.
- (void)restore:(Block)old named:(NSString*)name
{
    Block* pb = [self find];
    if (!pb) { [self closeSoon]; return; }
    const Block now = *pb;
    old.uid = _uid;
    *pb = old;
    // Before the refresh below, which would otherwise see a block it did not
    // write and rebuild the window a second time.
    _known = old;
    const std::wstring trouble = [self persist];

    // Registered while undoing, this is the redo; while redoing, the undo.
    NSUndoManager* um = _dialog.undoManager;
    [um registerUndoWithTarget:self handler:^(FRBlockWindow* me) {
        [me restore:now named:name];
    }];
    [um setActionName:name];

    RefreshSessionWindow(_sessionId);
    RefreshMainList();
    [self rebuildFrom:old];
    [self retitle];
    [self showNote:trouble];
}

// The document changed without this window: see SyncBlockParams.
- (void)sync
{
    if (_closing) return;
    Block* pb = [self find];
    if (!pb) { [self closeSoon]; return; }
    [self retitle];
    if (SameBlockSettings(*pb, _known)) return;

    // Only the things the list and the hotkeys change: shown in place, so a
    // block switched off by its hotkey does not throw the reader to the top
    // of a rebuilt window - and so the next change made here reads the new
    // state rather than writing the old one back over it.
    Block probe = _known;
    probe.enabled = pb->enabled;
    probe.volumePct = pb->volumePct;
    probe.label = pb->label;
    probe.hotkey = pb->hotkey;
    if (SameBlockSettings(probe, *pb))
    {
        _known = *pb;
        if (self.enabledBox) SetOn(self.enabledBox, pb->enabled);
        if (self.volumeSlider && self.volumeSlider.value != pb->volumePct)
            self.volumeSlider.value = pb->volumePct;
        // A change made here a moment ago and not yet read is read now, with
        // the controls already showing the new state, so it goes in on top of
        // it rather than putting the old one back.
        [_dialog flushChange];
        return;
    }
    [self rebuildFrom:*pb];
}

// onClose: after any pending change has been read.
- (void)closed
{
    _closing = YES;
    [self endBuild];
    for (void (^c)(void) in _closers) c();
    [_closers removeAllObjects];
    _read = nil;
    // Out of the map at once, so that asking for this block again opens a new
    // window rather than finding this one; kept alive to the end of the turn,
    // since this is called from inside the window's own close.
    FRBlockWindow* keep = self;
    [OpenWindows() removeObjectForKey:WindowKey(_sessionId, _uid)];
    dispatch_async(dispatch_get_main_queue(), ^{ (void)keep; });
}

- (void)close
{
    _closing = YES;
    if (_dialog.window.visible) [_dialog closeLive];
    else                        [_dialog.window close];
}

@end

// ---------------------------------------------------------------------------
// Application input block
// ---------------------------------------------------------------------------

static FRReadFields BuildApplication(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    __weak FRDialog* wd = d;

    const int startMode = b.appSource == AS_FOLLOW     ? 2
                        : b.appSource == AS_FOREGROUND ? 1 : 0;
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
        if (!PromptForName(wd.window, @"Add Application",
                           @"Application name, such as Google Chrome:", name))
            return;
        std::vector<std::wstring> keep = readList();
        bool dup = false;
        for (const std::wstring& e : keep) if (IEquals(e, name)) dup = true;
        if (!dup) keep.push_back(name);
        fill(keep);
        updateNote();
        [wd.window makeFirstResponder:list.table];
        [wd noteChange];
    });
    refreshBtn = Button(d, @"Refresh", ^{
        // The ticks are what is kept, not the highlighted row: refreshing must
        // not quietly drop a choice because its program stopped.
        fill(readList());
        updateNote();
        [wd.window makeFirstResponder:list.table];
    });
    all = [NSButton checkboxWithTitle:@"Show every running program" target:nil action:nil];
    [d addRow:@[ addBtn, refreshBtn, all ]];

    note = [d addNote:@""];
    wait = [d addCheckbox:@"Wait for them to start rather than refusing to run"
                  checked:b.appWaitForStart];
    NSButton* enabled = AddEnabled(w, b);
    FRSlider* vol = AddVolume(w, @"Volume:", b.volumePct);

    // Focus stays on the checkbox that was just toggled. The list is next
    // along, and being moved there instead would make it hard to tell what
    // the checkbox had done. Showing more programs is not a change to the
    // block, so the window is not told of it.
    OnAction(all, ^{ fill(readList()); updateNote(); });
    // Only the note changes on screen: what to wait for is the list, and the
    // list is the same either way.
    OnChange(d, wait, ^{ updateNote(); });
    OnRadios(d, modes, ^{ modeState(); updateNote(); });
    list.onToggle = ^(NSInteger row, BOOL on) {
        (void)row; (void)on;
        updateNote();
        [wd noteChange];
    };

    fill(AppTargets(b));
    modeState();
    updateNote();

    return ^(Block& e, std::wstring& why) {
        const int mode = modeOf();
        const std::vector<std::wstring> picked = readList();

        // Kept whichever mode is chosen, so switching back to the list finds
        // what was picked before. processName stays as the first of them: it
        // is what a FastRoute without this feature would read. Only a block
        // that goes by name needs any; with none ticked in that mode the block
        // is left saying so, as unconfigured, which is what stops it running
        // rather than quietly capturing a program nobody can see ticked.
        if (!picked.empty())
        {
            e.appNames = picked;
            e.processName = picked[0];
            e.processId = 0;
        }
        else if (mode == AS_NAMED)
        {
            e.appNames.clear();
            e.processName.clear();
            e.processId = 0;
            Say(why, NoAppTickedText());
        }
        e.appSource = mode;
        e.appWaitForStart = IsOn(wait);
        e.enabled = IsOn(enabled);
        e.volumePct = vol.value;
    };
}

// ---------------------------------------------------------------------------
// Input / output device block
// ---------------------------------------------------------------------------

// Runs `refresh` on the main thread whenever devices come or go or a default
// changes, until ReleaseBlocks lets go of `owner`'s rows (a rebuild, or the
// window closing), which also stops the watch. The audio side calls from a
// queue of its own; PostToMain rather than the main queue, so a refresh is
// not held up while a sheet or a menu is up. The audio side holds the watch
// only weakly and never touches `owner`; `refresh` should hold its controls
// weakly where it can.
static void RefreshOnDeviceChange(NSView* owner, void (^refresh)(void))
{
    FRDeviceWatch* holder = [FRDeviceWatch new];
    holder.block = refresh;
    objc_setAssociatedObject(owner, &kDeviceWatchKey, holder, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak FRDeviceWatch* wh = holder;
    holder.token = WatchDevices([wh] {
        PostToMain([wh] {
            FRDeviceWatch* h = wh;
            if (h && h.block) h.block();
        });
    });
}

// "System default" first, then every device, the current default marked. The
// rows' tags index `endpoints`; -1 is the default.
//
// A device the block names that is not connected stays in the list, chosen,
// as "<name> (not connected)": the block still means it, a running session is
// waiting for it, and dropping it would quietly turn the block into one on the
// system default the moment anything else in the window was touched.
//
// The control is only touched when something in it has changed, so a refresh
// that finds the same devices does not make VoiceOver read the popup again.
static void FillDevicePopup(NSPopUpButton* p, std::vector<AudioEndpoint>& endpoints,
                            bool render, const std::wstring& keepId,
                            const std::wstring& keepName)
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
    if (select < 0 && !keepId.empty())
    {
        AudioEndpoint gone;
        gone.id = keepId;
        gone.name = keepName.empty() ? keepId : keepName;
        endpoints.push_back(gone);
        titles.push_back(FormatW(L"%s (not connected)", gone.name.c_str()));
        values.push_back((int)endpoints.size() - 1);
        select = (int)endpoints.size() - 1;
    }

    bool same = p.numberOfItems == (NSInteger)titles.size() && PopupValue(p, -2) == select;
    for (size_t i = 0; same && i < titles.size(); ++i)
        same = [[p itemAtIndex:(NSInteger)i].title isEqualToString:NS(titles[i])];
    if (!same) FillPopup(p, titles, values, select);
}

// The device a popup is on now, as an id; empty for the system default.
static std::wstring DevicePopupId(NSPopUpButton* p, const std::vector<AudioEndpoint>& endpoints)
{
    const int at = PopupValue(p, -1);
    return (at >= 0 && (size_t)at < endpoints.size()) ? endpoints[(size_t)at].id
                                                      : std::wstring();
}

static std::wstring DevicePopupName(NSPopUpButton* p,
                                    const std::vector<AudioEndpoint>& endpoints)
{
    const int at = PopupValue(p, -1);
    return (at >= 0 && (size_t)at < endpoints.size()) ? endpoints[(size_t)at].name
                                                      : std::wstring();
}

// Keeps a device popup's list as the devices are now, whatever is chosen
// staying chosen - including a chosen device that has just been unplugged,
// which becomes "(not connected)" rather than vanishing.
static void KeepDevicePopupCurrent(NSPopUpButton* p,
                                   std::shared_ptr<std::vector<AudioEndpoint>> endpoints,
                                   bool render)
{
    __weak NSPopUpButton* wp = p;
    RefreshOnDeviceChange(p, ^{
        NSPopUpButton* pop = wp;
        if (!pop) return;
        FillDevicePopup(pop, *endpoints, render, DevicePopupId(pop, *endpoints),
                        DevicePopupName(pop, *endpoints));
    });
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

static FRReadFields BuildDevice(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    __weak FRDialog* wd = d;
    const bool render = b.typeId == BT_OUTPUT_DEVICE;
    auto endpoints = std::make_shared<std::vector<AudioEndpoint>>();

    NSPopUpButton* dev = [d addPopup:render ? @"Output device:" : @"Input device:"
                               items:@[] selected:-1];
    FillDevicePopup(dev, *endpoints, render, b.deviceId, b.deviceName);
    // The list follows the devices by itself; Refresh stays for whoever
    // wants to be sure.
    KeepDevicePopupCurrent(dev, endpoints, render);
    NSButton* refresh = Button(d, @"Refresh", ^{
        // Whatever is chosen now stays chosen: the list is refreshed to pick
        // up a device plugged in since, not to start again.
        FillDevicePopup(dev, *endpoints, render, DevicePopupId(dev, *endpoints),
                        DevicePopupName(dev, *endpoints));
        [wd.window makeFirstResponder:dev];
    });
    AddToRow(dev, refresh);

    NSButton* enabled = AddEnabled(w, b);
    FRSlider* vol = AddVolume(w, @"Volume:", b.volumePct);

    return ^(Block& e, std::wstring& why) {
        (void)why;
        ReadDevicePopup(dev, *endpoints, e);
        e.enabled = IsOn(enabled);
        e.volumePct = vol.value;
    };
}

// ---------------------------------------------------------------------------
// Stream URL block
// ---------------------------------------------------------------------------

static FRReadFields BuildStream(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;

    NSTextField* url = [d addTextField:@"Stream address:" value:NS(b.url)];
    // Which decoder takes which format is worth saying, because the two
    // halves are different code and fail differently.
    [d addNote:@"Ogg Vorbis and Opus are decoded by FastRoute; MP3, AAC, FLAC and "
               @"the rest by macOS. An http or https address."];

    FRSlider* buffer = [d addSlider:@"Buffer:" min:200 max:10000 value:b.bufferMs
                               page:500 format:Unit(L" ms")];
    [d addNote:@"A bigger buffer rides out a worse connection, and is that much more delay."];

    NSButton* reconnect = [d addCheckbox:@"Reconnect automatically if the stream drops"
                                 checked:b.reconnect];
    NSTextField* retry = [d addNumberField:@"Wait this long before trying again, in seconds:"
                                       min:1 max:3600 value:b.retrySeconds];
    FRSlider* vol = AddVolume(w, @"Volume:", b.volumePct);
    NSButton* enabled = AddEnabled(w, b);

    void (^sync)(void) = ^{ SetAvailable(retry, IsOn(reconnect)); };
    OnChange(d, reconnect, sync);
    sync();

    return ^(Block& e, std::wstring& why) {
        // An address that cannot be opened is not applied: the block keeps the
        // one it had, and the note says why the field and the block differ.
        const std::wstring want = FieldText(url);
        if (want.empty())
            Say(why, L"Type the address of the stream, starting with http:// or "
                     L"https://. Until then the address has not been changed.");
        else if (wcsncasecmp(want.c_str(), L"http://", 7) != 0 &&
                 wcsncasecmp(want.c_str(), L"https://", 8) != 0)
            Say(why, L"FastRoute opens http:// and https:// addresses, so this one "
                     L"has not been applied. For a file already on this Mac, use a "
                     L"player application and capture it with an Application block.");
        else
            e.url = want;

        const std::wstring retryText = FieldText(retry);
        const int r = retry.intValue;
        const bool got = !retryText.empty() && r >= 1 && r <= 3600;
        if (got) e.retrySeconds = r;
        else if (IsOn(reconnect))
            Say(why, L"Type how long to wait before trying again, from 1 to 3600 "
                     L"seconds. Until then the wait has not been changed.");

        e.bufferMs = buffer.value;
        e.reconnect = IsOn(reconnect);
        e.enabled = IsOn(enabled);
        e.volumePct = vol.value;
    };
}

// ---------------------------------------------------------------------------
// System audio block
//
// The exclusions are a real list with checkboxes rather than a text box of
// names: Space toggles a row, the checked state is part of what VoiceOver
// reads out, and the applications currently making sound are already in the
// list to be picked from.
// ---------------------------------------------------------------------------

static FRReadFields BuildSystem(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    __weak FRDialog* wd = d;
    auto endpoints = std::make_shared<std::vector<AudioEndpoint>>();
    auto names = std::make_shared<std::vector<std::wstring>>();   // one per row

    NSPopUpButton* dev = [d addPopup:@"Capture what is playing on this device:"
                               items:@[] selected:-1];
    FillDevicePopup(dev, *endpoints, true, b.deviceId, b.deviceName);
    KeepDevicePopupCurrent(dev, endpoints, true);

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
        for (const AudioProcess& p : EnumAudioProcessesOn(DevicePopupId(dev, *endpoints)))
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
        FillDevicePopup(dev, *endpoints, true, DevicePopupId(dev, *endpoints),
                        DevicePopupName(dev, *endpoints));
        fill(keep);
        [wd.window makeFirstResponder:list.table];
    });
    AddToRow(dev, refresh);
    // A different device has different applications playing to it.
    OnChange(d, dev, ^{ fill(readList()); });
    list.onToggle = ^(NSInteger row, BOOL on) { (void)row; (void)on; [wd noteChange]; };

    NSButton* add = RowButton(d, @"Add Application...", ^{
        std::wstring name;
        if (!PromptForName(wd.window, @"Exclude Application",
                           @"Application name, such as Google Chrome:", name))
            return;
        std::vector<std::wstring> keep = readList();
        bool dup = false;
        for (const std::wstring& e : keep) if (IEquals(e, name)) dup = true;
        if (!dup) keep.push_back(name);
        fill(keep);
        [wd.window makeFirstResponder:list.table];
        [wd noteChange];
    });

    // Excluding anything at all needs process taps. A build that runs at all
    // has them, but the question is kept in one place, and if it is ever no
    // the window says so before the block is tried rather than after.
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

    FRSlider* vol = AddVolume(w, @"Volume:", b.volumePct);
    NSButton* enabled = AddEnabled(w, b);

    fill(b.excludeApps);

    return ^(Block& e, std::wstring& why) {
        (void)why;
        ReadDevicePopup(dev, *endpoints, e);
        e.excludeApps = readList();
        e.enabled = IsOn(enabled);
        e.volumePct = vol.value;
    };
}

// ---------------------------------------------------------------------------
// Gain effect block
// ---------------------------------------------------------------------------

static FRReadFields BuildGain(FRBlockWindow* w, const Block& b)
{
    FRSlider* vol = AddVolume(w, @"Gain applied to everything above this block:",
                              b.volumePct);
    NSButton* enabled = AddEnabled(w, b);
    return ^(Block& e, std::wstring& why) {
        (void)why;
        e.enabled = IsOn(enabled);
        e.volumePct = vol.value;
    };
}

// ---------------------------------------------------------------------------
// Denoise blocks
// ---------------------------------------------------------------------------

static FRReadFields BuildDenoise(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    const bool speex = b.typeId == BT_FX_SPEEX;

    // RNNoise has no strength control of its own: the model decides how much
    // to remove, so only the mix is meaningful there.
    FRSlider* sup = nil;
    if (speex)
        sup = [d addSlider:@"Noise suppression:" min:3 max:45 value:b.suppressDb
                      page:10 format:Unit(L" dB")];
    FRSlider* mix = [d addSlider:@"Mix, dry to fully denoised:" min:0 max:100
                           value:b.mixPct page:10 format:Unit(L"%")];
    NSButton* enabled = AddEnabled(w, b);

    return ^(Block& e, std::wstring& why) {
        (void)why;
        if (sup) e.suppressDb = sup.value;
        e.mixPct = mix.value;
        e.enabled = IsOn(enabled);
    };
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
// something the window let you pick.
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
        {
            folderField.stringValue = NS(folder);
            // Set from code, which a text field does not report.
            [wd noteChange];
        }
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
    // the fields, when the rows go.
    Files keep = f;
    OnChange(d, f->format, ^{ RefillRateAndDepth(keep); });
    // Changing the rate can shorten what bitrates are left, for Ogg.
    OnChange(d, f->rate, ^{ FillBitrate(keep, SelectedBitrate(keep)); });
    return f;
}

static void ReadFileFields(const Files& f, Block& b, std::wstring& why)
{
    b.folder = Trim(WS(f->folder.stringValue));
    b.nameTemplate = Trim(WS(f->tmpl.stringValue));
    b.recFormat = SelectedFormat(f, b.recFormat);

    // Left alone when the format has no bitrate, so switching a block to WAV
    // and back does not lose the bitrate it was set to.
    if (f->kbps.enabled) b.bitrateKbps = SelectedBitrate(f);

    b.recRateHz = SelectedRecRate(f);
    b.recBits = SelectedRecBits(f);

    // Only a folder somebody typed: the Music folder's FastRoute folder not
    // being there yet is what a recorder that has never run looks like.
    if (!b.folder.empty())
    {
        const std::wstring dir = ResolveRecordFolder(b.folder);
        if (!dir.empty() && !DirectoryExists(dir)) Say(why, FolderMissingText(dir));
    }
}

// ---------------------------------------------------------------------------
// Recorder block
// ---------------------------------------------------------------------------

static FRReadFields BuildRecorder(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;

    Files files = AddFileFields(d, b, @"Save recordings to:",
                                @"Choose where recordings are saved");

    // Position is the value, which is why the RM_ constants are 0, 1 and 2 in
    // that order.
    const int startMode = (b.recMode >= RM_MIXED && b.recMode <= RM_BOTH)
        ? b.recMode : RM_MIXED;
    NSPopUpButton* mode = AddPopup(d, @"Recording mode:",
        { L"The mix, in one file", L"Each input block, in a file of its own",
          L"Both: the mix, and each input block" },
        { RM_MIXED, RM_TRACKS, RM_BOTH }, startMode);
    NSTextField* modeNote = [d addNote:@""];

    NSButton* gate = [d addCheckbox:@"Skip silence, writing nothing while it is quiet"
                            checked:b.skipSilence];
    // The gate only ever cuts, so the top of its range is -20 dB.
    const int level = std::min(-20, std::max(-80, b.silenceDb));
    FRSlider* gateLevel = [d addSlider:@"Level:" min:-80 max:-20 value:level page:3
                                format:SignedDb()];
    // One past the seconds range is "always": the gate opens once and never
    // shuts, so the threshold only decides when to start.
    FRSlider* hold = [d addSlider:@"Keep going for:" min:0 max:kHoldMaxSec + 1
                            value:b.silenceHoldSec == kHoldAlways ? kHoldMaxSec + 1
                                                                  : b.silenceHoldSec
                             page:10 format:^NSString*(int v) { return NS(HoldText(v)); }];

    const int startSplit = (b.splitMode >= 0 && b.splitMode <= 2) ? b.splitMode : 0;
    NSPopUpButton* split = AddPopup(d, @"Start new file:",
        { L"Never", L"After a number of minutes", L"After a number of megabytes" },
        { 0, 1, 2 }, startSplit);
    NSTextField* every = [d addNumberField:@"Every:" min:1 max:4000
                                     value:startSplit == 2 ? b.splitMb : b.splitMinutes];
    NSTextField* units = [NSTextField labelWithString:@""];
    // The units belong to the field's name, which is where VoiceOver reads
    // them; on screen they sit after it, as on Windows.
    units.accessibilityElement = NO;
    AddToRow(every, units);

    FRSlider* vol = AddVolume(w, @"Volume:", b.volumePct);
    NSButton* enabled = AddEnabled(w, b);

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
    OnChange(d, mode, sync);
    OnChange(d, gate, sync);
    OnChange(d, split, sync);
    sync();

    return ^(Block& e, std::wstring& why) {
        // How often to split is applied only when it is a number that can be
        // used, and is otherwise left as it was and said.
        const int s = PopupValue(split, 0);
        e.splitMode = s;
        if (s)
        {
            const int hi = (s == 1) ? 1440 : 4000;
            const int v = every.intValue;
            if (FieldText(every).empty() || v < 1 || v > hi)
                Say(why, FormatW(L"Type how many %s each file should hold, from %d "
                                 L"to %d. Until then it has not been changed.",
                                 s == 1 ? L"minutes" : L"megabytes", 1, hi));
            else if (s == 1) e.splitMinutes = v;
            else             e.splitMb = v;
        }

        ReadFileFields(files, e, why);
        e.recMode = PopupValue(mode, RM_MIXED);
        e.skipSilence = IsOn(gate);
        e.silenceDb = gateLevel.value;
        e.silenceHoldSec = hold.value > kHoldMaxSec ? kHoldAlways : hold.value;
        e.volumePct = vol.value;
        e.enabled = IsOn(enabled);
    };
}

// ---------------------------------------------------------------------------
// Tone, EQ and channel blocks
// ---------------------------------------------------------------------------

static FRReadFields BuildTone(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    FRSlider* bass = [d addSlider:@"Bass, low shelf at 100 Hz:" min:-15 max:15
                            value:b.bassDb page:3 format:SignedDb()];
    FRSlider* treb = [d addSlider:@"Treble, high shelf at 4 kHz:" min:-15 max:15
                            value:b.trebleDb page:3 format:SignedDb()];
    NSButton* enabled = AddEnabled(w, b);
    return ^(Block& e, std::wstring& why) {
        (void)why;
        e.bassDb = bass.value;
        e.trebleDb = treb.value;
        e.enabled = IsOn(enabled);
    };
}

static FRReadFields BuildEq10(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    __weak FRDialog* wd = d;
    [d addNote:@"Gain for each band, from -12 to +12 dB:"];

    NSMutableArray<FRSlider*>* bands = [NSMutableArray array];
    for (int i = 0; i < kEqBands; ++i)
        [bands addObject:[d addSlider:NS(EqBandLabel(i) + L":") min:-12 max:12
                                value:b.eqDb[i] page:3 format:SignedDb()]];

    // Setting the sliders reports the change by itself.
    RowButton(d, @"Reset to Flat", ^{
        for (FRSlider* s in bands) s.value = 0;
        [wd.window makeFirstResponder:bands[0]];
    });
    NSButton* enabled = AddEnabled(w, b);

    return ^(Block& e, std::wstring& why) {
        (void)why;
        for (int i = 0; i < kEqBands; ++i) e.eqDb[i] = bands[(NSUInteger)i].value;
        e.enabled = IsOn(enabled);
    };
}

static FRReadFields BuildChannels(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    __weak FRDialog* wd = d;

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
                               value:b.chanGainDb[ch] page:6 format:Unit(L" dB")]];
        [pans addObject:[d addSlider:panLabels[(NSUInteger)ch] min:kChanPanMin max:kChanPanMax
                               value:b.chanPan[ch] page:10 format:pan]];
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
        [wd.window makeFirstResponder:vols[0]];
    });

    FRSlider* width = [d addSlider:@"Stereo width:" min:0 max:200 value:b.widthPct
                              page:10 format:Unit(L"%")];
    [d addNote:@"0% is mono, 100% leaves the channels as they are, and 200% doubles "
               @"the difference between them."];
    NSButton* swap = [d addCheckbox:@"Reverse the left and right channels"
                            checked:b.swapChannels];
    NSButton* centre = [d addCheckbox:@"Cancel the centre, which removes most lead vocals"
                              checked:b.centreCancel];
    [d addNote:@"What centre cancel leaves behind is out of phase between the two "
               @"channels, so it disappears if the audio is later summed to mono."];
    NSButton* enabled = AddEnabled(w, b);

    return ^(Block& e, std::wstring& why) {
        (void)why;
        for (int ch = 0; ch < kMixChannels; ++ch)
        {
            e.chanGainDb[ch] = vols[(NSUInteger)ch].value;
            e.chanPan[ch] = pans[(NSUInteger)ch].value;
        }
        e.widthPct = width.value;
        e.swapChannels = IsOn(swap);
        e.centreCancel = IsOn(centre);
        e.enabled = IsOn(enabled);
    };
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
// The bands live in a working copy as the controls move, so the rows are
// always what the controls say; the read function takes all four bands from
// it, which is what puts them into the block.
// ---------------------------------------------------------------------------

static FRReadFields BuildParametric(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    __weak FRDialog* wd = d;
    auto work = std::make_shared<Block>(b);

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
        for (int i = 0; i < kParaBands; ++i) [rows addObject:NS(ParaBandText(*work, i))];
        syncing = true;
        list.items = rows;
        list.selectedRow = select;
        syncing = false;
    };

    // Rewrites one row in place, keeping the selection.
    void (^refreshRow)(int) = ^(int i) {
        [list setText:NS(ParaBandText(*work, i)) row:i];
    };

    // Shows the selected band in the four controls, and greys out what does
    // not apply: a pass filter has no gain, and an off band has nothing at all.
    void (^syncControls)(void) = ^{
        const int i = band;
        const int t = work->paraType[i];
        const bool on = t != PT_OFF;
        syncing = true;
        [type selectItemWithTag:t];
        freq.value = PeqHzToPos(work->paraHz[i]);
        // The stored frequency rather than the slider position's, which can
        // round to a neighbour of it.
        [freq setReadoutText:NS(ParaHzText(work->paraHz[i]))];
        gain.value = work->paraGainDb[i];
        q.value = work->paraQ[i];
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
    // The sliders report themselves to the window; these only keep the
    // working copy and its row up to date.
    freq.onChange = ^{
        if (syncing) return;
        work->paraHz[band] = PeqPosToHz(freq.value);
        refreshRow(band);
    };
    gain.onChange = ^{
        if (syncing) return;
        work->paraGainDb[band] = gain.value;
        refreshRow(band);
    };
    q.onChange = ^{
        if (syncing) return;
        work->paraQ[band] = q.value;
        refreshRow(band);
    };
    OnChange(d, type, ^{
        work->paraType[band] = PopupValue(type, PT_PEAK);
        syncControls();
        refreshRow(band);
    });

    RowButton(d, @"Reset all bands", ^{
        Block fresh;
        for (int i = 0; i < kParaBands; ++i)
        {
            work->paraType[i]   = fresh.paraType[i];
            work->paraHz[i]     = fresh.paraHz[i];
            work->paraGainDb[i] = fresh.paraGainDb[i];
            work->paraQ[i]      = fresh.paraQ[i];
        }
        band = 0;
        fillList(0);
        syncControls();
        [wd.window makeFirstResponder:list.table];
        [wd noteChange];
    });
    NSButton* enabled = AddEnabled(w, b);

    fillList(0);
    syncControls();

    return ^(Block& e, std::wstring& why) {
        (void)why;
        for (int i = 0; i < kParaBands; ++i)
        {
            e.paraType[i]   = work->paraType[i];
            e.paraHz[i]     = work->paraHz[i];
            e.paraGainDb[i] = work->paraGainDb[i];
            e.paraQ[i]      = work->paraQ[i];
        }
        e.enabled = IsOn(enabled);
    };
}

// ---------------------------------------------------------------------------
// Noise gate
// ---------------------------------------------------------------------------

static FRReadFields BuildGate(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    FRSlider* thresh = [d addSlider:@"Threshold, below which the gate shuts:"
                                min:kGateThreshMin max:kGateThreshMax
                              value:b.gateThreshDb page:3 format:Unit(L" dB")];
    FRSlider* range = [d addSlider:@"Cut applied while it is shut:"
                               min:kGateRangeMin max:kGateRangeMax
                             value:b.gateRangeDb page:3 format:Unit(L" dB")];
    FRSlider* attack = [d addSlider:@"Attack, how fast it opens:"
                                min:kGateAttackMin max:kGateAttackMax
                              value:b.gateAttackMs page:5 format:Unit(L" ms")];
    FRSlider* hold = [d addSlider:@"Hold, how long it stays open after the sound stops:"
                              min:kGateHoldMin max:kGateHoldMax
                            value:b.gateHoldMs page:50 format:Unit(L" ms")];
    FRSlider* release = [d addSlider:@"Release, how fast it shuts afterwards:"
                                 min:kGateReleaseMin max:kGateReleaseMax
                               value:b.gateReleaseMs page:50 format:Unit(L" ms")];
    FRSlider* look = [d addSlider:@"Lookahead, how early it starts opening:"
                              min:kGateLookaheadMin max:kGateLookaheadMax
                            value:b.gateLookaheadMs page:5 format:Unit(L" ms")];
    [d addNote:@"The gate opens at the threshold but does not shut until the sound has "
               @"fallen 3 dB below it, so a signal sitting on the line does not switch "
               @"it on and off. A cut of 0 dB turns the gate off. The lookahead delays "
               @"the audio by its own length, which is how the gate can be open before "
               @"the sound arrives; set it at least as long as the attack, or the attack "
               @"will still be running when the sound gets there."];
    NSButton* enabled = AddEnabled(w, b);

    return ^(Block& e, std::wstring& why) {
        (void)why;
        e.gateThreshDb = thresh.value;
        e.gateRangeDb = range.value;
        e.gateAttackMs = attack.value;
        e.gateHoldMs = hold.value;
        e.gateReleaseMs = release.value;
        e.gateLookaheadMs = look.value;
        e.enabled = IsOn(enabled);
    };
}

// ---------------------------------------------------------------------------
// Compressor
// ---------------------------------------------------------------------------

static FRReadFields BuildCompressor(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;

    __block FRSlider* makeup = nil;
    FRSlider* thresh = [d addSlider:@"Threshold, the level reduction starts at:"
                                min:kCompThreshMin max:kCompThreshMax
                              value:b.compThreshDb page:3 format:Unit(L" dB")];
    FRSlider* ratio = [d addSlider:@"Ratio, how much of what is over it gets through:"
                               min:kCompRatioMin max:kCompRatioMax
                             value:b.compRatio page:1 format:Unit(L":1")];
    FRSlider* attack = [d addSlider:@"Attack, how fast it takes hold:"
                                min:kCompAttackMin max:kCompAttackMax
                              value:b.compAttackMs page:5 format:Unit(L" ms")];
    FRSlider* release = [d addSlider:@"Release, how fast it lets go again:"
                                 min:kCompReleaseMin max:kCompReleaseMax
                               value:b.compReleaseMs page:50 format:Unit(L" ms")];
    NSButton* autoMakeup = [d addCheckbox:@"Automatic makeup gain" checked:b.compAutoMakeup];

    // The makeup readout says the figure either way. On automatic the slider
    // is unavailable rather than hidden, so tabbing past it still says what
    // the setting is instead of the control simply not being there.
    __weak NSButton* wAuto = autoMakeup;
    __weak FRSlider* wThresh = thresh;
    __weak FRSlider* wRatio = ratio;
    makeup = [d addSlider:@"Makeup gain, added after the reduction:"
                      min:0 max:kCompMakeupMax value:b.compMakeupDb page:3
                   format:^NSString*(int v) {
                       return NS(CompMakeupText(wAuto && IsOn(wAuto), v,
                                                wThresh.value, wRatio.value));
                   }];
    NSButton* enabled = AddEnabled(w, b);

    void (^state)(void) = ^{
        SetAvailable(makeup, !IsOn(autoMakeup));
        [makeup refreshReadout];
    };
    // Threshold and ratio are what the automatic figure is worked out from,
    // so it is refreshed on either of them.
    thresh.onChange = ^{ [makeup refreshReadout]; };
    ratio.onChange = ^{ [makeup refreshReadout]; };
    OnChange(d, autoMakeup, state);
    state();

    return ^(Block& e, std::wstring& why) {
        (void)why;
        e.compThreshDb = thresh.value;
        e.compRatio = ratio.value;
        e.compAttackMs = attack.value;
        e.compReleaseMs = release.value;
        e.compMakeupDb = makeup.value;
        e.compAutoMakeup = IsOn(autoMakeup);
        e.enabled = IsOn(enabled);
    };
}

// ---------------------------------------------------------------------------
// Limiter, normaliser and clipping monitor
// ---------------------------------------------------------------------------

static FRReadFields BuildLimiter(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    FRSlider* ceil = [d addSlider:@"Ceiling, which nothing is allowed above:"
                              min:kLimCeilingMin max:kLimCeilingMax
                            value:b.limCeilingDb page:1 format:Unit(L" dB")];
    FRSlider* release = [d addSlider:@"Release, how fast the level comes back:"
                                 min:kLimReleaseMin max:kLimReleaseMax
                               value:b.limReleaseMs page:25 format:Unit(L" ms")];
    FRSlider* look = [d addSlider:@"Lookahead, which is also the delay it adds:"
                              min:kLimLookaheadMin max:kLimLookaheadMax
                            value:b.limLookaheadMs page:1 format:Unit(L" ms")];
    [d addNote:@"Lookahead holds the audio back so the level is already down when a peak "
               @"arrives. At zero there is nothing to look ahead at and the ceiling is "
               @"enforced by clipping."];
    NSButton* enabled = AddEnabled(w, b);

    return ^(Block& e, std::wstring& why) {
        (void)why;
        e.limCeilingDb = ceil.value;
        e.limReleaseMs = release.value;
        e.limLookaheadMs = look.value;
        e.enabled = IsOn(enabled);
    };
}

static FRReadFields BuildNormaliser(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    FRSlider* target = [d addSlider:@"Target level, which the loudest part is brought to:"
                                min:kNormTargetMin max:kNormTargetMax
                              value:b.normTargetDb page:2 format:Unit(L" dB")];
    FRSlider* look = [d addSlider:@"Lookahead, which is also the delay it adds:"
                              min:kNormLookaheadMin max:kNormLookaheadMax
                            value:b.normLookaheadMs page:10 format:Unit(L" ms")];
    FRSlider* maxGain = [d addSlider:@"Maximum boost, the most it will ever turn up:"
                                 min:kNormMaxGainMin max:kNormMaxGainMax
                               value:b.normMaxGainDb page:2 format:Unit(L" dB")];
    FRSlider* release = [d addSlider:@"Release, how fast the gain comes back up:"
                                 min:kNormReleaseMin max:kNormReleaseMax
                               value:b.normReleaseMs page:250 format:Unit(L" ms")];
    [d addNote:@"The gain follows the signal so the loudest part sits on the target. "
               @"Lookahead holds the audio back so the level is already down when a peak "
               @"arrives. Maximum boost is what stops a quiet passage being lifted until "
               @"the room tone is loud."];
    NSButton* enabled = AddEnabled(w, b);

    return ^(Block& e, std::wstring& why) {
        (void)why;
        e.normTargetDb = target.value;
        e.normLookaheadMs = look.value;
        e.normMaxGainDb = maxGain.value;
        e.normReleaseMs = release.value;
        e.enabled = IsOn(enabled);
    };
}

static FRReadFields BuildClipMonitor(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    FRSlider* thresh = [d addSlider:@"Level that counts as clipping:"
                                min:kClipThreshMin max:kClipThreshMax
                              value:b.clipThreshDb page:1
                             format:^NSString*(int v) { return NS(ClipThreshText(v)); }];
    FRSlider* interval = [d addSlider:@"Least time between beeps:"
                                  min:kClipIntervalMin max:kClipIntervalMax
                                value:b.clipIntervalS page:1 format:Unit(L" s")];
    // On a Mac the beep is FastRoute's own sound, and FastRoute always leaves
    // itself out of what it captures - so unlike on Windows, not even a
    // session capturing system audio hears it.
    [d addNote:@"This block does not change the audio: it listens and beeps. The beep "
               @"goes to the default output device, not into this session, so nothing "
               @"downstream hears it - and since FastRoute always leaves itself out of "
               @"what it captures, not even a session capturing system audio picks it up."];
    NSButton* enabled = AddEnabled(w, b);

    return ^(Block& e, std::wstring& why) {
        (void)why;
        e.clipThreshDb = thresh.value;
        e.clipIntervalS = interval.value;
        e.enabled = IsOn(enabled);
    };
}

// ---------------------------------------------------------------------------
// Buffer block
// ---------------------------------------------------------------------------

static FRReadFields BuildBuffer(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    __weak FRBlockWindow* ww = w;

    FRSlider* secs = [d addSlider:@"How much audio to keep:" min:kBufSecondsMin
                              max:kBufSecondsMax value:b.bufSeconds page:30
                           format:^NSString*(int v) { return NS(DurationText(v)); }];
    FRSlider* step = [d addSlider:@"How far one rewind or fast forward moves:"
                              min:kBufStepMin max:kBufStepMax value:b.bufStepSec
                             page:5 format:Unit(L" s")];

    Files files = AddFileFields(d, b, @"Save the buffer to:",
                                @"Choose where the buffer is saved");

    // The keys are not a field of this window, so they are read from the
    // block as the document has it.
    __block NSTextField* note = nil;
    auto keysOf = std::make_shared<Block>(b);
    void (^syncNote)(void) = ^{
        Block cur;
        const Block& k = [ww current:&cur] ? cur : *keysOf;
        int bound = 0;
        for (int a = 0; a < BA_COUNT; ++a) if (k.actionKey[a].Set()) ++bound;
        note.stringValue = NS(BufferKeysNote(bound));
    };
    RowButton(d, @"Action Hotkeys...", ^{
        // A question with buttons of its own, and an edit of its own: the
        // keys it sets are one change, undone as one, made to the block as
        // it is now - with anything still pending from this window in it.
        FRBlockWindow* me = ww;
        if (!me) return;
        [me.dialog flushChange];
        Block cur;
        if (![me current:&cur]) return;
        if (!EditBlockActions(me.dialog.window, cur)) return;
        [me commit:cur named:@"Action Hotkeys"];
        syncNote();
    });
    note = [d addNote:@""];
    NSButton* enabled = AddEnabled(w, b);
    syncNote();

    return ^(Block& e, std::wstring& why) {
        e.bufSeconds = secs.value;
        e.bufStepSec = step.value;
        ReadFileFields(files, e, why);
        e.enabled = IsOn(enabled);
    };
}

// ---------------------------------------------------------------------------
// Net Receive
//
// The list is the point of this window. A sender announces itself, so nobody
// should have to know an address to listen to one: the list fills itself in
// while the window is open, and choosing a row fills in everything underneath
// it. The address and port are still there for a sender that does not
// announce - a VBAN host, or one across a subnet where multicast does not
// reach - but they are the fallback rather than the way in.
// ---------------------------------------------------------------------------

// What net::Resolve makes of the block, which is the same judgement the
// session will make when it starts. A name that does not resolve may only be
// a machine that is switched off, so it is said and the settings are kept
// anyway, as Windows' "Keep them anyway?" did.
//
// Resolving a name can wait on the network, so it is only asked again when
// something it depends on has changed - not for every step of the buffer
// slider.
struct ResolveCache
{
    std::wstring key;
    std::wstring err;
};

static void CheckNetSettings(ResolveCache& cache, const Block& b, bool sending,
                             std::wstring& why)
{
    const std::wstring key = FormatW(L"%d|%d|%d|%s|%s", b.netProtocol, b.netMode, b.netPort,
                                     b.netAddress.c_str(), b.netStreamName.c_str());
    if (key != cache.key)
    {
        cache.key = key;
        cache.err.clear();
        net::Settings s;
        if (!net::Resolve(b, sending, &s, &cache.err) && cache.err.empty())
            cache.err = L"These network settings do not work out.";
    }
    if (!cache.err.empty())
        Say(why, cache.err + L" The settings are kept anyway.");
}

// The port field, read: applied when it is a port, and otherwise left as it
// was and said - a port of 70000 is not one a block can be set to.
static void ReadPortField(NSTextField* f, Block& e, std::wstring& why)
{
    int p = 0;
    if (ParsePort(WS(f.stringValue), &p)) e.netPort = p;
    else Say(why, BadPortText(WS(f.stringValue)));
}

struct NetRecvState
{
    std::shared_ptr<net::Listener> listener;
    std::vector<net::Peer> shown;
    unsigned int chosenId = 0;
    bool filling = false;
};

static FRReadFields BuildNetReceive(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    __weak FRDialog* wd = d;

    // The listener owns a thread and a socket, and the window is the only
    // reason either exists, so it lives exactly as long as the window - not
    // as long as one set of rows, or an undo would forget every sender heard.
    auto st = std::static_pointer_cast<NetRecvState>(w->state);
    if (!st)
    {
        st = std::make_shared<NetRecvState>();
        st->listener = std::make_shared<net::Listener>();
        w->state = st;
        [w onClose:^{ st->listener.reset(); }];
    }
    st->shown.clear();
    st->chosenId = b.netSourceId;
    auto cache = std::make_shared<ResolveCache>();

    NSPopUpButton* protocol = AddIndexPopup(d, @"Protocol:", kNetProtocolCount,
                                            NetProtocolName, b.netProtocol);
    FRList* found = [d addList:@"Senders found on the network:" rows:5];
    NSButton* again = [d addButton:@"Search again" action:nil];
    NSTextField* address = [d addTextField:@"Machine sending it, if it is not in the list:"
                                     value:NS(b.netAddress)];
    NSTextField* port = [d addTextField:@"Port:"
                                  value:b.netPort > 0
                                      ? [NSString stringWithFormat:@"%d", b.netPort] : @""];
    NSTextField* name = [d addTextField:@"Stream name:" value:NS(b.netStreamName)];
    FRSlider* buffer = [d addSlider:@"Buffer, how much it holds back before playing:"
                                min:kNetBufferMsMin max:kNetBufferMsMax
                              value:b.netBufferMs page:25 format:Unit(L" ms")];
    NSTextField* note = [d addNote:@""];
    NSButton* enabled = AddEnabled(w, b);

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
    // copied across by hand - and, being set from code, the window is told.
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
        [wd noteChange];
    };

    OnAction(again, ^{
        if (st->listener)
        {
            st->listener->Poke();
            fill();
        }
        [wd.window makeFirstResponder:found.table];
    });
    void (^syncNote)(void) = ^{
        note.stringValue = NS(NetRecvNoteText(PopupValue(protocol, NP_FASTROUTE)));
    };
    OnChange(d, protocol, syncNote);

    fill();
    syncNote();

    // Every second, in the common modes so that it keeps running while a
    // menu is open or a question is up.
    NSTimer* timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES
                                              block:^(NSTimer* t) { (void)t; fill(); }];
    [[NSRunLoop currentRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    [w onTeardown:^{ [timer invalidate]; }];

    return ^(Block& e, std::wstring& why) {
        e.netProtocol = PopupValue(protocol, NP_FASTROUTE);
        e.netAddress = FieldText(address);
        e.netStreamName = FieldText(name);
        ReadPortField(port, e, why);
        e.netBufferMs = buffer.value;
        e.netSourceId = st->chosenId;
        e.enabled = IsOn(enabled);
        CheckNetSettings(*cache, e, false, why);
    };
}

// ---------------------------------------------------------------------------
// Net Send
//
// The Opus settings were a dialog of their own on Windows, kept off this one
// because it already had eleven controls. A live window cannot hand off to a
// dialog with its own OK and Cancel without bringing back the very thing it
// replaced, so they are here, after the bitrate, and unavailable unless the
// codec is Opus. They are the ones that are set once for a particular link
// and then left alone, which is why they come after the ones that are not.
// ---------------------------------------------------------------------------

static FRReadFields BuildNetSend(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    auto cache = std::make_shared<ResolveCache>();

    NSPopUpButton* protocol = AddIndexPopup(d, @"Protocol:", kNetProtocolCount,
                                            NetProtocolName, b.netProtocol);
    NSPopUpButton* mode = AddIndexPopup(d, @"Send to:", kNetModeCount,
                                        NetModeName, b.netMode);
    NSTextField* address = [d addTextField:@"Address:" value:NS(b.netAddress)];
    NSTextField* port = [d addTextField:@"Port:"
                                  value:b.netPort > 0
                                      ? [NSString stringWithFormat:@"%d", b.netPort] : @""];
    NSTextField* name = [d addTextField:@"Stream name:" value:NS(b.netStreamName)];
    NSPopUpButton* codec = AddIndexPopup(d, @"Codec:", net::kNetCodecCount,
                                         // Called through a lambda rather than
                                         // named, so the symbol is bound on its
                                         // first call rather than at load.
                                         [](int i) { return net::NetCodecName(i); },
                                         b.netCodec >= 0 && b.netCodec < net::kNetCodecCount
                                             ? b.netCodec : net::NC_PCM16);

    // What a packet really holds, at the codec chosen now. VBAN always sends
    // 16 bit PCM, whatever the codec popup said before it was disabled.
    int (^codecNow)(void) = ^int {
        if (PopupValue(protocol, NP_FASTROUTE) == NP_VBAN) return net::NC_PCM16;
        return PopupValue(codec, net::NC_PCM16);
    };
    FRSlider* packet = [d addSlider:@"Packet length:" min:kNetPacketMsMin max:kNetPacketMsMax
                              value:b.netPacketMs page:2
                             format:^NSString*(int v) {
        const int frames = net::FramesPerPacketFor(codecNow(), kDefaultRate, v);
        return NS(PacketText(v, frames, kDefaultRate));
    }];
    FRSlider* kbps = [d addSlider:@"Opus bitrate:" min:kNetOpusKbpsMin max:kNetOpusKbpsMax
                            value:b.netOpusKbps page:32 format:Unit(L" kbps")];

    FRSlider* loss = [d addSlider:@"Opus protects against loss of:" min:kNetOpusLossMin
                              max:kNetOpusLossMax value:b.netOpusLossPct page:5
                           format:Unit(L"%")];
    FRSlider* cplx = [d addSlider:@"Opus complexity, quality against processor time:"
                              min:kNetOpusComplexityMin max:kNetOpusComplexityMax
                            value:b.netOpusComplexity page:1 format:Unit(L"")];
    NSPopUpButton* signal = AddIndexPopup(d, @"What Opus is carrying:", kNetOpusSignalCount,
                                          NetOpusSignalName, b.netOpusSignal);
    NSPopUpButton* rateMode = AddIndexPopup(d, @"Opus bitrate mode:", kNetOpusRateModeCount,
                                            NetOpusRateModeName, b.netOpusRateMode);
    NSButton* dtx = [d addCheckbox:@"Send almost nothing while the input is silent"
                           checked:b.netOpusDtx];
    NSTextField* opusNote = [d addNote:@""];

    FRSlider* ttl = [d addSlider:@"Hops a group packet may cross:" min:kNetTtlMin
                             max:kNetTtlMax value:b.netTtl page:1 format:Unit(L"")];
    NSTextField* note = [d addNote:@""];
    NSButton* enabled = AddEnabled(w, b);

    // Which controls mean anything depends on the other controls, so this is
    // one function rather than scattered enabling: VBAN can only carry PCM, a
    // bitrate and the rest of Opus are only Opus's business, and the notes
    // have to say what the settings actually come to in packets and kilobits.
    void (^sync)(void) = ^{
        const bool vban = PopupValue(protocol, NP_FASTROUTE) == NP_VBAN;
        const int m = PopupValue(mode, NM_MULTICAST);
        if (vban)
        {
            // Not merely disabled: shown as what it will actually send, so the
            // window never reads back something untrue.
            [codec selectItemWithTag:net::NC_PCM16];
        }
        const int cd = codecNow();
        const bool opus = cd == net::NC_OPUS;

        // The hop limit is a multicast setting. Sending to a named host uses
        // the system's own TTL, so showing the control as live would be
        // promising something it does not do.
        SetAvailable(ttl, m == NM_MULTICAST);
        SetAvailable(codec, !vban);
        for (NSControl* c in @[ kbps, loss, cplx, signal, rateMode ]) SetAvailable(c, opus);
        dtx.enabled = opus;

        SetRowLabel(address, m == NM_UNICAST
                                 ? @"Address to push to, or blank to let receivers ask:"
                                 : @"Group address, or blank for the usual one:");

        [packet refreshReadout];
        const int frames = net::FramesPerPacketFor(cd, kDefaultRate, packet.value);
        const int rateKbps = net::NetCodecKbps(cd, kDefaultRate, kbps.value);
        opusNote.stringValue = opus ? NS(NetOpusNoteText(loss.value, IsOn(dtx))) : @"";
        opusNote.hidden = !opus;
        // The Opus sentence of this note summed up a dialog that was out of
        // sight. Its settings are on screen now, with a note of their own
        // just above, so it is not said twice.
        note.stringValue = NS(NetSendNoteText(rateKbps, frames > 0 ? kDefaultRate / frames : 0,
                                              vban, false, b, m));
    };
    OnChange(d, protocol, sync);
    OnChange(d, mode, sync);
    OnChange(d, codec, sync);
    OnChange(d, dtx, sync);
    packet.onChange = sync;
    kbps.onChange = sync;
    loss.onChange = sync;
    sync();

    return ^(Block& e, std::wstring& why) {
        e.netProtocol = PopupValue(protocol, NP_FASTROUTE);
        e.netMode = PopupValue(mode, NM_MULTICAST);
        e.netCodec = PopupValue(codec, net::NC_PCM16);
        e.netAddress = FieldText(address);
        e.netStreamName = FieldText(name);
        ReadPortField(port, e, why);
        e.netPacketMs = packet.value;
        e.netOpusKbps = kbps.value;
        e.netOpusLossPct = loss.value;
        e.netOpusComplexity = cplx.value;
        e.netOpusSignal = PopupValue(signal, NOS_AUTO);
        e.netOpusRateMode = PopupValue(rateMode, NOR_VBR);
        e.netOpusDtx = IsOn(dtx);
        e.netTtl = ttl.value;
        e.enabled = IsOn(enabled);
        CheckNetSettings(*cache, e, true, why);
    };
}

// ---------------------------------------------------------------------------
// Pitch shifter
// ---------------------------------------------------------------------------

static FRReadFields BuildPitch(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    FRSlider* semis = [d addSlider:@"Semitones, whole notes up or down:"
                               min:kPitchSemitonesMin max:kPitchSemitonesMax
                             value:b.pitchSemitones page:12 format:Unit(L" semitones")];
    FRSlider* cents = [d addSlider:@"Cents, the hundredths in between:"
                               min:kPitchCentsMin max:kPitchCentsMax
                             value:b.pitchCents page:10 format:Unit(L" cents")];
    NSPopUpButton* quality = AddIndexPopup(d, @"Quality, which is also the delay it adds:",
                                           kPitchQualityCount, PitchQualityName,
                                           b.pitchQuality);
    NSTextField* summary = [d addNote:@""];
    [d addNote:@"Moving the pitch without moving the speed means working a window at a "
               @"time, and the block cannot say anything about a sound until it has a "
               @"whole window of it - so the delay is the window, and the quality setting "
               @"is really a choice of how much delay to spend. At no shift at all nothing "
               @"is built and nothing is delayed."];
    NSButton* enabled = AddEnabled(w, b);

    void (^sync)(void) = ^{
        summary.stringValue = NS(PitchSummaryText(semis.value, cents.value,
                                                  PopupValue(quality, PQ_BEST)));
    };
    semis.onChange = sync;
    cents.onChange = sync;
    OnChange(d, quality, sync);
    sync();

    return ^(Block& e, std::wstring& why) {
        (void)why;
        e.pitchSemitones = semis.value;
        e.pitchCents = cents.value;
        e.pitchQuality = PopupValue(quality, PQ_BEST);
        e.enabled = IsOn(enabled);
    };
}

// ---------------------------------------------------------------------------
// Audio interface blocks (the Windows build's ASIO blocks)
//
// One window for both directions, because the questions are the same and only
// the word changes: which interface, and which two of its channels.
//
// On Windows the buffer size and the rate were the driver's, changed in its
// own control panel. A Mac keeps them on the device, so they are offered here
// directly, from what the device says it will accept, and set on it the
// moment they are chosen - exactly as the control panel would have. They are
// not part of the block: they belong to the interface, every application
// using it sees the change, and Command-Z here does not take them back.
// Audio MIDI Setup is still a button away for the rest of an interface's
// settings - its clock source, its formats.
// ---------------------------------------------------------------------------

struct IfaceState
{
    std::vector<AudioEndpoint> devices;   // indexed by the popup's tags
    AsioFacts facts;
    // The channels to offer as chosen: the block's, until a different
    // interface is picked and they start again.
    int wantL = 0, wantR = 1;
};

static FRReadFields BuildInterface(FRBlockWindow* w, const Block& b)
{
    FRDialog* d = w.dialog;
    __weak FRDialog* wd = d;
    __weak FRBlockWindow* ww = w;
    auto st = std::make_shared<IfaceState>();
    const bool input = b.typeId == BT_INPUT_ASIO;
    st->wantL = input ? b.asioInLeft : b.asioOutLeft;
    st->wantR = input ? b.asioInRight : b.asioOutRight;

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
    FRSlider* vol = AddVolume(w, @"Volume:", b.volumePct);
    NSButton* enabled = AddEnabled(w, b);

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
        // Left alone when nothing in it has changed, so a device coming and
        // going elsewhere does not make VoiceOver read this popup again.
        bool same = device.numberOfItems == (NSInteger)titles.size() &&
                    PopupValue(device, -2) == select;
        for (size_t i = 0; same && i < titles.size(); ++i)
            same = [[device itemAtIndex:(NSInteger)i].title isEqualToString:NS(titles[i])];
        if (!same) FillPopup(device, titles, values, select);
    };

    void (^fillChannels)(void) = ^{
        const std::vector<std::wstring>& names = input ? st->facts.inNames : st->facts.outNames;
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
        FillPopup(left, titles, values,
                  (st->wantL >= 0 && st->wantL < count) ? st->wantL : 0);
        FillPopup(right, titles, values,
                  (st->wantR >= 0 && st->wantR < count) ? st->wantR : std::min(1, count - 1));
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

    OnChange(d, device, ^{
        query();
        // A different interface has different channels, so the choices start
        // again rather than keeping numbers that meant something on the last.
        st->wantL = 0;
        st->wantR = 1;
        fillChannels();
        fillClock();
        updateNote();
    });
    OnAction(again, ^{
        fillDevices(deviceId(), deviceName());
        query();
        st->wantL = PopupValue(left, st->wantL);
        st->wantR = PopupValue(right, st->wantR);
        fillChannels();
        fillClock();
        updateNote();
        [wd.window makeFirstResponder:device];
    });

    // Set on the device as soon as it is chosen, as the control panel did, and
    // then asked again: what the device settled on is what is shown, which is
    // not always what was asked for. A refusal is said in the note line, not
    // in a box.
    void (^setClock)(bool) = ^(bool isRate) {
        const std::wstring id = deviceId();
        if (id.empty()) return;
        std::wstring err;
        const bool ok = isRate
            ? AsioSetRate(id, PopupValue(rate, st->facts.rate), &err)
            : AsioSetBufferFrames(id, PopupValue(bufferSize, st->facts.bufferFrames), &err);
        if (!ok)
            [ww tell:err.empty() ? std::wstring(L"The interface refused the change.") : err];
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

    fillDevices(b.deviceId, b.deviceName);
    // The interface named in the block is asked about straight away, because
    // it is already this block's interface.
    query();
    fillChannels();
    fillClock();
    updateNote();

    // Devices coming and going: the list follows, and if the chosen interface
    // is one of them, what it has to offer is asked again - the channels and
    // the note come back the moment it is plugged in. The choices made in the
    // window are kept, as Look again keeps them.
    __weak NSPopUpButton* wdevice = device;
    __weak NSPopUpButton* wleft = left;
    __weak NSPopUpButton* wright = right;
    RefreshOnDeviceChange(device, ^{
        if (!wdevice) return;
        const bool had = st->facts.ok;
        fillDevices(deviceId(), deviceName());
        query();
        if (st->facts.ok != had)
        {
            st->wantL = PopupValue(wleft, st->wantL);
            st->wantR = PopupValue(wright, st->wantR);
            fillChannels();
            fillClock();
            updateNote();
        }
    });

    return ^(Block& e, std::wstring& why) {
        (void)why;
        e.deviceId = deviceId();
        e.deviceName = deviceName();
        const int l = PopupValue(left, 0);
        const int r = PopupValue(right, 1);
        if (input) { e.asioInLeft = l;  e.asioInRight = r; }
        else       { e.asioOutLeft = l; e.asioOutRight = r; }
        e.enabled = IsOn(enabled);
        e.volumePct = vol.value;
    };
}

// ---------------------------------------------------------------------------
// The way in
// ---------------------------------------------------------------------------

static FRBuildFn BuilderFor(const std::wstring& t)
{
    if (t == BT_INPUT_APP)                              return BuildApplication;
    if (t == BT_INPUT_STREAM)                           return BuildStream;
    if (t == BT_INPUT_SYSTEM)                           return BuildSystem;
    if (t == BT_INPUT_ASIO || t == BT_OUT_ASIO)         return BuildInterface;
    if (t == BT_INPUT_DEVICE || t == BT_OUTPUT_DEVICE)  return BuildDevice;
    if (t == BT_EFFECT_GAIN)                            return BuildGain;
    if (t == BT_FX_SPEEX || t == BT_FX_RNNOISE)         return BuildDenoise;
    if (t == BT_FX_TONE)                                return BuildTone;
    if (t == BT_FX_PARA)                                return BuildParametric;
    if (t == BT_FX_EQ10)                                return BuildEq10;
    if (t == BT_FX_CHANNELS)                            return BuildChannels;
    if (t == BT_FX_COMP)                                return BuildCompressor;
    if (t == BT_FX_GATE)                                return BuildGate;
    if (t == BT_FX_LIMIT)                               return BuildLimiter;
    if (t == BT_FX_PITCH)                               return BuildPitch;
    if (t == BT_INPUT_NET)                              return BuildNetReceive;
    if (t == BT_OUT_NET)                                return BuildNetSend;
    if (t == BT_FX_NORM)                                return BuildNormaliser;
    if (t == BT_FX_BUFFER)                              return BuildBuffer;
    if (t == BT_FX_CLIPMON)                             return BuildClipMonitor;
    if (t == BT_FX_PLUGIN)                              return BuildPluginParams;
    if (t == BT_OUT_RECORDER)                           return BuildRecorder;
    return nullptr;
}

void OpenBlockParams(NSWindow* near, int sessionId, unsigned int blockUid)
{
    NSString* key = WindowKey(sessionId, blockUid);
    if (FRBlockWindow* open = OpenWindows()[key])
    {
        [open.dialog.window makeKeyAndOrderFront:nil];
        return;
    }

    Session* s = g_store.ById(sessionId);
    Block* b = s ? FindBlockByUid(*s, blockUid) : nullptr;
    if (!b) return;
    const FRBuildFn build = BuilderFor(b->typeId);
    if (!build)
    {
        ShowAlert(near, @"This block has no parameters.", NO);
        return;
    }

    FRBlockWindow* w = [[FRBlockWindow alloc] initWithSession:sessionId uid:blockUid
                                                         build:build];
    OpenWindows()[key] = w;
    [w openNear:near];
}

void CloseBlockParams(int sessionId)
{
    // A copy, since each window takes itself out of the map as it closes.
    for (FRBlockWindow* w in [OpenWindows().allValues copy])
        if (w.sessionId == sessionId) [w close];
}

void SyncBlockParams(int sessionId)
{
    for (FRBlockWindow* w in [OpenWindows().allValues copy])
        if (w.sessionId == sessionId) [w sync];
}
