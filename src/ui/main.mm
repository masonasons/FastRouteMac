// ---------------------------------------------------------------------------
// Where FastRoute starts
//
// The Windows build's wWinMain, less the message loop, which AppKit runs.
// What is left is deciding whether this copy should run at all, reading the
// document, and handing over to the application delegate (appdelegate.mm).
// ---------------------------------------------------------------------------
#include "app.h"
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

// The application delegate is created here by name rather than by a nib:
// FastRoute has no nibs, so that every window is built in code and can be read
// top to bottom.
@interface FRAppDelegate : NSObject <NSApplicationDelegate>
@end

// The distributed notification a second FastRoute posts to ask the one already
// running to show itself. Its object is the lock file's path, so that only
// the copy holding that lock answers (see SoleInstanceLockPath).
extern NSString* const FRShowRequestNotification;
NSString* const FRShowRequestNotification = @"net.fastroute.FastRoute.ShowWindow";

// ---------------------------------------------------------------------------
// One instance at a time
//
// Two FastRoutes for one user fight over everything that matters. Both read
// sessions.json when they start and both write it when they quit, so
// whichever quits last wins and the other's edits are gone. A global hotkey
// can only be registered once, so the second copy's silently do nothing. And
// two copies of one session open the same devices twice, which for an
// application block means capturing the same audio twice into two places.
//
// So the second one hands over rather than refusing: it asks the copy already
// running to show itself and exits without a word. That is what somebody who
// has just launched FastRoute again wanted anyway - the usual reason for doing
// it is that the window was hidden to the menu bar.
//
// The claim is an flock on a file in the user's own temporary folder, which
// is per user as the Windows build's Local\ mutex was: two people signed into
// one Mac have their own settings and their own devices, and neither is the
// other's second instance. The kernel lets go of it when the process ends
// however it ends, so a crash cannot leave FastRoute refusing to start.
// ---------------------------------------------------------------------------

NSString* SoleInstanceLockPath()
{
    // A copy pointed at a document of its own (FASTROUTE_CONFIG_DIR, for
    // testing) is its own world and does not hand over to the real one.
    const char* env = getenv("FASTROUTE_CONFIG_DIR");
    if (env && *env)
        return [[NSString stringWithUTF8String:env]
                   stringByAppendingPathComponent:@"FastRoute.lock"];
    return [NSTemporaryDirectory() stringByAppendingPathComponent:
                                       @"net.fastroute.FastRoute.lock"];
}

static int g_soleInstance = -1;

// True when this process is the one that should carry on.
static bool ClaimSoleInstance()
{
    NSString* path = SoleInstanceLockPath();
    g_soleInstance = open(path.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    // Not being able to make the file at all is no reason not to run.
    if (g_soleInstance < 0) return true;
    if (flock(g_soleInstance, LOCK_EX | LOCK_NB) == 0) return true;

    close(g_soleInstance);
    g_soleInstance = -1;

    // The running copy is about to bring itself to the front, which macOS
    // only lets an application do when the one in front yields - and for
    // this moment, the one in front is this one.
    NSString* me = [NSBundle mainBundle].bundleIdentifier;
    const pid_t mine = getpid();
    if (me)
        for (NSRunningApplication* app in
                 [NSRunningApplication runningApplicationsWithBundleIdentifier:me])
            if (app.processIdentifier != mine) [NSApp yieldActivationToApplication:app];

    [[NSDistributedNotificationCenter defaultCenter]
        postNotificationName:FRShowRequestNotification object:path userInfo:nil
          deliverImmediately:YES];
    return false;
}

int main(int argc, const char* argv[])
{
    @autoreleasepool {
        NSApplication* app = [NSApplication sharedApplication];

        // Before anything is loaded or opened: there is nothing to undo if
        // this copy is not the one that carries on.
        if (!ClaimSoleInstance()) return 0;

        g_store.Load();

        // Hidden from the start, when the settings ask for it, is no Dock icon
        // from the start either: an accessory application never shows one, so
        // there is nothing to flash up and go away.
        [app setActivationPolicy:g_store.settings.startHidden
                                     ? NSApplicationActivationPolicyAccessory
                                     : NSApplicationActivationPolicyRegular];

        Class cls = NSClassFromString(@"FRAppDelegate");
        id delegate = cls ? [cls new] : nil;
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
