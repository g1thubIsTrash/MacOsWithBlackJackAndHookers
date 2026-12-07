// Package macapp kapselt die Cocoa-Anwendung (NSApplication), auf der alle Komponenten laufen.
package macapp

/*
#cgo CFLAGS: -fobjc-arc
#cgo LDFLAGS: -framework Cocoa
#include "macapp.h"
*/
import "C"

// Init erzeugt die NSApplication als Hintergrund-App ohne Dock-Symbol.
// Muss auf dem Main-Thread vor allen Komponenten aufgerufen werden.
func Init() { C.app_init() }

// Run startet die Ereignisschleife und blockiert bis zum Beenden.
func Run() { C.app_run() }
