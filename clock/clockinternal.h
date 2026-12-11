// Interface between the date item/calendar (clock.m) and timers/alarms (timer.m). Objective-C only.
#pragma once
#import <Cocoa/Cocoa.h>
#import "../macapp/modules.h"

static NSString *const kTimerIconKey = @"clock.timerIcon";              // timer item always in the menu bar
static NSString *const kTimersInCalendarKey = @"clock.timersInCalendar"; // timer section in the calendar menu
static inline BOOL timersInCalendar(void) {
    id v = [NSUserDefaults.standardUserDefaults objectForKey:kTimersInCalendarKey];
    return v ? [v boolValue] : YES;
}

// timer.m
void timer_update_bar(void); // after kTimerIconKey / kTimersInCalendarKey changed
void timer_init(void);
void timer_add_menu_items(NSMenu *menu); // date menu: quick timers, new timer/alarm
void timer_menu_closed(void);
NSMenu *timer_list_menu(void);           // all timers and alarms (the timer item's menu)
// Timer settings in Advanced Settings (wake lead, presets).
void timer_add_settings(SettingsSection section, SettingsRow row);
// Shared row view helper: label + control row like in the settings.
NSMenuItem *clock_view_item(NSView *view);
