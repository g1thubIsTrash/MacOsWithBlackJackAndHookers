package notes

import (
	"fmt"
	"regexp"
	"strings"
	"unicode/utf8"
)

// The type of a note is chosen when it is created and kept on this Mac (kinds.go); the files stay
// plain Markdown (compatible with the Nextcloud Notes app). For notes without a stored type it
// follows from the content. The title line doesn't count.
const (
	kindText     = 0 // text, may contain lists and to-do lists
	kindTodo     = 1 // only "- [ ]" / "- [x]" lines
	kindList     = 2 // only "- " lines
	kindMarkdown = 3 // Markdown the text editor doesn't handle: shown raw
)

var (
	checkLine = regexp.MustCompile(`^([ \t]*)[-*] \[([ xX])\](?: |$)`)
	listLine  = regexp.MustCompile(`^([ \t]*)[-*•](?: |$)`)
	// Markdown that the text editor would only show as syntax.
	mdLine = regexp.MustCompile(`^ {0,3}(#{1,6}(\s|$)|` + "```" + `|~~~|>|\|.*\||\[[^\]]+\]:\s)` + // heading, code, quote, table, link reference
		`|^ {0,3}([-*_])( *[-*_]){2,} *$` + // horizontal rule
		`|^ {0,3}:?-+:? *\| *:?-+`) // table without outer pipes
	mdInline = regexp.MustCompile(`!?\[[^\]]*\]\([^)]*\)|<https?://[^>\s]+>|\*\*[^*\s][^*]*\*\*|__[^_\s][^_]*__|` + "`[^`]+`")
)

type item struct {
	level int
	done  bool
}

// levelOf: two spaces (or one tab) per level.
func levelOf(indent string) int {
	w := 0
	for _, r := range indent {
		if r == '\t' {
			w += 2
		} else {
			w++
		}
	}
	return min(w/2, 5)
}

// analyze returns the kind of a note and, for lists, its items (levels grow by at most one).
func analyze(text string) (int, []item) {
	lines := strings.Split(text, "\n")[1:]
	var items []item
	todos, bullets, other := 0, 0, false
	for _, l := range lines {
		if mdLine.MatchString(l) || mdInline.MatchString(l) {
			return kindMarkdown, nil
		}
		if strings.TrimSpace(l) == "" {
			continue
		}
		if m := checkLine.FindStringSubmatch(l); m != nil {
			todos++
			items = append(items, item{levelOf(m[1]), m[2] != " "})
		} else if m := listLine.FindStringSubmatch(l); m != nil {
			bullets++
			items = append(items, item{level: levelOf(m[1])})
		} else {
			other = true
		}
	}
	prev := -1
	for i := range items {
		items[i].level = max(0, min(items[i].level, prev+1))
		prev = items[i].level
	}
	switch {
	case other || len(items) == 0 || (todos > 0 && bullets > 0):
		return kindText, items
	case todos > 0:
		return kindTodo, items
	}
	return kindList, items
}

// complete: item i is done only when it and all its sub-items are checked.
func complete(items []item, i int) bool {
	if !items[i].done {
		return false
	}
	for j := i + 1; j < len(items) && items[j].level > items[i].level; j++ {
		if !items[j].done {
			return false
		}
	}
	return true
}

// preview: to-do lists "3/5 done", lists "4 items", otherwise the text after the title line.
func preview(b []byte) string {
	for !utf8.Valid(b) && len(b) > 0 {
		b = b[:len(b)-1]
	}
	text := string(b)
	switch kind, items := analyze(text); kind {
	case kindTodo:
		done := 0
		for i := range items {
			if complete(items, i) {
				done++
			}
		}
		return fmt.Sprintf("%d/%d done", done, len(items))
	case kindList:
		if len(items) == 1 {
			return "1 item"
		}
		return fmt.Sprintf("%d items", len(items))
	}
	if i := strings.IndexByte(text, '\n'); i >= 0 {
		text = text[i+1:]
	} else {
		text = ""
	}
	text = strings.Join(strings.Fields(text), " ")
	if utf8.RuneCountInString(text) > 120 {
		text = string([]rune(text)[:120])
	}
	return text
}
