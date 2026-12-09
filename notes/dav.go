package notes

import (
	"bytes"
	"context"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"strings"
	"time"
)

// Minimal WebDAV client for one folder of note files: list (PROPFIND Depth 1), GET, PUT, DELETE.
type dav struct {
	base       *url.URL // folder, ends with "/"
	user, pass string
	http       *http.Client
}

// normalizeURL accepts a full WebDAV folder URL or just a Nextcloud server address: then the
// "Notes" folder of the user is used (the folder of the Nextcloud Notes app).
func normalizeURL(raw, user string) (*url.URL, error) {
	raw = strings.TrimSpace(raw)
	if !strings.Contains(raw, "://") {
		raw = "https://" + raw
	}
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return nil, fmt.Errorf("invalid URL: %q", raw)
	}
	if u.Scheme != "https" && u.Scheme != "http" {
		return nil, fmt.Errorf("URL must start with https://")
	}
	if strings.Trim(u.Path, "/") == "" {
		u.Path = "/remote.php/dav/files/" + url.PathEscape(user) + "/Notes/"
		u.RawPath = ""
	}
	if !strings.HasSuffix(u.Path, "/") {
		u.Path += "/"
		if u.RawPath != "" {
			u.RawPath += "/"
		}
	}
	return u, nil
}

func newDav(rawURL, user, pass string) (*dav, error) {
	u, err := normalizeURL(rawURL, user)
	if err != nil {
		return nil, err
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
	req.SetBasicAuth(d.user, d.pass)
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

// list returns the note files of the folder (name → etag); creates the folder if missing.
func (d *dav) list(ctx context.Context) (map[string]remoteFile, error) {
	body := []byte(`<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/><d:resourcetype/></d:prop></d:propfind>`)
	resp, err := d.do(ctx, "PROPFIND", d.base.String(), map[string]string{"Depth": "1", "Content-Type": "application/xml"}, body)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		r, err := d.do(ctx, "MKCOL", d.base.String(), nil, nil)
		if err != nil {
			return nil, err
		}
		r.Body.Close()
		if r.StatusCode != http.StatusCreated {
			return nil, &httpError{r.StatusCode, "creating the folder"}
		}
		return map[string]remoteFile{}, nil
	}
	if resp.StatusCode != http.StatusMultiStatus {
		return nil, &httpError{resp.StatusCode, "listing"}
	}
	var ms multistatus
	if err := xml.NewDecoder(io.LimitReader(resp.Body, 20<<20)).Decode(&ms); err != nil {
		return nil, fmt.Errorf("notes: unreadable server answer: %w", err)
	}
	out := map[string]remoteFile{}
	for _, r := range ms.Responses {
		if r.Prop.Type.Collection != nil {
			continue
		}
		p := r.Href
		if u, err := url.Parse(r.Href); err == nil {
			p = u.Path // already unescaped
		}
		name := path.Base(p)
		if isNoteFile(name) {
			out[name] = remoteFile{etag: r.Prop.ETag}
		}
	}
	return out, nil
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

var errPrecondition = fmt.Errorf("changed on the server meanwhile")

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
