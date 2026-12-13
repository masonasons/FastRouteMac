// ---------------------------------------------------------------------------
// One session's window: the blocks library, the block list (the pipeline),
// and the status readout - and every command there is on blocks.
//
// The macOS form of ui_session.cpp. The Windows dialog procedure becomes a
// window controller that sits in the window's responder chain, so the menu bar
// (built by appdelegate.mm, see the contract in app.h) reaches it through the
// first responder: Block > Move Up is answered here when a session window is
// in front and greyed out when the main window is. The accelerator table
// becomes the menu's key equivalents, plus the keys the block list and the
// library read for themselves (Return, Space, Delete, Shift-F10).
//
// The rule every command keeps: the session is looked up by id in g_store each
// time, never held. A save sorts the sessions, and a question in between - a
// name, a hotkey - is long enough for anything to have moved. A block's
// parameters are a window of their own beside this one (OpenBlockParams),
// which goes on editing its block while this window is used, so nothing here
// waits for an edit to finish; that window tells this one when it has changed
// something, through RefreshSessionWindow.
// ---------------------------------------------------------------------------
#import <Cocoa/Cocoa.h>
#include <map>
#include <algorithm>

#include "app.h"
#include "controls.h"

@class FRSessionWindowController;

static std::map<int, FRSessionWindowController*> g_windows;

// What one block is called, for anything said about it: its own name when it
// has been given one, and its type when it has not.
static std::wstring NameOf(const Block& b)
{
    return b.label.empty() ? b.TypeName() : b.label;
}

// The type a block is, whatever it has been named. TypeName() answers with the
// label when there is one, so the label is taken off a copy first.
static std::wstring PlainTypeName(const Block& b)
{
    Block plain = b;
    plain.label.clear();
    return plain.TypeName();
}

static const wchar_t* KindName(BlockKind k)
{
    switch (k)
    {
    case BlockKind::Input:  return L"Input";
    case BlockKind::Effect: return L"Effect";
    default:                return L"Output";
    }
}

// ---------------------------------------------------------------------------
// The block clipboard
//
// A block of its own rather than the system pasteboard, and deliberately. A
// cut is destructive, so what comes back has to be exactly what went in - and
// a block carries plugin parameter values, ten EQ bands and four hotkeys,
// which a round trip through text could quietly lose a corner of. It is
// process wide, so a block cut in one session window pastes into another.
//
// Sharing a block with someone else is what exporting a session is for.
// ---------------------------------------------------------------------------
static Block g_clip;
static bool  g_clipHas = false;

// ---------------------------------------------------------------------------
// Blocks that have been removed and could be put back
//
// Per session rather than per window: Command-Z in one session must never
// reach into another, and closing a session window and opening it again
// should not lose what it remembered.
// ---------------------------------------------------------------------------
static std::map<int, UndoStack> g_blockUndo;

// Set while an undo or a redo is the edit being made. Commit throws the redo
// side away for every other edit - a redo holds positions in a list that no
// longer exists - and this is how it tells its own work apart.
static bool g_undoing = false;

void ForgetBlockUndo(int sessionId)
{
    g_blockUndo.erase(sessionId);
}

// Taken before the erase, and with the whole block: its parameters are what
// nobody wants to set up twice, which is the reason any of this exists.
static void RecordRemoval(const Session& s, size_t at, const wchar_t* verb)
{
    if (at >= s.blocks.size()) return;

    Removal r;
    r.sessionId = s.id;
    r.at = at;
    r.block = s.blocks[at];
    r.name = NameOf(r.block);
    r.verb = verb;
    g_blockUndo[s.id].Record(std::move(r));
}

// "Undo Removing Microphone": the Windows menu item's words, in the Mac's
// title case for the verb.
static NSString* UndoTitle(const wchar_t* undo, const std::wstring& what)
{
    if (what.empty()) return nil;
    std::wstring w = what;
    if (!w.empty()) w[0] = (wchar_t)towupper(w[0]);
    return NS(std::wstring(undo) + L" " + w);
}

// What a paste or an undo says about the hotkeys it had to take off the block.
static std::wstring ClearedText(int cleared)
{
    if (cleared == 1)
        return L"  Its hotkey was cleared, because this session already uses it.";
    if (cleared > 1)
        return FormatW(L"  %d of its hotkeys were cleared, because this "
                       L"session already uses them.", cleared);
    return L"";
}

// ---------------------------------------------------------------------------
// The status readout
// ---------------------------------------------------------------------------

static std::wstring SessionStateLine(int sessionId)
{
    Session* s = g_store.ById(sessionId);
    if (!s) return L"";

    size_t off = 0;
    for (const Block& b : s->blocks) if (!b.enabled) ++off;

    std::wstring line;
    Engine::Status st;
    if (SessionRunning(sessionId) && SessionStatus(sessionId, &st))
    {
        line = FormatW(L"Running at %d Hz, about %d ms latency (%d out, %d in%s). "
                       L"Press Command-R to stop.",
                       st.rate, st.outMs + st.inMs + st.fxMs, st.outMs, st.inMs,
                       st.fxMs ? FormatW(L", %d effects", st.fxMs).c_str() : L"");
        // Only worth saying when an input is not actually running at the rate
        // it claims; ordinary clock drift sits far below this.
        if (st.inRatio > 1.002 || st.inRatio < 0.998)
            line += FormatW(L"  Input resampled %.3fx.", st.inRatio);
        if (st.glitches)
            line += FormatW(L"  %u dropouts.", st.glitches);
        // A block pointed at the foreground has no other way of saying what it
        // has hold of, and in follow mode that is the one thing worth knowing.
        if (!st.following.empty())
            line += FormatW(L"  Capturing %s.", st.following.c_str());
        // There is no level meter to look at, so a gate holding off has to be
        // said out loud, or a recorder skipping silence looks like a fault.
        if (st.recFiles)
            line += FormatW(L"  Recording%s, %d file%s so far.",
                            st.recSkipping ? L" paused below the silence threshold" : L"",
                            st.recFiles, st.recFiles == 1 ? L"" : L"s");
    }
    else
        line = L"Stopped. Press Command-R to run.";

    if (off) line += FormatW(L"  %zu of %zu blocks disabled.", off, s->blocks.size());
    if (s->autoRun) line += L"  Runs at startup.";
    else if (s->resumeRunning) line += L"  Resumes at startup if it was running.";
    return line;
}

// The times, under the state line in the same readout, which is a text view
// rather than a label so VoiceOver can walk it a line at a time. Left saying so
// when nothing is running: an empty box reads as a fault rather than as a
// session that is stopped.
static std::wstring SessionTimesText(int sessionId)
{
    Engine::Status st;
    if (!SessionRunning(sessionId) || !SessionStatus(sessionId, &st))
        return L"Not running.";

    std::wstring out = FormatW(L"Running for %s", DurationText(st.runSeconds).c_str());

    if (st.recFiles > 0)
    {
        // Recorded time is not running time: the silence gate can hold off for
        // most of a session, and the difference is the whole point of it.
        out += FormatW(L"\nRecorded %s into %d file%s",
                       DurationText(st.recSeconds).c_str(),
                       st.recFiles, st.recFiles == 1 ? L"" : L"s");
        if (st.recBytes > 0)
            out += FormatW(L"\nCurrent file %s", SizeText(st.recBytes).c_str());
        if (st.recSkipping)
            out += L"\nHolding off: the audio is below the silence threshold.";
    }

    // Anything a block wants to say for itself, one line each. A buffer that
    // has been rewound is the case this exists for: there is nothing else on
    // screen that would say so.
    for (const std::wstring& line : st.blockStatus)
        out += L"\n" + line;

    return out;
}

// What VoiceOver says for one row of the block list. The columns are there for
// the eye; read cell by cell they would be "Microphone, Input, ..." with the
// part that matters last, so the row is given one sentence of its own:
// "Microphone, Input Device, MacBook Pro Microphone, volume 100%, on".
static std::wstring RowLabel(const Block& b)
{
    std::wstring out = NameOf(b);
    const std::wstring type = PlainTypeName(b);
    if (!b.label.empty() && b.label != type) out += L", " + type;
    const std::wstring params = b.ParamSummary();
    if (!params.empty()) out += L", " + params;
    out += b.enabled ? L", on" : L", off";
    if (b.hotkey.Set()) out += L", hotkey " + HotkeyScopeText(b.hotkey);
    return out;
}

// ---------------------------------------------------------------------------
// The library tree's items
//
// What the outline shows, built fresh each time from BuildLibrary() so it and
// the add command cannot disagree about what a row is.
// ---------------------------------------------------------------------------

@interface FRLibNode : NSObject
@property (nonatomic, copy) NSString* title;
@property (nonatomic) NSInteger index;                 // into _library, or -1
@property (nonatomic, strong) NSMutableArray<FRLibNode*>* children;   // nil for a leaf
@end
@implementation FRLibNode
@end

// ---------------------------------------------------------------------------
// The two lists, which read their own keys
// ---------------------------------------------------------------------------

@interface FRSessionWindowController : NSWindowController <NSWindowDelegate,
    NSOutlineViewDataSource, NSOutlineViewDelegate,
    NSTableViewDataSource, NSTableViewDelegate, FRRemovalUndoTarget, FRMenuActions>
- (instancetype)initWithSession:(int)sessionId;
- (int)sessionId;
- (void)refresh;
- (void)focusBlocks;
- (void)libraryKey:(NSEvent*)e handled:(BOOL*)handled;
- (void)blockKey:(NSEvent*)e handled:(BOOL*)handled;
- (NSMenu*)libraryMenu;
- (NSMenu*)blockMenu;
@end

@interface FRLibraryOutline : NSOutlineView
@property (nonatomic, weak) FRSessionWindowController* owner;
@end

@interface FRBlockTable : NSTableView
@property (nonatomic, weak) FRSessionWindowController* owner;
@end

// A row of the block list, with the sentence VoiceOver reads for it.
@interface FRBlockRowView : NSTableRowView
@property (nonatomic, copy) NSString* spoken;
@end
@implementation FRBlockRowView
- (NSString*)accessibilityLabel { return _spoken ? _spoken : [super accessibilityLabel]; }
@end

static void PopUpAtSelection(NSMenu* m, NSTableView* v)
{
    const NSInteger row = v.selectedRow;
    NSRect r = row >= 0 ? [v rectOfRow:row] : v.visibleRect;
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(r) + 20, NSMaxY(r))
                         inView:v];
}

@implementation FRLibraryOutline
- (void)keyDown:(NSEvent*)e
{
    BOOL handled = NO;
    [_owner libraryKey:e handled:&handled];
    if (!handled) [super keyDown:e];
}

- (NSMenu*)menuForEvent:(NSEvent*)e
{
    const NSInteger row = [self rowAtPoint:[self convertPoint:e.locationInWindow fromView:nil]];
    if (row >= 0 && ![self isRowSelected:row])
        [self selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
          byExtendingSelection:NO];
    return [_owner libraryMenu];
}

// VoiceOver's "show menu" (VO-Shift-M) asks the element for its menu.
- (BOOL)accessibilityPerformShowMenu
{
    NSMenu* m = [_owner libraryMenu];
    if (!m) return NO;
    PopUpAtSelection(m, self);
    return YES;
}
@end

@implementation FRBlockTable
- (void)keyDown:(NSEvent*)e
{
    BOOL handled = NO;
    [_owner blockKey:e handled:&handled];
    if (!handled) [super keyDown:e];
}

- (NSMenu*)menuForEvent:(NSEvent*)e
{
    const NSInteger row = [self rowAtPoint:[self convertPoint:e.locationInWindow fromView:nil]];
    if (row >= 0 && ![self isRowSelected:row])
        [self selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
          byExtendingSelection:NO];
    return [_owner blockMenu];
}

- (BOOL)accessibilityPerformShowMenu
{
    NSMenu* m = [_owner blockMenu];
    if (!m) return NO;
    PopUpAtSelection(m, self);
    return YES;
}
@end

// The session window's own window class, for one key. Escape closes it from
// wherever the focus is - including the status readout, a text view that
// would otherwise keep Escape for completion and never pass it on.
@interface FRSessionNSWindow : FRWindow
@end
@implementation FRSessionNSWindow
- (void)sendEvent:(NSEvent*)e
{
    if (e.type == NSEventTypeKeyDown && e.keyCode == 53 &&
        !(e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                             NSEventModifierFlagControl | NSEventModifierFlagShift)))
    {
        [self cancelOperation:self];
        return;
    }
    [super sendEvent:e];
}
@end

// ---------------------------------------------------------------------------
// The window
// ---------------------------------------------------------------------------

@implementation FRSessionWindowController
{
    int _sessionId;
    FRLibraryOutline* _library;
    FRBlockTable* _blocks;
    FRReadout* _status;
    NSTimer* _timer;

    // What the tree's rows stand for. Rebuilt with the tree, and read by the
    // add command, so the two cannot disagree about what row 7 is.
    std::vector<LibraryItem> _libItems;
    std::wstring _pluginSignature;      // which plugins the library was built with
    NSMutableArray<FRLibNode*>* _libRoots;
    // Building the tree expands groups itself, and that sends the same
    // notification a person toggling one does. Reading the tree back halfway
    // through building it would see only the groups inserted so far and
    // conclude the rest are shut - which would then be saved over the real
    // setting.
    BOOL _buildingLibrary;

    // A copy of the blocks the table is drawing, taken at each refresh, so the
    // table never reads g_store between a change and the redraw that follows.
    std::vector<Block> _rows;

    // A one-off message ("Microphone pasted at position 2 of 5") that stands
    // in for the state line until the next real refresh. The times under it
    // go on updating regardless: a clock that stopped because a message is on
    // screen would be worse than useless.
    std::wstring _message;
}

- (instancetype)initWithSession:(int)sessionId
{
    FRSessionNSWindow* w = [[FRSessionNSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 900, 560)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                    backing:NSBackingStoreBuffered
                      defer:YES];
    if (!(self = [super initWithWindow:w])) return nil;

    _sessionId = sessionId;
    w.releasedWhenClosed = NO;
    w.escapeCloses = YES;
    w.removalUndo = self;
    w.delegate = self;
    w.contentMinSize = NSMakeSize(640, 400);
    [self buildContent];
    [self buildLibrary];
    return self;
}

- (int)sessionId { return _sessionId; }

// Library on the left, the pipeline on the right, the status readout across
// the bottom: the Windows dialog's layout, which is also the reading order -
// subviews are added, and the key view loop runs, in that order.
- (void)buildContent
{
    NSView* content = self.window.contentView;

    NSTextField* libLabel = [NSTextField labelWithString:@"Blocks library:"];
    _library = [[FRLibraryOutline alloc] initWithFrame:NSZeroRect];
    _library.owner = self;
    NSTableColumn* libCol = [[NSTableColumn alloc] initWithIdentifier:@"lib"];
    libCol.resizingMask = NSTableColumnAutoresizingMask;
    [_library addTableColumn:libCol];
    _library.outlineTableColumn = libCol;
    _library.headerView = nil;
    _library.dataSource = self;
    _library.delegate = self;
    _library.allowsMultipleSelection = NO;
    _library.allowsEmptySelection = YES;
    _library.style = NSTableViewStyleFullWidth;
    _library.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    _library.target = self;
    _library.doubleAction = @selector(libraryDoubleClicked:);
    _library.accessibilityLabel = @"Blocks library";
    NSScrollView* libScroll = [self scrollFor:_library];

    NSTextField* blkLabel = [NSTextField labelWithString:@"Session blocks, in pipeline order:"];
    _blocks = [[FRBlockTable alloc] initWithFrame:NSZeroRect];
    _blocks.owner = self;
    struct { NSString* ident; NSString* title; CGFloat width; } cols[] = {
        { @"name",   @"Block",      200 },
        { @"kind",   @"Kind",        60 },
        { @"params", @"Parameters", 280 },
        { @"hotkey", @"Hotkey",     110 },
    };
    for (const auto& c : cols)
    {
        NSTableColumn* col = [[NSTableColumn alloc] initWithIdentifier:c.ident];
        col.title = c.title;
        col.width = c.width;
        col.resizingMask = NSTableColumnUserResizingMask | NSTableColumnAutoresizingMask;
        [_blocks addTableColumn:col];
    }
    _blocks.dataSource = self;
    _blocks.delegate = self;
    _blocks.allowsMultipleSelection = NO;
    _blocks.allowsEmptySelection = YES;
    _blocks.style = NSTableViewStyleFullWidth;
    _blocks.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    _blocks.target = self;
    _blocks.doubleAction = @selector(blocksDoubleClicked:);
    _blocks.accessibilityLabel = @"Blocks";
    NSScrollView* blkScroll = [self scrollFor:_blocks];

    NSTextField* statusLabel = [NSTextField labelWithString:@"Status:"];
    _status = [[FRReadout alloc] initWithFrame:NSZeroRect];
    _status.textView.accessibilityLabel = @"Status";

    for (NSView* v in @[ libLabel, libScroll, blkLabel, blkScroll, statusLabel, _status ])
    {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:v];
    }

    const CGFloat m = 16, gap = 6;
    [NSLayoutConstraint activateConstraints:@[
        [libLabel.topAnchor constraintEqualToAnchor:content.topAnchor constant:m],
        [libLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:m],
        [libScroll.topAnchor constraintEqualToAnchor:libLabel.bottomAnchor constant:gap],
        [libScroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:m],
        [libScroll.widthAnchor constraintEqualToConstant:260],

        [blkLabel.topAnchor constraintEqualToAnchor:content.topAnchor constant:m],
        [blkLabel.leadingAnchor constraintEqualToAnchor:blkScroll.leadingAnchor],
        [blkScroll.topAnchor constraintEqualToAnchor:blkLabel.bottomAnchor constant:gap],
        [blkScroll.leadingAnchor constraintEqualToAnchor:libScroll.trailingAnchor constant:12],
        [blkScroll.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-m],
        [blkScroll.bottomAnchor constraintEqualToAnchor:libScroll.bottomAnchor],

        [statusLabel.topAnchor constraintEqualToAnchor:libScroll.bottomAnchor constant:12],
        [statusLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:m],
        [_status.topAnchor constraintEqualToAnchor:statusLabel.bottomAnchor constant:gap],
        [_status.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:m],
        [_status.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-m],
        [_status.heightAnchor constraintEqualToConstant:110],
        [_status.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-m],
    ]];

    // Tab and VoiceOver go library, blocks, status, and round again.
    self.window.autorecalculatesKeyViewLoop = NO;
    _library.nextKeyView = _blocks;
    _blocks.nextKeyView = _status.textView;
    _status.textView.nextKeyView = _library;
    self.window.initialFirstResponder = _blocks;
}

- (NSScrollView*)scrollFor:(NSTableView*)t
{
    NSScrollView* s = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    s.documentView = t;
    s.hasVerticalScroller = YES;
    s.borderType = NSBezelBorder;
    return s;
}

// ---- the blocks library ---------------------------------------------------

// Whether a group was left shut last time. Collapsed rather than expanded is
// what is stored, so a group that did not exist when the setting was written
// arrives open.
static bool LibraryGroupShut(const wchar_t* cat)
{
    for (const std::wstring& c : g_store.settings.libraryCollapsed)
        if (c == cat) return true;
    return false;
}

- (void)buildLibrary
{
    _buildingLibrary = YES;

    // The library is rebuilt every time, because half of it can change
    // without this window knowing: a plugin scan in Settings adds to the
    // external effects, and the tree has to pick that up.
    _libItems = BuildLibrary();
    _libRoots = [NSMutableArray array];
    _pluginSignature.clear();
    for (const PluginEntry& e : g_store.settings.plugins)
        _pluginSignature += e.Label() + e.path + L"\n";

    for (const wchar_t* cat : LibraryCategories())
    {
        FRLibNode* group = [FRLibNode new];
        group.title = NS(cat);
        group.index = -1;
        group.children = [NSMutableArray array];

        for (size_t i = 0; i < _libItems.size(); ++i)
        {
            if (_libItems[i].category != cat) continue;
            // A block this Mac cannot support is not shown at all. Offering
            // it and then refusing at run time would be worse.
            if (!BlockTypeAvailable(_libItems[i].typeId)) continue;
            FRLibNode* leaf = [FRLibNode new];
            leaf.title = NS(_libItems[i].name);
            leaf.index = (NSInteger)i;
            [group.children addObject:leaf];
        }

        // An empty group would read as a dead end. Saying why, and where to
        // go, is worth the one line it costs.
        if (group.children.count == 0 && wcscmp(cat, L"External Effects") == 0)
        {
            FRLibNode* leaf = [FRLibNode new];
            leaf.title = @"(no plugins found - add a folder in Settings and scan)";
            leaf.index = -1;
            [group.children addObject:leaf];
        }
        [_libRoots addObject:group];
    }

    [_library reloadData];
    std::vector<const wchar_t*> cats = LibraryCategories();
    for (NSUInteger i = 0; i < _libRoots.count && i < cats.size(); ++i)
        if (!LibraryGroupShut(cats[i])) [_library expandItem:_libRoots[i]];

    // Put the caret on the first group: for anybody reading the window aloud,
    // the first thing read should be the first thing in it.
    if (_library.numberOfRows > 0)
        [_library selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];

    _buildingLibrary = NO;
}

// Reads the groups back out of the tree and remembers which are shut, so the
// state survives closing the window.
- (void)rememberLibraryGroups
{
    if (_buildingLibrary) return;

    std::vector<std::wstring> shut;
    for (FRLibNode* g in _libRoots)
        if (![_library isItemExpanded:g]) shut.push_back(WS(g.title));

    if (shut == g_store.settings.libraryCollapsed) return;
    g_store.settings.libraryCollapsed = shut;
    std::wstring err;
    if (!g_store.Save(&err)) LogError(err);
}

- (NSInteger)outlineView:(NSOutlineView*)ov numberOfChildrenOfItem:(id)item
{
    if (!item) return (NSInteger)_libRoots.count;
    return (NSInteger)((FRLibNode*)item).children.count;
}

- (id)outlineView:(NSOutlineView*)ov child:(NSInteger)index ofItem:(id)item
{
    NSArray* kids = item ? ((FRLibNode*)item).children : _libRoots;
    return kids[(NSUInteger)index];
}

- (BOOL)outlineView:(NSOutlineView*)ov isItemExpandable:(id)item
{
    return ((FRLibNode*)item).children != nil;
}

- (NSView*)outlineView:(NSOutlineView*)ov viewForTableColumn:(NSTableColumn*)col item:(id)item
{
    return [self textCell:ov text:((FRLibNode*)item).title];
}

// Typing a name jumps to it, in both lists.
- (NSString*)outlineView:(NSOutlineView*)ov typeSelectStringForTableColumn:(NSTableColumn*)col
                    item:(id)item
{
    return ((FRLibNode*)item).title;
}

- (void)outlineViewItemDidExpand:(NSNotification*)n { [self rememberLibraryGroups]; }
- (void)outlineViewItemDidCollapse:(NSNotification*)n { [self rememberLibraryGroups]; }

- (NSTableCellView*)textCell:(NSTableView*)tv text:(NSString*)text
{
    NSTableCellView* cell = [tv makeViewWithIdentifier:@"text" owner:self];
    if (!cell)
    {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = @"text";
        NSTextField* tf = [NSTextField labelWithString:@""];
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    cell.textField.stringValue = text ? text : @"";
    return cell;
}

- (void)libraryDoubleClicked:(id)sender
{
    if (_library.clickedRow >= 0) [self addBlock:sender];
}

- (void)libraryKey:(NSEvent*)e handled:(BOOL*)handled
{
    NSString* chars = e.charactersIgnoringModifiers;
    const unichar c = chars.length ? [chars characterAtIndex:0] : 0;
    const NSEventModifierFlags mods = e.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagOption |
         NSEventModifierFlagControl | NSEventModifierFlagShift);

    if (mods == 0 && (c == '\r' || c == 3))
    {
        [self addBlock:self];
        *handled = YES;
    }
    else if (mods == NSEventModifierFlagShift && c == NSF10FunctionKey)
    {
        *handled = [_library accessibilityPerformShowMenu];
    }
}

// ---- the block list -------------------------------------------------------

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tv
{
    return (NSInteger)_rows.size();
}

- (NSView*)tableView:(NSTableView*)tv viewForTableColumn:(NSTableColumn*)col row:(NSInteger)row
{
    if (row < 0 || (size_t)row >= _rows.size()) return nil;
    const Block& b = _rows[(size_t)row];
    NSString* ident = col.identifier;

    if ([ident isEqualToString:@"name"])
    {
        // The enabled flag is a real checkbox, as the Windows list's was, so a
        // click toggles it; Space is read by the list itself.
        NSButton* box = [tv makeViewWithIdentifier:@"check" owner:self];
        if (!box)
        {
            box = [NSButton checkboxWithTitle:@"" target:self action:@selector(boxClicked:)];
            box.identifier = @"check";
            box.lineBreakMode = NSLineBreakByTruncatingTail;
            box.refusesFirstResponder = YES;
        }
        box.title = NS(b.TypeName());
        box.tag = row;
        box.state = b.enabled ? NSControlStateValueOn : NSControlStateValueOff;
        return box;
    }
    if ([ident isEqualToString:@"kind"])   return [self textCell:tv text:NS(KindName(b.Kind()))];
    if ([ident isEqualToString:@"params"]) return [self textCell:tv text:NS(b.ParamSummary())];
    return [self textCell:tv text:b.hotkey.Set() ? NS(HotkeyScopeText(b.hotkey)) : @""];
}

- (NSTableRowView*)tableView:(NSTableView*)tv rowViewForRow:(NSInteger)row
{
    if (tv != _blocks) return nil;
    return [[FRBlockRowView alloc] initWithFrame:NSZeroRect];
}

- (void)tableView:(NSTableView*)tv didAddRowView:(NSTableRowView*)rowView forRow:(NSInteger)row
{
    if (tv != _blocks || ![rowView isKindOfClass:[FRBlockRowView class]]) return;
    if (row >= 0 && (size_t)row < _rows.size())
        ((FRBlockRowView*)rowView).spoken = NS(RowLabel(_rows[(size_t)row]));
}

- (NSString*)tableView:(NSTableView*)tv typeSelectStringForTableColumn:(NSTableColumn*)col
                   row:(NSInteger)row
{
    if (row < 0 || (size_t)row >= _rows.size()) return nil;
    return [col.identifier isEqualToString:@"name"] ? NS(_rows[(size_t)row].TypeName()) : nil;
}

- (void)boxClicked:(NSButton*)box
{
    [self setBlock:(int)box.tag enabled:box.state == NSControlStateValueOn];
}

- (void)blocksDoubleClicked:(id)sender
{
    if (_blocks.clickedRow >= 0) [self editBlock:sender];
}

// Return, Space, Delete and Shift-F10 are the list's own. The rest are the
// menu's key equivalents, read here as well so the list keeps them even where
// the menu bar does not offer them - a menu that has the key takes it first,
// so nothing is done twice.
- (void)blockKey:(NSEvent*)e handled:(BOOL*)handled
{
    NSString* chars = e.charactersIgnoringModifiers;
    const unichar c = chars.length ? [chars characterAtIndex:0] : 0;
    const NSEventModifierFlags mods = e.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagOption |
         NSEventModifierFlagControl | NSEventModifierFlagShift);

    *handled = YES;
    if (mods == 0 && (c == '\r' || c == 3))                      [self editBlock:self];
    else if (mods == 0 && c == ' ')                              [self toggleBlockEnabled:self];
    else if (mods == 0 && (c == NSDeleteCharacter || c == NSDeleteFunctionKey ||
                           c == NSBackspaceCharacter))           [self delete:self];
    else if (mods == 0 && c == NSF2FunctionKey)                  [self renameItem:self];
    else if (mods == NSEventModifierFlagShift && c == NSF10FunctionKey)
        *handled = [_blocks accessibilityPerformShowMenu];
    else if (mods == NSEventModifierFlagCommand && c == NSUpArrowFunctionKey)   [self moveBlockUp:self];
    else if (mods == NSEventModifierFlagCommand && c == NSDownArrowFunctionKey) [self moveBlockDown:self];
    else if (mods == NSEventModifierFlagOption && c == NSUpArrowFunctionKey)    [self volumeUp:self];
    else if (mods == NSEventModifierFlagOption && c == NSDownArrowFunctionKey)  [self volumeDown:self];
    else *handled = NO;
}

- (int)selectedBlock
{
    return (int)_blocks.selectedRow;
}

- (void)selectBlock:(int)i
{
    const int count = (int)_blocks.numberOfRows;
    if (count == 0) return;
    if (i < 0) i = 0;
    if (i >= count) i = count - 1;
    [_blocks selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)i]
         byExtendingSelection:NO];
    [_blocks scrollRowToVisible:i];
}

- (void)focusBlocks
{
    [self.window makeFirstResponder:_blocks];
}

// ---- refreshing -----------------------------------------------------------

- (void)refresh
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;

    self.window.title = NS(s->name);

    const int keep = [self selectedBlock];
    _rows = s->blocks;
    [_blocks reloadData];
    [self selectBlock:keep < 0 ? 0 : keep];

    _message.clear();
    [self updateStatus];
}

// The state line, or a message standing in for it, and the times under it.
// FRReadout only touches the view when the words have changed, so nothing is
// announced twice for saying the same thing.
- (void)updateStatus
{
    std::wstring text = _message.empty() ? SessionStateLine(_sessionId) : _message;
    text += L"\n" + SessionTimesText(_sessionId);
    [_status setText:NS(text)];
}

// What a command did. Written last, so the session state line a commit has
// just put up does not overwrite it, and spoken, because there is nothing else
// on screen that would say a block had been copied.
- (void)say:(const std::wstring&)text
{
    _message = text;
    [self updateStatus];
    Announce(NS(text));
}

- (void)startTimer
{
    if (_timer) return;
    __weak FRSessionWindowController* weakSelf = self;
    _timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer*) {
        [weakSelf updateStatus];
    }];
    // Common modes, so the clock keeps going while a menu is open or a
    // question is up over this window - and while a slider in a parameters
    // window is being held, which is exactly when somebody is listening to it.
    [[NSRunLoop currentRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
}

// ---- closing --------------------------------------------------------------

// A plugin scan in Settings changes the External Effects group, and Settings
// is a modal dialog over this window, so coming back to the front is when to
// look. Rebuilt only when the plugin list really changed, so VoiceOver is not
// thrown off the library every time the window is switched to.
- (void)windowDidBecomeKey:(NSNotification*)n
{
    std::wstring sig;
    for (const PluginEntry& e : g_store.settings.plugins) sig += e.Label() + e.path + L"\n";
    if (sig == _pluginSignature) return;
    _pluginSignature = sig;
    if (_libItems.empty()) return;          // not built yet; init will do it
    [self buildLibrary];
}

- (void)windowWillClose:(NSNotification*)n
{
    [_timer invalidate];
    _timer = nil;

    // The block windows belong to this one, and go with it. First, so that a
    // change still pending in one of them is written before the save below.
    CloseBlockParams(_sessionId);

    // The map holds the only strong reference, and the controller owns the
    // window, which is still in the middle of closing. So the last reference
    // is let go of on the next turn of the run loop rather than here.
    FRSessionWindowController* keep = self;
    g_windows.erase(_sessionId);
    dispatch_async(dispatch_get_main_queue(), ^{ (void)keep; });

    std::wstring err;
    if (!g_store.Save(&err)) ErrorBox(nullptr, err);
    RefreshMainList();
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

// Every edit takes the same path: persist it, push it into the running graph
// if there is one, then redraw. Nothing here needs the session to be stopped.
- (void)commit
{
    // Any edit other than an undo or a redo makes a redo meaningless, the
    // positions it holds being positions in the list as it was. The undo side
    // is deliberately kept: "I deleted a block, did some other work, and now I
    // want it back" is the whole reason for having this.
    if (!g_undoing) g_blockUndo[_sessionId].ClearRedo();

    SaveStore(self.window);              // which also re-registers the hotkeys
    ApplyLiveEdit(self.window, _sessionId);
    RefreshSessionWindow(_sessionId);
    RefreshMainList();
}

// The selected block of this window's session, or null. Looked up afresh.
- (Block*)selectedBlockIn:(Session**)out index:(int*)index
{
    Session* s = g_store.ById(_sessionId);
    if (out) *out = s;
    const int i = [self selectedBlock];
    if (index) *index = i;
    if (!s || i < 0 || (size_t)i >= s->blocks.size()) return nullptr;
    return &s->blocks[(size_t)i];
}

- (IBAction)addBlock:(id)sender
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;

    const NSInteger row = _library.selectedRow;
    FRLibNode* node = row >= 0 ? [_library itemAtRow:row] : nil;
    if (!node) return;
    if (node.index < 0)
    {
        // A category was selected; open or shut it instead of adding.
        // Remembering it is the expand notification's job, which catches the
        // arrow keys too.
        if (node.children)
        {
            if ([_library isItemExpanded:node]) [_library collapseItem:node];
            else                                [_library expandItem:node];
        }
        return;
    }
    if ((size_t)node.index >= _libItems.size()) return;
    const LibraryItem t = _libItems[(size_t)node.index];

    Block b;
    InitBlockFrom(b, t);

    // On the end, as on Windows: a pipeline is usually built top to bottom,
    // and the end is where the next block of that build goes. Command-Up
    // moves it from there; a paste is the way to put one somewhere else.
    const size_t at = s->blocks.size();
    s->blocks.insert(s->blocks.begin() + (long)at, b);
    const size_t count = s->blocks.size();
    [self commit];

    // Focus stays on the library so several blocks can be added in a row.
    [self selectBlock:(int)at];
    [self say:FormatW(L"Added %s at position %zu of %zu.",
                      t.name.c_str(), at + 1, count)];
}

- (IBAction)editBlock:(id)sender
{
    Session* s = nullptr;
    if (![self selectedBlockIn:&s index:nullptr]) return;

    // A block that somehow has no uid of its own - or shares one - is given
    // one now, since the window about to open finds its block by nothing else.
    AssignBlockUids(*s);
    Block* b = [self selectedBlockIn:nullptr index:nullptr];
    if (!b) return;

    // Opens the block's window, or brings it forward if it is already open,
    // and returns at once: the window applies its own changes as they are
    // made, so there is nothing to write back here.
    OpenBlockParams(self.window, _sessionId, b->uid);
}

// Space in the list, the checkbox, or the Enabled menu item: bypass the block
// without removing it from the pipeline.
- (void)setBlock:(int)i enabled:(bool)on
{
    Session* s = g_store.ById(_sessionId);
    if (!s || i < 0 || (size_t)i >= s->blocks.size()) return;
    if (s->blocks[(size_t)i].enabled == on) return;

    s->blocks[(size_t)i].enabled = on;
    const std::wstring name = NameOf(s->blocks[(size_t)i]);
    [self commit];
    [self selectBlock:i];
    // The Windows list's checkbox announced its own state; a redrawn table
    // does not, so it is said.
    [self say:FormatW(L"%s %s.", name.c_str(), on ? L"on" : L"off")];
}

- (IBAction)toggleBlockEnabled:(id)sender
{
    int i = -1;
    Block* b = [self selectedBlockIn:nullptr index:&i];
    if (!b) return;
    [self setBlock:i enabled:!b->enabled];
}

// A name of the user's own for one block. Two Gain blocks in a session are
// otherwise told apart only by where they sit in the list, which is a poor way
// to find the one you meant. Clearing the name puts the block type back.
- (IBAction)renameItem:(id)sender
{
    int i = -1;
    Block* b = [self selectedBlockIn:nullptr index:&i];
    if (!b) return;

    // Starts from whatever it is called now, so renaming a block that has
    // never been named begins from its type rather than from nothing.
    std::wstring name = NameOf(*b);
    const std::wstring type = PlainTypeName(*b);
    if (!PromptForName(self.window, @"Rename Block",
                       @"Block name (leave empty for the block type):", name,
                       true))
        return;

    b = [self selectedBlockIn:nullptr index:nullptr];
    if (!b) return;
    name = Trim(name);
    // Typing the type's own name back in is the same as not naming it.
    if (name == type) name.clear();
    b->label = name;

    [self commit];
    [self selectBlock:i];
    [self say:name.empty()
                  ? FormatW(L"Block name cleared. It is a %s.", type.c_str())
                  : FormatW(L"Block renamed to %s.", name.c_str())];
}

// A hotkey that switches this block on and off, from anywhere or from here.
- (IBAction)editBlockHotkey:(id)sender
{
    Session* s = nullptr;
    int i = -1;
    Block* b = [self selectedBlockIn:&s index:&i];
    if (!b) return;

    Hotkey want = b->hotkey;
    const std::wstring what = FormatW(L"the %s block in %s",
                                      b->TypeName().c_str(), s->name.c_str());
    if (!EditHotkey(self.window, what, want, HF_BLOCK)) return;

    b = [self selectedBlockIn:nullptr index:nullptr];
    if (!b) return;
    b->hotkey = want;
    [self commit];
    [self selectBlock:i];
}

// The hotkeys for this block's actions. Only some blocks have any, and the
// menu item is greyed for the rest rather than opening an empty dialog.
- (IBAction)editActionHotkeys:(id)sender
{
    int i = -1;
    Block* b = [self selectedBlockIn:nullptr index:&i];
    if (!b || BlockActionsFor(b->typeId).empty()) return;

    Block edited = *b;
    if (!EditBlockActions(self.window, edited)) return;

    b = [self selectedBlockIn:nullptr index:nullptr];
    if (!b) return;
    *b = edited;
    [self commit];
    [self selectBlock:i];
}

// Block > Remove Block: always the block, wherever the focus is.
- (IBAction)removeBlock:(id)sender
{
    [self delete:sender];
}

// The Delete key, and Edit > Delete unless a text field has the focus and
// takes it first.
- (IBAction)delete:(id)sender
{
    Session* s = nullptr;
    int i = -1;
    if (![self selectedBlockIn:&s index:&i]) return;

    RecordRemoval(*s, (size_t)i, L"removing");
    const std::wstring name = NameOf(s->blocks[(size_t)i]);
    s->blocks.erase(s->blocks.begin() + i);
    const size_t count = s->blocks.size();
    [self commit];
    [self selectBlock:i];
    [self say:FormatW(L"%s removed. %zu block%s left. Command-Z puts it back.",
                      name.c_str(), count, count == 1 ? L"" : L"s")];
}

// Option-Up / Option-Down: nudge the selected block's volume without opening
// its parameters. Command is already taken by reordering, so Option is the
// free modifier, and the step is coarse enough to be worth a keystroke.
- (void)nudgeVolume:(int)delta
{
    int i = -1;
    Block* b = [self selectedBlockIn:nullptr index:&i];
    if (!b) return;

    // Not every block has a volume: an effect's strength is its own control,
    // and saying so is better than silently doing nothing.
    if (b->Kind() == BlockKind::Effect && b->typeId != BT_EFFECT_GAIN)
    {
        [self say:FormatW(L"%s has no volume. Press Return to edit it.",
                          b->TypeName().c_str())];
        return;
    }

    int v = b->volumePct + delta;
    if (v < 0) v = 0;
    if (v > 150) v = 150;
    if (v == b->volumePct)
    {
        [self say:FormatW(L"%s volume %d%%, already at the %s.",
                          b->TypeName().c_str(), v,
                          delta > 0 ? L"maximum" : L"minimum")];
        return;
    }
    b->volumePct = v;
    const std::wstring name = b->TypeName();

    [self commit];
    [self selectBlock:i];
    [self say:FormatW(L"%s volume %d%%.", name.c_str(), v)];
}

- (IBAction)volumeUp:(id)sender   { [self nudgeVolume:+5]; }
- (IBAction)volumeDown:(id)sender { [self nudgeVolume:-5]; }

- (void)moveBlock:(int)delta
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;

    const int i = [self selectedBlock];
    const int j = i + delta;
    if (i < 0 || (size_t)i >= s->blocks.size()) return;
    if (j < 0 || (size_t)j >= s->blocks.size()) return;

    std::swap(s->blocks[(size_t)i], s->blocks[(size_t)j]);
    [self commit];
    [self focusBlocks];
    [self selectBlock:j];
}

- (IBAction)moveBlockUp:(id)sender   { [self moveBlock:-1]; }
- (IBAction)moveBlockDown:(id)sender { [self moveBlock:+1]; }

// ---- cut, copy and paste --------------------------------------------------
//
// The standard cut:, copy: and paste: on purpose: a text view with the focus
// answers them itself, so Command-C in the status readout copies its text and
// in the block list copies the block - and the items on the block's own
// context menu are aimed here directly, so they always mean the block.

- (void)copyBlock:(bool)cut
{
    Session* s = nullptr;
    int i = -1;
    if (![self selectedBlockIn:&s index:&i])
    {
        [self say:L"No block is selected."];
        return;
    }

    g_clip = s->blocks[(size_t)i];
    g_clipHas = true;
    const std::wstring name = NameOf(g_clip);

    if (!cut)
    {
        [self say:FormatW(L"%s copied. Command-V pastes it below the selected "
                          L"block, Shift-Command-V above it.", name.c_str())];
        return;
    }

    // A cut takes a block out of the list, so it is a removal like any other.
    // The clipboard is not the same promise: one more cut and what was there
    // is gone, while the undo stack keeps twenty.
    RecordRemoval(*s, (size_t)i, L"cutting");
    s->blocks.erase(s->blocks.begin() + i);
    [self commit];
    [self selectBlock:i];
    [self say:FormatW(L"%s cut. Command-V pastes it below the selected "
                      L"block, Shift-Command-V above it.", name.c_str())];
}

- (IBAction)cut:(id)sender  { [self copyBlock:true]; }
- (IBAction)copy:(id)sender { [self copyBlock:false]; }

- (void)pasteBlock:(bool)above
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;

    if (!g_clipHas)
    {
        [self say:L"Nothing has been copied. Select a block and press "
                  L"Command-C or Command-X first."];
        return;
    }

    Block b = g_clip;
    // A paste is a new block, even when it is the one that was cut: it is not
    // the block any open parameters window is editing.
    b.uid = NewBlockUid();
    const int cleared = ClearClashingHotkeys(*s, b);
    const std::wstring name = NameOf(b);

    // With nothing selected a paste goes on the end, which is where a block
    // added with nothing selected goes too.
    const size_t at = PasteIndexFor(s->blocks.size(), [self selectedBlock], above);

    s->blocks.insert(s->blocks.begin() + (long)at, b);
    const size_t count = s->blocks.size();
    [self commit];
    [self focusBlocks];
    [self selectBlock:(int)at];

    [self say:FormatW(L"%s pasted at position %zu of %zu.", name.c_str(), at + 1, count)
              + ClearedText(cleared)];
}

- (IBAction)paste:(id)sender      { [self pasteBlock:false]; }
- (IBAction)pasteAbove:(id)sender { [self pasteBlock:true]; }

// ---------------------------------------------------------------------------
// Undoing a removed block
//
// It comes back whole - its parameters, its plugin's values, its hotkeys - at
// the place it was taken from. The position is clamped rather than trusted:
// undoing removals in the reverse of the order they happened walks the list
// back through the states it was actually in, but an edit of another kind in
// between can leave a deeper position stale, and landing a block one row out
// is far better than refusing to give it back. The status line says where it
// actually went, so one row out is one row you were told about.
//
// A hotkey the session has given to another block since is cleared, by the
// same rule a paste follows: two blocks answering to one key is not a state
// worth restoring into.
// ---------------------------------------------------------------------------

- (NSString*)removalUndoTitle
{
    auto it = g_blockUndo.find(_sessionId);
    return it == g_blockUndo.end() ? nil : UndoTitle(L"Undo", it->second.UndoWhat());
}

- (NSString*)removalRedoTitle
{
    auto it = g_blockUndo.find(_sessionId);
    return it == g_blockUndo.end() ? nil : UndoTitle(L"Redo", it->second.RedoWhat());
}

- (void)undoRemoval
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;

    Removal r;
    if (!g_blockUndo[_sessionId].PopUndo(r))
    {
        [self say:L"There is nothing to undo in this session."];
        return;
    }

    const int cleared = ClearClashingHotkeys(*s, r.block);

    const size_t at = r.at <= s->blocks.size() ? r.at : s->blocks.size();
    r.at = at;              // what a redo will take away again
    s->blocks.insert(s->blocks.begin() + (long)at, r.block);
    const size_t count = s->blocks.size();

    g_undoing = true;
    [self commit];
    g_undoing = false;
    [self focusBlocks];
    [self selectBlock:(int)at];

    [self say:FormatW(L"%s restored at position %zu of %zu.", r.name.c_str(), at + 1, count)
              + ClearedText(cleared)];

    g_blockUndo[_sessionId].PushRedo(std::move(r));
}

- (void)redoRemoval
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;

    Removal r;
    if (!g_blockUndo[_sessionId].PopRedo(r))
    {
        [self say:L"There is nothing to redo in this session."];
        return;
    }

    if (r.at < s->blocks.size())
    {
        s->blocks.erase(s->blocks.begin() + (long)r.at);
        g_undoing = true;
        [self commit];
        g_undoing = false;
        [self focusBlocks];
        [self selectBlock:(int)r.at];
        [self say:FormatW(L"%s removed again.", r.name.c_str())];
    }

    g_blockUndo[_sessionId].PushUndo(std::move(r));
}

// ---- the session ----------------------------------------------------------

- (void)run
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;

    for (const Block& b : s->blocks)
    {
        if (!b.IsConfigured())
        {
            ErrorBox((__bridge WindowHandle)self.window,
                     FormatW(L"The %s block has no application selected. "
                             L"Press Return on it to set its parameters.",
                             b.TypeName().c_str()));
            return;
        }
    }
    StartSession(self.window, _sessionId);
}

// Command-R: run this session, or stop it if it is already running.
- (IBAction)runStopSession:(id)sender
{
    if (SessionRunning(_sessionId)) StopSession(_sessionId);
    else                            [self run];
    RefreshSessionWindow(_sessionId);
}

// The same per-session flag the main window exposes, so it can be set from
// wherever the session is being worked on.
- (IBAction)toggleRunAtStartup:(id)sender
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;
    s->autoRun = !s->autoRun;
    if (s->autoRun) s->resumeRunning = false;    // "always" says it all
    SaveStore(self.window);
    RefreshSessionWindow(_sessionId);
    RefreshMainList();
}

// Started at launch only if it was running when FastRoute last quit.
- (IBAction)toggleResumeAtStartup:(id)sender
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;
    s->resumeRunning = !s->resumeRunning;
    if (s->resumeRunning) s->autoRun = false;
    SaveStore(self.window);
    RefreshSessionWindow(_sessionId);
    RefreshMainList();
}

- (IBAction)editSessionHotkey:(id)sender
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;

    Hotkey want = s->hotkey;
    if (!EditHotkey(self.window, FormatW(L"running the session %s", s->name.c_str()),
                    want, HF_SESSION))
        return;

    s = g_store.ById(_sessionId);
    if (!s) return;
    s->hotkey = want;
    SaveStore(self.window);              // which also re-registers everything
    RefreshMainList();
    RefreshSessionWindow(_sessionId);
}

// The session this window is showing, not whatever the main window happens
// to have selected.
- (IBAction)exportSession:(id)sender
{
    Session* s = g_store.ById(_sessionId);
    if (!s) return;
    const Session copy = *s;
    ExportSession(self.window, copy);
}

// The selected block, so that a session with several recorders opens the one
// being looked at rather than always the first.
- (IBAction)openRecordFolder:(id)sender
{
    OpenRecordFolder(self.window, _sessionId, [self selectedBlock]);
}

// ---- menus ----------------------------------------------------------------

- (BOOL)validateMenuItem:(NSMenuItem*)item
{
    const SEL a = item.action;
    Session* s = g_store.ById(_sessionId);
    if (!s) return NO;

    const int i = [self selectedBlock];
    const bool has = i >= 0 && (size_t)i < s->blocks.size();
    const Block* b = has ? &s->blocks[(size_t)i] : nullptr;

    if (a == @selector(runStopSession:))
    {
        item.title = SessionRunning(_sessionId) ? @"Stop Session" : @"Run Session";
        return YES;
    }
    if (a == @selector(toggleRunAtStartup:))
    {
        item.state = s->autoRun ? NSControlStateValueOn : NSControlStateValueOff;
        return YES;
    }
    if (a == @selector(toggleResumeAtStartup:))
    {
        item.state = s->resumeRunning ? NSControlStateValueOn : NSControlStateValueOff;
        return YES;
    }
    if (a == @selector(toggleBlockEnabled:))
    {
        item.state = (b && b->enabled) ? NSControlStateValueOn : NSControlStateValueOff;
        return has;
    }
    if (a == @selector(addBlock:))
        return _library.selectedRow >= 0;
    if (a == @selector(editBlock:) || a == @selector(renameItem:) ||
        a == @selector(editBlockHotkey:) || a == @selector(delete:) ||
        a == @selector(removeBlock:) || a == @selector(cut:) || a == @selector(copy:))
        return has;
    // Command-Up/Down and Option-Up/Down mean the block only while the block
    // list has the focus. Anywhere else they are what the focused control
    // makes of them: in the status field they move the caret by paragraph and
    // to the ends, which is how somebody reads it with VoiceOver - and a menu
    // key equivalent is matched before the field could see them.
    const bool inList = self.window.firstResponder == _blocks;
    if (a == @selector(volumeUp:) || a == @selector(volumeDown:))
        return has && inList;
    if (a == @selector(moveBlockUp:))
        return has && inList && i > 0;
    if (a == @selector(moveBlockDown:))
        return has && inList && (size_t)(i + 1) < s->blocks.size();
    // Most blocks have no actions, so the item is there but dead rather than
    // appearing and disappearing as the selection moves.
    if (a == @selector(editActionHotkeys:))
        return has && !BlockActionsFor(b->typeId).empty();
    // Pasting needs something copied, but not a selection: with none it goes
    // on the end.
    if (a == @selector(paste:) || a == @selector(pasteAbove:))
        return g_clipHas;
    if (a == @selector(exportSession:) || a == @selector(openRecordFolder:) ||
        a == @selector(editSessionHotkey:))
        return YES;
    return [self respondsToSelector:a];
}

- (NSMenuItem*)item:(NSMenu*)m title:(NSString*)title action:(SEL)action
                key:(NSString*)key mods:(NSEventModifierFlags)mods
{
    NSMenuItem* it = [[NSMenuItem alloc] initWithTitle:title action:action
                                         keyEquivalent:key ? key : @""];
    it.keyEquivalentModifierMask = mods;
    it.target = self;
    [m addItem:it];
    return it;
}

static NSString* KeyChar(unichar c) { return [NSString stringWithCharacters:&c length:1]; }

- (void)addSessionItems:(NSMenu*)m
{
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand;
    [m addItem:[NSMenuItem separatorItem]];
    [self item:m title:@"Run Session" action:@selector(runStopSession:) key:@"r" mods:cmd];
    [self item:m title:@"Run at Startup" action:@selector(toggleRunAtStartup:) key:nil mods:0];
    [self item:m title:@"Resume at Startup If It Was Running"
        action:@selector(toggleResumeAtStartup:) key:nil mods:0];
    [self item:m title:@"Session Hotkey..." action:@selector(editSessionHotkey:) key:nil mods:0];
    [m addItem:[NSMenuItem separatorItem]];
    [self item:m title:@"Open Recording Folder" action:@selector(openRecordFolder:)
           key:@"o" mods:cmd | NSEventModifierFlagShift];
}

// The block's context menu: right click, Shift-F10, or VO-Shift-M. Its items
// are aimed at this window rather than at the first responder, so they always
// mean the block, whatever has the focus.
- (NSMenu*)blockMenu
{
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand;
    const NSEventModifierFlags opt = NSEventModifierFlagOption;
    NSMenu* m = [[NSMenu alloc] initWithTitle:@"Block"];
    // Return, Space and Delete are the list's keys, not key equivalents: on
    // an open menu they would fight the menu's own Return and Space.
    [self item:m title:@"Edit Parameters..." action:@selector(editBlock:) key:nil mods:0];
    [self item:m title:@"Rename..." action:@selector(renameItem:)
           key:KeyChar(NSF2FunctionKey) mods:0];
    [self item:m title:@"Enabled" action:@selector(toggleBlockEnabled:) key:nil mods:0];
    [self item:m title:@"Remove" action:@selector(delete:) key:nil mods:0];
    [m addItem:[NSMenuItem separatorItem]];
    [self item:m title:@"Cut" action:@selector(cut:) key:@"x" mods:cmd];
    [self item:m title:@"Copy" action:@selector(copy:) key:@"c" mods:cmd];
    [self item:m title:@"Paste" action:@selector(paste:) key:@"v" mods:cmd];
    [self item:m title:@"Paste Above" action:@selector(pasteAbove:)
           key:@"v" mods:cmd | NSEventModifierFlagShift];
    [m addItem:[NSMenuItem separatorItem]];
    [self item:m title:@"Move Up" action:@selector(moveBlockUp:)
           key:KeyChar(NSUpArrowFunctionKey) mods:cmd];
    [self item:m title:@"Move Down" action:@selector(moveBlockDown:)
           key:KeyChar(NSDownArrowFunctionKey) mods:cmd];
    [self item:m title:@"Volume Up" action:@selector(volumeUp:)
           key:KeyChar(NSUpArrowFunctionKey) mods:opt];
    [self item:m title:@"Volume Down" action:@selector(volumeDown:)
           key:KeyChar(NSDownArrowFunctionKey) mods:opt];
    [m addItem:[NSMenuItem separatorItem]];
    [self item:m title:@"Hotkey..." action:@selector(editBlockHotkey:) key:nil mods:0];
    [self item:m title:@"Action Hotkeys..." action:@selector(editActionHotkeys:) key:nil mods:0];
    [self addSessionItems:m];
    return m;
}

- (NSMenu*)libraryMenu
{
    NSMenu* m = [[NSMenu alloc] initWithTitle:@"Library"];
    [self item:m title:@"Add to Session" action:@selector(addBlock:) key:nil mods:0];
    [self addSessionItems:m];
    return m;
}
@end

// ---------------------------------------------------------------------------
// The contract in app.h
// ---------------------------------------------------------------------------

NSWindow* SessionWindowFor(int sessionId)
{
    auto it = g_windows.find(sessionId);
    return it == g_windows.end() ? nil : it->second.window;
}

int SessionWindowIdFor(NSWindow* w)
{
    if (!w) return 0;
    for (auto& kv : g_windows) if (kv.second.window == w) return kv.first;
    return 0;
}

void SetSessionWindowsVisible(bool show)
{
    for (auto& kv : g_windows)
    {
        if (show) [kv.second.window orderFront:nil];
        else      [kv.second.window orderOut:nil];
    }
}

void CloseSessionWindow(int sessionId)
{
    auto it = g_windows.find(sessionId);
    if (it == g_windows.end()) return;
    FRSessionWindowController* c = it->second;
    [c.window close];                   // windowWillClose takes it out of the map
    g_windows.erase(sessionId);
}

void CloseAllSessionWindows()
{
    std::map<int, FRSessionWindowController*> copy = g_windows;
    for (auto& kv : copy) [kv.second.window close];
    g_windows.clear();
}

void RefreshSessionWindow(int sessionId)
{
    // Whatever changed may have been a block with its parameters open: gone,
    // renamed, or switched off by its hotkey.
    SyncBlockParams(sessionId);

    auto it = g_windows.find(sessionId);
    if (it == g_windows.end()) return;
    [it->second refresh];
}

void OpenSessionWindow(int sessionId)
{
    auto it = g_windows.find(sessionId);
    if (it != g_windows.end())
    {
        [NSApp activateIgnoringOtherApps:YES];
        [it->second.window makeKeyAndOrderFront:nil];
        [it->second focusBlocks];
        return;
    }
    if (!g_store.ById(sessionId)) return;

    FRSessionWindowController* c = [[FRSessionWindowController alloc] initWithSession:sessionId];
    if (!c)
    {
        ErrorBox((__bridge WindowHandle)MainWindow(),
                 L"The session window could not be created.");
        return;
    }
    g_windows[sessionId] = c;
    [c refresh];
    [c startTimer];

    // Each session window opens a little down and to the right of the last,
    // so two of them are never exactly on top of each other.
    static NSPoint cascade = NSZeroPoint;
    if (NSEqualPoints(cascade, NSZeroPoint)) [c.window center];
    cascade = [c.window cascadeTopLeftFromPoint:cascade];

    [NSApp activateIgnoringOtherApps:YES];
    [c.window makeKeyAndOrderFront:nil];
    [c focusBlocks];
}
