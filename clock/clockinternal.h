// Interface between the date item/calendar (clock.m) and timers/alarms (timer.m). Objective-C only.
#pragma once
#import <Cocoa/Cocoa.h>

// clock.m
void clock_bar_changed(void); // timer text in the menu bar changed (every second while a timer runs)

// timer.m
void timer_init(void);
void timer_add_menu_items(NSMenu *menu); // timer section at the end of the menu
void timer_menu_closed(void);
NSString *timer_bar_text(void);          // countdown of the next timer for the menu bar, nil = none
// Timer settings in Advanced Settings (wake lead, presets).
void timer_add_advanced_items(NSMenu *menu, NSMenuItem * (^row)(NSString *title, NSView *control, NSString *tip));
// Shared row view helper: label + control row like in the settings.
NSMenuItem *clock_view_item(NSView *view);
