package notes

import (
	"context"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/net/webdav"
)

func TestSync(t *testing.T) {
	srvDir := t.TempDir()
	h := &webdav.Handler{FileSystem: webdav.Dir(srvDir), LockSystem: webdav.NewMemLS()}
	srv := httptest.NewServer(h)
	defer srv.Close()

	newLocal := func() *store {
		d := t.TempDir()
		s := &store{dir: filepath.Join(d, "notes"), statePth: filepath.Join(d, "state.json")}
		os.MkdirAll(s.dir, 0o700)
		dv, err := newDav(srv.URL+"/Notes/", "u", "p")
		if err != nil {
			t.Fatal(err)
		}
		s.dav = dv
		s.loadState()
		return s
	}
	a, b := newLocal(), newLocal()
	ctx := context.Background()
	sync := func(s *store) {
		if err := s.sync(ctx, s.dav); err != nil {
			t.Fatal(err)
		}
	}
	name, _ := a.create()
	name, _ = a.write(name, "Einkauf\nMilch")
	if name != "Einkauf.md" {
		t.Fatalf("name %q", name)
	}
	sync(a) // creates the folder (MKCOL) – nothing uploaded yet? then upload
	sync(a)
	sync(b)
	if txt, _ := b.read("Einkauf.md"); txt != "Einkauf\nMilch" {
		t.Fatalf("b got %q", txt)
	}
	// edit on b → a
	b.write("Einkauf.md", "Einkauf\nMilch\nBrot")
	sync(b)
	sync(a)
	if txt, _ := a.read("Einkauf.md"); txt != "Einkauf\nMilch\nBrot" {
		t.Fatalf("a got %q", txt)
	}
	// conflict
	a.write("Einkauf.md", "Einkauf\nA")
	b.write("Einkauf.md", "Einkauf\nB")
	sync(a)
	sync(b)
	if txt, _ := b.read("Einkauf.md"); txt != "Einkauf\nB" {
		t.Fatalf("b local should win: %q", txt)
	}
	if len(b.list()) != 2 {
		t.Fatalf("expected conflict copy, got %v", b.list())
	}
	// delete on b → a
	sync(b)
	sync(a)
	if len(a.list()) != 2 {
		t.Fatalf("a should have both: %v", a.list())
	}
	b.remove("Einkauf.md")
	sync(b)
	sync(a)
	for _, n := range a.list() {
		if n.File == "Einkauf.md" {
			t.Fatal("delete not synced")
		}
	}
	// title rename
	n2, _ := a.write(a.list()[0].File, "# Neu: Titel/x\ntext")
	if n2 != "Neu- Titel-x.md" {
		t.Fatalf("rename %q", n2)
	}
}
