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

// notesConfigure switches to account id ("local" = only on this Mac) and starts syncing
// if url is set.
//
//export notesConfigure
func notesConfigure(id, url, user, pass *C.char) {
	st.configure(C.GoString(id), C.GoString(url), C.GoString(user), C.GoString(pass))
}

// notesMigrate moves notes of the old single-folder layout into account id (once).
//
//export notesMigrate
func notesMigrate(id *C.char) { migrate(C.GoString(id)) }

// notesRemoveAccount deletes the local copy of an account that isn't the current one.
//
//export notesRemoveAccount
func notesRemoveAccount(id *C.char) { st.removeAccount(C.GoString(id)) }

// notesTree: JSON array of nodes {type: folder|note, path, name, mod, preview, children}.
//
//export notesTree
func notesTree() *C.char {
	b, _ := json.Marshal(st.tree())
	return cstr(string(b))
}

// notesRead: the text, or NULL if the note doesn't exist (anymore).
//
//export notesRead
func notesRead(p *C.char) *C.char {
	t, err := st.read(C.GoString(p))
	if err != nil {
		return nil
	}
	return cstr(t)
}

// result returns the new path or NULL on error.
func result(p string, err error) *C.char {
	if err != nil {
		return nil
	}
	return cstr(p)
}

// notesWrite saves and returns the (possibly renamed) path.
//
//export notesWrite
func notesWrite(p, text *C.char) *C.char { return result(st.write(C.GoString(p), C.GoString(text))) }

// notesCreate makes a new note in folder ("" = top level).
//
//export notesCreate
func notesCreate(folder *C.char) *C.char { return result(st.create(C.GoString(folder))) }

//export notesCreateFolder
func notesCreateFolder(in *C.char) *C.char { return result(st.createFolder(C.GoString(in))) }

//export notesRename
func notesRename(p, name *C.char) *C.char { return result(st.rename(C.GoString(p), C.GoString(name))) }

// notesMove moves a note or folder into folder dest ("" = top level).
//
//export notesMove
func notesMove(p, dest *C.char) *C.char { return result(st.move(C.GoString(p), C.GoString(dest))) }

// notesDelete removes a note, or a folder with everything in it.
//
//export notesDelete
func notesDelete(p *C.char) { st.remove(C.GoString(p)) }

//export notesSync
func notesSync() { st.kick() }

// notesStatus: last sync error, "" = fine or not connected.
//
//export notesStatus
func notesStatus() *C.char { return cstr(st.getStatus()) }
