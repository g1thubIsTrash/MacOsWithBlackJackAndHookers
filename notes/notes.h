// Notes module: C interface between notes.m (UI) and Go (files, WebDAV sync).
#pragma once

void notes_start(void);                   // status item (if the module is on)
// From Go (any thread): what changed – 1 notes/folders, 2 status text, 4 sync started/ended.
void notes_did_change(int what);
