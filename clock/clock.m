// Date item in the menu bar + calendar (month view, events, editing) + CalDAV account.
//
// Menu bar: "Tue, Dec 9" – macOS itself shows only the time (Control Center → Clock Options:
// date "Never", weekday off). While a timer runs, its countdown follows the date.
// Left-click: month view, events of the selected day, below that timers and alarms (timer.m).
// Right-click: the app's settings.
//
// Cheap when idle: the title changes only at midnight (NSCalendarDayChangedNotification),
// events are asked from the Go store only while the menu is open.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#include <stdlib.h>
#include "clock.h"
#import "clockinternal.h"
#import "../macapp/modules.h"
#include "_cgo_export.h"

static NSString *const kURLKey = @"calendar.url";
static NSString *const kUserKey = @"calendar.user";
static NSString *const kKeychainService = @"local.topbar.caldav";
static const CGFloat kMonthW = 294, kHeaderH = 30, kWeekdayH = 18, kCellH = 30;

// ---------- Keychain ----------

static NSDictionary *keychainQuery(NSString *user) {
    return @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : kKeychainService,
        (__bridge id)kSecAttrAccount : user ?: @"",
    };
}

static NSString *keychainPassword(NSString *user) {
    NSMutableDictionary *q = [keychainQuery(user) mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef data = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &data) != errSecSuccess || !data) return nil;
    return [[NSString alloc] initWithData:CFBridgingRelease(data) encoding:NSUTF8StringEncoding];
}

static void keychainSetPassword(NSString *user, NSString *pass) {
    NSDictionary *q = keychainQuery(user);
    SecItemDelete((__bridge CFDictionaryRef)q);
    if (!pass.length) return;
    NSMutableDictionary *add = [q mutableCopy];
    add[(__bridge id)kSecValueData] = [pass dataUsingEncoding:NSUTF8StringEncoding];
    add[(__bridge id)kSecAttrLabel] = @"MacOsWithBlackjackAndHookers – CalDAV";
    SecItemAdd((__bridge CFDictionaryRef)add, NULL);
}

// ---------- Helpers ----------

static NSColor *rgb(unsigned c) {
    return [NSColor colorWithSRGBRed:((c >> 16) & 0xFF) / 255.0 green:((c >> 8) & 0xFF) / 255.0 blue:(c & 0xFF) / 255.0 alpha:1];
}

static NSString *str(const char *s) { return s ? @(s) : @""; }

static NSDateFormatter *formatter(NSString *format) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = format;
    return f;
}

// Language and format of the date (menu bar, month view) – Advanced Settings.
static NSString *const kDateLocaleKey = @"calendar.dateLocale"; // en_US, de_DE or system
static NSString *const kDateFormatKey = @"calendar.dateFormat"; // date template, e.g. EEEMMMd

static NSLocale *dateLocale(void) {
    NSString *ident = [NSUserDefaults.standardUserDefaults stringForKey:kDateLocaleKey] ?: @"en_US";
    return [ident isEqualToString:@"system"] ? NSLocale.currentLocale : [NSLocale localeWithLocaleIdentifier:ident];
}

static NSDateFormatter *templateFormatter(NSString *tmpl) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = dateLocale();
    [f setLocalizedDateFormatFromTemplate:tmpl];
    return f;
}

static NSString *barTemplate(void) { return [NSUserDefaults.standardUserDefaults stringForKey:kDateFormatKey] ?: @"EEEMMMd"; }

// Calendar colors chosen in Advanced Settings: calendar href → "#RRGGBB".
static NSString *const kCalColorsKey = @"calendar.colors";

static NSColor *hexColor(NSString *h) {
    unsigned v = 0;
    if (h.length == 7 && [[NSScanner scannerWithString:[h substringFromIndex:1]] scanHexInt:&v]) return rgb(v);
    return nil;
}

static NSString *colorHex(NSColor *c) {
    NSColor *s = [c colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    return [NSString stringWithFormat:@"#%02X%02X%02X", (int)lround(s.redComponent * 255), (int)lround(s.greenComponent * 255),
                                      (int)lround(s.blueComponent * 255)];
}

static NSCalendar *cal(void) { static NSCalendar *c; if (!c) c = NSCalendar.autoupdatingCurrentCalendar; return c; } // week start of the user's region

static NSDate *dayStart(NSDate *d) { return [cal() startOfDayForDate:d]; }

static NSDate *addDays(NSDate *d, NSInteger n) {
    return [cal() dateByAddingUnit:NSCalendarUnitDay value:n toDate:d options:0];
}

NSMenuItem *clock_view_item(NSView *view) {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    it.view = view;
    return it;
}

// One occurrence of an event (copied from the Go store's answer).
@interface CKOcc : NSObject
@property(strong) NSDate *start, *end;
@property BOOL allDay, recurring, writable;
@property(strong) NSColor *color;
@property(copy) NSString *title, *location, *calHref, *href;
@end
@implementation CKOcc
@end

static NSArray<CKOcc *> *query(NSDate *from, NSDate *to) {
    NSDictionary *overrides = [NSUserDefaults.standardUserDefaults dictionaryForKey:kCalColorsKey];
    int n = 0;
    cal_event *e = calQuery((long long)from.timeIntervalSince1970, (long long)to.timeIntervalSince1970, &n);
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:n];
    for (int i = 0; i < n; i++) {
        CKOcc *o = [CKOcc new];
        o.start = [NSDate dateWithTimeIntervalSince1970:e[i].start];
        o.end = [NSDate dateWithTimeIntervalSince1970:e[i].end];
        o.allDay = e[i].allDay;
        o.recurring = e[i].recurring;
        o.writable = e[i].writable;
        o.color = rgb(e[i].color);
        o.calHref = str(e[i].calHref);
        if (overrides.count) o.color = hexColor(overrides[o.calHref]) ?: o.color;
        o.title = str(e[i].title).length ? str(e[i].title) : @"(No title)";
        o.location = str(e[i].location);
        o.href = str(e[i].href);
        [out addObject:o];
    }
    cal_free_events(e, n);
    return out;
}

void cal_free_events(cal_event *e, int n) {
    for (int i = 0; i < n; i++) {
        free(e[i].title);
        free(e[i].location);
        free(e[i].calHref);
        free(e[i].href);
    }
    free(e);
}

void cal_free_infos(cal_info *c, int n) {
    for (int i = 0; i < n; i++) {
        free(c[i].name);
        free(c[i].href);
    }
    free(c);
}

static BOOL hasAccount(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d stringForKey:kURLKey].length && [d stringForKey:kUserKey].length;
}

static NSString *const kSubsKey = @"calendar.subscriptions"; // [{url, name, color}]

static NSArray<NSDictionary *> *subscriptions(void) {
    NSArray *a = [NSUserDefaults.standardUserDefaults arrayForKey:kSubsKey];
    return [a isKindOfClass:NSArray.class] ? a : @[];
}

// (Re)starts the Go store with the main account (if any) and the subscriptions.
static void startCalendar(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *pass = hasAccount() ? keychainPassword([d stringForKey:kUserKey]) : nil;
    NSString *url = pass.length ? [d stringForKey:kURLKey] : @"", *user = pass.length ? [d stringForKey:kUserKey] : @"";
    NSData *json = [NSJSONSerialization dataWithJSONObject:subscriptions() options:0 error:nil] ?: [NSData data];
    NSString *subs = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] ?: @"[]";
    if (!url.length && !subscriptions().count) {
        calStop();
        return;
    }
    calStart((char *)url.UTF8String, (char *)user.UTF8String, (char *)(pass ?: @"").UTF8String, (char *)subs.UTF8String);
}

// ---------- Month view ----------

@class CKController;

// Marker of an event in a day cell. Vertical position = time of day (06:00 top, 22:00 bottom,
// all-day in the middle). Single-day: timed = dot, all-day = square. Multi-day: a bar through
// the cells; its ends are round where the event starts/ends at a clock time, square at day bounds.
typedef NS_ENUM(NSInteger, CKMarkKind) { CKMarkDot, CKMarkSquare, CKMarkBarStart, CKMarkBarMid, CKMarkBarEnd };

@interface CKMark : NSObject
@property CKMarkKind kind;
@property CGFloat y;       // 0…1 within the time range
@property BOOL roundStart, roundEnd;
@property(strong) NSColor *color;
@property NSTimeInterval sort;
@end
@implementation CKMark
@end

static NSString *const kDoubleMonthKey = @"calendar.doubleMonth"; // as when the menu was last closed
static NSString *const kShownMonthKey = @"calendar.shownMonth";   // first shown month (Unix time)

@interface CKMonthView : NSView
@property(strong) NSDate *month;    // first day of the (left) shown month
@property(strong) NSDate *selected; // selected day (start)
@property(nonatomic) BOOL twoMonths;
@property(copy) void (^onSelect)(NSDate *day);
@property(copy) void (^onMonth)(NSInteger delta); // 0 = today
@property(copy) void (^onResize)(void);
@property(copy) void (^onNewEvent)(NSDate *day); // double-click on a day
- (void)reload;
@end

@implementation CKMonthView {
    NSDate *_gridStart[2];
    NSDictionary<NSNumber *, NSArray<CKMark *> *> *_marks[2]; // grid cell → markers
    NSButton *_prev, *_next, *_today, *_expand, *_collapseL, *_collapseR;
    NSArray<CAShapeLayer *> *_rings; // pulse around “today” while the current month isn't shown
}

- (instancetype)init {
    NSRect r = NSMakeRect(0, 0, kMonthW, kHeaderH + kWeekdayH + 6 * kCellH + 6);
    if ((self = [super initWithFrame:r])) {
        _prev = [self button:@"chevron.left" action:@selector(prevMonth)];
        _today = [self button:@"circle.fill" action:@selector(thisMonth)];
        _next = [self button:@"chevron.right" action:@selector(nextMonth)];
        _today.toolTip = @"Today";
        _expand = [self button:@"rectangle.split.2x1" action:@selector(expand)];
        _expand.toolTip = @"Show two months";
        _collapseL = [self button:@"rectangle" action:@selector(collapseLeft)];
        _collapseR = [self button:@"rectangle" action:@selector(collapseRight)];
        _collapseL.toolTip = _collapseR.toolTip = @"Show one month";
        for (NSButton *b in @[ _prev, _today, _next, _expand, _collapseL, _collapseR ]) [self addSubview:b];
        self.wantsLayer = YES;
        self.twoMonths = [NSUserDefaults.standardUserDefaults boolForKey:kDoubleMonthKey];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)viewDidMoveToWindow { [self updatePulse]; }

- (void)setTwoMonths:(BOOL)two {
    _twoMonths = two;
    [self setFrameSize:NSMakeSize(kMonthW * (two ? 2 : 1), NSHeight(self.frame))];
    CGFloat right = NSWidth(self.frame), x = right - 14 - 3 * 22;
    for (NSButton *b in @[ _prev, _today, _next ]) {
        b.frame = NSMakeRect(x, 4, 22, 22);
        x += 22;
    }
    _expand.hidden = two;
    _collapseL.hidden = _collapseR.hidden = !two;
    _expand.frame = _collapseL.frame = NSMakeRect(8, 5, 20, 20);
    _collapseR.frame = NSMakeRect(kMonthW + 8, 5, 20, 20);
    self.needsDisplay = YES;
    for (CALayer *l in _rings) l.position = CGPointMake(NSMidX(_today.frame), NSMidY(_today.frame));
}

- (NSButton *)button:(NSString *)symbol action:(SEL)action {
    NSImage *img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    if ([symbol isEqualToString:@"circle.fill"])
        img = [img imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:6 weight:NSFontWeightRegular]];
    NSButton *b = [NSButton buttonWithImage:img target:self action:action];
    b.bordered = NO;
    b.contentTintColor = NSColor.secondaryLabelColor;
    return b;
}

- (void)prevMonth { self.onMonth(-1); }
- (void)nextMonth { self.onMonth(1); }
- (void)thisMonth { self.onMonth(0); }

- (void)toggle:(BOOL)two {
    self.twoMonths = two;
    [NSUserDefaults.standardUserDefaults setBool:two forKey:kDoubleMonthKey];
    [self reload];
    if (self.onResize) self.onResize();
}
// Expand: this month moves left, the next one takes its place.
- (void)expand { [self toggle:YES]; }
// Collapse keeps the month whose button was clicked.
- (void)collapseLeft { [self toggle:NO]; }
- (void)collapseRight {
    _month = [cal() dateByAddingUnit:NSCalendarUnitMonth value:1 toDate:_month options:0];
    [self toggle:NO];
}

- (NSDate *)monthOf:(NSInteger)p {
    return p ? [cal() dateByAddingUnit:NSCalendarUnitMonth value:p toDate:_month options:0] : _month;
}

// Position within the shown time range: 06:00 = 0, 22:00 = 1.
static CGFloat timeY(NSDate *d) {
    NSDateComponents *c = [cal() components:NSCalendarUnitHour | NSCalendarUnitMinute fromDate:d];
    return MAX(0, MIN(1, (c.hour + c.minute / 60.0 - 6) / 16.0));
}

static BOOL atMidnight(NSDate *d) { return [dayStart(d) isEqualToDate:d]; }

// Loads the markers of the shown weeks (one query to the store).
- (void)reload {
    NSCalendar *c = cal();
    NSInteger panels = _twoMonths ? 2 : 1;
    for (NSInteger p = 0; p < panels; p++) {
        NSDate *m = [self monthOf:p];
        NSInteger weekday = [c component:NSCalendarUnitWeekday fromDate:m];
        _gridStart[p] = addDays(m, -((weekday - c.firstWeekday + 7) % 7));
    }
    NSArray<CKOcc *> *occs = query(_gridStart[0], addDays(_gridStart[panels - 1], 42));
    for (NSInteger p = 0; p < panels; p++) {
        NSMutableDictionary<NSNumber *, NSMutableArray *> *marks = [NSMutableDictionary dictionary];
        for (CKOcc *o in occs) {
            NSDate *last = [o.end compare:o.start] == NSOrderedDescending ? [o.end dateByAddingTimeInterval:-1] : o.start;
            NSInteger first = [c components:NSCalendarUnitDay fromDate:_gridStart[p] toDate:dayStart(o.start) options:0].day;
            NSInteger end = [c components:NSCalendarUnitDay fromDate:_gridStart[p] toDate:dayStart(last) options:0].day;
            BOOL allDay = o.allDay || (atMidnight(o.start) && atMidnight(o.end) && end > first);
            CGFloat y = allDay ? 0.5 : timeY(o.start);
            for (NSInteger i = MAX(0, first); i <= MIN(41, end); i++) {
                CKMark *k = [CKMark new];
                k.color = o.color;
                k.y = y;
                k.sort = allDay ? -1 : o.start.timeIntervalSince1970;
                if (first == end) k.kind = allDay ? CKMarkSquare : CKMarkDot;
                else k.kind = i == first ? CKMarkBarStart : i == end ? CKMarkBarEnd : CKMarkBarMid;
                k.roundStart = !allDay && !atMidnight(o.start);
                k.roundEnd = !allDay && !atMidnight(o.end);
                NSMutableArray *a = marks[@(i)] ?: (marks[@(i)] = [NSMutableArray array]);
                [a addObject:k];
            }
        }
        for (NSMutableArray *a in marks.allValues)
            [a sortUsingComparator:^NSComparisonResult(CKMark *x, CKMark *y) { return x.sort < y.sort ? NSOrderedAscending : x.sort > y.sort ? NSOrderedDescending : NSOrderedSame; }];
        _marks[p] = marks;
    }
    self.needsDisplay = YES;
    [self updatePulse];
}

// Two small rings grow out of the “today” button and fade before reaching the arrows –
// a hint that the current month isn't on screen.
- (void)updatePulse {
    NSDate *now = [cal() dateFromComponents:[cal() components:NSCalendarUnitYear | NSCalendarUnitMonth fromDate:NSDate.date]];
    BOOL shown = [now isEqualToDate:_month] || (_twoMonths && [now isEqualToDate:[self monthOf:1]]);
    // Always start fresh: animations added before the view was in the (menu) window are lost.
    for (CALayer *l in _rings) [l removeFromSuperlayer];
    _rings = nil;
    if (shown || !self.window) return;
    {
        NSMutableArray *rings = [NSMutableArray array];
        for (int i = 0; i < 2; i++) {
            CAShapeLayer *ring = [CAShapeLayer layer];
            const CGFloat R = 9; // the arrows start ~16 pt from the center
            ring.bounds = CGRectMake(0, 0, 2 * R, 2 * R);
            CGPathRef path = CGPathCreateWithEllipseInRect(CGRectInset(ring.bounds, 0.75, 0.75), NULL);
            ring.path = path; // the layer keeps its own copy
            CGPathRelease(path);
            ring.fillColor = NULL;
            ring.strokeColor = NSColor.controlAccentColor.CGColor;
            ring.lineWidth = 1.6;
            ring.opacity = 0;
            CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
            scale.fromValue = @0.3;
            scale.toValue = @1.0;
            CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
            fade.fromValue = @1.0;
            fade.toValue = @0.0;
            CAAnimationGroup *g = [CAAnimationGroup animation];
            g.animations = @[ scale, fade ];
            g.duration = 0.7;
            g.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            CAAnimationGroup *cycle = [CAAnimationGroup animation]; // pulse, then a short pause
            cycle.animations = @[ g ];
            cycle.duration = 1.6;
            cycle.repeatCount = HUGE_VALF;
            cycle.beginTime = CACurrentMediaTime() + i * 0.25;
            [ring addAnimation:cycle forKey:@"pulse"];
            [self.layer addSublayer:ring];
            [rings addObject:ring];
        }
        _rings = rings;
    }
    for (CALayer *l in _rings) l.position = CGPointMake(NSMidX(_today.frame), NSMidY(_today.frame));
}

- (NSRect)cellRect:(NSInteger)i panel:(NSInteger)p {
    CGFloat w = (kMonthW - 28) / 7;
    return NSMakeRect(p * kMonthW + 14 + (i % 7) * w, kHeaderH + kWeekdayH + (i / 7) * kCellH, w, kCellH);
}

// Number slightly left of the cell center, markers in the column to its right.
static const CGFloat kNumShift = 5, kMarkTop = 4, kMarkSize = 4;

// bars = NO: dots and squares; bars = YES: multi-day bars – on the start day from the number's
// left edge. Both are drawn behind the number.
- (void)drawMarks:(NSArray<CKMark *> *)marks cell:(NSRect)r dim:(BOOL)dim bars:(BOOL)bars numLeft:(CGFloat)numLeft {
    CGFloat x0 = NSMidX(r) - kNumShift + 12, x1 = NSMaxX(r) - 1; // right of the today circle
    NSUInteger n = marks.count;
    // Few: side by side; many: closer together until they overlap.
    CGFloat step = n <= 1 ? 0 : MIN(kMarkSize + 1, (x1 - x0 - kMarkSize) / (CGFloat)(n - 1));
    CGFloat range = kCellH - 2 * kMarkTop - kMarkSize;
    for (NSUInteger j = 0; j < n; j++) {
        CKMark *k = marks[j];
        BOOL isBar = k.kind >= CKMarkBarStart;
        if (isBar != bars) continue;
        [(dim ? [k.color colorWithAlphaComponent:0.4] : k.color) setFill];
        CGFloat x = x0 + j * step, y = NSMinY(r) + kMarkTop + k.y * range;
        NSRect m = NSMakeRect(x, y, kMarkSize, kMarkSize);
        switch (k.kind) {
        case CKMarkDot: [[NSBezierPath bezierPathWithOvalInRect:m] fill]; break;
        case CKMarkSquare: NSRectFill(NSInsetRect(m, 0.25, 0.25)); break;
        default: {
            CGFloat a = k.kind == CKMarkBarStart ? numLeft : NSMinX(r), b = k.kind == CKMarkBarEnd ? x + kMarkSize : NSMaxX(r);
            BOOL ra = k.kind == CKMarkBarStart && k.roundStart, rb = k.kind == CKMarkBarEnd && k.roundEnd;
            NSRect bar = NSMakeRect(a + (ra ? kMarkSize / 2 : 0), y, b - a - (ra ? kMarkSize / 2 : 0) - (rb ? kMarkSize / 2 : 0), kMarkSize);
            NSRectFillUsingOperation(bar, NSCompositingOperationSourceOver);
            if (ra) [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(a, y, kMarkSize, kMarkSize)] fill];
            if (rb) [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(b - kMarkSize, y, kMarkSize, kMarkSize)] fill];
        }
        }
    }
}

- (void)drawRect:(NSRect)dirty {
    NSCalendar *c = cal();
    // The view is rebuilt every time the menu opens, so caching per view is enough.
    static NSDateFormatter *title;
    static NSArray *symbols;
    static NSString *loc;
    NSString *now = dateLocale().localeIdentifier;
    if (![now isEqualToString:loc]) {
        loc = now;
        title = templateFormatter(@"MMMMyyyy");
        symbols = templateFormatter(@"E").veryShortStandaloneWeekdaySymbols;
    }
    NSDictionary *ta = @{NSFontAttributeName : [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
                         NSForegroundColorAttributeName : NSColor.labelColor};
    NSDictionary *wa = @{NSFontAttributeName : [NSFont systemFontOfSize:10 weight:NSFontWeightMedium],
                         NSForegroundColorAttributeName : NSColor.secondaryLabelColor};
    NSDate *today = dayStart(NSDate.date);
    NSFont *df = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    NSFont *dfb = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold];
    for (NSInteger p = 0; p < (_twoMonths ? 2 : 1); p++) {
        NSDate *m = [self monthOf:p];
        [[title stringFromDate:m] drawAtPoint:NSMakePoint(p * kMonthW + 32, 7) withAttributes:ta];
        for (NSInteger i = 0; i < 7; i++) {
            NSString *s = symbols[(c.firstWeekday - 1 + i) % 7];
            NSRect r = [self cellRect:i panel:p];
            CGFloat sw = [s sizeWithAttributes:wa].width;
            [s drawAtPoint:NSMakePoint(NSMidX(r) - kNumShift - sw / 2, kHeaderH + 2) withAttributes:wa];
        }
        NSInteger month = [c component:NSCalendarUnitMonth fromDate:m];
        for (NSInteger i = 0; i < 42; i++) {
            NSDate *day = addDays(_gridStart[p], i);
            NSRect r = [self cellRect:i panel:p];
            BOOL isToday = [day isEqualToDate:today], isSel = [day isEqualToDate:_selected];
            BOOL inMonth = [c component:NSCalendarUnitMonth fromDate:day] == month;
            NSArray<CKMark *> *marks = _marks[p][@(i)];
            CGFloat cx = NSMidX(r) - kNumShift;
            NSRect circle = NSMakeRect(cx - 11, NSMinY(r) + 4, 22, 22);
            NSColor *fg = isToday ? NSColor.whiteColor : inMonth ? NSColor.labelColor : NSColor.tertiaryLabelColor;
            NSString *s = [NSString stringWithFormat:@"%ld", (long)[c component:NSCalendarUnitDay fromDate:day]];
            NSDictionary *a = @{NSFontAttributeName : isToday || isSel ? dfb : df, NSForegroundColorAttributeName : fg};
            NSSize sz = [s sizeWithAttributes:a];
            // Marks behind the circle and the number; multi-day bars start at the number's left edge
            // (the first day is visibly “in” the bar).
            [self drawMarks:marks cell:r dim:!inMonth bars:YES numLeft:cx - sz.width / 2];
            [self drawMarks:marks cell:r dim:!inMonth bars:NO numLeft:0];
            if (isToday || isSel) {
                [(isToday ? NSColor.controlAccentColor : [NSColor.labelColor colorWithAlphaComponent:0.12]) setFill];
                [[NSBezierPath bezierPathWithOvalInRect:circle] fill];
            }
            [s drawAtPoint:NSMakePoint(cx - sz.width / 2, NSMidY(circle) - sz.height / 2) withAttributes:a];
        }
    }
    if (_twoMonths) { // thin divider between the months
        [[NSColor.separatorColor colorWithAlphaComponent:0.5] setFill];
        NSRectFill(NSMakeRect(kMonthW, kHeaderH, 1, NSHeight(self.bounds) - kHeaderH - 6));
    }
}

- (void)mouseUp:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    for (NSInteger panel = 0; panel < (_twoMonths ? 2 : 1); panel++)
        for (NSInteger i = 0; i < 42; i++)
            if (NSPointInRect(p, [self cellRect:i panel:panel])) {
                NSDate *day = addDays(_gridStart[panel], i);
                if (e.clickCount == 2 && self.onNewEvent) self.onNewEvent(day);
                else self.onSelect(day);
                return;
            }
}
@end

// ---------- Event dialog ----------

@interface CKEventPanel : NSObject <NSWindowDelegate>
@property(strong) NSPanel *panel;
@property(strong) CKOcc *occ; // nil = new event
@end

static CKEventPanel *openEventPanel;
static CKEventPanel *openAccountPanel;

@implementation CKEventPanel {
    NSTextField *_title, *_location;
    NSPopUpButton *_calendar;
    NSButton *_allDay;
    NSDatePicker *_start, *_end;
    NSMutableArray<NSString *> *_calHrefs;
}

static NSTextField *label(NSString *s, NSRect r) {
    NSTextField *l = [NSTextField labelWithString:s];
    l.alignment = NSTextAlignmentRight;
    l.frame = r;
    return l;
}

- (void)showFor:(CKOcc *)occ day:(NSDate *)day {
    _occ = occ;
    BOOL readOnly = occ && (occ.recurring || !occ.writable);
    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 420, 250)
                                        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.title = occ ? (readOnly ? @"Event" : @"Edit Event") : @"New Event";
    _panel.delegate = self;
    _panel.releasedWhenClosed = NO;
    _panel.hidesOnDeactivate = NO; // the app is never active in the background
    NSView *v = _panel.contentView;
    CGFloat y = 205, lx = 16, lw = 80, fx = 104, fw = 300;

    [v addSubview:label(@"Title:", NSMakeRect(lx, y, lw, 22))];
    _title = [NSTextField textFieldWithString:occ.title ?: @""];
    _title.frame = NSMakeRect(fx, y, fw, 22);
    _title.placeholderString = @"New event";
    [v addSubview:_title];
    y -= 32;
    [v addSubview:label(@"Location:", NSMakeRect(lx, y, lw, 22))];
    _location = [NSTextField textFieldWithString:occ.location ?: @""];
    _location.frame = NSMakeRect(fx, y, fw, 22);
    [v addSubview:_location];
    y -= 32;

    [v addSubview:label(@"Calendar:", NSMakeRect(lx, y, lw, 22))];
    _calendar = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(fx - 3, y - 2, fw + 6, 26) pullsDown:NO];
    _calHrefs = [NSMutableArray array];
    int n = 0;
    cal_info *infos = calCalendars(&n);
    NSString *lastCal = [NSUserDefaults.standardUserDefaults stringForKey:@"calendar.last"];
    for (int i = 0; i < n; i++) {
        NSString *href = str(infos[i].href);
        BOOL mine = occ && [href isEqualToString:occ.calHref];
        if (!infos[i].writable && !mine) continue;
        [_calendar addItemWithTitle:str(infos[i].name)];
        NSColor *col = rgb(infos[i].color); // infos is freed before the image draws
        NSImage *dot = [NSImage imageWithSize:NSMakeSize(10, 10) flipped:NO drawingHandler:^BOOL(NSRect r) {
          [col setFill];
          [[NSBezierPath bezierPathWithOvalInRect:r] fill];
          return YES;
        }];
        _calendar.lastItem.image = dot;
        [_calHrefs addObject:href];
        if (mine || (!occ && [href isEqualToString:lastCal])) [_calendar selectItem:_calendar.lastItem];
    }
    cal_free_infos(infos, n);
    _calendar.enabled = !occ && _calHrefs.count > 0; // moving between calendars: not supported
    [v addSubview:_calendar];
    y -= 32;

    _allDay = [NSButton checkboxWithTitle:@"All-day" target:self action:@selector(allDayChanged)];
    _allDay.frame = NSMakeRect(fx, y, 100, 22);
    _allDay.state = occ.allDay ? NSControlStateValueOn : NSControlStateValueOff;
    [v addSubview:_allDay];
    y -= 30;

    NSDate *start = occ.start, *end = occ.end;
    if (!occ) { // next full hour on the selected day
        NSDate *now = NSDate.date;
        NSInteger h = [cal() component:NSCalendarUnitHour fromDate:now] + 1;
        start = [cal() dateBySettingHour:MIN(h, 23) minute:0 second:0 ofDate:day options:0];
        end = [start dateByAddingTimeInterval:3600];
    } else if (occ.allDay) {
        end = addDays(end, -1); // shown inclusive
    }
    [v addSubview:label(@"Starts:", NSMakeRect(lx, y, lw, 22))];
    _start = [self picker:start frame:NSMakeRect(fx, y, 200, 22)];
    [v addSubview:_start];
    y -= 30;
    [v addSubview:label(@"Ends:", NSMakeRect(lx, y, lw, 22))];
    _end = [self picker:end frame:NSMakeRect(fx, y, 200, 22)];
    [v addSubview:_end];
    [self allDayChanged];

    NSButton *save = [NSButton buttonWithTitle:@"Save" target:self action:@selector(save)];
    save.keyEquivalent = @"\r";
    save.frame = NSMakeRect(420 - 16 - 90, 12, 90, 30);
    NSButton *cancel = [NSButton buttonWithTitle:readOnly ? @"Close" : @"Cancel" target:self action:@selector(close)];
    cancel.keyEquivalent = @"\033";
    cancel.frame = NSMakeRect(420 - 16 - 90 - 94, 12, 90, 30);
    [v addSubview:cancel];
    if (!readOnly) [v addSubview:save];
    else cancel.frame = save.frame;
    if (occ && !readOnly) {
        NSButton *del = [NSButton buttonWithTitle:@"Delete" target:self action:@selector(remove)];
        del.frame = NSMakeRect(16, 12, 90, 30);
        [v addSubview:del];
    }
    if (readOnly) {
        for (NSControl *c in @[ _title, _location, _calendar, _allDay, _start, _end ]) c.enabled = NO;
        NSTextField *note = [NSTextField wrappingLabelWithString:occ.writable ? @"Recurring event – change it in your server's calendar."
                                                                                 : @"Subscribed calendar – read only."];
        note.font = [NSFont systemFontOfSize:11];
        note.textColor = NSColor.secondaryLabelColor;
        note.frame = NSMakeRect(16, 16, 280, 28);
        [v addSubview:note];
    }
    [_panel center];
    [NSApp activateIgnoringOtherApps:YES];
    [_panel makeKeyAndOrderFront:nil];
    [_panel makeFirstResponder:_title];
}

- (NSDatePicker *)picker:(NSDate *)date frame:(NSRect)r {
    NSDatePicker *p = [[NSDatePicker alloc] initWithFrame:r];
    p.datePickerStyle = NSDatePickerStyleTextFieldAndStepper;
    p.dateValue = date;
    p.locale = [NSLocale localeWithLocaleIdentifier:@"en_GB"]; // 24 h, day before month
    return p;
}

- (void)allDayChanged {
    BOOL all = _allDay.state == NSControlStateValueOn;
    NSDatePickerElementFlags f = NSDatePickerElementFlagYearMonthDay | (all ? 0 : NSDatePickerElementFlagHourMinute);
    _start.datePickerElements = _end.datePickerElements = f;
}

- (void)save {
    if (_calHrefs.count == 0) {
        [self close];
        return;
    }
    BOOL all = _allDay.state == NSControlStateValueOn;
    NSDate *start = _start.dateValue, *end = _end.dateValue;
    if (all) {
        start = dayStart(start);
        end = addDays(dayStart(end), 1); // exclusive
        if ([end compare:start] != NSOrderedDescending) end = addDays(start, 1);
    } else if ([end compare:start] != NSOrderedDescending) {
        end = [start dateByAddingTimeInterval:3600];
    }
    NSString *calHref = _occ ? _occ.calHref : _calHrefs[MAX(0, _calendar.indexOfSelectedItem)];
    NSString *title = _title.stringValue.length ? _title.stringValue : @"New event";
    if (!_occ) [NSUserDefaults.standardUserDefaults setObject:calHref forKey:@"calendar.last"];
    calSave((char *)calHref.UTF8String, (char *)(_occ.href ?: @"").UTF8String, (char *)title.UTF8String,
            (char *)_location.stringValue.UTF8String, (long long)start.timeIntervalSince1970,
            (long long)end.timeIntervalSince1970, all);
    [self close];
}

- (void)remove {
    NSAlert *a = [NSAlert new];
    a.messageText = [NSString stringWithFormat:@"Delete “%@”?", _occ.title];
    a.informativeText = @"The event is deleted on the server.";
    [a addButtonWithTitle:@"Delete"];
    [a addButtonWithTitle:@"Cancel"];
    a.buttons[0].hasDestructiveAction = YES;
    [a beginSheetModalForWindow:_panel completionHandler:^(NSModalResponse r) {
      if (r != NSAlertFirstButtonReturn) return;
      calDelete((char *)self.occ.calHref.UTF8String, (char *)self.occ.href.UTF8String);
      [self close];
    }];
}

- (void)close { [_panel close]; }

- (void)windowWillClose:(NSNotification *)n {
    if (openEventPanel == self) openEventPanel = nil;
    if (openAccountPanel == self) openAccountPanel = nil;
}
@end

// ---------- Account dialog ----------

@interface CKAccountPanel : CKEventPanel
@end

@implementation CKAccountPanel {
    NSTextField *_url, *_user;
    NSSecureTextField *_pass;
}

- (void)show {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    self.panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 460, 230)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"Calendar Account";
    self.panel.delegate = self;
    self.panel.releasedWhenClosed = NO;
    self.panel.hidesOnDeactivate = NO; // the app is never active in the background
    NSView *v = self.panel.contentView;
    CGFloat y = 185, fx = 124, fw = 320;
    NSTextField *hint = [NSTextField wrappingLabelWithString:
        @"CalDAV server, e.g. https://cloud.example.com for Nextcloud. Use an app password "
        @"(Nextcloud: Settings → Security → Create new app password). It is stored in the keychain."];
    hint.font = [NSFont systemFontOfSize:11];
    hint.textColor = NSColor.secondaryLabelColor;
    hint.frame = NSMakeRect(16, y - 8, 428, 42);
    [v addSubview:hint];
    y -= 40;
    [v addSubview:label(@"Server:", NSMakeRect(16, y, 100, 22))];
    _url = [NSTextField textFieldWithString:[d stringForKey:kURLKey] ?: @""];
    _url.placeholderString = @"https://cloud.example.com";
    _url.frame = NSMakeRect(fx, y, fw, 22);
    [v addSubview:_url];
    y -= 32;
    [v addSubview:label(@"User name:", NSMakeRect(16, y, 100, 22))];
    _user = [NSTextField textFieldWithString:[d stringForKey:kUserKey] ?: @""];
    _user.frame = NSMakeRect(fx, y, fw, 22);
    [v addSubview:_user];
    y -= 32;
    [v addSubview:label(@"App password:", NSMakeRect(16, y, 100, 22))];
    _pass = [NSSecureTextField new];
    _pass.stringValue = keychainPassword([d stringForKey:kUserKey]) ?: @"";
    _pass.frame = NSMakeRect(fx, y, fw, 22);
    [v addSubview:_pass];

    NSButton *save = [NSButton buttonWithTitle:@"Connect" target:self action:@selector(save)];
    save.keyEquivalent = @"\r";
    save.frame = NSMakeRect(460 - 16 - 100, 12, 100, 30);
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(close)];
    cancel.keyEquivalent = @"\033";
    cancel.frame = NSMakeRect(460 - 16 - 100 - 94, 12, 90, 30);
    [v addSubview:save];
    [v addSubview:cancel];
    if (hasAccount()) {
        NSButton *rm = [NSButton buttonWithTitle:@"Remove Account" target:self action:@selector(removeAccount)];
        rm.frame = NSMakeRect(16, 12, 130, 30);
        [v addSubview:rm];
    }
    [self.panel center];
    [NSApp activateIgnoringOtherApps:YES];
    [self.panel makeKeyAndOrderFront:nil];
    [self.panel makeFirstResponder:_url.stringValue.length ? _pass : _url];
}

- (void)save {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *url = [_url.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSString *user = [_user.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!url.length || !user.length || !_pass.stringValue.length) {
        NSBeep();
        return;
    }
    NSString *oldUser = [d stringForKey:kUserKey];
    if (oldUser.length && ![oldUser isEqualToString:user]) keychainSetPassword(oldUser, nil);
    [d setObject:url forKey:kURLKey];
    [d setObject:user forKey:kUserKey];
    keychainSetPassword(user, _pass.stringValue);
    startCalendar();
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
    [self close];
}

- (void)removeAccount {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    keychainSetPassword([d stringForKey:kUserKey], nil);
    [d removeObjectForKey:kURLKey];
    [d removeObjectForKey:kUserKey];
    calStop();
    NSString *cache = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"local.topbar/calendar/caldav"];
    [NSFileManager.defaultManager removeItemAtPath:cache error:nil];
    startCalendar(); // subscriptions stay
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
    cal_did_change(NULL);
    [self close];
}
@end

// ---------- Subscriptions dialog ----------

static NSString *const kHolidaysDE =
    @"https://calendar.google.com/calendar/ical/de.german%23holiday%40group.v.calendar.google.com/public/basic.ics";
static NSArray<NSString *> *palette(void) {
    return @[ @"#E53935", @"#43A047", @"#8E24AA", @"#FB8C00", @"#00ACC1", @"#6D4C41", @"#3949AB", @"#C0CA33" ];
}

@interface CKSubsPanel : CKEventPanel <NSTableViewDataSource, NSTableViewDelegate>
- (void)show;
@end

static CKSubsPanel *openSubsPanel;

@implementation CKSubsPanel {
    NSMutableArray<NSMutableDictionary *> *_rows;
    NSTableView *_table;
}

- (void)show {
    _rows = [NSMutableArray array];
    for (NSDictionary *d in subscriptions()) [_rows addObject:[d mutableCopy]];
    self.panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 600, 340)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    self.panel.title = @"Calendar Subscriptions";
    self.panel.delegate = self;
    self.panel.releasedWhenClosed = NO;
    self.panel.hidesOnDeactivate = NO;
    NSView *v = self.panel.contentView;
    NSTextField *hint = [NSTextField wrappingLabelWithString:
        @"Read-only calendars from a URL (webcal:// or https://….ics), e.g. public holidays or shared calendars. "
        @"They are refreshed every 6 hours. New events always go to the main account."];
    hint.font = [NSFont systemFontOfSize:11];
    hint.textColor = NSColor.secondaryLabelColor;
    hint.frame = NSMakeRect(16, 290, 568, 36);
    [v addSubview:hint];

    _table = [NSTableView new];
    for (NSArray *c in @[ @[ @"name", @"Name", @160 ], @[ @"url", @"URL", @380 ] ]) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:c[0]];
        col.title = c[1];
        col.width = [c[2] doubleValue];
        col.editable = YES;
        [_table addTableColumn:col];
    }
    _table.dataSource = self;
    _table.delegate = self;
    _table.usesAlternatingRowBackgroundColors = YES;
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 86, 568, 196)];
    sv.documentView = _table;
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    [v addSubview:sv];

    NSSegmentedControl *pm = [NSSegmentedControl segmentedControlWithLabels:@[ @"+", @"−" ]
                                                               trackingMode:NSSegmentSwitchTrackingMomentary
                                                                     target:self
                                                                     action:@selector(plusMinus:)];
    pm.frame = NSMakeRect(16, 56, 60, 24);
    [v addSubview:pm];
    NSButton *hol = [NSButton buttonWithTitle:@"Add Holidays (Germany)" target:self action:@selector(addHolidays)];
    hol.frame = NSMakeRect(84, 52, 200, 30);
    hol.toolTip = @"Public holidays and observances in Germany (Google Calendar)";
    [v addSubview:hol];

    NSButton *save = [NSButton buttonWithTitle:@"Save" target:self action:@selector(save)];
    save.keyEquivalent = @"\r";
    save.frame = NSMakeRect(600 - 16 - 90, 12, 90, 30);
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(close)];
    cancel.keyEquivalent = @"\033";
    cancel.frame = NSMakeRect(600 - 16 - 90 - 94, 12, 90, 30);
    [v addSubview:save];
    [v addSubview:cancel];
    [self.panel center];
    [NSApp activateIgnoringOtherApps:YES];
    [self.panel makeKeyAndOrderFront:nil];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)_rows.count; }

- (id)tableView:(NSTableView *)t objectValueForTableColumn:(NSTableColumn *)c row:(NSInteger)r {
    return _rows[r][c.identifier] ?: @"";
}

- (void)tableView:(NSTableView *)t setObjectValue:(id)v forTableColumn:(NSTableColumn *)c row:(NSInteger)r {
    _rows[r][c.identifier] = [v description];
}

- (void)plusMinus:(NSSegmentedControl *)sender {
    if (sender.selectedSegment == 0) {
        [_rows addObject:[@{@"name" : @"", @"url" : @""} mutableCopy]];
        [_table reloadData];
        [_table editColumn:1 row:(NSInteger)_rows.count - 1 withEvent:nil select:YES];
    } else if (_table.selectedRow >= 0) {
        [_rows removeObjectAtIndex:(NSUInteger)_table.selectedRow];
        [_table reloadData];
    }
}

- (void)addHolidays {
    for (NSDictionary *r in _rows)
        if ([r[@"url"] isEqualToString:kHolidaysDE]) return;
    [_rows addObject:[@{@"name" : @"Holidays", @"url" : kHolidaysDE} mutableCopy]];
    [_table reloadData];
}

- (void)save {
    [self.panel makeFirstResponder:nil]; // commit a cell being edited
    NSMutableArray *out = [NSMutableArray array];
    NSArray *colors = palette();
    for (NSMutableDictionary *r in _rows) {
        NSString *url = [r[@"url"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!url.length) continue;
        NSString *color = [r[@"color"] length] ? r[@"color"] : colors[out.count % colors.count];
        [out addObject:@{@"url" : url, @"name" : r[@"name"] ?: @"", @"color" : color}];
    }
    [NSUserDefaults.standardUserDefaults setObject:out forKey:kSubsKey];
    startCalendar();
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
    cal_did_change(NULL);
    [self close];
}

- (void)windowWillClose:(NSNotification *)n {
    if (openSubsPanel == self) openSubsPanel = nil;
}
@end

// ---------- Date item + menu ----------

@interface CKController : NSObject <NSMenuDelegate>
@property(strong) NSStatusItem *item;
@end

@implementation CKController {
    BOOL _calendar, _timer; // modules
    NSMenu *_menu;          // open menu
    CKMonthView *_monthView;
    NSDate *_selected;
    NSMenuItem *_monthItem;
    NSDateFormatter *_barFormat, *_dayFormat, *_timeFormat;
}

- (void)start {
    _calendar = module_enabled(kModuleCalendarKey);
    _timer = module_enabled(kModuleTimerKey);
    [self loadFormats];
    _timeFormat = formatter(@"HH:mm");
    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _item.autosaveName = @"tbx.date";
    _item.button.target = self;
    _item.button.action = @selector(clicked:);
    [_item.button sendActionOn:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown];
    _item.button.toolTip = _calendar ? @"Calendar · Right-click: Settings" : @"Timer & Alarm · Right-click: Settings";
    [self updateTitle];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(updateTitle) name:NSCalendarDayChangedNotification object:nil];
    [nc addObserver:self selector:@selector(updateTitle) name:NSSystemTimeZoneDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(updateTitle) name:NSSystemClockDidChangeNotification object:nil];
    if (_calendar) {
        [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self
                                                           selector:@selector(didWake)
                                                               name:NSWorkspaceDidWakeNotification
                                                             object:nil];
        startCalendar();
    }
    if (_timer) timer_init();
}

- (void)didWake { calSync(0); }

- (void)colorChosen:(NSColorWell *)w {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *m = [[d dictionaryForKey:kCalColorsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    m[w.identifier] = colorHex(w.color);
    [d setObject:m forKey:kCalColorsKey];
    [self changed:nil];
}

- (void)resetColors {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kCalColorsKey];
    [self changed:nil];
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
}

- (void)dateLocaleChosen:(NSPopUpButton *)b {
    [NSUserDefaults.standardUserDefaults setObject:b.selectedItem.representedObject forKey:kDateLocaleKey];
    [self loadFormats];
    [self updateTitle];
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil]; // format examples
}

- (void)dateFormatChosen:(NSPopUpButton *)b {
    [NSUserDefaults.standardUserDefaults setObject:b.selectedItem.representedObject forKey:kDateFormatKey];
    [self loadFormats];
    [self updateTitle];
}

- (void)loadFormats {
    _barFormat = templateFormatter(barTemplate());
    _dayFormat = templateFormatter(@"EEEEMMMd");
}

- (void)updateTitle {
    _barFormat.timeZone = _dayFormat.timeZone = _timeFormat.timeZone = NSTimeZone.localTimeZone;
    NSString *timer = _timer ? timer_bar_text() : nil;
    NSFont *font = [NSFont menuBarFontOfSize:0];
    NSMutableAttributedString *s = [NSMutableAttributedString new];
    if (_calendar)
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:[_barFormat stringFromDate:NSDate.date]
                                                                  attributes:@{NSFontAttributeName : font}]];
    if (timer.length) {
        NSFont *mono = [NSFont monospacedDigitSystemFontOfSize:font.pointSize weight:NSFontWeightRegular];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@⏱ %@", s.length ? @"  " : @"", timer]
                                                                  attributes:@{NSFontAttributeName : mono}]];
    }
    if (s.length) {
        _item.button.image = nil;
        _item.button.attributedTitle = s;
    } else { // timer only, none running
        _item.button.title = @"";
        _item.button.image = [NSImage imageWithSystemSymbolName:@"timer" accessibilityDescription:@"Timer"];
    }
}

- (void)clicked:(NSStatusBarButton *)sender {
    NSEvent *e = NSApp.currentEvent;
    BOOL right = e.type == NSEventTypeRightMouseDown || (e.modifierFlags & NSEventModifierFlagControl);
    _item.menu = right ? mb_settings_menu() : [self buildMenu];
    [sender performClick:nil];
    _item.menu = nil;
}

- (NSMenu *)buildMenu {
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    menu.delegate = self;
    _menu = menu;
    _selected = dayStart(NSDate.date);
    if (_calendar) {
        calSync(0);
        __weak CKController *weakSelf = self;
        _monthView = [CKMonthView new];
        _monthView.selected = _selected;
        // Opens where it was left (month and one/two months).
        double shown = [NSUserDefaults.standardUserDefaults doubleForKey:kShownMonthKey];
        _monthView.month = shown > 0 ? [NSDate dateWithTimeIntervalSince1970:shown]
                                     : [cal() dateFromComponents:[cal() components:NSCalendarUnitYear | NSCalendarUnitMonth fromDate:_selected]];
        _monthView.onNewEvent = ^(NSDate *day) { [weakSelf newEventOn:day]; };
        _monthView.onSelect = ^(NSDate *day) { [weakSelf select:day]; };
        _monthView.onMonth = ^(NSInteger delta) { [weakSelf moveMonth:delta]; };
        _monthView.onResize = ^{ [weakSelf monthResized]; };
        [_monthView reload];
        _monthItem = clock_view_item(_monthView);
        [menu addItem:_monthItem];
    }
    [self fillMenu];
    return menu;
}

// Everything below the month view: events of the selected day, account state, timers.
- (void)fillMenu {
    NSMenu *menu = _menu;
    while (menu.numberOfItems > (_calendar ? 1 : 0)) [menu removeItemAtIndex:menu.numberOfItems - 1];
    if (_calendar) {
        [menu addItem:NSMenuItem.separatorItem];
        if (hasAccount() || subscriptions().count) {
            BOOL today = [_selected isEqualToDate:dayStart(NSDate.date)];
            [self addDay:_selected title:today ? @"Today" : [_dayFormat stringFromDate:_selected]];
            if (today) [self addDay:addDays(_selected, 1) title:@"Tomorrow"];
        }
        if (hasAccount()) [menu addItem:[self action:@"New Event…" sel:@selector(newEvent) obj:nil]];
        else [menu addItem:[self action:@"Set Up Calendar Account…" sel:@selector(account) obj:nil]];
        char *st = calStatus();
        NSString *status = st ? @(st) : @"";
        free(st);
        if (status.length) {
            NSMenuItem *err = [self action:[@"⚠︎ " stringByAppendingString:status] sel:@selector(account) obj:nil];
            err.toolTip = status;
            [menu addItem:err];
        }
    }
    if (_timer) {
        if (_calendar) [menu addItem:NSMenuItem.separatorItem];
        timer_add_menu_items(menu);
    }
}

- (void)addDay:(NSDate *)day title:(NSString *)title {
    [_menu addItem:[NSMenuItem sectionHeaderWithTitle:title]];
    NSArray<CKOcc *> *occs = query(day, addDays(day, 1));
    if (!occs.count) {
        NSMenuItem *none = [[NSMenuItem alloc] initWithTitle:@"No events" action:nil keyEquivalent:@""];
        none.enabled = NO;
        [_menu addItem:none];
    }
    NSDictionary *dim = @{NSForegroundColorAttributeName : NSColor.secondaryLabelColor,
                          NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular]};
    NSDictionary *plain = @{NSFontAttributeName : [NSFont menuFontOfSize:0]};
    for (CKOcc *o in occs) {
        NSMutableAttributedString *s = [[NSMutableAttributedString alloc]
            initWithString:@"● "
                attributes:@{NSForegroundColorAttributeName : o.color, NSFontAttributeName : [NSFont menuFontOfSize:0]}];
        NSString *time = o.allDay || [o.start compare:day] == NSOrderedAscending
                             ? @"all-day"
                             : [_timeFormat stringFromDate:o.start];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:[time stringByPaddingToLength:8 withString:@" " startingAtIndex:0]
                                                                  attributes:dim]];
        NSString *t = o.title.length > 40 ? [[o.title substringToIndex:39] stringByAppendingString:@"…"] : o.title;
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:t attributes:plain]];
        NSMenuItem *it = [self action:o.title sel:@selector(openEvent:) obj:o];
        it.attributedTitle = s;
        NSMutableString *tip = [NSMutableString stringWithString:o.title];
        if (!o.allDay) [tip appendFormat:@"\n%@ – %@", [_timeFormat stringFromDate:o.start], [_timeFormat stringFromDate:o.end]];
        if (o.location.length) [tip appendFormat:@"\n%@", o.location];
        it.toolTip = tip;
        [_menu addItem:it];
    }
}

- (NSMenuItem *)action:(NSString *)title sel:(SEL)sel obj:(id)obj {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:sel keyEquivalent:@""];
    it.target = self;
    it.representedObject = obj;
    return it;
}

// Single ↔ double month view: the menu adopts the new width.
- (void)monthResized {
    _monthItem.view = nil;
    _monthItem.view = _monthView;
    [_menu itemChanged:_monthItem];
}

- (void)select:(NSDate *)day {
    _selected = day;
    _monthView.selected = day;
    NSDateComponents *m = [cal() components:NSCalendarUnitYear | NSCalendarUnitMonth fromDate:day];
    NSDate *month = [cal() dateFromComponents:m];
    NSDate *second = [cal() dateByAddingUnit:NSCalendarUnitMonth value:1 toDate:_monthView.month options:0];
    if (![month isEqualToDate:_monthView.month] && !(_monthView.twoMonths && [month isEqualToDate:second])) {
        _monthView.month = month;
        [_monthView reload];
    }
    _monthView.needsDisplay = YES;
    [self fillMenu];
}

- (void)moveMonth:(NSInteger)delta {
    if (delta == 0) {
        [self select:dayStart(NSDate.date)];
        return;
    }
    _monthView.month = [cal() dateByAddingUnit:NSCalendarUnitMonth value:delta toDate:_monthView.month options:0];
    [_monthView reload];
}

- (void)openEvent:(NSMenuItem *)sender {
    openEventPanel = [CKEventPanel new];
    [openEventPanel showFor:sender.representedObject day:_selected];
}

// Double-click on a day: close the menu, then the dialog for a new event on that day.
- (void)newEventOn:(NSDate *)day {
    if (!hasAccount()) return;
    [_menu cancelTracking];
    dispatch_async(dispatch_get_main_queue(), ^{
      openEventPanel = [CKEventPanel new];
      [openEventPanel showFor:nil day:day];
    });
}

- (void)newEvent {
    openEventPanel = [CKEventPanel new];
    [openEventPanel showFor:nil day:_selected ?: NSDate.date];
}

- (void)subscriptions {
    if (openSubsPanel) {
        [NSApp activateIgnoringOtherApps:YES];
        [openSubsPanel.panel makeKeyAndOrderFront:nil];
        return;
    }
    openSubsPanel = [CKSubsPanel new];
    [openSubsPanel show];
}

- (void)account {
    if (openAccountPanel) {
        [NSApp activateIgnoringOtherApps:YES];
        [openAccountPanel.panel makeKeyAndOrderFront:nil];
        return;
    }
    CKAccountPanel *p = [CKAccountPanel new];
    openAccountPanel = p;
    [p show];
}

// Data changed (sync, save) or an edit failed.
- (void)changed:(NSString *)error {
    if (_menu) {
        [_monthView reload];
        [self fillMenu];
    }
    if (error.length) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"Calendar";
        a.informativeText = error;
        [NSApp activateIgnoringOtherApps:YES];
        [a runModal];
    }
}

- (void)menuDidClose:(NSMenu *)menu {
    if (menu != _menu) return;
    if (_monthView.month)
        [NSUserDefaults.standardUserDefaults setDouble:_monthView.month.timeIntervalSince1970 forKey:kShownMonthKey];
    _menu = nil;
    _monthView = nil;
    if (_timer) timer_menu_closed();
}

- (void)popUpIn:(NSView *)view {
    NSMenu *menu = [self buildMenu];
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, view.isFlipped ? 0 : NSHeight(view.bounds)) inView:view];
}
@end

static CKController *controller;

void clock_start(void) {
    if (!module_enabled(kModuleCalendarKey) && !module_enabled(kModuleTimerKey)) return;
    controller = [CKController new];
    [controller start];
}

void clock_bar_changed(void) { [controller updateTitle]; }

void clock_popup_menu(NSView *view) { [controller popUpIn:view]; }

static NSButton *settingsButton(NSString *title, SEL action) {
    NSButton *b = [NSButton buttonWithTitle:title target:controller action:action];
    b.controlSize = NSControlSizeRegular;
    return b;
}

void clock_add_settings(SettingsSection section, SettingsRow row) {
    if (!controller) return;
    if (module_enabled(kModuleCalendarKey)) {
        section(@"Calendar");
        NSString *acc = hasAccount() ? [NSUserDefaults.standardUserDefaults stringForKey:kUserKey] : nil;
        row(@"Main account", settingsButton(acc ? [NSString stringWithFormat:@"%@ – Edit…", acc] : @"Set Up…", @selector(account)),
            @"CalDAV account (Nextcloud …) – shown and editable, new events go here");
        NSUInteger n = subscriptions().count;
        row(@"Subscriptions",
            settingsButton(n ? [NSString stringWithFormat:@"%lu – Edit…", (unsigned long)n] : @"Add…", @selector(subscriptions)),
            @"Read-only calendars from a URL, e.g. public holidays");

        // Colors per calendar (main account and subscriptions).
        int cn = 0;
        cal_info *ci = calCalendars(&cn);
        NSDictionary *overrides = [NSUserDefaults.standardUserDefaults dictionaryForKey:kCalColorsKey];
        for (int i = 0; i < cn; i++) {
            NSString *href = str(ci[i].href), *name = str(ci[i].name);
            NSColorWell *w = [NSColorWell colorWellWithStyle:NSColorWellStyleMinimal];
            w.color = hexColor(overrides[href]) ?: rgb(ci[i].color);
            w.identifier = href;
            w.target = controller;
            w.action = @selector(colorChosen:);
            [w.widthAnchor constraintEqualToConstant:44].active = YES;
            [w.heightAnchor constraintEqualToConstant:22].active = YES;
            row(name.length > 22 ? [[name substringToIndex:21] stringByAppendingString:@"…"] : name, w,
                [NSString stringWithFormat:@"Color of the events of “%@”", name]);
        }
        cal_free_infos(ci, cn);
        if (overrides.count) row(@"", settingsButton(@"Server Colors", @selector(resetColors)), @"Use the colors from the server again");

        section(@"Date");
        NSPopUpButton *lang = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        NSString *cur = [NSUserDefaults.standardUserDefaults stringForKey:kDateLocaleKey] ?: @"en_US";
        for (NSArray *l in @[ @[ @"en_US", @"English" ], @[ @"de_DE", @"Deutsch" ], @[ @"system", @"System language" ] ]) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:l[1] action:nil keyEquivalent:@""];
            it.representedObject = l[0];
            [lang.menu addItem:it];
            if ([l[0] isEqualToString:cur]) [lang selectItem:it];
        }
        lang.target = controller;
        lang.action = @selector(dateLocaleChosen:);
        row(@"Language", lang, @"Language of the date in the menu bar and the month view");
        NSPopUpButton *fmt = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        NSString *curFmt = barTemplate();
        for (NSString *t in @[ @"EEEMMMd", @"EEEEMMMMd", @"EEEdMMM", @"EEEdM", @"EEEdMyyyy", @"dMMM", @"dM", @"EEE" ]) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[templateFormatter(t) stringFromDate:NSDate.date] action:nil keyEquivalent:@""];
            it.representedObject = t;
            [fmt.menu addItem:it];
            if ([t isEqualToString:curFmt]) [fmt selectItem:it];
        }
        fmt.target = controller;
        fmt.action = @selector(dateFormatChosen:);
        row(@"Format", fmt, @"How the date looks in the menu bar (order and separators follow the language)");
    }
    if (module_enabled(kModuleTimerKey)) timer_add_settings(section, row);
}

void cal_did_change(const char *error) {
    NSString *e = error ? @(error) : nil;
    dispatch_async(dispatch_get_main_queue(), ^{ [controller changed:e]; });
}
