package clock

// Calendar store: all events of the account in memory, one cache file per calendar.
//
//   - The cache keeps the iCalendar text exactly as the server sent it (no conversion back and
//     forth); it is parsed once on load/sync into a small struct per event. Recurring events
//     keep their rule and are expanded only for the range that is asked for.
//   - A sync costs one PROPFIND when nothing changed (sync tokens of all calendars at once);
//     only changed calendars fetch their changes (sync-collection).
//   - Cache files are written atomically (temp file + rename), only for changed calendars.

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/emersion/go-ical"
	"github.com/teambition/rrule-go"
)

const (
	syncInterval = 30 * time.Minute // opening the menu and waking up sync anyway
	minSyncGap   = 30 * time.Second // syncs on request (menu opened) at most this often
)

type event struct {
	title, location string
	start           time.Time
	dur             time.Duration
	allDay          bool
	set             *rrule.Set // nil = single event
	// Series: starts expanded once for a window around today (rrule iterates from DTSTART
	// on every call – years of a daily series per query otherwise). Main thread only.
	occFrom, occTo time.Time
	occ            []time.Time
}

// occurrences returns the series' starts in [from, to].
func (e *event) occurrences(from, to time.Time) []time.Time {
	if e.occTo.IsZero() {
		now := time.Now()
		e.occFrom, e.occTo = now.AddDate(-1, 0, 0), now.AddDate(2, 0, 0)
		e.occ = e.set.Between(e.occFrom, e.occTo, true)
	}
	if from.Before(e.occFrom) || to.After(e.occTo) {
		return e.set.Between(from, to, true)
	}
	i := sort.Search(len(e.occ), func(k int) bool { return !e.occ[k].Before(from) })
	j := sort.Search(len(e.occ), func(k int) bool { return e.occ[k].After(to) })
	return e.occ[i:j]
}

type object struct {
	ETag string `json:"etag"`
	ICS  string `json:"ics"`
	ev   []event
	// The object holds a recurring series (incl. modified occurrences) – edited only on the server.
	recurring bool
}

type calendar struct {
	Href     string             `json:"href"`
	Name     string             `json:"name"`
	Color    uint32             `json:"color"`
	Writable bool               `json:"writable"`
	Token    string             `json:"token"`
	CTag     string             `json:"ctag"`
	Objects  map[string]*object `json:"objects"`
}

type store struct {
	mu      sync.RWMutex
	cals    []*calendar // calendars of the main account, sorted by name
	subs    []*calendar // subscribed calendars (read-only), in the order of the settings
	status  string      // last error, "" = ok
	lastRun time.Time

	client  *davClient // nil = no main account (subscriptions only)
	home    string
	dir     string // cache directory of the main account
	subDir  string // cache directory of the subscriptions
	account string // url + user: the cache belongs to this account
	subList []subscription
	subMeta []subCache // per subscription: fetch state (without the text)
	trigger chan bool
	cancel  context.CancelFunc
}

var current *store

// ---------- Lifecycle ----------

// startStore starts the main account (rawURL "" = none) and the subscriptions.
func startStore(rawURL, user, pass string, subs []subscription) {
	stopStore()
	s := &store{trigger: make(chan bool, 1), account: rawURL + "\n" + user, subList: subs}
	if dir, err := os.UserCacheDir(); err == nil {
		base := filepath.Join(dir, "local.topbar", "calendar")
		s.dir, s.subDir = filepath.Join(base, "caldav"), filepath.Join(base, "subscriptions")
		// Cache layout of version 0.0.1+: files directly in calendar/.
		os.Remove(filepath.Join(base, "account"))
		old, _ := filepath.Glob(filepath.Join(base, "*.json"))
		for _, f := range old {
			os.Remove(f)
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	s.cancel = cancel
	var err error
	if rawURL != "" {
		s.client, err = newDavClient(rawURL, user, pass)
	}
	current = s
	if err != nil {
		s.setStatus(err)
	}
	// Reading and parsing the caches (subscriptions up to 20 MB) happens off the main thread.
	go func() {
		if rawURL != "" {
			s.loadCache()
		}
		s.loadSubs()
		if ctx.Err() != nil {
			return
		}
		notify(nil)
		if s.client != nil || len(subs) > 0 {
			s.loop(ctx)
		}
	}()
}

func stopStore() {
	if current != nil {
		current.cancel()
		current = nil
	}
}

// requestSync asks for a sync; force = also if the last one was just now.
func (s *store) requestSync(force bool) {
	select {
	case s.trigger <- force:
	default:
	}
}

func (s *store) loop(ctx context.Context) {
	t := time.NewTicker(syncInterval)
	defer t.Stop()
	s.sync(ctx)
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			s.sync(ctx)
		case force := <-s.trigger:
			if force || time.Since(s.lastRun) >= minSyncGap {
				s.sync(ctx)
			}
		}
	}
}

func (s *store) setStatus(err error) {
	st := ""
	if err != nil {
		st = err.Error()
	}
	s.mu.Lock()
	same := s.status == st
	s.status = st
	s.mu.Unlock()
	if !same { // data changes notify by themselves
		notify(nil) // sync errors are shown in the menu (calStatus), not as an alert
	}
}

// ---------- Sync ----------

func (s *store) sync(ctx context.Context) {
	s.lastRun = time.Now()
	var errs []error
	if s.client != nil {
		if err := s.syncAccount(ctx); err != nil {
			errs = append(errs, err)
		}
	}
	errs = append(errs, s.syncSubs(ctx)...)
	if ctx.Err() != nil {
		return // stopped
	}
	s.setStatus(errors.Join(errs...))
}

func (s *store) syncAccount(ctx context.Context) error {
	if s.home == "" {
		home, err := s.client.findHome(ctx)
		if err != nil {
			return err
		}
		s.home = home
	}
	remote, err := s.client.listCalendars(ctx, s.home)
	if err != nil {
		return err
	}
	s.mu.RLock()
	old := map[string]*calendar{}
	for _, c := range s.cals {
		old[c.Href] = c
	}
	s.mu.RUnlock()

	var next []*calendar
	changed := map[string]bool{}
	for _, rc := range remote {
		c := old[rc.href]
		meta := c == nil || c.Name != rc.name || c.Color != rc.color || c.Writable != rc.writable
		upToDate := c != nil && c.Token != "" && c.Token == rc.token && (rc.ctag == "" || c.CTag == rc.ctag)
		if upToDate && !meta {
			next = append(next, c)
			continue
		}
		// Copy-on-write: readers keep working on the old calendar during the sync.
		nc := &calendar{Href: rc.href, Name: rc.name, Color: rc.color, Writable: rc.writable, Objects: map[string]*object{}}
		if c != nil {
			nc.Token, nc.CTag = c.Token, c.CTag
			for h, o := range c.Objects {
				nc.Objects[h] = o
			}
		}
		if !upToDate {
			if err := s.fetch(ctx, nc, rc); err != nil {
				return fmt.Errorf("%s: %w", rc.name, err)
			}
		}
		next = append(next, nc)
		changed[nc.Href] = true
	}
	sort.Slice(next, func(i, j int) bool { return strings.ToLower(next[i].Name) < strings.ToLower(next[j].Name) })

	s.mu.Lock()
	removed := len(s.cals) != len(next)
	s.cals = next
	s.mu.Unlock()
	if len(changed) == 0 && !removed {
		return nil
	}
	if ctx.Err() != nil { // stopped meanwhile: the cache folder may belong to a new account now
		return nil
	}
	for _, c := range next {
		if changed[c.Href] {
			s.saveCache(c)
		}
	}
	if removed {
		s.pruneCache(next)
	}
	notify(nil)
	return nil
}

// fetch applies the server's changes to c (incrementally, or everything if the token is unknown).
func (s *store) fetch(ctx context.Context, c *calendar, rc remoteCalendar) error {
	changes, token, err := s.client.syncCollection(ctx, c.Href, c.Token)
	if errors.Is(err, errSyncToken) && c.Token != "" {
		c.Token, c.Objects = "", map[string]*object{}
		changes, token, err = s.client.syncCollection(ctx, c.Href, "")
	}
	var he *httpError
	if errors.As(err, &he) && he.status != 401 {
		// Server without sync-collection: load everything.
		changes, err = s.client.fullQuery(ctx, c.Href)
		token = rc.token
		c.Objects = map[string]*object{}
	}
	if err != nil {
		return err
	}
	for _, ch := range changes {
		if ch.deleted {
			delete(c.Objects, ch.href)
			continue
		}
		o := &object{ETag: ch.etag, ICS: ch.data}
		if o.parse() {
			c.Objects[ch.href] = o
		} else {
			delete(c.Objects, ch.href) // tasks, journal entries, unreadable data
		}
	}
	c.Token, c.CTag = token, rc.ctag
	return nil
}

// ---------- Parsing ----------

var (
	zoneMu sync.Mutex
	zones  = map[string]*time.Location{} // time.LoadLocation reads a file each time
)

func zone(tzid string) *time.Location {
	zoneMu.Lock()
	defer zoneMu.Unlock()
	if l, ok := zones[tzid]; ok {
		return l
	}
	l, err := time.LoadLocation(strings.Trim(tzid, `"`))
	if err != nil {
		l = time.Local // e.g. Outlook names ("W. Europe Standard Time")
	}
	zones[tzid] = l
	return l
}

// parseTime reads a DATE or DATE-TIME property. Floating times and dates are local time.
func parseTime(p *ical.Prop) (t time.Time, allDay bool, err error) {
	v := p.Value
	if i := strings.IndexByte(v, ','); i >= 0 {
		v = v[:i]
	}
	switch {
	case len(v) == 8 || p.Params.Get(ical.ParamValue) == "DATE":
		t, err = time.ParseInLocation("20060102", v[:min(8, len(v))], time.Local)
		return t, true, err
	case strings.HasSuffix(v, "Z"):
		t, err = time.ParseInLocation("20060102T150405Z", v, time.UTC)
	default:
		loc := time.Local
		if tz := p.Params.Get(ical.PropTimezoneID); tz != "" {
			loc = zone(tz)
		}
		t, err = time.ParseInLocation("20060102T150405", v, loc)
	}
	return t, false, err
}

// parseTimes reads all values of a list property (EXDATE, RDATE: comma-separated, repeatable).
func parseTimes(props []ical.Prop) []time.Time {
	var out []time.Time
	for _, p := range props {
		for _, v := range strings.Split(p.Value, ",") {
			q := p
			q.Value = v
			if t, _, err := parseTime(&q); err == nil {
				out = append(out, t)
			}
		}
	}
	return out
}

// parse reads the events of the object. false = no events (or unreadable).
func (o *object) parse() bool {
	cal, err := ical.NewDecoder(strings.NewReader(o.ICS)).Decode()
	if err != nil {
		return false
	}
	return o.parseComponents(cal.Children)
}

// parseComponents reads the VEVENTs of one object (same UID: series + modified occurrences).
func (o *object) parseComponents(comps []*ical.Component) bool {
	o.ev = o.ev[:0]
	var masters []*ical.Component
	var overrides []time.Time // RECURRENCE-ID of modified occurrences
	for _, comp := range comps {
		if comp.Name != ical.CompEvent {
			continue
		}
		if p := comp.Props.Get(ical.PropRecurrenceID); p != nil {
			if t, _, err := parseTime(p); err == nil {
				overrides = append(overrides, t)
			}
			o.recurring = true
			if e, ok := parseEvent(comp); ok {
				o.ev = append(o.ev, e) // the modified occurrence as a single event
			}
			continue
		}
		masters = append(masters, comp)
	}
	for _, comp := range masters {
		e, ok := parseEvent(comp)
		if !ok {
			continue
		}
		if rr := comp.Props.Get(ical.PropRecurrenceRule); rr != nil {
			if opt, err := rrule.StrToROptionInLocation(rr.Value, e.start.Location()); err == nil {
				opt.Dtstart = e.start
				if r, err := rrule.NewRRule(*opt); err == nil {
					set := &rrule.Set{}
					set.RRule(r)
					for _, t := range parseTimes(comp.Props.Values(ical.PropExceptionDates)) {
						set.ExDate(t)
					}
					for _, t := range parseTimes(comp.Props.Values(ical.PropRecurrenceDates)) {
						set.RDate(t)
					}
					for _, t := range overrides {
						set.ExDate(t)
					}
					e.set = set
					o.recurring = true
				}
			}
		}
		o.ev = append(o.ev, e)
	}
	return len(o.ev) > 0
}

func parseEvent(comp *ical.Component) (event, bool) {
	ps := comp.Props.Get(ical.PropDateTimeStart)
	if ps == nil {
		return event{}, false
	}
	start, allDay, err := parseTime(ps)
	if err != nil {
		return event{}, false
	}
	e := event{start: start, allDay: allDay}
	if p := comp.Props.Get(ical.PropSummary); p != nil {
		e.title, _ = p.Text()
	}
	if p := comp.Props.Get(ical.PropLocation); p != nil {
		e.location, _ = p.Text()
	}
	if p := comp.Props.Get(ical.PropDateTimeEnd); p != nil {
		if end, _, err := parseTime(p); err == nil && end.After(start) {
			e.dur = end.Sub(start)
		}
	} else if p := comp.Props.Get(ical.PropDuration); p != nil {
		if d, err := p.Duration(); err == nil && d > 0 {
			e.dur = d
		}
	}
	if e.dur == 0 && allDay {
		e.dur = 24 * time.Hour
	}
	return e, true
}

// ---------- Queries ----------

type occurrence struct {
	ev         *event
	start, end time.Time
	cal        *calendar
	href       string
	recurring  bool
}

// query returns all occurrences that overlap [from, to), sorted (all-day first, then by time).
func (s *store) query(from, to time.Time) []occurrence {
	s.mu.RLock()
	defer s.mu.RUnlock()
	var out []occurrence
	for _, c := range s.all() {
		for href, o := range c.Objects {
			for i := range o.ev {
				e := &o.ev[i]
				add := func(st time.Time) {
					end := st.Add(e.dur)
					if e.allDay { // stays at local midnight across DST changes
						end = st.AddDate(0, 0, int((e.dur+time.Hour)/(24*time.Hour)))
					}
					if st.Before(to) && (end.After(from) || (e.dur == 0 && !st.Before(from))) {
						out = append(out, occurrence{e, st, end, c, href, o.recurring})
					}
				}
				if e.set == nil {
					add(e.start)
					continue
				}
				for _, st := range e.occurrences(from.Add(-e.dur), to) {
					add(st)
				}
			}
		}
	}
	sort.Slice(out, func(i, j int) bool {
		a, b := out[i], out[j]
		if a.ev.allDay != b.ev.allDay && a.start.Equal(b.start) {
			return a.ev.allDay
		}
		if !a.start.Equal(b.start) {
			return a.start.Before(b.start)
		}
		return a.ev.title < b.ev.title
	})
	return out
}

// all: main account first, then the subscriptions (lock held by the caller).
func (s *store) all() []*calendar {
	return append(s.cals[:len(s.cals):len(s.cals)], s.subs...)
}

func (s *store) calendars() []*calendar {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.all()
}

func (s *store) statusText() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return strings.ReplaceAll(s.status, "\n", " · ")
}

// ---------- Editing ----------

// save creates (href "") or changes an event and syncs afterwards. Recurring series are not
// edited here (an occurrence vs. the whole series needs more UI) – that's done on the server.
func (s *store) save(calHref, href, title, location string, start, end time.Time, allDay bool) error {
	if s.client == nil {
		return fmt.Errorf("no calendar account set up")
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	var cal *ical.Calendar
	etag := ""
	if href != "" {
		o := s.object(calHref, href)
		if o == nil {
			return fmt.Errorf("event not found")
		}
		if o.recurring {
			return fmt.Errorf("recurring events can only be changed in the server's calendar")
		}
		var err error
		if cal, err = ical.NewDecoder(strings.NewReader(o.ICS)).Decode(); err != nil {
			return err
		}
		etag = o.ETag
	} else {
		cal = ical.NewCalendar()
		cal.Props.SetText(ical.PropVersion, "2.0")
		cal.Props.SetText(ical.PropProductID, "-//Gallandriel//MacOsWithBlackjackAndHookers//EN")
		ev := ical.NewComponent(ical.CompEvent)
		ev.Props.SetText(ical.PropUID, newUID())
		cal.Children = append(cal.Children, ev)
		href = strings.TrimSuffix(calHref, "/") + "/" + ev.Props.Get(ical.PropUID).Value + ".ics"
	}
	var ev *ical.Component
	for _, c := range cal.Children {
		if c.Name == ical.CompEvent {
			ev = c
			break
		}
	}
	if ev == nil {
		return fmt.Errorf("no event in the object")
	}
	ev.Props.SetText(ical.PropSummary, title)
	if location != "" {
		ev.Props.SetText(ical.PropLocation, location)
	} else {
		ev.Props.Del(ical.PropLocation)
	}
	ev.Props.Del(ical.PropDuration)
	ps, pe := ical.NewProp(ical.PropDateTimeStart), ical.NewProp(ical.PropDateTimeEnd)
	if allDay {
		ps.SetDate(start)
		pe.SetDate(end)
	} else { // UTC: valid everywhere without VTIMEZONE; clients show local time
		ps.SetDateTime(start.UTC())
		pe.SetDateTime(end.UTC())
	}
	ev.Props.Set(ps)
	ev.Props.Set(pe)
	ev.Props.SetDateTime(ical.PropDateTimeStamp, time.Now().UTC())
	ev.Props.SetDateTime(ical.PropLastModified, time.Now().UTC())
	if p := ev.Props.Get(ical.PropSequence); p != nil {
		n, _ := p.Int()
		p.Value = fmt.Sprint(n + 1)
	}
	var b strings.Builder
	if err := ical.NewEncoder(&b).Encode(cal); err != nil {
		return err
	}
	err := s.client.put(ctx, href, etag, []byte(b.String()))
	s.requestSync(true)
	return err
}

func (s *store) remove(calHref, href string) error {
	o := s.object(calHref, href)
	if o == nil || s.client == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	err := s.client.remove(ctx, href, o.ETag)
	s.requestSync(true)
	return err
}

func (s *store) object(calHref, href string) *object {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, c := range s.cals {
		if c.Href == calHref {
			return c.Objects[href]
		}
	}
	return nil
}

func newUID() string {
	b := make([]byte, 16)
	rand.Read(b)
	return hex.EncodeToString(b) + "@topbar"
}

// ---------- Cache ----------

func cacheName(href string) string {
	h := fnv.New64a()
	h.Write([]byte(href))
	return fmt.Sprintf("%016x.json", h.Sum64())
}

func (s *store) loadCache() {
	if s.dir == "" {
		return
	}
	// Cache of another account (or none): start empty.
	if acc, err := os.ReadFile(filepath.Join(s.dir, "account")); err != nil || string(acc) != s.account {
		os.RemoveAll(s.dir)
		if os.MkdirAll(s.dir, 0o700) == nil {
			os.WriteFile(filepath.Join(s.dir, "account"), []byte(s.account), 0o600)
		}
		return
	}
	files, _ := filepath.Glob(filepath.Join(s.dir, "*.json"))
	var cals []*calendar
	for _, f := range files {
		data, err := os.ReadFile(f)
		if err != nil {
			continue
		}
		var c calendar
		if json.Unmarshal(data, &c) != nil || c.Href == "" {
			continue
		}
		for h, o := range c.Objects {
			if !o.parse() {
				delete(c.Objects, h)
			}
		}
		cals = append(cals, &c)
	}
	sort.Slice(cals, func(i, j int) bool { return strings.ToLower(cals[i].Name) < strings.ToLower(cals[j].Name) })
	s.mu.Lock()
	s.cals = cals
	s.mu.Unlock()
}

func (s *store) saveCache(c *calendar) {
	if s.dir == "" {
		return
	}
	data, err := json.Marshal(c)
	if err != nil {
		return
	}
	path := filepath.Join(s.dir, cacheName(c.Href))
	tmp := path + ".tmp"
	if os.WriteFile(tmp, data, 0o600) == nil {
		os.Rename(tmp, path)
	}
}

func (s *store) pruneCache(keep []*calendar) {
	want := map[string]bool{}
	for _, c := range keep {
		want[cacheName(c.Href)] = true
	}
	files, _ := filepath.Glob(filepath.Join(s.dir, "*.json"))
	for _, f := range files {
		if !want[filepath.Base(f)] {
			os.Remove(f)
		}
	}
}
