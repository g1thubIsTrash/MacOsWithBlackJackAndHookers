// Modules: optional components that can be turned on/off (Settings → Advanced Settings).
// The menu bar stats and hiding of icons (topbar) are the core and always loaded.
// Shared between the packages (Objective-C only). The setting is stored in the user defaults
// and read at launch – a change takes effect after restarting the app.
#pragma once
#import <Cocoa/Cocoa.h>

static NSString *const kModuleDockKey = @"module.dock";         // dock
static NSString *const kModuleCalendarKey = @"module.calendar"; // clock: date + calendar
static NSString *const kModuleTimerKey = @"module.timer";       // clock: timer + alarm

BOOL module_enabled(NSString *key); // as at launch (macapp.m); all modules are on by default
// Stores the setting for the next launch and offers to restart now.
void module_set_enabled(NSString *key, BOOL on);

// Settings menu (topbar/menubar.m) – also opened by right-clicking the date (clock).
NSMenu *mb_settings_menu(void);
// Clock module (clock/clock.m)
// Adds the settings of the loaded clock modules to Advanced Settings; row() builds a
// "label – control" row in the style of the settings menu.
void clock_add_advanced_items(NSMenu *menu, NSMenuItem * (^row)(NSString *title, NSView *control, NSString *tip));
void clock_popup_menu(NSView *view);    // calendar/timer menu below a view (clock in the Linux taskbar)
