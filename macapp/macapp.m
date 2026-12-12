#import <Cocoa/Cocoa.h>
#include "macapp.h"
#import "modules.h"
#import <Security/Security.h>
#import <UserNotifications/UserNotifications.h>

static NSDictionary<NSString *, NSNumber *> *atLaunch; // module settings as read at launch
static NSDate *binaryAtLaunch;                          // modification date of the executable at launch

static NSDate *binaryDate(void) {
    NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:NSBundle.mainBundle.executablePath error:nil];
    return a.fileModificationDate;
}

// ---------- Notifications ----------

// UNUserNotificationCenter has a single delegate: it hands answers to the module by prefix.
@interface MBNotificationRouter : NSObject <UNUserNotificationCenterDelegate>
@property NSMutableDictionary<NSString *, NotificationHandler> *routes;
@end

@implementation MBNotificationRouter
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))done {
    NSString *ident = response.notification.request.identifier, *action = response.actionIdentifier;
    NSDictionary *info = response.notification.request.content.userInfo;
    dispatch_async(dispatch_get_main_queue(), ^{
      for (NSString *prefix in self.routes)
          if ([ident hasPrefix:prefix]) self.routes[prefix](ident, action, info);
    });
    done();
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)n
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done {
    done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList);
}
@end

void mb_notifications_route(NSString *prefix, NotificationHandler handler) {
    if (!NSBundle.mainBundle.bundleIdentifier) return; // `go run`: no bundle, the center would throw
    static MBNotificationRouter *router;
    if (!router) {
        router = [MBNotificationRouter new];
        router.routes = [NSMutableDictionary dictionary];
        UNUserNotificationCenter.currentNotificationCenter.delegate = router;
    }
    router.routes[prefix] = [handler copy];
}

static NSMenuItem *menuItem(NSString *title, SEL action, NSString *key, NSEventModifierFlags mods) {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
    it.keyEquivalentModifierMask = mods;
    return it;
}

// An accessory app shows no menu bar of its own, but ⌘C/⌘V/⌘X/⌘A/⌘Z, ⌘W … only reach text fields and
// windows through the main menu's key equivalents – without it they do nothing.
static void installMainMenu(void) {
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand, shiftCmd = cmd | NSEventModifierFlagShift;
    NSMenu *main = [NSMenu new];
    NSMenu *app = [[NSMenu alloc] initWithTitle:@"App"];
    [app addItem:menuItem(@"Quit", @selector(terminate:), @"q", cmd)];
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItem:menuItem(@"Undo", NSSelectorFromString(@"undo:"), @"z", cmd)];
    [edit addItem:menuItem(@"Redo", NSSelectorFromString(@"redo:"), @"z", shiftCmd)];
    [edit addItem:NSMenuItem.separatorItem];
    [edit addItem:menuItem(@"Cut", @selector(cut:), @"x", cmd)];
    [edit addItem:menuItem(@"Copy", @selector(copy:), @"c", cmd)];
    [edit addItem:menuItem(@"Paste", @selector(paste:), @"v", cmd)];
    [edit addItem:menuItem(@"Paste and Match Style", @selector(pasteAsPlainText:), @"v", shiftCmd | NSEventModifierFlagOption)];
    [edit addItem:menuItem(@"Delete", @selector(delete:), @"", 0)];
    [edit addItem:menuItem(@"Select All", @selector(selectAll:), @"a", cmd)];
    NSMenu *window = [[NSMenu alloc] initWithTitle:@"Window"];
    [window addItem:menuItem(@"Close", @selector(performClose:), @"w", cmd)];
    [window addItem:menuItem(@"Minimize", @selector(performMiniaturize:), @"m", cmd)];
    for (NSMenu *m in @[ app, edit, window ]) {
        NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:m.title action:nil keyEquivalent:@""];
        top.submenu = m;
        [main addItem:top];
    }
    NSApp.mainMenu = main;
}

void app_init(void) {
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory; // no Dock icon
    installMainMenu();
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{kModuleDockKey : @YES, kModuleCalendarKey : @YES, kModuleTimerKey : @YES, kModuleNotesKey : @YES}];
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSString *k in @[ kModuleDockKey, kModuleCalendarKey, kModuleTimerKey, kModuleNotesKey ]) m[k] = @([d boolForKey:k]);
    atLaunch = m;
    binaryAtLaunch = binaryDate();
}

void app_run(void) { [NSApp run]; }

BOOL module_enabled(NSString *key) { return atLaunch[key].boolValue; }

NSString *mb_restart_reason(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    for (NSString *k in atLaunch)
        if ([d boolForKey:k] != atLaunch[k].boolValue) return @"Modules were turned on or off";
    NSDate *now = binaryDate();
    if (binaryAtLaunch && now && ![now isEqualToDate:binaryAtLaunch]) return @"A new version is installed";
    return nil;
}

// Restart: a shell waits until this process has quit, then opens the app again.
void mb_restart(void) {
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
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil]; // restart note
    dispatch_async(dispatch_get_main_queue(), ^{ // after the menu has closed
      NSAlert *a = [NSAlert new];
      a.messageText = @"Restart to apply?";
      a.informativeText = @"Modules are loaded when the app starts.";
      [a addButtonWithTitle:@"Restart Now"];
      [a addButtonWithTitle:@"Later"];
      [NSApp activateIgnoringOtherApps:YES];
      if ([a runModal] == NSAlertFirstButtonReturn) mb_restart();
    });
}

// ---------- Keychain ----------

static NSDictionary *keychainQuery(NSString *service, NSString *account) {
    return @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : service,
        (__bridge id)kSecAttrAccount : account ?: @"",
    };
}

NSString *mb_keychain_get(NSString *service, NSString *account) {
    NSMutableDictionary *q = [keychainQuery(service, account) mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef data = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &data) != errSecSuccess || !data) return nil;
    return [[NSString alloc] initWithData:CFBridgingRelease(data) encoding:NSUTF8StringEncoding];
}

void mb_keychain_set(NSString *service, NSString *account, NSString *pass, NSString *label) {
    NSDictionary *q = keychainQuery(service, account);
    SecItemDelete((__bridge CFDictionaryRef)q);
    if (!pass.length) return;
    NSMutableDictionary *add = [q mutableCopy];
    add[(__bridge id)kSecValueData] = [pass dataUsingEncoding:NSUTF8StringEncoding];
    add[(__bridge id)kSecAttrLabel] = label;
    SecItemAdd((__bridge CFDictionaryRef)add, NULL);
}
