// Fenstervorschau über Dock-Symbolen (Prinzip wie DockDoor).
//
// ScreenCaptureKit liefert die Fenster der App und kleine Vorschaubilder,
// ein nicht aktivierendes Panel zeigt sie über dem Symbol. Klick → Fenster nach vorn,
// ✕ → Fenster schließen (beim letzten Fenster die App beenden).
#import <ApplicationServices/ApplicationServices.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import "dockinternal.h"

// Private, aber seit Jahren stabile API: liefert die CGWindowID zu einem AX-Fenster.
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *windowID);

NSString *const DKPopupDidHideNotification = @"DKPopupDidHide";

static const CGFloat kTileW = 220, kTileH = 140, kTitleH = 20, kGap = 8, kInset = 10;
static const CGFloat kQuitW = 80, kQuitH = 64; // Kachel „App beenden“ für Apps ohne Fenster
static const NSUInteger kMaxTiles = 10;

static void focusWindow(pid_t pid, CGWindowID wid);
static void closeWindow(pid_t pid, CGWindowID wid);
static NSSet<NSNumber *> *axWindowIDs(pid_t pid);

static NSImage *redX(CGFloat pointSize, NSString *description) {
    NSImageSymbolConfiguration *cfg = [[NSImageSymbolConfiguration configurationWithPointSize:pointSize
                                                                                       weight:NSFontWeightBold]
        configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[
            NSColor.whiteColor, NSColor.systemRedColor
        ]]];
    return [[NSImage imageWithSystemSymbolName:@"xmark.circle.fill" accessibilityDescription:description]
        imageWithSymbolConfiguration:cfg];
}

// ---------- Vorschau-Kachel ----------

// Knopf, der auch im nicht aktiven Panel sofort auf den ersten Klick reagiert.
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
    // Kein Panel-Hintergrund: Schatten heben Bild und Titel vom Desktop ab.
    NSShadow *shadow = [NSShadow new];
    shadow.shadowColor = [NSColor colorWithWhite:0 alpha:0.6];
    shadow.shadowBlurRadius = 6;
    shadow.shadowOffset = NSMakeSize(0, -2);
    _imageView.shadow = shadow;
    [self addSubview:_imageView];

    NSTextField *label = [NSTextField labelWithString:title.length ? title : @"Ohne Titel"];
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

    // Schließen-Knopf oben links (wie die rote Ampel), erscheint beim Überfahren.
    _closeButton = [[DPCloseButton alloc] initWithFrame:NSMakeRect(2, frame.size.height - 22, 20, 20)];
    _closeButton.image = redX(15, @"Fenster schließen");
    _closeButton.bordered = NO;
    _closeButton.imagePosition = NSImageOnly;
    _closeButton.toolTip = @"Fenster schließen";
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

// ---------- Steuerung ----------

@interface DPController : NSObject
@property(readonly) BOOL visible;
@end

@implementation DPController {
    DPPanel *_panel;
    NSView *_background; // durchsichtiger Container für die Kacheln
    NSTimer *_hideTimer;
    pid_t _shownPid;
    NSRect _anchor;
    NSScreen *_screen;
    NSUInteger _generation; // verwirft veraltete asynchrone Ergebnisse
    NSCache<NSNumber *, NSImage *> *_thumbs;
    id _clickMonitor; // Klick in einer anderen App → schließen; nur solange die Vorschau offen ist
}

- (instancetype)init {
    self = [super init];
    _thumbs = [NSCache new];
    _thumbs.countLimit = 60;
    if (!CGPreflightScreenCaptureAccess()) CGRequestScreenCaptureAccess();

    _panel = [[DPPanel alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:YES];
    _panel.level = NSPopUpMenuWindowLevel;
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.hasShadow = NO;
    _panel.ignoresMouseEvents = NO; // auch der durchsichtige Rand gehört zur Vorschau (Maus verlässt sie nicht)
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

- (void)showApp:(NSRunningApplication *)app anchor:(NSRect)anchor screen:(NSScreen *)screen {
    _anchor = anchor;
    _screen = screen;
    [self cancelHide];
    if (!_clickMonitor)
        _clickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown
                                                               handler:^(NSEvent *e) {
                                                                 [self hide];
                                                               }];
    if (app.processIdentifier == _shownPid && _panel.isVisible) return;
    [self loadApp:app];
}

// Fenster der App sammeln (asynchron) und anzeigen.
- (void)loadApp:(NSRunningApplication *)app {
    NSUInteger gen = ++_generation;
    pid_t pid = app.processIdentifier;
    [SCShareableContent
        getShareableContentExcludingDesktopWindows:YES
                               onScreenWindowsOnly:NO
                                 completionHandler:^(SCShareableContent *content, NSError *error) {
                                   // Nur echte Fenster, die die App auch über die Bedienungshilfen meldet –
                                   // filtert unsichtbare Hilfsfenster (z. B. bei Electron-Apps wie Beeper).
                                   NSSet<NSNumber *> *real = axWindowIDs(pid);
                                   NSMutableArray<SCWindow *> *windows = [NSMutableArray array];
                                   for (SCWindow *w in content.windows) {
                                       if (w.owningApplication.processID != pid || w.windowLayer != 0) continue;
                                       if (real && ![real containsObject:@(w.windowID)]) continue;
                                       if (w.frame.size.width < 80 || w.frame.size.height < 60) continue;
                                       if (!w.isOnScreen && w.title.length == 0) continue;
                                       [windows addObject:w];
                                       if (windows.count == kMaxTiles) break;
                                   }
                                   dispatch_async(dispatch_get_main_queue(), ^{
                                     if (gen != self->_generation) return;
                                     [self present:windows app:app generation:gen];
                                   });
                                 }];
}

- (void)present:(NSArray<SCWindow *> *)windows app:(NSRunningApplication *)app generation:(NSUInteger)gen {
    for (NSView *v in [_background.subviews copy]) [v removeFromSuperview];
    __weak DPController *weakSelf = self;

    // App läuft ohne offenes Fenster → statt Vorschau ein kleines ✕ zum Beenden.
    if (windows.count == 0) {
        DPTile *tile = [[DPTile alloc] initWithFrame:NSMakeRect(kInset, kInset, kQuitW, kQuitH)
                                               title:@"Beenden"
                                               image:redX(26, @"App beenden")];
        tile.imageView.imageScaling = NSImageScaleNone;
        tile.toolTip = [NSString stringWithFormat:@"%@ beenden", app.localizedName];
        [tile.closeButton removeFromSuperview];
        tile.closeButton = nil;
        tile.onClick = ^{
          [weakSelf hide];
          [app terminate];
        };
        [_background addSubview:tile];
        [self placePanel:NSMakeSize(kQuitW + 2 * kInset, kQuitH + 2 * kInset) app:app];
        return;
    }

    // Kacheln verkleinern, falls sie sonst nicht auf den Bildschirm passen.
    NSUInteger n = windows.count;
    CGFloat avail = _screen.frame.size.width - 2 * kInset - 20;
    CGFloat need = n * kTileW + (n - 1) * kGap;
    CGFloat scale = MIN(1, avail / need);
    CGFloat tw = floor(kTileW * scale), th = floor((kTileH + kTitleH) * scale);
    NSSize size = NSMakeSize(n * tw + (n - 1) * kGap + 2 * kInset, th + 2 * kInset);
    CGFloat backing = _screen.backingScaleFactor;
    pid_t pid = app.processIdentifier;

    for (NSUInteger i = 0; i < n; i++) {
        SCWindow *w = windows[i];
        CGWindowID wid = w.windowID;
        NSImage *cached = [_thumbs objectForKey:@(wid)];
        DPTile *tile = [[DPTile alloc] initWithFrame:NSMakeRect(kInset + i * (tw + kGap), kInset, tw, th)
                                               title:w.title
                                               image:cached ?: app.icon];
        tile.onClick = ^{ // Auswahl → Fenster nach vorn, Dock ausblenden
          [weakSelf hide];
          focusWindow(pid, wid);
          dock_dismiss();
        };
        BOOL last = n == 1;
        tile.onClose = ^{
          [weakSelf closeWindow:wid app:app last:last];
        };
        [_background addSubview:tile];

        // Vorschaubild in passender Größe aufnehmen.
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
    [self placePanel:size app:app];
}

// Panel neben dem Symbol (zur Bildschirmmitte hin) platzieren, auf dem Bildschirm halten und anzeigen.
- (void)placePanel:(NSSize)size app:(NSRunningApplication *)app {
    // Kein Rand zum Dock hin: Die Kacheln sitzen direkt am Dock, sonst bliebe eine durchsichtige Lücke.
    switch (dock_popup_side()) {
    case 1: // Dock links → Rand links weg
        for (NSView *v in _background.subviews) [v setFrameOrigin:NSMakePoint(v.frame.origin.x - kInset, v.frame.origin.y)];
        size.width -= kInset;
        break;
    case 2: size.width -= kInset; break; // Dock rechts → Rand rechts weg
    default: // Dock unten → Rand unten weg
        for (NSView *v in _background.subviews) [v setFrameOrigin:NSMakePoint(v.frame.origin.x, v.frame.origin.y - kInset)];
        size.height -= kInset;
    }
    [_panel setFrame:dock_popup_frame(_anchor, size, _screen, 0) display:YES];
    [_panel orderFrontRegardless];
    _shownPid = app.processIdentifier;
}

// Letztes Fenster → App beenden, sonst Fenster schließen und Vorschau neu aufbauen.
- (void)closeWindow:(CGWindowID)wid app:(NSRunningApplication *)app last:(BOOL)last {
    [_thumbs removeObjectForKey:@(wid)];
    if (last) {
        [self hide];
        [app terminate];
        return;
    }
    closeWindow(app.processIdentifier, wid);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (self->_panel.isVisible && self->_shownPid == app.processIdentifier) [self loadApp:app];
    });
}

// ---------- Ausblenden ----------

- (void)mouseEntered:(NSEvent *)e { [self cancelHide]; }
- (void)mouseExited:(NSEvent *)e { [self scheduleHide]; }

- (void)scheduleHide {
    if (!_panel.isVisible || _hideTimer) return;
    // Kurze Verzögerung, damit man vom Symbol zur Vorschau wechseln kann.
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
    _shownPid = 0;
    if (_clickMonitor) [NSEvent removeMonitor:_clickMonitor];
    _clickMonitor = nil;
    [_panel orderOut:nil];
    if (wasVisible) [NSNotificationCenter.defaultCenter postNotificationName:DKPopupDidHideNotification object:nil];
}
@end

// ---------- Fenster über die Bedienungshilfen ----------

// IDs aller Fenster, die die App über die Bedienungshilfen meldet (inkl. minimierter).
// nil, wenn die Abfrage scheitert – dann wird nicht gefiltert.
static NSSet<NSNumber *> *axWindowIDs(pid_t pid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.5);
    NSMutableSet *ids = nil;
    CFArrayRef windows = NULL;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, (CFTypeRef *)&windows) == kAXErrorSuccess && windows) {
        ids = [NSMutableSet set];
        for (CFIndex i = 0; i < CFArrayGetCount(windows); i++) {
            CGWindowID id = 0;
            if (_AXUIElementGetWindow(CFArrayGetValueAtIndex(windows, i), &id) == kAXErrorSuccess) [ids addObject:@(id)];
        }
        CFRelease(windows);
    }
    CFRelease(app);
    return ids;
}

// Sucht das AX-Fenster zur CGWindowID. Rückgabe muss mit CFRelease freigegeben werden.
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
    }
    CFRelease(app);
    [[NSRunningApplication runningApplicationWithProcessIdentifier:pid] activateWithOptions:0];
}

// Drückt den Schließen-Knopf des Fensters – wie ein Klick auf die rote Ampel,
// d. h. die App fragt ggf. selbst nach ungesicherten Änderungen.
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

// ---------- C-Schnittstelle für dockbar.m ----------

static DPController *preview;

void preview_init(void) { preview = [DPController new]; }
void preview_show(NSRunningApplication *app, NSRect anchor, NSScreen *screen) {
    [preview showApp:app anchor:anchor screen:screen];
}
void preview_hide(void) { [preview hide]; }
void preview_schedule_hide(void) { [preview scheduleHide]; }
BOOL preview_visible(void) { return preview.visible; }
