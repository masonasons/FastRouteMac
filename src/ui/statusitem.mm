// ---------------------------------------------------------------------------
// The menu bar item, which is the Windows build's notification area icon
//
// Hiding is deliberately not something that happens by accident. Closing the
// window still quits and minimising still minimises; FastRoute only goes to
// the menu bar when it is asked to, by Command-H, by the menu item, or by the
// global hotkey. A router that vanished when you pressed the wrong button
// would be a router you could not find again.
//
// While hidden FastRoute is an accessory application: no Dock icon and no
// place in the Command-Tab switcher, the way the Windows build's taskbar
// button went. The item exists only while hidden, so the menu bar is not
// carrying an icon for a window that is right there on screen.
// ---------------------------------------------------------------------------
#include "app.h"

static bool g_hidden = false;
static NSStatusItem* g_item = nil;
// Where the user was, so showing again puts them back there rather than
// always at the sessions list; and any other window that was open (the error
// log, say), which goes and comes back with the rest.
static __weak NSWindow* g_lastFocus = nil;
static NSMutableArray<NSWindow*>* g_otherWindows = nil;

// What the item says when you hover or read it: whether anything is running is
// the one thing worth knowing about a router you cannot see.
static NSString* TrayTip()
{
    int running = 0;
    for (const Session& s : g_store.sessions)
        if (SessionRunning(s.id)) ++running;

    if (running == 0) return @"FastRoute - nothing running";
    if (running == 1) return @"FastRoute - 1 session running";
    return [NSString stringWithFormat:@"FastRoute - %d sessions running", running];
}

@interface FRStatusTarget : NSObject
@end

@implementation FRStatusTarget
- (void)show:(id)sender { ShowFromTray(); }
- (void)settings:(id)sender
{
    // A dialog from an accessory application still has to come to the front,
    // or it opens behind whatever the user is in.
    [NSApp activate];
    ShowSettingsDialog(nil);
}
- (void)quit:(id)sender { [NSApp terminate:sender]; }
@end

static FRStatusTarget* g_target = nil;

static void AddStatusItem()
{
    if (g_item) return;
    if (!g_target) g_target = [FRStatusTarget new];

    g_item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    NSStatusBarButton* button = g_item.button;
    NSImage* img = [NSImage imageWithSystemSymbolName:@"arrow.triangle.branch"
                             accessibilityDescription:@"FastRoute"];
    if (!img) img = [NSImage imageNamed:NSImageNameApplicationIcon];
    [img setTemplate:YES];
    button.image = img;
    button.toolTip = TrayTip();
    button.accessibilityLabel = @"FastRoute";
    button.accessibilityHelp = TrayTip();

    // Show is first so that it is what a click and Return land on, as Enter
    // on the Windows icon showed the window.
    NSMenu* m = [[NSMenu alloc] initWithTitle:@"FastRoute"];
    NSMenuItem* show = [m addItemWithTitle:@"Show FastRoute" action:@selector(show:)
                             keyEquivalent:@""];
    show.target = g_target;
    NSMenuItem* settings = [m addItemWithTitle:@"Settings..." action:@selector(settings:)
                                 keyEquivalent:@""];
    settings.target = g_target;
    [m addItem:[NSMenuItem separatorItem]];
    NSMenuItem* quit = [m addItemWithTitle:@"Quit FastRoute" action:@selector(quit:)
                             keyEquivalent:@""];
    quit.target = g_target;
    g_item.menu = m;
}

static void RemoveStatusItem()
{
    if (!g_item) return;
    [[NSStatusBar systemStatusBar] removeStatusItem:g_item];
    g_item = nil;
}

void TrayUpdateTip()
{
    if (!g_item) return;
    NSString* tip = TrayTip();
    if (![g_item.button.toolTip isEqualToString:tip])
    {
        g_item.button.toolTip = tip;
        g_item.button.accessibilityHelp = tip;
    }
}

bool IsHiddenToTray() { return g_hidden; }

void HideToTray()
{
    if (g_hidden) return;

    NSWindow* main = MainWindow();
    NSWindow* key = NSApp.keyWindow;
    g_lastFocus = (key && (key == main || SessionWindowIdFor(key) != 0)) ? key : nil;

    // Every other window of ours that is on screen goes too, and is
    // remembered so it comes back. Looked at before the item is added, whose
    // own window must not be among them.
    g_otherWindows = [NSMutableArray array];
    for (NSWindow* w in NSApp.windows)
    {
        if (!w.isVisible || w == main || SessionWindowIdFor(w) != 0) continue;
        if ([w isKindOfClass:[NSPanel class]] && ((NSPanel*)w).floatingPanel) continue;
        [g_otherWindows addObject:w];
    }

    AddStatusItem();
    SetSessionWindowsVisible(false);
    for (NSWindow* w in g_otherWindows) [w orderOut:nil];
    [main orderOut:nil];
    g_hidden = true;

    // No Dock icon while hidden, as the taskbar button went on Windows. The
    // focus goes back to whatever was in front before FastRoute.
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp hide:nil];
}

void ShowFromTray()
{
    const bool wasHidden = g_hidden;
    g_hidden = false;

    if (wasHidden)
    {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp unhide:nil];
    }

    NSWindow* main = MainWindow();
    if (main.miniaturized) [main deminiaturize:nil];
    [main orderFront:nil];
    SetSessionWindowsVisible(true);
    for (NSWindow* w in g_otherWindows) [w orderFront:nil];
    g_otherWindows = nil;
    RemoveStatusItem();

    NSWindow* to = g_lastFocus;
    if (!to || !to.isVisible) to = main;
    // Asked for by a key press (the hotkey, the item, a second launch), so
    // the system lets FastRoute come to the front.
    [NSApp activate];
    [to makeKeyAndOrderFront:nil];
    g_lastFocus = nil;

    // Coming back from an accessory application, macOS often leaves the menu
    // bar showing whichever application was in front before - so VoiceOver's
    // VO-M finds someone else's menus - until FastRoute is activated afresh.
    // Doing it once more after the policy change has settled is the remedy.
    if (wasHidden)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            if (!g_hidden) [NSApp activate];
        });
}

void ToggleTray()
{
    if (g_hidden) ShowFromTray();
    else          HideToTray();
}
