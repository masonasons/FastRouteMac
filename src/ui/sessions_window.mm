// ---------------------------------------------------------------------------
// The main window: the Sessions and Schedule tabs
//
// The Windows build's ui_sessions.cpp. Two pages under a tab control - the
// sessions, with the running clock beneath them, and the schedule - which
// reads the same to VoiceOver as it did to a Windows screen reader: the tab
// control, then the list that belongs to it.
//
// Every command here works on the selected row by index into g_store, which
// is kept sorted by name. The list and the document are the same order, so no
// command can disagree with what is on screen about which row is which.
// ---------------------------------------------------------------------------
#include "app.h"
#include "controls.h"
#include <algorithm>

@class FRMainController;
static FRMainController* g_main = nil;

// The sessions and the schedule are separate tables with separate meanings
// for Return and Delete, so the keys are handed to the controller with the
// table that had them.
@interface FRKeyTable : NSTableView
@property (nonatomic, copy) void (^onActivate)(void);
@property (nonatomic, copy) void (^onDelete)(void);
@property (nonatomic, copy) NSMenu* (^menuForRow)(NSInteger row);
@end

@implementation FRKeyTable

- (void)keyDown:(NSEvent*)e
{
    NSString* chars = e.charactersIgnoringModifiers;
    const unichar c = chars.length ? [chars characterAtIndex:0] : 0;
    const NSEventModifierFlags mods = e.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagOption |
         NSEventModifierFlagControl | NSEventModifierFlagShift);

    if (mods == 0 && (c == '\r' || c == 3))
    {
        if (_onActivate) _onActivate();
        return;
    }
    // Delete is the key above Return on a Mac; Forward Delete, and the
    // Finder's Command-Delete, mean the same here.
    if ((mods == 0 || mods == NSEventModifierFlagCommand) &&
        (c == NSDeleteCharacter || c == NSBackspaceCharacter || c == NSDeleteFunctionKey))
    {
        if (_onDelete) _onDelete();
        return;
    }
    if (mods == NSEventModifierFlagShift && c == NSF10FunctionKey)
    {
        [self accessibilityPerformShowMenu];
        return;
    }
    [super keyDown:e];
}

- (NSMenu*)menuForEvent:(NSEvent*)e
{
    const NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    const NSInteger row = [self rowAtPoint:p];
    if (row >= 0 && ![self isRowSelected:row])
        [self selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
          byExtendingSelection:NO];
    return _menuForRow ? _menuForRow(row) : nil;
}

// Shift-F10 and VoiceOver's VO-Shift-M both arrive here.
- (BOOL)accessibilityPerformShowMenu
{
    NSMenu* m = _menuForRow ? _menuForRow(self.selectedRow) : nil;
    if (!m) return NO;
    NSRect r = self.selectedRow >= 0 ? [self rectOfRow:self.selectedRow] : self.visibleRect;
    [m popUpMenuPositioningItem:m.itemArray.firstObject
                     atLocation:NSMakePoint(NSMinX(r) + 20, NSMaxY(r))
                         inView:self];
    return YES;
}
@end

// ---------------------------------------------------------------------------

@interface FRMainController : NSObject <NSWindowDelegate, NSTableViewDataSource,
                                        NSTableViewDelegate, NSTabViewDelegate,
                                        NSMenuItemValidation, FRRemovalUndoTarget,
                                        FRMenuActions>
@property (nonatomic, readonly) FRWindow* window;
- (void)refreshSessions;
- (void)refreshSchedule;
- (void)refreshRunning;
- (void)selectSessionId:(int)sessionId;
- (void)newSession:(id)sender;
- (void)newScheduledEvent:(id)sender;
@end

enum { kTabSessions = 0, kTabSchedule = 1 };

// Sessions that have been deleted and could be put back. One stack for the
// one main window; the block lists keep their own, per session.
static UndoStack g_sessionUndo;

// A session's name as something to say in a sentence.
static std::wstring NameOfSession(const Session& s)
{
    return s.name.empty() ? std::wstring(L"an unnamed session") : s.name;
}

// "deleting Studio" as a menu item says it: "Undo Deleting Studio".
static NSString* UndoTitle(NSString* verb, const std::wstring& what)
{
    if (what.empty()) return nil;
    std::wstring w = what;
    if (!w.empty() && w[0] >= L'a' && w[0] <= L'z') w[0] = (wchar_t)(w[0] - L'a' + L'A');
    return [NSString stringWithFormat:@"%@ %@", verb, NS(w)];
}

// Every running session and how long it has been going, in a read-only text
// view so it can be read a line at a time. The sessions list has a Status
// column, but a column cannot hold a clock that ticks.
static std::wstring RunningText()
{
    std::wstring out;
    int running = 0;
    for (const Session& s : g_store.sessions)
    {
        if (!SessionRunning(s.id)) continue;
        ++running;
        Engine::Status st;
        const bool got = SessionStatus(s.id, &st);
        if (!out.empty()) out += L"\n";
        out += got ? FormatW(L"%s - running for %s", s.name.c_str(),
                             DurationText(st.runSeconds).c_str())
                   : FormatW(L"%s - running", s.name.c_str());
        if (got && st.recFiles > 0)
            out += FormatW(L", recording %s into %d file%s",
                           DurationText(st.recSeconds).c_str(),
                           st.recFiles, st.recFiles == 1 ? L"" : L"s");
    }
    if (running == 0) return L"No sessions are running.";
    return out;
}

static NSTextField* Label(NSString* text)
{
    NSTextField* l = [NSTextField labelWithString:text];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

@implementation FRMainController
{
    FRWindow* _window;
    NSTabView* _tabs;
    FRKeyTable* _sessions;
    FRKeyTable* _schedule;
    FRReadout* _running;
    NSTimer* _clock;
}

- (FRWindow*)window { return _window; }

// One table in a scroll view, with its columns. Full-row selection, one row
// at a time, as the Windows list views were.
- (FRKeyTable*)tableWithColumns:(NSArray<NSArray*>*)cols label:(NSString*)label
                         scroll:(NSScrollView**)scrollOut
{
    FRKeyTable* t = [[FRKeyTable alloc] initWithFrame:NSZeroRect];
    for (NSArray* c in cols)
    {
        NSTableColumn* col = [[NSTableColumn alloc] initWithIdentifier:c[0]];
        col.title = c[1];
        col.width = [c[2] doubleValue];
        col.minWidth = 40;
        col.resizingMask = NSTableColumnUserResizingMask | NSTableColumnAutoresizingMask;
        [t addTableColumn:col];
    }
    t.dataSource = self;
    t.delegate = self;
    t.allowsEmptySelection = YES;
    t.allowsMultipleSelection = NO;
    t.allowsColumnReordering = NO;
    t.style = NSTableViewStyleFullWidth;
    t.usesAlternatingRowBackgroundColors = YES;
    t.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    t.target = self;
    t.accessibilityLabel = label;

    NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    sv.documentView = t;
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    *scrollOut = sv;
    return t;
}

- (instancetype)init
{
    if (!(self = [super init])) return nil;

    _window = [[FRWindow alloc] initWithContentRect:NSMakeRect(0, 0, 680, 480)
                                          styleMask:NSWindowStyleMaskTitled |
                                                    NSWindowStyleMaskClosable |
                                                    NSWindowStyleMaskMiniaturizable |
                                                    NSWindowStyleMaskResizable
                                            backing:NSBackingStoreBuffered
                                              defer:YES];
    _window.title = @"FastRoute";
    _window.releasedWhenClosed = NO;
    _window.restorable = NO;
    _window.minSize = NSMakeSize(480, 320);
    // Escape pressed one window too many used to quit FastRoute and stop
    // every session with it. In the main window it does nothing.
    _window.escapeCloses = NO;
    _window.removalUndo = self;
    _window.delegate = self;

    __weak FRMainController* weakSelf = self;

    // ---- the Sessions page ----
    NSView* sessionsPage = [[NSView alloc] initWithFrame:NSZeroRect];
    NSTextField* sessionsLabel = Label(@"Sessions:");
    NSScrollView* sessionsScroll = nil;
    _sessions = [self tableWithColumns:@[
        @[ @"name",    @"Session", @230 ],
        @[ @"blocks",  @"Blocks",  @60 ],
        @[ @"status",  @"Status",  @80 ],
        @[ @"startup", @"Startup", @90 ],
        @[ @"hotkey",  @"Hotkey",  @150 ],
    ] label:@"Sessions" scroll:&sessionsScroll];
    _sessions.doubleAction = @selector(openSession:);
    _sessions.onActivate = ^{ [weakSelf openSession:nil]; };
    _sessions.onDelete = ^{ [weakSelf deleteSession:nil]; };
    _sessions.menuForRow = ^NSMenu*(NSInteger row) { return [weakSelf sessionMenu]; };

    NSTextField* runningLabel = Label(@"Running:");
    _running = [[FRReadout alloc] initWithFrame:NSZeroRect];
    _running.translatesAutoresizingMaskIntoConstraints = NO;
    _running.textView.accessibilityLabel = @"Running";
    _running.accessibilityLabel = @"Running";

    for (NSView* v in @[ sessionsLabel, sessionsScroll, runningLabel, _running ])
        [sessionsPage addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [sessionsLabel.topAnchor constraintEqualToAnchor:sessionsPage.topAnchor constant:8],
        [sessionsLabel.leadingAnchor constraintEqualToAnchor:sessionsPage.leadingAnchor constant:12],
        [sessionsScroll.topAnchor constraintEqualToAnchor:sessionsLabel.bottomAnchor constant:4],
        [sessionsScroll.leadingAnchor constraintEqualToAnchor:sessionsPage.leadingAnchor constant:12],
        [sessionsScroll.trailingAnchor constraintEqualToAnchor:sessionsPage.trailingAnchor constant:-12],
        [runningLabel.topAnchor constraintEqualToAnchor:sessionsScroll.bottomAnchor constant:10],
        [runningLabel.leadingAnchor constraintEqualToAnchor:sessionsPage.leadingAnchor constant:12],
        [_running.topAnchor constraintEqualToAnchor:runningLabel.bottomAnchor constant:4],
        [_running.leadingAnchor constraintEqualToAnchor:sessionsPage.leadingAnchor constant:12],
        [_running.trailingAnchor constraintEqualToAnchor:sessionsPage.trailingAnchor constant:-12],
        [_running.heightAnchor constraintEqualToConstant:84],
        [_running.bottomAnchor constraintEqualToAnchor:sessionsPage.bottomAnchor constant:-12],
    ]];

    // ---- the Schedule page ----
    NSView* schedPage = [[NSView alloc] initWithFrame:NSZeroRect];
    NSTextField* schedLabel = Label(@"Scheduled events:");
    NSScrollView* schedScroll = nil;
    _schedule = [self tableWithColumns:@[
        @[ @"session", @"Session", @130 ],
        @[ @"when",    @"When",    @170 ],
        @[ @"stop",    @"Stop",    @140 ],
        @[ @"repeat",  @"Repeat",  @70 ],
        @[ @"next",    @"Next",    @100 ],
    ] label:@"Scheduled events" scroll:&schedScroll];
    _schedule.doubleAction = @selector(editEvent:);
    _schedule.onActivate = ^{ [weakSelf editEvent:nil]; };
    _schedule.onDelete = ^{ [weakSelf deleteEvent:nil]; };
    _schedule.menuForRow = ^NSMenu*(NSInteger row) { return [weakSelf eventMenu]; };

    NSButton* bNew = [NSButton buttonWithTitle:@"New Event..." target:self
                                        action:@selector(newScheduledEvent:)];
    NSButton* bEdit = [NSButton buttonWithTitle:@"Edit Event..." target:self
                                         action:@selector(editEvent:)];
    NSButton* bDel = [NSButton buttonWithTitle:@"Delete Event" target:self
                                        action:@selector(deleteEvent:)];
    NSStackView* buttons = [NSStackView stackViewWithViews:@[ bNew, bEdit, bDel ]];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    buttons.spacing = 8;
    buttons.translatesAutoresizingMaskIntoConstraints = NO;

    for (NSView* v in @[ schedLabel, schedScroll, buttons ]) [schedPage addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [schedLabel.topAnchor constraintEqualToAnchor:schedPage.topAnchor constant:8],
        [schedLabel.leadingAnchor constraintEqualToAnchor:schedPage.leadingAnchor constant:12],
        [schedScroll.topAnchor constraintEqualToAnchor:schedLabel.bottomAnchor constant:4],
        [schedScroll.leadingAnchor constraintEqualToAnchor:schedPage.leadingAnchor constant:12],
        [schedScroll.trailingAnchor constraintEqualToAnchor:schedPage.trailingAnchor constant:-12],
        [buttons.topAnchor constraintEqualToAnchor:schedScroll.bottomAnchor constant:10],
        [buttons.leadingAnchor constraintEqualToAnchor:schedPage.leadingAnchor constant:12],
        [buttons.bottomAnchor constraintEqualToAnchor:schedPage.bottomAnchor constant:-12],
    ]];

    // ---- the tabs ----
    _tabs = [[NSTabView alloc] initWithFrame:NSZeroRect];
    _tabs.translatesAutoresizingMaskIntoConstraints = NO;
    _tabs.delegate = self;
    NSTabViewItem* t1 = [[NSTabViewItem alloc] initWithIdentifier:@"sessions"];
    t1.label = @"Sessions";
    t1.view = sessionsPage;
    t1.initialFirstResponder = _sessions;
    NSTabViewItem* t2 = [[NSTabViewItem alloc] initWithIdentifier:@"schedule"];
    t2.label = @"Schedule";
    t2.view = schedPage;
    t2.initialFirstResponder = _schedule;
    [_tabs addTabViewItem:t1];
    [_tabs addTabViewItem:t2];

    NSView* content = _window.contentView;
    [content addSubview:_tabs];
    [NSLayoutConstraint activateConstraints:@[
        [_tabs.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [_tabs.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:10],
        [_tabs.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-10],
        [_tabs.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-10],
    ]];

    _window.initialFirstResponder = _sessions;
    [_window center];

    [self refreshSessions];
    [self refreshSchedule];

    // The running times need a second hand. In the common modes so that the
    // clock keeps going while a menu is open.
    _clock = [NSTimer timerWithTimeInterval:1.0 target:self
                                   selector:@selector(clockTick:) userInfo:nil
                                    repeats:YES];
    _clock.tolerance = 0.1;
    [[NSRunLoop mainRunLoop] addTimer:_clock forMode:NSRunLoopCommonModes];
    return self;
}

- (void)clockTick:(NSTimer*)t { [self refreshRunning]; }

- (void)stopClock
{
    [_clock invalidate];
    _clock = nil;
}

// ---- which page --------------------------------------------------------

- (int)tab
{
    NSTabViewItem* sel = _tabs.selectedTabViewItem;
    return sel ? (int)[_tabs indexOfTabViewItem:sel] : kTabSessions;
}

- (void)showTab:(int)tab focusList:(BOOL)focus
{
    [_tabs selectTabViewItemAtIndex:tab];
    if (focus) [_window makeFirstResponder:tab == kTabSessions ? _sessions : _schedule];
}

// ---- selection -----------------------------------------------------------

static void SelectRow(NSTableView* t, NSInteger i)
{
    const NSInteger count = t.numberOfRows;
    if (count == 0) return;
    if (i < 0) i = 0;
    if (i >= count) i = count - 1;
    [t selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)i]
   byExtendingSelection:NO];
    [t scrollRowToVisible:i];
}

- (Session*)selectedSession
{
    const NSInteger i = _sessions.selectedRow;
    if (i < 0 || (size_t)i >= g_store.sessions.size()) return nullptr;
    return &g_store.sessions[(size_t)i];
}

- (ScheduleEvent*)selectedEvent
{
    const NSInteger i = _schedule.selectedRow;
    if (i < 0 || (size_t)i >= g_store.events.size()) return nullptr;
    return &g_store.events[(size_t)i];
}

// A session that has just been added or renamed has moved: the list is in name
// order. Following it by id keeps the selection on the session the user was
// working with rather than on whatever landed in that row.
- (void)selectSessionId:(int)sessionId
{
    for (size_t i = 0; i < g_store.sessions.size(); ++i)
        if (g_store.sessions[i].id == sessionId) { SelectRow(_sessions, (NSInteger)i); return; }
}

// ---- refreshing ----------------------------------------------------------

- (void)refreshSessions
{
    const NSInteger keep = _sessions.selectedRow;
    [_sessions reloadData];
    SelectRow(_sessions, keep < 0 ? 0 : keep);
    [self refreshRunning];
}

- (void)refreshSchedule
{
    const NSInteger keep = _schedule.selectedRow;
    [_schedule reloadData];
    SelectRow(_schedule, keep < 0 ? 0 : keep);
}

// Only when it has changed, so VoiceOver is not told the same thing every
// time the clock comes round. FRReadout makes the comparison.
- (void)refreshRunning
{
    [_running setText:NS(RunningText())];
}

// ---- the tables ----------------------------------------------------------

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tv
{
    return tv == _sessions ? (NSInteger)g_store.sessions.size()
                           : (NSInteger)g_store.events.size();
}

- (NSString*)textForTable:(NSTableView*)tv column:(NSString*)col row:(NSInteger)row
{
    if (tv == _sessions)
    {
        if (row < 0 || (size_t)row >= g_store.sessions.size()) return @"";
        const Session& s = g_store.sessions[(size_t)row];
        if ([col isEqualToString:@"name"])    return NS(s.name);
        if ([col isEqualToString:@"blocks"])  return [NSString stringWithFormat:@"%zu", s.blocks.size()];
        if ([col isEqualToString:@"status"])  return SessionRunning(s.id) ? @"Running" : @"Stopped";
        if ([col isEqualToString:@"startup"]) return NS(StartupText(s));
        if ([col isEqualToString:@"hotkey"])  return s.hotkey.Set() ? NS(HotkeyScopeText(s.hotkey)) : @"";
        return @"";
    }

    if (row < 0 || (size_t)row >= g_store.events.size()) return @"";
    const ScheduleEvent& e = g_store.events[(size_t)row];
    if ([col isEqualToString:@"session"])
    {
        Session* s = g_store.ById(e.sessionId);
        return s ? NS(s->name) : @"(deleted session)";
    }
    if ([col isEqualToString:@"when"])   return NS(ScheduleWhenText(e));
    if ([col isEqualToString:@"stop"])   return NS(ScheduleStopText(e));
    if ([col isEqualToString:@"repeat"]) return e.singleUse ? @"Once only" : @"";
    if ([col isEqualToString:@"next"])   return NS(ScheduleNextText(e));
    return @"";
}

- (NSView*)tableView:(NSTableView*)tv viewForTableColumn:(NSTableColumn*)col row:(NSInteger)row
{
    NSTableCellView* cell = [tv makeViewWithIdentifier:@"cell" owner:self];
    if (!cell)
    {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = @"cell";
        NSTextField* tf = [NSTextField labelWithString:@""];
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    cell.textField.stringValue = [self textForTable:tv column:col.identifier row:row];
    return cell;
}

// What VoiceOver says for a whole row: every column, in words, rather than a
// run of bare cell values with nothing to say which is the hotkey and which
// the status.
- (NSString*)rowLabelForTable:(NSTableView*)tv row:(NSInteger)row
{
    if (tv == _sessions)
    {
        if (row < 0 || (size_t)row >= g_store.sessions.size()) return nil;
        const Session& s = g_store.sessions[(size_t)row];
        NSMutableString* m = [NSMutableString stringWithString:NS(NameOfSession(s))];
        [m appendFormat:@", %zu block%@", s.blocks.size(), s.blocks.size() == 1 ? @"" : @"s"];
        [m appendString:SessionRunning(s.id) ? @", running" : @", stopped"];
        if (s.autoRun) [m appendString:@", runs at startup"];
        else if (s.resumeRunning) [m appendString:@", resumes at startup if it was running"];
        if (s.hotkey.Set()) [m appendFormat:@", hotkey %@", NS(HotkeyScopeText(s.hotkey))];
        return m;
    }
    if (row < 0 || (size_t)row >= g_store.events.size()) return nil;
    const ScheduleEvent& e = g_store.events[(size_t)row];
    NSMutableString* m = [NSMutableString stringWithString:
        [self textForTable:tv column:@"session" row:row]];
    [m appendFormat:@", %@, %@", NS(ScheduleWhenText(e)), NS(ScheduleStopText(e))];
    if (e.singleUse) [m appendString:@", once only"];
    [m appendFormat:@", next: %@", NS(ScheduleNextText(e))];
    return m;
}

- (NSTableRowView*)tableView:(NSTableView*)tv rowViewForRow:(NSInteger)row
{
    NSTableRowView* rv = [tv makeViewWithIdentifier:@"row" owner:self];
    if (!rv)
    {
        rv = [[NSTableRowView alloc] initWithFrame:NSZeroRect];
        rv.identifier = @"row";
    }
    rv.accessibilityLabel = [self rowLabelForTable:tv row:row];
    return rv;
}

// Typing a name jumps to it, by the Session column whichever table it is.
- (NSString*)tableView:(NSTableView*)tv typeSelectStringForTableColumn:(NSTableColumn*)col
                   row:(NSInteger)row
{
    NSString* first = tv == _sessions ? @"name" : @"session";
    if (![col.identifier isEqualToString:first]) return nil;
    return [self textForTable:tv column:first row:row];
}

// ---- the window ----------------------------------------------------------

// Closing the window quits, as it did on Windows: hiding is Command-H, the
// menu item, or the hotkey, and nothing else. The question about running
// sessions is asked by applicationShouldTerminate:, so a No leaves the window
// where it is.
- (BOOL)windowShouldClose:(NSWindow*)sender
{
    [NSApp terminate:sender];
    return NO;
}

// ---- undo ----------------------------------------------------------------

- (NSString*)removalUndoTitle { return UndoTitle(@"Undo", g_sessionUndo.UndoWhat()); }
- (NSString*)removalRedoTitle { return UndoTitle(@"Redo", g_sessionUndo.RedoWhat()); }

// A session comes back whole - its blocks, their parameters, its hotkeys -
// which is the point of this: setting one up again from scratch is the thing
// nobody wants to do twice. What deliberately does not come back is whether
// it was running. Putting a document back is one thing; starting audio
// without being asked is another.
//
// This window has no status line, so an undo says what it did by landing the
// selection on the session it restored, which VoiceOver reads out. The menu
// item says which removal it will undo before the key is pressed, which is
// the other half of knowing.
- (void)undoRemoval
{
    Removal r;
    if (!g_sessionUndo.PopUndo(r)) return;

    // The id it had may since have gone to a session made after it went, in
    // which case it takes a new one: an id belongs to the store, and two
    // sessions sharing one would be two sessions nothing could tell apart.
    // Written back into the record, so a redo can still find it.
    if (g_store.ById(r.session.id)) r.session.id = g_store.NewId();

    // No position is recorded for a session, unlike a block: the list is kept
    // in name order, so where it lands is decided by what it is called.
    g_store.sessions.push_back(r.session);
    g_store.SortSessions();
    SaveStore(_window);
    [self showTab:kTabSessions focusList:YES];
    [self refreshSessions];
    [self selectSessionId:r.session.id];

    g_sessionUndo.PushRedo(std::move(r));
}

- (void)redoRemoval
{
    Removal r;
    if (!g_sessionUndo.PopRedo(r)) return;

    // By id rather than by position, the list being in name order. Already
    // gone - deleted by hand since the undo - is not an error; there is simply
    // nothing left to take away.
    for (size_t i = 0; i < g_store.sessions.size(); ++i)
    {
        if (g_store.sessions[i].id != r.session.id) continue;

        StopSession(r.session.id);
        if (SessionWindowFor(r.session.id)) CloseSessionWindow(r.session.id);
        g_store.sessions.erase(g_store.sessions.begin() + (ptrdiff_t)i);
        SaveStore(_window);
        [self showTab:kTabSessions focusList:YES];
        [self refreshSessions];
        SelectRow(_sessions, (NSInteger)i);
        break;
    }

    g_sessionUndo.PushUndo(std::move(r));
}

// ---- session commands ----------------------------------------------------

- (void)newSession:(id)sender
{
    std::wstring name = FormatW(L"Session %zu", g_store.sessions.size() + 1);
    if (!PromptForName(_window, @"New Session", @"Session name:", name)) return;

    Session s;
    s.id = g_store.NewId();
    s.name = name;
    g_store.sessions.push_back(s);
    g_store.SortSessions();
    SaveStore(_window);
    [self showTab:kTabSessions focusList:YES];
    [self refreshSessions];
    [self selectSessionId:s.id];
    OpenSessionWindow(s.id);
}

- (void)openSession:(id)sender
{
    // A double click on the header or below the last row is not a row.
    if (sender == _sessions && _sessions.clickedRow < 0) return;
    Session* s = [self selectedSession];
    if (s) OpenSessionWindow(s->id);
}

// Command-R: run the selected session, or stop it if it is already running.
- (void)runStopSession:(id)sender
{
    Session* s = [self selectedSession];
    if (!s) return;
    if (SessionRunning(s->id)) StopSession(s->id);
    else                       StartSession(_window, s->id);
}

// Marks the selected session to be started the next time FastRoute launches.
// It is a per-session flag rather than an application setting, so it lives in
// sessions.json alongside everything else about that session.
- (void)toggleRunAtStartup:(id)sender
{
    Session* s = [self selectedSession];
    if (!s) return;
    s->autoRun = !s->autoRun;
    if (s->autoRun) s->resumeRunning = false;    // "always" says it all
    SaveStore(_window);
    [self refreshSessions];
}

// Started at launch only if it was running when FastRoute last quit.
- (void)toggleResumeAtStartup:(id)sender
{
    Session* s = [self selectedSession];
    if (!s) return;
    s->resumeRunning = !s->resumeRunning;
    if (s->resumeRunning) s->autoRun = false;
    SaveStore(_window);
    [self refreshSessions];
}

// A hotkey that starts and stops this session, from anywhere or from here.
- (void)editSessionHotkey:(id)sender
{
    Session* s = [self selectedSession];
    if (!s) return;
    const int id = s->id;
    Hotkey want = s->hotkey;
    if (!EditHotkey(_window, FormatW(L"running the session %s", s->name.c_str()),
                    want, HF_SESSION))
        return;
    s = g_store.ById(id);
    if (!s) return;
    s->hotkey = want;
    SaveStore(_window);          // which also re-registers everything
    [self refreshSessions];
}

- (void)renameItem:(id)sender
{
    if ([self tab] == kTabSchedule) return;
    Session* s = [self selectedSession];
    if (!s) return;
    const int id = s->id;
    std::wstring name = s->name;
    if (!PromptForName(_window, @"Rename Session", @"Session name:", name)) return;
    s = g_store.ById(id);
    if (!s) return;
    s->name = name;
    // The new name may belong somewhere else in the list, and `s` points into
    // the vector being sorted, so nothing may touch it after this.
    g_store.SortSessions();
    SaveStore(_window);
    [self refreshSessions];
    [self selectSessionId:id];
    RefreshSessionWindow(id);
    [self refreshSchedule];
}

- (void)deleteSession:(id)sender
{
    const NSInteger i = _sessions.selectedRow;
    Session* s = [self selectedSession];
    if (!s) return;

    NSString* q = [NSString stringWithFormat:@"Delete the session \"%@\"?", NS(s->name)];
    if (AskQuestion(_window, @"Delete Session", q, @[ @"Delete", @"Cancel" ]) != 0)
        return;
    s = [self selectedSession];
    if (!s) return;

    const int id = s->id;
    StopSession(id);
    if (SessionWindowFor(id)) CloseSessionWindow(id);

    // Recorded before it goes, with everything in it, so that Command-Z puts
    // the session back as it was rather than back as a session with that name.
    s = g_store.ById(id);
    if (!s) return;
    Removal r;
    r.sessionId = 0;
    r.session = *s;
    r.name = NameOfSession(*s);
    r.verb = L"deleting";
    g_sessionUndo.Record(std::move(r));
    ForgetBlockUndo(id);

    for (size_t k = 0; k < g_store.sessions.size(); ++k)
        if (g_store.sessions[k].id == id)
        {
            g_store.sessions.erase(g_store.sessions.begin() + (ptrdiff_t)k);
            break;
        }
    SaveStore(_window);
    [self refreshSessions];
    [self refreshSchedule];
    SelectRow(_sessions, i);
}

// Command-Shift-O. There is no block list in this window, so there is no
// selected block to prefer - the session's first recorder is the one that
// opens.
- (void)openRecordFolder:(id)sender
{
    Session* s = [self selectedSession];
    if (s) OpenRecordFolder(_window, s->id, -1);
}

- (void)exportSession:(id)sender
{
    Session* s = [self selectedSession];
    if (s) ExportSession(_window, *s);
}

// The panel is a sheet that answers later; ImportSession selects and opens
// the new session itself once it has been read.
- (void)importSession:(id)sender
{
    ImportSession(_window);
}

// Edit > Delete: whichever list is showing.
- (void)delete:(id)sender
{
    if ([self tab] == kTabSchedule) [self deleteEvent:sender];
    else                            [self deleteSession:sender];
}

// ---- schedule commands ---------------------------------------------------

- (void)newScheduledEvent:(id)sender
{
    if (g_store.sessions.empty())
    {
        ErrorBox((__bridge WindowHandle)_window,
                 L"There are no sessions to schedule yet. Make one first with "
                 L"Command-N.");
        return;
    }
    [self showTab:kTabSchedule focusList:YES];

    ScheduleEvent e;
    e.id = g_store.NewEventId();
    Session* sel = [self selectedSession];
    e.sessionId = sel ? sel->id : g_store.sessions[0].id;

    NSDateComponents* now = [[NSCalendar currentCalendar]
        components:NSCalendarUnitHour | NSCalendarUnitMinute fromDate:[NSDate date]];
    e.hour = (int)now.hour;
    e.minute = (int)now.minute;

    if (!EditScheduleEvent(_window, e)) return;

    g_store.events.push_back(e);
    SaveStore(_window);
    [self refreshSchedule];
    SelectRow(_schedule, (NSInteger)g_store.events.size() - 1);
}

- (void)editEvent:(id)sender
{
    if (sender == _schedule && _schedule.clickedRow < 0) return;
    ScheduleEvent* e = [self selectedEvent];
    if (!e) return;
    const int id = e->id;

    ScheduleEvent want = *e;
    if (!EditScheduleEvent(_window, want)) return;

    e = g_store.EventById(id);
    if (!e) return;
    *e = want;
    // Any stop already owed belonged to the old settings.
    SchedulerForget(id);
    SaveStore(_window);
    [self refreshSchedule];
}

- (void)deleteEvent:(id)sender
{
    const NSInteger i = _schedule.selectedRow;
    ScheduleEvent* e = [self selectedEvent];
    if (!e) return;

    Session* s = g_store.ById(e->sessionId);
    NSString* q = [NSString stringWithFormat:@"Delete the event that runs %@ %@?",
                   s ? NS(s->name) : @"a deleted session", NS(ScheduleWhenText(*e))];
    const int id = e->id;
    if (AskQuestion(_window, @"Delete Event", q, @[ @"Delete", @"Cancel" ]) != 0)
        return;

    // Found again by id: the scheduler runs while the question is up, and a
    // single-use event that fired meanwhile has been removed, which moves
    // every row after it.
    auto it = std::find_if(g_store.events.begin(), g_store.events.end(),
                           [id](const ScheduleEvent& x) { return x.id == id; });
    if (it == g_store.events.end()) { [self refreshSchedule]; return; }
    SchedulerForget(id);
    g_store.events.erase(it);
    SaveStore(_window);
    [self refreshSchedule];
    SelectRow(_schedule, i);
}

- (void)toggleEventEnabled:(id)sender
{
    ScheduleEvent* e = [self selectedEvent];
    if (!e) return;
    e->enabled = !e->enabled;
    if (!e->enabled) SchedulerForget(e->id);
    // Re-enabling should not make it think it slept through today.
    if (e->enabled) ScheduleMarkCurrent(*e);
    SaveStore(_window);
    [self refreshSchedule];
}

// ---- menus ---------------------------------------------------------------

static NSMenuItem* Item(NSMenu* m, NSString* title, SEL action, NSString* key,
                        NSEventModifierFlags mods, id target)
{
    NSMenuItem* it = [m addItemWithTitle:title action:action keyEquivalent:key ?: @""];
    it.keyEquivalentModifierMask = mods;
    it.target = target;
    return it;
}

// The context menu, which is the Windows one item for item. Its key
// equivalents are only shown, as reminders: the menu bar is what answers them.
- (NSMenu*)sessionMenu
{
    NSMenu* m = [[NSMenu alloc] initWithTitle:@"Session"];
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand;
    const NSEventModifierFlags shiftCmd = cmd | NSEventModifierFlagShift;
    Item(m, @"Open", @selector(openSession:), nil, 0, self);
    Item(m, @"Run Session", @selector(runStopSession:), @"r", cmd, self);
    Item(m, @"Run at Startup", @selector(toggleRunAtStartup:), nil, 0, self);
    Item(m, @"Resume at Startup If It Was Running", @selector(toggleResumeAtStartup:),
         nil, 0, self);
    Item(m, @"Hotkey...", @selector(editSessionHotkey:), nil, 0, self);
    [m addItem:[NSMenuItem separatorItem]];
    Item(m, @"Open Recording Folder", @selector(openRecordFolder:), @"o", shiftCmd, self);
    [m addItem:[NSMenuItem separatorItem]];
    Item(m, @"New Session...", @selector(newSession:), @"n", cmd, self);
    unichar f2 = NSF2FunctionKey;
    Item(m, @"Rename...", @selector(renameItem:), [NSString stringWithCharacters:&f2 length:1],
         0, self);
    Item(m, @"Delete", @selector(deleteSession:), nil, 0, self);
    [m addItem:[NSMenuItem separatorItem]];
    Item(m, @"Export to a File...", @selector(exportSession:), @"e", cmd, self);
    Item(m, @"Import from a File...", @selector(importSession:), @"i", cmd, self);
    return m;
}

- (NSMenu*)eventMenu
{
    NSMenu* m = [[NSMenu alloc] initWithTitle:@"Event"];
    Item(m, @"Edit Event...", @selector(editEvent:), nil, 0, self);
    Item(m, @"Enabled", @selector(toggleEventEnabled:), nil, 0, self);
    Item(m, @"Delete Event", @selector(deleteEvent:), nil, 0, self);
    [m addItem:[NSMenuItem separatorItem]];
    Item(m, @"New Event...", @selector(newScheduledEvent:), @"n",
         NSEventModifierFlagCommand | NSEventModifierFlagShift, self);
    return m;
}

- (BOOL)validateMenuItem:(NSMenuItem*)item
{
    const SEL a = item.action;
    Session* s = [self selectedSession];
    const BOOL has = s != nullptr;

    if (a == @selector(runStopSession:))
    {
        const BOOL running = has && SessionRunning(s->id);
        item.title = running ? @"Stop Session" : @"Run Session";
        return has;
    }
    if (a == @selector(toggleRunAtStartup:))
    {
        item.state = (has && s->autoRun) ? NSControlStateValueOn : NSControlStateValueOff;
        return has;
    }
    if (a == @selector(toggleResumeAtStartup:))
    {
        item.state = (has && s->resumeRunning) ? NSControlStateValueOn : NSControlStateValueOff;
        return has;
    }
    if (a == @selector(openSession:) || a == @selector(editSessionHotkey:) ||
        a == @selector(deleteSession:) || a == @selector(openRecordFolder:) ||
        a == @selector(exportSession:))
        return has;
    if (a == @selector(renameItem:))
        return has && [self tab] == kTabSessions;
    if (a == @selector(delete:))
        return [self tab] == kTabSchedule ? [self selectedEvent] != nullptr : has;

    if (a == @selector(editEvent:) || a == @selector(deleteEvent:))
        return [self selectedEvent] != nullptr;
    if (a == @selector(toggleEventEnabled:))
    {
        ScheduleEvent* e = [self selectedEvent];
        item.state = (e && e->enabled) ? NSControlStateValueOn : NSControlStateValueOff;
        return e != nullptr;
    }
    return YES;
}

// Selection changes do not change what any menu item is called until it is
// next opened, so nothing to do here; kept so the delegate is complete.
- (void)tableViewSelectionDidChange:(NSNotification*)n {}

@end

// ---------------------------------------------------------------------------
// What the rest of the application reaches the main window through
// ---------------------------------------------------------------------------

// Called once at launch by the application delegate. The window is made but
// not shown: whether it is shown is the delegate's decision (start hidden).
void CreateMainWindow()
{
    if (!g_main) g_main = [FRMainController new];
}

void StopMainWindowClock()
{
    [g_main stopClock];
}

NSWindow* MainWindow() { return g_main.window; }

void ShowMainWindow()
{
    if (!g_main) return;
    if (IsHiddenToTray() || !g_main.window.visible) { ShowFromTray(); return; }
    [NSApp activate];
    [g_main.window makeKeyAndOrderFront:nil];
}

void RefreshMainList()
{
    TrayUpdateTip();
    [g_main refreshSessions];
}

void RefreshScheduleList()
{
    [g_main refreshSchedule];
}

void SelectSessionInMainList(int sessionId)
{
    [g_main showTab:kTabSessions focusList:NO];
    [g_main refreshSessions];
    [g_main selectSessionId:sessionId];
}

// The File menu's New Session and New Scheduled Event, from whichever window
// is in front: the main window comes forward to take them.
void MainNewSession()
{
    ShowMainWindow();
    [g_main newSession:nil];
}

void MainNewScheduledEvent()
{
    ShowMainWindow();
    [g_main newScheduledEvent:nil];
}

void MainImportSession()
{
    [g_main importSession:nil];
}
