// Menüleisten-UI: drei einzeln verschiebbare Anzeigen (CPU/GPU, RAM, Leistung), jede in den
// Einstellungen abschaltbar, + Ein-/Ausblenden von Symbolen (Prinzip wie SaneBar/Hidden Bar).
//
// Standard-Reihenfolge (von links nach rechts):
//   [versteckte Symbole]  │  ‹  [CPU/GPU] [RAM] [W]
// Jedes Element lässt sich per ⌘-Ziehen verschieben, die Position wird gespeichert.
// Alles links vom Trenner „│“ wird ausgeblendet, indem der Trenner auf 10.000 pt
// verbreitert wird und die Symbole aus dem Bildschirm schiebt (siehe „Ausblenden“).
//
// Menüs: Leistung → Akku + energiehungrigste Apps, RAM → Belegung + speicherhungrigste Apps,
// CPU/GPU → Temperaturen. Die Apps werden nur gemessen, solange ein Menü offen ist; die letzte
// Messung bleibt danach 30 s als Basis erhalten, damit ein Menüwechsel sofort Werte zeigt.
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "menubar.h"
#include "metrics.h"
#import "procs.h"
#import "fan.h"

static const CGFloat kCollapsedLength = 10000;
static const CGFloat kHeight = 22;
static const CGFloat kItemPadding = 0; // kein eigener Rand – den Abstand regelt macOS (NSStatusItemSpacing)
static NSString *const kCollapsedKey = @"collapsed";
// Einstellungen (Rechtsklick auf ein Menüleisten-Symbol). Die Dock-Einstellungen liest das Dock
// aus denselben Defaults; nach einer Änderung bekommt es kDockSettingsNotification.
static NSString *const kLiveModeKey = @"topbar.liveMode";
static NSString *const kRamGBKey = @"topbar.ramGB";            // RAM in GB statt Prozent
static NSString *const kFileManagerKey = @"dock.fileManager"; // Pfad der App
static NSString *const kToggleKeyKey = @"dock.toggleKey";     // Kürzel für „Dock immer anzeigen“
static NSString *const kDockPositionKey = @"dock.position"; // bottom | left | right
static NSString *const kDockModeKey = @"dock.mode";         // dock | linux
static NSString *const kDockThemeKey = @"dock.theme";       // default | terminal
static NSString *const kDockSettingsNotification = @"local.topbar.dockSettingsChanged";
static const NSUInteger kTopApps = 5;
static const CGFloat kRowWidth = 300, kRowHeight = 24, kAccessoryX = 64;
static const NSTimeInterval kOpenInterval = 2; // Messabstand bei offenem Menü
static const NSTimeInterval kKeepBaseline = 30; // so lange nach dem Schließen gilt die letzte Messung als Basis

// ---------- Menüzeile ----------
// Info-Zeile (Text links, Wert rechts) oder App-Zeile (Symbol, Name, Wert, ×).
// Klick auf eine App-Zeile öffnet die Aktivitätsanzeige, Klick auf × beendet die App.

@interface TBRow : NSView
@property(copy) NSString *label, *value;
@property(strong) NSImage *icon;
@property pid_t pid; // > 0 = App-Zeile
@property(strong, nonatomic) NSView *accessory; // Bedienelement (z. B. Lüfter-Schalter)
@property BOOL accessoryLeading;                 // links nach der Beschriftung statt ganz rechts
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
    self.xHover = self.isApp && NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.xRect);
}
- (void)mouseExited:(NSEvent *)e { self.xHover = NO; }

- (void)mouseUp:(NSEvent *)e {
    if (!self.isApp) return;
    if (NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.xRect)) {
        if (self.onQuit) self.onQuit(self.pid); // Menü bleibt offen, die Liste aktualisiert sich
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
        if (self.icon) [self.icon drawInRect:NSMakeRect(x, (h - 16) / 2, 16, 16)];
        x += 22;
        right = NSMinX(self.xRect) - 8;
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
    NSDictionary *la = @{NSFontAttributeName : font, NSForegroundColorAttributeName : fg, NSParagraphStyleAttributeName : ps};
    CGFloat lh = ceil(font.ascender - font.descender);
    CGFloat labelEnd = self.accessory && self.accessoryLeading ? NSMinX(self.accessory.frame) - 8 : right - vw - 10;
    [self.label drawInRect:NSMakeRect(x, (h - lh) / 2, labelEnd - x, lh) withAttributes:la];
}
@end

// ---------- Controller ----------

typedef NS_ENUM(NSInteger, TBMenuKind) { TBMenuTemps, TBMenuMemory, TBMenuPower };

// Anzeigen in der Menüleiste: Einstellungs-Schlüssel, Name, Messung (metrics.h)
static NSString *const kShowKeys[3] = {@"topbar.show.cpugpu", @"topbar.show.ram", @"topbar.show.power"};
static NSString *const kShowNames[3] = {@"CPU/GPU", @"RAM", @"Energie"};
static const int kShowBits[3] = {TB_READ_CPUGPU, TB_READ_RAM, TB_READ_POWER};

// Akku nur lesen, solange das Leistungsmenü offen ist (und kurz danach, für den Menüwechsel).
static _Atomic double gBatteryUntil; // Systemlaufzeit in s; INFINITY = Menü offen

@interface TBController : NSObject <NSMenuDelegate, NSWindowDelegate>
@property(strong) NSStatusItem *cpuGpu, *ram, *power, *toggle, *separator;
@property BOOL collapsed;
@end

@implementation TBController {
    NSFont *_smallFont, *_largeFont;
    CGFloat _smallPctWidth, _largePctWidth, _gbWidth, _wattWidth;
    NSArray<NSString *> *_lines;        // Kopfzeilen von Go (RAM, Akku)
    NSMapTable<NSMenu *, NSArray<TBRow *> *> *_rows; // Zeilen je Menü, in Anzeigereihenfolge
    NSMenu *_openMenu;
    NSTimer *_timer;
    NSDate *_lastSample;
    NSSegmentedControl *_fanSwitch;
    NSMapTable<NSStatusBarButton *, NSMenu *> *_menus; // Detailmenü je Anzeige
    NSArray<NSString *> *_shown;     // zuletzt gezeichnete Texte (CPU/GPU, RAM, Leistung)
    NSArray<NSString *> *_values;    // letzte Werte von Go
    NSCache<NSString *, NSImage *> *_imageCache;
    // Kürzel aufnehmen
    NSPanel *_recorder;
    id _recordMonitor;
}

- (void)setup {
    _smallFont = [NSFont monospacedDigitSystemFontOfSize:9.5 weight:NSFontWeightSemibold];
    _largeFont = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    // Breite für zweistellige Werte; „100%“ kommt selten vor und verbreitert nur dann.
    _smallPctWidth = [self width:@"88%" font:_smallFont];
    _largePctWidth = [self width:@"88%" font:_largeFont];
    _gbWidth = [self width:@"88,8G" font:_largeFont];
    // Mindestbreite für einstellige Werte (Akkubetrieb) – ab 10 W wird es eine Ziffer breiter.
    _wattWidth = [self width:@"8,8W" font:_largeFont];

    _lines = @[ @"…", @"…" ];
    _rows = [NSMapTable strongToStrongObjectsMapTable];
    _menus = [NSMapTable strongToStrongObjectsMapTable];
    _shown = @[ @"", @"", @"" ];
    _values = @[ @"–", @"–", @"–", @"–" ];
    _imageCache = [NSCache new];
    _imageCache.countLimit = 2000; // ~ alle vorkommenden Werte, wenige MB

    gBatteryUntil = NSProcessInfo.processInfo.systemUptime + 5; // eine erste Akku-Zeile messen
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{
        kCollapsedKey : @YES,
        kShowKeys[0] : @YES,
        kShowKeys[1] : @YES,
        kShowKeys[2] : @YES
    }];

    // Zuerst erzeugte Items stehen am weitesten rechts.
    NSStatusBar *bar = NSStatusBar.systemStatusBar;
    self.power = [self statsItem:@"tbx.power" kind:TBMenuPower bar:bar];
    self.ram = [self statsItem:@"tbx.ram" kind:TBMenuMemory bar:bar];
    self.cpuGpu = [self statsItem:@"tbx.cpugpu" kind:TBMenuTemps bar:bar];
    self.toggle = [bar statusItemWithLength:NSVariableStatusItemLength];
    self.toggle.autosaveName = @"tbx.toggle";
    self.separator = [bar statusItemWithLength:NSVariableStatusItemLength];
    self.separator.autosaveName = @"tbx.separator";
    self.separator.button.image = [self separatorImage];
    self.separator.button.toolTip = @"Symbole links von hier werden ausgeblendet (⌘-Ziehen zum Verschieben)";
    [self applyVisibility];

    [self updateBar:_values];

    self.toggle.button.target = self;
    self.toggle.button.action = @selector(toggleClicked:);
    [self.toggle.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    self.toggle.button.toolTip = @"Symbole ein-/ausblenden · Rechtsklick: Einstellungen";

    [self applyCollapsed:NO];
    // Erst wenn die Items platziert sind, kann geprüft werden, ob der Trenner links vom Pfeil sitzt.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      [self applyCollapsed:[d boolForKey:kCollapsedKey]];
    });
}

- (CGFloat)width:(NSString *)s font:(NSFont *)f {
    return ceil([s sizeWithAttributes:@{NSFontAttributeName : f}].width);
}

- (NSStatusItem *)statsItem:(NSString *)name kind:(TBMenuKind)kind bar:(NSStatusBar *)bar {
    NSStatusItem *item = [bar statusItemWithLength:NSVariableStatusItemLength];
    item.autosaveName = name;
    item.button.imagePosition = NSImageOnly;
    // Kein festes item.menu: Linksklick öffnet das Detailmenü, Rechtsklick die Einstellungen.
    item.button.target = self;
    item.button.action = @selector(statsClicked:);
    [item.button sendActionOn:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown];
    [_menus setObject:[self buildMenu:kind] forKey:item.button];
    return item;
}

- (NSArray<NSStatusItem *> *)statsItems { return @[ self.cpuGpu, self.ram, self.power ]; }

// Anzeigen laut Einstellung ein-/ausblenden. Ausgeblendete werden auch nicht gemessen (mb_shown).
- (void)applyVisibility {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMutableArray *shown = [_shown mutableCopy];
    for (int i = 0; i < 3; i++) {
        BOOL on = [d boolForKey:kShowKeys[i]];
        NSStatusItem *it = self.statsItems[i];
        if (it.visible != on) it.visible = on;
        if (!on) shown[i] = @""; // beim Wiedereinblenden neu zeichnen
    }
    _shown = shown;
    [self updateBar:_values];
}

static BOOL isRightClick(void) {
    NSEvent *e = NSApp.currentEvent;
    return e.type == NSEventTypeRightMouseDown || e.type == NSEventTypeRightMouseUp ||
           (e.modifierFlags & NSEventModifierFlagControl);
}

// Menü an einem Status-Item aufklappen (blockiert, bis es geschlossen ist).
- (void)popUp:(NSMenu *)menu from:(NSStatusBarButton *)button {
    NSStatusItem *item = self.toggle;
    for (NSStatusItem *it in self.statsItems)
        if (it.button == button) item = it;
    item.menu = menu;
    [button performClick:nil];
    item.menu = nil;
}

- (void)statsClicked:(NSStatusBarButton *)sender {
    [self popUp:isRightClick() ? [self settingsMenu] : [_menus objectForKey:sender] from:sender];
}

- (void)toggleClicked:(NSStatusBarButton *)sender {
    if (isRightClick()) [self popUp:[self settingsMenu] from:sender];
    else [self applyCollapsed:!self.collapsed];
}

// ---------- Einstellungen ----------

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
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"Menüleiste"]];
    [menu addItem:[self controlRow:@"Live"
                           control:[self switchFor:kLiveModeKey action:@selector(liveSwitched:) tag:0]
                           tooltip:@"Werte jede Sekunde und ungeglättet. Aus: Anzeige ändert sich erst ab einer kleinen "
                                   @"Differenz, spätestens nach einer Minute – spart Energie."]];
    NSString *tips[3] = {@"CPU- und GPU-Auslastung · Menü: Temperaturen und Lüfter",
                         @"Belegter Arbeitsspeicher · Menü: speicherhungrigste Apps",
                         @"Leistungsaufnahme in Watt · Menü: Akku und energiehungrigste Apps"};
    for (int i = 0; i < 3; i++)
        [menu addItem:[self controlRow:kShowNames[i]
                               control:[self switchFor:kShowKeys[i] action:@selector(showSwitched:) tag:i]
                               tooltip:[tips[i] stringByAppendingString:@" · Aus: ausgeblendet und nicht gemessen"]]];
    [menu addItem:[self controlRow:@"RAM in"
                           control:[self segments:@[ @"%", @"GB" ] selected:[d boolForKey:kRamGBKey] ? 1 : 0 action:@selector(ramUnitChosen:)]
                           tooltip:@"RAM-Anzeige in der Menüleiste: Anteil in Prozent oder belegte Gigabyte"]];

    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"Dock"]];
    NSArray *positions = @[ @"bottom", @"left", @"right" ];
    NSUInteger posIndex = [positions indexOfObject:[d stringForKey:kDockPositionKey] ?: @"bottom"];
    // Segmente in Bildschirm-Reihenfolge: Links · Unten · Rechts
    [menu addItem:[self controlRow:@"Position"
                           control:[self segments:@[ @"Links", @"Unten", @"Rechts" ]
                                         selected:posIndex == 1 ? 0 : posIndex == 2 ? 2 : 1
                                           action:@selector(positionChosen:)]
                           tooltip:@"An welchem Bildschirmrand das Dock erscheint"]];
    [menu addItem:[self controlRow:@"Modus"
                           control:[self segments:@[ @"Dock", @"Linux" ]
                                         selected:[[d stringForKey:kDockModeKey] isEqualToString:@"linux"] ? 1 : 0
                                           action:@selector(modeChosen:)]
                           tooltip:@"Linux: Taskleiste über die ganze Bildschirmkante – laufende Apps mit Namen, Uhr rechts"]];
    [menu addItem:[self controlRow:@"Design"
                           control:[self segments:@[ @"Default", @"Terminal" ]
                                         selected:[[d stringForKey:kDockThemeKey] isEqualToString:@"terminal"] ? 1 : 0
                                           action:@selector(themeChosen:)]
                           tooltip:@"Default: schlicht · Terminal: grüner Phosphor-Monitor"]];
    [menu addItem:[self fileManagerItem]];
    [menu addItem:[self shortcutItem]];

    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Beenden" action:@selector(terminate:) keyEquivalent:@"q"];
    quit.target = NSApp;
    [menu addItem:quit];
    return menu;
}

// Menüzeile: Beschriftung links, Bedienelement rechts, Erklärung als Tooltip.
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

- (void)modeChosen:(NSSegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setObject:sender.selectedSegment == 1 ? @"linux" : @"dock" forKey:kDockModeKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)positionChosen:(NSSegmentedControl *)sender {
    NSArray *values = @[ @"left", @"bottom", @"right" ];
    [NSUserDefaults.standardUserDefaults setObject:values[sender.selectedSegment] forKey:kDockPositionKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

// ---------- Dateimanager ----------

// Wie dock_file_manager_path() im Dock: Einstellung, sonst Dorian, sonst Finder.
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

- (NSMenuItem *)fileManagerItem {
    NSString *current = currentFileManager();
    NSMutableArray<NSString *> *apps = [NSMutableArray arrayWithObject:@"/System/Library/CoreServices/Finder.app"];
    for (NSString *name in @[ @"Dorian", @"ForkLift", @"Path Finder", @"Commander One", @"Marta", @"QSpace Pro", @"Nimble Commander" ]) {
        NSString *p = [NSString stringWithFormat:@"/Applications/%@.app", name];
        if ([NSFileManager.defaultManager fileExistsAtPath:p]) [apps addObject:p];
    }
    if (![apps containsObject:current]) [apps addObject:current];
    NSMenu *sub = [NSMenu new];
    for (NSString *p in apps) {
        NSMenuItem *it = [self item:appName(p) action:@selector(fileManagerChosen:) object:p checked:[p isEqualToString:current]];
        NSImage *icon = [NSWorkspace.sharedWorkspace iconForFile:p];
        icon.size = NSMakeSize(16, 16);
        it.image = icon;
        [sub addItem:it];
    }
    [sub addItem:NSMenuItem.separatorItem];
    [sub addItem:[self item:@"Andere App wählen …" action:@selector(chooseFileManager:) object:nil checked:NO]];
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Dateimanager: %@", appName(current)]
                                                action:nil
                                         keyEquivalent:@""];
    it.submenu = sub;
    it.toolTip = @"Steht immer ganz vorn im Dock und öffnet die Ordner aus dem Dock";
    return it;
}

- (void)setFileManager:(NSString *)path {
    [NSUserDefaults.standardUserDefaults setObject:path forKey:kFileManagerKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)fileManagerChosen:(NSMenuItem *)sender { [self setFileManager:sender.representedObject]; }

- (void)chooseFileManager:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
    panel.allowedContentTypes = @[ UTTypeApplicationBundle ];
    panel.message = @"Dateimanager für das Dock wählen";
    [NSApp activateIgnoringOtherApps:YES];
    if ([panel runModal] == NSModalResponseOK && panel.URL) [self setFileManager:panel.URL.path];
}

// ---------- Kürzel für „Dock immer anzeigen“ ----------
// Wert (vom Dock gelesen): cmd | opt | ctrl | shift = doppelt tippen, off,
// oder combo:<keyCode>:<NSEventModifierFlags>:<Anzeige>.

- (NSMenuItem *)shortcutItem {
    NSString *current = [NSUserDefaults.standardUserDefaults stringForKey:kToggleKeyKey] ?: @"cmd";
    NSArray *taps = @[ @[ @"cmd", @"⌘ doppelt tippen" ], @[ @"opt", @"⌥ doppelt tippen" ], @[ @"ctrl", @"⌃ doppelt tippen" ],
                       @[ @"shift", @"⇧ doppelt tippen" ] ];
    NSMenu *sub = [NSMenu new];
    NSString *label = @"aus";
    for (NSArray *t in taps) {
        BOOL on = [current isEqualToString:t[0]];
        if (on) label = t[1];
        [sub addItem:[self item:t[1] action:@selector(shortcutChosen:) object:t[0] checked:on]];
    }
    [sub addItem:NSMenuItem.separatorItem];
    NSArray *parts = [current componentsSeparatedByString:@":"];
    BOOL combo = parts.count >= 4 && [parts[0] isEqualToString:@"combo"];
    if (combo) label = parts[3];
    [sub addItem:[self item:combo ? [NSString stringWithFormat:@"Tastenkombination: %@ – neu aufnehmen …", parts[3]]
                                  : @"Tastenkombination aufnehmen …"
                     action:@selector(recordShortcut:)
                     object:nil
                    checked:combo]];
    [sub addItem:NSMenuItem.separatorItem];
    [sub addItem:[self item:@"Aus" action:@selector(shortcutChosen:) object:@"off" checked:[current isEqualToString:@"off"]]];
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Kürzel: %@", label] action:nil keyEquivalent:@""];
    it.submenu = sub;
    it.toolTip = @"Schaltet das Dock zwischen „immer anzeigen“ und „automatisch ausblenden“ um";
    return it;
}

- (void)setShortcut:(NSString *)value {
    [NSUserDefaults.standardUserDefaults setObject:value forKey:kToggleKeyKey];
    [NSNotificationCenter.defaultCenter postNotificationName:kDockSettingsNotification object:nil];
}

- (void)shortcutChosen:(NSMenuItem *)sender { [self setShortcut:sender.representedObject]; }

static NSString *keyName(NSEvent *e) {
    switch (e.keyCode) {
    case 49: return @"Leertaste";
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

// Kleines Fenster, das die nächste Tastenkombination aufnimmt (Esc bricht ab).
- (void)recordShortcut:(id)sender {
    if (_recorder) return;
    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 320, 96)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    p.title = @"Kürzel für das Dock";
    p.releasedWhenClosed = NO;
    p.level = NSFloatingWindowLevel;
    p.delegate = self;
    NSTextField *t = [NSTextField wrappingLabelWithString:@"Neue Tastenkombination drücken …\n"
                                                          @"mit ⌘, ⌥ oder ⌃ · Esc bricht ab"];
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
        [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"Temperaturen"]];
        for (int i = 0; i < 5; i++) { // CPU, GPU, SSD, Akku, Lüfter
            TBRow *r = [[TBRow alloc] initApp:i == 4]; // Lüfterzeile etwas höher für den Schalter
            if (i == 4) {
                _fanSwitch = [self segments:@[ @"Auto", @"Max" ] selected:0 action:@selector(fanSwitched:)];
                _fanSwitch.toolTip = @"Auto: macOS regelt die Lüfter · Max: Volllast, solange die App läuft";
                r.accessoryLeading = YES; // Schalter vorn, Drehzahlen rechts
                r.accessory = _fanSwitch;
            }
            [menu addItem:[self itemWithRow:r]];
            [rows addObject:r];
        }
    } else {
        TBRow *head = [[TBRow alloc] initApp:NO];
        [menu addItem:[self itemWithRow:head]];
        [rows addObject:head];
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItem:[NSMenuItem sectionHeaderWithTitle:kind == TBMenuPower ? @"Energiehungrigste Apps"
                                                                            : @"Speicherhungrigste Apps"]];
        __weak TBController *weakSelf = self;
        for (NSUInteger i = 0; i < kTopApps; i++) {
            TBRow *r = [[TBRow alloc] initApp:YES];
            r.onQuit = ^(pid_t pid) { [weakSelf quit:pid]; };
            [menu addItem:[self itemWithRow:r]];
            [rows addObject:r];
        }
    }
    [_rows setObject:rows forKey:menu];

    // Diese Anzeige aus der Menüleiste nehmen (zurück über Rechtsklick → Einstellungen).
    [menu addItem:NSMenuItem.separatorItem];
    int index = kind == TBMenuTemps ? 0 : kind == TBMenuMemory ? 1 : 2;
    NSMenuItem *hide = [self item:[NSString stringWithFormat:@"%@ ausblenden", kShowNames[index]]
                           action:@selector(hideStat:)
                           object:nil
                          checked:NO];
    hide.tag = index;
    hide.toolTip = @"Wieder einblenden: Rechtsklick auf ein Symbol → Einstellungen";
    [menu addItem:hide];
    return menu;
}

// ---------- Menüinhalt ----------

// Unter 1 W in Milliwatt – im Leerlauf liegen die meisten Apps dort.
static NSString *formatWatts(double w) {
    if (w < 0.9995) return [NSString stringWithFormat:@"%.0f mW", w * 1000];
    return [[NSString stringWithFormat:@"%.1f W", w] stringByReplacingOccurrencesOfString:@"." withString:@","];
}

static NSString *formatTemp(double c) { return [NSString stringWithFormat:@"%.0f °C", c]; }

- (void)fillMenu:(NSMenu *)menu {
    NSArray<TBRow *> *rows = [_rows objectForKey:menu];
    TBMenuKind kind = menu.identifier.integerValue;
    if (kind == TBMenuTemps) {
        tb_temps t;
        tb_read_temps(&t);
        NSMutableArray *fans = [NSMutableArray array];
        for (int i = 0; i < t.fanCount; i++)
            [fans addObject:t.fanRPM[i] < 1 ? @"aus" : [NSString stringWithFormat:@"%.0f U/min", t.fanRPM[i]]];
        NSArray *entries = @[
            @[ @"CPU", t.cpuAvg < 0 ? @"" : [NSString stringWithFormat:@"Ø %@ · max %@", formatTemp(t.cpuAvg), formatTemp(t.cpuMax)] ],
            @[ @"GPU", t.gpuAvg < 0 ? @"" : [NSString stringWithFormat:@"Ø %@ · max %@", formatTemp(t.gpuAvg), formatTemp(t.gpuMax)] ],
            @[ @"SSD", t.ssd < 0 ? @"" : formatTemp(t.ssd) ],
            @[ @"Akku", t.battery < 0 ? @"" : formatTemp(t.battery) ],
            @[ @"Lüfter", [fans componentsJoinedByString:@" · "] ],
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

    rows[0].label = kind == TBMenuPower ? _lines[1] : _lines[0];
    rows[0].needsDisplay = YES;
    TBProcSort sort = kind == TBMenuPower ? TBProcSortEnergy : TBProcSortMemory;
    BOOL waiting = sort == TBProcSortEnergy && !procs_energy_ready();
    NSArray<TBProc *> *top = waiting ? @[] : procs_top(sort, kTopApps);
    for (NSUInteger i = 1; i < rows.count; i++) {
        TBRow *r = rows[i];
        TBProc *p = i - 1 < top.count ? top[i - 1] : nil;
        if (waiting && i == 1) { // Energie braucht zwei Messungen
            r.pid = 0;
            r.icon = nil;
            r.label = @"Messe …";
            r.value = @"";
            r.enclosingMenuItem.hidden = NO;
            r.needsDisplay = YES;
            continue;
        }
        r.enclosingMenuItem.hidden = p == nil;
        if (!p) continue;
        r.pid = p.pid;
        r.label = p.name;
        r.icon = p.icon;
        r.value = sort == TBProcSortEnergy
                      ? formatWatts(p.watts)
                      : [NSByteCountFormatter stringFromByteCount:(long long)p.memoryBytes
                                                       countStyle:NSByteCountFormatterCountStyleMemory];
        r.needsDisplay = YES;
    }
}

- (void)fanSwitched:(NSSegmentedControl *)sender {
    BOOL max = sender.selectedSegment == 1;
    if (max == fan_is_max()) return;
    // Beim ersten Mal kann der Passwortdialog erscheinen – vorher das Menü schließen.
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
    // Kurz warten, bis die App weg ist, dann die Liste neu messen.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (!self->_openMenu) return;
      [self sample];
      [self fillMenu:self->_openMenu];
    });
}

- (void)sample {
    procs_sample();
    _lastSample = [NSDate date];
}

- (void)tick {
    if (!_openMenu) return;
    if (_openMenu.identifier.integerValue != TBMenuTemps) [self sample];
    [self fillMenu:_openMenu];
}

- (void)menuWillOpen:(NSMenu *)menu {
    _openMenu = menu;
    if (menu.identifier.integerValue == TBMenuPower) gBatteryUntil = INFINITY;
    NSTimeInterval first = kOpenInterval;
    if (menu.identifier.integerValue != TBMenuTemps) {
        if (!_lastSample || -_lastSample.timeIntervalSinceNow > kKeepBaseline) procs_reset();
        [self sample];
        if (!procs_energy_ready()) first = 1; // erste Energiewerte schon nach 1 s
    }
    [self fillMenu:menu];
    [_timer invalidate];
    _timer = [[NSTimer alloc] initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:first]
                                      interval:kOpenInterval
                                        target:self
                                      selector:@selector(tick)
                                      userInfo:nil
                                       repeats:YES];
    _timer.tolerance = 0.2;
    // Common Modes: läuft auch, während das Menü offen ist (Event-Tracking-Modus).
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (void)menuDidClose:(NSMenu *)menu {
    if (_openMenu != menu) return;
    _openMenu = nil;
    if (menu.identifier.integerValue == TBMenuPower) gBatteryUntil = NSProcessInfo.processInfo.systemUptime + kKeepBaseline;
    [_timer invalidate];
    _timer = nil;
}

// ---------- Ausblenden ----------
// Alles links vom Trenner wird ausgeblendet, indem der Trenner auf 10.000 pt verbreitert wird
// und die Symbole aus dem Bildschirm schiebt.

- (NSImage *)separatorImage {
    NSImage *img = [NSImage imageWithSize:NSMakeSize(5, 16) flipped:NO drawingHandler:^BOOL(NSRect r) {
      [[NSColor colorWithWhite:0 alpha:0.6] setFill];
      NSRectFill(NSMakeRect(2, 0, 1, 16));
      return YES;
    }];
    img.template = YES;
    return img;
}

// Sicherheitsprüfung: Liegt der Trenner rechts vom Pfeil, würde der Pfeil selbst verschwinden.
- (BOOL)separatorIsLeftOfToggle {
    NSWindow *s = self.separator.button.window, *t = self.toggle.button.window;
    if (!s || !t) return NO;
    return NSMinX(s.frame) < NSMinX(t.frame);
}

- (void)applyCollapsed:(BOOL)collapsed {
    if (collapsed && ![self separatorIsLeftOfToggle]) collapsed = NO;
    self.collapsed = collapsed;
    self.separator.length = collapsed ? kCollapsedLength : NSVariableStatusItemLength;
    NSImage *chevron = [NSImage imageWithSystemSymbolName:collapsed ? @"chevron.left" : @"chevron.right"
                                 accessibilityDescription:@"Symbole ein-/ausblenden"];
    self.toggle.button.image =
        [chevron imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:11
                                                                                               weight:NSFontWeightSemibold]];
    [NSUserDefaults.standardUserDefaults setBool:collapsed forKey:kCollapsedKey];
}

// Template-Bild mit rechtsbündigen Textzeilen, damit es hell/dunkel passt und Ziffern nicht springen.
- (NSImage *)imageWithLines:(NSArray<NSString *> *)lines font:(NSFont *)font width:(CGFloat)width {
    NSDictionary *attrs = @{NSFontAttributeName : font, NSForegroundColorAttributeName : NSColor.blackColor};
    for (NSString *s in lines) width = MAX(width, ceil([s sizeWithAttributes:attrs].width));
    NSImage *img = [NSImage imageWithSize:NSMakeSize(width, kHeight) flipped:NO drawingHandler:^BOOL(NSRect r) {
      CGFloat lineH = ceil(font.ascender - font.descender);
      CGFloat y = (kHeight + lineH * lines.count) / 2; // Block vertikal zentrieren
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

// values: CPU, GPU, RAM, Leistung
// Nur geänderte und sichtbare Anzeigen neu zeichnen: Jedes Neuzeichnen eines Status-Items kostet
// macOS einen Schnappschuss je Bildschirm. Fertige Bilder werden je Text zwischengespeichert.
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

// Leistung, Feld immer gleich breit:
//   „8,4W“ normal · „22W“ mit etwas Abstand zum W, damit die erste Ziffer an derselben Stelle
//   beginnt wie bei „8,4W“ · ab drei Stellen („123W“) steht das W klein über der Zahl.
- (NSImage *)powerImage:(NSString *)value {
    NSString *number = [value hasSuffix:@"W"] ? [value substringToIndex:value.length - 1] : value;
    BOOL plain = [number rangeOfString:@","].location == NSNotFound && ![number isEqualToString:@"–"];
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
      CGFloat x = width - nw; // rechtsbündig wie die anderen Werte
      [number drawAtPoint:NSMakePoint(x, -1) withAttributes:na];
      CGFloat uw = [@"W" sizeWithAttributes:ua].width;
      [@"W" drawAtPoint:NSMakePoint(x + (nw - uw) / 2, kHeight - ceil(unitFont.ascender - unitFont.descender))
         withAttributes:ua];
      return YES;
    }];
    img.template = YES;
    return img;
}

// Feste Länge statt NSVariableStatusItemLength: spart den breiten Standardrand von macOS.
- (void)setImage:(NSImage *)img of:(NSStatusItem *)item {
    item.button.image = img;
    item.length = img.size.width + kItemPadding;
}

- (void)updateLines:(NSArray<NSString *> *)lines {
    _lines = lines;
    if (_openMenu && _openMenu.identifier.integerValue != TBMenuTemps) {
        TBRow *head = [_rows objectForKey:_openMenu].firstObject;
        head.label = _openMenu.identifier.integerValue == TBMenuPower ? lines[1] : lines[0];
        head.needsDisplay = YES;
    }
}
@end

static TBController *controller;

void mb_init(void) {
    controller = [TBController new];
    [controller setup];
}

int mb_live_mode(void) { return [NSUserDefaults.standardUserDefaults boolForKey:kLiveModeKey] ? 1 : 0; }

int mb_ram_gb(void) { return [NSUserDefaults.standardUserDefaults boolForKey:kRamGBKey] ? 1 : 0; }

int mb_shown(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    int what = 0;
    for (int i = 0; i < 3; i++)
        if ([d boolForKey:kShowKeys[i]]) what |= kShowBits[i];
    if ((what & TB_READ_POWER) && NSProcessInfo.processInfo.systemUptime < gBatteryUntil) what |= TB_READ_BATTERY;
    return what;
}

void mb_update(const char **bar, const char **lines) {
    NSMutableArray *b = [NSMutableArray array], *l = [NSMutableArray array];
    for (int i = 0; i < MB_BAR_COLS; i++) [b addObject:@(bar[i])];
    for (int i = 0; i < MB_MENU_LINES; i++) [l addObject:@(lines[i])];
    dispatch_async(dispatch_get_main_queue(), ^{
      [controller updateBar:b];
      [controller updateLines:l];
    });
}
