// Package notes is the notes component: a small icon in the menu bar, click → the notes
// unfold (list + editor). Notes are Markdown files in a local folder, optionally synced with
// a WebDAV folder (Nextcloud: the folder of the Notes app).
//
// The UI is Objective-C (notes.m); files and sync are Go (store.go, dav.go).
package notes

/*
#cgo CFLAGS: -fobjc-arc
#cgo LDFLAGS: -framework Cocoa -framework Security
#include <stdlib.h>
#include "notes.h"
*/
import "C"

import "encoding/json"

// Start creates the menu bar icon (if the notes module is on). Main thread, after macapp.Init.
func Start() { C.notes_start() }

func notify() { C.notes_did_change() }

func cstr(s string) *C.char { return C.CString(s) } // freed by the caller (free)

//export notesConfigure
func notesConfigure(url, user, pass *C.char) {
	st.configure(C.GoString(url), C.GoString(user), C.GoString(pass))
}

// notesList: JSON array of {file, title, mod, preview}, newest first.
//
//export notesList
func notesList() *C.char {
	b, _ := json.Marshal(st.list())
	return cstr(string(b))
}

// notesRead: the text, or NULL if the note doesn't exist (anymore).
//
//export notesRead
func notesRead(file *C.char) *C.char {
	t, err := st.read(C.GoString(file))
	if err != nil {
		return nil
	}
	return cstr(t)
}

// notesWrite saves and returns the (possibly renamed) file name, NULL on error.
//
//export notesWrite
func notesWrite(file, text *C.char) *C.char {
	name, err := st.write(C.GoString(file), C.GoString(text))
	if err != nil {
		return nil
	}
	return cstr(name)
}

//export notesCreate
func notesCreate() *C.char {
	name, err := st.create()
	if err != nil {
		return nil
	}
	return cstr(name)
}

//export notesDelete
func notesDelete(file *C.char) { st.remove(C.GoString(file)) }

//export notesSync
func notesSync() { st.kick() }

// notesStatus: last sync error, "" = fine or not connected.
//
//export notesStatus
func notesStatus() *C.char { return cstr(st.getStatus()) }
