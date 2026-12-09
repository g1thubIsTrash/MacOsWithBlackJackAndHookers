package clock

// Subscribed calendars: read-only iCalendar files from a URL (webcal://, https://) – public
// holidays, shared calendars, sports schedules … New events always go to the main account.
//
// A subscription is fetched at most every subRefresh; with ETag/Last-Modified the server
// answers "304 Not Modified" without data when nothing changed. The cache keeps the file
// exactly as it came (parsed once on load).

import (
	"context"
	"encoding/json"
	"fmt"
	"hash/fnv"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/emersion/go-ical"
)

const (
	subRefresh = 6 * time.Hour
	subMaxSize = 20 << 20 // 20 MB
)

type subscription struct {
	URL   string `json:"url"`
	Name  string `json:"name"`  // "" = name from the file (X-WR-CALNAME)
	Color string `json:"color"` // "#RRGGBB"
}

// subCache is the cache file of a subscription.
type subCache struct {
	URL     string    `json:"url"`
	ETag    string    `json:"etag"`
	LastMod string    `json:"lastModified"`
	Fetched time.Time `json:"fetched"`
	Raw     string    `json:"raw"`
	hasData bool      // in memory: Raw was loaded (Raw itself is not kept in memory)
}

var subHTTP = &http.Client{Timeout: 60 * time.Second}

func normalizeSubURL(u string) string {
	u = strings.TrimSpace(u)
	if strings.HasPrefix(strings.ToLower(u), "webcal://") {
		u = "https://" + u[len("webcal://"):]
	}
	return u
}

func subFile(dir, url string) string {
	h := fnv.New64a()
	h.Write([]byte(url))
	return filepath.Join(dir, fmt.Sprintf("%016x.json", h.Sum64()))
}

// subCalendar builds the calendar of a subscription from the file's text.
func subCalendar(sub subscription, raw string) *calendar {
	c := &calendar{Href: sub.URL, Name: sub.Name, Color: parseColor(sub.Color), Objects: map[string]*object{}}
	if raw == "" {
		return c
	}
	cal, err := ical.NewDecoder(strings.NewReader(raw)).Decode()
	if err != nil {
		return c
	}
	if c.Name == "" {
		if p := cal.Props.Get("X-WR-CALNAME"); p != nil {
			c.Name, _ = p.Text()
		}
	}
	if c.Name == "" {
		c.Name = sub.URL
	}
	// One object per UID: a series and its modified occurrences belong together.
	groups := map[string][]*ical.Component{}
	for _, comp := range cal.Children {
		if comp.Name != ical.CompEvent {
			continue
		}
		uid := ""
		if p := comp.Props.Get(ical.PropUID); p != nil {
			uid = p.Value
		}
		if uid == "" {
			uid = fmt.Sprintf("#%d", len(groups))
		}
		groups[uid] = append(groups[uid], comp)
	}
	for uid, comps := range groups {
		o := &object{}
		if o.parseComponents(comps) {
			c.Objects[uid] = o
		}
	}
	return c
}

func (s *store) loadSubs() {
	if s.subDir != "" {
		os.MkdirAll(s.subDir, 0o700)
	}
	keep := map[string]bool{}
	for _, sub := range s.subList {
		var sc subCache
		if s.subDir != "" {
			f := subFile(s.subDir, sub.URL)
			keep[filepath.Base(f)] = true
			if data, err := os.ReadFile(f); err == nil {
				json.Unmarshal(data, &sc)
			}
		}
		s.subs = append(s.subs, subCalendar(sub, sc.Raw))
		sc.hasData, sc.Raw = sc.Raw != "", ""
		s.subMeta = append(s.subMeta, sc)
	}
	// Remove the caches of subscriptions that were deleted.
	files, _ := filepath.Glob(filepath.Join(s.subDir, "*.json"))
	for _, f := range files {
		if !keep[filepath.Base(f)] {
			os.Remove(f)
		}
	}
}

// syncSubs fetches the subscriptions that are due.
func (s *store) syncSubs(ctx context.Context) []error {
	var errs []error
	changed := false
	for i, sub := range s.subList {
		f := subFile(s.subDir, sub.URL)
		sc := &s.subMeta[i]
		if time.Since(sc.Fetched) < subRefresh && sc.hasData {
			continue
		}
		raw, err := fetchSub(ctx, sub.URL, sc)
		if err != nil {
			name := sub.Name
			if name == "" {
				name = sub.URL
			}
			errs = append(errs, fmt.Errorf("%s: %w", name, err))
			continue
		}
		sc.URL, sc.Fetched = sub.URL, time.Now()
		if raw == "" { // not modified: the cache file still has the text
			var old subCache
			if data, err := os.ReadFile(f); err == nil {
				json.Unmarshal(data, &old)
			}
			raw = old.Raw
		} else {
			c := subCalendar(sub, raw)
			s.mu.Lock()
			if i < len(s.subs) {
				s.subs[i] = c
			}
			s.mu.Unlock()
			changed = true
		}
		sc.Raw, sc.hasData = raw, true
		if data, err := json.Marshal(sc); err == nil {
			tmp := f + ".tmp"
			if os.WriteFile(tmp, data, 0o600) == nil {
				os.Rename(tmp, f)
			}
		}
		sc.Raw = ""
	}
	if changed {
		notify(nil)
	}
	return errs
}

// fetchSub downloads the file; "" without error = unchanged since the last time.
func fetchSub(ctx context.Context, url string, sc *subCache) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return "", fmt.Errorf("invalid URL")
	}
	req.Header.Set("User-Agent", "MacOsWithBlackjackAndHookers")
	if sc.hasData {
		if sc.ETag != "" {
			req.Header.Set("If-None-Match", sc.ETag)
		}
		if sc.LastMod != "" {
			req.Header.Set("If-Modified-Since", sc.LastMod)
		}
	}
	resp, err := subHTTP.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotModified {
		return "", nil
	}
	if resp.StatusCode != http.StatusOK {
		return "", &httpError{resp.StatusCode, http.StatusText(resp.StatusCode)}
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, subMaxSize))
	if err != nil {
		return "", err
	}
	if !strings.Contains(string(data[:min(len(data), 512)]), "BEGIN:VCALENDAR") {
		return "", fmt.Errorf("not an iCalendar file")
	}
	sc.ETag, sc.LastMod = resp.Header.Get("ETag"), resp.Header.Get("Last-Modified")
	return string(data), nil
}
