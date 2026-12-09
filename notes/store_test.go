package notes

import (
	"context"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/net/webdav"
)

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
	if err := s.sync(context.Background(), s.dav); err != nil {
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
	name, _ := a.create("")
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
	n, _ := a.create(sub)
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
	b.create("Arbeit")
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
	p, err := s.create("")
	if err != nil {
		t.Fatal(err)
	}
	return p
}
