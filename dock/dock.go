// Package dock ist die Dock-Komponente:
//
//   - eigenes Dock auf jedem Bildschirm (ersetzt das System-Dock, das dafür ausgeblendet wird)
//   - Fenster-Vorschau beim Überfahren eines Symbols (Prinzip wie DockDoor)
//   - doppelt ⌘ tippen: Dock immer anzeigen / automatisch ausblenden
//
// Benötigt die Rechte „Bedienungshilfen“ (Fenster fokussieren/schließen, ⌘-Tasten)
// und „Bildschirmaufnahme“ (Vorschaubilder).
package dock

/*
#cgo CFLAGS: -fobjc-arc
#cgo LDFLAGS: -framework Cocoa -framework ApplicationServices -framework ScreenCaptureKit -framework Carbon
#include "dock.h"
*/
import "C"

// Start blendet das System-Dock aus und zeigt das eigene Dock.
// Muss auf dem Main-Thread nach macapp.Init aufgerufen werden.
func Start() { C.dock_start() }
