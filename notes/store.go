package notes

import (
	"context"
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"path"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"
)

// Notes are plain Markdown files in folders, one tree per account:
// ~/Library/Application Support/local.topbar/notes/<account id>/ ("local" = only on this Mac).
// The file name is the title. With a WebDAV folder configured, the tree is synced both ways –
// the same layout as the Nextcloud Notes app (subfolders = categories). Syncing happens only
// when the UI asks (opening/closing the notes, the sync button), never in the background.
//
// Paths between Go and the UI are relative to the account folder, with "/" ("Work/Plan.md").

type node struct {
	Type     string  `json:"type"` // "folder" | "note"
	Path     string  `json:"path"`
	Name     string  `json:"name"`
	Mod      int64   `json:"mod,omitempty"` // Unix seconds
	Preview  string  `json:"preview,omitempty"`
	Conflict bool    `json:"conflict,omitempty"` // a conflict copy waits to be resolved
	Children []*node `json:"children,omitempty"`
}

type fileState struct {
	ETag  string `json:"etag"`
	Hash  string `json:"hash"`            // content at the last sync
	Size  int64  `json:"size,omitempty"`  // local file at the last sync: unchanged size and
	MTime int64  `json:"mtime,omitempty"` // mtime (ns) = unchanged content, no need to read it
	// Earlier contents this Mac synced (newest last): the server returning one of them is an
	// outdated answer, not a change made elsewhere.
	Seen []string `json:"seen,omitempty"`
}

const maxSeen = 20

// knows: content hash h was synced from this Mac at some point.
func (f fileState) knows(h string) bool { return h == f.Hash || slices.Contains(f.Seen, h) }

// withHash: the state for new content h, the old content goes into Seen.
func (f fileState) withHash(h string) []string {
	seen := slices.Clone(f.Seen)
	if f.Hash != "" && f.Hash != h {
		seen = append(slices.DeleteFunc(seen, func(x string) bool { return x == f.Hash }), f.Hash)
	}
	if len(seen) > maxSeen {
		seen = seen[len(seen)-maxSeen:]
	}
	return seen
}

type syncState struct {
	URL     string               `json:"url"` // server folder the state belongs to
	Files   map[string]fileState `json:"files"`
	Folders map[string]bool      `json:"folders"` // existed on both sides at the last sync
}

const (
	stateFile     = ".sync.json"
	conflictsFile = ".conflicts.json"
)

// What changed, for the UI (notes_did_change).
const (
	changeFiles  = 1 // notes or folders
	changeStatus = 2 // status text
	changeSync   = 4 // a sync started or ended
)

type store struct {
	mu        sync.Mutex // local files, state and conflicts
	base      string     // all accounts
	dir       string     // current account
	state     syncState
	conflicts map[string]string // note → conflict copy (the other version), both relative paths
	kinds     map[string]int    // note → kind chosen at creation (kinds.go)
	fresh     []string          // notes that got a conflict since the UI last asked
	dirty     bool              // local changes since the last sync started
	dav       *dav
	status    string
	syncing   atomic.Bool
	trigger   atomic.Pointer[chan struct{}] // read without the lock by kick
	done      chan struct{}                 // closed when the sync loop has ended
	cancel    context.CancelFunc
}

var st = newStore()

func newStore() *store {
	cfg, err := os.UserConfigDir()
	if err != nil {
		cfg = os.TempDir()
	}
	s := &store{base: filepath.Join(cfg, "local.topbar", "notes")}
	s.dir = filepath.Join(s.base, "local")
	return s
}

func isNoteFile(name string) bool {
	if strings.HasPrefix(name, ".") {
		return false
	}
	ext := strings.ToLower(filepath.Ext(name))
	return ext == ".md" || ext == ".txt"
}

// validRel: a clean relative path without hidden parts.
func validRel(rel string) bool {
	if rel == "" || path.Clean(rel) != rel || strings.HasPrefix(rel, "/") {
		return false
	}
	for _, p := range strings.Split(rel, "/") {
		if p == "" || p == ".." || strings.HasPrefix(p, ".") {
			return false
		}
	}
	return true
}

func hashOf(b []byte) string {
	h := sha1.Sum(b)
	return hex.EncodeToString(h[:])
}

func (s *store) abs(rel string) string { return filepath.Join(s.dir, filepath.FromSlash(rel)) }

func (s *store) notePath(rel string) (string, error) {
	if !validRel(rel) || !isNoteFile(path.Base(rel)) {
		return "", fmt.Errorf("invalid note %q", rel)
	}
	return s.abs(rel), nil
}

// folder "" = root.
func (s *store) folderPath(rel string) (string, error) {
	if rel == "" {
		return s.dir, nil
	}
	if !validRel(rel) {
		return "", fmt.Errorf("invalid folder %q", rel)
	}
	return s.abs(rel), nil
}

// removeAccount deletes the local copy of an account (not the current one).
func (s *store) removeAccount(id string) {
	if id == "" || id == "local" || strings.ContainsAny(id, "/.") {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	p := filepath.Join(s.base, id)
	if p != s.dir {
		os.RemoveAll(p)
	}
}

// ---------- Local ----------

func readHead(p string, n int) []byte {
	f, err := os.Open(p)
	if err != nil {
		return nil
	}
	defer f.Close()
	b := make([]byte, n)
	k, _ := f.Read(b)
	return b[:k]
}

// tree: folders first, then notes, each alphabetical (the UI applies a custom order on top).
func (s *store) tree() []*node {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneConflicts()
	return s.walk("")
}

func (s *store) walk(rel string) []*node {
	dir, _ := s.folderPath(rel)
	entries, _ := os.ReadDir(dir)
	var folders, notes []*node
	for _, e := range entries {
		name := e.Name()
		if strings.HasPrefix(name, ".") {
			continue
		}
		p := join(rel, name)
		if e.IsDir() {
			folders = append(folders, &node{Type: "folder", Path: p, Name: name, Children: s.walk(p)})
			continue
		}
		if !isNoteFile(name) {
			continue
		}
		if n := s.noteNode(p); n != nil {
			notes = append(notes, n)
		}
	}
	sort.Slice(folders, func(i, j int) bool { return strings.ToLower(folders[i].Name) < strings.ToLower(folders[j].Name) })
	sort.Slice(notes, func(i, j int) bool { return strings.ToLower(notes[i].Name) < strings.ToLower(notes[j].Name) })
	return append(folders, notes...)
}

// noteNode: list entry of one note (nil if it doesn't exist).
func (s *store) noteNode(rel string) *node {
	p := s.abs(rel)
	fi, err := os.Stat(p)
	if err != nil {
		return nil
	}
	file := path.Base(rel)
	_, conflict := s.conflicts[rel]
	return &node{Type: "note", Path: rel, Name: strings.TrimSuffix(file, path.Ext(file)),
		Mod: fi.ModTime().Unix(), Preview: preview(readHead(p, 16<<10)), Conflict: conflict}
}

func (s *store) read(rel string) (string, error) {
	p, err := s.notePath(rel)
	if err != nil {
		return "", err
	}
	b, err := os.ReadFile(p)
	return string(b), err
}

// cleanName: usable as a file or folder name.
func cleanName(l string) string {
	l = strings.Map(func(r rune) rune {
		switch r {
		case '/', '\\', ':', '*', '?', '"', '<', '>', '|':
			return '-'
		}
		if r < 32 {
			return -1
		}
		return r
	}, l)
	l = strings.TrimLeft(strings.TrimSpace(l), ".")
	if utf8.RuneCountInString(l) > 60 {
		l = string([]rune(l)[:60])
	}
	return strings.TrimSpace(l)
}

// titleOf: first non-empty line without Markdown heading or checklist marks.
func titleOf(text string) string {
	for _, l := range strings.Split(text, "\n") {
		l = strings.TrimSpace(strings.TrimLeft(strings.TrimSpace(l), "#"))
		if l = cleanName(l); l != "" {
			return l
		}
	}
	return "Untitled"
}

func writeAtomic(p string, data []byte) error {
	tmp := filepath.Join(filepath.Dir(p), ".tmp-"+filepath.Base(p))
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

// uniqueName in folder dir (absolute): name+ext, or "name 2"+ext … if taken by something else.
func uniqueName(dir, name, ext, except string) string {
	for i := 1; ; i++ {
		n := name + ext
		if i > 1 {
			n = fmt.Sprintf("%s %d%s", name, i, ext)
		}
		if strings.EqualFold(n, except) {
			return n
		}
		if _, err := os.Stat(filepath.Join(dir, n)); errors.Is(err, os.ErrNotExist) {
			return n
		}
	}
}

func join(folder, name string) string {
	if folder == "" {
		return name
	}
	return folder + "/" + name
}

func parent(rel string) string {
	if d := path.Dir(rel); d != "." {
		return d
	}
	return ""
}

// write saves the text without checking what it replaces. Returns the (possibly new) path.
func (s *store) write(rel, text string) (string, error) {
	n, err := s.save(rel, text, nil)
	if err != nil {
		return "", err
	}
	return n.Path, nil
}

// save writes the text of a note; the file is renamed when the title (first line) changes.
// base (if set) is the text the editor started from: if the file holds something else now
// (the sync downloaded a newer version meanwhile), that version is kept as a conflict copy
// instead of being overwritten. Returns the note's list entry.
func (s *store) save(rel, text string, base *string) (*node, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, err := s.notePath(rel); err != nil {
		return nil, err
	}
	if base != nil {
		if cur, err := os.ReadFile(s.abs(rel)); err == nil && string(cur) != *base && string(cur) != text {
			if err := s.keepConflict(rel, cur); err != nil {
				return nil, err
			}
		}
	}
	p, err := s.writeLocked(rel, text)
	if err != nil {
		return nil, err
	}
	return s.noteNode(p), nil
}

func (s *store) writeLocked(rel, text string) (string, error) {
	old := s.abs(rel)
	folder, file := parent(rel), path.Base(rel)
	ext := path.Ext(file)
	name := file
	if want := titleOf(text); want != strings.TrimSuffix(file, ext) {
		name = uniqueName(filepath.Dir(old), want, ext, file)
	}
	// Write in place, then rename: also safe when only the case changes (APFS is case-insensitive).
	if err := writeAtomic(old, []byte(text)); err != nil {
		return "", err
	}
	s.dirty = true
	if name != file {
		if err := os.Rename(old, filepath.Join(filepath.Dir(old), name)); err != nil {
			name = file
		}
	}
	p := join(folder, name)
	s.movedConflicts(rel, p)
	s.movedKinds(rel, p)
	return p, nil
}

// starter: the content of a new note of a kind (the kind follows from the content).
func starter(kind int) string {
	switch kind {
	case kindTodo:
		return "New Note\n- [ ] \n"
	case kindList:
		return "New Note\n- \n"
	}
	return "New Note\n\n"
}

func (s *store) create(folder string, kind int) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	dir, err := s.folderPath(folder)
	if err != nil {
		return "", err
	}
	os.MkdirAll(dir, 0o700)
	name := uniqueName(dir, "New Note", ".md", "")
	if err := writeAtomic(filepath.Join(dir, name), []byte(starter(kind))); err != nil {
		return "", err
	}
	s.dirty = true
	p := join(folder, name)
	s.setKind(p, kind)
	return p, nil
}

func (s *store) createFolder(in string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	dir, err := s.folderPath(in)
	if err != nil {
		return "", err
	}
	name := uniqueName(dir, "New Folder", "", "")
	if err := os.MkdirAll(filepath.Join(dir, name), 0o700); err != nil {
		return "", err
	}
	s.dirty = true
	return join(in, name), nil
}

// rename a folder (or a note's file name). Returns the new path.
func (s *store) rename(rel, name string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !validRel(rel) {
		return "", fmt.Errorf("invalid path %q", rel)
	}
	old := s.abs(rel)
	fi, err := os.Stat(old)
	if err != nil {
		return "", err
	}
	ext := ""
	if !fi.IsDir() {
		ext = path.Ext(rel)
		name = strings.TrimSuffix(name, ext)
	}
	if name = cleanName(name); name == "" {
		return rel, nil
	}
	n := uniqueName(filepath.Dir(old), name, ext, path.Base(rel))
	if err := os.Rename(old, filepath.Join(filepath.Dir(old), n)); err != nil {
		return "", err
	}
	s.dirty = true
	p := join(parent(rel), n)
	s.movedConflicts(rel, p)
	s.movedKinds(rel, p)
	return p, nil
}

// move a note or folder into folder dest ("" = root). Returns the new path.
func (s *store) move(rel, dest string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !validRel(rel) {
		return "", fmt.Errorf("invalid path %q", rel)
	}
	to, err := s.folderPath(dest)
	if err != nil {
		return "", err
	}
	if dest == rel || strings.HasPrefix(dest, rel+"/") || parent(rel) == dest {
		return rel, nil // into itself, or nowhere
	}
	base := path.Base(rel)
	ext := path.Ext(base)
	if fi, err := os.Stat(s.abs(rel)); err == nil && fi.IsDir() {
		ext = ""
	}
	n := uniqueName(to, strings.TrimSuffix(base, ext), ext, "")
	if err := os.Rename(s.abs(rel), filepath.Join(to, n)); err != nil {
		return "", err
	}
	s.dirty = true
	p := join(dest, n)
	s.movedConflicts(rel, p)
	s.movedKinds(rel, p)
	return p, nil
}

// remove a note, or a folder with everything in it.
func (s *store) remove(rel string) error {
	if !validRel(rel) {
		return fmt.Errorf("invalid path %q", rel)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.dirty = true
	s.movedKinds(rel, "")
	return os.RemoveAll(s.abs(rel))
}

// ---------- Conflicts ----------

// keepConflict saves other (the server's version of note rel) as a conflict copy next to it
// and remembers the pair until the user resolves it.
// A note has at most one copy: a further conflict replaces the content of the existing one.
func (s *store) keepConflict(rel string, other []byte) error {
	if cp, ok := s.conflicts[rel]; ok {
		if _, err := os.Stat(s.abs(cp)); err == nil {
			if err := writeAtomic(s.abs(cp), other); err != nil {
				return err
			}
			s.fresh = append(s.fresh, rel)
			s.dirty = true
			return nil
		}
	}
	dir := filepath.Dir(s.abs(rel))
	ext := path.Ext(rel)
	name := uniqueName(dir, strings.TrimSuffix(path.Base(rel), ext)+" (conflict "+time.Now().Format("2006-01-02 15-04")+")", ext, "")
	if err := writeAtomic(filepath.Join(dir, name), other); err != nil {
		return err
	}
	if s.conflicts == nil {
		s.conflicts = map[string]string{}
	}
	if k, ok := s.kinds[rel]; ok {
		s.setKind(join(parent(rel), name), k)
	}
	s.conflicts[rel] = join(parent(rel), name)
	s.fresh = append(s.fresh, rel)
	s.dirty = true
	s.saveConflicts()
	return nil
}

func (s *store) loadConflicts() {
	s.conflicts = map[string]string{}
	if b, err := os.ReadFile(filepath.Join(s.dir, conflictsFile)); err == nil {
		json.Unmarshal(b, &s.conflicts)
	}
}

func (s *store) saveConflicts() {
	p := filepath.Join(s.dir, conflictsFile)
	if len(s.conflicts) == 0 {
		os.Remove(p)
		return
	}
	if b, err := json.Marshal(s.conflicts); err == nil {
		writeAtomic(p, b)
	}
}

// movedPath: rel after a note or folder moved from → to.
func movedPath(rel, from, to string) string {
	if rel == from {
		return to
	}
	if strings.HasPrefix(rel, from+"/") {
		return to + rel[len(from):]
	}
	return rel
}

// movedConflicts carries the conflict pairs along when a note or folder moves.
func (s *store) movedConflicts(from, to string) {
	if from == to || len(s.conflicts) == 0 {
		return
	}
	m := make(map[string]string, len(s.conflicts))
	for k, v := range s.conflicts {
		m[movedPath(k, from, to)] = movedPath(v, from, to)
	}
	s.conflicts = m
	s.saveConflicts()
}

// pruneConflicts forgets pairs where the note or the copy is gone (deleted, or changed by the sync).
func (s *store) pruneConflicts() {
	pruned := false
	for k, v := range s.conflicts {
		_, e1 := os.Stat(s.abs(k))
		_, e2 := os.Stat(s.abs(v))
		if e1 != nil || e2 != nil {
			delete(s.conflicts, k)
			pruned = true
		}
	}
	if pruned {
		s.saveConflicts()
	}
}

// takeFresh: notes with a new conflict since the last call.
func (s *store) takeFresh() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	f := s.fresh
	s.fresh = nil
	return f
}

// resolve a conflict of note rel: "mine" deletes the copy, "server" puts the copy's text into
// the note (and deletes the copy), "both" keeps the copy as a note of its own.
// Returns the note's (possibly new) path.
func (s *store) resolve(rel, how string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	cp, ok := s.conflicts[rel]
	if !ok {
		return rel, nil
	}
	switch how {
	case "mine":
		os.Remove(s.abs(cp))
	case "server": // the server's version becomes the note, mine stays in the copy (nothing is lost)
		b, err := os.ReadFile(s.abs(cp))
		if err != nil {
			return "", err
		}
		mine, err := os.ReadFile(s.abs(rel))
		if err != nil {
			return "", err
		}
		if err := writeAtomic(s.abs(cp), mine); err != nil {
			return "", err
		}
		if k, ok := s.kinds[rel]; ok {
			s.setKind(cp, k)
		}
		delete(s.conflicts, rel) // before writeLocked: a rename must not carry the pair along
		p, err := s.writeLocked(rel, string(b))
		if err != nil {
			return "", err
		}
		rel = p
	case "both":
	default:
		return "", fmt.Errorf("unknown resolution %q", how)
	}
	delete(s.conflicts, rel)
	s.dirty = true
	s.saveConflicts()
	return rel, nil
}

// ---------- Sync ----------

// requestSync starts a sync; force = false only if something changed locally since the last one.
func (s *store) requestSync(force bool) {
	s.mu.Lock()
	need := force || s.dirty
	s.mu.Unlock()
	if need {
		s.kick()
	}
}

func (s *store) kick() {
	if t := s.trigger.Load(); t != nil {
		select {
		case *t <- struct{}{}:
		default: // one is queued already
		}
	}
}

// setStatus reports whether the status text changed.
func (s *store) setStatus(err error) bool {
	st := ""
	if err != nil {
		st = err.Error()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	same := s.status == st
	s.status = st
	return !same
}

func (s *store) getStatus() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.status
}

// configure switches to account id and sets up syncing; url "" = local only.
// The first sync happens when the UI asks for it.
func (s *store) configure(id, rawURL, user, pass string) {
	if id == "" || strings.ContainsAny(id, "/.") {
		id = "local"
	}
	s.mu.Lock()
	if s.cancel != nil {
		s.cancel()
		s.cancel = nil
		// Wait for the old loop: a running sync must not write into the new account's folder/state.
		done := s.done
		s.mu.Unlock()
		<-done
		s.mu.Lock()
	}
	s.trigger.Store(nil)
	s.dav, s.status, s.fresh = nil, "", nil
	s.dir = filepath.Join(s.base, id)
	os.MkdirAll(s.dir, 0o700)
	s.loadConflicts()
	s.loadKinds()
	if rawURL == "" {
		s.mu.Unlock()
		notify(changeFiles | changeStatus)
		return
	}
	d, err := newDav(rawURL, user, pass)
	if err != nil {
		s.status = "notes: " + err.Error()
		s.mu.Unlock()
		notify(changeFiles | changeStatus)
		return
	}
	s.dav = d
	s.loadState()
	ctx, cancel := context.WithCancel(context.Background())
	s.cancel = cancel
	trigger := make(chan struct{}, 1)
	s.trigger.Store(&trigger)
	done := make(chan struct{})
	s.done = done
	s.mu.Unlock()
	go func() { defer close(done); s.loop(ctx, d, trigger) }()
	notify(changeFiles | changeStatus)
}

func (s *store) loadState() {
	s.state = syncState{}
	if b, err := os.ReadFile(filepath.Join(s.dir, stateFile)); err == nil {
		json.Unmarshal(b, &s.state)
	}
	if s.state.URL != s.dav.base.String() { // other server/folder: start over (nothing gets deleted)
		s.state = syncState{URL: s.dav.base.String()}
	}
	if s.state.Files == nil {
		s.state.Files = map[string]fileState{}
	}
	if s.state.Folders == nil {
		s.state.Folders = map[string]bool{}
	}
}

func (s *store) saveState() {
	if b, err := json.Marshal(s.state); err == nil {
		writeAtomic(filepath.Join(s.dir, stateFile), b)
	}
}

// loop: one sync per request; idles (blocked, no timer) in between.
func (s *store) loop(ctx context.Context, d *dav, trigger chan struct{}) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-trigger:
		}
		s.syncing.Store(true)
		notify(changeSync)
		changed, err := s.sync(ctx, d)
		s.syncing.Store(false)
		if ctx.Err() != nil {
			return
		}
		if err != nil {
			syncLog(d.base.Redacted(), err)
		}
		what := changeSync
		if s.setStatus(err) {
			what |= changeStatus
		}
		if changed {
			what |= changeFiles
		}
		notify(what)
	}
}

// stamp: size and mtime of a local file (0, 0 if missing).
func (s *store) stamp(rel string) (int64, int64) {
	fi, err := os.Stat(s.abs(rel))
	if err != nil {
		return 0, 0
	}
	return fi.Size(), fi.ModTime().UnixNano()
}

// localHash: content hash of a local note, "" = doesn't exist.
func (s *store) localHash(rel string) string {
	b, err := os.ReadFile(s.abs(rel))
	if err != nil {
		return ""
	}
	return hashOf(b)
}

// quickHash: like localHash, but takes the hash from the state when size and mtime are as at
// the last sync (no reading). Locked.
func (s *store) quickHash(rel string) string {
	size, mtime := s.stamp(rel)
	if size == 0 && mtime == 0 {
		return ""
	}
	prev, known := s.state.Files[rel]
	if known && prev.MTime == mtime && prev.Size == size {
		return prev.Hash
	}
	h := s.localHash(rel)
	if known && h == prev.Hash { // only touched (or state from before stamps): remember the stamp
		prev.Size, prev.MTime = size, mtime
		s.state.Files[rel] = prev
	}
	return h
}

// localTree: all note files and folders (relative paths).
func (s *store) localTree() (files, folders map[string]bool) {
	files, folders = map[string]bool{}, map[string]bool{}
	filepath.WalkDir(s.dir, func(p string, e os.DirEntry, err error) error {
		if err != nil || p == s.dir {
			return nil
		}
		if strings.HasPrefix(e.Name(), ".") {
			if e.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		rel, _ := filepath.Rel(s.dir, p)
		rel = filepath.ToSlash(rel)
		if e.IsDir() {
			folders[rel] = true
		} else if isNoteFile(e.Name()) {
			files[rel] = true
		}
		return nil
	})
	return
}

// syncRun: one sync pass.
type syncRun struct {
	s       *store
	d       *dav
	ctx     context.Context
	remote  *listing
	haveDir map[string]bool // remote folders known to exist (incl. created now)
	local   map[string]bool // local note files at the start, exact names as on disk
	changed bool            // local files changed → refresh the UI
}

// ensureDir creates the remote folder of rel's parent chain.
func (r *syncRun) ensureDir(folder string) error {
	if folder == "" || r.haveDir[folder] {
		return nil
	}
	if err := r.ensureDir(parent(folder)); err != nil {
		return err
	}
	if err := r.d.mkcol(r.ctx, folder); err != nil {
		return err
	}
	r.haveDir[folder] = true
	return nil
}

// sync compares local files, server files and the state of the last sync:
// changed on one side → copy to the other; deleted on one side and unchanged on the other → delete;
// changed on both → the server version is kept as a conflict copy (resolved by the user).
// Folders: files first, then folders – a folder is deleted only if nothing new is left in it.
// Reports whether local files changed.
func (s *store) sync(ctx context.Context, d *dav) (bool, error) {
	s.mu.Lock()
	s.dirty = false
	s.mu.Unlock()
	remote, err := d.list(ctx, "")
	if errors.Is(err, errNoRoot) {
		s.mu.Lock()
		known := len(s.state.Files)
		s.mu.Unlock()
		if known > 0 { // folder renamed/deleted on the server: don't take that as “delete everything”
			return false, fmt.Errorf("notes: the folder is missing on the server – nothing was deleted here")
		}
		if err = d.mkcol(ctx, ""); err == nil {
			remote, err = d.list(ctx, "")
		}
	}
	if err != nil {
		return false, err
	}
	r := &syncRun{s: s, d: d, ctx: ctx, remote: remote, haveDir: map[string]bool{}}
	for f := range remote.folders {
		r.haveDir[f] = true
	}
	s.mu.Lock()
	files, localDirs := s.localTree()
	r.local = maps.Clone(files)
	for n := range remote.files {
		files[n] = true
	}
	for n := range s.state.Files {
		files[n] = true
	}
	s.mu.Unlock()
	var errs []error
	for name := range files {
		if ctx.Err() != nil {
			return r.changed, ctx.Err()
		}
		// errPrecondition: changed on the server since the listing – the next sync picks it up.
		if err := r.syncFile(name); err != nil && !errors.Is(err, errPrecondition) {
			errs = append(errs, fmt.Errorf("%s: %w", name, err))
		}
	}
	if err := r.syncFolders(localDirs); err != nil {
		errs = append(errs, err)
	}
	s.mu.Lock()
	s.saveState()
	s.mu.Unlock()
	return r.changed, errors.Join(errs...)
}

func (r *syncRun) syncFile(name string) error {
	s, d, ctx := r.s, r.d, r.ctx
	s.mu.Lock()
	lh := ""
	if !r.otherCase(name) {
		lh = s.quickHash(name)
	}
	prev, known := s.state.Files[name]
	s.mu.Unlock()
	rf, onServer := r.remote.files[name]
	local := lh != ""
	localChanged := !known || lh != prev.Hash
	remoteChanged := !known || rf.etag != prev.ETag

	setState := func(etag, hash string) { // locked
		if etag == "" { // server sent no etag: take it from the listing
			etag = rf.etag
		}
		size, mtime := s.stamp(name)
		seen := s.state.Files[name].withHash(hash)
		s.state.Files[name] = fileState{ETag: etag, Hash: hash, Size: size, MTime: mtime, Seen: seen}
	}
	upload := func(ifMatch string) error {
		s.mu.Lock()
		data, err := os.ReadFile(s.abs(name))
		s.mu.Unlock()
		if err != nil {
			return err
		}
		if err := r.ensureDir(parent(name)); err != nil {
			return err
		}
		etag, err := d.put(ctx, name, data, ifMatch)
		if err != nil {
			return err
		}
		if etag == "" { // ask again so the next sync doesn't see a remote change
			etag = d.etag(ctx, name)
		}
		r.remote.files[name] = remoteFile{etag: etag}
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.localHash(name) != hashOf(data) { // edited while uploading: stays a local change
			s.state.Files[name] = fileState{ETag: etag, Hash: hashOf(data), Seen: s.state.Files[name].withHash(hashOf(data))}
			return nil
		}
		setState(etag, hashOf(data))
		return nil
	}
	// A new ETag doesn't always mean new content: servers re-tag files after a write, and may
	// briefly answer with an older version (Nextcloud shares). If the server has a content this
	// Mac synced before, nothing was changed elsewhere: the local version stays and goes up
	// again if it differs – no download over what was just typed, no conflict.
	var fetched []byte
	var fetchedETag string
	if known && onServer && remoteChanged && local {
		data, etag, err := d.get(ctx, name)
		if err != nil {
			return err
		}
		if etag == "" {
			etag = rf.etag
		}
		h := hashOf(data)
		if prev.knows(h) {
			rf.etag = etag
			r.remote.files[name] = rf
			s.mu.Lock()
			fs := s.state.Files[name]
			fs.ETag = etag
			s.state.Files[name] = fs
			s.mu.Unlock()
			if h == lh {
				s.mu.Lock()
				setState(etag, lh)
				s.mu.Unlock()
				return nil
			}
			if h != prev.Hash {
				syncLog(d.base.Redacted(), fmt.Errorf("%s: the server answered with an older version – uploading the current one", name))
			}
			return upload(etag)
		}
		fetched, fetchedETag = data, etag
	}

	// download writes the server version – unless the note was edited locally meanwhile.
	download := func() error {
		data, etag := fetched, fetchedETag
		if data == nil {
			var err error
			if data, etag, err = d.get(ctx, name); err != nil {
				return err
			}
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.localHash(name) != lh {
			return nil // edited right now: next round
		}
		p := s.abs(name)
		os.MkdirAll(filepath.Dir(p), 0o700)
		if err := writeAtomic(p, data); err != nil {
			return err
		}
		r.changed = true
		setState(etag, hashOf(data))
		return nil
	}

	switch {
	case local && onServer:
		if !localChanged && !remoteChanged {
			return nil
		}
		if !localChanged {
			return download()
		}
		if !remoteChanged {
			return upload(prev.ETag)
		}
		// Both changed (or first sync with a note of the same name on both sides).
		data, etag := fetched, fetchedETag
		if data == nil {
			var err error
			if data, etag, err = d.get(ctx, name); err != nil {
				return err
			}
		}
		if hashOf(data) == lh { // same content
			s.mu.Lock()
			setState(etag, lh)
			s.mu.Unlock()
			return nil
		}
		s.mu.Lock()
		err := s.keepConflict(name, data)
		s.mu.Unlock()
		if err != nil {
			return err
		}
		r.changed = true
		return upload(rf.etag) // the conflict copy goes up as a new note next round
	case local && !onServer:
		if known && !localChanged { // deleted on the server
			s.mu.Lock()
			os.Remove(s.abs(name))
			delete(s.state.Files, name)
			s.movedKinds(name, "")
			s.mu.Unlock()
			r.changed = true
			return nil
		}
		return upload("")
	case !local && onServer:
		if known && !remoteChanged { // deleted here
			if err := d.remove(ctx, name, rf.etag); err != nil {
				return err
			}
			delete(r.remote.files, name)
			s.mu.Lock()
			delete(s.state.Files, name)
			s.mu.Unlock()
			return nil
		}
		return download()
	default:
		s.mu.Lock()
		delete(s.state.Files, name)
		s.mu.Unlock()
		return nil
	}
}

// otherCase: the Mac's file system ignores case, the server doesn't. After renaming “NOTES” to
// “Notes” the old name still opens the renamed file here – it must count as gone, or it stays on
// the server next to the new one.
func (r *syncRun) otherCase(name string) bool {
	if r.local[name] {
		return false
	}
	for n := range r.local {
		if strings.EqualFold(n, name) {
			return true
		}
	}
	return false
}

// under: does anything in set lie inside folder f?
func under(set map[string]bool, f string) bool {
	for p := range set {
		if strings.HasPrefix(p, f+"/") {
			return true
		}
	}
	return false
}

// syncFolders: localDirs = local folders at the start of the sync (folders created since are
// remote ones, in haveDir).
func (r *syncRun) syncFolders(localDirs map[string]bool) error {
	s := r.s
	all := map[string]bool{}
	for f := range localDirs {
		all[f] = true
	}
	s.mu.Lock()
	for f := range s.state.Folders {
		all[f] = true
	}
	s.mu.Unlock()
	for f := range r.remote.folders {
		all[f] = true
	}
	for f := range r.haveDir {
		all[f] = true
	}
	// Deepest first: children are gone before their parent is checked.
	order := make([]string, 0, len(all))
	for f := range all {
		order = append(order, f)
	}
	sort.Slice(order, func(i, j int) bool {
		di, dj := strings.Count(order[i], "/"), strings.Count(order[j], "/")
		if di != dj {
			return di > dj
		}
		return order[i] < order[j]
	})
	remoteFiles := map[string]bool{}
	for f := range r.remote.files {
		remoteFiles[f] = true
	}
	var errs []error
	for _, f := range order {
		s.mu.Lock()
		known := s.state.Folders[f]
		_, lerr := os.Stat(s.abs(f))
		s.mu.Unlock()
		local, remote := lerr == nil, r.haveDir[f]
		switch {
		case local && remote:
			s.mu.Lock()
			s.state.Folders[f] = true
			s.mu.Unlock()
		case local && !remote:
			if known { // deleted on the server: remove here if nothing new is inside
				s.mu.Lock()
				err := os.Remove(s.abs(f)) // fails if not empty
				if err == nil {
					delete(s.state.Folders, f)
				}
				s.mu.Unlock()
				if err == nil {
					r.changed = true
					continue
				}
			}
			if err := r.ensureDir(f); err != nil {
				errs = append(errs, err)
				continue
			}
			s.mu.Lock()
			s.state.Folders[f] = true
			s.mu.Unlock()
		case !local && remote:
			if known && !under(remoteFiles, f) && !under(r.haveDir, f) { // deleted here, nothing new on the server
				gone, err := r.d.removeFolder(r.ctx, f)
				if err != nil {
					errs = append(errs, err)
					continue
				}
				if gone {
					delete(r.haveDir, f)
					s.mu.Lock()
					delete(s.state.Folders, f)
					s.mu.Unlock()
					continue
				}
				// other files (not notes) in it on the server: the folder stays, here too
			}
			s.mu.Lock()
			os.MkdirAll(s.abs(f), 0o700)
			s.state.Folders[f] = true
			s.mu.Unlock()
			r.changed = true
		default:
			s.mu.Lock()
			delete(s.state.Folders, f)
			s.mu.Unlock()
		}
	}
	return errors.Join(errs...)
}
