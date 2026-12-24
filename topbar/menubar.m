// Menu bar UI: three individually movable displays (CPU/GPU, RAM, power), each of which can be
// turned off in the settings, + showing/hiding of icons (same principle as SaneBar/Hidden Bar).
//
// Default order (left to right):
//   [hidden icons] [CPU/GPU]  │›  [RAM] [W]
// Every item can be moved with ⌘-drag; its position is saved.
// Everything left of the arrow “│›” is hidden by widening an invisible 2 pt separator right next to
// it to 10,000 pt, which pushes the icons off screen (see “Hiding”). Holding ⌘ shows them.
//
// Menus: power → battery + most energy-hungry apps, RAM → usage + most memory-hungry apps,
// CPU/GPU → temperatures. Apps are measured while a menu is open; for the energy shares over
// the last x minutes, the energy counters are also kept every 10 s (procs.m).
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#include "menubar.h"
#include "metrics.h"
#import "procs.h"
#import "devices.h"
#import "fan.h"
#import "../macapp/modules.h"
#include "_cgo_export.h"

static const CGFloat kCollapsedLength = 10000;
static const CGFloat kHeight = 22;
static const CGFloat kToggleWidth = 22, kSeparatorWidth = 2; // arrow “│›”, invisible separator

static NSString *const kCollapsedKey = @"collapsed";
static NSString *const kPeekKey = @"menu.cmdPeek"; // holding ⌘ shows the hidden icons (default on)
// Settings (right-click on a menu bar icon). The dock reads its settings from the same
// defaults; after a change it receives kDockSettingsNotification.
static NSString *const kLiveModeKey = @"topbar.liveMode";
static NSString *const kRamGBKey = @"topbar.ramGB";            // RAM in GB instead of percent
static NSString *const kFileManagerKey = @"dock.fileManager"; // path of the app
static NSString *const kToggleKeyKey = @"dock.toggleKey";     // shortcut for “always show dock”
static NSString *const kDockPositionKey = @"dock.position"; // bottom | left | right
static NSString *const kDockModeKey = @"dock.mode";         // dock | linux
static NSString *const kDockVisibilityKey = @"dock.visibility"; // auto | always
static NSString *const kDockClockKey = @"dock.clock";           // datetime | time | off (Linux taskbar)
static NSString *const kDockIconSizeKey = @"dock.iconSize";     // 1 – 5
static NSString *const kDockIconsPerAppKey = @"dock.iconsPerApp"; // 1 – 5
static NSString *const kDockTintKey = @"dock.instanceColor";     // #RRGGBB
static NSString *const kDockTintNotification = @"local.topbar.dockTintChanged"; // only the color: doesn't rebuild this window
static NSString *const kDockThemeKey = @"dock.theme";       // default | terminal
static NSString *const kDockSettingsNotification = @"local.topbar.dockSettingsChanged";
static NSString *const kEnergyWindowKey = @"menu.energyWindow"; // s, default 60: energy shares over this time
static const double kEnergyWindowMax = 3600; // 60 min
static double energyWindow(void) {
    double v = [NSUserDefaults.standardUserDefaults doubleForKey:kEnergyWindowKey];
    return v >= 30 ? MIN(v, kEnergyWindowMax) : 60;
}
// Time measured so far, while the energy history is shorter than the window: “40 s”, “1:05”.
static NSString *formatSpan(double secs) {
    long s = lround(secs);
    if (s < 60) return [NSString stringWithFormat:@"%ld s", s];
    return [NSString stringWithFormat:@"%ld:%02ld", s / 60, s % 60];
}
static NSString *formatMinutes(double secs) { // 30 s, 1 min, 1.5 min
    if (secs < 59.5) return [NSString stringWithFormat:@"%.0f s", secs];
    return [NSString stringWithFormat:@"%g min", round(secs / 30) / 2];
}
static NSString *const kTopAppsKey = @"menu.topApps"; // apps listed in the RAM and energy menus
static const NSInteger kTopAppsMin = 3, kTopAppsMax = 20, kTopAppsDefault = 5;
static NSUInteger topApps(void) {
    NSInteger n = [NSUserDefaults.standardUserDefaults integerForKey:kTopAppsKey];
    return n ? MIN(MAX(n, kTopAppsMin), kTopAppsMax) : kTopAppsDefault;
}
static const CGFloat kRowWidth = 300, kRowHeight = 24, kAccessoryX = 64;
static const NSTimeInterval kKeepBaseline = 30; // how long after closing the last measurement serves as baseline

// ---------- Menu row ----------
// Info row (text left, value right) or app row (icon, name, value, ×).
// Clicking an app row opens Activity Monitor, clicking × quits the app.

@interface TBRow : NSView
@property(copy) NSString *label, *value;
@property(strong) NSImage *icon;
@property pid_t pid; // > 0 = app row
@property BOOL closed; // app row of an app that was closed: dimmed, no ×
@property(strong, nonatomic) NSView *accessory; // control (e.g. fan switch)
@property BOOL accessoryLeading;                 // on the left after the label instead of at the far right
@property(copy) void (^onQuit)(pid_t pid);
@end

@implementation TBRow {
    BOOL _xHover;
}

- (instancetype)initApp:(BOOL)app {
    if ((self = [super initWithFrame:NSMakeRect(0, 0, kRowWidth, app ? kRowHeight : 20)])) {
        self.autoresizingMask = NSViewWidthSizable;
    }
    return self;
}

- (BOOL)isApp { return self.pid > 0; }

- (void)setAccessory:(NSView *)v {
    [_accessory removeFromSuperview];
    _accessory = v;
    if (!v) return;
    if ([v isKindOfClass:NSControl.class]) [(NSControl *)v sizeToFit];
    NSSize s = v.frame.size;
    CGFloat x = self.accessoryLeading ? kAccessoryX : NSWidth(self.bounds) - 14 - s.width;
    v.frame = NSMakeRect(x, round((NSHeight(self.bounds) - s.height) / 2), s.width, s.height);
    v.autoresizingMask = self.accessoryLeading ? NSViewMaxXMargin : NSViewMinXMargin;
    [self addSubview:v];
}
- (NSRect)xRect { return NSMakeRect(NSWidth(self.bounds) - 14 - 16, (NSHeight(self.bounds) - 14) / 2, 14, 14); }

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *a in self.trackingAreas) [self removeTrackingArea:a];
    [self addTrackingArea:[[NSTrackingArea alloc]
                              initWithRect:self.bounds
                                   options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
                                     owner:self
                                  userInfo:nil]];
}

- (void)setXHover:(BOOL)h {
    if (h == _xHover) return;
    _xHover = h;
    self.needsDisplay = YES;
}
- (void)mouseMoved:(NSEvent *)e {
    self.xHover = self.isApp && !self.closed && NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.xRect);
}
- (void)mouseExited:(NSEvent *)e { self.xHover = NO; }

- (void)mouseUp:(NSEvent *)e {
    if (!self.isApp) return;
    if (!self.closed && NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.xRect)) {
        if (self.onQuit) self.onQuit(self.pid); // menu stays open, the list refreshes itself
        return;
    }
    [self.enclosingMenuItem.menu cancelTracking];
    NSURL *am = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.ActivityMonitor"];
    if (am)
        [NSWorkspace.sharedWorkspace openApplicationAtURL:am
                                            configuration:[NSWorkspaceOpenConfiguration configuration]
                                        completionHandler:nil];
}

- (void)drawRect:(NSRect)dirty {
    BOOL hl = self.isApp && self.enclosingMenuItem.highlighted;
    if (hl) {
        [NSColor.selectedContentBackgroundColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 5, 0) xRadius:4 yRadius:4] fill];
    }
    NSColor *fg = hl ? NSColor.selectedMenuItemTextColor : NSColor.labelColor;
    NSColor *dim = hl ? NSColor.selectedMenuItemTextColor : NSColor.secondaryLabelColor;
    NSFont *font = [NSFont menuFontOfSize:0];
    NSFont *valueFont = [NSFont monospacedDigitSystemFontOfSize:font.pointSize weight:NSFontWeightRegular];
    CGFloat h = NSHeight(self.bounds), x = 14, right = NSWidth(self.bounds) - 14;
    if (self.accessory && !self.accessoryLeading) right = NSMinX(self.accessory.frame) - 10;

    if (self.isApp) {
        if (self.icon)
            [self.icon drawInRect:NSMakeRect(x, (h - 16) / 2, 16, 16) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                         fraction:self.closed ? 0.5 : 1 respectFlipped:YES hints:nil];
        x += 22;
        right = NSMinX(self.xRect) - 8;
    }
    if (self.isApp && !self.closed) {
        NSRect xr = self.xRect;
        if (_xHover) {
            [(hl ? [NSColor colorWithWhite:1 alpha:0.25] : NSColor.quaternaryLabelColor) setFill];
            [[NSBezierPath bezierPathWithOvalInRect:xr] fill];
        }
        NSBezierPath *cross = [NSBezierPath bezierPath];
        NSRect c = NSInsetRect(xr, 4, 4);
        [cross moveToPoint:NSMakePoint(NSMinX(c), NSMinY(c))];
        [cross lineToPoint:NSMakePoint(NSMaxX(c), NSMaxY(c))];
        [cross moveToPoint:NSMakePoint(NSMinX(c), NSMaxY(c))];
        [cross lineToPoint:NSMakePoint(NSMaxX(c), NSMinY(c))];
        cross.lineWidth = 1.5;
        cross.lineCapStyle = NSLineCapStyleRound;
        [(_xHover ? fg : dim) setStroke];
        [cross stroke];
    }

    NSDictionary *va = @{NSFontAttributeName : valueFont, NSForegroundColorAttributeName : self.isApp ? dim : fg};
    CGFloat vw = self.value.length ? ceil([self.value sizeWithAttributes:va].width) : 0;
    if (vw) [self.value drawAtPoint:NSMakePoint(right - vw, (h - (valueFont.ascender - valueFont.descender)) / 2) withAttributes:va];

    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *la = @{NSFontAttributeName : font, NSForegroundColorAttributeName : self.isApp && self.closed ? dim : fg, NSParagraphStyleAttributeName : ps};
    CGFloat lh = ceil(font.ascender - font.descender);
    CGFloat labelEnd = self.accessory && self.accessoryLeading ? NSMinX(self.accessory.frame) - 8 : right - vw - 10;
    [self.label drawInRect:NSMakeRect(x, (h - lh) / 2, labelEnd - x, lh) withAttributes:la];
}
@end

// ---------- Controller ----------

typedef NS_ENUM(NSInteger, TBMenuKind) { TBMenuTemps, TBMenuMemory, TBMenuPower };

// Menu bar displays: settings key, name, measurement (metrics.h)
static NSString *const kShowKeys[3] = {@"topbar.show.cpugpu", @"topbar.show.ram", @"topbar.show.power"};
static NSString *const kShowNames[3] = {@"CPU/GPU", @"RAM", @"Energy"};
static const int kShowBits[3] = {TB_READ_CPUGPU, TB_READ_RAM, TB_READ_POWER};

// Only read the battery while the power menu is open (and shortly after, for menu switching).
static _Atomic double gBatteryUntil; // system uptime in s; INFINITY = menu open
static _Atomic int gOpenKind = -1;   // TBMenuKind of the open menu, -1 = none (menu bar then shows raw values)

// Everything one measurement tick produced. The menu bar, the header line and every row of the
// open menu are drawn from the same instance, so the numbers always belong together.
@interface TBMeasurement : NSObject
@property tb_metrics metrics;
@property(strong) NSArray<NSString *> *lines; // header lines from Go (RAM, battery)
@property(strong) TBProcSample *procs;        // RAM or energy menu open, otherwise nil
@property tb_temps temps;
@property BOOL hasTemps;
@end
@implementation TBMeasurement
@end

@interface TBController : NSObject <NSMenuDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property(strong) NSStatusItem *cpuGpu, *ram, *power, *toggle, *separator;
@property BOOL collapsed;
@end

@implementation TBController {
    NSMenuItem *_energySection; // “App Energy · last 1 min”
    id _flagsMonitor, _localFlagsMonitor;
    BOOL _peeking;           // collapsed, shown while ⌘ is held
    int _collapseTries;
    NSWindow *_advanced; // Advanced Settings window
    NSTextView *_valuesText; // “About the Values”, follows the settings
    NSStackView *_advStack;                      // page being filled by section()/row()
    NSMutableArray<NSArray *> *_advPages;          // @[title, stack]
    NSString *_advPage;                            // selected page title
    NSTableView *_advList;
    NSView *_advDetail;
    NSFont *_smallFont, *_largeFont;
    CGFloat _smallPctWidth, _largePctWidth, _gbWidth, _wattWidth;
    TBMeasurement *_last;               // latest measurement (lines always set)
    NSMapTable<NSMenu *, NSArray<TBRow *> *> *_rows; // rows per menu, in display order
    NSMenu *_openMenu;
    NSSegmentedControl *_fanSwitch;
    TBRow *_otherRow;              // energy menu: rest of the apps
    TBRow *_otherMemRow;           // RAM menu: rest of the apps
    TBRow *_sysMemRow;             // RAM menu: kernel, system services, shared memory
    NSMapTable<NSStatusBarButton *, NSMenu *> *_menus; // detail menu per display
    NSArray<NSString *> *_shown;     // last drawn texts (CPU/GPU, RAM, power)
    NSArray<NSString *> *_values;    // last values from Go
    NSCache<NSString *, NSImage *> *_imageCache;
    // shortcut recording
    NSPanel *_recorder;
    id _recordMonitor;
}

- (void)setup {
    _smallFont = [NSFont monospacedDigitSystemFontOfSize:9.5 weight:NSFontWeightSemibold];
    _largeFont = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    // Width for two-digit values; “100%” is rare and only widens the item when it occurs.
    _smallPctWidth = [self width:@"88%" font:_smallFont];
    _largePctWidth = [self width:@"88%" font:_largeFont];
    _gbWidth = [self width:@"88.8G" font:_largeFont];
    // Minimum width for single-digit values (on battery) – from 10 W on it gets one digit wider.
    _wattWidth = [self width:@"8.8W" font:_largeFont];

    _last = [TBMeasurement new];
    _last.lines = @[ @"…", @"…" ];
    _rows = [NSMapTable strongToStrongObjectsMapTable];
    _menus = [NSMapTable strongToStrongObjectsMapTable];
    _shown = @[ @"", @"", @"" ];
    _values = @[ @"–", @"–", @"–", @"–" ];
    _imageCache = [NSCache new];
    _imageCache.countLimit = 2000; // ~ all values that occur, a few MB

    gBatteryUntil = NSProcessInfo.processInfo.systemUptime + 5; // measure an initial battery line
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{
        kCollapsedKey : @YES,
        kPeekKey : @YES,
        kShowKeys[0] : @YES,
        kShowKeys[1] : @YES,
        kShowKeys[2] : @YES
    }];

    // Items created first are placed furthest to the right (when they have no saved position yet):
    // CPU/GPU starts in the hidden part, left of the arrow.
    NSStatusBar *bar = NSStatusBar.systemStatusBar;
    self.power = [self statsItem:@"tbx.power" kind:TBMenuPower bar:bar];
    self.ram = [self statsItem:@"tbx.ram" kind:TBMenuMemory bar:bar];
    self.toggle = [bar statusItemWithLength:kToggleWidth];
    self.toggle.autosaveName = @"tbx.toggle";
    // The separator always starts right next to the arrow (positions count from the right edge),
    // so nothing stays between them; it is invisible, the arrow draws the bar.
    id togglePos = [d objectForKey:@"NSStatusItem Preferred Position tbx.toggle"];
    if (togglePos) [d setDouble:[togglePos doubleValue] + 1 forKey:@"NSStatusItem Preferred Position tbx.separator"];
    self.separator = [bar statusItemWithLength:kSeparatorWidth];
    self.separator.autosaveName = @"tbx.separator";
    self.cpuGpu = [self statsItem:@"tbx.cpugpu" kind:TBMenuTemps bar:bar];
    [self applyVisibility];

    [self updateBar:_values];

    self.toggle.button.target = self;
    self.toggle.button.action = @selector(toggleClicked:);
    [self.toggle.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    [self updateToggleTip];

    // showCollapsed waits until the items are placed (separator left of the arrow) before collapsing.
    self.collapsed = [d boolForKey:kCollapsedKey];
    [self showCollapsed:self.collapsed];
    [self updateFlagsMonitor];
    devices_update_notify();
}

- (CGFloat)width:(NSString *)s font:(NSFont *)f {
    return ceil([s sizeWithAttributes:@{NSFontAttributeName : f}].width);
}

- (NSStatusItem *)statsItem:(NSString *)name kind:(TBMenuKind)kind bar:(NSStatusBar *)bar {
    NSStatusItem *item = [bar statusItemWithLength:NSVariableStatusItemLength];
    item.autosaveName = name;
    item.button.imagePosition = NSImageOnly;
    // No fixed item.menu: left-click opens the detail menu, right-click the settings.
    item.button.target = self;
    item.button.action = @selector(statsClicked:);
    [item.button sendActionOn:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown];
    [_menus setObject:[self buildMenu:kind] forKey:item.button];
    return item;
}

- (NSArray<NSStatusItem *> *)statsItems { return @[ self.cpuGpu, self.ram, self.power ]; }

// Show/hide displays according to the settings. Hidden ones are not measured either (mb_shown).
- (void)applyVisibility {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMutableArray *shown = [_shown mutableCopy];
    for (int i = 0; i < 3; i++) {
        BOOL on = [d boolForKey:kShowKeys[i]];
        NSStatusItem *it = self.statsItems[i];
        if (it.visible != on) it.visible = on;
        if (!on) shown[i] = @""; // redraw when shown again
    }
    _shown = shown;
    [self updateBar:_values];
    topbarResume(); // the measurement loop waits while nothing is shown
}

static BOOL isRightClick(void) {
    NSEvent *e = NSApp.currentEvent;
    return e.type == NSEventTypeRightMouseDown || e.type == NSEventTypeRightMouseUp ||
           (e.modifierFlags & NSEventModifierFlagControl);
}

// Pop up a menu at a status item (blocks until it is closed).
- (void)popUp:(NSMenu *)menu from:(NSStatusBarButton *)button {
    NSStatusItem *item = self.toggle;
    for (NSStatusItem *it in self.statsItems)
        if (it.button == button) item = it;
    item.menu = menu;
    [button performClick:nil];
    item.menu = nil;
}

- (void)statsClicked:(NSStatusBarButton *)sender {
    if (isRightClick()) {
        [self popUp:[self settingsMenu] from:sender];
        return;
    }
    // Built fresh on every open, so settings (device batteries, energy window, …) apply right away.
    NSMenu *old = [_menus objectForKey:sender];
    [_rows removeObjectForKey:old];
    NSMenu *menu = [self buildMenu:(TBMenuKind)old.identifier.integerValue];
    [_menus setObject:menu forKey:sender];
    [self popUp:menu from:sender];
}

- (void)toggleClicked:(NSStatusBarButton *)sender {
    if (isRightClick()) [self popUp:[self settingsMenu] from:sender];
    else [self applyCollapsed:!self.collapsed];
}

// ---------- Settings ----------

- (NSSwitch *)switchFor:(NSString *)key action:(SEL)action tag:(NSInteger)tag {
    NSSwitch *sw = [NSSwitch new];
    sw.controlSize = NSControlSizeSmall;
    sw.state = [NSUserDefaults.standardUserDefaults boolForKey:key] ? NSControlStateValueOn : NSControlStateValueOff;
    sw.target = self;
    sw.action = action;
    sw.tag = tag;
    return sw;
}

- (NSSegmentedControl *)segments:(NSArray<NSString *> *)labels selected:(NSInteger)sel action:(SEL)action {
    NSSegmentedControl *c = [NSSegmentedControl segmentedControlWithLabels:labels
                                                              trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                    target:self
                                                                    action:action];
    c.controlSize = NSControlSizeSmall;
    c.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    c.selectedSegment = sel;
    return c;
}

- (NSMenu *)settingsMenu {
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    [self addStatsSettings:menu];
    NSMenuItem *adv = [[NSMenuItem alloc] initWithTitle:@"Advanced Settings…" action:@selector(showAdvanced) keyEquivalent:@","];
    adv.target = self;
    [menu addItem:adv];

    [menu addItem:NSMenuItem.separatorItem];
    NSString *update = mb_update_available();
    if (update) {
        NSMenuItem *u = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Install Update %@…", update]
                                                   action:@selector(installUpdate)
                                            keyEquivalent:@""];
        u.target = self;
        u.image = [NSImage imageWithSystemSymbolName:@"arrow.down.circle" accessibilityDescription:nil];
        [menu addItem:u];
    }
    NSMenuItem *restart = [[NSMenuItem alloc] initWithTitle:@"Restart" action:@selector(restart) keyEquivalent:@""];
    restart.target = self;
    NSString *reason = mb_restart_reason();
    if (reason) { // pending: orange icon, the reason below
        NSImageSymbolConfiguration *orange = [NSImageSymbolConfiguration configurationWithHierarchicalColor:NSColor.systemOrangeColor];
        restart.image = [[NSImage imageWithSystemSymbolName:@"arrow.clockwise.circle.fill" accessibilityDescription:@"Restart needed"]
            imageWithSymbolConfiguration:orange];
        restart.subtitle = [reason stringByAppendingString:@" – restart to apply"];
    } else {
        restart.image = [NSImage imageWithSystemSymbolName:@"arrow.clockwise" accessibilityDescription:nil];
    }
    [menu addItem:restart];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"];
    quit.target = NSApp;
    [menu addItem:quit];
    return menu;
}

- (void)installUpdate {
    dispatch_async(dispatch_get_main_queue(), ^{ mb_update_install(); }); // after the menu has closed
}

- (void)restart {
    dispatch_async(dispatch_get_main_queue(), ^{ mb_restart(); }); // after the menu has closed
}

// ---------- Advanced Settings window ----------
// Modules (optional components, on/off for the next launch – the menu bar stats and hiding of
// icons are the core and always loaded) and the settings of the loaded modules.

static const CGFloat kAdvWidth = 480, kAdvLabel = 150, kAdvListW = 170;

- (void)showAdvanced {
    if (!_advanced) {
        _advanced = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, kAdvListW + kAdvWidth, 400)
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                          NSWindowStyleMaskFullSizeContentView
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
        _advanced.title = @"Advanced Settings";
        _advanced.titlebarAppearsTransparent = YES;
        _advanced.releasedWhenClosed = NO;
        _advanced.hidesOnDeactivate = NO;
        _advanced.delegate = self;
        _advPage = @"Modules";
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(advancedChanged)
                                                   name:kDockSettingsNotification
                                                 object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(advancedChanged)
                                                   name:kAdvancedSettingsChanged
                                                 object:nil];
    }
    [self buildAdvanced];
    if (!_advanced.isVisible) [_advanced center];
    [NSApp activateIgnoringOtherApps:YES];
    [_advanced makeKeyAndOrderFront:nil];
}

// File manager / shortcut changed (also via the recorder): show the new values.
- (void)advancedChanged {
    if (_advanced.isVisible) [self buildAdvanced];
}

// Collects the pages (every section() starts one), then shows the list on the left and the
// selected page on the right. The window is as tall as the tallest page, so it doesn't jump.
- (void)buildAdvanced {
    _advPages = [NSMutableArray array];
    __weak TBController *weakSelf = self;
    SettingsSection section = ^(NSString *title) { [weakSelf advSection:title]; };
    SettingsRow row = ^(NSString *title, NSView *control, NSString *tip) { [weakSelf advRow:title control:control tip:tip]; };

    section(@"Modules");
    NSString *keys[4] = {kModuleDockKey, kModuleCalendarKey, kModuleTimerKey, kModuleNotesKey};
    NSString *names[4] = {@"Dock", @"Calendar", @"Timer & Alarm", @"Notes"};
    NSString *tips[4] = {@"Custom dock / Linux taskbar instead of the macOS Dock",
                         @"Weekday and date in the menu bar, calendar with CalDAV (Nextcloud …)",
                         @"Timers and alarms that wake the Mac from sleep",
                         @"Notes in the menu bar"};
    for (int i = 0; i < 4; i++) {
        NSSwitch *sw = [self switchFor:keys[i] action:@selector(moduleSwitched:) tag:i];
        sw.identifier = keys[i];
        row(names[i], sw, tips[i]);
    }
    [self advNote:@"Turning a module on or off takes effect after a restart."];
    NSString *reason = mb_restart_reason();
    if (reason) { // pending: say why, with the button right here
        NSTextField *t = [NSTextField labelWithString:[reason stringByAppendingString:@" – restart to apply"]];
        t.textColor = NSColor.systemOrangeColor;
        t.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        NSButton *b = [NSButton buttonWithTitle:@"Restart Now" target:self action:@selector(restart)];
        NSStackView *v = [NSStackView stackViewWithViews:@[ b, t ]];
        v.spacing = 8;
        row(@"", v, nil);
    }

    section(@"Menu Bar");
    row(@"RAM in",
        [self segments:@[ @"%", @"GB" ] selected:[NSUserDefaults.standardUserDefaults boolForKey:kRamGBKey] ? 1 : 0 action:@selector(ramUnitChosen:)],
        @"RAM display in the menu bar: percentage or gigabytes used");
    row(@"Top apps", [self topAppsControl], @"How many apps the RAM and energy menus list (3–20)");
    row(@"⌘ shows hidden", [self switchFor:kPeekKey action:@selector(peekSwitched:) tag:0],
        @"Collapsed menu bar: holding ⌘ shows the hidden icons, so you can ⌘-drag icons in and out of the hidden part");
    row(@"Energy over", [self energyWindowControl],
        @"The energy menu shows each app's share of the energy over this time, in half minutes (0.5 – 60 min): type "
        @"a value (1.5 or 1:30) or use the arrows. The app keeps the counters as it goes, so the menu shows the "
        @"whole time right away. Default: 1 min");

    if (module_enabled(kModuleDockKey)) {
        section(@"Dock");
        NSUserDefaults *dd = NSUserDefaults.standardUserDefaults;
        NSArray *positions = @[ @"bottom", @"left", @"right" ];
        NSUInteger posIndex = [positions indexOfObject:[dd stringForKey:kDockPositionKey] ?: @"bottom"];
        row(@"Position", // segments in screen order: Left · Bottom · Right
            [self segments:@[ @"Left", @"Bottom", @"Right" ] selected:posIndex == 1 ? 0 : posIndex == 2 ? 2 : 1 action:@selector(positionChosen:)],
            @"Which screen edge the dock appears on");
        row(@"Mode",
            [self segments:@[ @"Dock", @"Linux" ] selected:[[dd stringForKey:kDockModeKey] isEqualToString:@"linux"] ? 1 : 0 action:@selector(modeChosen:)],
            @"Linux: taskbar across the whole screen edge – running apps with names, clock on the right");
        row(@"Show",
            [self segments:@[ @"Auto", @"Always" ] selected:[[dd stringForKey:kDockVisibilityKey] isEqualToString:@"always"] ? 1 : 0 action:@selector(visibilityChosen:)],
            @"Auto: appears at the screen edge or with the shortcut, hides after a selection · Always: visible on every screen all the time");
        row(@"Theme",
            [self segments:@[ @"Default", @"Terminal" ] selected:[[dd stringForKey:kDockThemeKey] isEqualToString:@"terminal"] ? 1 : 0 action:@selector(themeChosen:)],
            @"Default: plain · Terminal: green phosphor monitor");
        NSInteger size = [dd integerForKey:kDockIconSizeKey]; // 0 = not set
        row(@"Icon size",
            [self segments:@[ @"1", @"2", @"3", @"4", @"5" ]
                  selected:(size >= 1 && size <= 5 ? size : kDockIconSizeDefault) - 1
                    action:@selector(iconSizeChosen:)],
            @"Size of the icons in the dock and in the Linux taskbar: 1 = small, 2 = default, 5 = largest. "
            @"If the icons don't fit on the screen, they are shown smaller");
        row(@"File manager", [self fileManagerPopup], @"Always first in the dock and opens the folders from the dock");
        row(@"Shortcut", [self shortcutPopup], @"Toggles the dock between “always show” and “automatically hide”");
        row(@"Icons per app",
            [self segments:@[ @"1", @"2", @"3", @"4", @"5" ]
                  selected:MIN(5, MAX(1, [dd integerForKey:kDockIconsPerAppKey])) - 1
                    action:@selector(iconsPerAppChosen:)],
            @"For apps running several times (e.g. two Firefox profiles): 1 = one icon with the windows of all "
            @"instances. More: each instance gets its own icon, the last icon collects all remaining ones");
        NSColorWell *tint = [NSColorWell colorWellWithStyle:NSColorWellStyleMinimal];
        tint.color = hexColor([dd stringForKey:kDockTintKey]) ?: hexColor(kDockTintDefault);
        tint.target = self;
        tint.action = @selector(dockTintChosen:);
        [tint.widthAnchor constraintEqualToConstant:44].active = YES;
        [tint.heightAnchor constraintEqualToConstant:22].active = YES;
        row(@"Color filter", tint,
            @"With more than one icon per app: the second and further icons are tinted with this color, each one stronger");
        NSString *clock = [NSUserDefaults.standardUserDefaults stringForKey:kDockClockKey];
        row(@"Clock (Linux)",
            [self segments:@[ @"Time & Date", @"Time", @"Off" ]
                  selected:[clock isEqualToString:@"time"] ? 1 : [clock isEqualToString:@"off"] ? 2 : 0
                    action:@selector(dockClockChosen:)],
            @"Clock at the right end of the Linux taskbar (dock at the bottom): time and date, only the time, or none");
    }
    clock_add_settings(section, row);
    notes_add_settings(section, row);

    section(@"Device Batteries");
    NSString *devMode = [NSUserDefaults.standardUserDefaults stringForKey:kDevBatteriesKey] ?: @"all";
    row(@"In energy menu",
        [self segments:@[ @"Off", @"All", @"Below" ]
              selected:[devMode isEqualToString:@"off"] ? 0 : [devMode isEqualToString:@"below"] ? 2 : 1
                action:@selector(devModeChosen:)],
        @"Battery levels of connected devices (Bluetooth headphones, mouse, keyboard …) above the app list, lowest "
        @"first. Below: only devices under the value set here");
    row(@"Below", [self devThresholdControl], @"Limit for “Below” and for the notification (1–99 %). Default: 20 %");
    row(@"Notify", [self switchFor:kDevNotifyKey action:@selector(devNotifySwitched:) tag:0],
        @"A macOS notification when a device drops below the limit – also with the list turned off. Checked every 5 "
        @"minutes; once per device until it was charged");
    NSSwitch *nag = [self switchFor:kDevNagKey action:@selector(devNagSwitched:) tag:0];
    nag.enabled = [NSUserDefaults.standardUserDefaults boolForKey:kDevNotifyKey];
    row(@"Nag mode", nag,
        @"With Notify on: a notification every 5 minutes as long as a device is below the limit, not only the "
        @"first time it drops below");
    [self advNote:@"Shows devices that tell macOS their battery level. macOS asks once for Bluetooth access."];

    mb_update_add_settings(section, row);
    mb_backup_add_settings(section, row);

    section(@"About the Values");
    _valuesText = [self advText:[self valuesExplanation]];
    _advStack = nil;

    // Left: list of pages.
    if (!_advList) {
        _advList = [NSTableView new];
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"page"];
        [_advList addTableColumn:col];
        _advList.headerView = nil;
        _advList.style = NSTableViewStyleSourceList;
        _advList.rowHeight = 28;
        _advList.dataSource = self;
        _advList.delegate = self;
    }
    NSScrollView *listScroll = [NSScrollView new];
    listScroll.documentView = _advList;
    listScroll.drawsBackground = NO;
    listScroll.hasVerticalScroller = NO;
    listScroll.translatesAutoresizingMaskIntoConstraints = NO;
    NSVisualEffectView *sidebar = [NSVisualEffectView new];
    sidebar.material = NSVisualEffectMaterialSidebar;
    sidebar.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    sidebar.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebar addSubview:listScroll];

    _advDetail = [NSView new];
    _advDetail.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *content = [NSView new];
    [content addSubview:sidebar];
    [content addSubview:_advDetail];

    CGFloat height = 300;
    for (NSArray *page in _advPages) { // measure each page at its real width
        NSStackView *st = page[1];
        st.translatesAutoresizingMaskIntoConstraints = NO;
        NSLayoutConstraint *w = [st.widthAnchor constraintEqualToConstant:kAdvWidth];
        w.active = YES;
        [st layoutSubtreeIfNeeded];
        height = MAX(height, st.fittingSize.height + 28); // 28: transparent title bar
        w.active = NO;
    }
    [NSLayoutConstraint activateConstraints:@[
        [sidebar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [sidebar.topAnchor constraintEqualToAnchor:content.topAnchor],
        [sidebar.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [sidebar.widthAnchor constraintEqualToConstant:kAdvListW],
        [listScroll.leadingAnchor constraintEqualToAnchor:sidebar.leadingAnchor],
        [listScroll.trailingAnchor constraintEqualToAnchor:sidebar.trailingAnchor],
        [listScroll.topAnchor constraintEqualToAnchor:sidebar.topAnchor constant:38],
        [listScroll.bottomAnchor constraintEqualToAnchor:sidebar.bottomAnchor],
        [_advDetail.leadingAnchor constraintEqualToAnchor:sidebar.trailingAnchor],
        [_advDetail.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [_advDetail.topAnchor constraintEqualToAnchor:content.topAnchor constant:28],
        [_advDetail.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [content.widthAnchor constraintEqualToConstant:kAdvListW + kAdvWidth],
        [content.heightAnchor constraintEqualToConstant:height],
    ]];
    NSRect old = _advanced.frame;
    _advanced.contentView = content;
    [_advList reloadData];
    NSUInteger sel = [self advPageIndex:_advPage];
    if (sel == NSNotFound) sel = 0;
    [_advList selectRowIndexes:[NSIndexSet indexSetWithIndex:sel] byExtendingSelection:NO];
    [self showAdvPage:sel];
    NSRect r = [_advanced frameRectForContentRect:NSMakeRect(0, 0, kAdvListW + kAdvWidth, height)];
    if (_advanced.isVisible) r.origin = NSMakePoint(old.origin.x, NSMaxY(old) - r.size.height); // keep the top edge
    [_advanced setFrame:r display:YES];
}

- (NSUInteger)advPageIndex:(NSString *)title {
    for (NSUInteger i = 0; i < _advPages.count; i++)
        if ([_advPages[i][0] isEqualToString:title]) return i;
    return NSNotFound;
}

- (void)showAdvPage:(NSUInteger)i {
    if (i >= _advPages.count) return;
    _advPage = _advPages[i][0];
    for (NSView *v in [_advDetail.subviews copy]) [v removeFromSuperview];
    NSStackView *st = _advPages[i][1];
    [_advDetail addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.leadingAnchor constraintEqualToAnchor:_advDetail.leadingAnchor],
        [st.trailingAnchor constraintEqualToAnchor:_advDetail.trailingAnchor],
        [st.topAnchor constraintEqualToAnchor:_advDetail.topAnchor],
    ]];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)_advPages.count; }

- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)c row:(NSInteger)row {
    static NSDictionary<NSString *, NSString *> *icons;
    if (!icons)
        icons = @{@"Modules" : @"square.grid.2x2", @"Menu Bar" : @"menubar.rectangle", @"Dock" : @"dock.rectangle",
                  @"Calendar" : @"calendar", @"Date" : @"textformat", @"Timer & Alarm" : @"timer", @"Notes" : @"note.text",
                  @"About the Values" : @"info.circle", @"Updates" : @"arrow.down.circle",
                  @"Device Batteries" : @"battery.50percent", @"Backup" : @"externaldrive"};
    NSTableCellView *cell = [t makeViewWithIdentifier:@"cell" owner:self];
    if (!cell) {
        cell = [NSTableCellView new];
        cell.identifier = @"cell";
        NSImageView *iv = [NSImageView new];
        NSTextField *tf = [NSTextField labelWithString:@""];
        iv.translatesAutoresizingMaskIntoConstraints = tf.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:iv];
        [cell addSubview:tf];
        cell.imageView = iv;
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [iv.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
            [iv.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [iv.widthAnchor constraintEqualToConstant:18],
            [tf.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:6],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    NSString *title = _advPages[row][0];
    cell.textField.stringValue = title;
    cell.imageView.image = [NSImage imageWithSystemSymbolName:icons[title] ?: @"gearshape" accessibilityDescription:nil];
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *)n {
    if (_advList.selectedRow >= 0) [self showAdvPage:(NSUInteger)_advList.selectedRow];
}

- (NSStackView *)newAdvPage {
    NSStackView *stack = [NSStackView stackViewWithViews:@[]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 6;
    stack.edgeInsets = NSEdgeInsetsMake(12, 20, 20, 20);
    return stack;
}

- (void)advSection:(NSString *)title {
    _advStack = [self newAdvPage];
    [_advPages addObject:@[ title, _advStack ]];
    NSTextField *t = [NSTextField labelWithString:title];
    t.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    [_advStack addArrangedSubview:t];
    [_advStack setCustomSpacing:14 afterView:t];
}

// Energy window: minutes typed freely (rounded to half minutes) or stepped by half minutes.
- (NSView *)energyWindowControl {
    NSTextField *field = [NSTextField textFieldWithString:[NSString stringWithFormat:@"%g", energyWindow() / 60]];
    field.alignment = NSTextAlignmentRight;
    field.target = self;
    field.action = @selector(energyWindowTyped:);
    field.toolTip = @"Minutes, e.g. 1.5 or 1:30 (0.5 – 60)";
    [field.widthAnchor constraintEqualToConstant:56].active = YES;
    NSStepper *st = [NSStepper new];
    st.minValue = 30;
    st.maxValue = kEnergyWindowMax;
    st.increment = 30;
    st.doubleValue = energyWindow();
    st.valueWraps = NO;
    st.target = self;
    st.action = @selector(energyWindowStepped:);
    objc_setAssociatedObject(st, "field", field, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(field, "stepper", st, OBJC_ASSOCIATION_ASSIGN);
    NSStackView *box = [NSStackView stackViewWithViews:@[ field, st, [NSTextField labelWithString:@"min"] ]];
    box.spacing = 4;
    return box;
}

// “2”, “1.5”, “1,5” = minutes, “1:30” = minutes:seconds; rounded to half minutes, 0.5 – 60.
- (void)energyWindowTyped:(NSTextField *)sender {
    NSString *t = [sender.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    t = [t stringByReplacingOccurrencesOfString:@"," withString:@"."];
    double secs;
    NSArray *parts = [t componentsSeparatedByString:@":"];
    if (parts.count == 2) secs = [parts[0] doubleValue] * 60 + [parts[1] doubleValue];
    else secs = t.doubleValue * 60;
    if (!(secs > 0)) secs = energyWindow(); // nonsense: keep the old value
    secs = MIN(kEnergyWindowMax, MAX(30, round(secs / 30) * 30));
    NSStepper *st = objc_getAssociatedObject(sender, "stepper");
    st.doubleValue = secs;
    [self energyWindowStepped:st];
}

- (void)energyWindowStepped:(NSStepper *)sender {
    [NSUserDefaults.standardUserDefaults setDouble:sender.doubleValue forKey:kEnergyWindowKey];
    NSTextField *field = objc_getAssociatedObject(sender, "field");
    field.stringValue = [NSString stringWithFormat:@"%g", sender.doubleValue / 60];
    [self updateValuesText];
}

- (void)devModeChosen:(NSSegmentedControl *)sender {
    NSArray *modes = @[ @"off", @"all", @"below" ];
    [NSUserDefaults.standardUserDefaults setObject:modes[(NSUInteger)MAX(0, sender.selectedSegment)] forKey:kDevBatteriesKey];
}

- (void)devNotifySwitched:(NSSwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.state == NSControlStateValueOn forKey:kDevNotifyKey];
    devices_update_notify();
    [self advancedChanged]; // Nag mode follows Notify
}

- (void)devNagSwitched:(NSSwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.state == NSControlStateValueOn forKey:kDevNagKey];
}

// Percent: typed, or arrows in steps of 5.
- (NSView *)devThresholdControl {
    NSTextField *field = [NSTextField textFieldWithString:[NSString stringWithFormat:@"%d", devices_threshold()]];
    field.alignment = NSTextAlignmentRight;
    field.target = self;
    field.action = @selector(devThresholdTyped:);
    [field.widthAnchor constraintEqualToConstant:44].active = YES;
    NSStepper *st = [NSStepper new];
    st.minValue = 5;
    st.maxValue = 95;
    st.increment = 5;
    st.integerValue = devices_threshold();
    st.target = self;
    st.action = @selector(devThresholdStepped:);
    objc_setAssociatedObject(st, "field", field, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(field, "stepper", st, OBJC_ASSOCIATION_ASSIGN);
    NSStackView *box = [NSStackView stackViewWithViews:@[ field, st, [NSTextField labelWithString:@"%"] ]];
    box.spacing = 4;
    return box;
}

- (void)setDevThreshold:(NSInteger)v field:(NSTextField *)f stepper:(NSStepper *)st {
    v = MIN(99, MAX(1, v));
    [NSUserDefaults.standardUserDefaults setInteger:v forKey:kDevBelowKey];
    f.integerValue = v;
    st.integerValue = v;
}
- (void)devThresholdTyped:(NSTextField *)f {
    [self setDevThreshold:f.integerValue ?: devices_threshold() field:f stepper:objc_getAssociatedObject(f, "stepper")];
}
- (void)devThresholdStepped:(NSStepper *)st {
    [self setDevThreshold:st.integerValue field:objc_getAssociatedObject(st, "field") stepper:st];
}

- (void)peekSwitched:(NSSwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.state == NSControlStateValueOn forKey:kPeekKey];
    [self updateToggleTip];
    [self updateFlagsMonitor];
}

// Holding ⌘ shows the hidden icons, so icons can be ⌘-dragged into (or out of) the hidden part.
// Watches the modifier keys only while that is turned on. Global: keys going to other apps;
// local: while this app is active (e.g. a settings window).
- (void)updateFlagsMonitor {
    BOOL want = [NSUserDefaults.standardUserDefaults boolForKey:kPeekKey];
    if (want == (_flagsMonitor != nil)) return;
    if (!want) {
        [NSEvent removeMonitor:_flagsMonitor];
        [NSEvent removeMonitor:_localFlagsMonitor];
        _flagsMonitor = _localFlagsMonitor = nil;
        if (_peeking) [self endPeek];
        return;
    }
    __weak TBController *weakSelf = self;
    _flagsMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged
                                                           handler:^(NSEvent *e) { [weakSelf flagsChanged:e]; }];
    _localFlagsMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged
                                                               handler:^NSEvent *(NSEvent *e) {
                                                                 [weakSelf flagsChanged:e];
                                                                 return e;
                                                               }];
}

- (void)updateToggleTip {
    self.toggle.button.toolTip = [NSUserDefaults.standardUserDefaults boolForKey:kPeekKey]
                                     ? @"Show/hide the icons left of here · Hold ⌘ to show them and ⌘-drag icons in · Right-click: Settings"
                                     : @"Show/hide the icons left of here · Right-click: Settings";
}

// ---------- About the Values ----------
// Explains how exact the values are and how the energy shares come about, for people who
// don't care how computers work. Keep it in line with topbar.go (hysteresis, intervals),
// metrics.c and procs.m; the numbers that are settings are filled in here.

- (NSAttributedString *)valuesExplanation {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *window = formatMinutes(energyWindow());
    BOOL live = [d boolForKey:kLiveModeKey];
    NSFont *body = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    NSFont *head = [NSFont systemFontOfSize:NSFont.systemFontSize weight:NSFontWeightSemibold];
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.paragraphSpacing = 6;
    NSMutableAttributedString *s = [NSMutableAttributedString new];
    NSMutableParagraphStyle *hs = [ps mutableCopy];
    hs.paragraphSpacingBefore = 8;
    void (^h)(NSString *) = ^(NSString *t) {
      [s appendAttributedString:[[NSAttributedString alloc] initWithString:[t stringByAppendingString:@"\n"]
                                                                attributes:@{NSFontAttributeName : head, NSParagraphStyleAttributeName : s.length ? hs : ps,
                                                                             NSForegroundColorAttributeName : NSColor.labelColor}]];
    };
    void (^p)(NSString *) = ^(NSString *t) {
      [s appendAttributedString:[[NSAttributedString alloc] initWithString:[t stringByAppendingString:@"\n"]
                                                                attributes:@{NSFontAttributeName : body, NSParagraphStyleAttributeName : ps,
                                                                             NSForegroundColorAttributeName : NSColor.labelColor}]];
    };

    h(@"Menu bar");
    p(live ? @"Live is on: the values are measured every second and shown exactly as measured."
           : @"The values are measured every 2 seconds. To save energy, the menu bar only changes when a value has "
             @"moved noticeably – CPU and GPU by 2 percentage points, RAM by 2 (from 70 %: 1), the watts by 0.5 W "
             @"(from 10 W: 1 W) – and after one minute at the latest. So a value can be off by that much for up "
             @"to a minute. Turn on Live (Settings) or open a menu to see every measurement as it is.");
    p(@"CPU: how busy the processor was, on average since the last measurement. GPU: how busy the graphics chip "
      @"is, as its driver reports it. Both are rounded to whole percent.");
    p(@"RAM: memory in use, counted like Activity Monitor's “Memory Used”: apps, what the system needs itself, and "
      @"compressed memory. Files macOS only keeps in memory to be faster don't count – that memory is freed "
      @"as soon as an app needs it.");
    p(@"Watts: what the whole Mac draws right now – chip, display, SSD, Wi-Fi, everything – as its own power "
      @"sensor reports it. It moves a lot, because even opening a window costs power for a moment.");
    p(@"Battery Wh: the energy left in the battery. The battery's own figure jumps under load, so the app smooths "
      @"it and only shows a change of 0.6 Wh or more.");
    p(@"Temperatures and fans: straight from the Mac's sensors; “avg” is the average of all CPU (GPU) sensors, "
      @"“max” the hottest one.");

    h(@"Energy menu: how the shares are calculated");
    p(@"For every running program, macOS keeps a meter of how much energy its work on the processor has used – "
      @"like an electricity meter per program. For the graphics chip it only measures the total, plus how long "
      @"each program used the chip; the app divides the graphics energy by that time.");
    double step = procs_history_step(energyWindow());
    NSString *every = step <= 10 ? @"10 seconds" : formatMinutes(step);
    p([NSString stringWithFormat:@"Every %@ the app notes all meter readings. When you open the menu, it "
                                 @"compares the readings now with those from %@ ago: what an app used in between, "
                                 @"divided by what all apps used together, is its share. The shares (with "
                                 @"“Other apps”) add up to 100 %%.", every, window]);
    p([NSString stringWithFormat:@"The time is %@ (Energy over), give or take %@. Right after the app "
                                 @"starts there are fewer readings – the title then counts up the time measured so "
                                 @"far (“last 40 s”, “last 1:10”) until the whole %@ is there.",
                                 window, formatSpan(step / 2), window]);
    p(@"Only processor and graphics chip count. Display, Wi-Fi, SSD and memory belong to no app, so the shares are "
      @"not shares of the watts in the menu bar.");
    p(@"Helpers that belong to an app (web content, background parts) are added to that app; one with its "
      @"own Dock icon counts on its own, even if another app started it (a game in CrossOver, together with the Wine processes it needs). Programs started "
      @"within the time count from their start.");
    p([NSString stringWithFormat:@"An app you close stays in the list, marked “(closed)”, until the time shown no longer "
                                 @"includes it – otherwise the shares of all others would jump. Its last reading before the "
                                 @"end counts, so up to %@ of its use can be missing. If you open it again, "
                                 @"both runs count as one.", every]);

    h(@"Device batteries");
    p(@"The battery levels are what each device tells macOS – often only in steps of 5 or 10 %. The list is read "
      @"when you open the energy menu; for the notification the app checks every 5 minutes. Headphones show both "
      @"earbuds and the case; the lower earbud decides the order, the case doesn't count as low.");

    h(@"RAM menu");
    p(@"The memory each app uses right now, its helpers included – the same as the “Memory” column in "
      @"Activity Monitor.");
    [s deleteCharactersInRange:NSMakeRange(s.length - 1, 1)];
    return s;
}

// Scrollable text, so a long explanation doesn't make the window taller than the other pages.
- (NSTextView *)advText:(NSAttributedString *)text {
    NSScrollView *sv = [NSTextView scrollableTextView];
    NSTextView *tv = sv.documentView;
    tv.editable = NO;
    tv.drawsBackground = NO;
    tv.textContainerInset = NSMakeSize(0, 2);
    [tv.textStorage setAttributedString:text];
    sv.drawsBackground = NO;
    sv.borderType = NSNoBorder;
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [sv.widthAnchor constraintEqualToConstant:kAdvWidth - 40],
        [sv.heightAnchor constraintEqualToConstant:330],
    ]];
    [_advStack addArrangedSubview:sv];
    return tv;
}

- (void)updateValuesText {
    if (_valuesText) [_valuesText.textStorage setAttributedString:[self valuesExplanation]];
}

- (NSView *)topAppsControl {
    NSInteger n = (NSInteger)topApps();
    NSTextField *field = [NSTextField labelWithString:[NSString stringWithFormat:@"%ld", (long)n]];
    field.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.systemFontSize weight:NSFontWeightRegular];
    NSStepper *st = [NSStepper new];
    st.minValue = kTopAppsMin;
    st.maxValue = kTopAppsMax;
    st.integerValue = n;
    st.valueWraps = NO;
    st.target = self;
    st.action = @selector(topAppsStepped:);
    objc_setAssociatedObject(st, "field", field, OBJC_ASSOCIATION_ASSIGN);
    NSStackView *box = [NSStackView stackViewWithViews:@[ field, st ]];
    box.spacing = 6;
    return box;
}

- (void)topAppsStepped:(NSStepper *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.integerValue forKey:kTopAppsKey];
    NSTextField *field = objc_getAssociatedObject(sender, "field");
    field.stringValue = [NSString stringWithFormat:@"%ld", (long)sender.integerValue];
}

- (void)advRow:(NSString *)title control:(NSView *)control tip:(NSString *)tip {
    NSView *row = [NSView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *label = [NSTextField labelWithString:title];
    label.alignment = NSTextAlignmentRight;
    label.translatesAutoresizingMaskIntoConstraints = control.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:label];
    [row addSubview:control];
    [NSLayoutConstraint activateConstraints:@[
        [row.widthAnchor constraintEqualToConstant:kAdvWidth - 40],
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [label.widthAnchor constraintEqualToConstant:kAdvLabel],
        [label.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor],
        [control.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:10],
        [control.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
        [control.topAnchor constraintEqualToAnchor:row.topAnchor constant:2],
        [control.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-2],
    ]];
    // Controls without text (switch, color well) have no usable baseline: center the label.
    BOOL noText = [control isKindOfClass:NSSwitch.class] || [control isKindOfClass:NSColorWell.class];
    (noText ? [label.centerYAnchor constraintEqualToAnchor:control.centerYAnchor]
            : [label.firstBaselineAnchor constraintEqualToAnchor:control.firstBaselineAnchor]).active = YES;
    row.toolTip = label.toolTip = control.toolTip = tip;
    [_advStack addArrangedSubview:row];
}

// Small grey text below the last row, aligned with the controls.
- (void)advNote:(NSString *)text {
    NSTextField *t = [NSTextField wrappingLabelWithString:text];
    t.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    t.textColor = NSColor.secondaryLabelColor;
    NSView *wrap = [NSView new];
    t.translatesAutoresizingMaskIntoConstraints = NO;
    [wrap addSubview:t];
    [NSLayoutConstraint activateConstraints:@[
        [wrap.widthAnchor constraintEqualToConstant:kAdvWidth - 40],
        [t.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor constant:kAdvLabel + 10],
        [t.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor],
        [t.topAnchor constraintEqualToAnchor:wrap.topAnchor],
        [t.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor],
    ]];
    [_advStack addArrangedSubview:wrap];
}

- (void)moduleSwitched:(NSSwitch *)sender {
    module_set_enabled(sender.identifier, sender.state == NSControlStateValueOn);
}


- (void)addStatsSettings:(NSMenu *)menu {
    [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"Menu Bar"]];
    [menu addItem:[self controlRow:@"Live"
                           control:[self switchFor:kLiveModeKey action:@selector(liveSwitched:) tag:0]
                           tooltip:@"Values every second, unsmoothed. Off: the display only changes after a small "
                                   @"difference, or after one minute at the latest – saves energy."]];
    NSString *tips[3] = {@"CPU and GPU usage · Menu: temperatures and fans",
                         @"Memory used · Menu: most memory-hungry apps",
                         @"Power draw in watts · Menu: battery and each app's share of the energy"};
    for (int i = 0; i < 3; i++)
        [menu addItem:[self controlRow:kShowNames[i]
                               control:[self switchFor:kShowKeys[i] action:@selector(showSwitched:) tag:i]
                               tooltip:[tips[i] stringByAppendingString:@" · Off: hidden and not measured"]]];
    [menu addItem:NSMenuItem.separatorItem];
}

// Menu row: label on the left, control on the right, explanation as tooltip.
- (NSMenuItem *)controlRow:(NSString *)title control:(NSView *)control tooltip:(NSString *)tip {
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 250, 28)];
    NSTextField *label = [NSTextField labelWithString:title];
    label.font = [NSFont menuFontOfSize:0];
    [label sizeToFit];
    [label setFrameOrigin:NSMakePoint(14, round((28 - label.frame.size.height) / 2))];
    if ([control isKindOfClass:NSControl.class]) [(NSControl *)control sizeToFit];
    NSSize cs = control.frame.size;
    control.frame = NSMakeRect(250 - 14 - cs.width, round((28 - cs.height) / 2), cs.width, cs.height);
    [row addSubview:label];
    [row addSubview:control];
    row.toolTip = label.toolTip = control.toolTip = tip;
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    it.view = row;
    return it;
}

- (NSMenuItem *)item:(NSString *)title action:(SEL)action object:(id)object checked:(BOOL)checked {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    it.target = self;
    it.representedObject = object;
    it.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
    return it;
}

- (void)liveSwitched:(NSSwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.state == NSControlStateValueOn forKey:kLiveModeKey];
    [self updateValuesText];
}

- (void)showSwitched:(NSSwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.state == NSControlStateValueOn forKey:kShowKeys[sender.tag]];
    [self applyVisibility];
}

- (void)hideStat:(NSMenuItem *)sender {
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kShowKeys[sender.tag]];
    [self applyVisibility];
}

- (void)ramUnitChosen:(NSSegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.selectedSegment == 1 forKey:kRamGBKey];
}

- (void)themeChosen:(NSSegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setObject:sender.selectedSegment == 1 ? @"terminal" : @"default" forKey:kDockThemeKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)dockClockChosen:(NSSegmentedControl *)sender {
    NSArray *values = @[ @"datetime", @"time", @"off" ];
    [NSUserDefaults.standardUserDefaults setObject:values[(NSUInteger)MAX(0, sender.selectedSegment)] forKey:kDockClockKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)iconSizeChosen:(NSSegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.selectedSegment + 1 forKey:kDockIconSizeKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)iconsPerAppChosen:(NSSegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.selectedSegment + 1 forKey:kDockIconsPerAppKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)dockTintChosen:(NSColorWell *)sender {
    if (sender.color.alphaComponent <= 0) { // “Clear color” in the picker: back to the default
        sender.color = hexColor(kDockTintDefault);
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kDockTintKey];
    } else {
        [NSUserDefaults.standardUserDefaults setObject:colorHex(sender.color) forKey:kDockTintKey];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:kDockTintNotification object:nil];
}

- (void)visibilityChosen:(NSSegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setObject:sender.selectedSegment == 1 ? @"always" : @"auto" forKey:kDockVisibilityKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)modeChosen:(NSSegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setObject:sender.selectedSegment == 1 ? @"linux" : @"dock" forKey:kDockModeKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)positionChosen:(NSSegmentedControl *)sender {
    NSArray *values = @[ @"left", @"bottom", @"right" ];
    [NSUserDefaults.standardUserDefaults setObject:values[sender.selectedSegment] forKey:kDockPositionKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

// ---------- File manager ----------

// Like dock_file_manager_path() in the dock: setting, else Dorian, else Finder.
static NSString *currentFileManager(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *p = [NSUserDefaults.standardUserDefaults stringForKey:kFileManagerKey];
    if (p.length && [fm fileExistsAtPath:p]) return p.stringByStandardizingPath;
    if ([fm fileExistsAtPath:@"/Applications/Dorian.app"]) return @"/Applications/Dorian.app";
    return @"/System/Library/CoreServices/Finder.app";
}

static NSString *appName(NSString *path) {
    return [NSFileManager.defaultManager displayNameAtPath:path].stringByDeletingPathExtension;
}

- (NSPopUpButton *)fileManagerPopup {
    NSString *current = currentFileManager();
    NSMutableArray<NSString *> *apps = [NSMutableArray arrayWithObject:@"/System/Library/CoreServices/Finder.app"];
    for (NSString *name in @[ @"Dorian", @"ForkLift", @"Path Finder", @"Commander One", @"Marta", @"QSpace Pro", @"Nimble Commander" ]) {
        NSString *p = [NSString stringWithFormat:@"/Applications/%@.app", name];
        if ([NSFileManager.defaultManager fileExistsAtPath:p]) [apps addObject:p];
    }
    if (![apps containsObject:current]) [apps addObject:current];
    NSPopUpButton *b = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    for (NSString *p in apps) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:appName(p) action:nil keyEquivalent:@""];
        it.representedObject = p;
        NSImage *icon = [NSWorkspace.sharedWorkspace iconForFile:p];
        icon.size = NSMakeSize(16, 16);
        it.image = icon;
        [b.menu addItem:it];
        if ([p isEqualToString:current]) [b selectItem:it];
    }
    [b.menu addItem:NSMenuItem.separatorItem];
    [b.menu addItem:[[NSMenuItem alloc] initWithTitle:@"Choose Other App…" action:nil keyEquivalent:@""]];
    b.target = self;
    b.action = @selector(fileManagerPicked:);
    return b;
}

- (void)fileManagerPicked:(NSPopUpButton *)sender {
    NSString *p = sender.selectedItem.representedObject;
    if (p) [self setFileManager:p];
    else [self chooseFileManager:nil];
    [self buildAdvanced]; // show the current choice (also after cancelling)
}

- (void)setFileManager:(NSString *)path {
    [NSUserDefaults.standardUserDefaults setObject:path forKey:kFileManagerKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)chooseFileManager:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
    panel.allowedContentTypes = @[ UTTypeApplicationBundle ];
    panel.message = @"Choose a file manager for the dock";
    [NSApp activateIgnoringOtherApps:YES];
    if ([panel runModal] == NSModalResponseOK && panel.URL) [self setFileManager:panel.URL.path];
}

// ---------- Shortcut for “always show dock” ----------
// Value (read by the dock): cmd | opt | ctrl | shift = double-tap, off,
// or combo:<keyCode>:<NSEventModifierFlags>:<display>.

- (NSPopUpButton *)shortcutPopup {
    NSString *current = [NSUserDefaults.standardUserDefaults stringForKey:kToggleKeyKey] ?: @"cmd";
    NSPopUpButton *b = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    NSArray *parts = [current componentsSeparatedByString:@":"];
    NSMutableArray *entries = [NSMutableArray array];
    if (parts.count >= 4 && [parts[0] isEqualToString:@"combo"]) [entries addObject:@[ current, parts[3] ]];
    [entries addObjectsFromArray:@[ @[ @"cmd", @"Double-Tap ⌘" ], @[ @"opt", @"Double-Tap ⌥" ], @[ @"ctrl", @"Double-Tap ⌃" ],
                                    @[ @"shift", @"Double-Tap ⇧" ], @[ @"off", @"Off" ] ]];
    for (NSArray *e in entries) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:e[1] action:nil keyEquivalent:@""];
        it.representedObject = e[0];
        [b.menu addItem:it];
        if ([e[0] isEqualToString:current]) [b selectItem:it];
    }
    [b.menu addItem:NSMenuItem.separatorItem];
    [b.menu addItem:[[NSMenuItem alloc] initWithTitle:@"Record Shortcut…" action:nil keyEquivalent:@""]];
    b.target = self;
    b.action = @selector(shortcutPicked:);
    return b;
}

- (void)shortcutPicked:(NSPopUpButton *)sender {
    NSString *v = sender.selectedItem.representedObject;
    if (v) [self setShortcut:v];
    else {
        [self buildAdvanced]; // back to the current value until a new one is recorded
        [self recordShortcut:nil];
    }
}

- (void)setShortcut:(NSString *)value {
    [NSUserDefaults.standardUserDefaults setObject:value forKey:kToggleKeyKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

static NSString *keyName(NSEvent *e) {
    switch (e.keyCode) {
    case 49: return @"Space";
    case 36: return @"↩";
    case 48: return @"⇥";
    case 51: return @"⌫";
    case 53: return @"⎋";
    case 123: return @"←";
    case 124: return @"→";
    case 125: return @"↓";
    case 126: return @"↑";
    }
    NSString *c = e.charactersIgnoringModifiers;
    if (c.length == 1 && [c characterAtIndex:0] >= NSF1FunctionKey && [c characterAtIndex:0] <= NSF20FunctionKey)
        return [NSString stringWithFormat:@"F%d", [c characterAtIndex:0] - NSF1FunctionKey + 1];
    return c.uppercaseString;
}

// Small window that records the next key combination (Esc cancels).
- (void)recordShortcut:(id)sender {
    if (_recorder) return;
    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 320, 96)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    p.title = @"Dock Shortcut";
    p.releasedWhenClosed = NO;
    p.level = NSFloatingWindowLevel;
    p.delegate = self;
    NSTextField *t = [NSTextField wrappingLabelWithString:@"Press a new key combination…\n"
                                                          @"with ⌘, ⌥ or ⌃ · Esc cancels"];
    t.alignment = NSTextAlignmentCenter;
    t.frame = NSMakeRect(16, 22, 288, 52);
    [p.contentView addSubview:t];
    [p center];
    _recorder = p;
    __weak TBController *weakSelf = self;
    _recordMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                           handler:^NSEvent *(NSEvent *e) {
                                                             return [weakSelf recordKey:e] ? nil : e;
                                                           }];
    [NSApp activateIgnoringOtherApps:YES];
    [p makeKeyAndOrderFront:nil];
}

- (BOOL)recordKey:(NSEvent *)e {
    if (e.window != _recorder) return NO;
    NSEventModifierFlags f = e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                                NSEventModifierFlagControl | NSEventModifierFlagShift);
    if (e.keyCode == 53 && !f) {
        [_recorder close];
        return YES;
    }
    if (!(f & (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl))) {
        NSBeep();
        return YES;
    }
    NSString *mods = [NSString stringWithFormat:@"%@%@%@%@", (f & NSEventModifierFlagControl) ? @"⌃" : @"",
                                                (f & NSEventModifierFlagOption) ? @"⌥" : @"",
                                                (f & NSEventModifierFlagShift) ? @"⇧" : @"",
                                                (f & NSEventModifierFlagCommand) ? @"⌘" : @""];
    NSString *display = [[mods stringByAppendingString:keyName(e)] stringByReplacingOccurrencesOfString:@":" withString:@""];
    [self setShortcut:[NSString stringWithFormat:@"combo:%u:%lu:%@", e.keyCode, (unsigned long)f, display]];
    [_recorder close];
    return YES;
}

- (void)windowWillClose:(NSNotification *)n {
    if (n.object != _recorder) return;
    if (_recordMonitor) [NSEvent removeMonitor:_recordMonitor];
    _recordMonitor = nil;
    _recorder = nil;
}

- (NSMenuItem *)itemWithRow:(TBRow *)row {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    it.view = row;
    return it;
}

- (NSMenu *)buildMenu:(TBMenuKind)kind {
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    menu.delegate = self;
    menu.identifier = [NSString stringWithFormat:@"%ld", (long)kind];
    NSMutableArray<TBRow *> *rows = [NSMutableArray array];

    if (kind == TBMenuTemps) {
        [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"Temperatures"]];
        for (int i = 0; i < 5; i++) { // CPU, GPU, SSD, battery, fans
            TBRow *r = [[TBRow alloc] initApp:i == 4]; // fan row slightly taller for the switch
            if (i == 4) {
                _fanSwitch = [self segments:@[ @"Auto", @"Max" ] selected:0 action:@selector(fanSwitched:)];
                _fanSwitch.toolTip = @"Auto: macOS controls the fans · Max: full speed while the app is running";
                r.accessoryLeading = YES; // switch in front, speeds on the right
                r.accessory = _fanSwitch;
            }
            [menu addItem:[self itemWithRow:r]];
            [rows addObject:r];
        }
    } else {
        TBRow *head = [[TBRow alloc] initApp:NO];
        NSMenuItem *headItem = [self itemWithRow:head];
        if (kind == TBMenuPower)
            headItem.toolTip = @"AC: what the power adapter delivers (the Mac plus battery charging). "
                               @"The menu bar shows what the Mac itself uses.";
        [menu addItem:headItem];
        [rows addObject:head];
        [menu addItem:NSMenuItem.separatorItem];
        if (kind == TBMenuPower) [self addDeviceBatteries:menu];
        NSMenuItem *section = [NSMenuItem sectionHeaderWithTitle:kind == TBMenuPower ? [NSString stringWithFormat:@"App Energy · last %@", formatMinutes(energyWindow())]
                                                                                    : @"Most Memory-Hungry Apps"];
        if (kind == TBMenuPower) _energySection = section;
        if (kind == TBMenuPower)
            section.toolTip = @"Each app's share of the energy all apps use for CPU and GPU over the time shown "
                              @"(Advanced Settings → Energy over). Display, Wi-Fi, SSD and "
                              @"memory belong to no app and aren't included.";
        [menu addItem:section];
        __weak TBController *weakSelf = self;
        for (NSInteger i = 0; i < kTopAppsMax; i++) { // shown: topApps() (setting), the rest hidden
            TBRow *r = [[TBRow alloc] initApp:YES];
            r.onQuit = ^(pid_t pid) { [weakSelf quit:pid]; };
            [menu addItem:[self itemWithRow:r]];
            [rows addObject:r];
        }
        // The rest, so the list adds up (energy: to 100 %).
        TBRow *other = [[TBRow alloc] initApp:NO];
        other.label = @"Other apps";
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItem:[self itemWithRow:other]];
        if (kind == TBMenuPower) _otherRow = other;
        else {
            _otherMemRow = other;
            // macOS doesn't let a normal app read other users' processes (WindowServer, Spotlight, …);
            // together with the kernel (wired) this makes up the rest of “used”.
            _sysMemRow = [[TBRow alloc] initApp:NO];
            _sysMemRow.label = @"System";
            NSMenuItem *sys = [self itemWithRow:_sysMemRow];
            sys.toolTip = @"Kernel, macOS services and shared memory – the part of “used” no app accounts for";
            [menu addItem:sys];
        }
    }
    [_rows setObject:rows forKey:menu];

    // Remove this display from the menu bar (bring it back via right-click → Settings).
    [menu addItem:NSMenuItem.separatorItem];
    int index = kind == TBMenuTemps ? 0 : kind == TBMenuMemory ? 1 : 2;
    NSMenuItem *hide = [self item:[NSString stringWithFormat:@"Hide %@", kShowNames[index]]
                           action:@selector(hideStat:)
                           object:nil
                          checked:NO];
    hide.tag = index;
    hide.toolTip = @"Show again: right-click an icon → Settings";
    [menu addItem:hide];
    return menu;
}

// Device batteries above the app list: all connected devices, or only those below X %,
// lowest first. Read once when the menu opens (levels change slowly).
- (void)addDeviceBatteries:(NSMenu *)menu {
    NSString *mode = [NSUserDefaults.standardUserDefaults stringForKey:kDevBatteriesKey] ?: @"all";
    if ([mode isEqualToString:@"off"]) return;
    BOOL below = [mode isEqualToString:@"below"];
    int limit = devices_threshold();
    NSMutableArray<TBDevice *> *shown = [NSMutableArray array];
    for (TBDevice *d in devices_read())
        if (!below || d.percent < limit) [shown addObject:d];
    if (!shown.count) return;
    NSMenuItem *section = [NSMenuItem sectionHeaderWithTitle:below ? [NSString stringWithFormat:@"Device Batteries below %d %%", limit]
                                                                   : @"Device Batteries"];
    section.toolTip = @"Connected devices that report their battery, lowest first (Advanced Settings → Device Batteries)";
    [menu addItem:section];
    for (TBDevice *d in shown) {
        TBRow *r = [[TBRow alloc] initApp:NO];
        r.label = d.name;
        r.value = d.detail;
        [menu addItem:[self itemWithRow:r]];
    }
    [menu addItem:NSMenuItem.separatorItem];
}

// ---------- Menu content ----------

static NSString *formatShare(double part, double total) {
    if (total <= 0) return @"–";
    double p = part / total * 100;
    return p < 0.5 ? @"<1 %" : [NSString stringWithFormat:@"%.0f %%", p];
}

static NSString *formatTemp(double c) { return [NSString stringWithFormat:@"%.0f °C", c]; }

- (void)fillMenu:(NSMenu *)menu {
    NSArray<TBRow *> *rows = [_rows objectForKey:menu];
    TBMenuKind kind = menu.identifier.integerValue;
    TBMeasurement *ms = _last;
    if (kind == TBMenuTemps) {
        if (!ms.hasTemps) return; // the first measurement is on its way
        tb_temps t = ms.temps;
        NSMutableArray *fans = [NSMutableArray array];
        for (int i = 0; i < t.fanCount; i++)
            [fans addObject:t.fanRPM[i] < 1 ? @"off" : [NSString stringWithFormat:@"%.0f RPM", t.fanRPM[i]]];
        NSArray *entries = @[
            @[ @"CPU", t.cpuAvg < 0 ? @"" : [NSString stringWithFormat:@"avg %@ · max %@", formatTemp(t.cpuAvg), formatTemp(t.cpuMax)] ],
            @[ @"GPU", t.gpuAvg < 0 ? @"" : [NSString stringWithFormat:@"avg %@ · max %@", formatTemp(t.gpuAvg), formatTemp(t.gpuMax)] ],
            @[ @"SSD", t.ssd < 0 ? @"" : formatTemp(t.ssd) ],
            @[ @"Battery", t.battery < 0 ? @"" : formatTemp(t.battery) ],
            @[ @"Fans", [fans componentsJoinedByString:@" · "] ],
        ];
        _fanSwitch.selectedSegment = fan_is_max() ? 1 : 0;
        for (NSUInteger i = 0; i < rows.count; i++) {
            rows[i].label = entries[i][0];
            rows[i].value = entries[i][1];
            rows[i].enclosingMenuItem.hidden = [entries[i][1] length] == 0;
            rows[i].needsDisplay = YES;
        }
        return;
    }

    rows[0].label = kind == TBMenuPower ? ms.lines[1] : ms.lines[0];
    rows[0].needsDisplay = YES;
    TBProcSample *procs = ms.procs;
    TBProcSort sort = kind == TBMenuPower ? TBProcSortEnergy : TBProcSortMemory;
    BOOL waiting = !procs || (sort == TBProcSortEnergy && !procs.energyReady);
    if (kind == TBMenuPower)
        _energySection.title = procs.energyReady && procs.span < energyWindow() - 0.5
                                   ? [NSString stringWithFormat:@"App Energy · last %@", formatSpan(procs.span)]
                                                 : [NSString stringWithFormat:@"App Energy · last %@", formatMinutes(energyWindow())];
    NSArray<TBProc *> *top = waiting ? @[] : [procs top:sort count:topApps()];
    double apps = sort == TBProcSortEnergy ? procs.totalWatts : procs.totalMemory;
    for (NSUInteger i = 1; i < rows.count; i++) {
        TBRow *r = rows[i];
        TBProc *p = i - 1 < top.count ? top[i - 1] : nil;
        if (waiting && i == 1) { // energy needs two measurements
            r.pid = 0;
            r.icon = nil;
            r.label = @"Measuring…";
            r.value = @"";
            r.enclosingMenuItem.hidden = NO;
            r.needsDisplay = YES;
            continue;
        }
        r.enclosingMenuItem.hidden = p == nil;
        if (!p) continue;
        r.pid = p.pid;
        r.closed = p.closed;
        r.label = p.closed ? [p.name stringByAppendingString:@" (closed)"] : p.name;
        r.icon = p.icon;
        r.value = sort == TBProcSortEnergy
                      ? formatShare(p.watts, apps)
                      : [NSByteCountFormatter stringFromByteCount:(long long)p.memoryBytes
                                                       countStyle:NSByteCountFormatterCountStyleMemory];
        r.needsDisplay = YES;
    }
    double topSum = 0;
    for (TBProc *p in top) topSum += kind == TBMenuPower ? p.watts : p.memoryBytes;
    TBRow *other = kind == TBMenuPower ? _otherRow : _otherMemRow;
    other.value = kind == TBMenuPower
                      ? formatShare(MAX(apps - topSum, 0), apps)
                      : [NSByteCountFormatter stringFromByteCount:(long long)MAX(apps - topSum, 0)
                                                       countStyle:NSByteCountFormatterCountStyleMemory];
    other.enclosingMenuItem.hidden = waiting;
    other.needsDisplay = YES;
    if (kind != TBMenuPower) {
        // Same measurement as the header line, so top apps + other apps + System = used.
        double used = ms.metrics.ramUsedGB * 1024.0 * 1024 * 1024;
        _sysMemRow.value = [NSByteCountFormatter stringFromByteCount:(long long)MAX(used - apps, 0)
                                                          countStyle:NSByteCountFormatterCountStyleMemory];
        _sysMemRow.enclosingMenuItem.hidden = waiting || ms.metrics.ramUsedGB < 0;
        _sysMemRow.needsDisplay = YES;
    }
}

- (void)fanSwitched:(NSSegmentedControl *)sender {
    BOOL max = sender.selectedSegment == 1;
    if (max == fan_is_max()) return;
    // The password dialog may appear the first time – close the menu beforehand.
    if (max) [sender.enclosingMenuItem.menu cancelTracking];
    dispatch_async(dispatch_get_main_queue(), ^{
      fan_set_max(max, ^(BOOL ok) {
        if (!ok) NSBeep();
        self->_fanSwitch.selectedSegment = fan_is_max() ? 1 : 0;
      });
    });
}

- (void)quit:(pid_t)pid {
    procs_quit(pid);
    // Wait briefly until the app is gone, then measure again.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (self->_openMenu) topbarKick();
    });
}

// All menus are filled by measurement:, i.e. from the measurement the menu bar shows.
// Opening a menu triggers a measurement right away.
- (void)menuWillOpen:(NSMenu *)menu {
    _openMenu = menu;
    if (menu.identifier.integerValue == TBMenuPower) gBatteryUntil = INFINITY;
    gOpenKind = (int)menu.identifier.integerValue;
    [self fillMenu:menu]; // last values until the new measurement arrives (ms later)
    topbarKick();
}

- (void)menuDidClose:(NSMenu *)menu {
    if (_openMenu != menu) return;
    _openMenu = nil;
    gOpenKind = -1;
    if (menu.identifier.integerValue == TBMenuPower) gBatteryUntil = NSProcessInfo.processInfo.systemUptime + kKeepBaseline;
}

// ---------- Hiding ----------
// Collapsed, the invisible separator left of the arrow is 10,000 pt wide and pushes everything left
// of it off screen. The arrow draws the bar “│›”, so the two look like one item.

- (NSImage *)toggleImage:(BOOL)collapsed {
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:11 weight:NSFontWeightSemibold];
    NSImage *chevron = [[NSImage imageWithSystemSymbolName:collapsed ? @"chevron.left" : @"chevron.right"
                                  accessibilityDescription:@"Show/hide icons"] imageWithSymbolConfiguration:cfg];
    NSSize cs = chevron.size;
    NSImage *img = [NSImage imageWithSize:NSMakeSize(kToggleWidth, kHeight) flipped:NO drawingHandler:^BOOL(NSRect r) {
      CGFloat x = kToggleWidth - cs.width - 5;
      [chevron drawInRect:NSMakeRect(x, round((kHeight - cs.height) / 2), cs.width, cs.height)];
      if (!collapsed) { // the bar marks where the hidden part begins, right before the arrow
          [NSColor.blackColor setFill];
          NSRectFill(NSMakeRect(x - 4, 4, 1, kHeight - 8));
      }
      return YES;
    }];
    img.template = YES;
    return img;
}

// Safety check: if the separator is right of the arrow, the arrow itself would disappear.
- (BOOL)separatorIsLeftOfToggle {
    NSWindow *s = self.separator.button.window, *t = self.toggle.button.window;
    if (!s || !t) return NO;
    return NSMinX(s.frame) < NSMinX(t.frame);
}

- (void)applyCollapsed:(BOOL)collapsed {
    self.collapsed = collapsed;
    _peeking = NO;
    [self showCollapsed:collapsed];
    [NSUserDefaults.standardUserDefaults setBool:collapsed forKey:kCollapsedKey];
}

- (void)showCollapsed:(BOOL)collapsed {
    if (collapsed && ![self separatorIsLeftOfToggle]) {
        // Not placed yet (app start) or the separator was dragged right of the arrow: show expanded,
        // try again a few times without changing the setting.
        collapsed = NO;
        if (_collapseTries++ < 20)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
              if (self.collapsed && !self->_peeking) [self showCollapsed:YES];
            });
    } else {
        _collapseTries = 0;
    }
    self.separator.length = collapsed ? kCollapsedLength : kSeparatorWidth;
    self.toggle.button.image = [self toggleImage:collapsed];
}

// ⌘ held while collapsed: show the hidden icons until ⌘ and the mouse are released.
- (void)flagsChanged:(NSEvent *)e {
    BOOL cmd = (e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) == NSEventModifierFlagCommand;
    if (cmd && self.collapsed && !_peeking) {
        _peeking = YES;
        [self showCollapsed:NO];
    } else if (!cmd && _peeking) {
        [self endPeek];
    }
}

- (void)endPeek {
    if (!_peeking) return;
    if (NSEvent.pressedMouseButtons || (NSEvent.modifierFlags & NSEventModifierFlagCommand)) { // still dragging
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          [self endPeek];
        });
        return;
    }
    _peeking = NO;
    if (self.collapsed) [self showCollapsed:YES];
}

// Template image with right-aligned text lines, so it fits light/dark mode and digits don't jump.
- (NSImage *)imageWithLines:(NSArray<NSString *> *)lines font:(NSFont *)font width:(CGFloat)width {
    NSDictionary *attrs = @{NSFontAttributeName : font, NSForegroundColorAttributeName : NSColor.blackColor};
    for (NSString *s in lines) width = MAX(width, ceil([s sizeWithAttributes:attrs].width));
    NSImage *img = [NSImage imageWithSize:NSMakeSize(width, kHeight) flipped:NO drawingHandler:^BOOL(NSRect r) {
      CGFloat lineH = ceil(font.ascender - font.descender);
      CGFloat y = (kHeight + lineH * lines.count) / 2; // center the block vertically
      for (NSString *s in lines) {
          y -= lineH;
          CGFloat w = [s sizeWithAttributes:attrs].width;
          [s drawAtPoint:NSMakePoint(width - w, y) withAttributes:attrs];
      }
      return YES;
    }];
    img.template = YES;
    return img;
}

// values: CPU, GPU, RAM, power
// Only redraw changed and visible displays: every redraw of a status item costs macOS
// a snapshot per screen. Finished images are cached per text.
- (void)updateBar:(NSArray<NSString *> *)values {
    _values = values;
    NSString *cpuGpu = [NSString stringWithFormat:@"%@\n%@", values[0], values[1]];
    NSMutableArray *shown = [_shown mutableCopy];
    if (self.cpuGpu.visible && ![cpuGpu isEqualToString:_shown[0]]) {
        [self setImage:[self cached:cpuGpu make:^{
                return [self imageWithLines:@[ values[0], values[1] ] font:self->_smallFont width:self->_smallPctWidth];
              }]
                    of:self.cpuGpu];
        shown[0] = cpuGpu;
    }
    if (self.ram.visible && ![values[2] isEqualToString:_shown[1]]) {
        CGFloat w = [values[2] hasSuffix:@"G"] ? _gbWidth : _largePctWidth;
        [self setImage:[self cached:[@"r" stringByAppendingString:values[2]] make:^{
                return [self imageWithLines:@[ values[2] ] font:self->_largeFont width:w];
              }]
                    of:self.ram];
        shown[1] = values[2];
    }
    if (self.power.visible && ![values[3] isEqualToString:_shown[2]]) {
        [self setImage:[self cached:[@"w" stringByAppendingString:values[3]] make:^{
                return [self powerImage:values[3]];
              }]
                    of:self.power];
        shown[2] = values[3];
    }
    _shown = shown;
}

- (NSImage *)cached:(NSString *)key make:(NSImage * (^)(void))make {
    NSImage *img = [_imageCache objectForKey:key];
    if (!img) {
        img = make();
        [_imageCache setObject:img forKey:key];
    }
    return img;
}

// Power, field always the same width:
//   “8.4W” normal · “22W” with some space before the W, so the first digit starts at the same
//   position as in “8.4W” · from three digits on (“123W”) a small W sits above the number.
- (NSImage *)powerImage:(NSString *)value {
    NSString *number = [value hasSuffix:@"W"] ? [value substringToIndex:value.length - 1] : value;
    BOOL plain = [number rangeOfString:@"."].location == NSNotFound && ![number isEqualToString:@"–"];
    if (plain && number.length == 2) {
        NSDictionary *a = @{NSFontAttributeName : _largeFont, NSForegroundColorAttributeName : NSColor.blackColor};
        CGFloat nw = ceil([number sizeWithAttributes:a].width), ww = ceil([@"W" sizeWithAttributes:a].width);
        CGFloat width = MAX(_wattWidth, nw + ww);
        CGFloat lineH = ceil(_largeFont.ascender - _largeFont.descender), y = (kHeight - lineH) / 2;
        NSImage *img = [NSImage imageWithSize:NSMakeSize(width, kHeight) flipped:NO drawingHandler:^BOOL(NSRect r) {
          [number drawAtPoint:NSMakePoint(0, y) withAttributes:a];
          [@"W" drawAtPoint:NSMakePoint(width - ww, y) withAttributes:a];
          return YES;
        }];
        img.template = YES;
        return img;
    }
    if (!plain || number.length < 3) return [self imageWithLines:@[ value ] font:_largeFont width:_wattWidth];

    NSFont *unitFont = [NSFont systemFontOfSize:7.5 weight:NSFontWeightSemibold];
    NSDictionary *na = @{NSFontAttributeName : _largeFont, NSForegroundColorAttributeName : NSColor.blackColor};
    NSDictionary *ua = @{NSFontAttributeName : unitFont, NSForegroundColorAttributeName : NSColor.blackColor};
    CGFloat nw = ceil([number sizeWithAttributes:na].width), width = MAX(_wattWidth, nw);
    NSImage *img = [NSImage imageWithSize:NSMakeSize(width, kHeight) flipped:NO drawingHandler:^BOOL(NSRect r) {
      CGFloat x = width - nw; // right-aligned like the other values
      [number drawAtPoint:NSMakePoint(x, -1) withAttributes:na];
      CGFloat uw = [@"W" sizeWithAttributes:ua].width;
      [@"W" drawAtPoint:NSMakePoint(x + (nw - uw) / 2, kHeight - ceil(unitFont.ascender - unitFont.descender))
         withAttributes:ua];
      return YES;
    }];
    img.template = YES;
    return img;
}

// Fixed length instead of NSVariableStatusItemLength: avoids the wide default margin of macOS.
- (void)setImage:(NSImage *)img of:(NSStatusItem *)item {
    item.button.image = img;
    item.length = img.size.width; // spacing comes from macOS
}


- (void)measurement:(TBMeasurement *)ms {
    _last = ms;
    if (_openMenu) [self fillMenu:_openMenu];
}
@end

static TBController *controller;

void mb_init(void) {
    controller = [TBController new];
    [controller setup];
    mb_update_launch();
}

int mb_live_mode(void) { return [NSUserDefaults.standardUserDefaults boolForKey:kLiveModeKey] ? 1 : 0; }

int mb_ram_gb(void) { return [NSUserDefaults.standardUserDefaults boolForKey:kRamGBKey] ? 1 : 0; }

int mb_menu_open(void) { return gOpenKind >= 0; }

NSMenu *mb_settings_menu(void) { return [controller settingsMenu]; }

int mb_shown(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    int what = 0;
    for (int i = 0; i < 3; i++)
        if ([d boolForKey:kShowKeys[i]]) what |= kShowBits[i];
    if ((what & TB_READ_POWER) && NSProcessInfo.processInfo.systemUptime < gBatteryUntil) what |= TB_READ_BATTERY;
    return what;
}

void mb_record(void) {
    int kind = gOpenKind;
    if (kind == TBMenuMemory || kind == TBMenuPower) return; // mb_update measures
    if (mb_shown() & TB_READ_POWER) procs_record(energyWindow()); // so the menu shows the whole window right away
    else procs_reset();
}

// Runs on the measurement thread, right after tb_read: the per-app values and temperatures
// for the open menu are measured here, in the same tick as the menu bar values.
void mb_update(const char **bar, const char **lines, const tb_metrics *m) {
    NSMutableArray *b = [NSMutableArray array], *l = [NSMutableArray array];
    for (int i = 0; i < MB_BAR_COLS; i++) [b addObject:@(bar[i])];
    for (int i = 0; i < MB_MENU_LINES; i++) [l addObject:@(lines[i])];
    TBMeasurement *ms = [TBMeasurement new];
    ms.metrics = *m;
    ms.lines = l;
    int kind = gOpenKind;
    if (kind == TBMenuMemory || kind == TBMenuPower) {
        ms.procs = procs_sample(energyWindow());
    } else if (kind == TBMenuTemps) {
        tb_temps t;
        tb_read_temps(&t);
        ms.temps = t;
        ms.hasTemps = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      [controller updateBar:b];
      [controller measurement:ms];
    });
}
