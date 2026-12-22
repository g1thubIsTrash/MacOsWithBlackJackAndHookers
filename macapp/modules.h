// Modules: optional components that can be turned on/off (Settings → Advanced Settings).
// The menu bar stats and hiding of icons (topbar) are the core and always loaded.
// Shared between the packages (Objective-C only). The setting is stored in the user defaults
// and read at launch – a change takes effect after restarting the app.
#pragma once
#import <Cocoa/Cocoa.h>

static NSString *const kModuleDockKey = @"module.dock";         // dock
static NSString *const kModuleCalendarKey = @"module.calendar"; // clock: date + calendar
static NSString *const kModuleTimerKey = @"module.timer";       // clock: timer + alarm
static NSString *const kModuleNotesKey = @"module.notes";       // notes in the menu bar

// Colors in the settings are stored as “#RRGGBB” (sRGB). hexColor: nil if h is not one.
static inline NSColor *hexColor(NSString *h) {
    unsigned v = 0;
    if (h.length != 7 || ![[NSScanner scannerWithString:[h substringFromIndex:1]] scanHexInt:&v]) return nil;
    return [NSColor colorWithSRGBRed:((v >> 16) & 0xff) / 255.0 green:((v >> 8) & 0xff) / 255.0 blue:(v & 0xff) / 255.0 alpha:1];
}
static inline NSString *colorHex(NSColor *c) {
    NSColor *s = [c colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    return [NSString stringWithFormat:@"#%02X%02X%02X", (int)lround(s.redComponent * 255), (int)lround(s.greenComponent * 255),
                                      (int)lround(s.blueComponent * 255)];
}
static const NSInteger kDockIconSizeDefault = 2; // icon size level 1 – 5 (dock)
static NSString *const kDockTintDefault = @"#FF2D92"; // color filter of further instances (dock)

BOOL module_enabled(NSString *key); // as at launch (macapp.m); all modules are on by default
// Stores the setting for the next launch and offers to restart now.
void module_set_enabled(NSString *key, BOOL on);

// Settings menu (topbar/menubar.m) – also opened by right-clicking the date (clock).
NSMenu *mb_settings_menu(void);
void mb_restart(void); // quits and opens the app again
NSString *mb_restart_reason(void); // why a restart is needed (module change, new version), nil if not

// Updates from the GitHub releases (macapp/update.m).
void mb_update_launch(void);          // check at launch if turned on (Advanced Settings → Updates)
NSString *mb_update_available(void);  // newer version found by the last check, nil if none
void mb_update_install(void);         // asks, then installs that version and restarts

// Advanced Settings window (topbar/menubar.m): section() starts a page, row() adds a
// "label – control" row (tip = tooltip and small explanation below).
typedef void (^SettingsSection)(NSString *title);
typedef void (^SettingsRow)(NSString *title, NSView *control, NSString *tip);
// Post after a module dialog changed something shown in the window (account, subscriptions).
static NSString *const kAdvancedSettingsChanged = @"local.topbar.advancedSettingsChanged";

// Passwords in the login keychain (macapp.m): generic password, service + account.
NSString *mb_keychain_get(NSString *service, NSString *account);
// pass nil/"" deletes; label is shown in Keychain Access.
void mb_keychain_set(NSString *service, NSString *account, NSString *pass, NSString *label);

// Global shortcuts (macapp/hotkey.m). key: user-defaults key of the combination (empty = none);
// action runs on the main thread. mb_hotkey_control is the record/clear control for Advanced Settings.
void mb_hotkey_register(NSString *key, dispatch_block_t action);
NSView *mb_hotkey_control(NSString *key);

// Notifications (macapp.m): one delegate for the whole app, answers go by the prefix of the
// notification's identifier ("notes.", "alarm."). action is the action identifier (a button's, or
// the default/dismiss one); the handler runs on the main thread. Without an app bundle: no-op.
typedef void (^NotificationHandler)(NSString *identifier, NSString *action, NSDictionary *userInfo);
void mb_notifications_route(NSString *prefix, NotificationHandler handler);

// Adds the settings of the loaded clock modules (calendar, timer).
void clock_add_settings(SettingsSection section, SettingsRow row);
void clock_popup_menu(NSView *view);    // calendar/timer menu below a view (clock in the Linux taskbar)
// Notes module (notes/notes.m): WebDAV sync settings in Advanced Settings.
void notes_add_settings(SettingsSection section, SettingsRow row);
// Updates page in Advanced Settings (macapp/update.m).
void mb_update_add_settings(SettingsSection section, SettingsRow row);
// Backup page in Advanced Settings: export/import of all settings (macapp/backup.m).
void mb_backup_add_settings(SettingsSection section, SettingsRow row);
