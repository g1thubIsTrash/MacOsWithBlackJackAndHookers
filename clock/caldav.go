package clock

// Minimal CalDAV client – only what the calendar needs, directly on net/http and encoding/xml:
// discovery (principal → calendar home → calendars), incremental sync via sync-collection
// (RFC 6578, Nextcloud supports it), multiget for objects without data, PUT and DELETE with
// ETags so that changes made elsewhere in the meantime are never overwritten.

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

type davClient struct {
	base       *url.URL
	user, pass string
	http       *http.Client
}

func newDavClient(rawURL, user, pass string) (*davClient, error) {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || u.Host == "" {
		return nil, fmt.Errorf("invalid server URL")
	}
	if u.Scheme == "" {
		u.Scheme = "https"
	}
	c := &davClient{base: u, user: user, pass: pass}
	c.http = &http.Client{
		Timeout: 60 * time.Second,
		// Go turns PROPFIND into GET on 301/302 – follow redirects ourselves (see do).
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	return c, nil
}

// errPrecondition: the object was changed or deleted on the server in the meantime.
var errPrecondition = errors.New("the event was changed elsewhere in the meantime – reloaded, please try again")

// errSyncToken: the server no longer knows our sync token – a full sync is needed.
var errSyncToken = errors.New("sync token expired")

type httpError struct {
	status int
	text   string
}

func (e *httpError) Error() string {
	if e.status == http.StatusUnauthorized {
		return "login failed (user name or app password wrong)"
	}
	return fmt.Sprintf("server error %d %s", e.status, e.text)
}

func (c *davClient) resolve(href string) string {
	r, err := c.base.Parse(href)
	if err != nil {
		return href
	}
	return r.String()
}

// do sends a request and follows up to 5 redirects keeping method and body.
func (c *davClient) do(ctx context.Context, method, target string, headers map[string]string, body []byte) (*http.Response, error) {
	for range 5 {
		req, err := http.NewRequestWithContext(ctx, method, c.resolve(target), bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		req.SetBasicAuth(c.user, c.pass)
		req.Header.Set("User-Agent", "MacOsWithBlackjackAndHookers")
		if body != nil && headers["Content-Type"] == "" {
			req.Header.Set("Content-Type", "application/xml; charset=utf-8")
		}
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		resp, err := c.http.Do(req)
		if err != nil {
			return nil, err
		}
		if loc := resp.Header.Get("Location"); resp.StatusCode >= 300 && resp.StatusCode < 400 && loc != "" {
			resp.Body.Close()
			next, err := req.URL.Parse(loc)
			if err != nil {
				return nil, err
			}
			target = next.String()
			if next.Host != c.base.Host || next.Scheme != c.base.Scheme {
				return nil, fmt.Errorf("redirect to another server refused: %s", next.Host)
			}
			continue
		}
		return resp, nil
	}
	return nil, fmt.Errorf("too many redirects")
}

// ---------- XML ----------

type davHref struct {
	Href string `xml:"DAV: href"`
}

type davProp struct {
	ResourceType struct {
		Calendar *struct{} `xml:"urn:ietf:params:xml:ns:caldav calendar"`
	} `xml:"DAV: resourcetype"`
	DisplayName string  `xml:"DAV: displayname"`
	Color       string  `xml:"http://apple.com/ns/ical/ calendar-color"`
	Principal   davHref `xml:"DAV: current-user-principal"`
	Home        davHref `xml:"urn:ietf:params:xml:ns:caldav calendar-home-set"`
	Comps       struct {
		Comp []struct {
			Name string `xml:"name,attr"`
		} `xml:"urn:ietf:params:xml:ns:caldav comp"`
	} `xml:"urn:ietf:params:xml:ns:caldav supported-calendar-component-set"`
	SyncToken string `xml:"DAV: sync-token"`
	CTag      string `xml:"http://calendarserver.org/ns/ getctag"`
	Privs     struct {
		Priv []struct {
			Inner []xml.Name `xml:",any"`
		} `xml:"DAV: privilege"`
	} `xml:"DAV: current-user-privilege-set"`
	ETag string `xml:"DAV: getetag"`
	Data string `xml:"urn:ietf:params:xml:ns:caldav calendar-data"`
}

type davResponse struct {
	Href     string `xml:"DAV: href"`
	Status   string `xml:"DAV: status"`
	Propstat []struct {
		Prop   davProp `xml:"DAV: prop"`
		Status string  `xml:"DAV: status"`
	} `xml:"DAV: propstat"`
}

type multistatus struct {
	Responses []davResponse `xml:"DAV: response"`
	SyncToken string        `xml:"DAV: sync-token"`
}

// prop returns the properties of the successful propstat (status 200).
func (r *davResponse) prop() *davProp {
	for i := range r.Propstat {
		if strings.Contains(r.Propstat[i].Status, " 200") {
			return &r.Propstat[i].Prop
		}
	}
	return nil
}

func statusCode(s string) int {
	if f := strings.Fields(s); len(f) >= 2 {
		n, _ := strconv.Atoi(f[1])
		return n
	}
	return 0
}

func (c *davClient) xmlRequest(ctx context.Context, method, target, depth, body string) (*multistatus, error) {
	resp, err := c.do(ctx, method, target, map[string]string{"Depth": depth}, []byte(body))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusMultiStatus {
		data, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		if (resp.StatusCode == http.StatusForbidden || resp.StatusCode == http.StatusConflict) &&
			bytes.Contains(data, []byte("valid-sync-token")) {
			return nil, errSyncToken
		}
		return nil, &httpError{resp.StatusCode, http.StatusText(resp.StatusCode)}
	}
	var ms multistatus
	if err := xml.NewDecoder(resp.Body).Decode(&ms); err != nil {
		return nil, fmt.Errorf("invalid server response: %w", err)
	}
	return &ms, nil
}

func (c *davClient) propfind(ctx context.Context, target, depth, props string) (*multistatus, error) {
	return c.xmlRequest(ctx, "PROPFIND", target, depth,
		`<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" `+
			`xmlns:cs="http://calendarserver.org/ns/" xmlns:a="http://apple.com/ns/ical/"><d:prop>`+props+`</d:prop></d:propfind>`)
}

// ---------- Discovery ----------

// findHome finds the calendar home of the user. Tries the given URL, then the well-known
// address and the Nextcloud path – the user may enter just "https://cloud.example.com".
func (c *davClient) findHome(ctx context.Context) (string, error) {
	candidates := []string{c.base.String()}
	if p := strings.TrimSuffix(c.base.Path, "/"); !strings.Contains(p, "/remote.php/dav") {
		candidates = append(candidates, "/.well-known/caldav", strings.TrimSuffix(c.base.Path, "/")+"/remote.php/dav/")
	}
	var lastErr error
	for _, cand := range candidates {
		ms, err := c.propfind(ctx, cand, "0", "<d:current-user-principal/>")
		if err != nil {
			lastErr = err
			var he *httpError
			if errors.As(err, &he) && he.status == http.StatusUnauthorized {
				return "", err // wrong password: trying other paths doesn't help
			}
			continue
		}
		for _, r := range ms.Responses {
			if p := r.prop(); p != nil && p.Principal.Href != "" {
				hs, err := c.propfind(ctx, p.Principal.Href, "0", "<c:calendar-home-set/>")
				if err != nil {
					return "", err
				}
				for _, hr := range hs.Responses {
					if hp := hr.prop(); hp != nil && hp.Home.Href != "" {
						return hp.Home.Href, nil
					}
				}
			}
		}
		lastErr = fmt.Errorf("no CalDAV account found at this address")
	}
	return "", lastErr
}

type remoteCalendar struct {
	href, name, token, ctag string
	color                   uint32
	writable                bool
}

// listCalendars returns the event calendars in the home with their sync state – one request,
// which is all a sync costs when nothing has changed.
func (c *davClient) listCalendars(ctx context.Context, home string) ([]remoteCalendar, error) {
	ms, err := c.propfind(ctx, home, "1", "<d:resourcetype/><d:displayname/><a:calendar-color/>"+
		"<c:supported-calendar-component-set/><d:sync-token/><cs:getctag/><d:current-user-privilege-set/>")
	if err != nil {
		return nil, err
	}
	var cals []remoteCalendar
	for _, r := range ms.Responses {
		p := r.prop()
		if p == nil || p.ResourceType.Calendar == nil {
			continue
		}
		events := len(p.Comps.Comp) == 0 // no list = all components
		for _, comp := range p.Comps.Comp {
			events = events || strings.EqualFold(comp.Name, "VEVENT")
		}
		if !events {
			continue // task lists etc.
		}
		writable := len(p.Privs.Priv) == 0
		for _, pr := range p.Privs.Priv {
			for _, n := range pr.Inner {
				writable = writable || n.Local == "write" || n.Local == "write-content" || n.Local == "all"
			}
		}
		name := p.DisplayName
		if name == "" {
			name = strings.Trim(r.Href[strings.LastIndex(strings.TrimSuffix(r.Href, "/"), "/")+1:], "/")
		}
		cals = append(cals, remoteCalendar{
			href: r.Href, name: name, token: p.SyncToken, ctag: p.CTag,
			color: parseColor(p.Color), writable: writable,
		})
	}
	return cals, nil
}

// parseColor reads "#RRGGBB" or "#RRGGBBAA"; default blue.
func parseColor(s string) uint32 {
	s = strings.TrimPrefix(strings.TrimSpace(s), "#")
	if len(s) >= 6 {
		if v, err := strconv.ParseUint(s[:6], 16, 32); err == nil {
			return uint32(v)
		}
	}
	return 0x1E88E5
}

// ---------- Sync ----------

type change struct {
	href, etag, data string
	deleted          bool
}

// syncCollection returns the changes since token ("" = everything) and the new token.
func (c *davClient) syncCollection(ctx context.Context, href, token string) ([]change, string, error) {
	ms, err := c.xmlRequest(ctx, "REPORT", href, "1",
		`<?xml version="1.0" encoding="utf-8"?><d:sync-collection xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">`+
			`<d:sync-token>`+xmlEscape(token)+`</d:sync-token><d:sync-level>1</d:sync-level>`+
			`<d:prop><d:getetag/><c:calendar-data/></d:prop></d:sync-collection>`)
	if err != nil {
		return nil, "", err
	}
	var out []change
	var missing []string
	for _, r := range ms.Responses {
		if strings.TrimSuffix(r.Href, "/") == strings.TrimSuffix(href, "/") {
			continue // the collection itself
		}
		if statusCode(r.Status) == http.StatusNotFound {
			out = append(out, change{href: r.Href, deleted: true})
			continue
		}
		p := r.prop()
		if p == nil {
			continue
		}
		if p.Data == "" {
			missing = append(missing, r.Href) // server didn't send the data along
			continue
		}
		out = append(out, change{href: r.Href, etag: p.ETag, data: p.Data})
	}
	if len(missing) > 0 {
		got, err := c.multiget(ctx, href, missing)
		if err != nil {
			return nil, "", err
		}
		out = append(out, got...)
	}
	return out, ms.SyncToken, nil
}

// multiget fetches the data of several objects in one request (batches of 100).
func (c *davClient) multiget(ctx context.Context, cal string, hrefs []string) ([]change, error) {
	var out []change
	for len(hrefs) > 0 {
		n := min(len(hrefs), 100)
		var b strings.Builder
		b.WriteString(`<?xml version="1.0" encoding="utf-8"?><c:calendar-multiget xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">` +
			`<d:prop><d:getetag/><c:calendar-data/></d:prop>`)
		for _, h := range hrefs[:n] {
			b.WriteString("<d:href>" + xmlEscape(h) + "</d:href>")
		}
		b.WriteString("</c:calendar-multiget>")
		hrefs = hrefs[n:]
		ms, err := c.xmlRequest(ctx, "REPORT", cal, "1", b.String())
		if err != nil {
			return nil, err
		}
		for _, r := range ms.Responses {
			if p := r.prop(); p != nil && p.Data != "" {
				out = append(out, change{href: r.Href, etag: p.ETag, data: p.Data})
			}
		}
	}
	return out, nil
}

// fullQuery fetches all events – fallback for servers without sync-collection.
func (c *davClient) fullQuery(ctx context.Context, href string) ([]change, error) {
	ms, err := c.xmlRequest(ctx, "REPORT", href, "1",
		`<?xml version="1.0" encoding="utf-8"?><c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">`+
			`<d:prop><d:getetag/><c:calendar-data/></d:prop><c:filter><c:comp-filter name="VCALENDAR">`+
			`<c:comp-filter name="VEVENT"/></c:comp-filter></c:filter></c:calendar-query>`)
	if err != nil {
		return nil, err
	}
	var out []change
	for _, r := range ms.Responses {
		if p := r.prop(); p != nil && p.Data != "" {
			out = append(out, change{href: r.Href, etag: p.ETag, data: p.Data})
		}
	}
	return out, nil
}

// put creates (etag "") or replaces (etag of our version) an object.
func (c *davClient) put(ctx context.Context, href, etag string, data []byte) error {
	h := map[string]string{"Content-Type": "text/calendar; charset=utf-8"}
	if etag == "" {
		h["If-None-Match"] = "*"
	} else {
		h["If-Match"] = etag
	}
	resp, err := c.do(ctx, "PUT", href, h, data)
	if err != nil {
		return err
	}
	resp.Body.Close()
	switch {
	case resp.StatusCode == http.StatusPreconditionFailed:
		return errPrecondition
	case resp.StatusCode >= 300:
		return &httpError{resp.StatusCode, http.StatusText(resp.StatusCode)}
	}
	return nil
}

func (c *davClient) remove(ctx context.Context, href, etag string) error {
	resp, err := c.do(ctx, "DELETE", href, map[string]string{"If-Match": etag}, nil)
	if err != nil {
		return err
	}
	resp.Body.Close()
	switch {
	case resp.StatusCode == http.StatusPreconditionFailed:
		return errPrecondition
	case resp.StatusCode == http.StatusNotFound:
		return nil // already gone
	case resp.StatusCode >= 300:
		return &httpError{resp.StatusCode, http.StatusText(resp.StatusCode)}
	}
	return nil
}

func xmlEscape(s string) string {
	var b strings.Builder
	xml.EscapeText(&b, []byte(s))
	return b.String()
}
