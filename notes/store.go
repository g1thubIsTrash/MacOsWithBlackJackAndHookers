package notes

import (
	"context"
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// Notes are plain Markdown files in one folder (~/Library/Application Support/local.topbar/notes),
// the file name is the title. With a WebDAV folder configured, they are synced both ways –
// the same layout as the Nextcloud Notes app, so notes show up there too.

type noteInfo struct {
	File    string `json:"file"`
	Title   string `json:"title"`
	Mod     int64  `json:"mod"` // Unix seconds
	Preview string `json:"preview"`
}

type fileState struct {
	ETag string `json:"etag"`
	Hash string `json:"hash"` // content at the last sync
}

type syncState struct {
	URL   string               `json:"url"` // folder the state belongs to
	Files map[string]fileState `json:"files"`
}

type store struct {
	mu       sync.Mutex // local files and state
	dir      string
	statePth string
	state    syncState
	dav      *dav
	status   string
	trigger  chan struct{}
	cancel   context.CancelFunc
}

var st = newStore()

func newStore() *store {
	base, err := os.UserConfigDir()
	if err != nil {
		base = os.TempDir()
	}
	s := &store{
		dir:      filepath.Join(base, "local.topbar", "notes"),
		statePth: filepath.Join(base, "local.topbar", "notes-sync.json"),
	}
	os.MkdirAll(s.dir, 0o700)
	return s
}

func isNoteFile(name string) bool {
	if strings.HasPrefix(name, ".") {
		return false
	}
	ext := strings.ToLower(filepath.Ext(name))
	return ext == ".md" || ext == ".txt"
}

func hashOf(b []byte) string {
	h := sha1.Sum(b)
	return hex.EncodeToString(h[:])
}

func (s *store) path(file string) (string, error) {
	if file == "" || file != filepath.Base(file) || !isNoteFile(file) {
		return "", fmt.Errorf("invalid note name %q", file)
	}
	return filepath.Join(s.dir, file), nil
}

// ---------- Local ----------

func (s *store) list() []noteInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	entries, _ := os.ReadDir(s.dir)
	out := make([]noteInfo, 0, len(entries))
	for _, e := range entries {
		if e.IsDir() || !isNoteFile(e.Name()) {
			continue
		}
		fi, err := e.Info()
		if err != nil {
			continue
		}
		n := noteInfo{File: e.Name(), Title: strings.TrimSuffix(e.Name(), filepath.Ext(e.Name())), Mod: fi.ModTime().Unix()}
		if b, err := readHead(filepath.Join(s.dir, e.Name()), 300); err == nil {
			n.Preview = preview(b)
		}
		out = append(out, n)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Mod != out[j].Mod {
			return out[i].Mod > out[j].Mod
		}
		return out[i].File < out[j].File
	})
	return out
}

func readHead(p string, n int) ([]byte, error) {
	f, err := os.Open(p)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	b := make([]byte, n)
	k, _ := f.Read(b)
	return b[:k], nil
}

// preview: the text after the title line, on one line.
func preview(b []byte) string {
	for !utf8.Valid(b) && len(b) > 0 {
		b = b[:len(b)-1] // cut in the middle of a character
	}
	lines := strings.Split(string(b), "\n")
	if len(lines) > 0 {
		lines = lines[1:]
	}
	return strings.Join(strings.Fields(strings.Join(lines, " ")), " ")
}

func (s *store) read(file string) (string, error) {
	p, err := s.path(file)
	if err != nil {
		return "", err
	}
	b, err := os.ReadFile(p)
	return string(b), err
}

// titleOf: first non-empty line without Markdown heading marks, usable as a file name.
func titleOf(text string) string {
	for _, l := range strings.Split(text, "\n") {
		l = strings.TrimSpace(strings.TrimLeft(strings.TrimSpace(l), "#"))
		if l == "" {
			continue
		}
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
		l = strings.TrimLeft(l, ".")
		if utf8.RuneCountInString(l) > 60 {
			l = string([]rune(l)[:60])
		}
		if l = strings.TrimSpace(l); l != "" {
			return l
		}
	}
	return "Untitled"
}

func writeAtomic(p string, data []byte) error {
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

// uniqueName: name, or "name 2.md" … if taken by another file.
func (s *store) uniqueName(title, ext, except string) string {
	for i := 1; ; i++ {
		name := title + ext
		if i > 1 {
			name = fmt.Sprintf("%s %d%s", title, i, ext)
		}
		if strings.EqualFold(name, except) {
			return name
		}
		if _, err := os.Stat(filepath.Join(s.dir, name)); errors.Is(err, os.ErrNotExist) {
			return name
		}
	}
}

// write saves the text; the file is renamed when the title (first line) changes.
// Returns the (possibly new) file name.
func (s *store) write(file, text string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	old, err := s.path(file)
	if err != nil {
		return "", err
	}
	ext := filepath.Ext(file)
	name := file
	if want := titleOf(text); want != strings.TrimSuffix(file, ext) {
		name = s.uniqueName(want, ext, file)
	}
	if err := writeAtomic(filepath.Join(s.dir, name), []byte(text)); err != nil {
		return "", err
	}
	if name != file {
		os.Remove(old)
	}
	s.kick()
	return name, nil
}

func (s *store) create() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	name := s.uniqueName("New Note", ".md", "")
	if err := writeAtomic(filepath.Join(s.dir, name), []byte("New Note\n\n")); err != nil {
		return "", err
	}
	s.kick()
	return name, nil
}

func (s *store) remove(file string) error {
	p, err := s.path(file)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	err = os.Remove(p)
	s.kick()
	return err
}

// ---------- Sync ----------

func (s *store) kick() {
	if s.trigger != nil {
		select {
		case s.trigger <- struct{}{}:
		default:
		}
	}
}

func (s *store) setStatus(err error) {
	s.mu.Lock()
	if err != nil {
		s.status = err.Error()
	} else {
		s.status = ""
	}
	s.mu.Unlock()
	notify()
}

func (s *store) getStatus() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.status
}

// configure (re)starts syncing; url "" = local only.
func (s *store) configure(rawURL, user, pass string) {
	s.mu.Lock()
	if s.cancel != nil {
		s.cancel()
		s.cancel = nil
	}
	s.dav, s.trigger, s.status = nil, nil, ""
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
	s.trigger = trigger
	s.mu.Unlock()
	go s.loop(ctx, d, trigger)
	s.kick()
}

func (s *store) loadState() {
	s.state = syncState{}
	if b, err := os.ReadFile(s.statePth); err == nil {
		json.Unmarshal(b, &s.state)
	}
	if s.state.URL != s.dav.base.String() { // other server/folder: start over (nothing gets deleted)
		s.state = syncState{URL: s.dav.base.String()}
	}
	if s.state.Files == nil {
		s.state.Files = map[string]fileState{}
	}
}

func (s *store) saveState() {
	if b, err := json.Marshal(s.state); err == nil {
		writeAtomic(s.statePth, b)
	}
}

// loop: sync when triggered (after a short pause, so typing bundles into one upload)
// and every 5 minutes.
func (s *store) loop(ctx context.Context, d *dav, trigger chan struct{}) {
	tick := time.NewTicker(5 * time.Minute)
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
func (s *store) localHash(name string) string {
	b, err := os.ReadFile(filepath.Join(s.dir, name))
	if err != nil {
		return ""
	}
	return hashOf(b)
}

func (s *store) localNames() map[string]bool {
	out := map[string]bool{}
	entries, _ := os.ReadDir(s.dir)
	for _, e := range entries {
		if !e.IsDir() && isNoteFile(e.Name()) {
			out[e.Name()] = true
		}
	}
	return out
}

// sync compares local files, server files and the state of the last sync:
// changed on one side → copy to the other; deleted on one side and unchanged on the other → delete;
// changed on both → the server version is kept as an extra “(conflict)” note.
func (s *store) sync(ctx context.Context, d *dav) error {
	remote, err := d.list(ctx)
	if err != nil {
		return err
	}
	s.mu.Lock()
	names := s.localNames()
	for n := range remote {
		names[n] = true
	}
	for n := range s.state.Files {
		names[n] = true
	}
	s.mu.Unlock()
	changed := false
	var errs []error
	for name := range names {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		c, err := s.syncOne(ctx, d, name, remote)
		changed = changed || c
		if err != nil {
			errs = append(errs, fmt.Errorf("%s: %w", name, err))
		}
	}
	s.mu.Lock()
	s.saveState()
	s.mu.Unlock()
	if changed {
		notify()
	}
	return errors.Join(errs...)
}

func (s *store) syncOne(ctx context.Context, d *dav, name string, remote map[string]remoteFile) (bool, error) {
	s.mu.Lock()
	lh := s.localHash(name)
	prev, known := s.state.Files[name]
	s.mu.Unlock()
	r, onServer := remote[name]
	local := lh != ""
	localChanged := !known || lh != prev.Hash
	remoteChanged := !known || r.etag != prev.ETag

	setState := func(etag, hash string) {
		s.mu.Lock()
		if etag == "" { // server sent no etag: take it from the next listing
			etag = r.etag
		}
		s.state.Files[name] = fileState{ETag: etag, Hash: hash}
		s.mu.Unlock()
	}
	drop := func() {
		s.mu.Lock()
		delete(s.state.Files, name)
		s.mu.Unlock()
	}
	upload := func(ifMatch string) error {
		data, err := s.read(name)
		if err != nil {
			return err
		}
		etag, err := d.put(ctx, name, []byte(data), ifMatch)
		if err != nil {
			return err
		}
		if etag == "" { // ask again so the next sync doesn't see a remote change
			if l, err := d.list(ctx); err == nil {
				etag = l[name].etag
			}
		}
		setState(etag, hashOf([]byte(data)))
		return nil
	}
	// download writes the server version – unless the note was edited locally meanwhile.
	download := func(as string) (bool, error) {
		data, etag, err := d.get(ctx, name)
		if err != nil {
			return false, err
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		if as == name && s.localHash(name) != lh {
			return false, nil // edited right now: next round
		}
		if err := writeAtomic(filepath.Join(s.dir, as), data); err != nil {
			return false, err
		}
		if as == name {
			if etag == "" {
				etag = r.etag
			}
			s.state.Files[name] = fileState{ETag: etag, Hash: hashOf(data)}
		}
		return true, nil
	}

	switch {
	case local && onServer:
		if !localChanged && !remoteChanged {
			return false, nil
		}
		if !localChanged {
			return download(name)
		}
		if !remoteChanged {
			return false, upload(prev.ETag)
		}
		// Both changed (or first sync with a note of the same name on both sides).
		data, etag, err := d.get(ctx, name)
		if err != nil {
			return false, err
		}
		if hashOf(data) == lh { // same content
			if etag == "" {
				etag = r.etag
			}
			setState(etag, lh)
			return false, nil
		}
		s.mu.Lock()
		ext := filepath.Ext(name)
		conflict := s.uniqueName(strings.TrimSuffix(name, ext)+" (conflict "+time.Now().Format("2006-01-02 15-04")+")", ext, "")
		err = writeAtomic(filepath.Join(s.dir, conflict), data)
		s.mu.Unlock()
		if err != nil {
			return false, err
		}
		return true, upload(r.etag) // the conflict copy goes up as a new note next round
	case local && !onServer:
		if known && !localChanged { // deleted on the server
			s.mu.Lock()
			os.Remove(filepath.Join(s.dir, name))
			delete(s.state.Files, name)
			s.mu.Unlock()
			return true, nil
		}
		return false, upload("")
	case !local && onServer:
		if known && !remoteChanged { // deleted here
			if err := d.remove(ctx, name, r.etag); err != nil {
				return false, err
			}
			drop()
			return false, nil
		}
		return download(name)
	default:
		drop()
		return false, nil
	}
}
