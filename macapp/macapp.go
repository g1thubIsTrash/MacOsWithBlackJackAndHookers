// Package macapp wraps the Cocoa application (NSApplication) that all components run on.
package macapp

/*
#cgo CFLAGS: -fobjc-arc
#cgo LDFLAGS: -framework Cocoa -framework Security -framework Carbon -framework UserNotifications -framework UniformTypeIdentifiers
#include "macapp.h"
*/
import "C"

// Init creates the NSApplication as a background app without a Dock icon.
// Must be called on the main thread before any component.
func Init() { C.app_init() }

// Run starts the event loop and blocks until the app quits.
func Run() { C.app_run() }
