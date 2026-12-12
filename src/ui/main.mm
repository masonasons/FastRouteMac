#import <Cocoa/Cocoa.h>

// The application delegate (appdelegate.mm) is created by NSApplicationMain's
// caller here rather than by a nib: FastRoute has no nibs, so that every
// window is built in code and can be read top to bottom.
@interface FRAppDelegate : NSObject <NSApplicationDelegate>
@end

int main(int argc, const char* argv[])
{
    @autoreleasepool {
        NSApplication* app = [NSApplication sharedApplication];
        Class cls = NSClassFromString(@"FRAppDelegate");
        id delegate = cls ? [cls new] : nil;
        app.delegate = delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app run];
    }
    return 0;
}
