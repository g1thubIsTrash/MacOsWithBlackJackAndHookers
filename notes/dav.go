package notes

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"strings"
	"time"
)

// Minimal WebDAV client for one folder of note files: list (PROPFIND Depth 1), GET, PUT, DELETE.
type dav struct {
	base       *url.URL // folder, ends with "/"
	user, pass string
	http       *http.Client
}

// Nextcloud share link: https://cloud/s/<token> (also /index.php/s/<token>).
var shareLink = regexp.MustCompile(`^(?:/index\.php)?/s/([A-Za-z0-9]+)/?$`)

// shareUser is the user name for a (password-protected) public share; the password is the share's.
const shareUser = "anonymous"

// normalizeURL accepts a full WebDAV folder URL, a Nextcloud share link (→ the share's WebDAV
// folder) or just a Nextcloud server address: then the "Notes" folder of the user is used
// (the folder of the Nextcloud Notes app). share reports a share link.
func normalizeURL(raw, user string) (u *url.URL, share bool, err error) {
	raw = strings.TrimSpace(raw)
	if !strings.Contains(raw, "://") {
		raw = "https://" + raw
	}
	u, err = url.Parse(raw)
	if err != nil || u.Host == "" {
		return nil, false, fmt.Errorf("invalid URL: %q", raw)
	}
	if u.Scheme != "https" && u.Scheme != "http" {
		return nil, false, fmt.Errorf("URL must start with https://")
	}
	if m := shareLink.FindStringSubmatch(u.Path); m != nil {
		u.Path = "/public.php/dav/files/" + m[1] + "/" // Nextcloud ≥ 29
		u.RawPath = ""
		u.RawQuery, u.Fragment = "", ""
		share = true
	} else if strings.Trim(u.Path, "/") == "" {
		u.Path = "/remote.php/dav/files/" + url.PathEscape(user) + "/Notes/"
		u.RawPath = ""
	}
	if !strings.HasSuffix(u.Path, "/") {
		u.Path += "/"
		if u.RawPath != "" {
			u.RawPath += "/"
		}
	}
	return u, share, nil
}

func newDav(rawURL, user, pass string) (*dav, error) {
	u, share, err := normalizeURL(rawURL, user)
	if err != nil {
		return nil, err
	}
	if share {
		user = shareUser
	}
	return &dav{base: u, user: user, pass: pass, http: &http.Client{
		Timeout: 60 * time.Second,
		// Follow only redirects to the same server: the password goes along.
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 5 || req.URL.Host != u.Host {
				return fmt.Errorf("redirect to %s refused", req.URL.Host)
			}
			return nil
		},
	}}, nil
}

type httpError struct {
	status int
	method string
}

func (e *httpError) Error() string {
	switch e.status {
	case 401:
		return "notes: wrong user name or password"
	case 403:
		return "notes: access denied"
	}
	return fmt.Sprintf("notes: %s failed (HTTP %d)", e.method, e.status)
}

func (d *dav) fileURL(name string) string {
	return d.base.ResolveReference(&url.URL{Path: "./" + name}).String() // escapes once
}

func (d *dav) do(ctx context.Context, method, target string, hdr map[string]string, body []byte) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, method, target, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	if d.pass != "" || d.user != shareUser { // a share without password needs no login
		req.SetBasicAuth(d.user, d.pass)
	}
	req.Header.Set("User-Agent", "MacOsWithBlackjackAndHookers")
	for k, v := range hdr {
		req.Header.Set(k, v)
	}
	return d.http.Do(req)
}

type remoteFile struct{ etag string }

type multistatus struct {
	Responses []struct {
		Href string `xml:"DAV: href"`
		Prop struct {
			ETag string `xml:"DAV: getetag"`
			Type struct {
				Collection *struct{} `xml:"DAV: collection"`
			} `xml:"DAV: resourcetype"`
		} `xml:"DAV: propstat>prop"`
	} `xml:"DAV: response"`
}

// listing of a folder tree: relative paths ("a/b.md") → etag, the folders ("a", "a/c"), and
// other files (not notes, or hidden) – only counted, never synced.
type listing struct {
	files   map[string]remoteFile
	folders map[string]bool
	others  map[string]bool
}

func (d *dav) folderURL(rel string) string {
	if rel == "" {
		return d.base.String()
	}
	return d.fileURL(rel + "/")
}

// errNoRoot: the folder to list doesn't exist on the server.
var errNoRoot = errors.New("notes: sync folder missing on the server")

// list walks the folder tree from folder start ("" = the sync folder) with Depth 1 requests
// (Nextcloud refuses Depth infinity).
func (d *dav) list(ctx context.Context, start string) (*listing, error) {
	l := &listing{files: map[string]remoteFile{}, folders: map[string]bool{}, others: map[string]bool{}}
	queue := []string{start}
	for len(queue) > 0 {
		rel := queue[0]
		queue = queue[1:]
		sub, err := d.listOne(ctx, rel, rel == start, l)
		if err != nil {
			return nil, err
		}
		queue = append(queue, sub...)
	}
	return l, nil
}

const propfindBody = `<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/><d:resourcetype/></d:prop></d:propfind>`

func (d *dav) listOne(ctx context.Context, rel string, root bool, l *listing) ([]string, error) {
	resp, err := d.do(ctx, "PROPFIND", d.folderURL(rel), map[string]string{"Depth": "1", "Content-Type": "application/xml"}, []byte(propfindBody))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound && root {
		return nil, errNoRoot
	}
	if resp.StatusCode != http.StatusMultiStatus {
		return nil, &httpError{resp.StatusCode, "listing"}
	}
	var ms multistatus
	if err := xml.NewDecoder(io.LimitReader(resp.Body, 20<<20)).Decode(&ms); err != nil {
		return nil, fmt.Errorf("notes: unreadable server answer: %w", err)
	}
	basePath := strings.TrimSuffix(d.base.Path, "/")
	var sub []string
	for _, r := range ms.Responses {
		p := r.Href
		if u, err := url.Parse(r.Href); err == nil {
			p = u.Path // unescaped
		}
		p = strings.TrimSuffix(p, "/")
		if !strings.HasPrefix(p, basePath+"/") {
			continue // the sync folder itself
		}
		child := strings.TrimPrefix(p, basePath+"/")
		switch {
		case child == rel || child == "":
		case !validRel(child): // hidden file or folder: not synced (and not descended into)
			l.others[child] = true
		case r.Prop.Type.Collection != nil:
			if !l.folders[child] {
				l.folders[child] = true
				sub = append(sub, child)
			}
		case isNoteFile(path.Base(child)):
			l.files[child] = remoteFile{etag: r.Prop.ETag}
		default:
			l.others[child] = true
		}
	}
	return sub, nil
}

// etag of one file (Depth 0), "" if unknown.
func (d *dav) etag(ctx context.Context, name string) string {
	resp, err := d.do(ctx, "PROPFIND", d.fileURL(name), map[string]string{"Depth": "0", "Content-Type": "application/xml"}, []byte(propfindBody))
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	var ms multistatus
	if resp.StatusCode != http.StatusMultiStatus || xml.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&ms) != nil || len(ms.Responses) == 0 {
		return ""
	}
	return ms.Responses[0].Prop.ETag
}

// mkcol creates a folder; an existing one is fine.
func (d *dav) mkcol(ctx context.Context, rel string) error {
	r, err := d.do(ctx, "MKCOL", d.folderURL(rel), nil, nil)
	if err != nil {
		return err
	}
	r.Body.Close()
	if r.StatusCode == http.StatusCreated || r.StatusCode == http.StatusMethodNotAllowed {
		return nil
	}
	return &httpError{r.StatusCode, "creating a folder"}
}

// removeFolder deletes a folder on the server – but only if a fresh listing finds nothing but
// (empty) subfolders in it: files the notes don't know (attachments, other apps' files) stay.
// Reports whether the folder is gone.
func (d *dav) removeFolder(ctx context.Context, rel string) (bool, error) {
	l, err := d.list(ctx, rel)
	if errors.Is(err, errNoRoot) {
		return true, nil
	}
	if err != nil {
		return false, err
	}
	if len(l.files) > 0 || len(l.others) > 0 {
		return false, nil
	}
	resp, err := d.do(ctx, "DELETE", d.folderURL(rel), nil, nil)
	if err != nil {
		return false, err
	}
	resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound || resp.StatusCode/100 == 2 {
		return true, nil
	}
	return false, &httpError{resp.StatusCode, "deleting a folder"}
}

func (d *dav) get(ctx context.Context, name string) ([]byte, string, error) {
	resp, err := d.do(ctx, "GET", d.fileURL(name), nil, nil)
	if err != nil {
		return nil, "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, "", &httpError{resp.StatusCode, "download"}
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 10<<20))
	return b, resp.Header.Get("ETag"), err
}

// errPrecondition: the file changed on the server since it was listed (sync retries next time).
var errPrecondition = errors.New("changed on the server meanwhile")

// put uploads; etag "" = must be new (If-None-Match), else must still be that version.
// Returns the new etag if the server sends one.
func (d *dav) put(ctx context.Context, name string, data []byte, etag string) (string, error) {
	h := map[string]string{"Content-Type": "text/markdown; charset=utf-8"}
	if etag == "" {
		h["If-None-Match"] = "*"
	} else {
		h["If-Match"] = etag
	}
	resp, err := d.do(ctx, "PUT", d.fileURL(name), h, data)
	if err != nil {
		return "", err
	}
	resp.Body.Close()
	if resp.StatusCode == http.StatusPreconditionFailed {
		return "", errPrecondition
	}
	if resp.StatusCode/100 != 2 {
		return "", &httpError{resp.StatusCode, "upload"}
	}
	return resp.Header.Get("ETag"), nil
}

func (d *dav) remove(ctx context.Context, name, etag string) error {
	resp, err := d.do(ctx, "DELETE", d.fileURL(name), map[string]string{"If-Match": etag}, nil)
	if err != nil {
		return err
	}
	resp.Body.Close()
	switch {
	case resp.StatusCode == http.StatusPreconditionFailed:
		return errPrecondition
	case resp.StatusCode == http.StatusNotFound, resp.StatusCode/100 == 2:
		return nil
	}
	return &httpError{resp.StatusCode, "delete"}
}
