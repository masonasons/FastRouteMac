#import "controls.h"
#include "app.h"

// ---------------------------------------------------------------------------
// Strings
// ---------------------------------------------------------------------------

NSString* NS(const std::wstring& s)
{
    NSString* r = [NSString stringWithUTF8String:Utf8(s).c_str()];
    return r ? r : @"";
}

NSString* NS(const wchar_t* s) { return NS(std::wstring(s ? s : L"")); }

std::wstring WS(NSString* s)
{
    if (!s) return std::wstring();
    const char* u = [s UTF8String];
    return u ? Wide(std::string(u)) : std::wstring();
}

// ---------------------------------------------------------------------------
// FRSlider
// ---------------------------------------------------------------------------

@interface FRSlider ()
// Set by an FRDialog, so a live window hears about every change without the
// caller's own onChange having to pass it on.
@property (nonatomic, copy) void (^changeHook)(void);
@end

@implementation FRSlider
{
    NSString* _text;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame]))
    {
        _minimum = 0;
        _maximum = 100;
        _pageStep = 10;
        self.minValue = 0;
        self.maxValue = 100;
        self.continuous = YES;
        self.target = self;
        self.action = @selector(moved:);
    }
    return self;
}

- (void)setMinimum:(int)minimum { _minimum = minimum; self.minValue = minimum; }
- (void)setMaximum:(int)maximum { _maximum = maximum; self.maxValue = maximum; }

- (int)value { return (int)lround(self.doubleValue); }

- (void)setValue:(int)v
{
    if (v < _minimum) v = _minimum;
    if (v > _maximum) v = _maximum;
    self.doubleValue = v;
    [self changed];
}

- (void)moved:(id)sender
{
    // Dragged: snap to a whole step, as a trackbar does.
    const int v = (int)lround(self.doubleValue);
    if ((double)v != self.doubleValue) self.doubleValue = v;
    [self changed];
}

- (void)changed
{
    [self refreshReadout];
    if (_onChange) _onChange();
    if (_changeHook) _changeHook();
}

- (void)refreshReadout
{
    NSString* t = _format ? _format(self.value) : [NSString stringWithFormat:@"%d", self.value];
    [self setReadoutText:t];
}

- (void)setReadoutText:(NSString*)text
{
    if (_text && [_text isEqualToString:text]) return;
    _text = [text copy];
    if (_readout) _readout.stringValue = text;
    // The value changed notification is what VoiceOver listens for; it comes
    // back for accessibilityValue, which is now the new words.
    NSAccessibilityPostNotification(self, NSAccessibilityValueChangedNotification);
}

- (void)stepBy:(int)delta
{
    const int before = self.value;
    int v = before + delta;
    if (v < _minimum) v = _minimum;
    if (v > _maximum) v = _maximum;
    if (v == before) return;
    self.doubleValue = v;
    [self changed];
}

- (void)keyDown:(NSEvent*)e
{
    NSString* chars = e.charactersIgnoringModifiers;
    const unichar c = chars.length ? [chars characterAtIndex:0] : 0;
    const NSEventModifierFlags mods = e.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl);
    if (mods == 0)
    {
        const int page = _pageStep > 0 ? _pageStep : 1;
        switch (c)
        {
        case NSUpArrowFunctionKey:
        case NSRightArrowFunctionKey:   [self stepBy:1]; return;
        case NSDownArrowFunctionKey:
        case NSLeftArrowFunctionKey:    [self stepBy:-1]; return;
        case NSPageUpFunctionKey:       [self stepBy:page]; return;
        case NSPageDownFunctionKey:     [self stepBy:-page]; return;
        case NSHomeFunctionKey:         [self stepBy:_minimum - self.value]; return;
        case NSEndFunctionKey:          [self stepBy:_maximum - self.value]; return;
        default: break;
        }
    }
    [super keyDown:e];
}

// VoiceOver's own increment and decrement.
- (BOOL)accessibilityPerformIncrement { [self stepBy:1]; return YES; }
- (BOOL)accessibilityPerformDecrement { [self stepBy:-1]; return YES; }

- (id)accessibilityValue
{
    if (!_text) [self refreshReadout];
    return _text;
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)canBecomeKeyView { return YES; }
@end

// ---------------------------------------------------------------------------
// FRList
// ---------------------------------------------------------------------------

@interface FRTableView : NSTableView
@property (nonatomic, weak) FRList* owner;
@end

@interface FRList ()
- (void)keyFromTable:(NSEvent*)e handled:(BOOL*)handled;
- (NSMenu*)menuForTableRow:(NSInteger)row;
@end

@implementation FRTableView

// A dialog's OK button has Return as its key equivalent, and key equivalents
// are offered before keyDown: - so without this, Return on a row in a list
// that does something with Return (Set Hotkey, in Action Hotkeys) would close
// the dialog instead. Only while the list has the focus, and only for a list
// that has something to do with Return.
- (BOOL)performKeyEquivalent:(NSEvent*)e
{
    const NSEventModifierFlags mods = e.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagOption |
         NSEventModifierFlagControl | NSEventModifierFlagShift);
    if (self.window.firstResponder == self && mods == 0 &&
        (e.keyCode == 36 || e.keyCode == 76) && _owner.onActivate && self.selectedRow >= 0)
    {
        _owner.onActivate(self.selectedRow);
        return YES;
    }
    return [super performKeyEquivalent:e];
}

- (void)keyDown:(NSEvent*)e
{
    BOOL handled = NO;
    [_owner keyFromTable:e handled:&handled];
    if (!handled) [super keyDown:e];
}

- (NSMenu*)menuForEvent:(NSEvent*)e
{
    const NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    const NSInteger row = [self rowAtPoint:p];
    if (row >= 0 && ![self isRowSelected:row])
        [self selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
          byExtendingSelection:NO];
    return [_owner menuForTableRow:row];
}

// VoiceOver's "show menu" (VO+Shift+M) asks the element for its menu.
- (BOOL)accessibilityPerformShowMenu
{
    NSMenu* m = [_owner menuForTableRow:self.selectedRow];
    if (!m) return NO;
    NSRect r = self.selectedRow >= 0 ? [self rectOfRow:self.selectedRow] : self.visibleRect;
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(r) + 20, NSMaxY(r))
                         inView:self];
    return YES;
}
@end

@implementation FRList
{
    FRTableView* _table;
    NSMutableArray<NSNumber*>* _checked;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame]))
    {
        _items = @[];
        _checked = [NSMutableArray array];
        _table = [[FRTableView alloc] initWithFrame:NSZeroRect];
        _table.owner = self;
        NSTableColumn* col = [[NSTableColumn alloc] initWithIdentifier:@"text"];
        col.resizingMask = NSTableColumnAutoresizingMask;
        [_table addTableColumn:col];
        _table.headerView = nil;
        _table.dataSource = self;
        _table.delegate = self;
        _table.allowsEmptySelection = YES;
        _table.allowsMultipleSelection = NO;
        _table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
        _table.usesAlternatingRowBackgroundColors = NO;
        _table.style = NSTableViewStyleFullWidth;
        _table.target = self;
        _table.doubleAction = @selector(doubleClicked:);
        self.documentView = _table;
        self.hasVerticalScroller = YES;
        self.borderType = NSBezelBorder;
    }
    return self;
}

- (NSTableView*)table { return _table; }

- (void)setItems:(NSArray<NSString*>*)items
{
    [self setItems:items checked:nil];
}

- (void)setItems:(NSArray<NSString*>*)items checked:(NSArray<NSNumber*>*)checked
{
    const NSInteger keep = _table.selectedRow;
    _items = [items copy];
    _checked = [NSMutableArray arrayWithCapacity:items.count];
    for (NSUInteger i = 0; i < items.count; ++i)
        [_checked addObject:(checked && i < checked.count) ? checked[i] : @NO];
    [_table reloadData];
    if (keep >= 0 && keep < (NSInteger)items.count)
        [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)keep]
            byExtendingSelection:NO];
}

- (void)setText:(NSString*)text row:(NSInteger)row
{
    if (row < 0 || row >= (NSInteger)_items.count) return;
    NSMutableArray* m = [_items mutableCopy];
    m[(NSUInteger)row] = text;
    _items = m;
    [_table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
                      columnIndexes:[NSIndexSet indexSetWithIndex:0]];
}

- (NSInteger)selectedRow { return _table.selectedRow; }

- (void)setSelectedRow:(NSInteger)row
{
    if (row < 0 || row >= (NSInteger)_items.count) { [_table deselectAll:nil]; return; }
    [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
        byExtendingSelection:NO];
    [_table scrollRowToVisible:row];
}

- (BOOL)isChecked:(NSInteger)row
{
    return row >= 0 && row < (NSInteger)_checked.count && _checked[(NSUInteger)row].boolValue;
}

- (void)setChecked:(BOOL)on row:(NSInteger)row
{
    if (row < 0 || row >= (NSInteger)_checked.count) return;
    _checked[(NSUInteger)row] = @(on);
    [_table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
                      columnIndexes:[NSIndexSet indexSetWithIndex:0]];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tv { return (NSInteger)_items.count; }

- (NSView*)tableView:(NSTableView*)tv viewForTableColumn:(NSTableColumn*)col row:(NSInteger)row
{
    NSString* text = row < (NSInteger)_items.count ? _items[(NSUInteger)row] : @"";
    if (_checkable)
    {
        NSButton* b = [tv makeViewWithIdentifier:@"check" owner:self];
        if (!b)
        {
            b = [NSButton checkboxWithTitle:@"" target:self action:@selector(boxClicked:)];
            b.identifier = @"check";
            b.lineBreakMode = NSLineBreakByTruncatingTail;
        }
        b.title = text;
        b.tag = row;
        b.state = [self isChecked:row] ? NSControlStateValueOn : NSControlStateValueOff;
        return b;
    }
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
    cell.textField.stringValue = text;
    return cell;
}

- (void)boxClicked:(NSButton*)b
{
    const NSInteger row = b.tag;
    if (row < 0 || row >= (NSInteger)_checked.count) return;
    _checked[(NSUInteger)row] = @(b.state == NSControlStateValueOn);
    if (_onToggle) _onToggle(row, b.state == NSControlStateValueOn);
}

- (void)tableViewSelectionDidChange:(NSNotification*)n
{
    if (_onSelect) _onSelect(_table.selectedRow);
}

- (void)doubleClicked:(id)sender
{
    if (_onActivate && _table.clickedRow >= 0) _onActivate(_table.clickedRow);
}

- (void)keyFromTable:(NSEvent*)e handled:(BOOL*)handled
{
    NSString* chars = e.charactersIgnoringModifiers;
    const unichar c = chars.length ? [chars characterAtIndex:0] : 0;
    const NSEventModifierFlags mods = e.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagOption |
         NSEventModifierFlagControl | NSEventModifierFlagShift);
    const NSInteger row = _table.selectedRow;

    if (mods == 0 && (c == '\r' || c == 3) && _onActivate && row >= 0)
    {
        _onActivate(row);
        *handled = YES;
    }
    else if (mods == 0 && (c == NSDeleteCharacter || c == NSDeleteFunctionKey ||
                           c == NSBackspaceCharacter) && _onDelete && row >= 0)
    {
        _onDelete(row);
        *handled = YES;
    }
    else if (mods == 0 && c == ' ' && _checkable && row >= 0)
    {
        const BOOL on = ![self isChecked:row];
        [self setChecked:on row:row];
        if (_onToggle) _onToggle(row, on);
        NSAccessibilityPostNotification(_table, NSAccessibilityValueChangedNotification);
        *handled = YES;
    }
    else if (mods == NSEventModifierFlagShift && c == NSF10FunctionKey)
    {
        *handled = [_table accessibilityPerformShowMenu];
    }
}

- (NSMenu*)menuForTableRow:(NSInteger)row
{
    return _menuForRow ? _menuForRow(row) : nil;
}
@end

// ---------------------------------------------------------------------------
// FRReadout
// ---------------------------------------------------------------------------

@implementation FRReadout
{
    NSTextView* _tv;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame]))
    {
        _tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 400, 80)];
        _tv.editable = NO;
        _tv.selectable = YES;
        _tv.richText = NO;
        _tv.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
        _tv.textContainerInset = NSMakeSize(3, 3);
        _tv.verticallyResizable = YES;
        _tv.horizontallyResizable = NO;
        _tv.autoresizingMask = NSViewWidthSizable;
        _tv.textContainer.widthTracksTextView = YES;
        self.documentView = _tv;
        self.hasVerticalScroller = YES;
        self.borderType = NSBezelBorder;
    }
    return self;
}

- (NSTextView*)textView { return _tv; }

- (void)setText:(NSString*)text
{
    if ([_tv.string isEqualToString:text]) return;
    // Keep the caret where it was, so a reader walking the lines is not
    // thrown back to the top every second.
    NSRange sel = _tv.selectedRange;
    _tv.string = text;
    if (sel.location <= text.length) _tv.selectedRange = NSMakeRange(sel.location, 0);
}

- (NSString*)text { return _tv.string; }
@end

// ---------------------------------------------------------------------------
// A number field that Up and Down step
// ---------------------------------------------------------------------------

@interface FRNumberField : NSTextField
@property (nonatomic) int lo, hi;
@property (nonatomic, weak) NSStepper* stepper;
@end

@implementation FRNumberField
- (BOOL)textView:(NSTextView*)tv doCommandBySelector:(SEL)sel
{
    int delta = 0;
    if (sel == @selector(moveUp:)) delta = 1;
    else if (sel == @selector(moveDown:)) delta = -1;
    else if (sel == @selector(pageUp:) || sel == @selector(scrollPageUp:)) delta = 10;
    else if (sel == @selector(pageDown:) || sel == @selector(scrollPageDown:)) delta = -10;
    if (!delta) return NO;
    int v = self.intValue + delta;
    if (v < _lo) v = _lo;
    if (v > _hi) v = _hi;
    self.intValue = v;
    tv.string = self.stringValue;
    _stepper.intValue = v;
    NSAccessibilityPostNotification(self, NSAccessibilityValueChangedNotification);
    if (self.action) [self sendAction:self.action to:self.target];
    return YES;
}
@end

// ---------------------------------------------------------------------------
// FRDialog
// ---------------------------------------------------------------------------

@interface FRBlockTarget : NSObject
@property (nonatomic, copy) void (^block)(void);
- (void)fire:(id)sender;
@end
@implementation FRBlockTarget
- (void)fire:(id)sender { if (_block) _block(); }
@end

@implementation FRDialog
{
    NSWindow* _window;
    NSStackView* _stack;
    NSMutableArray* _targets;     // keeps block targets alive
    NSView* _firstControl;
    BOOL _running;
    NSButton* _okButton;
    BOOL _live;                   // shown with showLive:
    NSTimer* _pending;            // a coalesced onChange waiting to run
    NSUndoManager* _undo;
}

// The live windows on screen. A live window is nobody's local variable, so
// this is what keeps its dialog alive until it closes.
static NSMutableSet<FRDialog*>* LiveDialogs()
{
    static NSMutableSet<FRDialog*>* set = [NSMutableSet set];
    return set;
}

- (instancetype)initWithTitle:(NSString*)title
{
    if ((self = [super init]))
    {
        _targets = [NSMutableArray array];
        _okTitle = @"OK";
        _cancelTitle = @"Cancel";
        _undo = [[NSUndoManager alloc] init];
        _window = [[FRWindow alloc] initWithContentRect:NSMakeRect(0, 0, 520, 200)
                                              styleMask:NSWindowStyleMaskTitled |
                                                        NSWindowStyleMaskClosable
                                                backing:NSBackingStoreBuffered
                                                  defer:YES];
        _window.title = title;
        _window.releasedWhenClosed = NO;
        _window.delegate = self;
        _window.autorecalculatesKeyViewLoop = YES;

        _stack = [NSStackView stackViewWithViews:@[]];
        _stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        _stack.alignment = NSLayoutAttributeLeading;
        _stack.spacing = 8;
        _stack.edgeInsets = NSEdgeInsetsMake(16, 20, 16, 20);
        _stack.translatesAutoresizingMaskIntoConstraints = NO;
        NSView* content = _window.contentView;
        [content addSubview:_stack];
        [NSLayoutConstraint activateConstraints:@[
            [_stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
            [_stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
            [_stack.topAnchor constraintEqualToAnchor:content.topAnchor],
            [_stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
            [_stack.widthAnchor constraintGreaterThanOrEqualToConstant:460],
        ]];
    }
    return self;
}

- (NSWindow*)window { return _window; }

- (void)noteControl:(NSView*)v
{
    if (!_firstControl) _firstControl = v;
}

// Every control the dialog makes reports its changes here, so a live window's
// onChange hears of them. Harmless in a modal dialog, which has no onChange.
- (void)hook:(NSControl*)c
{
    c.target = self;
    c.action = @selector(controlChanged:);
}

- (void)controlChanged:(id)sender
{
    [self noteChange];
}

- (NSTextField*)labelFor:(NSString*)text
{
    NSTextField* l = [NSTextField labelWithString:text];
    l.alignment = NSTextAlignmentRight;
    [l setContentHuggingPriority:NSLayoutPriorityDefaultHigh
                  forOrientation:NSLayoutConstraintOrientationHorizontal];
    [l.widthAnchor constraintGreaterThanOrEqualToConstant:150].active = YES;
    return l;
}

// Names a control for VoiceOver three ways, because AppKit is not consistent
// about which one a given control answers from: the control's own label, its
// cell's (text fields, popups and buttons are exposed through their cells), and
// the title element - the visible label beside it, which is the relationship
// AppKit itself draws between a label and the control it labels.
static void LabelControl(NSView* control, NSString* text, NSView* titleView)
{
    control.accessibilityLabel = text;
    if ([control isKindOfClass:[NSControl class]])
    {
        NSCell* cell = ((NSControl*)control).cell;
        if (cell) cell.accessibilityLabel = text;
    }
    if (titleView)
    {
        control.accessibilityTitleUIElement = titleView;
        if ([control isKindOfClass:[NSControl class]] && ((NSControl*)control).cell)
            ((NSControl*)control).cell.accessibilityTitleUIElement = titleView;
    }
}

// One labelled row: the label on the left, the control (and anything after it)
// on the right. The label is the control's accessibility label too.
- (void)addLabelled:(NSString*)label control:(NSView*)control extra:(NSView*)extra
{
    NSMutableArray* views = [NSMutableArray array];
    if (label.length)
    {
        NSTextField* l = [self labelFor:label];
        [views addObject:l];
        NSString* clean = [label stringByTrimmingCharactersInSet:
                           [NSCharacterSet characterSetWithCharactersInString:@": "]];
        LabelControl(control, clean, l);
    }
    [views addObject:control];
    if (extra) [views addObject:extra];
    NSStackView* row = [NSStackView stackViewWithViews:views];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeFirstBaseline;
    row.spacing = 8;
    [_stack addArrangedSubview:row];
    [row.widthAnchor constraintEqualToAnchor:_stack.widthAnchor constant:-40].active = YES;
    [self noteControl:control];
}

- (FRSlider*)addSlider:(NSString*)label min:(int)lo max:(int)hi value:(int)v
                  page:(int)page format:(NSString* (^)(int))format
{
    FRSlider* s = [[FRSlider alloc] initWithFrame:NSMakeRect(0, 0, 220, 24)];
    s.minimum = lo;
    s.maximum = hi;
    s.pageStep = page;
    s.format = format;
    [s.widthAnchor constraintGreaterThanOrEqualToConstant:200].active = YES;
    NSTextField* readout = [NSTextField labelWithString:@""];
    // The readout is the slider's value already; VoiceOver should not stop on
    // it as a second element saying the same thing.
    readout.accessibilityElement = NO;
    [readout.widthAnchor constraintGreaterThanOrEqualToConstant:110].active = YES;
    s.readout = readout;
    s.value = v;
    __weak FRDialog* wself = self;
    s.changeHook = ^{ [wself noteChange]; };
    [self addLabelled:label control:s extra:readout];
    return s;
}

- (NSButton*)addCheckbox:(NSString*)label checked:(BOOL)on
{
    NSButton* b = [NSButton checkboxWithTitle:label target:nil action:nil];
    b.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    [self hook:b];
    [self addLabelled:@"" control:b extra:nil];
    return b;
}

- (NSPopUpButton*)addPopup:(NSString*)label items:(NSArray<NSString*>*)items
                  selected:(NSInteger)selected
{
    NSPopUpButton* p = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [p addItemsWithTitles:items];
    // addItemsWithTitles drops duplicates; titles that repeat are added one
    // at a time so every row the caller asked for is there.
    if ((NSInteger)p.numberOfItems != (NSInteger)items.count)
    {
        [p removeAllItems];
        for (NSString* t in items)
        {
            [p.menu addItemWithTitle:t action:nil keyEquivalent:@""];
        }
    }
    if (selected >= 0 && selected < p.numberOfItems) [p selectItemAtIndex:selected];
    [self hook:p];
    [self addLabelled:label control:p extra:nil];
    return p;
}

- (NSTextField*)addTextField:(NSString*)label value:(NSString*)value
{
    NSTextField* t = [NSTextField textFieldWithString:value ? value : @""];
    [t.widthAnchor constraintGreaterThanOrEqualToConstant:260].active = YES;
    // On Return, and when the focus leaves: a live window takes what was
    // typed once it is finished rather than at every keystroke.
    t.cell.sendsActionOnEndEditing = YES;
    [self hook:t];
    [self addLabelled:label control:t extra:nil];
    return t;
}

- (NSSecureTextField*)addSecureField:(NSString*)label value:(NSString*)value
{
    NSSecureTextField* t = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    t.stringValue = value ? value : @"";
    t.cell.sendsActionOnEndEditing = YES;
    [self hook:t];
    [t.widthAnchor constraintGreaterThanOrEqualToConstant:260].active = YES;
    [self addLabelled:label control:t extra:nil];
    return t;
}

- (NSTextField*)addNumberField:(NSString*)label min:(int)lo max:(int)hi value:(int)v
{
    FRNumberField* t = [[FRNumberField alloc] initWithFrame:NSZeroRect];
    t.lo = lo;
    t.hi = hi;
    NSNumberFormatter* f = [[NSNumberFormatter alloc] init];
    f.minimum = @(lo);
    f.maximum = @(hi);
    f.allowsFloats = NO;
    t.formatter = f;
    t.intValue = v;
    [t.widthAnchor constraintEqualToConstant:80].active = YES;
    t.cell.sendsActionOnEndEditing = YES;
    [self hook:t];
    NSStepper* st = [[NSStepper alloc] initWithFrame:NSZeroRect];
    st.minValue = lo;
    st.maxValue = hi;
    st.intValue = v;
    st.increment = 1;
    st.valueWraps = NO;
    // The field is the control; the stepper is its mouse affordance and
    // need not be a second stop for VoiceOver.
    st.accessibilityElement = NO;
    st.refusesFirstResponder = YES;
    t.stepper = st;
    FRBlockTarget* tgt = [FRBlockTarget new];
    __weak NSTextField* wt = t;
    __weak NSStepper* ws = st;
    __weak FRDialog* wd = self;
    tgt.block = ^{ wt.intValue = ws.intValue; [wd noteChange]; };
    st.target = tgt;
    st.action = @selector(fire:);
    [_targets addObject:tgt];
    [self addLabelled:label control:t extra:st];
    return t;
}

- (NSArray<NSButton*>*)addRadios:(NSString*)label items:(NSArray<NSString*>*)items
                        selected:(NSInteger)selected
{
    if (label.length) [self addHeading:label];
    NSMutableArray<NSButton*>* out = [NSMutableArray array];
    NSStackView* group = [NSStackView stackViewWithViews:@[]];
    group.orientation = NSUserInterfaceLayoutOrientationVertical;
    group.alignment = NSLayoutAttributeLeading;
    group.spacing = 4;
    FRBlockTarget* tgt = [FRBlockTarget new];
    [_targets addObject:tgt];
    for (NSUInteger i = 0; i < items.count; ++i)
    {
        NSButton* b = [NSButton radioButtonWithTitle:items[i] target:tgt action:@selector(fire:)];
        b.state = ((NSInteger)i == selected) ? NSControlStateValueOn : NSControlStateValueOff;
        [group addArrangedSubview:b];
        [out addObject:b];
    }
    // Radios sharing an action in one superview are a group: choosing one
    // clears the others, and VoiceOver reads them as "1 of 3".
    __weak FRDialog* wd = self;
    tgt.block = ^{ [wd noteChange]; };
    [_stack addArrangedSubview:group];
    [group setCustomSpacing:0 afterView:group.arrangedSubviews.lastObject];
    if (out.count) [self noteControl:out[0]];
    return out;
}

- (NSTextField*)addNote:(NSString*)text
{
    NSTextField* t = [NSTextField wrappingLabelWithString:text ? text : @""];
    t.selectable = YES;
    t.preferredMaxLayoutWidth = 460;
    [_stack addArrangedSubview:t];
    [t.widthAnchor constraintEqualToAnchor:_stack.widthAnchor constant:-40].active = YES;
    return t;
}

- (FRList*)addList:(NSString*)label rows:(int)visibleRows
{
    if (label.length)
    {
        NSTextField* l = [NSTextField labelWithString:label];
        [_stack addArrangedSubview:l];
    }
    FRList* list = [[FRList alloc] initWithFrame:NSMakeRect(0, 0, 460, 20.0 * visibleRows)];
    list.table.accessibilityLabel = [label stringByTrimmingCharactersInSet:
                                     [NSCharacterSet characterSetWithCharactersInString:@": "]];
    [list.heightAnchor constraintEqualToConstant:22.0 * visibleRows + 4].active = YES;
    [_stack addArrangedSubview:list];
    [list.widthAnchor constraintEqualToAnchor:_stack.widthAnchor constant:-40].active = YES;
    [self noteControl:list.table];
    return list;
}

- (FRReadout*)addReadout:(NSString*)label rows:(int)visibleRows
{
    if (label.length) [_stack addArrangedSubview:[NSTextField labelWithString:label]];
    FRReadout* r = [[FRReadout alloc] initWithFrame:NSMakeRect(0, 0, 460, 18.0 * visibleRows)];
    r.textView.accessibilityLabel = [label stringByTrimmingCharactersInSet:
                                     [NSCharacterSet characterSetWithCharactersInString:@": "]];
    [r.heightAnchor constraintEqualToConstant:18.0 * visibleRows + 8].active = YES;
    [_stack addArrangedSubview:r];
    [r.widthAnchor constraintEqualToAnchor:_stack.widthAnchor constant:-40].active = YES;
    [self noteControl:r.textView];
    return r;
}

- (NSButton*)makeButton:(NSString*)title action:(void (^)(void))action
{
    FRBlockTarget* t = [FRBlockTarget new];
    t.block = action;
    [_targets addObject:t];
    NSButton* b = [NSButton buttonWithTitle:title target:t action:@selector(fire:)];
    return b;
}

- (NSButton*)addButton:(NSString*)title action:(void (^)(void))action
{
    NSButton* b = [self makeButton:title action:action];
    [_stack addArrangedSubview:b];
    [self noteControl:b];
    return b;
}

- (void)addRow:(NSArray<NSView*>*)views
{
    NSStackView* row = [NSStackView stackViewWithViews:views];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 8;
    [_stack addArrangedSubview:row];
    if (views.count) [self noteControl:views[0]];
}

- (NSTextField*)addHeading:(NSString*)text
{
    NSTextField* h = [NSTextField labelWithString:text];
    h.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
    h.accessibilityRole = NSAccessibilityStaticTextRole;
    [_stack addArrangedSubview:h];
    return h;
}

- (void)addView:(NSView*)view
{
    [_stack addArrangedSubview:view];
    [self noteControl:view];
}

// ---- running ----------------------------------------------------------------

- (void)addButtons
{
    // Weakly: the buttons' blocks are kept by the dialog, so a strong self here
    // would keep every dialog ever opened alive, window and all.
    __weak FRDialog* ws = self;
    NSMutableArray* views = [NSMutableArray array];
    NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [views addObject:spacer];

    if (_hasApply)
    {
        NSButton* apply = [self makeButton:@"Apply" action:^{ [ws commit:YES]; }];
        apply.keyEquivalent = @"a";
        apply.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
        apply.toolTip = @"Apply without closing (Command-Shift-A)";
        [views addObject:apply];
    }
    if (_cancelTitle)
    {
        NSButton* cancel = [self makeButton:_cancelTitle action:^{ [ws cancel]; }];
        cancel.keyEquivalent = @"\033";
        [views addObject:cancel];
    }
    _okButton = [self makeButton:_okTitle action:^{ [ws commit:NO]; }];
    _okButton.keyEquivalent = @"\r";
    [views addObject:_okButton];

    NSStackView* row = [NSStackView stackViewWithViews:views];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 10;
    [_stack addArrangedSubview:row];
    [row.widthAnchor constraintEqualToAnchor:_stack.widthAnchor constant:-40].active = YES;
}

- (void)commit:(BOOL)apply
{
    // A text field being edited holds its value in the field editor until it
    // ends editing; ending it now means the commit reads what was typed.
    [_window makeFirstResponder:_window.firstResponder];
    if (_onCommit && !_onCommit(apply)) return;
    if (!apply) [self endWith:YES];
}

- (void)cancel
{
    if (_onCancel) _onCancel();
    [self endWith:NO];
}

- (void)endWith:(BOOL)ok
{
    if (!_running) return;
    _running = NO;
    [NSApp stopModalWithCode:ok ? NSModalResponseOK : NSModalResponseCancel];
    // stopModal only takes effect once the modal loop has an event to finish
    // handling. Called from a button that is that event; called from a timer
    // or a background result it is not, and the dialog would sit there until
    // the next key press. An empty event makes it take effect now.
    NSEvent* nudge = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                        location:NSZeroPoint modifierFlags:0 timestamp:0
                                    windowNumber:0 context:nil subtype:0 data1:0 data2:0];
    [NSApp postEvent:nudge atStart:NO];
}

- (BOOL)windowShouldClose:(NSWindow*)sender
{
    if (_live) return YES;              // nothing to cancel: it is all applied
    [self cancel];
    return NO;
}

- (NSUndoManager*)windowWillReturnUndoManager:(NSWindow*)window
{
    return _undo;
}

- (NSUndoManager*)undoManager { return _undo; }

// ---- live -------------------------------------------------------------------

- (void)noteChange
{
    if (!_onChange) return;
    [_pending invalidate];
    // A pause long enough that a run of arrow presses or a drag becomes one
    // change, short enough that the change is heard as the key is let go.
    __weak FRDialog* ws = self;
    _pending = [NSTimer timerWithTimeInterval:0.15 repeats:NO block:^(NSTimer*) {
        [ws flushChange];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_pending forMode:NSRunLoopCommonModes];
}

- (void)flushChange
{
    if (!_pending) return;
    [_pending invalidate];
    _pending = nil;
    if (_onChange) _onChange();
}

- (void)showLive:(NSWindow*)near
{
    _live = YES;
    ((FRWindow*)_window).escapeCloses = YES;
    [_window layoutIfNeeded];
    NSSize fit = _stack.fittingSize;
    [_window setContentSize:NSMakeSize(MAX(fit.width, 500), fit.height)];
    if (near && near.visible)
    {
        // Beside the window it belongs to, a little down and across, so both
        // can be seen and neither hides the other's title.
        NSRect nf = near.frame;
        [_window setFrameTopLeftPoint:NSMakePoint(NSMinX(nf) + 40, NSMaxY(nf) - 40)];
    }
    else [_window center];
    NSView* focus = _initialFocus ? _initialFocus : _firstControl;
    if (focus) _window.initialFirstResponder = focus;
    [LiveDialogs() addObject:self];
    [_window makeKeyAndOrderFront:nil];
}

- (void)closeLive
{
    if (_live && _window.visible) [_window performClose:nil];
}

- (void)windowWillClose:(NSNotification*)n
{
    if (!_live) return;
    [self flushChange];
    if (_onClose) _onClose();
    _onChange = nil;
    _onClose = nil;
    [_undo removeAllActions];
    // Let go on the next turn, not now: this is the dialog's own delegate
    // method, and dropping the last reference here would free it mid-call.
    FRDialog* me = self;
    PostToMain([me] {
        [me->_targets removeAllObjects];
        me->_window.delegate = nil;
        [LiveDialogs() removeObject:me];
    });
}

- (void)removeAllRows
{
    for (NSView* v in [_stack.arrangedSubviews copy])
    {
        [_stack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    _firstControl = nil;
}

- (void)fitWindow
{
    [_window layoutIfNeeded];
}

- (void)prepareModal
{
    [self addButtons];
    [_window layoutIfNeeded];
    NSSize fit = _stack.fittingSize;
    [_window setContentSize:NSMakeSize(MAX(fit.width, 500), fit.height)];
    NSView* focus = _initialFocus ? _initialFocus : _firstControl;
    if (focus) _window.initialFirstResponder = focus;
}

- (void)finishModal
{
    // Closed, not just hidden, so it leaves the Window menu and cannot be
    // brought back with its buttons still pointing at the caller's locals; and
    // the blocks the dialog was keeping are let go, which is what lets the
    // dialog itself go.
    [_window orderOut:nil];
    _window.delegate = nil;
    [_window close];
    [_targets removeAllObjects];
}

- (BOOL)runModal:(NSWindow*)parent
{
    [self prepareModal];
    if (parent && parent.visible)
    {
        NSRect pf = parent.frame, wf = _window.frame;
        wf.origin.x = NSMidX(pf) - wf.size.width / 2;
        wf.origin.y = NSMidY(pf) - wf.size.height / 2;
        [_window setFrameOrigin:wf.origin];
    }
    else [_window center];

    _running = YES;
    NSModalResponse r = [NSApp runModalForWindow:_window];
    _running = NO;
    [self finishModal];
    if (parent && parent.visible) [parent makeKeyAndOrderFront:nil];
    return r == NSModalResponseOK;
}

- (BOOL)runSheet:(NSWindow*)parent
{
    // No window to hang it on - hidden to the menu bar, or one that already
    // has a sheet - and it is a window of its own instead.
    if (!parent || !parent.visible || parent.attachedSheet) return [self runModal:parent];

    [self prepareModal];
    _running = YES;
    [parent beginSheet:_window completionHandler:nil];
    // Run modally for the sheet, so that the caller gets its answer back the
    // way it would from runModal: - one line, no completion handler.
    NSModalResponse r = [NSApp runModalForWindow:_window];
    _running = NO;
    [parent endSheet:_window];
    [self finishModal];
    return r == NSModalResponseOK;
}
@end

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

// After an alert, the window it was about goes back in front - unless a modal
// dialog is up and that window is not it: an error from Apply names the
// session window, and raising that would put it over its own open dialog.
static void RestoreOwner(NSWindow* owner)
{
    if (!owner || !owner.visible) return;
    NSWindow* modal = NSApp.modalWindow;
    if (modal && modal != owner) { [modal makeKeyAndOrderFront:nil]; return; }
    [owner makeKeyAndOrderFront:nil];
}

void ShowAlert(NSWindow* owner, NSString* message, BOOL error)
{
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = @"FastRoute";
    a.informativeText = message ? message : @"";
    a.alertStyle = error ? NSAlertStyleCritical : NSAlertStyleInformational;
    [a addButtonWithTitle:@"OK"];
    [a runModal];
    RestoreOwner(owner);
}

int AskQuestion(NSWindow* owner, NSString* title, NSString* message,
                NSArray<NSString*>* buttons)
{
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = title ? title : @"FastRoute";
    a.informativeText = message ? message : @"";
    for (NSString* b in buttons) [a addButtonWithTitle:b];
    if (buttons.count > 1) a.buttons.lastObject.keyEquivalent = @"\033";
    const NSModalResponse r = [a runModal];
    RestoreOwner(owner);
    return (int)(r - NSAlertFirstButtonReturn);
}

void HotkeyTone(bool on) { PlayToneAsync(on ? 800 : 400, 50); }

void ApplyBeep() { NSBeep(); }

BOOL PickFolder(NSWindow* owner, NSString* title, std::wstring& path)
{
    NSOpenPanel* p = [NSOpenPanel openPanel];
    p.canChooseDirectories = YES;
    p.canChooseFiles = NO;
    p.canCreateDirectories = YES;
    p.allowsMultipleSelection = NO;
    p.message = title;
    p.prompt = @"Choose";
    if (!path.empty())
    {
        NSString* cur = NS(ResolveRecordFolder(path));
        p.directoryURL = [NSURL fileURLWithPath:cur isDirectory:YES];
    }
    if ([p runModal] != NSModalResponseOK || !p.URL) return NO;
    path = WS(p.URL.path);
    return YES;
}

void Announce(NSString* text)
{
    if (!text.length) return;
    NSAccessibilityPostNotificationWithUserInfo(
        NSApp.mainWindow ? (id)NSApp.mainWindow : (id)NSApp,
        NSAccessibilityAnnouncementRequestedNotification,
        @{ NSAccessibilityAnnouncementKey: text,
           NSAccessibilityPriorityKey: @(NSAccessibilityPriorityMedium) });
}

// ---------------------------------------------------------------------------
// util.h's message boxes, which the core calls from any thread
// ---------------------------------------------------------------------------

static void OnMain(void (^block)(void))
{
    if ([NSThread isMainThread]) block();
    else PostToMain(block);
}

void ErrorBox(WindowHandle owner, const std::wstring& msg)
{
    LogError(msg);
    NSString* m = NS(msg);
    NSWindow* w = (__bridge NSWindow*)owner;
    OnMain(^{ ShowAlert(w, m, YES); });
}

void InfoBox(WindowHandle owner, const std::wstring& msg)
{
    NSString* m = NS(msg);
    NSWindow* w = (__bridge NSWindow*)owner;
    OnMain(^{ ShowAlert(w, m, NO); });
}

// ---------------------------------------------------------------------------
// FRWindow
// ---------------------------------------------------------------------------

@implementation FRWindow

// True when the focus is somewhere typing goes, which is where Command-Z
// belongs to the text rather than to the list of removals.
- (BOOL)editingText
{
    NSResponder* r = self.firstResponder;
    if ([r isKindOfClass:[NSTextView class]])
        return ((NSTextView*)r).isEditable;
    return NO;
}

// A window with no removal stack - a live parameters window - undoes through
// its undo manager like any other Mac window.
- (BOOL)usesUndoManager
{
    return [self editingText] || !_removalUndo;
}

- (void)undo:(id)sender
{
    if ([self usesUndoManager]) { [self.undoManager undo]; return; }
    if (_removalUndo && [_removalUndo removalUndoTitle]) [_removalUndo undoRemoval];
    else NSBeep();
}

- (void)redo:(id)sender
{
    if ([self usesUndoManager]) { [self.undoManager redo]; return; }
    if (_removalUndo && [_removalUndo removalRedoTitle]) [_removalUndo redoRemoval];
    else NSBeep();
}

- (BOOL)validateMenuItem:(NSMenuItem*)item
{
    if (item.action == @selector(undo:) || item.action == @selector(redo:))
    {
        const BOOL isUndo = item.action == @selector(undo:);
        if ([self usesUndoManager])
        {
            NSUndoManager* um = self.undoManager;
            item.title = isUndo ? (um.undoMenuItemTitle ?: @"Undo")
                                : (um.redoMenuItemTitle ?: @"Redo");
            return isUndo ? um.canUndo : um.canRedo;
        }
        NSString* t = isUndo ? [_removalUndo removalUndoTitle] : [_removalUndo removalRedoTitle];
        item.title = t ? t : (isUndo ? @"Undo" : @"Redo");
        return t != nil;
    }
    return [super validateMenuItem:item];
}

- (void)cancelOperation:(id)sender
{
    if (_escapeCloses) [self performClose:sender];
}

- (void)keyDown:(NSEvent*)e
{
    // Escape that reached the window unhandled.
    if (e.keyCode == 53 && !(e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask &
                             ~NSEventModifierFlagFunction))
    {
        [self cancelOperation:self];
        return;
    }
    [super keyDown:e];
}
@end
