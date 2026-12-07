// Lüftersteuerung über den Root-Helfer (fanhelper/). Nur Objective-C, Main-Thread.
#pragma once
#import <Foundation/Foundation.h>

BOOL fan_is_max(void);
// Schaltet zwischen Automatik und Volllast. Fehlt der Helfer, wird er nach Rückfrage
// (macOS-Passwortdialog) installiert. done(ok) kommt auf dem Main-Thread.
void fan_set_max(BOOL on, void (^done)(BOOL ok));
