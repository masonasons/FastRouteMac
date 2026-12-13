// ---------------------------------------------------------------------------
// The application delegate and the menu bar
//
// What the Windows build did in wWinMain and in the main dialog's WM_INITDIALOG
// and WM_CLOSE: everything that happens once at launch and once at quit, and
// the menus. macOS has one menu bar for the whole application rather than a
// menu per window, so it is built here, once, exactly as the table in app.h
// lays it out. Its items send their actions to the first responder (target
// nil), so whichever window is in front answers them, and enables or retitles
// them in validateMenuItem:.
//
// The few actions that mean the same whichever window is in front - About,
// Settings, Hide, Help, New Session - are answered here, at the end of the
// responder chain, so they work from every window.
// ---------------------------------------------------------------------------
#include "app.h"
#include "controls.h"

bool g_quitAgreed = false;

// sessions_window.mm
void CreateMainWindow();
void StopMainWindowClock();
void MainNewSession();
void MainNewScheduledEvent();
void MainImportSession();
// main.mm
extern NSString* const FRShowRequestNotification;
NSString* SoleInstanceLockPath();

@interface FRAppDelegate : NSObject <NSApplicationDelegate, NSMenuItemValidation,
                                     FRMenuActions>
@end

// ---------------------------------------------------------------------------
// Building the menu bar
// ---------------------------------------------------------------------------

static NSString* KeyChar(unichar c) { return [NSString stringWithCharacters:&c length:1]; }

static NSMenuItem* Add(NSMenu* m, NSString* title, SEL action, NSString* key = @"",
                       NSEventModifierFlags mods = NSEventModifierFlagCommand)
{
    NSMenuItem* it = [[NSMenuItem alloc] initWithTitle:title action:action
                                         keyEquivalent:key ? key : @""];
    if (key.length) it.keyEquivalentModifierMask = mods;
    [m addItem:it];
    return it;
}

static NSMenu* Submenu(NSMenu* bar, NSString* title)
{
    NSMenuItem* top = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    NSMenu* m = [[NSMenu alloc] initWithTitle:title];
    top.submenu = m;
    [bar addItem:top];
    return m;
}

static void BuildMenuBar()
{
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand;
    const NSEventModifierFlags shiftCmd = cmd | NSEventModifierFlagShift;
    const NSEventModifierFlags opt = NSEventModifierFlagOption;

    NSMenu* bar = [[NSMenu alloc] initWithTitle:@"Main Menu"];

    // The application menu. Its title is replaced by the application's name.
    NSMenu* app = Submenu(bar, @"FastRoute");
    Add(app, @"About FastRoute", @selector(showAbout:));
    [app addItem:[NSMenuItem separatorItem]];
    Add(app, @"Check for Updates...", @selector(checkForUpdates:));
    [app addItem:[NSMenuItem separatorItem]];
    Add(app, @"Settings...", @selector(showSettings:), @",");
    [app addItem:[NSMenuItem separatorItem]];
    // Command-H is the Mac's own Hide, repurposed: FastRoute's hide is to the
    // menu bar, as the Windows build's Ctrl+H was to the notification area.
    Add(app, @"Hide to Menu Bar", @selector(hideToTray:), @"h");
    [app addItem:[NSMenuItem separatorItem]];
    Add(app, @"Quit FastRoute", @selector(terminate:), @"q");

    NSMenu* file = Submenu(bar, @"File");
    Add(file, @"New Session...", @selector(newSession:), @"n");
    Add(file, @"New Scheduled Event...", @selector(newScheduledEvent:), @"n", shiftCmd);
    [file addItem:[NSMenuItem separatorItem]];
    Add(file, @"Import Session...", @selector(importSession:), @"i");
    Add(file, @"Export Session...", @selector(exportSession:), @"e");
    [file addItem:[NSMenuItem separatorItem]];
    Add(file, @"Close Window", @selector(performClose:), @"w");

    // undo: and redo: are retitled by FRWindow ("Undo Deleting Studio").
    // Command-Y is Redo too, sent from the window key monitor in hotkeys.mm,
    // because a menu can hold only one key per item.
    NSMenu* edit = Submenu(bar, @"Edit");
    Add(edit, @"Undo", @selector(undo:), @"z");
    Add(edit, @"Redo", @selector(redo:), @"z", shiftCmd);
    [edit addItem:[NSMenuItem separatorItem]];
    Add(edit, @"Cut", @selector(cut:), @"x");
    Add(edit, @"Copy", @selector(copy:), @"c");
    Add(edit, @"Paste", @selector(paste:), @"v");
    Add(edit, @"Paste Above", @selector(pasteAbove:), @"v", shiftCmd);
    Add(edit, @"Delete", @selector(delete:));
    Add(edit, @"Select All", @selector(selectAll:), @"a");

    NSMenu* session = Submenu(bar, @"Session");
    Add(session, @"Open", @selector(openSession:));
    Add(session, @"Run Session", @selector(runStopSession:), @"r");
    Add(session, @"Run at Startup", @selector(toggleRunAtStartup:));
    Add(session, @"Resume at Startup If It Was Running", @selector(toggleResumeAtStartup:));
    Add(session, @"Session Hotkey...", @selector(editSessionHotkey:));
    [session addItem:[NSMenuItem separatorItem]];
    Add(session, @"Rename...", @selector(renameItem:), KeyChar(NSF2FunctionKey), 0);
    Add(session, @"Delete Session", @selector(deleteSession:));
    [session addItem:[NSMenuItem separatorItem]];
    Add(session, @"Open Recording Folder", @selector(openRecordFolder:), @"o", shiftCmd);

    NSMenu* block = Submenu(bar, @"Block");
    Add(block, @"Add to Session", @selector(addBlock:));
    Add(block, @"Edit Parameters...", @selector(editBlock:));
    Add(block, @"Enabled", @selector(toggleBlockEnabled:));
    [block addItem:[NSMenuItem separatorItem]];
    Add(block, @"Move Up", @selector(moveBlockUp:), KeyChar(NSUpArrowFunctionKey), cmd);
    Add(block, @"Move Down", @selector(moveBlockDown:), KeyChar(NSDownArrowFunctionKey), cmd);
    Add(block, @"Volume Up", @selector(volumeUp:), KeyChar(NSUpArrowFunctionKey), opt);
    Add(block, @"Volume Down", @selector(volumeDown:), KeyChar(NSDownArrowFunctionKey), opt);
    [block addItem:[NSMenuItem separatorItem]];
    Add(block, @"Block Hotkey...", @selector(editBlockHotkey:));
    Add(block, @"Action Hotkeys...", @selector(editActionHotkeys:));
    [block addItem:[NSMenuItem separatorItem]];
    Add(block, @"Remove Block", @selector(removeBlock:));

    NSMenu* window = Submenu(bar, @"Window");
    Add(window, @"Minimize", @selector(performMiniaturize:), @"m");
    Add(window, @"Zoom", @selector(performZoom:));
    [window addItem:[NSMenuItem separatorItem]];
    Add(window, @"Sessions", @selector(showMainWindow:), @"0");
    [window addItem:[NSMenuItem separatorItem]];
    Add(window, @"Bring All to Front", @selector(arrangeInFront:));

    NSMenu* help = Submenu(bar, @"Help");
    Add(help, @"FastRoute Help", @selector(showHelp:), @"?");
    Add(help, @"Error Log", @selector(showErrorLog:));

    NSApp.mainMenu = bar;
    NSApp.windowsMenu = window;
    NSApp.helpMenu = help;
}

// ---------------------------------------------------------------------------

@implementation FRAppDelegate

- (void)applicationWillFinishLaunching:(NSNotification*)n
{
    BuildMenuBar();
}

- (void)applicationDidFinishLaunching:(NSNotification*)n
{
    CreateMainWindow();

    // A second FastRoute was launched and handed over to this one rather than
    // starting beside it.
    [[NSDistributedNotificationCenter defaultCenter]
        addObserver:self selector:@selector(showRequested:)
               name:FRShowRequestNotification object:SoleInstanceLockPath()
 suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];

    // Application blocks can be pointed at whatever is in front, which means
    // knowing what that was before the session started. Watched from launch,
    // whether or not any block is using it: by the time one is, the answer it
    // needs is already in the past.
    ForegroundWatchStart();

    // Failing to register is not fatal: FastRoute still runs, it just cannot
    // be brought back with a key. It goes to the error log.
    InstallWindowHotkeyMonitor();
    ApplyAppHotkey(nullptr);
    RefreshItemHotkeys();

    // Hidden from the start, when the settings ask for it: the window is never
    // shown at all rather than shown and then taken away, which would flash on
    // screen and, worse, take the focus from whatever the user was doing.
    //
    // There is a way back even if the hotkey is off: launching FastRoute again
    // asks the copy already running to show itself rather than starting
    // beside it, and the menu bar item is there.
    if (g_store.settings.startHidden)
        HideToTray();
    else
    {
        [MainWindow() makeKeyAndOrderFront:nil];
        [NSApp activate];
    }

    // Before the sessions start, so a session with an Audio Unit block finds
    // the plugin list current; and kept current from then on.
    RefreshAudioUnits();
    WatchAudioUnits();
    RunStartupSessions();

    // Looking for a new build, if the settings ask for one. Both are no-ops
    // when they are set to never, and both do their waiting off the main
    // thread.
    CheckForUpdatesOnStartup();
    StartUpdateChecks();

    SchedulerStart();
}

- (void)showRequested:(NSNotification*)n
{
    ShowFromTray();
}

// Quitting, by Command-Q, the menu bar item, closing the main window, logging
// out, or an update. Before anything is taken apart, since the answer may be
// no; an update that has already asked sets g_quitAgreed so it is not asked
// twice.
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender
{
    if (!g_quitAgreed && AnySessionRunning())
    {
        // Quit from the menu bar item while hidden: the question still has to
        // come to the front rather than open behind whatever is there.
        if (IsHiddenToTray()) [NSApp activate];
        NSWindow* owner = IsHiddenToTray() ? nil : MainWindow();
        if (!ConfirmExitWhileRunning(owner))
        {
            // Changed their mind while hidden: back out of the way, rather than
            // left the frontmost application with nothing on screen.
            if (IsHiddenToTray()) [NSApp hide:nil];
            return NSTerminateCancel;
        }
    }
    g_quitAgreed = true;

    StopMainWindowClock();
    StopUpdateChecks();
    ForegroundWatchStop();
    ClearItemHotkeys();
    UnregisterAppHotkey();
    CloseAllSessionWindows();
    // Stopping every engine finalises every recording, so nothing being
    // written is left without its header.
    StopAllSessions();
    // The document directly, not SaveStore: that re-registers every hotkey
    // after saving, which is exactly what was just taken down.
    std::wstring err;
    if (!g_store.Save(&err)) LogError(err.empty() ? L"The settings could not be saved." : err);
    return NSTerminateNow;
}

// The main window's close button quits (see windowShouldClose: in
// sessions_window.mm); hiding never closes anything. So this is never the
// way out, and saying no keeps a session window closing last from quitting.
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender
{
    return NO;
}

// The Dock icon clicked, or FastRoute opened again from the Finder while it
// is already running: show it, from the menu bar if it was hidden there.
- (BOOL)applicationShouldHandleReopen:(NSApplication*)sender hasVisibleWindows:(BOOL)flag
{
    ShowMainWindow();
    return NO;
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication*)app
{
    return YES;
}

// ---- actions that mean the same from every window ------------------------

- (void)showAbout:(id)sender { ShowAboutDialog(); }

// Asked for by hand, so it reports either way rather than only when there is
// something to report.
- (void)checkForUpdates:(id)sender { ShowCheckForUpdates(false); }

- (void)showSettings:(id)sender
{
    NSWindow* parent = NSApp.keyWindow;
    ShowSettingsDialog(parent ? parent : MainWindow());
}

- (void)hideToTray:(id)sender { HideToTray(); }
- (void)showMainWindow:(id)sender { ShowMainWindow(); }
- (void)newSession:(id)sender { MainNewSession(); }
- (void)newScheduledEvent:(id)sender { MainNewScheduledEvent(); }
- (void)importSession:(id)sender { MainImportSession(); }
- (void)showErrorLog:(id)sender { ShowErrorLogDialog(); }

// The readme that comes with FastRoute, in whatever the Mac opens text with.
- (void)showHelp:(id)sender
{
    NSString* path = [[NSBundle mainBundle] pathForResource:@"readme" ofType:@"txt"];
    if (!path)
    {
        ErrorBox((__bridge WindowHandle)NSApp.keyWindow,
                 L"The FastRoute readme is missing from the application. "
                 L"Reinstalling FastRoute will put it back.");
        return;
    }
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]];
}

- (BOOL)validateMenuItem:(NSMenuItem*)item
{
    if (item.action == @selector(hideToTray:)) return !IsHiddenToTray();
    return YES;
}

@end
