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

BOOL module_enabled(NSString *key); // as at launch (macapp.m); all modules are on by default
// Stores the setting for the next launch and offers to restart now.
void module_set_enabled(NSString *key, BOOL on);

// Settings menu (topbar/menubar.m) – also opened by right-clicking the date (clock).
NSMenu *mb_settings_menu(void);
// Clock module (clock/clock.m)
// Advanced Settings window (topbar/menubar.m): section() adds a heading, row() a
// "label – control" row (tip = tooltip and small explanation below).
typedef void (^SettingsSection)(NSString *title);
// Post after a module dialog changed something shown in the window (account, subscriptions).
static NSString *const kAdvancedSettingsChanged = @"local.topbar.advancedSettingsChanged";
typedef void (^SettingsRow)(NSString *title, NSView *control, NSString *tip);
// Adds the settings of the loaded clock modules (calendar, timer).
void clock_add_settings(SettingsSection section, SettingsRow row);
void clock_popup_menu(NSView *view);    // calendar/timer menu below a view (clock in the Linux taskbar)
// Notes module (notes/notes.m): WebDAV sync settings in Advanced Settings.
void notes_add_settings(SettingsSection section, SettingsRow row);
