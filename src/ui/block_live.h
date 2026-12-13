#pragma once
// ---------------------------------------------------------------------------
// A block's live parameters window, as block_dialogs.mm and plugin_dialog.mm
// share it
//
// block_dialogs.mm owns the window: finding the block by uid, writing changes
// into the document, saving, pushing them into the running session, undo, and
// keeping up with changes made elsewhere. What differs by block type is only
// which rows the window has and how they are read, and that is a builder:
// it adds rows to the window's dialog for the block it is given and returns
// the one function that reads every one of them back. The builder is run
// again from scratch - after removeAllRows - whenever the block changes under
// the window (an undo, a hotkey, the list), so it must build everything it
// shows from the block it is handed and nothing else.
//
// Private to those two files; the rest of the interface sees OpenBlockParams
// and its neighbours in app.h.
// ---------------------------------------------------------------------------
#import "controls.h"
#include "app.h"

#include <memory>
#include <string>

// Reads every field of the window into `e`, which arrives as a copy of the
// block as the document has it now. A field that cannot be used is left as
// it was and the reason added to `why`; something worth knowing about a value
// that is used anyway (a host that does not resolve, a folder not made yet)
// goes in `why` too. Either way the window shows it and logs it.
typedef void (^FRReadFields)(Block& e, std::wstring& why);

@interface FRBlockWindow : NSObject
{
@public
    // Something a builder keeps for the life of the window rather than of one
    // build: the network listener a receive block's list is filled from, say,
    // which should not lose what it has heard because an undo rebuilt the rows.
    std::shared_ptr<void> state;
}
@property (nonatomic, readonly) FRDialog* dialog;
@property (nonatomic, readonly) int sessionId;
@property (nonatomic, readonly) unsigned int uid;
// The same, for an Objective-C object: the plugin window's controller.
@property (nonatomic, strong) id keep;
// The two controls almost every block has. A change made elsewhere to just
// these - a hotkey switching the block off, Option-Up in the list - is shown
// by setting them, rather than by rebuilding the window under the reader.
@property (nonatomic, weak) NSButton* enabledBox;
@property (nonatomic, weak) FRSlider* volumeSlider;

// The block as the document has it now. False when it has gone.
- (bool)current:(Block*)out;
// Runs when this build's rows go away: before a rebuild, and as the window
// closes. For timers and the like that belong to one set of controls.
- (void)onTeardown:(void (^)(void))block;
// Runs once, as the window closes.
- (void)onClose:(void (^)(void))block;
// Writes `b` in as a change of its own, undone as "Undo <what>". For an edit
// the rows do not read - the action hotkeys a Buffer block's button edits.
- (void)commit:(const Block&)b named:(NSString*)what;
// Says something in the window's note line, and logs it: a device that
// refused a setting, which is not a field of the block and so is not `why`.
- (void)tell:(const std::wstring&)text;
@end

// The plugin block's builder, in plugin_dialog.mm.
FRReadFields BuildPluginParams(FRBlockWindow* w, const Block& b);
