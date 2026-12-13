#pragma once
// ---------------------------------------------------------------------------
// The contract between the pieces of the macOS user interface.
//
// The Windows build's app.h, re-expressed for AppKit. Every function here has
// a Windows counterpart of the same name and the same meaning; what changed is
// only HWND -> NSWindow*, and a few Win32 mechanics (message loops, WM_APP
// messages, accelerator tables) that AppKit does not have and does not need.
//
// Which file implements what:
//   sessions_runtime.mm  running engines, startup sessions, saving the store
//   appdelegate.mm       NSApplication delegate, the menu bar, single instance
//   sessions_window.mm   the main window: Sessions and Schedule tabs
//   session_window.mm    one session: blocks library, block list, status
//   block_dialogs.mm     every block's live parameters window (OpenBlockParams)
//   plugin_dialog.mm     an external plugin's parameters, in that window
//   dialogs.mm           settings, hotkeys, schedule events, prompts, error
//                        log, about, export/import, confirm exit, record folder
//   statusitem.mm        the menu bar item, which is the Windows tray icon
//   hotkeys.mm           global (Carbon) and window-scoped hotkeys
//   scheduler.mm         the schedule's clock
//   updater_ui.mm        Check for Updates and the timed checks
//   controls.mm          the shared toolkit in controls.h
//
// Everything here is main-thread only unless it says otherwise.
// ---------------------------------------------------------------------------
#import <Cocoa/Cocoa.h>
#include <functional>
#include <string>
#include <vector>

#include "util.h"
#include "model.h"
#include "audio/audio.h"

// ---- strings --------------------------------------------------------------
NSString*    NS(const std::wstring& s);
NSString*    NS(const wchar_t* s);
std::wstring WS(NSString* s);

// ---- running engines (sessions_runtime.mm) --------------------------------
bool StartSession(NSWindow* owner, int sessionId);
void StopSession(int sessionId);
void StopAllSessions();
bool SessionRunning(int sessionId);
bool AnySessionRunning();
bool SessionStatus(int sessionId, Engine::Status* st);
// Pushes edits into a running session without a restart. No-op when stopped.
bool ApplyLiveEdit(NSWindow* owner, int sessionId);
// The same, with nothing to report to: errors go to the log.
void ApplyLiveEditQuiet(int sessionId);
bool PerformBlockAction(int sessionId, int blockIndex, int action);
bool StartSessionSilently(int sessionId, std::wstring* err);
void RunStartupSessions();
// Puts the system's effect Audio Units into the blocks library's plugin list,
// keeping the CLAP and VST3 plugins the last Scan found. Loads nothing. True if
// the list changed (and was saved).
bool RefreshAudioUnits();
// Calls RefreshAudioUnits whenever the system's Audio Unit registry changes -
// an Audio Unit installed or removed while FastRoute is open.
void WatchAudioUnits();
// Refreshes every list that shows run state, and the hotkey table.
void NotifySessionStateChanged(int sessionId);
// g_store.Save(), then re-registers every hotkey. An error is put on screen
// over `owner` (or logged, when owner is null) and false returned.
bool SaveStore(NSWindow* owner);

// ---- scheduler (scheduler.mm) ---------------------------------------------
void SchedulerStart();                 // the timer, a few times a minute
void SchedulerTick();
void SchedulerForget(int eventId);
void ScheduleMarkCurrent(ScheduleEvent& e);
long long ScheduleNowMinutes();
std::wstring ScheduleNextText(const ScheduleEvent& e);

// ---- the menu bar item (statusitem.mm) ------------------------------------
// FastRoute hides to the menu bar the way the Windows build hides to the
// notification area: every window goes, sessions keep running, and the item
// exists only while hidden. Its menu offers Show, Settings and Quit.
bool IsHiddenToTray();
void HideToTray();
void ShowFromTray();
void ToggleTray();
void TrayUpdateTip();                  // "FastRoute - 2 sessions running"

// ---- hotkeys (hotkeys.mm) -------------------------------------------------
// Registers g_store.settings.showHide as a global hotkey, replacing any
// previous one. False, with a reason, when the system refuses it.
bool ApplyAppHotkey(std::wstring* err);
void UnregisterAppHotkey();
// Registers every session and block hotkey in the document (and the action
// keys of running sessions), replacing the previous set.
void RefreshItemHotkeys();
void ClearItemHotkeys();
// Installs the local event monitor that reads window-scoped keys while a
// FastRoute window is key. Called once at launch.
void InstallWindowHotkeyMonitor();
// True when `vk` (a Windows virtual-key code, as the document stores keys)
// has a key on a Mac keyboard; MacKeyCodeForVk gives its kVK_* code, or -1.
int  MacKeyCodeForVk(int vk);
// The hotkey a key event is, in the document's terms: mods as HK_* bits and
// the key as a Windows virtual-key code. False for a key with no such code.
bool HotkeyFromEvent(NSEvent* e, int* mods, int* vk);

// ---- windows --------------------------------------------------------------
NSWindow* MainWindow();
void ShowMainWindow();                 // brings it (and session windows) back
void OpenSessionWindow(int sessionId);
void CloseSessionWindow(int sessionId);
void CloseAllSessionWindows();
void SetSessionWindowsVisible(bool show);
NSWindow* SessionWindowFor(int sessionId);
int  SessionWindowIdFor(NSWindow* w);  // 0 if it is not a session window
void RefreshMainList();
void RefreshScheduleList();
void RefreshSessionWindow(int sessionId);
// Everything remembered about removals from one session's block list, dropped.
void ForgetBlockUndo(int sessionId);
// Selects the session in the main window's list, for an undo or an import.
void SelectSessionInMainList(int sessionId);

// ---- dialogs --------------------------------------------------------------
// The questions below are sheets on `parent` (a window of their own when it is
// not on screen), synchronous, with a button named for what it does; true when
// it was pressed and the value written back, false for Cancel.
//
// A name. The button is named from the caption: "New ..." creates, "Rename
// ..." renames, "Add ..." and "Exclude ..." add, anything else saves.
// `allowEmpty` is for a block's own name, where clearing it means "call it by
// its type again"; everywhere else an empty name is refused.
bool PromptForName(NSWindow* parent, NSString* caption, NSString* label,
                   std::wstring& name, bool allowEmpty = false);

// A block's parameters, in a live window of their own beside `near` (its
// session window). There are no OK, Apply or Cancel buttons: every change is
// saved and pushed into the running session as it is made, Command-Z undoes
// it, and Escape or Command-W closes the window. It is not modal, and this
// returns as soon as the window is up - nothing may assume the edit is over.
//
// The window finds its block by uid (Block::uid) every time, so it follows the
// block however the list is changed around it, and closes when the block or
// its session goes. One window per block: asking again for a block whose
// window is open brings that window forward. Plugin blocks are built by
// plugin_dialog.mm, the rest by block_dialogs.mm.
void OpenBlockParams(NSWindow* near, int sessionId, unsigned int blockUid);
// Closes every parameters window of one session's blocks, as its session
// window closes.
void CloseBlockParams(int sessionId);
// Brings a session's parameters windows up to date after the document was
// changed by something other than them - a hotkey, the list, an undo: a
// window whose block has gone closes, a renamed block or session is retitled,
// and a changed setting is shown. Called by RefreshSessionWindow; a window
// whose own change caused the refresh is left exactly as it is.
void SyncBlockParams(int sessionId);

enum HotkeyFor
{
    HF_SESSION = 0,     // starts and stops the session
    HF_BLOCK   = 1,     // switches one block on and off
    HF_ACTION  = 2,     // does something to a running block
};
// `what` completes "Hotkey for ...". The button is Set.
bool EditHotkey(NSWindow* parent, const std::wstring& what, Hotkey& hk, int forWhat);
// Every action key of one block; Save. Each key's own question is a sheet on
// this one.
bool EditBlockActions(NSWindow* parent, Block& b);
// Add for an event the schedule does not have yet (by e.id), Save for one it
// does.
bool EditScheduleEvent(NSWindow* parent, ScheduleEvent& e);

// Command+Shift+O: reveal the folder a session's Recorder writes into.
// `preferBlock` is the selected block, or -1.
void OpenRecordFolder(NSWindow* owner, int sessionId, int preferBlock);

// Export and import one session as a .fastroute file. The panels are sheets
// on `owner` and neither waits for them: an export writes the file, and an
// import adds the session, selects it in the main window and opens it, once
// the panel has been answered.
void ExportSession(NSWindow* owner, const Session& s);
void ImportSession(NSWindow* owner);

// Ordinary windows, one of each, non-modal: asked for again, the open one
// comes forward. Settings puts each change into effect and saves it as it is
// made; `near` is the window it opens beside, and may be nil.
void ShowAboutDialog();
void ShowErrorLogDialog();
void ShowSettingsDialog(NSWindow* near);

// Asks before quitting while sessions are running, as a sheet on the window in
// front (or an alert of its own when `owner` is nil), and waits for the
// answer. True to go ahead.
bool ConfirmExitWhileRunning(NSWindow* owner, bool forUpdate = false);

// ---- updating (updater_ui.mm) ---------------------------------------------
void ShowCheckForUpdates(bool silent);
void StartUpdateChecks();
void StopUpdateChecks();
void CheckForUpdatesOnStartup();

// ---- quitting -------------------------------------------------------------
// Set once a quit has been agreed to (by the exit question, or by an update
// that already asked), so applicationShouldTerminate does not ask again.
extern bool g_quitAgreed;

// ---------------------------------------------------------------------------
// The menu bar, and who answers it
//
// macOS has one menu bar for the whole application, built by appdelegate.mm.
// Its items send these actions to the first responder (target nil), so
// whichever window is in front answers through the responder chain and
// enables or retitles the item in validateMenuItem: - "Run Session" against
// "Stop Session", "Undo Removing Microphone". A window that does not answer an
// action has the item greyed out, which is how the Block menu is dead in the
// main window.
//
//   FastRoute  About FastRoute                showAbout:
//              Check for Updates...           checkForUpdates:
//              Settings...            Cmd-,   showSettings:
//              Hide to Menu Bar       Cmd-H   hideToTray:
//              Quit FastRoute         Cmd-Q   terminate:
//   File       New Session            Cmd-N   newSession:
//              New Scheduled Event  Sh-Cmd-N  newScheduledEvent:
//              Import Session...      Cmd-I   importSession:
//              Export Session...      Cmd-E   exportSession:
//              Close Window           Cmd-W   performClose:
//   Edit       Undo                   Cmd-Z   undo:
//              Redo                 Sh-Cmd-Z  redo:   (and Cmd-Y, redo:)
//              Cut / Copy / Paste     Cmd-X/C/V   cut: copy: paste:
//              Paste Above          Sh-Cmd-V  pasteAbove:
//              Delete                         delete:
//              Select All             Cmd-A   selectAll:
//   Session    Open                           openSession:
//              Run Session / Stop     Cmd-R   runStopSession:
//              Run at Startup (check)         toggleRunAtStartup:
//              Resume at Startup If It Was Running (check)
//                                             toggleResumeAtStartup:
//              Session Hotkey...              editSessionHotkey:
//              Rename...              F2      renameItem:
//              Delete Session                 deleteSession:
//              Open Recording Folder Sh-Cmd-O openRecordFolder:
//   Block      Add to Session                 addBlock:
//              Edit Parameters...             editBlock:
//              Enabled (check)                toggleBlockEnabled:
//              Move Up               Cmd-Up   moveBlockUp:
//              Move Down             Cmd-Down moveBlockDown:
//              Volume Up             Opt-Up   volumeUp:
//              Volume Down           Opt-Down volumeDown:
//              Block Hotkey...                editBlockHotkey:
//              Action Hotkeys...              editActionHotkeys:
//              Remove Block                   removeBlock:
//   Window     Minimize, Zoom, Sessions (Cmd-0: showMainWindow:), window list
//   Help       FastRoute Help                 showHelp:
//              Error Log                      showErrorLog:
//
// cut:, copy:, paste: and delete: are the standard selectors on purpose: when
// a text field has the focus it answers them itself, so Command-C in a field
// copies text and in the block list copies the block - the Windows rule, got
// for nothing. undo: and redo: are the same, through FRWindow (controls.h).
//
// Return, Space, Delete and Shift-F10 in the lists are handled by the lists
// themselves (FRList, or the session window's own tables), not the menu.
// Escape closes a session window and does nothing in the main window.
// ---------------------------------------------------------------------------
@protocol FRMenuActions
@optional
- (IBAction)showAbout:(id)sender;
- (IBAction)checkForUpdates:(id)sender;
- (IBAction)showSettings:(id)sender;
- (IBAction)hideToTray:(id)sender;
- (IBAction)newSession:(id)sender;
- (IBAction)newScheduledEvent:(id)sender;
- (IBAction)importSession:(id)sender;
- (IBAction)exportSession:(id)sender;
- (IBAction)pasteAbove:(id)sender;
- (IBAction)openSession:(id)sender;
- (IBAction)runStopSession:(id)sender;
- (IBAction)toggleRunAtStartup:(id)sender;
- (IBAction)toggleResumeAtStartup:(id)sender;
- (IBAction)editSessionHotkey:(id)sender;
- (IBAction)renameItem:(id)sender;
- (IBAction)deleteSession:(id)sender;
- (IBAction)openRecordFolder:(id)sender;
- (IBAction)addBlock:(id)sender;
- (IBAction)editBlock:(id)sender;
- (IBAction)toggleBlockEnabled:(id)sender;
- (IBAction)moveBlockUp:(id)sender;
- (IBAction)moveBlockDown:(id)sender;
- (IBAction)volumeUp:(id)sender;
- (IBAction)volumeDown:(id)sender;
- (IBAction)editBlockHotkey:(id)sender;
- (IBAction)editActionHotkeys:(id)sender;
- (IBAction)removeBlock:(id)sender;
- (IBAction)showMainWindow:(id)sender;
- (IBAction)showHelp:(id)sender;
- (IBAction)showErrorLog:(id)sender;
@end
