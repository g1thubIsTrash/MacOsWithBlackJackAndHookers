// Schnittstelle zwischen Dock (dockbar.m), Vorschau (preview.m) und Downloads (downloads.m).
// Nur für Objective-C.
#pragma once
#import <Cocoa/Cocoa.h>

// Wird gesendet, wenn die Vorschau oder die Downloads-Liste geschlossen wurde.
extern NSString *const DKPopupDidHideNotification;

// Dock (dockbar.m): nach einer Auswahl (App, Fenster, Datei) das Dock ausblenden.
void dock_dismiss(void);
// Dateimanager laut Einstellung „dock.fileManager“ (Standard: Dorian, sonst Finder).
NSString *dock_file_manager_path(void);
// Öffnet einen Ordner im Dateimanager.
void dock_open_in_file_manager(NSURL *folder);
// Rahmen für Vorschau/Downloads-Liste: neben dem Symbol, je nach Dock-Position darüber,
// rechts oder links davon, und auf dem Bildschirm gehalten.
NSRect dock_popup_frame(NSRect anchor, NSSize size, NSScreen *screen, CGFloat gap);
// Seite, an der das Dock sitzt: 0 = unten, 1 = links, 2 = rechts.
int dock_popup_side(void);

// Fenster-Vorschau (preview.m). anchor = Symbolrahmen in Bildschirmkoordinaten.
void preview_init(void);
void preview_show(NSRunningApplication *app, NSRect anchor, NSScreen *screen);
void preview_hide(void);
void preview_schedule_hide(void); // schließt, außer die Maus ist auf der Vorschau oder dem Symbol
BOOL preview_visible(void);

// Downloads-Liste (downloads.m).
void downloads_init(void);
void downloads_show(NSRect anchor, NSScreen *screen);
void downloads_hide(void);
void downloads_schedule_hide(void);
BOOL downloads_visible(void);
NSString *downloads_path(void);
