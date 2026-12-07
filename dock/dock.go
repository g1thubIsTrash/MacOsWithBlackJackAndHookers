// Package dock is the dock component:
//
//   - a custom dock on every screen (replaces the system Dock, which gets hidden for it)
//   - window previews when hovering over an icon (same idea as DockDoor)
//   - double-tap ⌘: always show the dock / hide it automatically
//
// Requires the “Accessibility” permission (focusing/closing windows, ⌘ keys)
// and “Screen Recording” (preview thumbnails).
package dock

/*
#cgo CFLAGS: -fobjc-arc
#cgo LDFLAGS: -framework Cocoa -framework ApplicationServices -framework ScreenCaptureKit -framework Carbon
#include "dock.h"
*/
import "C"

// Start hides the system Dock and shows the custom dock.
// Must be called on the main thread after macapp.Init.
func Start() { C.dock_start() }
