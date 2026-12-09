package notes

import (
	"context"
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"regexp"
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
// the same layout as the Nextcloud Notes app (subfolders = categories).
//
// Paths between Go and the UI are relative to the account folder, with "/" ("Work/Plan.md").

type node struct {
	Type     string  `json:"type"` // "folder" | "note"
	Path     string  `json:"path"`
	Name     string  `json:"name"`
	Mod      int64   `json:"mod,omitempty"` // Unix seconds
	Preview  string  `json:"preview,omitempty"`
	Children []*node `json:"children,omitempty"`
}

type fileState struct {
	ETag string `json:"etag"`
	Hash string `json:"hash"` // content at the last sync
}

type syncState struct {
	URL     string               `json:"url"` // server folder the state belongs to
	Files   map[string]fileState `json:"files"`
	Folders map[string]bool      `json:"folders"` // existed on both sides at the last sync
}

const stateFile = ".sync.json"

type store struct {
	mu      sync.Mutex // local files and state
	base    string     // all accounts
	dir     string     // current account
	state   syncState
	dav     *dav
	status  string
	trigger atomic.Pointer[chan struct{}] // read without the lock by kick
	done    chan struct{}                 // closed when the sync loop has ended
	cancel  context.CancelFunc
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

// migrate moves notes of the old single-folder layout (files directly in base) into an account.
func migrate(id string) {
	cfg, _ := os.UserConfigDir()
	os.Remove(filepath.Join(cfg, "local.topbar", "notes-sync.json"))
	dst := filepath.Join(st.base, id)
	os.MkdirAll(dst, 0o700)
	entries, _ := os.ReadDir(st.base)
	for _, e := range entries {
		if !e.IsDir() && isNoteFile(e.Name()) {
			os.Rename(filepath.Join(st.base, e.Name()), filepath.Join(dst, e.Name()))
		}
	}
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

var (
	checkLine = regexp.MustCompile(`^\s*[-*] \[([ xX])\]( |$)`)
	listLine  = regexp.MustCompile(`^\s*[-*] `)
)

// preview: to-do lists "3/5 done", lists "4 items", otherwise the text after the title line.
func preview(b []byte) string {
	for !utf8.Valid(b) && len(b) > 0 {
		b = b[:len(b)-1]
	}
	lines := strings.Split(string(b), "\n")
	if len(lines) > 0 {
		lines = lines[1:]
	}
	done, todos, items, other := 0, 0, 0, false
	for _, l := range lines {
		if strings.TrimSpace(l) == "" {
			continue
		}
		if m := checkLine.FindStringSubmatch(l); m != nil {
			todos++
			if m[1] != " " {
				done++
			}
		} else if listLine.MatchString(l + " ") {
			items++
		} else {
			other = true
		}
	}
	switch {
	case other:
	case todos > 0 && items == 0:
		return fmt.Sprintf("%d/%d done", done, todos)
	case items > 0 && todos == 0:
		if items == 1 {
			return "1 item"
		}
		return fmt.Sprintf("%d items", items)
	}
	text := strings.Join(strings.Fields(strings.Join(lines, " ")), " ")
	if utf8.RuneCountInString(text) > 120 {
		text = string([]rune(text)[:120])
	}
	return text
}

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
		p := name
		if rel != "" {
			p = rel + "/" + name
		}
		if e.IsDir() {
			folders = append(folders, &node{Type: "folder", Path: p, Name: name, Children: s.walk(p)})
			continue
		}
		if !isNoteFile(name) {
			continue
		}
		fi, err := e.Info()
		if err != nil {
			continue
		}
		notes = append(notes, &node{Type: "note", Path: p, Name: strings.TrimSuffix(name, filepath.Ext(name)),
			Mod: fi.ModTime().Unix(), Preview: preview(readHead(filepath.Join(dir, name), 16<<10))})
	}
	sort.Slice(folders, func(i, j int) bool { return strings.ToLower(folders[i].Name) < strings.ToLower(folders[j].Name) })
	sort.Slice(notes, func(i, j int) bool { return strings.ToLower(notes[i].Name) < strings.ToLower(notes[j].Name) })
	return append(folders, notes...)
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

// write saves the text; the file is renamed when the title (first line) changes.
// Returns the (possibly new) path.
func (s *store) write(rel, text string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	old, err := s.notePath(rel)
	if err != nil {
		return "", err
	}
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
	if name != file {
		if err := os.Rename(old, filepath.Join(filepath.Dir(old), name)); err != nil {
			name = file
		}
	}
	s.kick()
	return join(folder, name), nil
}

func (s *store) create(folder string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	dir, err := s.folderPath(folder)
	if err != nil {
		return "", err
	}
	os.MkdirAll(dir, 0o700)
	name := uniqueName(dir, "New Note", ".md", "")
	if err := writeAtomic(filepath.Join(dir, name), []byte("New Note\n\n")); err != nil {
		return "", err
	}
	s.kick()
	return join(folder, name), nil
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
	s.kick()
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
	s.kick()
	return join(parent(rel), n), nil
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
	s.kick()
	return join(dest, n), nil
}

// remove a note, or a folder with everything in it.
func (s *store) remove(rel string) error {
	if !validRel(rel) {
		return fmt.Errorf("invalid path %q", rel)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	err := os.RemoveAll(s.abs(rel))
	s.kick()
	return err
}

// ---------- Sync ----------

func (s *store) kick() {
	if t := s.trigger.Load(); t != nil {
		select {
		case *t <- struct{}{}:
		default:
		}
	}
}

func (s *store) setStatus(err error) {
	st := ""
	if err != nil {
		st = err.Error()
	}
	s.mu.Lock()
	same := s.status == st
	s.status = st
	s.mu.Unlock()
	if !same { // changed files notify by themselves (sync)
		notify()
	}
}

func (s *store) getStatus() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.status
}

// configure switches to account id and (re)starts syncing; url "" = local only.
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
	s.dav, s.status = nil, ""
	s.dir = filepath.Join(s.base, id)
	os.MkdirAll(s.dir, 0o700)
	if rawURL == "" {
		s.mu.Unlock()
		notify()
		return
	}
	d, err := newDav(rawURL, user, pass)
	if err != nil {
		s.status = "notes: " + err.Error()
		s.mu.Unlock()
		notify()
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
	s.kick()
	notify()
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

// loop: sync when triggered (after a short pause, so typing bundles into one upload)
// and every 30 minutes (opening the notes syncs anyway).
func (s *store) loop(ctx context.Context, d *dav, trigger chan struct{}) {
	tick := time.NewTicker(30 * time.Minute)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-trigger:
			select {
			case <-ctx.Done():
				return
			case <-time.After(2 * time.Second):
			}
		case <-tick.C:
		}
		err := s.sync(ctx, d)
		if ctx.Err() != nil {
			return
		}
		s.setStatus(err)
	}
}

// localHash: content hash of a local note, "" = doesn't exist.
func (s *store) localHash(rel string) string {
	b, err := os.ReadFile(s.abs(rel))
	if err != nil {
		return ""
	}
	return hashOf(b)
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
// changed on both → the server version is kept as an extra “(conflict)” note.
// Folders: files first, then folders – a folder is deleted only if nothing new is left in it.
func (s *store) sync(ctx context.Context, d *dav) error {
	remote, err := d.list(ctx)
	if errors.Is(err, errNoRoot) {
		s.mu.Lock()
		known := len(s.state.Files)
		s.mu.Unlock()
		if known > 0 { // folder renamed/deleted on the server: don't take that as “delete everything”
			return fmt.Errorf("notes: the folder is missing on the server – nothing was deleted here")
		}
		if err = d.mkcol(ctx, ""); err == nil {
			remote, err = d.list(ctx)
		}
	}
	if err != nil {
		return err
	}
	r := &syncRun{s: s, d: d, ctx: ctx, remote: remote, haveDir: map[string]bool{}}
	for f := range remote.folders {
		r.haveDir[f] = true
	}
	s.mu.Lock()
	files, _ := s.localTree()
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
			return ctx.Err()
		}
		if err := r.syncFile(name); err != nil {
			errs = append(errs, fmt.Errorf("%s: %w", name, err))
		}
	}
	if err := r.syncFolders(); err != nil {
		errs = append(errs, err)
	}
	s.mu.Lock()
	s.saveState()
	s.mu.Unlock()
	if r.changed {
		notify()
	}
	return errors.Join(errs...)
}

func (r *syncRun) syncFile(name string) error {
	s, d, ctx := r.s, r.d, r.ctx
	s.mu.Lock()
	lh := s.localHash(name)
	prev, known := s.state.Files[name]
	s.mu.Unlock()
	rf, onServer := r.remote.files[name]
	local := lh != ""
	localChanged := !known || lh != prev.Hash
	remoteChanged := !known || rf.etag != prev.ETag

	setState := func(etag, hash string) {
		s.mu.Lock()
		if etag == "" { // server sent no etag: take it from the listing
			etag = rf.etag
		}
		s.state.Files[name] = fileState{ETag: etag, Hash: hash}
		s.mu.Unlock()
	}
	upload := func(ifMatch string) error {
		data, err := s.read(name)
		if err != nil {
			return err
		}
		if err := r.ensureDir(parent(name)); err != nil {
			return err
		}
		etag, err := d.put(ctx, name, []byte(data), ifMatch)
		if err != nil {
			return err
		}
		if etag == "" { // ask again so the next sync doesn't see a remote change
			etag = r.etagOf(name)
		}
		r.remote.files[name] = remoteFile{etag: etag}
		setState(etag, hashOf([]byte(data)))
		return nil
	}
	// download writes the server version – unless the note was edited locally meanwhile.
	download := func(as string) error {
		data, etag, err := d.get(ctx, name)
		if err != nil {
			return err
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		if as == name && s.localHash(name) != lh {
			return nil // edited right now: next round
		}
		p := s.abs(as)
		os.MkdirAll(filepath.Dir(p), 0o700)
		if err := writeAtomic(p, data); err != nil {
			return err
		}
		r.changed = true
		if as == name {
			if etag == "" {
				etag = rf.etag
			}
			s.state.Files[name] = fileState{ETag: etag, Hash: hashOf(data)}
		}
		return nil
	}

	switch {
	case local && onServer:
		if !localChanged && !remoteChanged {
			return nil
		}
		if !localChanged {
			return download(name)
		}
		if !remoteChanged {
			return upload(prev.ETag)
		}
		// Both changed (or first sync with a note of the same name on both sides).
		data, etag, err := d.get(ctx, name)
		if err != nil {
			return err
		}
		if hashOf(data) == lh { // same content
			if etag == "" {
				etag = rf.etag
			}
			setState(etag, lh)
			return nil
		}
		s.mu.Lock()
		dir := filepath.Dir(s.abs(name))
		ext := path.Ext(name)
		conflict := uniqueName(dir, strings.TrimSuffix(path.Base(name), ext)+" (conflict "+time.Now().Format("2006-01-02 15-04")+")", ext, "")
		err = writeAtomic(filepath.Join(dir, conflict), data)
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
		return download(name)
	default:
		s.mu.Lock()
		delete(s.state.Files, name)
		s.mu.Unlock()
		return nil
	}
}

func (r *syncRun) etagOf(name string) string {
	if l, err := r.d.list(r.ctx); err == nil {
		return l.files[name].etag
	}
	return ""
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

func (r *syncRun) syncFolders() error {
	s := r.s
	s.mu.Lock()
	_, localDirs := s.localTree()
	all := map[string]bool{}
	for f := range localDirs {
		all[f] = true
	}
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
				s.mu.Unlock()
				if err == nil {
					r.changed = true
					s.mu.Lock()
					delete(s.state.Folders, f)
					s.mu.Unlock()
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
				if err := r.d.removeFolder(r.ctx, f); err != nil {
					errs = append(errs, err)
					continue
				}
				delete(r.haveDir, f)
				s.mu.Lock()
				delete(s.state.Folders, f)
				s.mu.Unlock()
				continue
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
