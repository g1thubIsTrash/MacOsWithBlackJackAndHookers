package notes

import (
	"bytes"
	"strings"

	"github.com/yuin/goldmark"
	"github.com/yuin/goldmark/extension"
	"github.com/yuin/goldmark/renderer/html"
)

// Markdown preview: GitHub-flavoured Markdown as HTML. Raw HTML in the note is not passed through
// (goldmark's default), the page runs no scripts.
// A line break in the note is one in the preview, as in notes apps.
var md = goldmark.New(goldmark.WithExtensions(extension.GFM), goldmark.WithRendererOptions(html.WithHardWraps()))

const previewCSS = `<style>
:root { color-scheme: light dark; }
body { font: 13px -apple-system, sans-serif; margin: 10px 14px; line-height: 1.45; color: CanvasText; background: transparent; word-wrap: break-word; }
h1, h2, h3, h4, h5, h6 { margin: 0.9em 0 0.4em; line-height: 1.25; }
h1 { font-size: 1.6em; } h2 { font-size: 1.35em; } h3 { font-size: 1.15em; }
body > :first-child { margin-top: 0; }
p, ul, ol, pre, table, blockquote { margin: 0 0 0.7em; }
ul, ol { padding-left: 1.5em; }
li > ul, li > ol { margin: 0; }
ul.contains-task-list, li.task-list-item { list-style: none; }
ul:has(> li > input[type=checkbox]) { list-style: none; padding-left: 0.3em; }
code { font: 12px ui-monospace, Menlo, monospace; background: rgba(127,127,127,0.15); padding: 0.1em 0.3em; border-radius: 4px; }
pre { background: rgba(127,127,127,0.12); padding: 8px 10px; border-radius: 6px; overflow-x: auto; }
pre code { background: none; padding: 0; }
blockquote { border-left: 3px solid rgba(127,127,127,0.4); padding-left: 10px; color: GrayText; margin-left: 0; }
table { border-collapse: collapse; }
th, td { border: 1px solid rgba(127,127,127,0.35); padding: 4px 8px; }
hr { border: none; border-top: 1px solid rgba(127,127,127,0.35); }
a { color: LinkText; }
img { max-width: 100%; }
</style>`

func renderMarkdown(text string) string {
	var b bytes.Buffer
	b.WriteString(`<!DOCTYPE html><html><head><meta charset="utf-8">` + previewCSS + `</head><body>`)
	if err := md.Convert([]byte(text), &b); err != nil {
		b.WriteString("<pre>" + strings.ReplaceAll(text, "<", "&lt;") + "</pre>")
	}
	b.WriteString(`</body></html>`)
	return b.String()
}
