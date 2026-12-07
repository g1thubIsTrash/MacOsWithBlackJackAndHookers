// MacOsWithBlackjackAndHookers – schlanke macOS-Hintergrund-App aus unabhängigen Komponenten:
//
//   - topbar:      Systemwerte in der Menüleiste + Symbole ein-/ausblenden (wie SaneBar)
//   - dock:        eigenes Dock auf jedem Bildschirm mit Fenster-Vorschau (wie DockDoor)
//
// Eine Komponente lässt sich abschalten, indem man ihre Start-Zeile entfernt.
package main

import (
	"runtime"

	"topBarExtention/dock"
	"topBarExtention/macapp"
	"topBarExtention/topbar"
)

func init() {
	// Cocoa muss auf dem Main-Thread laufen.
	runtime.LockOSThread()
}

func main() {
	macapp.Init()
	topbar.Start()
	dock.Start()
	macapp.Run()
}
