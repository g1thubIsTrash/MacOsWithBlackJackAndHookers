// Package notes is the notes component: a small icon in the menu bar, click → the notes
// unfold (list + editor). Notes are Markdown files in a local folder, optionally synced with
// a WebDAV folder (Nextcloud: the folder of the Notes app).
//
// The UI is Objective-C (notes.m); files and sync are Go (store.go, dav.go).
package notes

/*
#cgo CFLAGS: -fobjc-arc
#cgo LDFLAGS: -framework Cocoa -framework UserNotifications -framework QuartzCore -framework WebKit
#include <stdlib.h>
#include "notes.h"
*/
import "C"

import "encoding/json"

// Start creates the menu bar icon (if the notes module is on). Main thread, after macapp.Init.
func Start() { C.notes_start() }

func notify(what int) { C.notes_did_change(C.int(what)) }

func cstr(s string) *C.char { return C.CString(s) } // freed by the caller (free)

// notesConfigure switches to account id ("local" = only on this Mac) and starts syncing
// if url is set.
//
//export notesConfigure
func notesConfigure(id, url, user, pass *C.char) {
	st.configure(C.GoString(id), C.GoString(url), C.GoString(user), C.GoString(pass))
}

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

// nodeJSON: list entry as JSON, NULL on error.
func nodeJSON(n *node, err error) *C.char {
	if err != nil || n == nil {
		return nil
	}
	b, _ := json.Marshal(n)
	return cstr(string(b))
}

// notesWrite saves and returns the note's list entry (JSON: path – possibly renamed –, name,
// mod, preview, conflict), NULL on error. base: the text the editor started from (NULL = don't
// check); if the file changed meanwhile, its version is kept as a conflict copy.
//
//export notesWrite
func notesWrite(p, text, base *C.char) *C.char {
	var b *string
	if base != nil {
		s := C.GoString(base)
		b = &s
	}
	return nodeJSON(st.save(C.GoString(p), C.GoString(text), b))
}

// notesKind: 0 text, 1 to-do list, 2 list, 3 Markdown – as chosen when note p was created;
// derived from text (and then kept) for notes without one. p "" = only derive.
//
//export notesKind
func notesKind(p, text *C.char) C.int {
	return C.int(st.kind(C.GoString(p), C.GoString(text)))
}

// notesCreate makes a new note of a kind (see notesKind) in folder ("" = top level).
//
//export notesCreate
func notesCreate(folder *C.char, kind C.int) *C.char {
	return result(st.create(C.GoString(folder), int(kind)))
}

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

// notesSync starts a sync; force 0 = only if something changed locally since the last one.
//
//export notesSync
func notesSync(force C.int) { st.requestSync(force != 0) }

// notesSyncing: 1 while a sync runs.
//
//export notesSyncing
func notesSyncing() C.int {
	if st.syncing.Load() {
		return 1
	}
	return 0
}

// notesResolve resolves the conflict of a note: how = "mine" | "server" | "both".
// Returns the note's (possibly new) path, NULL on error.
//
//export notesResolve
func notesResolve(p, how *C.char) *C.char { return result(st.resolve(C.GoString(p), C.GoString(how))) }

// notesFreshConflicts: JSON array of notes that got a conflict since the last call.
//
//export notesFreshConflicts
func notesFreshConflicts() *C.char {
	b, _ := json.Marshal(st.takeFresh())
	return cstr(string(b))
}

// notesStatus: last sync error, "" = fine or not connected.
//
//export notesStatus
func notesStatus() *C.char { return cstr(st.getStatus()) }

// notesPreview: a Markdown note as an HTML page (preview).
//
//export notesPreview
func notesPreview(text *C.char) *C.char { return cstr(renderMarkdown(C.GoString(text))) }
