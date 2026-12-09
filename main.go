// MacOsWithBlackjackAndHookers – lightweight macOS background app made of independent components:
//
//   - topbar: system stats in the menu bar + show/hide icons (like SaneBar) – always loaded
//   - dock:   custom Dock on every display with window previews (like DockDoor) – module
//   - clock:  weekday/date with calendar (CalDAV), timers and alarms – modules
//   - notes:  notes in the menu bar, optionally synced via WebDAV (Nextcloud) – module
//
// Modules are turned on/off in Settings → Advanced Settings (takes effect after a restart).
package main

import (
	"runtime"

	"topBarExtention/clock"
	"topBarExtention/dock"
	"topBarExtention/macapp"
	"topBarExtention/notes"
	"topBarExtention/topbar"
)

func init() {
	// Cocoa must run on the main thread.
	runtime.LockOSThread()
}

func main() {
	macapp.Init()
	clock.Start() // first: the date sits rightmost, next to the macOS clock
	notes.Start()
	topbar.Start()
	dock.Start()
	macapp.Run()
}
