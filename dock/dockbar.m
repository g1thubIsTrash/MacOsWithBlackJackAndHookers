// Custom dock on every screen.
//
// - Contents: file manager │ pinned apps (running or not, fixed order) │ running apps that
//   are not pinned │ pinned folders + System Settings. The file manager (setting, default
//   Dorian) is always leftmost or topmost and shown as a plain folder. In “Linux” mode the
//   folder section sits at the far right/bottom.
// - Every app with a visible window gets an entry – also apps without a Dock icon of their
//   own (menu bar apps, this app) and programs without a bundle (placeholder icon/name).
//   On first launch the items are imported from the system Dock.
// - Dragging: reorder icons, drag out of the dock = remove, drop apps/folders from the
//   Finder = pin, drag files onto an app = open with it.
// - A program running several times (open -n): one icon for all instances, or up to
//   dock.iconsPerApp icons next to each other – the last one collects the remaining instances,
//   further icons are tinted. Order, pinning and dragging always concern the program.
// - Badges (e.g. unread messages) come from the hidden system Dock.
// - Auto-hide per screen: mouse to the bottom edge → dock appears.
//   A shortcut (default: double-tap ⌘, configurable) toggles “always show”.
// - Cheap when idle: a 1 pt narrow, invisible window at the screen edge reports when the
//   mouse arrives there. Mouse movement is only tracked while the dock is visible.
//   After a selection (app, window, file) the dock hides again.
// - The system Dock is hidden (very long show delay) and restored
//   on quit.
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import "dockinternal.h"
#include "dock.h"
#import "../macapp/modules.h"
#include <libproc.h>
#include <signal.h>

extern bool CoreDockGetAutoHideEnabled(void); // private, but stable

static const CGFloat kItemPad = 4, kPadV = 7, kSepW = 11, kMargin = 4;
// Taskbar (“Linux” mode)
static const CGFloat kBarPad = 16, kBarMin = 28; // bar = icon + kBarPad; kBarMin: smallest bar when space runs out
static const CGFloat kTaskText = 170, kTaskPad = 8; // buttons of running apps: at most icon + kTaskText, at least bar + kTaskPad
// Icon size (setting, 1 – 5), dock and taskbar
static NSString *const kIconSizeKey = @"dock.iconSize";
static const CGFloat kIconSizes[] = {36, 48, 64, 80, 96}, kBarIconSizes[] = {16, 20, 28, 36, 44};
static NSInteger gSizeLevel = kDockIconSizeDefault;
static CGFloat dockIcon(void) { return kIconSizes[gSizeLevel - 1]; }
static CGFloat barIcon(void) { return kBarIconSizes[gSizeLevel - 1]; }
static const NSTimeInterval kShowDelay = 0.20, kHideDelay = 0.35, kBadgeInterval = 2, kBadgeIntervalAlways = 10;
static const NSTimeInterval kDoubleTapInterval = 0.4, kMaxTapDuration = 0.3;
static NSString *const kPinnedAppsKey = @"dock.pinnedApps";
static NSString *const kPinnedOthersKey = @"dock.pinnedOthers";
static NSString *const kAlwaysVisibleKey = @"dock.alwaysVisible";
static NSString *const kVisibilityKey = @"dock.visibility"; // auto (edge, shortcut) | always (every screen, all the time)
static NSString *const kSavedSystemDockKey = @"dock.savedSystemDock";
static NSString *const kDragType = @"local.topbar.dockitem";
static NSString *const kFinderID = @"com.apple.finder";
static NSString *const kSettingsID = @"com.apple.systempreferences";
// Settings (set in the menu bar's right-click menu, see topbar/menubar.m).
static NSString *const kPositionKey = @"dock.position"; // bottom | left | right
static NSString *const kModeKey = @"dock.mode";          // dock | linux
static NSString *const kThemeKey = @"dock.theme";       // default | terminal
static NSString *const kFileManagerKey = @"dock.fileManager"; // path of the file manager app
// Shortcut for “always show”: cmd | opt | ctrl | shift (double-tap), off,
// or combo:<keyCode>:<NSEventModifierFlags>:<label>
static NSString *const kToggleKey = @"dock.toggleKey";
static NSString *const kClockKey = @"dock.clock"; // Linux taskbar: datetime (default) | time | off
typedef NS_ENUM(NSInteger, DKClock) { DKClockDateTime, DKClockTime, DKClockOff };
static DKClock gClock;
static CGFloat clockWidth(void) { return gClock == DKClockOff ? 0 : gClock == DKClockTime ? 66 : 118; }
static NSString *const kIconsPerAppKey = @"dock.iconsPerApp"; // icons for several instances of an app: 1 (default) – 5
static NSString *const kTintKey = @"dock.instanceColor";      // color filter of the further icons, #RRGGBB
static const NSInteger kIconsPerAppMax = 5;
static const CGFloat kTintMax = 0.6; // strongest filter: the icon stays recognizable
static NSInteger gIconsPerApp = 1;
static NSColor *gTint;
static NSString *const kTintNotification = @"local.topbar.dockTintChanged"; // only the color (sent while choosing)
static NSString *const kSettingsNotification = @"local.topbar.dockSettingsChanged";

typedef NS_ENUM(NSInteger, DKPos) { DKPosBottom, DKPosLeft, DKPosRight };
typedef NS_ENUM(NSInteger, DKTheme) { DKThemeDefault, DKThemeTerminal };
static DKPos gPos;
static DKTheme gTheme;
static BOOL gLinux; // “Linux” mode: taskbar instead of dock
static BOOL isVertical(void) { return gPos != DKPosBottom; }

// ---------- System Dock ----------

// Reads the item paths (“persistent-apps” / “persistent-others”) from the system Dock.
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

// Hides the system Dock (shows only after 1000 s) or restores the old values.
static void setSystemDockHidden(BOOL hidden) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    CFStringRef dock = CFSTR("com.apple.dock");
    if (hidden) {
        id delay = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("autohide-delay"), dock));
        if (![d objectForKey:kSavedSystemDockKey])
            [d setObject:@{@"autohide" : @(CoreDockGetAutoHideEnabled()), @"delay" : delay ?: @(-1)}
                  forKey:kSavedSystemDockKey];
        if ([delay isKindOfClass:NSNumber.class] && [delay doubleValue] >= 1000 && CoreDockGetAutoHideEnabled())
            return; // already hidden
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

// Badges (AXStatusLabel) of all system Dock items, by path.
static NSDictionary<NSString *, NSString *> *systemDockBadges(void) {
    NSMutableDictionary *badges = [NSMutableDictionary dictionary];
    // Cache the Dock process (looking it up via LaunchServices costs an XPC request each time);
    // looked up again after `killall Dock`.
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

// ---------- Model ----------

typedef NS_ENUM(NSInteger, DKKind) { DKKindApp, DKKindFolder, DKKindSeparator };

@interface DKItem : NSObject
@property DKKind kind;
@property(strong) NSURL *url;
@property(strong) NSString *name;
@property(strong) NSImage *icon;
@property(copy) NSArray<NSRunningApplication *> *apps; // instances behind this icon, oldest first; empty = not running
@property(readonly) NSRunningApplication *app;         // first of them, nil = not running
@property(readonly) BOOL active;                       // one of them is the active app
@property NSUInteger instances; // running instances of the program, including those behind its other icons
@property NSUInteger number;    // 0 = first icon of the program, 1 = the next one …
@property CGFloat tint;         // strength of the color filter, 0 = none
@property BOOL pinned;
@property BOOL fixed; // file manager, System Settings: fixed place, not movable
@property BOOL windowOnly; // listed only because of a visible window (no Dock icon of its own): not pinnable
@property BOOL tail;  // folder section (and its separator): in “Linux” mode at the far end
@property(copy) NSString *badge;
@property(strong) NSImage *styledIcon; // icon in the theme's style (Terminal), cached
@property(copy) NSString *styledKey;
@end
@implementation DKItem
- (NSRunningApplication *)app { return _apps.firstObject; }
- (BOOL)active {
    for (NSRunningApplication *a in _apps)
        if (a.active) return YES;
    return NO;
}
@end

// ---------- Several instances of a program ----------

static uint64_t startTime(pid_t pid) { // µs; NSRunningApplication.launchDate is missing for apps not opened via LaunchServices
    struct proc_bsdinfo i;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &i, sizeof i) != sizeof i) return UINT64_MAX;
    return i.pbi_start_tvsec * 1000000ull + i.pbi_start_tvusec;
}

static NSArray<NSRunningApplication *> *byStartTime(NSArray<NSRunningApplication *> *apps) {
    if (apps.count < 2) return apps;
    return [apps sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSRunningApplication *a, NSRunningApplication *b) {
      uint64_t x = startTime(a.processIdentifier), y = startTime(b.processIdentifier);
      return x < y ? NSOrderedAscending : x > y ? NSOrderedDescending : NSOrderedSame;
    }];
}

// Distributes the instances over at most n icons: one each, the last icon gets all the rest.
// Not running → one icon without an instance.
static NSArray<NSArray *> *splitInstances(NSArray *apps, NSInteger n) {
    NSUInteger icons = MAX(1, MIN((NSUInteger)MAX(1, n), apps.count));
    NSMutableArray *out = [NSMutableArray array];
    for (NSUInteger k = 0; k < icons; k++) {
        NSUInteger len = k + 1 < icons ? 1 : apps.count - k;
        [out addObject:[apps subarrayWithRange:NSMakeRange(k, len)]];
    }
    return out;
}

// Filter strength of icon number k (from 0) with n icons set: 0 for the first, kTintMax for the nth.
static CGFloat tintFor(NSUInteger k, NSInteger n) { return n > 1 ? kTintMax * k / (n - 1) : 0; }

// The instance whose window is furthest in front, nil if none has a visible window.
static NSRunningApplication *frontInstance(NSArray<NSRunningApplication *> *apps) {
    NSRunningApplication *found = nil;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    for (NSDictionary *w in (__bridge NSArray *)list) { // front to back
        if ([w[(id)kCGWindowLayer] intValue] != 0) continue;
        for (NSRunningApplication *a in apps)
            if (a.processIdentifier == [w[(id)kCGWindowOwnerPID] intValue]) found = a;
        if (found) break;
    }
    if (list) CFRelease(list);
    return found;
}

// ---------- Themes ----------
//
// Default   – flat, solid color, no border or shadow; highlight with four corner brackets
// Terminal  – green phosphor monitor: black, monochrome green icons, fine scanlines
//
// Independent of that, the mode: “Dock” (floating, icons) or “Linux” (taskbar across the
// whole screen edge, running apps as buttons with names, clock on the right).

static NSColor *rgb(unsigned hex) {
    return [NSColor colorWithSRGBRed:((hex >> 16) & 0xff) / 255.0 green:((hex >> 8) & 0xff) / 255.0 blue:(hex & 0xff) / 255.0 alpha:1];
}
static void fill(NSColor *c, NSRect r) {
    [c setFill];
    NSRectFillUsingOperation(r, NSCompositingOperationSourceOver);
}
static BOOL isTerminal(void) { return gTheme == DKThemeTerminal; }

#define TERM_GREEN 0x33ff66
static const CGFloat kBracket = 2; // line width of the corner brackets
static const CGFloat kPx = 1;      // pixel size of the Terminal border (1 pt = 2 Retina pixels)

// Box with stepped corners and a 1-pixel border (pixel-art look).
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

// Foreground and accent colors of the theme
static NSColor *fgColor(CGFloat alpha) {
    return isTerminal() ? [rgb(TERM_GREEN) colorWithAlphaComponent:alpha] : [NSColor.labelColor colorWithAlphaComponent:alpha];
}

// Icon as an n×n pixel bitmap, each pixel post-processed.
typedef void (^DKPixelFn)(unsigned char *px); // RGBA, premultiplied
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
    BOOL terminal = isTerminal();
    CGFloat tint = gTint ? it.tint : 0;
    if (!terminal && tint <= 0) return it.icon;
    NSString *key = [NSString stringWithFormat:@"%ld-%.0f-%@", (long)gTheme, size,
                                               tint > 0 ? [NSString stringWithFormat:@"%@*%.3f", colorHex(gTint), tint] : @""];
    if ([it.styledKey isEqualToString:key] && it.styledIcon) return it.styledIcon;
    // Items are recreated on every rebuild: keep the processed icons across rebuilds too.
    static NSCache<NSString *, NSImage *> *cache;
    if (!cache) {
        cache = [NSCache new];
        cache.countLimit = 200;
    }
    NSString *source = it.url.path ?: it.name;
    NSString *cacheKey = source ? [NSString stringWithFormat:@"%@|%ld|%@", key, (long)it.kind, source] : nil;
    NSImage *img = cacheKey ? [cache objectForKey:cacheKey] : nil;
    if (!img) {
        double r = gTint.redComponent, g = gTint.greenComponent, b = gTint.blueComponent;
        img = processedIcon(it.icon, size, (NSInteger)(size * 2), ^(unsigned char *p) {
          int a = p[3];
          if (!a) return;
          if (terminal) { // monochrome green by luminance, like on a phosphor monitor
              double l = (0.30 * p[0] + 0.59 * p[1] + 0.11 * p[2]) * 1.12 + 0.10 * a;
              l = MIN(l, a);
              p[0] = (unsigned char)(l * 0.28); // slightly desaturated instead of neon
              p[1] = (unsigned char)l;
              p[2] = (unsigned char)(l * 0.48);
          }
          if (tint > 0) { // color filter of a further instance; premultiplied, so transparent areas stay clear
              p[0] = (unsigned char)(p[0] * (1 - tint) + r * a * tint);
              p[1] = (unsigned char)(p[1] * (1 - tint) + g * a * tint);
              p[2] = (unsigned char)(p[2] * (1 - tint) + b * a * tint);
          }
        });
        if (img && cacheKey) [cache setObject:img forKey:cacheKey];
    }
    it.styledIcon = img;
    it.styledKey = key;
    return img;
}

static void DKDrawPanel(NSRect b) {
    if (isTerminal()) { // pixel border with stepped corners
        pixelBox(b, kPx, [NSColor colorWithWhite:0.02 alpha:0.96], fgColor(0.6));
        return;
    }
    NSColor *bg = [NSColor.windowBackgroundColor colorWithAlphaComponent:0.82];
    if (gLinux) { // taskbar: square, flush with the screen edge, thin line toward the screen center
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

// Highlight: four corner brackets around r (Default) or a green fill (Terminal).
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

// “Running” indicator – always on the side facing the screen edge, length len along the edge.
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

// Badge; center of the top-right corner at corner.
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
- (void)dragEnded;
- (BOOL)performDrop:(id<NSDraggingInfo>)info in:(DKContentView *)cv;
@end

// ---------- Icon ----------

@interface DKItemView : NSView
@property(strong) DKItem *item;
@property(weak) DKController *owner;
@property CGFloat iconSize;
@property(nonatomic) BOOL hovered;
@property(nonatomic) BOOL dropTarget; // files are hovering over this app
@property BOOL wide;                  // taskbar: button with icon and name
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

// Anchor for preview/downloads: in the taskbar, the whole button.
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
    // Hover highlight – part of the dock window, so it disappears with it.
    // Up to 4 pt from the icon, but inside the view itself (otherwise clipped).
    if (_hovered || _dropTarget) DKDrawHover(NSIntersectionRect(NSInsetRect(ir, -2 * kBracket, -2 * kBracket), self.bounds), _dropTarget);
    [DKStyledIcon(_item, _iconSize) drawInRect:ir fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    if (isTerminal()) DKDrawScanlines(self.bounds);
    if (_item.app) DKDrawRunning(self.bounds, ir, isTerminal() ? 6 : 10);
    if (_item.badge.length) DKDrawBadge(_item.badge, NSMakePoint(NSMaxX(ir) + 2, NSMaxY(ir) + 2));
}

// Taskbar button: active app highlighted and underlined, running apps with names.
- (void)drawTask:(NSRect)ir {
    NSRect btn = isVertical() ? NSInsetRect(self.bounds, 3, 2) : NSInsetRect(self.bounds, 2, 3);
    BOOL active = _item.active;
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
    if (_dragStarted || _item.kind == DKKindSeparator || _item.fixed || _item.windowOnly || !_item.url) return;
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

// ---------- Dock window content: background + drop target ----------

@interface DKContentView : NSView
@property(weak) DKController *owner;
@property(strong) NSView *marker; // insertion marker while dragging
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
- (void)draggingEnded:(id<NSDraggingInfo>)info { [_owner dragEnded]; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info { return [_owner performDrop:info in:self]; }
@end

// ---------- Clock on the right of the taskbar ----------

@interface DKClockView : NSView
- (void)setActive:(BOOL)active; // minute timer only while the taskbar is visible
@end

@implementation DKClockView {
    NSTimer *_timer;
    NSDateFormatter *_time, *_date;
}
// Click: calendar and timer menu (clock module), like the date in the menu bar.
- (void)mouseDown:(NSEvent *)e {
    if (module_enabled(kModuleCalendarKey) || module_enabled(kModuleTimerKey)) clock_popup_menu(self);
}
- (void)viewDidMoveToWindow {
    if (!self.window) {
        [self setActive:NO];
        return;
    }
    _time = [NSDateFormatter new];
    _time.dateFormat = @"HH:mm";
    _date = [NSDateFormatter new];
    _date.locale = [NSLocale localeWithLocaleIdentifier:@"en_US"];
    _date.dateFormat = @"EEE, MMM d";
    [self setActive:self.window.isVisible && self.window.alphaValue > 0.5]; // dock currently shown
}
- (void)setActive:(BOOL)active {
    if (!active || !self.window) {
        [_timer invalidate];
        _timer = nil;
        return;
    }
    if (_timer) return;
    self.needsDisplay = YES; // time may have changed while hidden
    // Redraw on the full minute, then every minute.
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
    if (gClock == DKClockDateTime)
        [d drawAtPoint:NSMakePoint(x - 8 - dw, floor((NSHeight(self.bounds) - (df.ascender - df.descender)) / 2)) withAttributes:da];
    if (isTerminal()) DKDrawScanlines(self.bounds);
}
@end

// ---------- Dock window (one per screen) ----------

@interface DKDockWindow : NSPanel
@property(strong) NSScreen *dkScreen;
@property BOOL shown;
@property(strong) NSTimer *hideTimer;
@property(strong) NSPanel *edge; // invisible trigger at the screen edge
@end

@implementation DKDockWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// Content of the edge window: reports when the mouse (also while dragging from the Finder)
// reaches the screen edge. Replaces monitoring all mouse movement while the dock is hidden.
@interface DKEdgeView : NSView
@property(weak) DKController *owner;
@end

@interface DKController ()
- (void)edgeReached;
- (void)edgeMoved;
@end

@implementation DKEdgeView
- (instancetype)initWithOwner:(DKController *)owner {
    self = [super initWithFrame:NSZeroRect];
    _owner = owner;
    // Moved: entered alone fires only on the transition into the 1 pt strip. If that event was
    // lost (or swallowed while the dock was suppressed), any movement along the edge re-checks –
    // only costs something while the mouse is inside the strip.
    [self addTrackingArea:[[NSTrackingArea alloc]
                              initWithRect:NSZeroRect
                                   options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveAlways |
                                           NSTrackingInVisibleRect
                                     owner:self
                                  userInfo:nil]];
    [self registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]];
    return self;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseEntered:(NSEvent *)e { [_owner edgeReached]; }
- (void)mouseMoved:(NSEvent *)e { [_owner edgeMoved]; }
- (void)mouseDown:(NSEvent *)e { [_owner edgeReached]; }
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    [_owner edgeReached];
    return NSDragOperationNone;
}
@end

// ---------- Controller ----------

typedef NS_ENUM(NSInteger, DKDropAction) { DKDropNone, DKDropMove, DKDropOpenWith, DKDropAddApps, DKDropAddFolders };

@implementation DKController {
    NSMutableArray<DKDockWindow *> *_windows;
    NSArray<DKItem *> *_items;
    NSMutableArray<NSString *> *_appOrder; // order of apps in the dock: pinned, then running ones
    NSMutableArray<NSString *> *_runOrder; // running, unpinned apps in launch order
    NSSet<NSNumber *> *_windowPids;         // apps without a Dock icon that have a window (last check)
    NSDictionary<NSString *, NSString *> *_badges;
    NSTimer *_hoverTimer, *_badgeTimer;
    dispatch_queue_t _badgeQueue;
    BOOL _badgeBusy;
    NSSet<NSNumber *> *_regularPids;        // apps with a Dock icon at the last rebuild
    BOOL _windowsBusy, _windowsAgain;       // window check running, another one requested meanwhile
    DKDockWindow *_popupWindow; // dock the open preview/list belongs to
    DKDockWindow *_holdWindow;  // dock currently being dragged over – stays visible
    BOOL _alwaysVisible; // shown until the next selection (shortcut)
    BOOL _permanent;     // setting “Always”: shown on every screen all the time
    BOOL _suppressed; // after a selection: don't show again until the mouse has left the dock
    NSTimer *_suppressTimer; // checks the mouse position while suppressed
    BOOL _dirty; // apps launched/quit while hidden: rebuild before the dock shows again
    // Dragging
    DKItem *_dragItem;
    DKDropAction _dropAction;
    NSInteger _dropIndex;
    DKItemView *_dropTargetView;
    // Mouse movement – only while a dock is visible (see updateMouseMonitor)
    id _moveMonitor, _moveMonitorLocal;
    // Shortcut: double-tap (modifier key _tapFlag) or key combination (_hotKey)
    NSEventModifierFlags _tapFlag;
    id _flagsMonitor;
    EventHotKeyRef _hotKey;
    BOOL _tapDown, _tapClean;
    NSTimeInterval _tapDownAt, _lastTapAt;
    dispatch_source_t _sigterm;
}

- (void)start {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (![d objectForKey:kPinnedAppsKey]) { // first launch: import items from the system Dock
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

    // Badges are only read while a dock is visible (see updateBadgeTimer).
    [self refreshBadges];
    [self refreshWindowApps];

    NSNotificationCenter *wc = NSWorkspace.sharedWorkspace.notificationCenter;
    [wc addObserver:self selector:@selector(appsChanged) name:NSWorkspaceDidLaunchApplicationNotification object:nil];
    [wc addObserver:self selector:@selector(appsChanged) name:NSWorkspaceDidTerminateApplicationNotification object:nil];
    [wc addObserver:self selector:@selector(activeAppChanged) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    // After sleep or a Space switch the edge windows may lose their place in front – put them back.
    [wc addObserver:self selector:@selector(layoutWindows) name:NSWorkspaceDidWakeNotification object:nil];
    [wc addObserver:self selector:@selector(layoutWindows) name:NSWorkspaceScreensDidWakeNotification object:nil];
    [wc addObserver:self selector:@selector(layoutWindows) name:NSWorkspaceActiveSpaceDidChangeNotification object:nil];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self
           selector:@selector(layoutWindows)
               name:NSApplicationDidChangeScreenParametersNotification
             object:nil];
    [nc addObserver:self selector:@selector(updateVisibility) name:DKPopupDidHideNotification object:nil];
    [nc addObserver:self selector:@selector(settingsChanged) name:kSettingsNotification object:nil];
    [nc addObserver:self selector:@selector(tintChanged) name:kTintNotification object:nil];

    // Restore the system Dock on quit – also on `pkill`.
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

// Track mouse movement while the dock is visible (to hide it), is suppressed after a selection,
// or a preview is open. Otherwise only the edge window reports the mouse –
// when idle, no mouse movement wakes the app.
- (void)updateMouseMonitor {
    BOOL anyShown = NO;
    for (DKDockWindow *w in _windows) anyShown |= w.shown;
    BOOL need = !self.always && (anyShown || _suppressed || _holdWindow || preview_visible() || downloads_visible());
    if (need && !_moveMonitor) {
        _moveMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged
                                                              handler:^(NSEvent *e) {
                                                                [self updateVisibility];
                                                              }];
        _moveMonitorLocal = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged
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

- (BOOL)anyShown {
    for (DKDockWindow *w in _windows)
        if (w.shown) return YES;
    return NO;
}

// Mouse at the screen edge: entered the strip, moved along it, clicked it, or a Finder drag
// arrived. Self-healing: state that may have got stuck (interrupted drag, lost hide/suppress
// timer, stale layout) is cleared here, so the edge works again on the next mouse event there.
- (void)edgeReached {
    if (!(NSEvent.pressedMouseButtons & 1)) { // no button down → no drag can be in progress
        _dragItem = nil;
        _holdWindow = nil;
    }
    if (_dirty) {
        [self rebuild]; // calls updateVisibility
        return;
    }
    [self updateVisibility];
}

// Movement inside the edge strip. Only relevant while no dock is visible – then the
// move monitors take over.
- (void)edgeMoved {
    if (![self anyShown]) [self edgeReached];
}

// App launched or quit: the dock only changes visibly while it is shown – otherwise just
// remember it and rebuild when the mouse reaches the edge (no work for background launches).
- (void)appsChanged {
    if (self.always || [self anyShown] || _holdWindow) {
        [self rebuild];
    } else {
        _dirty = YES;
    }
}

// ---------- Content ----------

- (void)loadSettings {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *pos = [d stringForKey:kPositionKey], *theme = [d stringForKey:kThemeKey];
    gPos = [pos isEqualToString:@"left"] ? DKPosLeft : [pos isEqualToString:@"right"] ? DKPosRight : DKPosBottom;
    gTheme = [theme isEqualToString:@"terminal"] ? DKThemeTerminal : DKThemeDefault; // anything else (including old themes) → Default
    gLinux = [[d stringForKey:kModeKey] isEqualToString:@"linux"];
    NSString *clock = [d stringForKey:kClockKey];
    gClock = [clock isEqualToString:@"off"] ? DKClockOff : [clock isEqualToString:@"time"] ? DKClockTime : DKClockDateTime;
    _permanent = [[d stringForKey:kVisibilityKey] isEqualToString:@"always"];
    gIconsPerApp = MIN(kIconsPerAppMax, MAX(1, [d integerForKey:kIconsPerAppKey]));
    gTint = hexColor([d stringForKey:kTintKey]) ?: hexColor(kDockTintDefault);
    NSInteger level = [d integerForKey:kIconSizeKey]; // 0 = not set
    gSizeLevel = level >= 1 && level <= 5 ? level : kDockIconSizeDefault;
}

- (BOOL)always { return _alwaysVisible || _permanent; }

- (void)settingsChanged {
    [self loadSettings];
    [self applyToggleKey];
    preview_hide();
    downloads_hide();
    [self rebuild]; // file manager may have changed
    [self showBriefly];
}

// Color filter changed – arrives continuously while the color is being chosen: only redraw.
- (void)tintChanged {
    [self loadSettings];
    for (DKDockWindow *w in _windows)
        for (DKItemView *v in [(DKContentView *)w.contentView itemViews])
            if (v.item.tint > 0) v.needsDisplay = YES;
    if (gIconsPerApp > 1) [self showBriefly];
}

// Briefly show what the dock looks like now.
- (void)showBriefly {
    for (DKDockWindow *w in _windows) [self setWindow:w shown:YES];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(endBriefShow) object:nil];
    [self performSelector:@selector(endBriefShow) withObject:nil afterDelay:1.5];
}

- (void)endBriefShow {
    [self updateVisibility];
    for (DKDockWindow *w in _windows)
        if (![self wantsShown:w mouse:NSEvent.mouseLocation]) [self setWindow:w shown:NO];
}

// The icons of a program: one, or with several instances up to max.
- (NSArray<DKItem *> *)appItems:(NSString *)path apps:(NSArray<NSRunningApplication *> *)apps pinned:(BOOL)pinned max:(NSInteger)max {
    NSMutableArray<DKItem *> *items = [NSMutableArray array];
    for (NSArray<NSRunningApplication *> *part in splitInstances(byStartTime(apps ?: @[]), max)) {
        DKItem *it = [self appItem:path apps:part pinned:pinned];
        it.instances = apps.count;
        it.number = items.count;
        it.tint = tintFor(it.number, max);
        if (it.number) it.badge = nil; // badges are per program: only on the first icon
        [items addObject:it];
    }
    return items;
}

- (DKItem *)appItem:(NSString *)path apps:(NSArray<NSRunningApplication *> *)apps pinned:(BOOL)pinned {
    NSRunningApplication *app = apps.firstObject;
    DKItem *it = [DKItem new];
    it.kind = DKKindApp;
    it.url = [path hasPrefix:@"/"] ? [NSURL fileURLWithPath:path] : nil; // "pid:123" = no file
    it.apps = apps;
    it.pinned = pinned;
    it.badge = it.url ? _badges[path] : nil;
    // Never empty: fall back to a generic app icon and the process name or PID.
    it.icon = app.icon ?: (it.url ? [NSWorkspace.sharedWorkspace iconForFile:path] : nil)
                           ?: [NSWorkspace.sharedWorkspace iconForFile:@"/System/Library/CoreServices/CoreTypes.bundle"];
    it.icon = it.icon ?: [NSImage imageNamed:NSImageNameApplicationIcon];
    NSString *name = app.localizedName;
    if (!name.length && it.url) name = [NSFileManager.defaultManager displayNameAtPath:path].stringByDeletingPathExtension;
    if (!name.length && app) name = [NSString stringWithFormat:@"PID %d", app.processIdentifier];
    it.name = name ?: @"?";
    return it;
}

// A normal app with a Dock icon of its own – shown whether or not it has a window.
static BOOL hasDockIcon(NSRunningApplication *ra) {
    return ra.activationPolicy == NSApplicationActivationPolicyRegular && ra.bundleURL;
}

// Apps without a Dock icon of their own (menu bar apps, agents, this app) that have a window:
// visible, minimized, or on another Space (also full screen). Asks other apps via
// Accessibility where the window list alone doesn't tell – not on the main thread.
static NSSet<NSNumber *> *pidsWithWindows(NSArray<NSRunningApplication *> *apps) {
    NSMutableSet<NSNumber *> *candidates = [NSMutableSet set];
    for (NSRunningApplication *ra in apps)
        if (!hasDockIcon(ra)) [candidates addObject:@(ra.processIdentifier)];
    NSMutableSet<NSNumber *> *found = [NSMutableSet set];
    if (!candidates.count) return found;
    NSMutableDictionary<NSNumber *, NSMutableArray<NSNumber *> *> *unsure = [NSMutableDictionary dictionary]; // pid → windows
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    for (NSDictionary *w in (__bridge NSArray *)list) {
        NSNumber *pid = w[(id)kCGWindowOwnerPID];
        if (![candidates containsObject:pid] || [found containsObject:pid]) continue;
        int layer = [w[(id)kCGWindowLayer] intValue];
        if (layer < 0 || layer >= kCGDockWindowLevel) continue; // desktop, menus, overlays
        if ([w[(id)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect r;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r)) continue;
        if (r.size.width < 80 || r.size.height < 60) continue; // tiny helper windows
        BOOL onScreen = [w[(id)kCGWindowIsOnscreen] boolValue];
        if (onScreen && layer == 0) {
            [found addObject:pid];
        } else if (onScreen || [w[(id)kCGWindowName] length]) { // floating, minimized, on another Space – or just a hidden helper
            if (!unsure[pid]) unsure[pid] = [NSMutableArray array];
            [unsure[pid] addObject:w[(id)kCGWindowNumber]];
        }
    }
    if (list) CFRelease(list);
    for (NSNumber *pid in unsure) {
        if ([found containsObject:pid]) continue;
        if (preview_other_space_windows(unsure[pid]).count) {
            [found addObject:pid];
            continue;
        }
        NSDictionary<NSNumber *, NSString *> *ax = preview_ax_windows(pid.intValue);
        for (NSNumber *wid in unsure[pid])
            if ([ax[wid] isEqualToString:(__bridge NSString *)kAXStandardWindowSubrole]) [found addObject:pid];
    }
    return found;
}

// Looks for windows of apps without a Dock icon and for apps that got (or lost) their Dock icon
// after launch: games in Wine/CrossOver start as background processes, macOS sends no launch
// notification for them. Runs on activation, when a dock appears and regularly while one is
// visible; rebuilds only if something changed.
- (void)refreshWindowApps {
    if (_windowsBusy) {
        _windowsAgain = YES;
        return;
    }
    _windowsBusy = YES;
    NSArray<NSRunningApplication *> *apps = NSWorkspace.sharedWorkspace.runningApplications;
    if (!_badgeQueue) _badgeQueue = dispatch_queue_create("dock.badges", DISPATCH_QUEUE_SERIAL);
    dispatch_async(_badgeQueue, ^{
      NSSet<NSNumber *> *pids = pidsWithWindows(apps);
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_windowsBusy = NO;
        BOOL changed = ![pids isEqualToSet:self->_windowPids ?: [NSSet set]];
        self->_windowPids = pids;
        if (changed || ![[self dockIconPids] isEqualToSet:self->_regularPids ?: [NSSet set]]) [self appsChanged];
        if (self->_windowsAgain) {
            self->_windowsAgain = NO;
            [self refreshWindowApps];
        }
      });
    });
}

- (NSSet<NSNumber *> *)dockIconPids {
    NSMutableSet<NSNumber *> *pids = [NSMutableSet set];
    for (NSRunningApplication *ra in NSWorkspace.sharedWorkspace.runningApplications)
        if (hasDockIcon(ra)) [pids addObject:@(ra.processIdentifier)];
    return pids;
}

- (NSSet<NSString *> *)pinnedApps {
    return [NSSet setWithArray:[NSUserDefaults.standardUserDefaults stringArrayForKey:kPinnedAppsKey] ?: @[]];
}

- (NSMutableArray<NSString *> *)folders {
    return [[NSUserDefaults.standardUserDefaults stringArrayForKey:kPinnedOthersKey] mutableCopy]
               ?: [NSMutableArray array];
}

// Save pinned apps in the current dock order.
- (void)savePinned:(NSSet<NSString *> *)pinned {
    NSMutableArray *ordered = [NSMutableArray array];
    for (NSString *p in _appOrder)
        if ([pinned containsObject:p]) [ordered addObject:p];
    [NSUserDefaults.standardUserDefaults setObject:ordered forKey:kPinnedAppsKey];
}

- (void)rebuild {
    _dirty = NO;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSWorkspace *ws = NSWorkspace.sharedWorkspace;
    // File manager and System Settings have fixed places and don't appear in the other sections.
    NSString *fmPath = dock_file_manager_path();
    NSString *setPath = [ws URLForApplicationWithBundleIdentifier:kSettingsID].path.stringByStandardizingPath;
    NSMutableArray<NSString *> *pinnedList = [NSMutableArray array];
    for (NSString *p in [d stringArrayForKey:kPinnedAppsKey] ?: @[])
        if (![p isEqualToString:fmPath] && ![p isEqualToString:setPath] && [fm fileExistsAtPath:p] && ![pinnedList containsObject:p])
            [pinnedList addObject:p];
    NSSet<NSString *> *pinned = [NSSet setWithArray:pinnedList];

    NSArray<NSRunningApplication *> *apps = ws.runningApplications;
    _regularPids = [self dockIconPids];
    NSMutableDictionary<NSString *, NSMutableArray<NSRunningApplication *> *> *running = [NSMutableDictionary dictionary]; // all instances per path
    NSMutableArray<NSString *> *runningPaths = [NSMutableArray array];
    NSMutableSet<NSString *> *withDockIcon = [NSMutableSet set];
    NSMutableArray<NSRunningApplication *> *fmApps = [NSMutableArray array], *setApps = [NSMutableArray array];
    for (NSRunningApplication *ra in apps) {
        BOOL regular = hasDockIcon(ra);
        BOOL hasWindow = [_windowPids containsObject:@(ra.processIdentifier)];
        if (!regular && !hasWindow) continue;
        NSString *path = (ra.bundleURL ?: ra.executableURL).path.stringByStandardizingPath
                             ?: [NSString stringWithFormat:@"pid:%d", ra.processIdentifier];
        if ([path isEqualToString:fmPath]) { [fmApps addObject:ra]; continue; }
        if ([path isEqualToString:setPath]) { [setApps addObject:ra]; continue; }
        if ([ra.bundleIdentifier isEqualToString:kFinderID]) continue; // no Finder in the dock
        if (regular) [withDockIcon addObject:path];
        if (running[path]) { // another instance of the same program
            [running[path] addObject:ra];
            continue;
        }
        running[path] = [NSMutableArray arrayWithObject:ra];
        [runningPaths addObject:path];
    }

    // Running, unpinned apps keep their launch order; newly launched ones go to the end.
    if (!_runOrder) _runOrder = [NSMutableArray array];
    for (NSString *p in [_runOrder copy])
        if (!running[p] || [pinned containsObject:p]) [_runOrder removeObject:p];
    for (NSString *p in runningPaths)
        if (![pinned containsObject:p] && ![_runOrder containsObject:p]) [_runOrder addObject:p];
    // Same order as the item views, so dragging/inserting hits the right positions.
    _appOrder = [[pinnedList arrayByAddingObjectsFromArray:_runOrder] mutableCopy];

    NSMutableArray<NSArray<DKItem *> *> *groups = [NSMutableArray array];
    if ([fm fileExistsAtPath:fmPath]) { // 1. file manager, always shown as a plain folder
        DKItem *it = [self appItems:fmPath apps:fmApps pinned:YES max:1].firstObject;
        it.fixed = YES;
        it.icon = [[NSImage imageNamed:NSImageNameFolder] copy];
        [groups addObject:@[ it ]];
    }
    NSMutableArray<DKItem *> *group = [NSMutableArray array]; // 2. pinned apps
    for (NSString *p in pinnedList) [group addObjectsFromArray:[self appItems:p apps:running[p] pinned:YES max:gIconsPerApp]];
    [groups addObject:group];
    group = [NSMutableArray array]; // 3. running, not pinned
    for (NSString *p in _runOrder) {
        for (DKItem *it in [self appItems:p apps:running[p] pinned:NO max:gIconsPerApp]) {
            it.windowOnly = ![withDockIcon containsObject:p];
            [group addObject:it];
        }
    }
    [groups addObject:group];

    NSMutableArray<DKItem *> *folders = [NSMutableArray array]; // 4. folders + System Settings
    for (NSString *p in [self folders]) {
        if (![fm fileExistsAtPath:p]) continue;
        DKItem *it = [DKItem new];
        it.kind = DKKindFolder;
        it.url = [NSURL fileURLWithPath:p];
        it.pinned = YES;
        it.icon = [ws iconForFile:p];
        it.name = [fm displayNameAtPath:p];
        [folders addObject:it];
    }
    if (setPath) {
        DKItem *it = [self appItems:setPath apps:setApps pinned:YES max:1].firstObject;
        it.fixed = YES;
        [folders addObject:it];
    }
    for (DKItem *it in folders) it.tail = YES;
    [groups addObject:folders];

    // Join sections with separators, skip empty sections.
    NSMutableArray<DKItem *> *items = [NSMutableArray array];
    for (NSArray<DKItem *> *g in groups) {
        if (!g.count) continue;
        if (items.count) {
            DKItem *sep = [DKItem new];
            sep.kind = DKKindSeparator;
            sep.tail = g.firstObject.tail;
            [items addObject:sep];
        }
        [items addObjectsFromArray:g];
    }

    _items = items;
    [self layoutWindows];
}

// Reads the badges in the background (Accessibility queries to the Dock take a few
// milliseconds) and then applies them on the main thread.
- (void)refreshBadges {
    if (_badgeBusy) return;
    _badgeBusy = YES;
    // Create on demand: in always-on mode the dock is shown during the rebuild already.
    if (!_badgeQueue) _badgeQueue = dispatch_queue_create("dock.badges", DISPATCH_QUEUE_SERIAL);
    dispatch_async(_badgeQueue, ^{
      NSDictionary *badges = systemDockBadges();
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_badgeBusy = NO;
        if ([badges isEqualToDictionary:self->_badges ?: @{}]) return;
        self->_badges = badges;
        for (DKItem *it in self->_items)
            if (it.kind == DKKindApp && !it.number) it.badge = badges[it.url.path];
        for (DKDockWindow *w in self->_windows)
            for (DKItemView *v in [(DKContentView *)w.contentView itemViews]) v.needsDisplay = YES;
      });
    });
}

// Timer only while at least one dock is visible; update immediately when shown.
// In always-on mode the dock is visible all day: poll less often there.
// Regularly while a dock is visible.
- (void)refreshShown {
    [self refreshBadges];
    if (!_dragItem) [self refreshWindowApps];
}

- (void)updateBadgeTimer {
    BOOL anyShown = [self anyShown];
    NSTimeInterval interval = self.always ? kBadgeIntervalAlways : kBadgeInterval;
    if (_badgeTimer && (!anyShown || _badgeTimer.timeInterval != interval)) {
        [_badgeTimer invalidate];
        _badgeTimer = nil;
    }
    if (anyShown && !_badgeTimer) {
        [self refreshBadges];
        _badgeTimer = [NSTimer scheduledTimerWithTimeInterval:interval
                                                       target:self
                                                     selector:@selector(refreshShown)
                                                     userInfo:nil
                                                      repeats:YES];
        _badgeTimer.tolerance = interval / 4;
    }
}

// Create one dock window per screen and fill it with icons.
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
    edge.ignoresMouseEvents = NO; // otherwise events would fall through the transparent window
    edge.acceptsMouseMovedEvents = YES; // movement along the strip (self-healing, see DKEdgeView)
    edge.collectionBehavior = w.collectionBehavior;
    edge.contentView = [[DKEdgeView alloc] initWithOwner:self];
    w.edge = edge;
    return w;
}

// Edge window: 1 pt wide at the screen edge, as long as the dock.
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

    // Shrink icons if the dock would otherwise be longer than the screen.
    NSUInteger icons = 0, seps = 0;
    for (DKItem *it in _items) it.kind == DKKindSeparator ? seps++ : icons++;
    CGFloat maxLen = (vertical ? vf.size.height : sf.size.width) - 2 * kMargin;
    CGFloat icon = dockIcon();
    if (icons && icons * (icon + kItemPad) + seps * kSepW + 2 * kItemPad > maxLen)
        icon = floor((maxLen - seps * kSepW - 2 * kItemPad) / icons - kItemPad);

    // Determine the length first, then lay out (vertically from top to bottom).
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

// “Linux” mode: bar across the whole screen edge. Horizontal: non-running apps and
// folders as icon buttons, running apps as buttons with names, clock on the right.
// Vertical (left/right): icons only, from top to bottom.
- (void)layoutTaskbar:(DKDockWindow *)w screen:(NSScreen *)screen {
    DKContentView *cv = (DKContentView *)w.contentView;
    BOOL vertical = isVertical();
    NSRect sf = screen.frame, vf = screen.visibleFrame;
    CGFloat len = vertical ? NSHeight(vf) : NSWidth(sf);
    BOOL (^isWide)(DKItem *) = ^BOOL(DKItem *it) { // pinned apps stay icons
      return !vertical && it.kind == DKKindApp && it.app && !it.pinned;
    };

    // Smaller bar if the icons would otherwise not fit.
    CGFloat bar = barIcon() + kBarPad, space = len - 8 - (vertical ? 0 : clockWidth());
    NSUInteger icons = 0;
    for (DKItem *it in _items) {
        if (it.kind == DKKindSeparator) space -= kSepW;
        else icons++;
        if (isWide(it)) space -= kTaskPad;
    }
    if (icons) bar = MIN(bar, MAX(kBarMin, floor(space / icons)));
    CGFloat icon = bar - kBarPad;
    NSRect frame = gPos == DKPosLeft    ? NSMakeRect(NSMinX(sf), NSMinY(vf), bar, NSHeight(vf))
                   : gPos == DKPosRight ? NSMakeRect(NSMaxX(sf) - bar, NSMinY(vf), bar, NSHeight(vf))
                                        : NSMakeRect(NSMinX(sf), NSMinY(sf), NSWidth(sf), bar);

    NSMutableArray<DKItemView *> *views = [NSMutableArray array];
    CGFloat fixed = 0;
    NSUInteger tasks = 0;
    for (DKItem *it in _items) {
        DKItemView *v = [[DKItemView alloc] initWithItem:it iconSize:icon owner:self];
        v.wide = isWide(it);
        if (v.wide) tasks++;
        else fixed += it.kind == DKKindSeparator ? kSepW : bar;
        [views addObject:v];
    }
    CGFloat avail = len - 8 - (vertical ? 0 : clockWidth()) - fixed;
    CGFloat taskW = tasks ? floor(MAX(bar + kTaskPad, MIN(icon + kTaskText, avail / tasks))) : 0;

    // Folder section at the far end (right before the clock, or at the bottom).
    CGFloat tailLen = 0;
    for (DKItemView *v in views)
        if (v.item.tail) tailLen += v.item.kind == DKKindSeparator ? kSepW : bar;
    CGFloat pos = 4, tailStart = len - 4 - (vertical ? 0 : clockWidth()) - tailLen;
    for (DKItemView *v in views) {
        CGFloat along = v.wide ? taskW : v.item.kind == DKKindSeparator ? kSepW : bar;
        if (v.item.tail && pos < tailStart) pos = tailStart;
        if (vertical) {
            pos += along;
            v.frame = NSMakeRect(0, len - pos, bar, along);
        } else {
            v.frame = NSMakeRect(pos, 0, along, bar);
            pos += along;
        }
        [cv addSubview:v];
    }
    if (!vertical && gClock != DKClockOff) {
        DKClockView *clock = [[DKClockView alloc] initWithFrame:NSMakeRect(len - clockWidth(), 0, clockWidth(), bar)];
        [cv addSubview:clock];
    }
    [w setFrame:frame display:YES];
    [cv applyTheme];
    [self placeEdge:w];
}

// Taskbar: highlight the active app.
- (void)activeAppChanged {
    BOOL anyShown = self.always;
    for (DKDockWindow *w in _windows) anyShown |= w.shown;
    if (anyShown) [self refreshWindowApps]; // a menu bar app may have opened a window (hidden: done on show)
    if (!gLinux) return;
    for (DKDockWindow *w in _windows)
        for (DKItemView *v in [(DKContentView *)w.contentView itemViews]) v.needsDisplay = YES;
}

// ---------- Show/hide ----------

// Should this screen's dock be visible?
- (BOOL)wantsShown:(DKDockWindow *)w mouse:(NSPoint)p {
    if (w == _holdWindow) return YES;
    if (_permanent) return YES;
    if (_suppressed) return NO;
    if (_alwaysVisible) return YES;
    if ((preview_visible() || downloads_visible()) && w == _popupWindow) return YES; // preview/list open
    if (w.shown && NSPointInRect(p, NSInsetRect(w.frame, -kMargin - 2, -kMargin - 2))) return YES;
    // mouse at the dock's screen edge, within the dock's extent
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
    if (_suppressed) { // lift the suppression once the mouse is outside all docks (including the edge below)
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
    if (w.shown == shown) {
        // Repair: marked as shown but no longer on screen (e.g. after sleep or a Space switch)
        // or left transparent by an interrupted fade.
        if (shown && (!w.isVisible || w.alphaValue < 0.01)) {
            [w orderFrontRegardless];
            w.alphaValue = 1;
        }
        return;
    }
    w.shown = shown;
    for (NSView *v in w.contentView.subviews)
        if ([v isKindOfClass:DKClockView.class]) [(DKClockView *)v setActive:shown];
    if (shown) [self refreshWindowApps];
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
          if (w.shown) return;
          [w orderOut:nil];
          // Hidden again: make sure the trigger strip is in front of anything that was
          // ordered in at the same level meanwhile (cheap, once per hide).
          [w.edge orderFrontRegardless];
        }];
}

// After a selection: hide the dock immediately. It stays hidden – even if icons beneath it
// are rebuilt (e.g. because the chosen app launches) – until the mouse leaves the dock area.
// A selection also ends always-on mode – back to auto-show mode as before.
- (void)dismiss {
    [_hoverTimer invalidate];
    _hoverTimer = nil;
    if (_permanent) { // stays; only the preview/list closes
        preview_hide();
        downloads_hide();
        return;
    }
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
    // Lift the suppression once the mouse has left the docks. Not via the mouse monitors alone:
    // they see nothing while this app is active (clock menu, a dialog) – the dock then stayed
    // locked at the edge until the shortcut. Runs only while suppressed.
    // Common modes: also while a menu (menu bar item, context menu) is tracking. On lifting,
    // re-evaluate visibility – a mouse already resting in the edge strip gets no new
    // "entered" event and would otherwise find the dock dead.
    [_suppressTimer invalidate];
    _suppressTimer = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
      if (!self->_suppressed) {
          [t invalidate];
          return;
      }
      NSPoint p = NSEvent.mouseLocation;
      for (DKDockWindow *w in self->_windows)
          if (NSPointInRect(p, w.frame)) return;
      [t invalidate];
      self->_suppressed = NO;
      [self updateVisibility];
    }];
    _suppressTimer.tolerance = 0.1;
    [NSRunLoop.mainRunLoop addTimer:_suppressTimer forMode:NSRunLoopCommonModes];
}

- (void)toggleAlwaysVisible {
    if (_permanent) return; // always shown anyway
    _suppressed = NO;
    if (!_dragItem) _holdWindow = nil; // leftover from an interrupted drag would keep the dock shown
    _alwaysVisible = !_alwaysVisible;
    if (!_alwaysVisible) { // hide means hide: also close a preview/list that holds the dock open
        preview_hide();
        downloads_hide();
    }
    [NSUserDefaults.standardUserDefaults setBool:_alwaysVisible forKey:kAlwaysVisibleKey];
    if (_dirty) [self rebuild]; // calls updateVisibility
    [self updateVisibility];
    [self updateBadgeTimer]; // interval depends on the mode
}

// ---------- Shortcut for “always show” ----------

static OSStatus hotKeyPressed(EventHandlerCallRef ref, EventRef event, void *ctx) {
    EventHotKeyID hid;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof hid, NULL, &hid) != noErr ||
        hid.signature != 'tbdk')
        return eventNotHandledErr; // another module's hot key (notes)
    DKController *c = (__bridge DKController *)ctx;
    dispatch_async(dispatch_get_main_queue(), ^{
      [c toggleAlwaysVisible];
    });
    return noErr;
}

// Reads the setting and sets up either the double-tap (monitoring modifier keys)
// or a system-wide key combination (Carbon hotkey, costs nothing when idle).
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
    if (parts.count < 3 || ![parts[0] isEqualToString:@"combo"]) return; // “off”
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

// Was a key or mouse button pressed in the last `seconds` seconds?
// (Queries the system's timestamp instead of reading every keystroke.)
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
        if (_lastTapAt > 0 && inputWithin(now - _lastTapAt)) _lastTapAt = 0; // key pressed between the two taps
    } else if (!down && _tapDown) {
        _tapDown = NO;
        if (!_tapClean || now - _tapDownAt > kMaxTapDuration || inputWithin(now - _tapDownAt)) {
            _lastTapAt = 0; // held, too long, or combined with a key (e.g. ⌘C)
        } else if (_lastTapAt > 0 && now - _lastTapAt < kDoubleTapInterval) {
            _lastTapAt = 0;
            [self toggleAlwaysVisible];
        } else {
            _lastTapAt = now;
        }
    } else if (down && f != _tapFlag) {
        _tapClean = NO; // combined with other modifier keys
    } else if (!down && f) {
        _lastTapAt = 0; // another modifier key in between
    }
}

// Shortcut label for menus, e.g. “⌘ ⌘”.
- (NSString *)toggleKeyLabel {
    NSString *key = [NSUserDefaults.standardUserDefaults stringForKey:kToggleKey] ?: @"cmd";
    NSDictionary *taps = @{@"cmd" : @"⌘ ⌘", @"opt" : @"⌥ ⌥", @"ctrl" : @"⌃ ⌃", @"shift" : @"⇧ ⇧"};
    if (taps[key]) return taps[key];
    NSArray *parts = [key componentsSeparatedByString:@":"];
    return parts.count >= 4 ? parts[3] : nil;
}

// ---------- Icons: hover, click, menu ----------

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
    if (preview_visible() || downloads_visible()) { // switching between icons: immediately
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

// Show the preview (app) or downloads list (Downloads folder) above the icon.
- (void)popupFor:(DKItemView *)v {
    _popupWindow = (DKDockWindow *)v.window;
    // Extend the anchor to the edge of the dock window: the preview attaches without a gap,
    // so the mouse never leaves the dock or preview on its way from the icon to the preview.
    NSRect anchor = [v iconRectOnScreen], wf = _popupWindow.frame;
    switch (gPos) {
    case DKPosLeft: anchor.size.width = NSMaxX(wf) - NSMinX(anchor); break;
    case DKPosRight: anchor.size.width = NSMaxX(anchor) - NSMinX(wf), anchor.origin.x = NSMinX(wf); break;
    default: anchor.size.height = NSMaxY(wf) - NSMinY(anchor);
    }
    if (v.item.kind == DKKindApp) {
        downloads_hide();
        preview_show(v.item.apps, anchor, _popupWindow.dkScreen);
    } else {
        preview_hide();
        downloads_show(anchor, _popupWindow.dkScreen);
    }
}

- (void)itemClicked:(DKItemView *)v {
    DKItem *it = v.item;
    NSRunningApplication *instance = nil;
    if (it.instances > 1) { // opening by path can't tell instances apart: pick the one used last (window in front)
        instance = frontInstance(it.apps);
        // No visible window: with a single icon for all, open as usual – that also brings up a window.
        if (!instance && it.apps.count < it.instances) instance = it.app;
    }
    if (instance) {
        preview_activate(instance);
    } else if (it.kind == DKKindApp && (it.windowOnly || !it.url)) {
        [it.app activateWithOptions:NSApplicationActivateAllWindows]; // no Dock icon: just bring its windows forward
    } else if (it.kind == DKKindApp) {
        // Launches the app or brings it to the front (opens a window if none is open).
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [NSWorkspace.sharedWorkspace openApplicationAtURL:it.url configuration:cfg completionHandler:nil];
    } else {
        dock_open_in_file_manager(it.url); // folders (including Downloads) always in the chosen file manager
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

// Menu actions don't hide the dock (Remove, Quit, etc.).
- (NSMenu *)menuForItem:(DKItem *)it {
    preview_hide();
    downloads_hide();
    __weak DKController *weakSelf = self;
    NSMenu *m = [NSMenu new];
    NSString *fmName = [NSFileManager.defaultManager displayNameAtPath:dock_file_manager_path()].stringByDeletingPathExtension;
    if (it.kind == DKKindApp && !it.fixed && !it.windowOnly && it.url) {
        [self addTo:m
              title:it.pinned ? @"Remove from Dock" : @"Keep in Dock"
             action:^{
               [weakSelf setApp:it.url.path pinned:!it.pinned];
             }];
        [self addTo:m
              title:[NSString stringWithFormat:@"Show in %@", fmName]
             action:^{
               dock_open_in_file_manager(it.url.URLByDeletingLastPathComponent);
             }];
    }
    if (it.kind == DKKindApp) {
        if (it.app) {
            [m addItem:NSMenuItem.separatorItem];
            [self addTo:m
                  title:it.apps.count > 1 ? [NSString stringWithFormat:@"Quit All (%lu)", (unsigned long)it.apps.count] : @"Quit"
                 action:^{
                   for (NSRunningApplication *a in it.apps) [a terminate];
                 }];
        }
    } else if (it.kind == DKKindFolder) {
        [self addTo:m
              title:[NSString stringWithFormat:@"Open in %@", fmName]
             action:^{
               dock_open_in_file_manager(it.url);
             }];
        [self addTo:m
              title:@"Remove from Dock"
             action:^{
               [weakSelf removeFolder:it.url.path];
             }];
    }
    if (_permanent) return m; // setting “Always”: nothing to toggle
    [m addItem:NSMenuItem.separatorItem];
    NSString *shortcut = [self toggleKeyLabel];
    NSMenuItem *always = [self addTo:m
                               title:shortcut ? [NSString stringWithFormat:@"Always Show Dock (%@)", shortcut]
                                              : @"Always Show Dock"
                              action:^{
                                [weakSelf toggleAlwaysVisible];
                              }];
    always.state = _alwaysVisible ? NSControlStateValueOn : NSControlStateValueOff;
    return m;
}

// ---------- Modifying items ----------

- (void)setApp:(NSString *)path pinned:(BOOL)pin {
    NSMutableSet *pinned = [[self pinnedApps] mutableCopy];
    pin ? [pinned addObject:path] : [pinned removeObject:path];
    [self savePinned:pinned]; // position is kept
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
    NSMutableSet *pinned = [[self pinnedApps] mutableCopy];
    NSInteger pinnedCount = 0; // pinned apps come first in _appOrder
    for (NSString *p in _appOrder) pinnedCount += [pinned containsObject:p];
    [list removeObjectAtIndex:from];
    if (from < index) index--;
    index = MIN(MAX(index, 0), (NSInteger)list.count);
    [list insertObject:path atIndex:index];
    if (it.kind == DKKindApp) {
        // Dropped into the pinned section → pinned; a running app dropped behind it → unpinned.
        if (it.pinned) pinnedCount--;
        if (index <= pinnedCount) [pinned addObject:path];
        else if (it.app) [pinned removeObject:path];
        [self savePinned:pinned];
    } else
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

// ---------- Dragging: source (dragging an icon out of the dock) ----------

- (void)beginDragOf:(DKItemView *)v event:(NSEvent *)e {
    [_hoverTimer invalidate];
    _hoverTimer = nil;
    preview_hide();
    downloads_hide();
    _dragItem = v.item;
    _holdWindow = (DKDockWindow *)v.window;
    v.hovered = NO;

    NSPasteboardItem *pi = [NSPasteboardItem new];
    [pi setString:v.item.url.path forType:kDragType]; // deliberately no file URL: Finder must not move anything
    NSDraggingItem *di = [[NSDraggingItem alloc] initWithPasteboardWriter:pi];
    [di setDraggingFrame:[v iconRect] contents:v.item.tint > 0 ? DKStyledIcon(v.item, v.iconSize) : v.item.icon];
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
    s.animatesToStartingPositionsOnCancelOrFail = inside; // outside: vanishes instead of snapping back
    [(inside ? NSCursor.arrowCursor : NSCursor.disappearingItemCursor) set];
}

- (void)draggingSession:(NSDraggingSession *)s endedAtPoint:(NSPoint)p operation:(NSDragOperation)op {
    DKItem *it = _dragItem;
    _dragItem = nil;
    _holdWindow = nil;
    [NSCursor.arrowCursor set];
    // Dragged out of the dock → remove (running apps stay, just no longer pinned).
    if (it && op == NSDragOperationNone && ![self pointInsideDock:p]) {
        if (it.kind == DKKindApp)
            [self setApp:it.url.path pinned:NO];
        else
            [self removeFolder:it.url.path];
    }
    [self updateVisibility];
}

// ---------- Dragging: destination (dropping onto the dock) ----------

- (DKItemView *)itemViewAt:(NSPoint)p in:(DKContentView *)cv {
    for (DKItemView *v in cv.itemViews)
        if (v.item.kind != DKKindSeparator && NSPointInRect(p, v.frame)) return v;
    return nil;
}

// Insertion index within the section (apps or folders; the icons of one program count as one) and position of the insertion marker
// (x, or y for a vertical dock; there the icons run from top to bottom).
- (NSInteger)insertionIndexAt:(NSPoint)p kind:(DKKind)kind in:(DKContentView *)cv marker:(CGFloat *)marker {
    BOOL vertical = isVertical();
    NSMutableArray<NSValue *> *frames = [NSMutableArray array];
    for (DKItemView *v in cv.itemViews) {
        if (v.item.kind != kind || v.item.fixed) continue;
        NSRect f = v.frame;
        if (v.item.number && frames.count) { // further icon of the same program
            f = NSUnionRect(f, frames.lastObject.rectValue);
            [frames removeLastObject];
        }
        [frames addObject:[NSValue valueWithRect:f]];
    }
    NSInteger index = 0;
    for (NSValue *f in frames)
        if (vertical ? NSMidY(f.rectValue) > p.y : NSMidX(f.rectValue) < p.x) index++;
    if (index < (NSInteger)frames.count)
        *marker = vertical ? NSMaxY(frames[index].rectValue) : NSMinX(frames[index].rectValue);
    else if (frames.count)
        *marker = vertical ? NSMinY(frames.lastObject.rectValue) : NSMaxX(frames.lastObject.rectValue);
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

    // icon from the dock: reorder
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
    // Files onto an app → open with it. Folders only if they land right on the center,
    // otherwise they get pinned. Apps are always pinned.
    BOOL center = hit && NSPointInRect(p, isVertical() ? NSInsetRect(hit.frame, 0, hit.frame.size.height * 0.2)
                                                       : NSInsetRect(hit.frame, hit.frame.size.width * 0.2, 0));
    if (hit.item.kind == DKKindApp && !allApps && (!allFolders || center)) {
        _dropTargetView = hit;
        hit.dropTarget = YES;
        _dropAction = DKDropOpenWith;
        return NSDragOperationCopy;
    }
    if (allApps || allFolders) { // pin apps or folders
        DKKind kind = allApps ? DKKindApp : DKKindFolder;
        _dropIndex = [self insertionIndexAt:p kind:kind in:cv marker:&mx];
        [cv showMarkerAt:mx];
        _dropAction = allApps ? DKDropAddApps : DKDropAddFolders;
        return NSDragOperationLink;
    }
    return NSDragOperationNone;
}

// Any drag over the dock has ended (dropped, cancelled with Esc, dropped elsewhere).
// draggingExited: is not guaranteed in every case – a leftover _holdWindow would keep the dock
// pinned (and drop feedback visible).
- (void)dragEnded {
    if (_dragItem) return; // own drag: draggingSession:endedAtPoint: cleans up
    _holdWindow = nil;
    for (DKDockWindow *w in _windows) [self clearDropFeedback:(DKContentView *)w.contentView];
    [self updateVisibility];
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
    if (!module_enabled(kModuleDockKey)) return; // module off (setting is read at launch)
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
        // Dorian (Tauri app) doesn't accept folders via “open document”, only as a launch argument.
        // So always launch a new instance with the path: if Dorian is already running, its
        // single-instance plugin forwards the path to the open window and the new instance quits.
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
