// Package clock is the date/calendar and timer/alarm component:
//
//   - weekday and date in the menu bar (macOS shows only the time); click: month view, events,
//     below that timers and alarms
//   - calendar: own CalDAV client (Nextcloud …) with creating, editing and deleting events
//   - timers and alarms wake the Mac from sleep (wake event via the root helper)
//
// The UI is Objective-C (clock.m, timer.m); the calendar store and CalDAV are Go (store.go,
// caldav.go). The UI asks the store for the occurrences of a range when it draws them –
// there is no second copy of the events on the Objective-C side.
package clock

/*
#cgo CFLAGS: -fobjc-arc
#cgo LDFLAGS: -framework Cocoa -framework IOKit -framework QuartzCore -framework MediaPlayer -framework AVFoundation -framework UserNotifications
#include <stdlib.h>
#include "clock.h"
*/
import "C"

import (
	"encoding/json"
	"time"
	"unsafe"

	_ "topBarExtention/helper" // wake events (timer.m)
)

// Start creates the date item (if the calendar or timer module is on).
// Must be called on the main thread after macapp.Init.
func Start() { C.clock_start() }

func notify(err error) {
	if err == nil {
		C.cal_did_change(nil)
		return
	}
	cs := C.CString(err.Error())
	C.cal_did_change(cs)
	C.free(unsafe.Pointer(cs))
}

// calStart (re)starts the store: main account (url "" = none) and subscriptions
// (JSON array of {url, name, color}).
//
//export calStart
func calStart(url, user, pass, subsJSON *C.char) {
	var subs []subscription
	json.Unmarshal([]byte(C.GoString(subsJSON)), &subs)
	for i := range subs {
		subs[i].URL = normalizeSubURL(subs[i].URL)
	}
	startStore(C.GoString(url), C.GoString(user), C.GoString(pass), subs)
}

//export calStop
func calStop() { stopStore() }

// calSync asks for a sync (menu opened, wake from sleep). force = even if one just ran.
//
//export calSync
func calSync(force C.int) {
	if current != nil {
		current.requestSync(force != 0)
	}
}

// calStatus returns the last sync error ("" = ok, NULL = no account). Free with free().
//
//export calStatus
func calStatus() *C.char {
	if current == nil {
		return nil
	}
	return C.CString(current.statusText())
}

// calQuery returns the occurrences in [from, to) (Unix seconds). Free with cal_free_events.
//
//export calQuery
func calQuery(from, to C.longlong, n *C.int) *C.cal_event {
	*n = 0
	if current == nil {
		return nil
	}
	occ := current.query(time.Unix(int64(from), 0), time.Unix(int64(to), 0))
	if len(occ) == 0 {
		return nil
	}
	arr := unsafe.Slice((*C.cal_event)(C.malloc(C.size_t(len(occ))*C.size_t(unsafe.Sizeof(C.cal_event{})))), len(occ))
	for i, o := range occ {
		arr[i] = C.cal_event{
			start:     C.longlong(o.start.Unix()),
			end:       C.longlong(o.end.Unix()),
			allDay:    cbool(o.ev.allDay),
			recurring: cbool(o.recurring),
			writable:  cbool(o.cal.Writable),
			color:     C.uint(o.cal.Color),
			title:     C.CString(o.ev.title),
			location:  C.CString(o.ev.location),
			calHref:   C.CString(o.cal.Href),
			href:      C.CString(o.href),
		}
	}
	*n = C.int(len(occ))
	return &arr[0]
}

// calCalendars lists the calendars. Free with cal_free_infos.
//
//export calCalendars
func calCalendars(n *C.int) *C.cal_info {
	*n = 0
	if current == nil {
		return nil
	}
	cals := current.calendars()
	if len(cals) == 0 {
		return nil
	}
	arr := unsafe.Slice((*C.cal_info)(C.malloc(C.size_t(len(cals))*C.size_t(unsafe.Sizeof(C.cal_info{})))), len(cals))
	for i, c := range cals {
		arr[i] = C.cal_info{name: C.CString(c.Name), href: C.CString(c.Href), color: C.uint(c.Color), writable: cbool(c.Writable)}
	}
	*n = C.int(len(cals))
	return &arr[0]
}

// calSave creates (href "") or changes an event in the background; the result arrives via
// cal_did_change.
//
//export calSave
func calSave(calHref, href, title, location *C.char, start, end C.longlong, allDay C.int) {
	s := current
	if s == nil {
		return
	}
	ch, h, t, l := C.GoString(calHref), C.GoString(href), C.GoString(title), C.GoString(location)
	go func() {
		st, en := time.Unix(int64(start), 0), time.Unix(int64(end), 0)
		if err := s.save(ch, h, t, l, st, en, allDay != 0); err != nil {
			notify(err)
		}
	}()
}

//export calDelete
func calDelete(calHref, href *C.char) {
	s := current
	if s == nil {
		return
	}
	ch, h := C.GoString(calHref), C.GoString(href)
	go func() {
		if err := s.remove(ch, h); err != nil {
			notify(err)
		}
	}()
}

func cbool(b bool) C.int {
	if b {
		return 1
	}
	return 0
}
