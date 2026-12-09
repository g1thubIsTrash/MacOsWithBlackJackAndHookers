#import <Cocoa/Cocoa.h>
#include "macapp.h"
#import "modules.h"

static NSDictionary<NSString *, NSNumber *> *atLaunch; // module settings as read at launch

void app_init(void) {
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory; // no Dock icon
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{kModuleDockKey : @YES, kModuleCalendarKey : @YES, kModuleTimerKey : @YES, kModuleNotesKey : @YES}];
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSString *k in @[ kModuleDockKey, kModuleCalendarKey, kModuleTimerKey, kModuleNotesKey ]) m[k] = @([d boolForKey:k]);
    atLaunch = m;
}

void app_run(void) { [NSApp run]; }

BOOL module_enabled(NSString *key) { return atLaunch[key].boolValue; }

// Restart: a shell waits until this process has quit, then opens the app again.
static void relaunch(void) {
    NSString *script = [NSString stringWithFormat:@"while kill -0 %d 2>/dev/null; do sleep 0.2; done; open \"$0\"",
                                                  NSProcessInfo.processInfo.processIdentifier];
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
    t.arguments = @[ @"-c", script, NSBundle.mainBundle.bundlePath ];
    [t launchAndReturnError:nil];
    [NSApp terminate:nil];
}

void module_set_enabled(NSString *key, BOOL on) {
    [NSUserDefaults.standardUserDefaults setBool:on forKey:key];
    [NSUserDefaults.standardUserDefaults synchronize];
    dispatch_async(dispatch_get_main_queue(), ^{ // after the menu has closed
      NSAlert *a = [NSAlert new];
      a.messageText = @"Restart to apply?";
      a.informativeText = @"Modules are loaded when the app starts.";
      [a addButtonWithTitle:@"Restart Now"];
      [a addButtonWithTitle:@"Later"];
      [NSApp activateIgnoringOtherApps:YES];
      if ([a runModal] == NSAlertFirstButtonReturn) relaunch();
    });
}
