package notes

import (
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// syncLog appends a failed sync to ~/Library/Logs/MacOsWithBlackjackAndHookers/notes-sync.log,
// so errors can be looked at afterwards (the menu only shows the last one). Kept below 512 KB.
func syncLog(server string, err error) {
	dir := logDir()
	if dir == "" {
		return
	}
	if os.MkdirAll(dir, 0o700) != nil {
		return
	}
	p := filepath.Join(dir, "notes-sync.log")
	if fi, e := os.Stat(p); e == nil && fi.Size() > 512<<10 {
		os.Rename(p, p+".1")
	}
	f, e := os.OpenFile(p, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if e != nil {
		return
	}
	defer f.Close()
	fmt.Fprintf(f, "%s  %s\n  %v\n", time.Now().Format("2006-01-02 15:04:05"), server, err)
}

// logDir: where the log goes; tests set it to a temporary folder.
var logDir = func() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	return filepath.Join(home, "Library", "Logs", "MacOsWithBlackjackAndHookers")
}
