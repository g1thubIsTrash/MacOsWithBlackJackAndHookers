// Window previews above dock icons (same idea as DockDoor).
//
// ScreenCaptureKit provides the app's windows and small thumbnails,
// a non-activating panel shows them above the icon. Click → bring window to front,
// ✕ → close window (quit the app when it's the last window).
// An icon can stand for several instances of a program: every window belongs to its own
// process, so focusing, closing and quitting always go to the instance that owns the window.
#import <ApplicationServices/ApplicationServices.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import "dockinternal.h"
#include <dlfcn.h>

// Private API, but stable for years: returns the CGWindowID for an AX window.
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *windowID);
// Private as well: which Spaces a window is on, and bringing a window of another Space to the front.
extern int CGSMainConnectionID(void);
extern CFArrayRef CGSCopyManagedDisplaySpaces(int cid);
extern CFArrayRef CGSCopySpacesForWindows(int cid, int mask, CFArrayRef windows);

NSString *const DKPopupDidHideNotification = @"DKPopupDidHide";

static const CGFloat kTileW = 220, kTileH = 140, kTitleH = 20, kGap = 8, kInset = 10;
static const CGFloat kQuitW = 80, kQuitH = 64; // “Quit App” tile for apps without windows
static const NSUInteger kMaxTiles = 10;

static void focusWindow(pid_t pid, CGWindowID wid);
static void closeWindow(pid_t pid, CGWindowID wid);
static BOOL isRealWindow(CGWindowID wid, NSInteger layer, CGSize size, BOOL onScreen, NSString *title,
                         NSDictionary<NSNumber *, NSString *> *ax, NSSet<NSNumber *> *otherSpace);

static NSImage *redX(CGFloat pointSize, NSString *description) {
    NSImageSymbolConfiguration *cfg = [[NSImageSymbolConfiguration configurationWithPointSize:pointSize
                                                                                       weight:NSFontWeightBold]
        configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[
            NSColor.whiteColor, NSColor.systemRedColor
        ]]];
    return [[NSImage imageWithSystemSymbolName:@"xmark.circle.fill" accessibilityDescription:description]
        imageWithSymbolConfiguration:cfg];
}

// ---------- Preview tile ----------

// Button that responds to the first click immediately, even in the inactive panel.
@interface DPCloseButton : NSButton
@end
@implementation DPCloseButton
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
@end

@interface DPTile : NSView
@property(strong) NSImageView *imageView;
@property(strong) NSButton *closeButton;
@property(copy) void (^onClick)(void);
@property(copy) void (^onClose)(void);
@end

@implementation DPTile
- (instancetype)initWithFrame:(NSRect)frame title:(NSString *)title image:(NSImage *)image {
    self = [super initWithFrame:frame];
    self.wantsLayer = YES;
    self.layer.cornerRadius = 8;

    _imageView = [[NSImageView alloc]
        initWithFrame:NSMakeRect(6, kTitleH, frame.size.width - 12, frame.size.height - kTitleH - 6)];
    _imageView.imageScaling = NSImageScaleProportionallyUpOrDown;
    _imageView.image = image;
    // No panel background: shadows lift the image and title off the desktop.
    NSShadow *shadow = [NSShadow new];
    shadow.shadowColor = [NSColor colorWithWhite:0 alpha:0.6];
    shadow.shadowBlurRadius = 6;
    shadow.shadowOffset = NSMakeSize(0, -2);
    _imageView.shadow = shadow;
    [self addSubview:_imageView];

    NSTextField *label = [NSTextField labelWithString:title.length ? title : @"Untitled"];
    label.frame = NSMakeRect(4, 2, frame.size.width - 8, kTitleH - 4);
    label.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    label.textColor = NSColor.whiteColor;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.alignment = NSTextAlignmentCenter;
    NSShadow *textShadow = [NSShadow new];
    textShadow.shadowColor = NSColor.blackColor;
    textShadow.shadowBlurRadius = 3;
    label.shadow = textShadow;
    [self addSubview:label];

    // Close button at the top left (like the red traffic light), appears on hover.
    _closeButton = [[DPCloseButton alloc] initWithFrame:NSMakeRect(2, frame.size.height - 22, 20, 20)];
    _closeButton.image = redX(15, @"Close Window");
    _closeButton.bordered = NO;
    _closeButton.imagePosition = NSImageOnly;
    _closeButton.toolTip = @"Close Window";
    _closeButton.target = self;
    _closeButton.action = @selector(closeClicked:);
    _closeButton.hidden = YES;
    [self addSubview:_closeButton];

    [self addTrackingArea:[[NSTrackingArea alloc]
                              initWithRect:NSZeroRect
                                   options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways |
                                           NSTrackingInVisibleRect
                                     owner:self
                                  userInfo:nil]];
    return self;
}
- (void)mouseEntered:(NSEvent *)e {
    self.layer.backgroundColor = [NSColor colorWithWhite:0.5 alpha:0.3].CGColor;
    self.closeButton.hidden = NO;
}
- (void)mouseExited:(NSEvent *)e {
    self.layer.backgroundColor = nil;
    self.closeButton.hidden = YES;
}
- (void)closeClicked:(id)sender {
    if (self.onClose) self.onClose();
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseDown:(NSEvent *)e {}
- (void)mouseUp:(NSEvent *)e {
    if (self.onClick) self.onClick();
}
@end

// ---------- Panel ----------

@interface DPPanel : NSPanel
@end
@implementation DPPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// ---------- Controller ----------

@interface DPController : NSObject
@property(readonly) BOOL visible;
@end

@implementation DPController {
    DPPanel *_panel;
    NSView *_background; // transparent container for the tiles
    NSTimer *_hideTimer;
    NSArray<NSRunningApplication *> *_shownApps; // instances whose windows are shown
    NSRect _anchor;
    NSScreen *_screen;
    NSUInteger _generation; // discards stale asynchronous results
    NSCache<NSNumber *, NSImage *> *_thumbs;
    id _clickMonitor; // click in another app → close; only while the preview is open
}

- (instancetype)init {
    self = [super init];
    _thumbs = [NSCache new];
    _thumbs.countLimit = 16; // ~0.5 MB each at Retina size
    if (!CGPreflightScreenCaptureAccess()) CGRequestScreenCaptureAccess();

    _panel = [[DPPanel alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:YES];
    _panel.level = NSPopUpMenuWindowLevel;
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.hasShadow = NO;
    _panel.ignoresMouseEvents = NO; // the transparent margin belongs to the preview too (the mouse doesn't leave it)
    _panel.hidesOnDeactivate = NO;
    _panel.acceptsMouseMovedEvents = YES;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient;

    _background = [[NSView alloc] initWithFrame:_panel.contentView.bounds];
    _background.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [_background addTrackingArea:[[NSTrackingArea alloc]
                                     initWithRect:NSZeroRect
                                          options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways |
                                                  NSTrackingInVisibleRect
                                            owner:self
                                         userInfo:nil]];
    _panel.contentView = _background;

    return self;
}

- (BOOL)visible { return _panel.isVisible; }

- (void)showApps:(NSArray<NSRunningApplication *> *)apps anchor:(NSRect)anchor screen:(NSScreen *)screen {
    _anchor = anchor;
    _screen = screen;
    [self cancelHide];
    if (!_clickMonitor)
        _clickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown
                                                               handler:^(NSEvent *e) {
                                                                 [self hide];
                                                               }];
    if ([apps isEqualToArray:_shownApps] && _panel.isVisible) return;
    [self loadApps:apps];
}

// Collect the windows of all instances (asynchronously) and show them, grouped by instance.
- (void)loadApps:(NSArray<NSRunningApplication *> *)apps {
    NSUInteger gen = ++_generation;
    [SCShareableContent
        getShareableContentExcludingDesktopWindows:YES
                               onScreenWindowsOnly:NO
                                 completionHandler:^(SCShareableContent *content, NSError *error) {
                                   NSMutableArray<NSArray<SCWindow *> *> *windows = [NSMutableArray array];
                                   for (NSRunningApplication *app in apps) {
                                       pid_t pid = app.processIdentifier;
                                       NSDictionary<NSNumber *, NSString *> *ax = preview_ax_windows(pid);
                                       NSMutableArray<SCWindow *> *own = [NSMutableArray array];
                                       NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
                                       for (SCWindow *w in content.windows)
                                           if (w.owningApplication.processID == pid) [ids addObject:@(w.windowID)];
                                       NSSet<NSNumber *> *other = preview_other_space_windows(ids);
                                       for (SCWindow *w in content.windows)
                                           if (w.owningApplication.processID == pid &&
                                               isRealWindow(w.windowID, w.windowLayer, w.frame.size, w.isOnScreen, w.title, ax, other))
                                               [own addObject:w];
                                       [windows addObject:own];
                                   }
                                   BOOL failed = error || !content; // e.g. no screen recording permission
                                   dispatch_async(dispatch_get_main_queue(), ^{
                                     if (gen != self->_generation) return;
                                     if (failed) { [self hide]; return; } // never offer “Quit” on a failed capture
                                     [self present:windows apps:apps generation:gen];
                                   });
                                 }];
}

// How many windows of each instance are shown: at most max in total, taken from the instances
// with the most windows, so that none disappears because of another one.
static NSArray<NSNumber *> *tileCounts(NSArray<NSArray *> *windows, NSUInteger max) {
    NSMutableArray<NSNumber *> *counts = [NSMutableArray array];
    NSUInteger total = 0;
    for (NSArray *own in windows) {
        [counts addObject:@(own.count)];
        total += own.count;
    }
    for (; total > max; total--) {
        NSUInteger most = 0;
        for (NSUInteger i = 1; i < counts.count; i++)
            if (counts[i].unsignedIntegerValue >= counts[most].unsignedIntegerValue) most = i;
        counts[most] = @(counts[most].unsignedIntegerValue - 1);
    }
    return counts;
}

// windows: per instance, in the order of apps.
- (void)present:(NSArray<NSArray<SCWindow *> *> *)windows apps:(NSArray<NSRunningApplication *> *)apps generation:(NSUInteger)gen {
    for (NSView *v in [_background.subviews copy]) [v removeFromSuperview];
    __weak DPController *weakSelf = self;

    // App is running without an open window → a small ✕ to quit instead of a preview.
    NSArray<NSNumber *> *counts = tileCounts(windows, kMaxTiles);
    NSUInteger n = [[counts valueForKeyPath:@"@sum.self"] unsignedIntegerValue];
    if (n == 0) {
        DPTile *tile = [[DPTile alloc] initWithFrame:NSMakeRect(kInset, kInset, kQuitW, kQuitH)
                                               title:apps.count > 1 ? @"Quit All" : @"Quit"
                                               image:redX(26, @"Quit App")];
        tile.imageView.imageScaling = NSImageScaleNone;
        tile.toolTip = [NSString stringWithFormat:@"Quit %@", apps.firstObject.localizedName];
        [tile.closeButton removeFromSuperview];
        tile.closeButton = nil;
        tile.onClick = ^{
          [weakSelf hide];
          for (NSRunningApplication *a in apps) [a terminate];
        };
        [_background addSubview:tile];
        [self placePanel:NSMakeSize(kQuitW + 2 * kInset, kQuitH + 2 * kInset) apps:apps];
        return;
    }

    // Shrink the tiles if they wouldn't fit on the screen otherwise.
    CGFloat avail = _screen.frame.size.width - 2 * kInset - 20;
    CGFloat need = n * kTileW + (n - 1) * kGap;
    CGFloat scale = MIN(1, avail / need);
    CGFloat tw = floor(kTileW * scale), th = floor((kTileH + kTitleH) * scale);
    NSSize size = NSMakeSize(n * tw + (n - 1) * kGap + 2 * kInset, th + 2 * kInset);
    CGFloat backing = _screen.backingScaleFactor;

    NSUInteger i = 0; // tile
    for (NSUInteger k = 0; k < apps.count; k++) for (NSUInteger j = 0; j < counts[k].unsignedIntegerValue; j++, i++) {
        SCWindow *w = windows[k][j];
        NSRunningApplication *app = apps[k]; // the instance that owns the window
        pid_t pid = app.processIdentifier;
        CGWindowID wid = w.windowID;
        NSImage *cached = [_thumbs objectForKey:@(wid)];
        DPTile *tile = [[DPTile alloc] initWithFrame:NSMakeRect(kInset + i * (tw + kGap), kInset, tw, th)
                                               title:w.title
                                               image:cached ?: app.icon];
        tile.onClick = ^{ // selection → bring window to front, hide dock
          [weakSelf hide];
          focusWindow(pid, wid);
          dock_dismiss();
        };
        BOOL last = windows[k].count == 1; // last window of its instance
        tile.onClose = ^{
          [weakSelf closeWindow:wid app:app last:last apps:apps];
        };
        // On another Space the window can't be closed from here (only its app quit).
        if (!last && preview_other_space_windows(@[ @(wid) ]).count) {
            [tile.closeButton removeFromSuperview];
            tile.closeButton = nil;
        }
        [_background addSubview:tile];

        // Capture a thumbnail at a suitable size.
        NSSize box = tile.imageView.frame.size;
        CGFloat ratio = MIN(box.width / w.frame.size.width, box.height / w.frame.size.height);
        NSSize thumb =
            NSMakeSize(MAX(1, floor(w.frame.size.width * ratio)), MAX(1, floor(w.frame.size.height * ratio)));
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:w];
        SCStreamConfiguration *cfg = [SCStreamConfiguration new];
        cfg.width = (size_t)(thumb.width * backing);
        cfg.height = (size_t)(thumb.height * backing);
        cfg.showsCursor = NO;
        cfg.ignoreShadowsSingleWindow = YES;
        [SCScreenshotManager captureImageWithFilter:filter
                                      configuration:cfg
                                  completionHandler:^(CGImageRef image, NSError *error) {
                                    if (!image) return;
                                    NSImage *img = [[NSImage alloc] initWithCGImage:image size:thumb];
                                    dispatch_async(dispatch_get_main_queue(), ^{
                                      DPController *s = weakSelf;
                                      if (!s) return;
                                      [s->_thumbs setObject:img forKey:@(wid)];
                                      if (gen == s->_generation) tile.imageView.image = img;
                                    });
                                  }];
    }
    [self placePanel:size apps:apps];
}

// Place the panel next to the icon (towards the screen center), keep it on screen and show it.
- (void)placePanel:(NSSize)size apps:(NSArray<NSRunningApplication *> *)apps {
    // No margin towards the dock: the tiles sit right at the dock, otherwise a transparent gap would remain.
    switch (dock_popup_side()) {
    case 1: // dock on the left → drop left margin
        for (NSView *v in _background.subviews) [v setFrameOrigin:NSMakePoint(v.frame.origin.x - kInset, v.frame.origin.y)];
        size.width -= kInset;
        break;
    case 2: size.width -= kInset; break; // dock on the right → drop right margin
    default: // dock at the bottom → drop bottom margin
        for (NSView *v in _background.subviews) [v setFrameOrigin:NSMakePoint(v.frame.origin.x, v.frame.origin.y - kInset)];
        size.height -= kInset;
    }
    [_panel setFrame:dock_popup_frame(_anchor, size, _screen, 0) display:YES];
    [_panel orderFrontRegardless];
    // The content loads asynchronously: if the mouse left the icon in the meantime, no exit
    // event comes any more – close again unless the mouse is on the icon or the popup.
    [self scheduleHide];
    _shownApps = apps;
}

// Last window of an instance → quit that instance (only that one), otherwise close the window.
// The preview is rebuilt as long as there is something left to show.
- (void)closeWindow:(CGWindowID)wid app:(NSRunningApplication *)app last:(BOOL)last apps:(NSArray<NSRunningApplication *> *)apps {
    [_thumbs removeObjectForKey:@(wid)];
    NSMutableArray<NSRunningApplication *> *rest = [apps mutableCopy];
    if (last) {
        [app terminate];
        [rest removeObject:app];
        if (!rest.count) {
            [self hide];
            return;
        }
    } else {
        closeWindow(app.processIdentifier, wid);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (self->_panel.isVisible && [self->_shownApps isEqualToArray:apps]) [self loadApps:rest];
    });
}

// ---------- Hiding ----------

- (void)mouseEntered:(NSEvent *)e { [self cancelHide]; }
- (void)mouseExited:(NSEvent *)e { [self scheduleHide]; }

- (void)scheduleHide {
    if (!_panel.isVisible || _hideTimer) return;
    // Short delay so the mouse can move from the icon to the preview.
    _hideTimer = [NSTimer scheduledTimerWithTimeInterval:0.3 repeats:NO block:^(NSTimer *t) {
      self->_hideTimer = nil;
      NSPoint p = NSEvent.mouseLocation;
      if (NSPointInRect(p, self->_panel.frame) || NSPointInRect(p, NSInsetRect(self->_anchor, -6, -6))) return;
      [self hide];
    }];
}

- (void)cancelHide {
    [_hideTimer invalidate];
    _hideTimer = nil;
}

- (void)hide {
    [self cancelHide];
    _generation++;
    BOOL wasVisible = _panel.isVisible;
    _shownApps = nil;
    if (_clickMonitor) [NSEvent removeMonitor:_clickMonitor];
    _clickMonitor = nil;
    [_panel orderOut:nil];
    if (wasVisible) [NSNotificationCenter.defaultCenter postNotificationName:DKPopupDidHideNotification object:nil];
}
@end

// ---------- Windows via Accessibility ----------

NSDictionary<NSNumber *, NSString *> *preview_ax_windows(pid_t pid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.5);
    NSMutableDictionary *ids = nil;
    CFArrayRef windows = NULL;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, (CFTypeRef *)&windows) == kAXErrorSuccess && windows) {
        ids = [NSMutableDictionary dictionary];
        for (CFIndex i = 0; i < CFArrayGetCount(windows); i++) {
            AXUIElementRef w = CFArrayGetValueAtIndex(windows, i);
            CGWindowID id = 0;
            if (_AXUIElementGetWindow(w, &id) != kAXErrorSuccess || !id) continue;
            CFTypeRef subrole = NULL;
            AXUIElementCopyAttributeValue(w, kAXSubroleAttribute, &subrole);
            NSString *s = CFBridgingRelease(subrole);
            ids[@(id)] = [s isKindOfClass:NSString.class] ? s : @"";
        }
        CFRelease(windows);
    }
    CFRelease(app);
    return ids;
}

NSSet<NSNumber *> *preview_other_space_windows(NSArray<NSNumber *> *ids) {
    NSMutableSet<NSNumber *> *found = [NSMutableSet set], *current = [NSMutableSet set];
    if (!ids.count) return found;
    int cid = CGSMainConnectionID();
    NSArray *displays = CFBridgingRelease(CGSCopyManagedDisplaySpaces(cid));
    for (NSDictionary *d in displays) {
        NSNumber *space = d[@"Current Space"][@"id64"];
        if (space) [current addObject:space];
    }
    if (!current.count) return found;
    for (NSNumber *wid in ids) {
        NSArray *spaces = CFBridgingRelease(CGSCopySpacesForWindows(cid, 7, (__bridge CFArrayRef) @[ wid ])); // 7 = all Spaces
        if (spaces.count && ![current intersectsSet:[NSSet setWithArray:spaces]]) [found addObject:wid];
    }
    return found;
}

// Does the window belong into the preview? ax: windows reported via Accessibility (nil: query failed).
static BOOL isRealWindow(CGWindowID wid, NSInteger layer, CGSize size, BOOL onScreen, NSString *title,
                         NSDictionary<NSNumber *, NSString *> *ax, NSSet<NSNumber *> *otherSpace) {
    if (size.width < 80 || size.height < 60) return NO;
    // Confirmed by the app: also untitled, minimized or above the normal level (games, “always on top”).
    NSString *subrole = ax[@(wid)];
    if (subrole) return layer == 0 || ![subrole isEqualToString:(__bridge NSString *)kAXSystemDialogSubrole];
    if (layer != 0) return NO;
    if ([otherSpace containsObject:@(wid)]) return title.length > 0; // Accessibility only knows the current Space
    // Not reported although others are: an invisible helper window (e.g. in Electron apps like Beeper).
    if (ax.count) return NO;
    return onScreen || (!ax && title.length > 0);
}

// Finds the AX window for the CGWindowID. The result must be released with CFRelease.
static AXUIElementRef copyAXWindow(AXUIElementRef app, CGWindowID wid) {
    AXUIElementRef found = NULL;
    CFArrayRef windows = NULL;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, (CFTypeRef *)&windows) == kAXErrorSuccess && windows) {
        for (CFIndex i = 0; i < CFArrayGetCount(windows) && !found; i++) {
            AXUIElementRef w = CFArrayGetValueAtIndex(windows, i);
            CGWindowID id = 0;
            if (_AXUIElementGetWindow(w, &id) == kAXErrorSuccess && id == wid) found = CFRetain(w);
        }
        CFRelease(windows);
    }
    return found;
}

// Brings a window on another Space (also full screen) to the front; macOS switches to that Space.
static BOOL frontOnOtherSpace(pid_t pid, CGWindowID wid) {
    if (!preview_other_space_windows(@[ @(wid) ]).count) return NO;
    // Private, looked up at run time: without it the app is just activated.
    static CGError (*setFront)(ProcessSerialNumber *, uint32_t, uint32_t);
    static OSStatus (*psnForPID)(pid_t, ProcessSerialNumber *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      void *sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
      if (sky) setFront = dlsym(sky, "_SLPSSetFrontProcessWithOptions");
      psnForPID = dlsym(RTLD_DEFAULT, "GetProcessForPID");
    });
    ProcessSerialNumber psn;
    return setFront && psnForPID && psnForPID(pid, &psn) == noErr && setFront(&psn, wid, 0x200) == kCGErrorSuccess; // 0x200 = by the user
}

static void focusWindow(pid_t pid, CGWindowID wid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 1.0);
    AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
    AXUIElementRef w = copyAXWindow(app, wid);
    if (w) {
        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute, kCFBooleanFalse);
        AXUIElementPerformAction(w, kAXRaiseAction);
        AXUIElementSetAttributeValue(w, kAXMainAttribute, kCFBooleanTrue);
        CFRelease(w);
    } else if (frontOnOtherSpace(pid, wid)) { // Accessibility doesn't know it there
        CFRelease(app);
        return;
    }
    CFRelease(app);
    [[NSRunningApplication runningApplicationWithProcessIdentifier:pid] activateWithOptions:0];
}

void preview_activate(NSRunningApplication *ra) {
    AXUIElementRef app = AXUIElementCreateApplication(ra.processIdentifier);
    AXUIElementSetMessagingTimeout(app, 1.0);
    AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
    // Everything minimized → bring back one window, like a click in the system Dock.
    CFArrayRef windows = NULL;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, (CFTypeRef *)&windows) == kAXErrorSuccess && windows) {
        BOOL allMinimized = CFArrayGetCount(windows) > 0;
        for (CFIndex i = 0; i < CFArrayGetCount(windows) && allMinimized; i++) {
            CFTypeRef min = NULL;
            AXUIElementCopyAttributeValue(CFArrayGetValueAtIndex(windows, i), kAXMinimizedAttribute, &min);
            allMinimized = min && CFEqual(min, kCFBooleanTrue);
            if (min) CFRelease(min);
        }
        if (allMinimized) AXUIElementSetAttributeValue(CFArrayGetValueAtIndex(windows, 0), kAXMinimizedAttribute, kCFBooleanFalse);
        CFRelease(windows);
    }
    CFRelease(app);
    [ra activateWithOptions:NSApplicationActivateAllWindows];
}

// Presses the window's close button – like clicking the red traffic light,
// i.e. the app itself asks about unsaved changes if needed.
static void closeWindow(pid_t pid, CGWindowID wid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 1.0);
    AXUIElementRef w = copyAXWindow(app, wid);
    if (w) {
        CFTypeRef button = NULL;
        if (AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute, &button) == kAXErrorSuccess && button) {
            AXUIElementPerformAction(button, kAXPressAction);
            CFRelease(button);
        }
        CFRelease(w);
    }
    CFRelease(app);
}

// ---------- C interface for dockbar.m ----------

static DPController *preview;

void preview_init(void) { preview = [DPController new]; }
void preview_show(NSArray<NSRunningApplication *> *apps, NSRect anchor, NSScreen *screen) {
    [preview showApps:apps anchor:anchor screen:screen];
}
void preview_hide(void) { [preview hide]; }
void preview_schedule_hide(void) { [preview scheduleHide]; }
BOOL preview_visible(void) { return preview.visible; }
