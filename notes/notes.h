// Notes module: C interface between notes.m (UI) and Go (files, WebDAV sync).
#pragma once

void notes_start(void);                   // status item (if the module is on)
void notes_did_change(void);              // from Go: list/files/status changed (any thread)
