#pragma once
// ---------------------------------------------------------------------------
// The shared AppKit toolkit.
//
// Every dialog in FastRoute is built from these, so that every one of them
// behaves the same way under VoiceOver and from the keyboard:
//
//  * A control is labelled by the words beside it. The label text is set as
//    the control's accessibilityLabel, so VoiceOver says "Threshold, -40 dB,
//    slider" rather than "slider".
//  * A slider says what it is set to - "250 Hz", "hard left", "-6 dB" - not
//    where its thumb is. FRSlider overrides accessibilityValue with the same
//    string the readout beside it shows, set in the same call, so the two can
//    never disagree. This is the macOS form of the Windows build's MSAA value
//    annotation (SetSliderReadout).
//  * Up and Page Up raise a slider; Down and Page Down lower it; Home and End
//    go to the ends. Every key that moves a value moves it the way its name
//    says.
//  * A read-only field that a screen reader has to be able to walk a line at
//    a time is an NSTextView (FRReadout), not a label.
//  * See "three ways to put it on screen" below: live windows with no buttons,
//    sheets with buttons named for their action, Return and Escape as usual.
//
// FRDialog lays out one control per row, top to bottom, with the label on the
// left - the order VoiceOver walks it in is the order it reads on screen.
// ---------------------------------------------------------------------------
#import <Cocoa/Cocoa.h>
#include <string>
#include <vector>

// ---- sliders --------------------------------------------------------------

@interface FRSlider : NSSlider
// Whole-number steps between min and max, as every FastRoute slider has.
@property (nonatomic) int value;
@property (nonatomic) int minimum;
@property (nonatomic) int maximum;
@property (nonatomic) int pageStep;
// What the value reads as: "-6 dB". Called whenever the value changes.
@property (nonatomic, copy) NSString* (^format)(int value);
// The text beside it, kept equal to accessibilityValue. May be nil.
@property (nonatomic, weak) NSTextField* readout;
// Called after the value changes, by the user or by setValue:.
@property (nonatomic, copy) void (^onChange)(void);
// Re-reads `format`. For a readout that depends on something else as well -
// the compressor's automatic makeup depends on two other sliders.
- (void)refreshReadout;
// Sets the words explicitly, for a value `format` cannot express alone.
- (void)setReadoutText:(NSString*)text;
@end

// ---- lists ----------------------------------------------------------------

// A single-column list, optionally with a checkbox per row. The rows are
// strings; the caller keeps whatever they stand for in a parallel vector.
@interface FRList : NSScrollView <NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, readonly) NSTableView* table;
@property (nonatomic, copy) NSArray<NSString*>* items;
@property (nonatomic) BOOL checkable;
@property (nonatomic) NSInteger selectedRow;          // -1 for none
@property (nonatomic, copy) void (^onSelect)(NSInteger row);
// Return, or a double click.
@property (nonatomic, copy) void (^onActivate)(NSInteger row);
// Delete or Forward Delete.
@property (nonatomic, copy) void (^onDelete)(NSInteger row);
// Space on a checkable list toggles; this is told afterwards.
@property (nonatomic, copy) void (^onToggle)(NSInteger row, BOOL checked);
// The context menu for a row (-1 for none), shown by a right click, by
// Shift+F10, and by VoiceOver's VO+Shift+M.
@property (nonatomic, copy) NSMenu* (^menuForRow)(NSInteger row);
- (BOOL)isChecked:(NSInteger)row;
- (void)setChecked:(BOOL)checked row:(NSInteger)row;
- (void)setItems:(NSArray<NSString*>*)items checked:(NSArray<NSNumber*>*)checked;
// Rewrites one row's text in place, keeping the selection.
- (void)setText:(NSString*)text row:(NSInteger)row;
@end

// ---- a read-only text field that can be walked by line --------------------

@interface FRReadout : NSScrollView
@property (nonatomic, readonly) NSTextView* textView;
// Only touches the view when the text has changed, so VoiceOver does not
// re-announce the same words every second.
- (void)setText:(NSString*)text;
- (NSString*)text;
@end

// ---- dialogs --------------------------------------------------------------

@interface FRDialog : NSObject <NSWindowDelegate>
- (instancetype)initWithTitle:(NSString*)title;
@property (nonatomic, readonly) NSWindow* window;

// Rows, top to bottom. Each returns the control so the caller can keep it.
- (FRSlider*)addSlider:(NSString*)label min:(int)lo max:(int)hi value:(int)v
                  page:(int)page format:(NSString* (^)(int value))format;
- (NSButton*)addCheckbox:(NSString*)label checked:(BOOL)on;
- (NSPopUpButton*)addPopup:(NSString*)label items:(NSArray<NSString*>*)items
                  selected:(NSInteger)selected;
- (NSTextField*)addTextField:(NSString*)label value:(NSString*)value;
- (NSSecureTextField*)addSecureField:(NSString*)label value:(NSString*)value;
// A number field with a stepper; Up and Down step it too.
- (NSTextField*)addNumberField:(NSString*)label min:(int)lo max:(int)hi value:(int)v;
// Radio buttons, one per row, under a label; returns them in order.
- (NSArray<NSButton*>*)addRadios:(NSString*)label items:(NSArray<NSString*>*)items
                        selected:(NSInteger)selected;
// Wrapping, selectable static text: a note under a control, or an
// explanation. Selectable so VoiceOver can read it by line.
- (NSTextField*)addNote:(NSString*)text;
- (FRList*)addList:(NSString*)label rows:(int)visibleRows;
- (FRReadout*)addReadout:(NSString*)label rows:(int)visibleRows;
- (NSButton*)addButton:(NSString*)title action:(void (^)(void))action;
// Several controls side by side - buttons under a list, say.
- (void)addRow:(NSArray<NSView*>*)views;
// A bold heading that starts a group of rows.
- (NSTextField*)addHeading:(NSString*)text;
- (void)addView:(NSView*)view;
// A button not in a row of its own, for addRow:.
- (NSButton*)makeButton:(NSString*)title action:(void (^)(void))action;

// Buttons. OK and Cancel are always there; Apply when hasApply is set before
// runModal. The title of OK can be changed ("Save", "Update").
@property (nonatomic) BOOL hasApply;
@property (nonatomic, copy) NSString* okTitle;
@property (nonatomic, copy) NSString* cancelTitle;   // nil hides Cancel
// Reads the fields. `apply` is YES for Apply, NO for OK. Return NO to keep the
// dialog open - a field that does not read, say, after saying why.
@property (nonatomic, copy) BOOL (^onCommit)(BOOL apply);
@property (nonatomic, copy) void (^onCancel)(void);
// The control that has focus when the dialog opens. The first control if nil.
@property (nonatomic, weak) NSView* initialFocus;

// ---- three ways to put it on screen --------------------------------------
//
// FastRoute follows the Mac's conventions rather than Windows' OK/Apply/Cancel:
//
//  * showLive: - a window that edits something in place. No buttons: every
//    change takes effect as it is made (onChange), Command-Z undoes, and
//    Escape or Command-W closes it. Block parameters and Settings work this
//    way. Non-modal: the windows underneath stay usable.
//  * runSheet: - a question that creates or confirms something: a name, a
//    hotkey, a scheduled event. A sheet on `parent`, with its buttons named
//    for what they do (okTitle "Create", "Save"; cancelTitle "Cancel").
//    Return is the action, Escape is Cancel. Synchronous, like runModal.
//  * runModal: - the same as a sheet but in a window of its own, for when
//    there is no window to attach a sheet to.

// Modal, over `parent` (which may be nil). YES for OK, NO for Cancel.
- (BOOL)runModal:(NSWindow*)parent;
// As runModal:, but as a sheet on `parent` when it is on screen (and a window
// of its own otherwise). YES for the action button, NO for Cancel.
- (BOOL)runSheet:(NSWindow*)parent;
// Ends a running modal dialog or sheet from code, as OK (YES) or Cancel (NO).
- (void)endWith:(BOOL)ok;

// ---- live windows ---------------------------------------------------------

// Called after the user changes something, coalesced: a run of slider steps
// or keystrokes becomes one call a moment after they stop (and one more as
// the window closes, if a change is still pending). Read the fields and put
// them into effect here - the one place they are read, as onCommit was.
@property (nonatomic, copy) void (^onChange)(void);
// Called once, as the window closes for any reason (after any pending
// onChange has run).
@property (nonatomic, copy) void (^onClose)(void);
// Every control made by the add... methods tells onChange about itself:
// sliders, checkboxes, popups, radios, number fields, and text fields (on
// Return or when the focus leaves). A control whose target and action the
// caller sets itself is the caller's to report, with noteChange.
- (void)noteChange;
// Runs a pending onChange now rather than after the pause.
- (void)flushChange;
// Shows the window, non-modal, near `near` (which may be nil), and keeps the
// dialog alive until it closes. The window's undo manager is the dialog's
// own `undoManager`: register undo actions on it as changes are made, and
// Command-Z in this window undoes them.
- (void)showLive:(NSWindow*)near;
@property (nonatomic, readonly) NSUndoManager* undoManager;
// Closes a live window from code (its block was removed, say).
- (void)closeLive;
// Empties the window, so that its rows can be built again from scratch - an
// undo that changes which controls make sense, say. The caller then adds the
// rows again; focus is not moved.
- (void)removeAllRows;
@end

// ---- small helpers --------------------------------------------------------

// A message box. Main thread only; ErrorBox and InfoBox in util.h are the
// thread-safe forms that call these.
void ShowAlert(NSWindow* owner, NSString* message, BOOL error);
// A question with two or three buttons; returns 0 for the first, 1 for the
// second, 2 for the third. The first is the default (Return), and the last
// is Escape.
int AskQuestion(NSWindow* owner, NSString* title, NSString* message,
                NSArray<NSString*>* buttons);
// The 800 Hz "done" and 400 Hz "not" tones every hotkey answers with.
void HotkeyTone(bool on);
// The short confirmation Apply gives.
void ApplyBeep();
// A folder picker. YES with `path` set when one was chosen.
BOOL PickFolder(NSWindow* owner, NSString* title, std::wstring& path);
// Says something through VoiceOver without moving focus - for the status line
// changes that a sighted user would notice on screen.
void Announce(NSString* text);

// ---- removal undo ---------------------------------------------------------

// What a window's Undo and Redo mean when no text field has the focus: the
// last removal, named. Both the main window (sessions) and each session
// window (blocks) have their own stack; see UndoStack in model.h.
@protocol FRRemovalUndoTarget <NSObject>
// "Undo Removing Microphone", or nil when there is nothing to undo.
- (NSString*)removalUndoTitle;
- (NSString*)removalRedoTitle;
- (void)undoRemoval;
- (void)redoRemoval;
@end

// The window class for the main window and the session windows. Its undo:
// and redo: go to the text being edited when an editable text field or view
// has the focus - so Command-Z in a name field undoes typing - and to
// `removalUndo` otherwise, retitling the Edit menu items to say what they
// will do, and greying them when there is nothing.
@interface FRWindow : NSWindow
@property (nonatomic, weak) id<FRRemovalUndoTarget> removalUndo;
// Escape: YES closes the window (a session window), NO ignores it (the main
// window, where Escape pressed one window too many used to quit FastRoute).
@property (nonatomic) BOOL escapeCloses;
@end
