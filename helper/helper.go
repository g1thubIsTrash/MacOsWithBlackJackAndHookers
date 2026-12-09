// Package helper talks to the root helper (fanhelper/): fans and wake events.
// It has no Go API – the Objective-C code of topbar (fans) and clock (wake events)
// uses helper.h. Importing the package links that code.
package helper

/*
#cgo CFLAGS: -fobjc-arc
#cgo LDFLAGS: -framework Cocoa
*/
import "C"
