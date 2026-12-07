// MacOsWithBlackjackAndHookers – lightweight macOS background app made of independent components:
//
//   - topbar:      system stats in the menu bar + show/hide icons (like SaneBar)
//   - dock:        custom Dock on every display with window previews (like DockDoor)
//
// A component can be disabled by removing its Start line.
package main

import (
	"runtime"

	"topBarExtention/dock"
	"topBarExtention/macapp"
	"topBarExtention/topbar"
)

func init() {
	// Cocoa must run on the main thread.
	runtime.LockOSThread()
}

func main() {
	macapp.Init()
	topbar.Start()
	dock.Start()
	macapp.Run()
}
