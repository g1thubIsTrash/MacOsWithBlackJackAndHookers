package notes

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

// The kind of a note (text, to-do list, list, Markdown) is chosen when it is created and then
// stays – typing a “#” or a checkbox must not switch the editor. It is kept on this Mac only
// (.kinds.json), the files stay plain Markdown. Notes without an entry (from the server, from
// before) get the kind derived from their content once.

const kindsFile = ".kinds.json"

func (s *store) loadKinds() {
	s.kinds = map[string]int{}
	if b, err := os.ReadFile(filepath.Join(s.dir, kindsFile)); err == nil {
		json.Unmarshal(b, &s.kinds)
	}
	for rel := range s.kinds { // forget notes that are gone
		if _, err := os.Stat(s.abs(rel)); err != nil {
			delete(s.kinds, rel)
		}
	}
}

func (s *store) saveKinds() {
	if s.dir == "" {
		return
	}
	if b, err := json.Marshal(s.kinds); err == nil {
		writeAtomic(filepath.Join(s.dir, kindsFile), b)
	}
}

// kindOf: the note's kind – stored, or derived from text and stored. Locked.
func (s *store) kindOf(rel, text string) int {
	k, _ := analyze(text)
	if stored, ok := s.kinds[rel]; ok {
		// A list editor shows only items: if the note now holds something else (changed
		// elsewhere, also plain text), it is shown as what it is, so nothing gets lost – without
		// changing the stored kind. An empty new list stays a list.
		_, body, _ := strings.Cut(text, "\n")
		if (stored == kindTodo || stored == kindList) && k != stored && strings.TrimSpace(body) != "" {
			return k
		}
		return stored
	}
	if rel != "" {
		s.setKind(rel, k)
	}
	return k
}

func (s *store) setKind(rel string, k int) { // locked
	if s.kinds == nil {
		s.kinds = map[string]int{}
	}
	s.kinds[rel] = k
	s.saveKinds()
}

// movedKinds carries the kinds along when a note or folder moves; to "" = deleted. Locked.
func (s *store) movedKinds(from, to string) {
	if from == to || len(s.kinds) == 0 {
		return
	}
	m := make(map[string]int, len(s.kinds))
	for k, v := range s.kinds {
		if to == "" && (k == from || strings.HasPrefix(k, from+"/")) {
			continue
		}
		m[movedPath(k, from, to)] = v
	}
	s.kinds = m
	s.saveKinds()
}

func (s *store) kind(rel, text string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.kindOf(rel, text)
}
