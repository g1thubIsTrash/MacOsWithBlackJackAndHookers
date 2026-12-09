// Interface between the calendar store (Go) and the UI (clock.m, timer.m). Plain C.
#pragma once

// One occurrence of an event in a queried range. Times: Unix seconds.
// All-day events: start = local midnight of the first day, end = local midnight after the last day.
typedef struct {
    long long start, end;
    int allDay, recurring, writable; // writable = calendar of the main account that may be changed
    unsigned color;      // 0xRRGGBB of the calendar
    char *title, *location;
    char *calHref, *href; // calendar and event object on the server (for editing)
} cal_event;

// A calendar of the account.
typedef struct {
    char *name, *href;
    unsigned color;
    int writable;
} cal_info;

void clock_start(void);                  // clock.m: date item + menus (main thread, after macapp.Init)
void cal_did_change(const char *error);  // clock.m: called by Go after a sync or save (any thread)
void cal_free_events(cal_event *e, int n);
void cal_free_infos(cal_info *c, int n);
