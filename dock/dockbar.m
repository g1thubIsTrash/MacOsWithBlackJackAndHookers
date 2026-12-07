// Eigenes Dock auf jedem Bildschirm.
//
// - Inhalt: Dateimanager │ angeheftete, nicht laufende Apps │ laufende Apps │ angeheftete Ordner.
//   Der Dateimanager (Einstellung, Standard Dorian) steht immer ganz links bzw. oben.
//   Beim ersten Start werden die Einträge aus dem System-Dock übernommen.
// - Ziehen: Symbole umsortieren, aus dem Dock ziehen = entfernen, Apps/Ordner aus dem
//   Finder ablegen = anheften, Dateien auf eine App ziehen = damit öffnen.
// - Kennzeichen (z. B. ungelesene Nachrichten) kommen aus dem ausgeblendeten System-Dock.
// - Automatisch ausblenden je Bildschirm: Maus an den unteren Rand → Dock erscheint.
//   Ein Kürzel (Standard: doppelt ⌘ tippen, einstellbar) schaltet auf „immer anzeigen“ um.
// - Sparsam im Leerlauf: Ein 1 pt schmales, unsichtbares Fenster an der Bildschirmkante meldet,
//   wenn die Maus dort ankommt. Mausbewegungen werden nur verfolgt, solange das Dock sichtbar ist.
//   Nach einer Auswahl (App, Fenster, Datei) blendet sich das Dock wieder aus.
// - Das System-Dock wird ausgeblendet (sehr lange Einblendverzögerung) und beim
//   Beenden wiederhergestellt.
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import "dockinternal.h"
#include "dock.h"
#include <signal.h>

extern bool CoreDockGetAutoHideEnabled(void); // privat, aber stabil

static const CGFloat kIcon = 48, kItemPad = 4, kPadV = 7, kSepW = 11, kMargin = 4;
// Taskleiste (Modus „Linux“)
static const CGFloat kBar = 36, kBarIcon = 20, kTaskMax = 190, kTaskMin = 44, kClockW = 118;
static const NSTimeInterval kShowDelay = 0.20, kHideDelay = 0.35, kBadgeInterval = 2;
static const NSTimeInterval kDoubleTapInterval = 0.4, kMaxTapDuration = 0.3;
static NSString *const kPinnedAppsKey = @"dock.pinnedApps";
static NSString *const kPinnedOthersKey = @"dock.pinnedOthers";
static NSString *const kAlwaysVisibleKey = @"dock.alwaysVisible";
static NSString *const kSavedSystemDockKey = @"dock.savedSystemDock";
static NSString *const kDragType = @"local.topbar.dockitem";
static NSString *const kFinderID = @"com.apple.finder";
// Einstellungen (gesetzt im Rechtsklick-Menü der Menüleiste, siehe topbar/menubar.m).
static NSString *const kPositionKey = @"dock.position"; // bottom | left | right
static NSString *const kModeKey = @"dock.mode";          // dock | linux
static NSString *const kThemeKey = @"dock.theme";       // default | terminal
static NSString *const kFileManagerKey = @"dock.fileManager"; // Pfad der Dateimanager-App
// Kürzel für „immer anzeigen“: cmd | opt | ctrl | shift (doppelt tippen), off,
// oder combo:<keyCode>:<NSEventModifierFlags>:<Anzeige>
static NSString *const kToggleKey = @"dock.toggleKey";
static NSString *const kSettingsNotification = @"local.topbar.dockSettingsChanged";

typedef NS_ENUM(NSInteger, DKPos) { DKPosBottom, DKPosLeft, DKPosRight };
typedef NS_ENUM(NSInteger, DKTheme) { DKThemeDefault, DKThemeTerminal };
static DKPos gPos;
static DKTheme gTheme;
static BOOL gLinux; // Modus „Linux“: Taskleiste statt Dock
static BOOL isVertical(void) { return gPos != DKPosBottom; }

// ---------- System-Dock ----------

// Liest die Pfade der Einträge („persistent-apps“ / „persistent-others“) aus dem System-Dock.
static NSArray<NSString *> *systemDockPaths(NSString *key) {
    NSMutableArray *paths = [NSMutableArray array];
    NSArray *entries = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, CFSTR("com.apple.dock")));
    if (![entries isKindOfClass:NSArray.class]) return paths;
    for (NSDictionary *e in entries) {
        if (![e isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *tile = e[@"tile-data"];
        if (![tile isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *file = tile[@"file-data"];
        if (![file isKindOfClass:NSDictionary.class]) continue;
        NSString *s = file[@"_CFURLString"];
        if (![s isKindOfClass:NSString.class]) continue;
        NSString *path = [s hasPrefix:@"file://"] ? [NSURL URLWithString:s].path : s;
        if (path.length) [paths addObject:path.stringByStandardizingPath];
    }
    return paths;
}

static void restartSystemDock(void) {
    NSTask *t = [NSTask launchedTaskWithExecutableURL:[NSURL fileURLWithPath:@"/usr/bin/killall"]
                                            arguments:@[ @"Dock" ]
                                                error:nil
                                   terminationHandler:nil];
    [t waitUntilExit];
}

// Blendet das System-Dock aus (Einblenden erst nach 1000 s) bzw. stellt die alten Werte wieder her.
static void setSystemDockHidden(BOOL hidden) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    CFStringRef dock = CFSTR("com.apple.dock");
    if (hidden) {
        id delay = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("autohide-delay"), dock));
        if (![d objectForKey:kSavedSystemDockKey])
            [d setObject:@{@"autohide" : @(CoreDockGetAutoHideEnabled()), @"delay" : delay ?: @(-1)}
                  forKey:kSavedSystemDockKey];
        if ([delay isKindOfClass:NSNumber.class] && [delay doubleValue] >= 1000 && CoreDockGetAutoHideEnabled())
            return; // schon ausgeblendet
        CFPreferencesSetAppValue(CFSTR("autohide-delay"), (__bridge CFNumberRef) @(1000.0), dock);
        CFPreferencesSetAppValue(CFSTR("autohide"), kCFBooleanTrue, dock);
    } else {
        NSDictionary *saved = [d dictionaryForKey:kSavedSystemDockKey];
        if (!saved) return;
        NSNumber *delay = saved[@"delay"];
        CFPreferencesSetAppValue(CFSTR("autohide-delay"), delay.doubleValue < 0 ? NULL : (__bridge CFNumberRef)delay,
                                 dock);
        CFPreferencesSetAppValue(CFSTR("autohide"), [saved[@"autohide"] boolValue] ? kCFBooleanTrue : kCFBooleanFalse,
                                 dock);
        [d removeObjectForKey:kSavedSystemDockKey];
    }
    [d synchronize];
    CFPreferencesAppSynchronize(dock);
    restartSystemDock();
}

// Kennzeichen (AXStatusLabel) aller Einträge des System-Docks, nach Pfad.
static NSDictionary<NSString *, NSString *> *systemDockBadges(void) {
    NSMutableDictionary *badges = [NSMutableDictionary dictionary];
    // Dock-Prozess merken (die Suche über LaunchServices kostet jedes Mal eine XPC-Anfrage);
    // nach `killall Dock` wird neu gesucht.
    static NSRunningApplication *dock;
    if (!dock || dock.terminated)
        dock = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"].firstObject;
    if (!dock || !AXIsProcessTrusted()) return badges;
    AXUIElementRef app = AXUIElementCreateApplication(dock.processIdentifier);
    AXUIElementSetMessagingTimeout(app, 0.3);
    CFArrayRef children = NULL;
    if (AXUIElementCopyAttributeValue(app, kAXChildrenAttribute, (CFTypeRef *)&children) == kAXErrorSuccess && children) {
        for (CFIndex i = 0; i < CFArrayGetCount(children); i++) {
            AXUIElementRef list = CFArrayGetValueAtIndex(children, i);
            CFTypeRef role = NULL;
            BOOL isList = AXUIElementCopyAttributeValue(list, kAXRoleAttribute, &role) == kAXErrorSuccess &&
                          CFEqual(role, kAXListRole);
            if (role) CFRelease(role);
            if (!isList) continue;
            CFArrayRef items = NULL;
            if (AXUIElementCopyAttributeValue(list, kAXChildrenAttribute, (CFTypeRef *)&items) != kAXErrorSuccess ||
                !items)
                continue;
            for (CFIndex j = 0; j < CFArrayGetCount(items); j++) {
                AXUIElementRef item = CFArrayGetValueAtIndex(items, j);
                CFTypeRef url = NULL, label = NULL;
                AXUIElementCopyAttributeValue(item, kAXURLAttribute, &url);
                AXUIElementCopyAttributeValue(item, CFSTR("AXStatusLabel"), &label);
                if (url && label && CFGetTypeID(label) == CFStringGetTypeID() && CFStringGetLength(label) > 0)
                    badges[((__bridge NSURL *)url).path.stringByStandardizingPath] = (__bridge NSString *)label;
                if (url) CFRelease(url);
                if (label) CFRelease(label);
            }
            CFRelease(items);
        }
        CFRelease(children);
    }
    CFRelease(app);
    return badges;
}

// ---------- Modell ----------

typedef NS_ENUM(NSInteger, DKKind) { DKKindApp, DKKindFolder, DKKindSeparator };

@interface DKItem : NSObject
@property DKKind kind;
@property(strong) NSURL *url;
@property(strong) NSString *name;
@property(strong) NSImage *icon;
@property(strong) NSRunningApplication *app; // nil = läuft nicht
@property BOOL pinned;
@property BOOL fixed; // Dateimanager: immer ganz vorn, nicht verschiebbar
@property(copy) NSString *badge;
@property(strong) NSImage *styledIcon; // Symbol im Stil des Designs (Terminal), zwischengespeichert
@property(copy) NSString *styledKey;
@end
@implementation DKItem
@end

// ---------- Designs ----------
//
// Default   – flach, einfarbig, ohne Rahmen und Schatten; Hervorhebung mit vier Eck-Klammern
// Terminal  – grüner Phosphor-Monitor: schwarz, Symbole einfarbig grün, feine Scanlines
//
// Unabhängig davon der Modus: „Dock“ (schwebend, Symbole) oder „Linux“ (Taskleiste über die
// ganze Bildschirmkante, laufende Apps als Schaltflächen mit Namen, Uhr rechts).

static NSColor *rgb(unsigned hex) {
    return [NSColor colorWithSRGBRed:((hex >> 16) & 0xff) / 255.0 green:((hex >> 8) & 0xff) / 255.0 blue:(hex & 0xff) / 255.0 alpha:1];
}
static void fill(NSColor *c, NSRect r) {
    [c setFill];
    NSRectFillUsingOperation(r, NSCompositingOperationSourceOver);
}
static BOOL isTerminal(void) { return gTheme == DKThemeTerminal; }

#define TERM_GREEN 0x33ff66
static const CGFloat kBracket = 2; // Strichstärke der Eck-Klammern
static const CGFloat kPx = 1;      // Pixelgröße des Terminal-Rahmens (1 pt = 2 Retina-Pixel)

// Kasten mit Treppen-Ecken und 1-Pixel-Rahmen (Pixelart-Look).
static void pixelBox(NSRect r, CGFloat u, NSColor *bg, NSColor *border) {
    CGFloat x = NSMinX(r), y = NSMinY(r), w = NSWidth(r), h = NSHeight(r);
    fill(bg, NSMakeRect(x + u, y + u, w - 2 * u, h - 2 * u));
    fill(border, NSMakeRect(x + 2 * u, y, w - 4 * u, u));
    fill(border, NSMakeRect(x + 2 * u, y + h - u, w - 4 * u, u));
    fill(border, NSMakeRect(x, y + 2 * u, u, h - 4 * u));
    fill(border, NSMakeRect(x + w - u, y + 2 * u, u, h - 4 * u));
    fill(border, NSMakeRect(x + u, y + u, u, u));
    fill(border, NSMakeRect(x + w - 2 * u, y + u, u, u));
    fill(border, NSMakeRect(x + u, y + h - 2 * u, u, u));
    fill(border, NSMakeRect(x + w - 2 * u, y + h - 2 * u, u, u));
}

// Vordergrund- und Akzentfarben des Designs
static NSColor *fgColor(CGFloat alpha) {
    return isTerminal() ? [rgb(TERM_GREEN) colorWithAlphaComponent:alpha] : [NSColor.labelColor colorWithAlphaComponent:alpha];
}

// Symbol als Bitmap mit n×n Pixeln, Pixel einzeln nachbearbeitet.
typedef void (^DKPixelFn)(unsigned char *px); // RGBA, vormultipliziert
static NSImage *processedIcon(NSImage *src, CGFloat size, NSInteger n, DKPixelFn fn) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                    pixelsWide:n
                                                                    pixelsHigh:n
                                                                 bitsPerSample:8
                                                               samplesPerPixel:4
                                                                      hasAlpha:YES
                                                                      isPlanar:NO
                                                                colorSpaceName:NSDeviceRGBColorSpace
                                                                   bytesPerRow:n * 4
                                                                  bitsPerPixel:32];
    rep.size = NSMakeSize(size, size);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    NSGraphicsContext.currentContext = ctx;
    ctx.imageInterpolation = NSImageInterpolationHigh;
    [src drawInRect:NSMakeRect(0, 0, size, size) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
    [ctx flushGraphics];
    [NSGraphicsContext restoreGraphicsState];
    unsigned char *d = rep.bitmapData;
    for (NSInteger i = 0; i < n * n; i++) fn(d + i * 4);
    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(size, size)];
    [img addRepresentation:rep];
    return img;
}

static NSImage *DKStyledIcon(DKItem *it, CGFloat size) {
    if (gTheme != DKThemeTerminal) return it.icon;
    NSString *key = [NSString stringWithFormat:@"%ld-%.0f", (long)gTheme, size];
    if ([it.styledKey isEqualToString:key] && it.styledIcon) return it.styledIcon;
    NSImage *img;
    {
        // Einfarbig grün nach Helligkeit, wie auf einem Phosphor-Monitor.
        img = processedIcon(it.icon, size, (NSInteger)(size * 2), ^(unsigned char *p) {
          int a = p[3];
          if (!a) return;
          double l = (0.30 * p[0] + 0.59 * p[1] + 0.11 * p[2]) * 1.12 + 0.10 * a;
          l = MIN(l, a);
          p[0] = (unsigned char)(l * 0.28); // leicht entsättigt statt Neon
          p[1] = (unsigned char)l;
          p[2] = (unsigned char)(l * 0.48);
        });
    }
    it.styledIcon = img;
    it.styledKey = key;
    return img;
}

static void DKDrawPanel(NSRect b) {
    if (isTerminal()) { // Pixel-Rahmen mit Treppen-Ecken
        pixelBox(b, kPx, [NSColor colorWithWhite:0.02 alpha:0.96], fgColor(0.6));
        return;
    }
    NSColor *bg = [NSColor.windowBackgroundColor colorWithAlphaComponent:0.82];
    if (gLinux) { // Taskleiste: eckig, bündig an der Bildschirmkante, feine Linie zur Bildschirmmitte hin
        fill(bg, b);
        NSRect edge = gPos == DKPosLeft    ? NSMakeRect(NSMaxX(b) - 1, 0, 1, NSHeight(b))
                      : gPos == DKPosRight ? NSMakeRect(0, 0, 1, NSHeight(b))
                                           : NSMakeRect(0, NSMaxY(b) - 1, NSWidth(b), 1);
        fill([NSColor.labelColor colorWithAlphaComponent:0.12], edge);
        return;
    }
    [bg setFill];
    [[NSBezierPath bezierPathWithRoundedRect:b xRadius:9 yRadius:9] fill];
}

static void DKDrawSeparator(NSRect b, NSRect ir) {
    BOOL v = isVertical();
    CGFloat mid = floor(v ? NSMidY(b) : NSMidX(b));
    NSRect line = v ? NSMakeRect(NSMinX(ir) + 4, mid, NSWidth(ir) - 8, 1) : NSMakeRect(mid, NSMinY(ir) + 4, 1, NSHeight(ir) - 8);
    if (isTerminal()) {
        for (CGFloat t = 0; t < (v ? NSWidth(line) : NSHeight(line)); t += 4)
            fill(fgColor(0.6), v ? NSMakeRect(NSMinX(line) + t, mid, 2, 1) : NSMakeRect(mid, NSMinY(line) + t, 1, 2));
        return;
    }
    fill(fgColor(0.18), line);
}

// Hervorhebung: vier Eck-Klammern um r (Default) bzw. grüne Fläche (Terminal).
static void DKDrawHover(NSRect r, BOOL drop) {
    if (isTerminal()) {
        fill(fgColor(drop ? 0.25 : 0.12), r);
        return;
    }
    NSColor *c = drop ? NSColor.controlAccentColor : fgColor(0.85);
    CGFloat l = 4 * kBracket, u = kBracket;
    CGFloat x0 = NSMinX(r), y0 = NSMinY(r), x1 = NSMaxX(r), y1 = NSMaxY(r);
    fill(c, NSMakeRect(x0, y0, l, u)), fill(c, NSMakeRect(x0, y0, u, l));
    fill(c, NSMakeRect(x1 - l, y0, l, u)), fill(c, NSMakeRect(x1 - u, y0, u, l));
    fill(c, NSMakeRect(x0, y1 - u, l, u)), fill(c, NSMakeRect(x0, y1 - l, u, l));
    fill(c, NSMakeRect(x1 - l, y1 - u, l, u)), fill(c, NSMakeRect(x1 - u, y1 - l, u, l));
}

// Anzeige „läuft“ – immer auf der Seite zum Bildschirmrand, Länge len entlang der Kante.
static void DKDrawRunning(NSRect b, NSRect ir, CGFloat len) {
    NSPoint c;
    switch (gPos) {
    case DKPosLeft: c = NSMakePoint(3.5, NSMidY(ir)); break;
    case DKPosRight: c = NSMakePoint(NSMaxX(b) - 3.5, NSMidY(ir)); break;
    default: c = NSMakePoint(NSMidX(ir), 3.5);
    }
    BOOL v = isVertical();
    CGFloat t = isTerminal() ? 1.5 : 2;
    NSRect r = v ? NSMakeRect(c.x - t / 2, c.y - len / 2, t, len) : NSMakeRect(c.x - len / 2, c.y - t / 2, len, t);
    [fgColor(isTerminal() ? 0.9 : 0.55) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:r xRadius:isTerminal() ? 0 : 1 yRadius:isTerminal() ? 0 : 1] fill];
}

static void DKDrawScanlines(NSRect b) {
    [[NSColor colorWithWhite:0 alpha:0.20] setFill];
    for (CGFloat y = 0; y < NSHeight(b); y += 2) NSRectFillUsingOperation(NSMakeRect(0, y, NSWidth(b), 1), NSCompositingOperationSourceOver);
}

// Kennzeichen; Mittelpunkt der rechten oberen Ecke bei corner.
static void DKDrawBadge(NSString *badge, NSPoint corner) {
    if (isTerminal()) {
        NSString *text = [NSString stringWithFormat:@"[%@]", badge];
        NSDictionary *a = @{
            NSFontAttributeName : [NSFont fontWithName:@"Menlo-Bold" size:10] ?: [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightBold],
            NSForegroundColorAttributeName : rgb(TERM_GREEN)
        };
        NSSize ts = [text sizeWithAttributes:a];
        CGFloat h = 13, w = ceil(ts.width) + 2;
        NSRect br = NSMakeRect(corner.x - w, corner.y - h, w, h);
        fill(NSColor.blackColor, br);
        [text drawAtPoint:NSMakePoint(NSMidX(br) - ts.width / 2, NSMidY(br) - ts.height / 2) withAttributes:a];
        return;
    }
    NSDictionary *a = @{
        NSFontAttributeName : [NSFont systemFontOfSize:9 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName : NSColor.windowBackgroundColor
    };
    NSSize ts = [badge sizeWithAttributes:a];
    CGFloat h = 13, w = MAX(h, ceil(ts.width) + 6);
    NSRect br = NSMakeRect(corner.x - w, corner.y - h, w, h);
    [NSColor.labelColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:br xRadius:h / 2 yRadius:h / 2] fill];
    [badge drawAtPoint:NSMakePoint(NSMidX(br) - ts.width / 2, NSMidY(br) - ts.height / 2) withAttributes:a];
}

@class DKItemView, DKContentView;

@interface DKController : NSObject <NSDraggingSource>
- (void)itemEntered:(DKItemView *)v;
- (void)itemExited:(DKItemView *)v;
- (void)itemClicked:(DKItemView *)v;
- (void)beginDragOf:(DKItemView *)v event:(NSEvent *)e;
- (NSMenu *)menuForItem:(DKItem *)item;
- (NSDragOperation)dragUpdated:(id<NSDraggingInfo>)info in:(DKContentView *)cv;
- (void)dragExited:(DKContentView *)cv;
- (BOOL)performDrop:(id<NSDraggingInfo>)info in:(DKContentView *)cv;
@end

// ---------- Symbol ----------

@interface DKItemView : NSView
@property(strong) DKItem *item;
@property(weak) DKController *owner;
@property CGFloat iconSize;
@property(nonatomic) BOOL hovered;
@property(nonatomic) BOOL dropTarget; // Dateien schweben über dieser App
@property BOOL wide;                  // Taskleiste: Schaltfläche mit Symbol und Name
@end

@implementation DKItemView {
    NSPoint _downAt;
    BOOL _dragStarted;
}

- (instancetype)initWithItem:(DKItem *)item iconSize:(CGFloat)size owner:(DKController *)owner {
    CGFloat along = item.kind == DKKindSeparator ? kSepW : size + kItemPad, across = size + 2 * kPadV;
    self = [super initWithFrame:isVertical() ? NSMakeRect(0, 0, across, along) : NSMakeRect(0, 0, along, across)];
    _item = item;
    _iconSize = size;
    _owner = owner;
    if (item.kind != DKKindSeparator) {
        self.toolTip = item.name;
        [self addTrackingArea:[[NSTrackingArea alloc]
                                  initWithRect:NSZeroRect
                                       options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways |
                                               NSTrackingInVisibleRect
                                         owner:self
                                      userInfo:nil]];
    }
    return self;
}

- (NSRect)iconRect {
    NSSize b = self.bounds.size;
    if (gLinux)
        return _wide ? NSMakeRect(10, floor((b.height - _iconSize) / 2), _iconSize, _iconSize)
                     : NSMakeRect(floor((b.width - _iconSize) / 2), floor((b.height - _iconSize) / 2), _iconSize, _iconSize);
    if (isVertical()) return NSMakeRect(kPadV, floor((self.bounds.size.height - _iconSize) / 2), _iconSize, _iconSize);
    return NSMakeRect(floor((self.bounds.size.width - _iconSize) / 2), kPadV, _iconSize, _iconSize);
}

// Anker für Vorschau/Downloads: in der Taskleiste die ganze Schaltfläche.
- (NSRect)iconRectOnScreen {
    NSRect r = gLinux ? self.bounds : [self iconRect];
    return [self.window convertRectToScreen:[self convertRect:r toView:nil]];
}

- (void)drawRect:(NSRect)dirty {
    NSRect ir = [self iconRect];
    if (_item.kind == DKKindSeparator) {
        DKDrawSeparator(self.bounds, ir);
        return;
    }
    if (gLinux) {
        [self drawTask:ir];
        return;
    }
    // Hervorhebung beim Überfahren – Teil des Dock-Fensters, verschwindet also mit ihm.
    // Bis zu 4 pt Abstand zum Symbol, aber innerhalb der eigenen View (sonst abgeschnitten).
    if (_hovered || _dropTarget) DKDrawHover(NSIntersectionRect(NSInsetRect(ir, -2 * kBracket, -2 * kBracket), self.bounds), _dropTarget);
    [DKStyledIcon(_item, _iconSize) drawInRect:ir fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    if (isTerminal()) DKDrawScanlines(self.bounds);
    if (_item.app) DKDrawRunning(self.bounds, ir, isTerminal() ? 6 : 10);
    if (_item.badge.length) DKDrawBadge(_item.badge, NSMakePoint(NSMaxX(ir) + 2, NSMaxY(ir) + 2));
}

// Taskleisten-Schaltfläche: aktive App hinterlegt und unterstrichen, laufende Apps mit Namen.
- (void)drawTask:(NSRect)ir {
    NSRect btn = isVertical() ? NSInsetRect(self.bounds, 3, 2) : NSInsetRect(self.bounds, 2, 3);
    BOOL active = _item.app.active;
    if (active) {
        [fgColor(isTerminal() ? 0.16 : 0.10) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:btn xRadius:isTerminal() ? 0 : 4 yRadius:isTerminal() ? 0 : 4] fill];
        if (_wide) fill(isTerminal() ? fgColor(0.9) : NSColor.controlAccentColor, NSMakeRect(NSMinX(btn) + 4, 0, NSWidth(btn) - 8, 2));
    }
    if (_hovered || _dropTarget) DKDrawHover(btn, _dropTarget);
    [DKStyledIcon(_item, _iconSize) drawInRect:ir fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];

    CGFloat right = NSMaxX(btn) - 6;
    if (_item.badge.length) {
        CGFloat bw = MAX(13, [_item.badge sizeWithAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:9 weight:NSFontWeightSemibold]}].width + 6);
        if (_wide) {
            DKDrawBadge(_item.badge, NSMakePoint(right, NSMidY(btn) + 6.5));
            right -= bw + (isTerminal() ? 14 : 4);
        } else {
            DKDrawBadge(_item.badge, NSMakePoint(NSMaxX(btn), NSMaxY(btn)));
        }
    }
    if (_wide && right - NSMaxX(ir) > 24) {
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
        ps.lineBreakMode = NSLineBreakByTruncatingTail;
        NSFont *font = isTerminal() ? [NSFont fontWithName:@"Menlo" size:11] ?: [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular]
                                    : [NSFont systemFontOfSize:12 weight:active ? NSFontWeightMedium : NSFontWeightRegular];
        NSDictionary *a = @{NSFontAttributeName : font, NSForegroundColorAttributeName : fgColor(active ? 1 : 0.75), NSParagraphStyleAttributeName : ps};
        CGFloat lh = ceil(font.ascender - font.descender);
        [_item.name drawInRect:NSMakeRect(NSMaxX(ir) + 7, floor(NSMidY(btn) - lh / 2), right - NSMaxX(ir) - 7, lh) withAttributes:a];
    } else if (_item.app && !_wide) {
        DKDrawRunning(self.bounds, ir, 6);
    }
    if (isTerminal()) DKDrawScanlines(self.bounds);
}

- (void)setHovered:(BOOL)hovered {
    _hovered = hovered;
    self.needsDisplay = YES;
}
- (void)setDropTarget:(BOOL)dropTarget {
    _dropTarget = dropTarget;
    self.needsDisplay = YES;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseEntered:(NSEvent *)e {
    self.hovered = YES;
    [_owner itemEntered:self];
}
- (void)mouseExited:(NSEvent *)e {
    self.hovered = NO;
    [_owner itemExited:self];
}
- (void)mouseDown:(NSEvent *)e {
    _downAt = e.locationInWindow;
    _dragStarted = NO;
}
- (void)mouseDragged:(NSEvent *)e {
    if (_dragStarted || _item.kind == DKKindSeparator || _item.fixed) return;
    if (hypot(e.locationInWindow.x - _downAt.x, e.locationInWindow.y - _downAt.y) < 4) return;
    _dragStarted = YES;
    [_owner beginDragOf:self event:e];
}
- (void)mouseUp:(NSEvent *)e {
    if (!_dragStarted && _item.kind != DKKindSeparator &&
        NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.bounds))
        [_owner itemClicked:self];
    _dragStarted = NO;
}
- (NSMenu *)menuForEvent:(NSEvent *)e {
    return _item.kind == DKKindSeparator ? nil : [_owner menuForItem:_item];
}
@end

// ---------- Inhalt des Dock-Fensters: Hintergrund + Ablageziel ----------

@interface DKContentView : NSView
@property(weak) DKController *owner;
@property(strong) NSView *marker; // Einfügemarke beim Ziehen
- (void)applyTheme;
@end

@implementation DKContentView
- (instancetype)initWithOwner:(DKController *)owner {
    self = [super initWithFrame:NSZeroRect];
    _owner = owner;
    self.wantsLayer = YES;
    _marker = [NSView new];
    _marker.wantsLayer = YES;
    _marker.layer.backgroundColor = NSColor.controlAccentColor.CGColor;
    _marker.layer.cornerRadius = 1;
    _marker.hidden = YES;
    [self registerForDraggedTypes:@[ kDragType, NSPasteboardTypeFileURL ]];
    [self applyTheme];
    return self;
}
- (void)applyTheme {
    self.needsDisplay = YES;
    for (NSView *v in self.subviews) v.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirty {
    DKDrawPanel(self.bounds);
}
- (NSArray<DKItemView *> *)itemViews {
    NSMutableArray *views = [NSMutableArray array];
    for (NSView *v in self.subviews)
        if ([v isKindOfClass:DKItemView.class]) [views addObject:v];
    return views;
}
- (void)showMarkerAt:(CGFloat)c {
    if (!_marker.superview) [self addSubview:_marker];
    _marker.frame = isVertical() ? NSMakeRect(kPadV, c - 1, self.bounds.size.width - 2 * kPadV, 2)
                                 : NSMakeRect(c - 1, kPadV, 2, self.bounds.size.height - 2 * kPadV);
    _marker.hidden = NO;
}
- (void)hideMarker { _marker.hidden = YES; }
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info { return [_owner dragUpdated:info in:self]; }
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info { return [_owner dragUpdated:info in:self]; }
- (void)draggingExited:(id<NSDraggingInfo>)info { [_owner dragExited:self]; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info { return [_owner performDrop:info in:self]; }
@end

// ---------- Uhr rechts in der Taskleiste ----------

@interface DKClockView : NSView
@end

@implementation DKClockView {
    NSTimer *_timer;
    NSDateFormatter *_time, *_date;
}
- (void)viewDidMoveToWindow {
    [_timer invalidate];
    _timer = nil;
    if (!self.window) return;
    _time = [NSDateFormatter new];
    _time.dateFormat = @"HH:mm";
    _date = [NSDateFormatter new];
    _date.locale = [NSLocale localeWithLocaleIdentifier:@"de_DE"];
    _date.dateFormat = @"EE d. MMM";
    // Zur vollen Minute neu zeichnen, dann jede Minute.
    NSDate *now = [NSDate date];
    NSTimeInterval toNext = 60 - fmod(now.timeIntervalSinceReferenceDate, 60);
    __weak DKClockView *weakSelf = self;
    _timer = [[NSTimer alloc] initWithFireDate:[now dateByAddingTimeInterval:toNext + 0.05]
                                      interval:60
                                       repeats:YES
                                         block:^(NSTimer *t) { weakSelf.needsDisplay = YES; }];
    _timer.tolerance = 1;
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}
- (void)drawRect:(NSRect)dirty {
    NSDate *now = [NSDate date];
    NSFont *tf = isTerminal() ? [NSFont fontWithName:@"Menlo-Bold" size:12] ?: [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightBold]
                              : [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
    NSFont *df = isTerminal() ? [NSFont fontWithName:@"Menlo" size:11] ?: [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular]
                              : [NSFont systemFontOfSize:12];
    NSString *t = [_time stringFromDate:now], *d = [_date stringFromDate:now];
    NSDictionary *ta = @{NSFontAttributeName : tf, NSForegroundColorAttributeName : fgColor(1)};
    NSDictionary *da = @{NSFontAttributeName : df, NSForegroundColorAttributeName : fgColor(0.6)};
    CGFloat tw = ceil([t sizeWithAttributes:ta].width), dw = ceil([d sizeWithAttributes:da].width);
    CGFloat x = NSWidth(self.bounds) - 12 - tw;
    [t drawAtPoint:NSMakePoint(x, floor((NSHeight(self.bounds) - (tf.ascender - tf.descender)) / 2)) withAttributes:ta];
    [d drawAtPoint:NSMakePoint(x - 8 - dw, floor((NSHeight(self.bounds) - (df.ascender - df.descender)) / 2)) withAttributes:da];
    if (isTerminal()) DKDrawScanlines(self.bounds);
}
@end

// ---------- Dock-Fenster (eins je Bildschirm) ----------

@interface DKDockWindow : NSPanel
@property(strong) NSScreen *dkScreen;
@property BOOL shown;
@property(strong) NSTimer *hideTimer;
@property(strong) NSPanel *edge; // unsichtbarer Auslöser an der Bildschirmkante
@end

@implementation DKDockWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// Inhalt des Kanten-Fensters: meldet, wenn die Maus (auch beim Ziehen aus dem Finder) die
// Bildschirmkante erreicht. Ersetzt die Überwachung aller Mausbewegungen, solange das Dock aus ist.
@interface DKEdgeView : NSView
@property(weak) DKController *owner;
@end

@interface DKController ()
- (void)edgeReached;
@end

@implementation DKEdgeView
- (instancetype)initWithOwner:(DKController *)owner {
    self = [super initWithFrame:NSZeroRect];
    _owner = owner;
    [self addTrackingArea:[[NSTrackingArea alloc]
                              initWithRect:NSZeroRect
                                   options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                     owner:self
                                  userInfo:nil]];
    [self registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]];
    return self;
}
- (void)mouseEntered:(NSEvent *)e { [_owner edgeReached]; }
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    [_owner edgeReached];
    return NSDragOperationNone;
}
@end

// ---------- Steuerung ----------

typedef NS_ENUM(NSInteger, DKDropAction) { DKDropNone, DKDropMove, DKDropOpenWith, DKDropAddApps, DKDropAddFolders };

@implementation DKController {
    NSMutableArray<DKDockWindow *> *_windows;
    NSArray<DKItem *> *_items;
    NSMutableArray<NSString *> *_appOrder; // Reihenfolge der Apps im Dock (angeheftet + laufend)
    NSSet<NSString *> *_wasRunning;         // laufende Apps beim letzten Aufbau (erkennt neu gestartete)
    NSDictionary<NSString *, NSString *> *_badges;
    NSTimer *_hoverTimer, *_badgeTimer;
    dispatch_queue_t _badgeQueue;
    BOOL _badgeBusy;
    DKDockWindow *_popupWindow; // Dock, zu dem die offene Vorschau/Liste gehört
    DKDockWindow *_holdWindow;  // Dock, über dem gerade gezogen wird – bleibt sichtbar
    BOOL _alwaysVisible;
    BOOL _suppressed; // nach einer Auswahl: nicht wieder einblenden, bis die Maus das Dock verlassen hat
    // Ziehen
    DKItem *_dragItem;
    DKDropAction _dropAction;
    NSInteger _dropIndex;
    DKItemView *_dropTargetView;
    // Mausbewegungen – nur solange ein Dock sichtbar ist (siehe updateMouseMonitor)
    id _moveMonitor, _moveMonitorLocal;
    // Kürzel: doppelt tippen (Sondertaste _tapFlag) oder Tastenkombination (_hotKey)
    NSEventModifierFlags _tapFlag;
    id _flagsMonitor;
    EventHotKeyRef _hotKey;
    BOOL _tapDown, _tapClean;
    NSTimeInterval _tapDownAt, _lastTapAt;
    dispatch_source_t _sigterm;
}

- (void)start {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (![d objectForKey:kPinnedAppsKey]) { // erster Start: Einträge aus dem System-Dock übernehmen
        [d setObject:systemDockPaths(@"persistent-apps") forKey:kPinnedAppsKey];
        [d setObject:systemDockPaths(@"persistent-others") forKey:kPinnedOthersKey];
    }
    _alwaysVisible = [d boolForKey:kAlwaysVisibleKey];
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge id)kAXTrustedCheckOptionPrompt : @YES});

    [self loadSettings];
    preview_init();
    downloads_init();
    setSystemDockHidden(YES);
    _windows = [NSMutableArray array];
    [self rebuild];

    // Kennzeichen werden nur gelesen, solange ein Dock sichtbar ist (siehe updateBadgeTimer).
    [self refreshBadges];

    NSNotificationCenter *wc = NSWorkspace.sharedWorkspace.notificationCenter;
    [wc addObserver:self selector:@selector(rebuild) name:NSWorkspaceDidLaunchApplicationNotification object:nil];
    [wc addObserver:self selector:@selector(rebuild) name:NSWorkspaceDidTerminateApplicationNotification object:nil];
    [wc addObserver:self selector:@selector(activeAppChanged) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self
           selector:@selector(layoutWindows)
               name:NSApplicationDidChangeScreenParametersNotification
             object:nil];
    [nc addObserver:self selector:@selector(updateVisibility) name:DKPopupDidHideNotification object:nil];
    [nc addObserver:self selector:@selector(settingsChanged) name:kSettingsNotification object:nil];

    // Beim Beenden das System-Dock wiederherstellen – auch bei `pkill`.
    [nc addObserverForName:NSApplicationWillTerminateNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *n) {
                  setSystemDockHidden(NO);
                }];
    signal(SIGTERM, SIG_IGN);
    _sigterm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_sigterm, ^{
      setSystemDockHidden(NO);
      exit(0);
    });
    dispatch_resume(_sigterm);

    [self applyToggleKey];
}

// Mausbewegungen verfolgen, solange das Dock sichtbar ist (zum Ausblenden), nach einer Auswahl
// gesperrt ist oder eine Vorschau offen ist. Sonst meldet nur das Kanten-Fenster die Maus –
// im Leerlauf weckt keine Mausbewegung die App.
- (void)updateMouseMonitor {
    BOOL anyShown = NO;
    for (DKDockWindow *w in _windows) anyShown |= w.shown;
    BOOL need = !_alwaysVisible && (anyShown || _suppressed || _holdWindow || preview_visible() || downloads_visible());
    if (need && !_moveMonitor) {
        _moveMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged
                                                              handler:^(NSEvent *e) {
                                                                [self updateVisibility];
                                                              }];
        _moveMonitorLocal = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMouseMoved
                                                                  handler:^NSEvent *(NSEvent *e) {
                                                                    [self updateVisibility];
                                                                    return e;
                                                                  }];
    } else if (!need && _moveMonitor) {
        [NSEvent removeMonitor:_moveMonitor];
        [NSEvent removeMonitor:_moveMonitorLocal];
        _moveMonitor = _moveMonitorLocal = nil;
    }
}

- (void)edgeReached {
    [self updateVisibility];
    [self updateMouseMonitor];
}

// ---------- Inhalt ----------

- (void)loadSettings {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *pos = [d stringForKey:kPositionKey], *theme = [d stringForKey:kThemeKey];
    gPos = [pos isEqualToString:@"left"] ? DKPosLeft : [pos isEqualToString:@"right"] ? DKPosRight : DKPosBottom;
    gTheme = [theme isEqualToString:@"terminal"] ? DKThemeTerminal : DKThemeDefault; // alles andere (auch alte Designs) → Default
    gLinux = [[d stringForKey:kModeKey] isEqualToString:@"linux"];
}

- (void)settingsChanged {
    [self loadSettings];
    [self applyToggleKey];
    preview_hide();
    downloads_hide();
    [self rebuild]; // Dateimanager kann sich geändert haben
    // Kurz zeigen, wie es jetzt aussieht.
    for (DKDockWindow *w in _windows) [self setWindow:w shown:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      [self updateVisibility];
      for (DKDockWindow *w in self->_windows)
          if (![self wantsShown:w mouse:NSEvent.mouseLocation]) [self setWindow:w shown:NO];
    });
}

- (DKItem *)appItem:(NSString *)path app:(NSRunningApplication *)app pinned:(BOOL)pinned {
    DKItem *it = [DKItem new];
    it.kind = DKKindApp;
    it.url = [NSURL fileURLWithPath:path];
    it.app = app;
    it.pinned = pinned;
    it.badge = _badges[path];
    it.icon = app.icon ?: [NSWorkspace.sharedWorkspace iconForFile:path];
    it.name = app.localizedName ?: [NSFileManager.defaultManager displayNameAtPath:path].stringByDeletingPathExtension;
    return it;
}

- (NSSet<NSString *> *)pinnedApps {
    return [NSSet setWithArray:[NSUserDefaults.standardUserDefaults stringArrayForKey:kPinnedAppsKey] ?: @[]];
}

- (NSMutableArray<NSString *> *)folders {
    return [[NSUserDefaults.standardUserDefaults stringArrayForKey:kPinnedOthersKey] mutableCopy]
               ?: [NSMutableArray array];
}

// Angeheftete Apps in der aktuellen Dock-Reihenfolge speichern.
- (void)savePinned:(NSSet<NSString *> *)pinned {
    NSMutableArray *ordered = [NSMutableArray array];
    for (NSString *p in _appOrder)
        if ([pinned containsObject:p]) [ordered addObject:p];
    [NSUserDefaults.standardUserDefaults setObject:ordered forKey:kPinnedAppsKey];
}

- (void)rebuild {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSFileManager *fm = NSFileManager.defaultManager;
    // Der Dateimanager hat seinen festen Platz vorn und taucht in den übrigen Bereichen nicht auf.
    NSString *fmPath = dock_file_manager_path();
    NSMutableArray<NSString *> *pinnedList = [[d stringArrayForKey:kPinnedAppsKey] ?: @[] mutableCopy];
    [pinnedList removeObject:fmPath];
    NSSet<NSString *> *pinned = [NSSet setWithArray:pinnedList];

    NSMutableDictionary<NSString *, NSRunningApplication *> *running = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *runningPaths = [NSMutableArray array];
    NSRunningApplication *fmApp = nil;
    for (NSRunningApplication *ra in NSWorkspace.sharedWorkspace.runningApplications) {
        if (ra.activationPolicy != NSApplicationActivationPolicyRegular || !ra.bundleURL) continue;
        NSString *path = ra.bundleURL.path.stringByStandardizingPath;
        if ([path isEqualToString:fmPath]) fmApp = fmApp ?: ra;
        if ([path isEqualToString:fmPath] || [ra.bundleIdentifier isEqualToString:kFinderID]) continue; // Finder nicht im Dock
        running[path] = ra;
        [runningPaths addObject:path];
    }

    // Reihenfolge fortschreiben: Beendete, nicht angeheftete Apps raus, neue rechts anhängen.
    if (!_appOrder) _appOrder = [pinnedList mutableCopy];
    [_appOrder removeObject:fmPath];
    for (NSString *p in [_appOrder copy])
        if ((![pinned containsObject:p] && !running[p]) || ![fm fileExistsAtPath:p]) [_appOrder removeObject:p];
    for (NSString *p in pinnedList)
        if (![_appOrder containsObject:p] && [fm fileExistsAtPath:p]) [_appOrder addObject:p];
    for (NSString *p in runningPaths)
        if (![_appOrder containsObject:p]) [_appOrder addObject:p];

    // Bereiche: angeheftete, nicht laufende Apps │ laufende Apps │ Ordner.
    // _appOrder folgt dieser Reihenfolge, damit Ziehen/Einfügen die richtigen Positionen trifft.
    // Eine App, die gerade gestartet wurde, kommt ans Ende der laufenden.
    NSMutableArray<NSString *> *idle = [NSMutableArray array], *active = [NSMutableArray array], *started = [NSMutableArray array];
    for (NSString *p in _appOrder) {
        if (!running[p]) [idle addObject:p];
        else if (_wasRunning && ![_wasRunning containsObject:p]) [started addObject:p];
        else [active addObject:p];
    }
    [active addObjectsFromArray:started];
    _appOrder = [[idle arrayByAddingObjectsFromArray:active] mutableCopy];
    _wasRunning = [NSSet setWithArray:active];

    NSMutableArray<NSArray<DKItem *> *> *groups = [NSMutableArray array];
    if ([fm fileExistsAtPath:fmPath]) {
        DKItem *it = [self appItem:fmPath app:fmApp pinned:YES];
        it.fixed = YES;
        [groups addObject:@[ it ]];
    }
    NSMutableArray<DKItem *> *group = [NSMutableArray array];
    for (NSString *p in idle) [group addObject:[self appItem:p app:nil pinned:YES]];
    [groups addObject:group];
    group = [NSMutableArray array];
    for (NSString *p in active) [group addObject:[self appItem:p app:running[p] pinned:[pinned containsObject:p]]];
    [groups addObject:group];

    NSMutableArray<DKItem *> *folders = [NSMutableArray array];
    for (NSString *p in [self folders]) {
        if (![fm fileExistsAtPath:p]) continue;
        DKItem *it = [DKItem new];
        it.kind = DKKindFolder;
        it.url = [NSURL fileURLWithPath:p];
        it.pinned = YES;
        it.icon = [NSWorkspace.sharedWorkspace iconForFile:p];
        it.name = [fm displayNameAtPath:p];
        [folders addObject:it];
    }
    [groups addObject:folders];

    // Bereiche mit Trennern verbinden, leere Bereiche auslassen.
    NSMutableArray<DKItem *> *items = [NSMutableArray array];
    for (NSArray<DKItem *> *g in groups) {
        if (!g.count) continue;
        if (items.count) {
            DKItem *sep = [DKItem new];
            sep.kind = DKKindSeparator;
            [items addObject:sep];
        }
        [items addObjectsFromArray:g];
    }

    _items = items;
    [self layoutWindows];
}

// Liest die Kennzeichen im Hintergrund (Bedienungshilfen-Abfragen an das Dock dauern
// einige Millisekunden) und übernimmt sie danach auf dem Main-Thread.
- (void)refreshBadges {
    if (_badgeBusy) return;
    _badgeBusy = YES;
    // Bei Bedarf anlegen: Im Immer-an-Modus wird schon beim Aufbau eingeblendet.
    if (!_badgeQueue) _badgeQueue = dispatch_queue_create("dock.badges", DISPATCH_QUEUE_SERIAL);
    dispatch_async(_badgeQueue, ^{
      NSDictionary *badges = systemDockBadges();
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_badgeBusy = NO;
        if ([badges isEqualToDictionary:self->_badges ?: @{}]) return;
        self->_badges = badges;
        for (DKItem *it in self->_items)
            if (it.kind == DKKindApp) it.badge = badges[it.url.path];
        for (DKDockWindow *w in self->_windows)
            for (DKItemView *v in [(DKContentView *)w.contentView itemViews]) v.needsDisplay = YES;
      });
    });
}

// Timer nur, solange mindestens ein Dock sichtbar ist; beim Einblenden sofort aktualisieren.
- (void)updateBadgeTimer {
    BOOL anyShown = NO;
    for (DKDockWindow *w in _windows) anyShown |= w.shown;
    if (anyShown && !_badgeTimer) {
        [self refreshBadges];
        _badgeTimer = [NSTimer scheduledTimerWithTimeInterval:kBadgeInterval
                                                       target:self
                                                     selector:@selector(refreshBadges)
                                                     userInfo:nil
                                                      repeats:YES];
        _badgeTimer.tolerance = 0.5;
    } else if (!anyShown && _badgeTimer) {
        [_badgeTimer invalidate];
        _badgeTimer = nil;
    }
}

// Ein Dock-Fenster je Bildschirm anlegen und mit Symbolen füllen.
- (void)layoutWindows {
    NSArray<NSScreen *> *screens = NSScreen.screens;
    while (_windows.count > screens.count) {
        [_windows.lastObject.edge orderOut:nil];
        [_windows.lastObject orderOut:nil];
        [_windows removeLastObject];
    }
    while (_windows.count < screens.count) [_windows addObject:[self makeWindow]];
    for (NSUInteger i = 0; i < screens.count; i++) [self layoutWindow:_windows[i] screen:screens[i]];
    [self updateVisibility];
}

- (DKDockWindow *)makeWindow {
    DKDockWindow *w = [[DKDockWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                                      styleMask:NSWindowStyleMaskBorderless |
                                                                NSWindowStyleMaskNonactivatingPanel
                                                        backing:NSBackingStoreBuffered
                                                          defer:NO];
    w.level = CGWindowLevelForKey(kCGDockWindowLevelKey);
    w.opaque = NO;
    w.backgroundColor = NSColor.clearColor;
    w.hasShadow = NO;
    w.hidesOnDeactivate = NO;
    w.acceptsMouseMovedEvents = YES;
    w.alphaValue = 0;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                           NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
    w.contentView = [[DKContentView alloc] initWithOwner:self];

    NSPanel *edge = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 1, 1)
                                               styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
    edge.level = w.level;
    edge.opaque = NO;
    edge.backgroundColor = NSColor.clearColor;
    edge.hasShadow = NO;
    edge.hidesOnDeactivate = NO;
    edge.ignoresMouseEvents = NO; // sonst fielen Ereignisse durch das durchsichtige Fenster
    edge.collectionBehavior = w.collectionBehavior;
    edge.contentView = [[DKEdgeView alloc] initWithOwner:self];
    w.edge = edge;
    return w;
}

// Kanten-Fenster: 1 pt breit an der Bildschirmkante, so lang wie das Dock.
- (void)placeEdge:(DKDockWindow *)w {
    NSRect sf = w.dkScreen.frame, f = w.frame;
    NSRect r = gPos == DKPosLeft    ? NSMakeRect(NSMinX(sf), NSMinY(f), 1, NSHeight(f))
               : gPos == DKPosRight ? NSMakeRect(NSMaxX(sf) - 1, NSMinY(f), 1, NSHeight(f))
                                    : NSMakeRect(NSMinX(f), NSMinY(sf), NSWidth(f), 1);
    [w.edge setFrame:r display:NO];
    [w.edge orderFrontRegardless];
}

- (void)layoutWindow:(DKDockWindow *)w screen:(NSScreen *)screen {
    w.dkScreen = screen;
    DKContentView *cv = (DKContentView *)w.contentView;
    for (NSView *v in [cv.subviews copy])
        if ([v isKindOfClass:DKItemView.class] || [v isKindOfClass:DKClockView.class]) [v removeFromSuperview];
    if (gLinux) {
        [self layoutTaskbar:w screen:screen];
        return;
    }
    BOOL vertical = isVertical();
    NSRect sf = screen.frame, vf = screen.visibleFrame;

    // Symbole verkleinern, falls das Dock sonst länger als der Bildschirm wäre.
    NSUInteger icons = 0, seps = 0;
    for (DKItem *it in _items) it.kind == DKKindSeparator ? seps++ : icons++;
    CGFloat maxLen = (vertical ? vf.size.height : sf.size.width) - 2 * kMargin;
    CGFloat icon = kIcon;
    if (icons && icons * (icon + kItemPad) + seps * kSepW + 2 * kItemPad > maxLen)
        icon = floor((maxLen - seps * kSepW - 2 * kItemPad) / icons - kItemPad);

    // Erst Länge bestimmen, dann anordnen (senkrecht von oben nach unten).
    NSMutableArray<DKItemView *> *views = [NSMutableArray array];
    CGFloat len = kItemPad;
    for (DKItem *it in _items) {
        DKItemView *v = [[DKItemView alloc] initWithItem:it iconSize:icon owner:self];
        [views addObject:v];
        len += vertical ? v.frame.size.height : v.frame.size.width;
    }
    len = MAX(len + kItemPad, 60);
    CGFloat across = icon + 2 * kPadV, pos = kItemPad;
    for (DKItemView *v in views) {
        if (vertical) {
            pos += v.frame.size.height;
            [v setFrameOrigin:NSMakePoint(0, len - pos)];
        } else {
            [v setFrameOrigin:NSMakePoint(pos, 0)];
            pos += v.frame.size.width;
        }
        [cv addSubview:v];
    }
    NSRect frame;
    switch (gPos) {
    case DKPosLeft:
        frame = NSMakeRect(NSMinX(sf) + kMargin, floor(NSMidY(vf) - len / 2), across, len);
        break;
    case DKPosRight:
        frame = NSMakeRect(NSMaxX(sf) - kMargin - across, floor(NSMidY(vf) - len / 2), across, len);
        break;
    default:
        frame = NSMakeRect(floor(NSMidX(sf) - len / 2), NSMinY(sf) + kMargin, len, across);
    }
    [w setFrame:frame display:YES];
    [cv applyTheme];
    [w invalidateShadow];
    [self placeEdge:w];
}

// Modus „Linux“: Leiste über die ganze Bildschirmkante. Waagerecht: nicht laufende Apps und
// Ordner als Symbol-Schaltflächen, laufende Apps als Schaltflächen mit Namen, Uhr rechts.
// Senkrecht (links/rechts): nur Symbole, von oben nach unten.
- (void)layoutTaskbar:(DKDockWindow *)w screen:(NSScreen *)screen {
    DKContentView *cv = (DKContentView *)w.contentView;
    BOOL vertical = isVertical();
    NSRect sf = screen.frame, vf = screen.visibleFrame;
    NSRect frame = gPos == DKPosLeft    ? NSMakeRect(NSMinX(sf), NSMinY(vf), kBar, NSHeight(vf))
                   : gPos == DKPosRight ? NSMakeRect(NSMaxX(sf) - kBar, NSMinY(vf), kBar, NSHeight(vf))
                                        : NSMakeRect(NSMinX(sf), NSMinY(sf), NSWidth(sf), kBar);
    CGFloat len = vertical ? NSHeight(frame) : NSWidth(frame);

    NSMutableArray<DKItemView *> *views = [NSMutableArray array];
    CGFloat fixed = 0;
    NSUInteger tasks = 0;
    for (DKItem *it in _items) {
        DKItemView *v = [[DKItemView alloc] initWithItem:it iconSize:kBarIcon owner:self];
        v.wide = !vertical && it.kind == DKKindApp && it.app;
        if (v.wide) tasks++;
        else fixed += it.kind == DKKindSeparator ? kSepW : kBar;
        [views addObject:v];
    }
    CGFloat avail = len - 8 - (vertical ? 0 : kClockW) - fixed;
    CGFloat taskW = tasks ? floor(MAX(kTaskMin, MIN(kTaskMax, avail / tasks))) : 0;

    CGFloat pos = 4;
    for (DKItemView *v in views) {
        CGFloat along = v.wide ? taskW : v.item.kind == DKKindSeparator ? kSepW : kBar;
        if (vertical) {
            pos += along;
            v.frame = NSMakeRect(0, len - pos, kBar, along);
        } else {
            v.frame = NSMakeRect(pos, 0, along, kBar);
            pos += along;
        }
        [cv addSubview:v];
    }
    if (!vertical) {
        DKClockView *clock = [[DKClockView alloc] initWithFrame:NSMakeRect(len - kClockW, 0, kClockW, kBar)];
        [cv addSubview:clock];
    }
    [w setFrame:frame display:YES];
    [cv applyTheme];
    [self placeEdge:w];
}

// Taskleiste: aktive App hervorheben.
- (void)activeAppChanged {
    if (!gLinux) return;
    for (DKDockWindow *w in _windows)
        for (DKItemView *v in [(DKContentView *)w.contentView itemViews]) v.needsDisplay = YES;
}

// ---------- Ein-/Ausblenden ----------

// Soll das Dock dieses Bildschirms sichtbar sein?
- (BOOL)wantsShown:(DKDockWindow *)w mouse:(NSPoint)p {
    if (w == _holdWindow) return YES;
    if (_suppressed) return NO;
    if (_alwaysVisible) return YES;
    if ((preview_visible() || downloads_visible()) && w == _popupWindow) return YES; // Vorschau/Liste offen
    if (w.shown && NSPointInRect(p, NSInsetRect(w.frame, -kMargin - 2, -kMargin - 2))) return YES;
    // Maus am Bildschirmrand des Docks, im Bereich des Docks
    NSRect sf = w.dkScreen.frame, f = w.frame;
    switch (gPos) {
    case DKPosLeft:
        return p.x < NSMinX(sf) + 2 && p.x >= NSMinX(sf) - 1 && p.y >= NSMinY(f) && p.y <= NSMaxY(f);
    case DKPosRight:
        return p.x > NSMaxX(sf) - 3 && p.x <= NSMaxX(sf) + 1 && p.y >= NSMinY(f) && p.y <= NSMaxY(f);
    default:
        return p.y < NSMinY(sf) + 2 && p.y >= NSMinY(sf) - 1 && p.x >= NSMinX(f) && p.x <= NSMaxX(f);
    }
}

- (void)updateVisibility {
    NSPoint p = NSEvent.mouseLocation;
    if (_suppressed) { // Sperre aufheben, sobald die Maus außerhalb aller Docks ist (auch am Rand darunter)
        BOOL overDock = NO;
        for (DKDockWindow *w in _windows) overDock |= NSPointInRect(p, w.frame);
        if (!overDock) _suppressed = NO;
    }
    for (DKDockWindow *w in _windows) {
        if ([self wantsShown:w mouse:p]) {
            [w.hideTimer invalidate];
            w.hideTimer = nil;
            [self setWindow:w shown:YES];
        } else if (w.shown && !w.hideTimer) {
            __weak DKDockWindow *weakW = w;
            w.hideTimer = [NSTimer scheduledTimerWithTimeInterval:kHideDelay repeats:NO block:^(NSTimer *t) {
              DKDockWindow *win = weakW;
              win.hideTimer = nil;
              if (win && ![self wantsShown:win mouse:NSEvent.mouseLocation]) [self setWindow:win shown:NO];
            }];
        }
    }
    [self updateMouseMonitor];
}

- (void)setWindow:(DKDockWindow *)w shown:(BOOL)shown {
    if (w.shown == shown) return;
    w.shown = shown;
    [self updateBadgeTimer];
    [self updateMouseMonitor];
    if (shown) {
        [w orderFrontRegardless];
    } else {
        for (DKItemView *v in [(DKContentView *)w.contentView itemViews]) v.hovered = NO;
    }
    [NSAnimationContext
        runAnimationGroup:^(NSAnimationContext *c) {
          c.duration = 0.15;
          w.animator.alphaValue = shown ? 1 : 0;
        }
        completionHandler:^{
          if (!w.shown) [w orderOut:nil];
        }];
}

// Nach einer Auswahl: Dock sofort ausblenden. Es bleibt aus – auch wenn sich darunter Symbole
// neu aufbauen (z. B. weil die gewählte App startet) –, bis die Maus den Dock-Bereich verlässt.
// Eine Auswahl beendet außerdem den Immer-an-Modus – man ist wieder im Einblende-Modus wie zuvor.
- (void)dismiss {
    [_hoverTimer invalidate];
    _hoverTimer = nil;
    _suppressed = YES;
    if (_alwaysVisible) {
        _alwaysVisible = NO;
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:kAlwaysVisibleKey];
    }
    for (DKDockWindow *w in _windows) {
        [w.hideTimer invalidate];
        w.hideTimer = nil;
        [self setWindow:w shown:NO];
    }
    preview_hide();
    downloads_hide();
}

- (void)toggleAlwaysVisible {
    _suppressed = NO;
    _alwaysVisible = !_alwaysVisible;
    [NSUserDefaults.standardUserDefaults setBool:_alwaysVisible forKey:kAlwaysVisibleKey];
    [self updateVisibility];
}

// ---------- Kürzel für „immer anzeigen“ ----------

static OSStatus hotKeyPressed(EventHandlerCallRef ref, EventRef event, void *ctx) {
    DKController *c = (__bridge DKController *)ctx;
    dispatch_async(dispatch_get_main_queue(), ^{
      [c toggleAlwaysVisible];
    });
    return noErr;
}

// Liest die Einstellung und richtet entweder das Doppeltippen (Überwachung der Sondertasten)
// oder eine systemweite Tastenkombination (Carbon-Hotkey, kostet im Leerlauf nichts) ein.
- (void)applyToggleKey {
    if (_hotKey) UnregisterEventHotKey(_hotKey);
    _hotKey = NULL;
    if (_flagsMonitor) [NSEvent removeMonitor:_flagsMonitor];
    _flagsMonitor = nil;
    _tapFlag = 0;
    _lastTapAt = 0;

    NSString *key = [NSUserDefaults.standardUserDefaults stringForKey:kToggleKey] ?: @"cmd";
    NSDictionary *taps = @{
        @"cmd" : @(NSEventModifierFlagCommand),
        @"opt" : @(NSEventModifierFlagOption),
        @"ctrl" : @(NSEventModifierFlagControl),
        @"shift" : @(NSEventModifierFlagShift)
    };
    if (taps[key]) {
        _tapFlag = [taps[key] unsignedIntegerValue];
        _flagsMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged
                                                               handler:^(NSEvent *e) {
                                                                 [self flagsChanged:e];
                                                               }];
        return;
    }
    NSArray<NSString *> *parts = [key componentsSeparatedByString:@":"];
    if (parts.count < 3 || ![parts[0] isEqualToString:@"combo"]) return; // „off“
    static BOOL handlerInstalled;
    if (!handlerInstalled) {
        EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
        InstallApplicationEventHandler(hotKeyPressed, 1, &spec, (__bridge void *)self, NULL);
        handlerInstalled = YES;
    }
    NSEventModifierFlags f = (NSEventModifierFlags)parts[2].longLongValue;
    UInt32 mods = ((f & NSEventModifierFlagCommand) ? cmdKey : 0) | ((f & NSEventModifierFlagOption) ? optionKey : 0) |
                  ((f & NSEventModifierFlagControl) ? controlKey : 0) | ((f & NSEventModifierFlagShift) ? shiftKey : 0);
    EventHotKeyID hid = {'tbdk', 1};
    RegisterEventHotKey((UInt32)parts[1].intValue, mods, hid, GetApplicationEventTarget(), 0, &_hotKey);
}

// Wurde in den letzten `seconds` Sekunden eine Taste oder Maustaste gedrückt?
// (Fragt den Zeitstempel des Systems ab, statt jeden Tastendruck mitzulesen.)
static BOOL inputWithin(NSTimeInterval seconds) {
    CGEventSourceStateID s = kCGEventSourceStateCombinedSessionState;
    double t = MIN(CGEventSourceSecondsSinceLastEventType(s, kCGEventKeyDown),
                   MIN(CGEventSourceSecondsSinceLastEventType(s, kCGEventLeftMouseDown),
                       CGEventSourceSecondsSinceLastEventType(s, kCGEventRightMouseDown)));
    return t < seconds;
}

- (void)flagsChanged:(NSEvent *)e {
    NSEventModifierFlags f = e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                                NSEventModifierFlagControl | NSEventModifierFlagShift);
    BOOL down = (f & _tapFlag) != 0;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (down && !_tapDown) {
        _tapDown = YES;
        _tapDownAt = now;
        _tapClean = f == _tapFlag;
        if (_lastTapAt > 0 && inputWithin(now - _lastTapAt)) _lastTapAt = 0; // Taste zwischen den beiden Tippern
    } else if (!down && _tapDown) {
        _tapDown = NO;
        if (!_tapClean || now - _tapDownAt > kMaxTapDuration || inputWithin(now - _tapDownAt)) {
            _lastTapAt = 0; // gehalten, zu lang oder zusammen mit einer Taste (z. B. ⌘C)
        } else if (_lastTapAt > 0 && now - _lastTapAt < kDoubleTapInterval) {
            _lastTapAt = 0;
            [self toggleAlwaysVisible];
        } else {
            _lastTapAt = now;
        }
    } else if (down && f != _tapFlag) {
        _tapClean = NO; // zusammen mit anderen Sondertasten
    } else if (!down && f) {
        _lastTapAt = 0; // andere Sondertaste dazwischen
    }
}

// Anzeige des Kürzels für Menüs, z. B. „⌘ ⌘“.
- (NSString *)toggleKeyLabel {
    NSString *key = [NSUserDefaults.standardUserDefaults stringForKey:kToggleKey] ?: @"cmd";
    NSDictionary *taps = @{@"cmd" : @"⌘ ⌘", @"opt" : @"⌥ ⌥", @"ctrl" : @"⌃ ⌃", @"shift" : @"⇧ ⇧"};
    if (taps[key]) return taps[key];
    NSArray *parts = [key componentsSeparatedByString:@":"];
    return parts.count >= 4 ? parts[3] : nil;
}

// ---------- Symbole: Überfahren, Klick, Menü ----------

- (BOOL)isDownloads:(DKItem *)it {
    return it.kind == DKKindFolder && [it.url.path.stringByStandardizingPath isEqualToString:downloads_path()];
}

- (void)itemEntered:(DKItemView *)v {
    [_hoverTimer invalidate];
    _hoverTimer = nil;
    if (_dragItem || _suppressed) return;
    BOOL hasPopup = (v.item.kind == DKKindApp && v.item.app) || [self isDownloads:v.item];
    if (!hasPopup) {
        preview_schedule_hide();
        downloads_schedule_hide();
        return;
    }
    if (preview_visible() || downloads_visible()) { // Wechsel zwischen Symbolen: sofort
        [self popupFor:v];
        return;
    }
    __weak DKItemView *weakV = v;
    _hoverTimer = [NSTimer scheduledTimerWithTimeInterval:kShowDelay repeats:NO block:^(NSTimer *t) {
      DKItemView *view = weakV;
      if (view.hovered) [self popupFor:view];
    }];
}

- (void)itemExited:(DKItemView *)v {
    [_hoverTimer invalidate];
    _hoverTimer = nil;
    preview_schedule_hide();
    downloads_schedule_hide();
}

// Vorschau (App) bzw. Downloads-Liste (Downloads-Ordner) über dem Symbol zeigen.
- (void)popupFor:(DKItemView *)v {
    _popupWindow = (DKDockWindow *)v.window;
    // Anker bis an den Rand des Dock-Fensters verlängern: Die Vorschau schließt ohne Lücke an,
    // die Maus verlässt auf dem Weg vom Symbol zur Vorschau nie Dock oder Vorschau.
    NSRect anchor = [v iconRectOnScreen], wf = _popupWindow.frame;
    switch (gPos) {
    case DKPosLeft: anchor.size.width = NSMaxX(wf) - NSMinX(anchor); break;
    case DKPosRight: anchor.size.width = NSMaxX(anchor) - NSMinX(wf), anchor.origin.x = NSMinX(wf); break;
    default: anchor.size.height = NSMaxY(wf) - NSMinY(anchor);
    }
    if (v.item.kind == DKKindApp) {
        downloads_hide();
        preview_show(v.item.app, anchor, _popupWindow.dkScreen);
    } else {
        preview_hide();
        downloads_show(anchor, _popupWindow.dkScreen);
    }
}

- (void)itemClicked:(DKItemView *)v {
    DKItem *it = v.item;
    if (it.kind == DKKindApp) {
        // Startet die App bzw. holt sie nach vorn (öffnet ein Fenster, falls keins offen ist).
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [NSWorkspace.sharedWorkspace openApplicationAtURL:it.url configuration:cfg completionHandler:nil];
    } else {
        dock_open_in_file_manager(it.url); // Ordner (auch Downloads) immer im gewählten Dateimanager
    }
    [self dismiss];
}

- (NSMenuItem *)addTo:(NSMenu *)menu title:(NSString *)title action:(void (^)(void))action {
    NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:title action:@selector(runMenuBlock:) keyEquivalent:@""];
    mi.target = self;
    mi.representedObject = [action copy];
    [menu addItem:mi];
    return mi;
}

- (void)runMenuBlock:(NSMenuItem *)mi {
    void (^action)(void) = mi.representedObject;
    if (action) action();
}

// Menüaktionen blenden das Dock nicht aus (Entfernen, Beenden usw.).
- (NSMenu *)menuForItem:(DKItem *)it {
    preview_hide();
    downloads_hide();
    __weak DKController *weakSelf = self;
    NSMenu *m = [NSMenu new];
    NSString *fmName = [NSFileManager.defaultManager displayNameAtPath:dock_file_manager_path()].stringByDeletingPathExtension;
    if (it.kind == DKKindApp && !it.fixed) {
        [self addTo:m
              title:it.pinned ? @"Aus dem Dock entfernen" : @"Im Dock behalten"
             action:^{
               [weakSelf setApp:it.url.path pinned:!it.pinned];
             }];
        [self addTo:m
              title:[NSString stringWithFormat:@"Ordner in %@ öffnen", fmName]
             action:^{
               dock_open_in_file_manager(it.url.URLByDeletingLastPathComponent);
             }];
    }
    if (it.kind == DKKindApp) {
        if (it.app) {
            [m addItem:NSMenuItem.separatorItem];
            [self addTo:m
                  title:@"Beenden"
                 action:^{
                   [it.app terminate];
                 }];
        }
    } else if (it.kind == DKKindFolder) {
        [self addTo:m
              title:[NSString stringWithFormat:@"In %@ öffnen", fmName]
             action:^{
               dock_open_in_file_manager(it.url);
             }];
        [self addTo:m
              title:@"Aus dem Dock entfernen"
             action:^{
               [weakSelf removeFolder:it.url.path];
             }];
    }
    [m addItem:NSMenuItem.separatorItem];
    NSString *shortcut = [self toggleKeyLabel];
    NSMenuItem *always = [self addTo:m
                               title:shortcut ? [NSString stringWithFormat:@"Dock immer anzeigen (%@)", shortcut]
                                              : @"Dock immer anzeigen"
                              action:^{
                                [weakSelf toggleAlwaysVisible];
                              }];
    always.state = _alwaysVisible ? NSControlStateValueOn : NSControlStateValueOff;
    return m;
}

// ---------- Einträge ändern ----------

- (void)setApp:(NSString *)path pinned:(BOOL)pin {
    NSMutableSet *pinned = [[self pinnedApps] mutableCopy];
    pin ? [pinned addObject:path] : [pinned removeObject:path];
    [self savePinned:pinned]; // Position bleibt erhalten
    [self rebuild];
}

- (void)removeFolder:(NSString *)path {
    NSMutableArray *folders = [self folders];
    [folders removeObject:path];
    [NSUserDefaults.standardUserDefaults setObject:folders forKey:kPinnedOthersKey];
    [self rebuild];
}

- (void)moveItem:(DKItem *)it toIndex:(NSInteger)index {
    NSString *path = it.url.path;
    NSMutableArray *list = it.kind == DKKindApp ? _appOrder : [self folders];
    NSInteger from = [list indexOfObject:path];
    if (from == NSNotFound) return;
    [list removeObjectAtIndex:from];
    if (from < index) index--;
    [list insertObject:path atIndex:MIN(MAX(index, 0), (NSInteger)list.count)];
    if (it.kind == DKKindApp)
        [self savePinned:[self pinnedApps]];
    else
        [NSUserDefaults.standardUserDefaults setObject:list forKey:kPinnedOthersKey];
    [self rebuild];
}

- (void)insertPaths:(NSArray<NSString *> *)paths kind:(DKKind)kind atIndex:(NSInteger)index {
    NSMutableArray *list = kind == DKKindApp ? _appOrder : [self folders];
    NSMutableSet *pinned = [[self pinnedApps] mutableCopy];
    for (NSString *path in paths) {
        NSInteger existing = [list indexOfObject:path];
        if (existing != NSNotFound) {
            [list removeObjectAtIndex:existing];
            if (existing < index) index--;
        }
        index = MIN(MAX(index, 0), (NSInteger)list.count);
        [list insertObject:path atIndex:index++];
        [pinned addObject:path];
    }
    if (kind == DKKindApp)
        [self savePinned:pinned];
    else
        [NSUserDefaults.standardUserDefaults setObject:list forKey:kPinnedOthersKey];
    [self rebuild];
}

// ---------- Ziehen: Quelle (Symbol aus dem Dock ziehen) ----------

- (void)beginDragOf:(DKItemView *)v event:(NSEvent *)e {
    [_hoverTimer invalidate];
    _hoverTimer = nil;
    preview_hide();
    downloads_hide();
    _dragItem = v.item;
    _holdWindow = (DKDockWindow *)v.window;
    v.hovered = NO;

    NSPasteboardItem *pi = [NSPasteboardItem new];
    [pi setString:v.item.url.path forType:kDragType]; // bewusst keine Datei-URL: Finder soll nichts verschieben
    NSDraggingItem *di = [[NSDraggingItem alloc] initWithPasteboardWriter:pi];
    [di setDraggingFrame:[v iconRect] contents:v.item.icon];
    [v beginDraggingSessionWithItems:@[ di ] event:e source:self];
}

- (NSDragOperation)draggingSession:(NSDraggingSession *)s
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    return NSDragOperationMove;
}

- (BOOL)pointInsideDock:(NSPoint)p {
    for (DKDockWindow *w in _windows)
        if (w.shown && NSPointInRect(p, NSInsetRect(w.frame, -10, -30))) return YES;
    return NO;
}

- (void)draggingSession:(NSDraggingSession *)s movedToPoint:(NSPoint)p {
    BOOL inside = [self pointInsideDock:p];
    s.animatesToStartingPositionsOnCancelOrFail = inside; // außerhalb: verschwindet statt zurückzuspringen
    [(inside ? NSCursor.arrowCursor : NSCursor.disappearingItemCursor) set];
}

- (void)draggingSession:(NSDraggingSession *)s endedAtPoint:(NSPoint)p operation:(NSDragOperation)op {
    DKItem *it = _dragItem;
    _dragItem = nil;
    _holdWindow = nil;
    [NSCursor.arrowCursor set];
    // Aus dem Dock gezogen → entfernen (laufende Apps bleiben, nur nicht mehr angeheftet).
    if (it && op == NSDragOperationNone && ![self pointInsideDock:p]) {
        if (it.kind == DKKindApp)
            [self setApp:it.url.path pinned:NO];
        else
            [self removeFolder:it.url.path];
    }
    [self updateVisibility];
}

// ---------- Ziehen: Ziel (über dem Dock loslassen) ----------

- (DKItemView *)itemViewAt:(NSPoint)p in:(DKContentView *)cv {
    for (DKItemView *v in cv.itemViews)
        if (v.item.kind != DKKindSeparator && NSPointInRect(p, v.frame)) return v;
    return nil;
}

// Einfügeposition innerhalb des Bereichs (Apps oder Ordner) und Lage der Einfügemarke
// (x bzw. bei senkrechtem Dock y; dort stehen die Symbole von oben nach unten).
- (NSInteger)insertionIndexAt:(NSPoint)p kind:(DKKind)kind in:(DKContentView *)cv marker:(CGFloat *)marker {
    BOOL vertical = isVertical();
    NSMutableArray<DKItemView *> *views = [NSMutableArray array];
    for (DKItemView *v in cv.itemViews)
        if (v.item.kind == kind && !v.item.fixed) [views addObject:v];
    NSInteger index = 0;
    for (DKItemView *v in views)
        if (vertical ? NSMidY(v.frame) > p.y : NSMidX(v.frame) < p.x) index++;
    if (index < (NSInteger)views.count)
        *marker = vertical ? NSMaxY(views[index].frame) : NSMinX(views[index].frame);
    else if (views.count)
        *marker = vertical ? NSMinY(views.lastObject.frame) : NSMaxX(views.lastObject.frame);
    else
        *marker = vertical ? kItemPad : cv.bounds.size.width - kItemPad;
    return index;
}

- (void)clearDropFeedback:(DKContentView *)cv {
    [cv hideMarker];
    _dropTargetView.dropTarget = NO;
    _dropTargetView = nil;
    _dropAction = DKDropNone;
}

- (NSDragOperation)dragUpdated:(id<NSDraggingInfo>)info in:(DKContentView *)cv {
    _holdWindow = (DKDockWindow *)cv.window;
    [self clearDropFeedback:cv];
    NSPoint p = [cv convertPoint:info.draggingLocation fromView:nil];
    NSPasteboard *pb = info.draggingPasteboard;
    CGFloat mx = 0;

    // Symbol aus dem Dock: umsortieren
    if (_dragItem && [pb.types containsObject:kDragType]) {
        _dropIndex = [self insertionIndexAt:p kind:_dragItem.kind in:cv marker:&mx];
        [cv showMarkerAt:mx];
        _dropAction = DKDropMove;
        return NSDragOperationMove;
    }

    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[ NSURL.class ]
                                               options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];
    if (!urls.count) return NSDragOperationNone;
    BOOL allApps = YES, allFolders = YES;
    for (NSURL *u in urls) {
        NSNumber *dir = nil;
        [u getResourceValue:&dir forKey:NSURLIsDirectoryKey error:nil];
        BOOL app = [u.pathExtension.lowercaseString isEqualToString:@"app"];
        allApps &= app;
        allFolders &= dir.boolValue && !app;
    }
    DKItemView *hit = [self itemViewAt:p in:cv];
    // Dateien auf eine App → damit öffnen. Ordner nur, wenn sie genau auf der Mitte landen,
    // sonst werden sie angeheftet. Apps werden immer angeheftet.
    BOOL center = hit && NSPointInRect(p, isVertical() ? NSInsetRect(hit.frame, 0, hit.frame.size.height * 0.2)
                                                       : NSInsetRect(hit.frame, hit.frame.size.width * 0.2, 0));
    if (hit.item.kind == DKKindApp && !allApps && (!allFolders || center)) {
        _dropTargetView = hit;
        hit.dropTarget = YES;
        _dropAction = DKDropOpenWith;
        return NSDragOperationCopy;
    }
    if (allApps || allFolders) { // Apps bzw. Ordner anheften
        DKKind kind = allApps ? DKKindApp : DKKindFolder;
        _dropIndex = [self insertionIndexAt:p kind:kind in:cv marker:&mx];
        [cv showMarkerAt:mx];
        _dropAction = allApps ? DKDropAddApps : DKDropAddFolders;
        return NSDragOperationLink;
    }
    return NSDragOperationNone;
}

- (void)dragExited:(DKContentView *)cv {
    [self clearDropFeedback:cv];
    if (!_dragItem) _holdWindow = nil;
    [self updateVisibility];
}

- (BOOL)performDrop:(id<NSDraggingInfo>)info in:(DKContentView *)cv {
    DKDropAction action = _dropAction;
    NSInteger index = _dropIndex;
    DKItemView *target = _dropTargetView;
    [self clearDropFeedback:cv];
    if (!_dragItem) _holdWindow = nil;

    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[ NSURL.class ]
                                                                    options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSURL *u in urls) [paths addObject:u.path.stringByStandardizingPath];

    switch (action) {
    case DKDropMove:
        if (_dragItem) [self moveItem:_dragItem toIndex:index];
        return YES;
    case DKDropOpenWith: {
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [NSWorkspace.sharedWorkspace openURLs:urls
                         withApplicationAtURL:target.item.url
                                configuration:cfg
                            completionHandler:nil];
        [self dismiss];
        return YES;
    }
    case DKDropAddApps:
        [self insertPaths:paths kind:DKKindApp atIndex:index];
        return YES;
    case DKDropAddFolders:
        [self insertPaths:paths kind:DKKindFolder atIndex:index];
        return YES;
    default:
        return NO;
    }
}
@end

static DKController *controller;

NSRect dock_popup_frame(NSRect anchor, NSSize size, NSScreen *screen, CGFloat gap) {
    NSRect sf = screen.frame;
    NSPoint o;
    switch (gPos) {
    case DKPosLeft:
        o = NSMakePoint(NSMaxX(anchor) + gap, NSMidY(anchor) - size.height / 2);
        break;
    case DKPosRight:
        o = NSMakePoint(NSMinX(anchor) - gap - size.width, NSMidY(anchor) - size.height / 2);
        break;
    default:
        o = NSMakePoint(NSMidX(anchor) - size.width / 2, NSMaxY(anchor) + gap);
    }
    o.x = MAX(NSMinX(sf) + 4, MIN(o.x, NSMaxX(sf) - size.width - 4));
    o.y = MAX(NSMinY(sf) + 4, MIN(o.y, NSMaxY(screen.visibleFrame) - size.height - 4));
    return NSMakeRect(o.x, o.y, size.width, size.height);
}

int dock_popup_side(void) { return gPos == DKPosLeft ? 1 : gPos == DKPosRight ? 2 : 0; }

void dock_start(void) {
    controller = [DKController new];
    [controller start];
}

void dock_dismiss(void) { [controller dismiss]; }

NSString *dock_file_manager_path(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *p = [NSUserDefaults.standardUserDefaults stringForKey:kFileManagerKey];
    if (p.length && [fm fileExistsAtPath:p]) return p.stringByStandardizingPath;
    if ([fm fileExistsAtPath:@"/Applications/Dorian.app"]) return @"/Applications/Dorian.app";
    return [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:kFinderID].path.stringByStandardizingPath
               ?: @"/System/Library/CoreServices/Finder.app";
}

void dock_open_in_file_manager(NSURL *folder) {
    NSWorkspace *ws = NSWorkspace.sharedWorkspace;
    NSString *path = dock_file_manager_path();
    NSURL *app = [NSURL fileURLWithPath:path];
    NSString *bundleID = [NSBundle bundleWithPath:path].bundleIdentifier;
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    cfg.activates = YES;
    if ([bundleID isEqualToString:@"Dorian"]) {
        // Dorian (Tauri-App) nimmt Ordner nicht als „Dokument öffnen“ an, sondern als Startargument.
        // Deshalb immer eine neue Instanz mit dem Pfad starten: Läuft Dorian schon, reicht sein
        // Einzelinstanz-Plugin den Pfad an das offene Fenster weiter und die neue Instanz beendet sich.
        cfg.createsNewApplicationInstance = YES;
        cfg.arguments = @[ folder.path ];
        [ws openApplicationAtURL:app configuration:cfg completionHandler:nil];
        return;
    }
    if ([bundleID isEqualToString:kFinderID]) {
        [ws openURL:folder];
        return;
    }
    [ws openURLs:@[ folder ] withApplicationAtURL:app configuration:cfg completionHandler:nil];
}
