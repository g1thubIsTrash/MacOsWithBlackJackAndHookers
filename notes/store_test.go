package notes

import (
	"context"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/net/webdav"
)

// The tests must not write into the app's real log.
func TestMain(m *testing.M) {
	dir, _ := os.MkdirTemp("", "notes-log")
	logDir = func() string { return dir }
	code := m.Run()
	os.RemoveAll(dir)
	os.Exit(code)
}

func testServer(t *testing.T) (string, string) {
	srvDir := t.TempDir()
	h := &webdav.Handler{FileSystem: webdav.Dir(srvDir), LockSystem: webdav.NewMemLS()}
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	return srv.URL + "/Notes/", srvDir
}

func newTestStore(t *testing.T, url string) *store {
	d := t.TempDir()
	s := &store{base: d, dir: filepath.Join(d, "acc")}
	os.MkdirAll(s.dir, 0o700)
	dv, err := newDav(url, "u", "p")
	if err != nil {
		t.Fatal(err)
	}
	s.dav = dv
	s.loadState()
	return s
}

func syncOK(t *testing.T, s *store) {
	t.Helper()
	if _, err := s.sync(context.Background(), s.dav); err != nil {
		t.Fatal(err)
	}
}

func exists(s *store, rel string) bool {
	_, err := os.Stat(s.abs(rel))
	return err == nil
}

func TestSync(t *testing.T) {
	url, _ := testServer(t)
	a, b := newTestStore(t, url), newTestStore(t, url)
	name, _ := a.create("", kindText)
	name, _ = a.write(name, "Einkauf\nMilch")
	if name != "Einkauf.md" {
		t.Fatalf("name %q", name)
	}
	syncOK(t, a) // creates the folder (MKCOL)
	syncOK(t, a)
	syncOK(t, b)
	if txt, _ := b.read("Einkauf.md"); txt != "Einkauf\nMilch" {
		t.Fatalf("b got %q", txt)
	}
	b.write("Einkauf.md", "Einkauf\nMilch\nBrot")
	syncOK(t, b)
	syncOK(t, a)
	if txt, _ := a.read("Einkauf.md"); txt != "Einkauf\nMilch\nBrot" {
		t.Fatalf("a got %q", txt)
	}
	// conflict: both versions kept
	a.write("Einkauf.md", "Einkauf\nA")
	b.write("Einkauf.md", "Einkauf\nB")
	syncOK(t, a)
	syncOK(t, b)
	if txt, _ := b.read("Einkauf.md"); txt != "Einkauf\nB" {
		t.Fatalf("b local should win: %q", txt)
	}
	if len(b.tree()) != 2 {
		t.Fatalf("expected conflict copy, got %d", len(b.tree()))
	}
	syncOK(t, b)
	syncOK(t, a)
	b.remove("Einkauf.md")
	syncOK(t, b)
	syncOK(t, a)
	if exists(a, "Einkauf.md") {
		t.Fatal("delete not synced")
	}
	n2, _ := a.write(a.tree()[0].Path, "# Neu: Titel/x\ntext")
	if n2 != "Neu- Titel-x.md" {
		t.Fatalf("rename %q", n2)
	}
}

func TestFolders(t *testing.T) {
	url, srvDir := testServer(t)
	a, b := newTestStore(t, url), newTestStore(t, url)
	syncOK(t, a)
	// nested folders and a note inside, created on a
	f, _ := a.createFolder("")
	f, _ = a.rename(f, "Arbeit")
	sub, _ := a.createFolder(f)
	n, _ := a.create(sub, kindText)
	n, _ = a.write(n, "Plan\n- [ ] eins\n- [x] zwei")
	if n != "Arbeit/New Folder/Plan.md" {
		t.Fatalf("path %q", n)
	}
	empty, _ := a.createFolder("")
	empty, _ = a.rename(empty, "Leer")
	syncOK(t, a)
	if _, err := os.Stat(filepath.Join(srvDir, "Notes", "Arbeit", "New Folder", "Plan.md")); err != nil {
		t.Fatal("not uploaded:", err)
	}
	syncOK(t, b)
	if txt, _ := b.read(n); txt != "Plan\n- [ ] eins\n- [x] zwei" {
		t.Fatalf("b got %q", txt)
	}
	if !exists(b, empty) {
		t.Fatal("empty folder not synced")
	}
	tree := b.tree()
	if tree[0].Type != "folder" || tree[0].Name != "Arbeit" || tree[0].Children[0].Children[0].Preview != "1/2 done" {
		t.Fatalf("tree %+v", tree[0])
	}

	// move the folder on b → a follows, old folder gone on the server
	moved, err := b.move(sub, "")
	if err != nil || moved != "New Folder" {
		t.Fatalf("move %q %v", moved, err)
	}
	syncOK(t, b)
	syncOK(t, a)
	if !exists(a, "New Folder/Plan.md") || exists(a, sub) {
		t.Fatalf("move not synced: %v %v", exists(a, "New Folder/Plan.md"), exists(a, sub))
	}
	if _, err := os.Stat(filepath.Join(srvDir, "Notes", "Arbeit", "New Folder")); err == nil {
		t.Fatal("old folder still on the server")
	}

	// delete a folder on a → gone on b
	a.remove("New Folder")
	syncOK(t, a)
	syncOK(t, b)
	if exists(b, "New Folder") {
		t.Fatal("folder delete not synced")
	}

	// deleted on a, but b added a note meanwhile → the folder stays everywhere
	a.remove("Arbeit")
	b.create("Arbeit", kindText)
	syncOK(t, a)
	syncOK(t, b)
	syncOK(t, a)
	if !exists(a, "Arbeit/New Note.md") {
		t.Fatal("new note in a deleted folder was lost")
	}
}

func TestPreview(t *testing.T) {
	if p := preview([]byte("T\n- [x] a\n- [ ] b\n\n- [x] c\n")); p != "2/3 done" {
		t.Fatal(p)
	}
	if p := preview([]byte("T\n- [x] a\ntext")); p != "- [x] a text" {
		t.Fatal(p)
	}
	if p := preview([]byte("T\n- a\n  - b\n- \n")); p != "3 items" {
		t.Fatal(p)
	}
	if p := preview([]byte("T\n- [ ] a\n  - [x] b\n")); p != "1/2 done" {
		t.Fatal(p)
	}
}

// Changing only the case of the title must not delete the note (APFS is case-insensitive).
func TestRenameCaseOnly(t *testing.T) {
	d := t.TempDir()
	s := &store{base: d, dir: filepath.Join(d, "acc")}
	os.MkdirAll(s.dir, 0o700)
	p, err := s.write(mustCreate(t, s), "foo\nbody")
	if err != nil {
		t.Fatal(err)
	}
	p, err = s.write(p, "Foo\nbody")
	if err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(s.abs(p))
	if err != nil || string(b) != "Foo\nbody" {
		t.Fatalf("note lost: %q %v", b, err)
	}
}

func mustCreate(t *testing.T, s *store) string {
	p, err := s.create("", kindText)
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestKind(t *testing.T) {
	for _, c := range []struct {
		text string
		kind int
	}{
		{"T\n\nsome text", kindText},
		{"T", kindText},
		{"# Title\nplain", kindText}, // the title line doesn't count
		{"T\n- [ ] a\n  - [x] b\n- [X] c", kindTodo},
		{"T\n- [ ] ", kindTodo},
		{"T\n- a\n  - b\n\n* c", kindList},
		{"T\n- ", kindList},
		{"T\n- [ ] a\n- b", kindText}, // mixed: a text with lists
		{"T\ntext\n- [ ] a", kindText},
		{"T\n## Heading", kindMarkdown},
		{"T\n- [ ] see [doc](https://x.y)", kindMarkdown},
		{"T\n```\ncode\n```", kindMarkdown},
		{"T\n| a | b |\n|---|---|", kindMarkdown},
		{"T\na | b\n--- | ---", kindMarkdown},
		{"T\n> quote", kindMarkdown},
		{"T\n---", kindMarkdown},
		{"T\nsome **bold** text", kindMarkdown},
		{"T\n![img](a.png)", kindMarkdown},
		{"T\n#hashtag and a_b_c", kindText},
	} {
		if k, _ := analyze(c.text); k != c.kind {
			t.Errorf("%q: kind %d, want %d", c.text, k, c.kind)
		}
	}
}

// A to-do item is done only when it and all its sub-items are checked.
func TestDoneWithChildren(t *testing.T) {
	for text, want := range map[string]string{
		"T\n- [x] a\n  - [ ] b\n":                     "0/2 done",
		"T\n- [x] a\n  - [x] b\n- [ ] c":              "2/3 done",
		"T\n- [x] a\n  - [x] b\n    - [ ] c\n- [x] d": "1/4 done",
		"T\n- [ ] a\n  - [x] b\n":                     "1/2 done",
	} {
		if p := preview([]byte(text)); p != want {
			t.Errorf("%q: %q, want %q", text, p, want)
		}
	}
	// levels grow by at most one: an over-indented item is a child of the item above
	_, items := analyze("T\n- [x] a\n      - [ ] b")
	if items[1].level != 1 || complete(items, 0) {
		t.Fatalf("items %+v", items)
	}
}

func TestCreateKinds(t *testing.T) {
	d := t.TempDir()
	s := &store{base: d, dir: filepath.Join(d, "acc")}
	os.MkdirAll(s.dir, 0o700)
	for _, k := range []int{kindText, kindTodo, kindList} {
		p, err := s.create("", k)
		if err != nil {
			t.Fatal(err)
		}
		txt, _ := s.read(p)
		if got, _ := analyze(txt); got != k {
			t.Errorf("new note of kind %d is %d: %q", k, got, txt)
		}
	}
}

// Sync conflict: both versions kept, marked, resolvable.
func TestConflictResolve(t *testing.T) {
	url, _ := testServer(t)
	a, b := newTestStore(t, url), newTestStore(t, url)
	p, _ := a.create("", kindText)
	p, _ = a.write(p, "Plan\nv1")
	syncOK(t, a)
	syncOK(t, b)
	a.write(p, "Plan\nA")
	b.write(p, "Plan\nB")
	syncOK(t, a)
	syncOK(t, b)
	if f := b.takeFresh(); len(f) != 1 || f[0] != p {
		t.Fatalf("fresh %v", f)
	}
	n := b.noteNode(p)
	if n == nil || !n.Conflict {
		t.Fatalf("not marked: %+v", n)
	}
	cp := b.conflicts[p]
	if txt, _ := b.read(cp); txt != "Plan\nA" {
		t.Fatalf("conflict copy %q", txt)
	}
	// the mark follows a rename of the note
	p2, _ := b.write(p, "Plan 2\nB")
	if b.conflicts[p2] != cp {
		t.Fatalf("conflicts %v", b.conflicts)
	}
	got, err := b.resolve(p2, "server")
	if err != nil {
		t.Fatal(err)
	}
	if txt, _ := b.read(got); txt != "Plan\nA" || len(b.conflicts) != 0 {
		t.Fatalf("server: %q at %q", txt, got)
	}
	// my version is not lost: it stays in the copy
	if txt, _ := b.read(cp); txt != "Plan 2\nB" {
		t.Fatalf("copy after taking the server's: %q", txt)
	}
	b.remove(cp)
	syncOK(t, b)
	syncOK(t, a)
	if len(a.tree()) != 1 {
		t.Fatalf("a: %d notes", len(a.tree()))
	}

	// keep both: the copy stays as a note, the mark goes
	a.write(got, "Plan\nA2")
	b.write(got, "Plan\nB2")
	syncOK(t, a)
	syncOK(t, b)
	if _, err := b.resolve(got, "both"); err != nil || len(b.conflicts) != 0 || len(b.tree()) != 2 {
		t.Fatalf("both: %v %v %d", err, b.conflicts, len(b.tree()))
	}
	// the conflicts survive a restart (account switch)
	b.write(b.tree()[0].Path, "Plan\nB3")
	a.write(got, "Plan\nA3")
	syncOK(t, a)
	syncOK(t, b)
	b.loadConflicts()
	if len(b.conflicts) != 1 {
		t.Fatalf("not persisted: %v", b.conflicts)
	}
}

// Saving must not silently overwrite a version the sync downloaded while the editor had changes.
func TestSaveAfterDownloadIsConflict(t *testing.T) {
	d := t.TempDir()
	s := &store{base: d, dir: filepath.Join(d, "acc")}
	os.MkdirAll(s.dir, 0o700)
	p, _ := s.create("", kindText)
	base := "Note\nold"
	p, _ = s.write(p, base)
	os.WriteFile(s.abs(p), []byte("Note\nfrom the server"), 0o600) // what a sync download does
	n, err := s.save(p, "Note\nmine", &base)
	if err != nil || !n.Conflict {
		t.Fatalf("no conflict: %+v %v", n, err)
	}
	if txt, _ := s.read(p); txt != "Note\nmine" {
		t.Fatalf("note %q", txt)
	}
	if txt, _ := s.read(s.conflicts[p]); txt != "Note\nfrom the server" {
		t.Fatalf("copy %q", txt)
	}
	// same base as on disk: no conflict
	cur := "Note\nmine"
	if n, _ := s.save(p, "Note\nmine 2", &cur); len(s.conflicts) != 1 || n.Path != p {
		t.Fatalf("unexpected: %+v %v", n, s.conflicts)
	}
	if _, err := s.resolve(p, "mine"); err != nil || len(s.conflicts) != 0 || len(s.tree()) != 1 {
		t.Fatalf("mine: %v %v", err, s.conflicts)
	}
}

// Deleting a folder must not delete files on the server that aren't notes.
func TestFolderDeleteKeepsOtherFiles(t *testing.T) {
	url, srvDir := testServer(t)
	a := newTestStore(t, url)
	f, _ := a.createFolder("")
	n, _ := a.create(f, kindText)
	a.write(n, "X\ny")
	syncOK(t, a)
	other := filepath.Join(srvDir, "Notes", f, "picture.png")
	os.WriteFile(other, []byte("png"), 0o600)
	a.remove(f)
	syncOK(t, a)
	if _, err := os.Stat(other); err != nil {
		t.Fatal("other file deleted:", err)
	}
	if _, err := os.Stat(filepath.Join(srvDir, "Notes", f, "X.md")); err == nil {
		t.Fatal("note not deleted on the server")
	}
	if !exists(a, f) {
		t.Fatal("kept folder should come back here")
	}
}

// Unchanged files are recognized by size and mtime; only local changes ask for a sync.
func TestStampsAndDirty(t *testing.T) {
	url, _ := testServer(t)
	a := newTestStore(t, url)
	p, _ := a.create("", kindText)
	p, _ = a.write(p, "S\nx")
	syncOK(t, a)
	if a.dirty {
		t.Fatal("dirty after sync")
	}
	fs := a.state.Files[p]
	if fs.Size == 0 || fs.MTime == 0 {
		t.Fatalf("no stamp: %+v", fs)
	}
	// a wrong hash in the state is not noticed while size and mtime match: the file isn't read
	fs.Hash = "x"
	a.state.Files[p] = fs
	if h := a.quickHash(p); h != "x" {
		t.Fatalf("file was read: %s", h)
	}
	a.write(p, "S\nchanged")
	if !a.dirty {
		t.Fatal("not dirty after a write")
	}
	if h := a.quickHash(p); h != hashOf([]byte("S\nchanged")) {
		t.Fatal("change not seen")
	}
}

func TestNormalizeURLShareLink(t *testing.T) {
	for _, in := range []string{
		"https://cloud.example.com/s/HS7K4dKXoX5YydF",
		"cloud.example.com/index.php/s/HS7K4dKXoX5YydF/",
	} {
		u, share, err := normalizeURL(in, "")
		if err != nil || !share || u.String() != "https://cloud.example.com/public.php/dav/files/HS7K4dKXoX5YydF/" {
			t.Errorf("%s → %v %v %v", in, u, share, err)
		}
	}
	u, share, _ := normalizeURL("https://cloud.example.com", "bob")
	if share || u.Path != "/remote.php/dav/files/bob/Notes/" {
		t.Errorf("server address → %v %v", u, share)
	}
}

// Renaming only the case must not leave the old name on the (case-sensitive) server.
func TestSyncCaseOnlyRename(t *testing.T) {
	srv := httptest.NewServer(&webdav.Handler{FileSystem: webdav.NewMemFS(), LockSystem: webdav.NewMemLS()}) // case-sensitive like Nextcloud
	t.Cleanup(srv.Close)
	s := newTestStore(t, srv.URL+"/Notes/")
	p, _ := s.write(mustCreate(t, s), "foo\nbody")
	syncOK(t, s)
	syncOK(t, s)
	if _, err := s.write(p, "Foo\nbody"); err != nil {
		t.Fatal(err)
	}
	syncOK(t, s)
	l, err := s.dav.list(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	if len(l.files) != 1 || l.files["Foo.md"].etag == "" {
		t.Fatalf("server has %v", l.files)
	}
}

// The server gives an uploaded file a new ETag without changing it (Nextcloud shares): editing on
// must not turn into conflicts.
func TestRetaggedUploadIsNoConflict(t *testing.T) {
	url, srvDir := testServer(t)
	s := newTestStore(t, url)
	p, _ := s.write(mustCreate(t, s), "Notes\none")
	syncOK(t, s)
	syncOK(t, s)
	for i, txt := range []string{"Notes\none two", "Notes\none two three", "Notes\nfour"} {
		// the server re-tags the file (golang webdav: the ETag is mtime + size)
		f := filepath.Join(srvDir, "Notes", p)
		later := time.Now().Add(time.Duration(i+1) * time.Hour)
		if err := os.Chtimes(f, later, later); err != nil {
			t.Fatal(err)
		}
		if _, err := s.write(p, txt); err != nil {
			t.Fatal(err)
		}
		syncOK(t, s)
	}
	if len(s.tree()) != 1 || len(s.conflicts) != 0 {
		t.Fatalf("conflicts: %v, tree %d", s.conflicts, len(s.tree()))
	}
	b, _ := os.ReadFile(filepath.Join(srvDir, "Notes", p))
	if string(b) != "Notes\nfour" {
		t.Fatalf("server has %q", b)
	}
}

// Real conflicts one after the other: still only one copy per note.
func TestOneConflictCopyPerNote(t *testing.T) {
	d := t.TempDir()
	s := &store{base: d, dir: filepath.Join(d, "acc")}
	os.MkdirAll(s.dir, 0o700)
	p, _ := s.write(mustCreate(t, s), "Notes\nmine")
	for _, other := range []string{"Notes\nserver 1", "Notes\nserver 2", "Notes\nserver 3"} {
		if err := s.keepConflict(p, []byte(other)); err != nil {
			t.Fatal(err)
		}
	}
	if n := len(s.tree()); n != 2 {
		t.Fatalf("%d notes, want note + one copy", n)
	}
	b, _ := os.ReadFile(s.abs(s.conflicts[p]))
	if string(b) != "Notes\nserver 3" {
		t.Fatalf("copy has %q", b)
	}
}

// The kind chosen at creation stays, whatever is typed.
func TestKindStays(t *testing.T) {
	d := t.TempDir()
	s := &store{base: d, dir: filepath.Join(d, "acc")}
	os.MkdirAll(s.dir, 0o700)
	p, _ := s.create("", kindText)
	p, _ = s.write(p, "Shopping\n- [ ] milk\n- [ ] bread")
	if k := s.kind(p, "Shopping\n- [ ] milk\n- [ ] bread"); k != kindText {
		t.Fatalf("kind %d after typing a to-do list, want text", k)
	}
	p, _ = s.write(p, "# Heading\n**bold**")
	if k := s.kind(p, "# Heading\n**bold**"); k != kindText {
		t.Fatalf("kind %d after renaming, want text", k)
	}
	q, _ := s.create("", kindMarkdown)
	if k := s.kind(q, "New Note\n\n"); k != kindMarkdown {
		t.Fatalf("markdown note: kind %d", k)
	}
	// a note without a stored kind (from the server): derived once
	os.WriteFile(s.abs("todo.md"), []byte("todo\n- [ ] a"), 0o600)
	if k := s.kind("todo.md", "todo\n- [ ] a"); k != kindTodo {
		t.Fatalf("derived kind %d", k)
	}
	// a to-do list rewritten as plain text elsewhere: shown as text, nothing hidden
	if k := s.kind("todo.md", "todo\nsome prose"); k != kindText {
		t.Fatalf("list turned prose: kind %d, want text", k)
	}
	// an empty new list stays a list
	r, _ := s.create("", kindTodo)
	if k := s.kind(r, "New Note\n"); k != kindTodo {
		t.Fatalf("empty list: kind %d", k)
	}
}

// The server briefly answers with an older version (new ETag, old content): no download over the
// local text, no conflict – the current version goes up again.
func TestOutdatedServerAnswer(t *testing.T) {
	url, srvDir := testServer(t)
	s := newTestStore(t, url)
	p, _ := s.write(mustCreate(t, s), "Notes\nA")
	syncOK(t, s)
	f := filepath.Join(srvDir, "Notes", p)
	for i, txt := range []string{"Notes\nAB", "Notes\nABC"} {
		old, _ := os.ReadFile(f)
		if _, err := s.write(p, txt); err != nil {
			t.Fatal(err)
		}
		syncOK(t, s)
		// the server falls back to the previous content (and a new ETag)
		os.WriteFile(f, old, 0o600)
		later := time.Now().Add(time.Duration(i+1) * time.Hour)
		os.Chtimes(f, later, later)
		syncOK(t, s) // local unchanged: must not download the old one
		if got, _ := s.read(p); got != txt {
			t.Fatalf("local reverted to %q", got)
		}
		if b, _ := os.ReadFile(f); string(b) != txt {
			t.Fatalf("server not updated: %q", b)
		}
	}
	// typed meanwhile, server answers old again: no conflict either
	old, _ := os.ReadFile(f)
	s.write(p, "Notes\nABCD")
	syncOK(t, s)
	os.WriteFile(f, old, 0o600)
	later := time.Now().Add(5 * time.Hour)
	os.Chtimes(f, later, later)
	s.write(p, "Notes\nABCDE")
	syncOK(t, s)
	if len(s.conflicts) != 0 || len(s.tree()) != 1 {
		t.Fatalf("conflicts %v", s.conflicts)
	}
	// a real change elsewhere is still downloaded
	os.WriteFile(f, []byte("Notes\nfrom elsewhere"), 0o600)
	later = later.Add(time.Hour)
	os.Chtimes(f, later, later)
	syncOK(t, s)
	if got, _ := s.read(p); got != "Notes\nfrom elsewhere" {
		t.Fatalf("remote change not taken: %q", got)
	}
}

func TestRenderMarkdown(t *testing.T) {
	h := renderMarkdown("# Title\n\n- [x] done\n- [ ] open\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n<script>alert(1)</script>\n")
	for _, want := range []string{"<h1>Title</h1>", `type="checkbox"`, "<table>", "<td>1</td>"} {
		if !strings.Contains(h, want) {
			t.Errorf("missing %s", want)
		}
	}
	if strings.Contains(h, "<script>") {
		t.Error("raw HTML passed through")
	}
}
