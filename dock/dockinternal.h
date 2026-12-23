// Interface between the dock (dockbar.m), previews (preview.m) and downloads (downloads.m).
// Objective-C only.
#pragma once
#import <Cocoa/Cocoa.h>

// Posted when the preview or the downloads list has been closed.
extern NSString *const DKPopupDidHideNotification;

// Dock (dockbar.m): hide the dock after a selection (app, window, file).
void dock_dismiss(void);
// File manager per the “dock.fileManager” setting (default: Dorian, otherwise Finder).
NSString *dock_file_manager_path(void);
// Opens a folder in the file manager.
void dock_open_in_file_manager(NSURL *folder);
// Frame for the preview/downloads list: next to the icon – above it, to its right or to its left
// depending on the dock position – and kept on screen.
NSRect dock_popup_frame(NSRect anchor, NSSize size, NSScreen *screen, CGFloat gap);
// Side the dock sits on: 0 = bottom, 1 = left, 2 = right.
int dock_popup_side(void);

// Windows an app reports via Accessibility, also minimized ones, but only on the current Spaces:
// window ID → subrole. nil if the query fails. Waits for the app: not on the main thread.
NSDictionary<NSNumber *, NSString *> *preview_ax_windows(pid_t pid);
// Those of the windows that are on a Space not shown right now (including full screen).
NSSet<NSNumber *> *preview_other_space_windows(NSArray<NSNumber *> *ids);

// Window preview (preview.m): the windows of all given instances of a program.
// anchor = icon frame in screen coordinates.
void preview_init(void);
void preview_show(NSArray<NSRunningApplication *> *apps, NSRect anchor, NSScreen *screen);
// Brings exactly this instance to the front (opening an app by its path can't tell them apart).
void preview_activate(NSRunningApplication *app);
void preview_hide(void);
void preview_schedule_hide(void); // closes unless the mouse is over the preview or the icon
BOOL preview_visible(void);

// Downloads list (downloads.m).
void downloads_init(void);
void downloads_show(NSRect anchor, NSScreen *screen);
void downloads_hide(void);
void downloads_schedule_hide(void);
BOOL downloads_visible(void);
NSString *downloads_path(void);
