// Run with: CGO_ENABLED=1 go test ./clock -ldflags=-extldflags=-Wl,-undefined,dynamic_lookup
// (the package's Objective-C calls into other packages are only resolved in the app).
package clock

import (
	"testing"
	"time"
)

const testICS = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:test\r\n" +
	"BEGIN:VEVENT\r\nUID:a\r\nDTSTAMP:20261201T000000Z\r\nSUMMARY:Weekly\r\n" +
	"DTSTART;TZID=Europe/Berlin:20261201T100000\r\nDTEND;TZID=Europe/Berlin:20261201T110000\r\n" +
	"RRULE:FREQ=WEEKLY;COUNT=5\r\nEXDATE;TZID=Europe/Berlin:20261208T100000\r\nEND:VEVENT\r\n" +
	"BEGIN:VEVENT\r\nUID:a\r\nDTSTAMP:20261201T000000Z\r\nSUMMARY:Weekly moved\r\nRECURRENCE-ID;TZID=Europe/Berlin:20261215T100000\r\n" +
	"DTSTART;TZID=Europe/Berlin:20261215T140000\r\nDTEND;TZID=Europe/Berlin:20261215T150000\r\nEND:VEVENT\r\n" +
	"END:VCALENDAR\r\n"

const allDayICS = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:test\r\nBEGIN:VEVENT\r\nUID:b\r\nDTSTAMP:20261201T000000Z\r\n" +
	"SUMMARY:Holiday\r\nDTSTART;VALUE=DATE:20261224\r\nDTEND;VALUE=DATE:20261227\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"

func TestQuery(t *testing.T) {
	s := &store{}
	o1, o2 := &object{ICS: testICS}, &object{ICS: allDayICS}
	if !o1.parse() || !o2.parse() {
		t.Fatal("parse failed")
	}
	s.cals = []*calendar{{Href: "/c/", Name: "c", Objects: map[string]*object{"/c/a.ics": o1, "/c/b.ics": o2}}}
	from := time.Date(2026, 11, 1, 0, 0, 0, 0, time.Local)
	occ, _ := s.query(from, from.AddDate(0, 3, 0))
	for _, o := range occ {
		t.Logf("%s  %s – %s  allDay=%v rec=%v", o.ev.title, o.start.Format(time.RFC3339), o.end.Format(time.RFC3339), o.ev.allDay, o.recurring)
	}
	// 5 weekly − 1 EXDATE − 1 moved + 1 moved occurrence + 1 all-day = 5
	if len(occ) != 5 {
		t.Fatalf("want 5 occurrences, got %d", len(occ))
	}
	day := time.Date(2026, 12, 25, 0, 0, 0, 0, time.Local)
	if occ, _ := s.query(day, day.AddDate(0, 0, 1)); len(occ) != 1 || occ[0].ev.title != "Holiday" {
		t.Fatalf("all-day span: %v", occ)
	}
	day = time.Date(2026, 12, 27, 0, 0, 0, 0, time.Local)
	if occ, _ := s.query(day, day.AddDate(0, 0, 1)); len(occ) != 0 {
		t.Fatalf("all-day end is exclusive: %v", len(occ))
	}
}

func BenchmarkQueryMonth(b *testing.B) {
	s := &store{}
	objs := map[string]*object{}
	for i := range 3000 {
		o := &object{ICS: testICS}
		if i%10 != 0 {
			o = &object{ICS: allDayICS}
		}
		o.parse()
		objs[string(rune(i))] = o
	}
	s.cals = []*calendar{{Href: "/c/", Objects: objs}}
	from := time.Date(2026, 11, 30, 0, 0, 0, 0, time.Local)
	for b.Loop() {
		s.query(from, from.AddDate(0, 0, 42))
	}
}

func BenchmarkParse(b *testing.B) {
	for b.Loop() {
		o := &object{ICS: testICS}
		o.parse()
	}
}
