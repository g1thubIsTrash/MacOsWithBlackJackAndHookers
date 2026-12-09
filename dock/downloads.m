// List of the newest downloads above the Downloads icon in the dock.
//
// - the 5 most recently added items from ~/Downloads
// - active downloads with a progress bar: browsers publish their progress
//   via NSProgress (as in Finder); otherwise they're recognized by .crdownload/.part/.download
// - “Open in …” button opens the folder in the chosen file manager
#import "dockinternal.h"
#include <fcntl.h>
#include <unistd.h>

static const CGFloat kW = 320, kRowH = 44, kHeaderH = 36, kPad = 8;
static const NSUInteger kMaxRows = 5;

// Folder icon in a retro pixel look, as a template image (adapts to light/dark).
static NSImage *pixelFolderIcon(void) {
    static const char *rows[] = {
        ".####.......",
        "#....#......",
        "#.....######",
        "#..........#",
        "############",
        "#..........#",
        "#..........#",
        "#..........#",
        "#..........#",
        "############",
    };
    const int n = sizeof rows / sizeof rows[0], cols = 12;
    const CGFloat px = 1.5; // one “pixel” = 1.5 pt → 3 real pixels on Retina, crisp edges
    NSImage *img = [NSImage imageWithSize:NSMakeSize(cols * px, n * px)
                                  flipped:YES
                           drawingHandler:^BOOL(NSRect r) {
                             [NSColor.blackColor setFill];
                             for (int y = 0; y < n; y++)
                                 for (int x = 0; x < cols; x++)
                                     if (rows[y][x] == '#') NSRectFill(NSMakeRect(x * px, y * px, px, px));
                             return YES;
                           }];
    img.template = YES;
    return img;
}

static BOOL isPartialDownload(NSURL *url) {
    return [@[ @"crdownload", @"part", @"download", @"opdownload" ] containsObject:url.pathExtension.lowercaseString];
}

// Button that responds to the first click immediately, even in the inactive panel.
@interface DLButton : NSButton
@end
@implementation DLButton
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
@end

// ---------- Row ----------

@interface DLRow : NSView
@property(strong) NSURL *url;
@property(strong) NSTextField *subtitle;
@property(strong) NSProgressIndicator *bar;
@property(copy) void (^onClick)(void);
@end

@implementation DLRow
- (instancetype)initWithFrame:(NSRect)frame url:(NSURL *)url {
    self = [super initWithFrame:frame];
    _url = url;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 6;

    NSImageView *icon = [NSImageView imageViewWithImage:[NSWorkspace.sharedWorkspace iconForFile:url.path]];
    icon.frame = NSMakeRect(6, 7, 30, 30);
    [self addSubview:icon];

    NSString *name = url.lastPathComponent;
    if (isPartialDownload(url)) name = name.stringByDeletingPathExtension;
    NSTextField *title = [NSTextField labelWithString:name];
    title.frame = NSMakeRect(44, 22, frame.size.width - 52, 16);
    title.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    title.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self addSubview:title];

    _subtitle = [NSTextField labelWithString:@""];
    _subtitle.frame = NSMakeRect(44, 5, frame.size.width - 52, 14);
    _subtitle.font = [NSFont systemFontOfSize:10];
    _subtitle.textColor = NSColor.secondaryLabelColor;
    _subtitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addSubview:_subtitle];

    _bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(44, 7, frame.size.width - 52, 10)];
    _bar.style = NSProgressIndicatorStyleBar;
    _bar.controlSize = NSControlSizeSmall;
    _bar.minValue = 0;
    _bar.maxValue = 1;
    _bar.hidden = YES;
    [self addSubview:_bar];

    [self addTrackingArea:[[NSTrackingArea alloc]
                              initWithRect:NSZeroRect
                                   options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways |
                                           NSTrackingInVisibleRect
                                     owner:self
                                  userInfo:nil]];
    return self;
}

// progress: nil = finished, otherwise in progress (fraction < 0 = indeterminate)
- (void)updateWithProgress:(NSProgress *)progress partial:(BOOL)partial subtitle:(NSString *)subtitle {
    BOOL running = progress != nil || partial;
    _bar.hidden = !running;
    _subtitle.hidden = running;
    _subtitle.stringValue = subtitle;
    if (!running) return;
    BOOL determinate = progress && !progress.isIndeterminate && progress.totalUnitCount > 0;
    _bar.indeterminate = !determinate;
    if (determinate) {
        _bar.doubleValue = progress.fractionCompleted;
        [_bar stopAnimation:nil];
    } else {
        [_bar startAnimation:nil];
    }
    self.toolTip = determinate ? [NSString stringWithFormat:@"%.0f%%", progress.fractionCompleted * 100] : @"Loading…";
}

- (void)mouseEntered:(NSEvent *)e {
    self.layer.backgroundColor = [NSColor.labelColor colorWithAlphaComponent:0.1].CGColor;
}
- (void)mouseExited:(NSEvent *)e { self.layer.backgroundColor = nil; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseDown:(NSEvent *)e {}
- (void)mouseUp:(NSEvent *)e {
    if (self.onClick) self.onClick();
}
@end

// ---------- Panel ----------

@interface DLPanel : NSPanel
@end
@implementation DLPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface DLController : NSObject
@property(readonly) BOOL visible;
@property(readonly) NSURL *dir;
@end

@implementation DLController {
    DLPanel *_panel;
    NSVisualEffectView *_bg;
    NSTimer *_hideTimer, *_refreshTimer;
    NSRect _anchor;
    NSScreen *_screen;
    NSArray<DLRow *> *_rows;
    NSString *_signature; // current list – rebuild rows only when it changes
    NSMutableDictionary<NSString *, NSProgress *> *_progress;
    id _clickMonitor; // click in another app → close; only while the list is open
    id _subscription;
    dispatch_source_t _watch; // changes in the Downloads folder, only while the list is open
    NSByteCountFormatter *_bytes;
    NSRelativeDateTimeFormatter *_dates;
}

- (instancetype)init {
    self = [super init];
    _dir = [NSFileManager.defaultManager URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask].firstObject;
    _progress = [NSMutableDictionary dictionary];
    _bytes = [NSByteCountFormatter new];
    _dates = [NSRelativeDateTimeFormatter new];
    _dates.unitsStyle = NSRelativeDateTimeFormatterUnitsStyleShort;

    _panel = [[DLPanel alloc] initWithContentRect:NSMakeRect(0, 0, kW, 100)
                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:YES];
    _panel.level = NSPopUpMenuWindowLevel;
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.hasShadow = YES;
    _panel.hidesOnDeactivate = NO;
    _panel.acceptsMouseMovedEvents = YES;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient;

    _bg = [NSVisualEffectView new];
    _bg.material = NSVisualEffectMaterialPopover;
    _bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    _bg.state = NSVisualEffectStateActive;
    _bg.wantsLayer = YES;
    _bg.layer.cornerRadius = 12;
    _bg.layer.masksToBounds = YES;
    [_bg addTrackingArea:[[NSTrackingArea alloc]
                             initWithRect:NSZeroRect
                                  options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways |
                                          NSTrackingInVisibleRect
                                    owner:self
                                 userInfo:nil]];
    _panel.contentView = _bg;

    // Track the progress of active downloads (Safari, Chrome and others publish it).
    __weak DLController *weakSelf = self;
    _subscription = [NSProgress
        addSubscriberForFileURL:_dir
          withPublishingHandler:^NSProgressUnpublishingHandler(NSProgress *progress) {
            NSString *path = progress.fileURL.path;
            if (!path) return nil;
            dispatch_async(dispatch_get_main_queue(), ^{
              DLController *s = weakSelf;
              if (s) s->_progress[path] = progress;
            });
            return ^{
              dispatch_async(dispatch_get_main_queue(), ^{
                DLController *s = weakSelf;
                if (s) [s->_progress removeObjectForKey:path];
              });
            };
          }];

    return self;
}

- (BOOL)visible { return _panel.isVisible; }

- (void)showAnchor:(NSRect)anchor screen:(NSScreen *)screen {
    _anchor = anchor;
    _screen = screen;
    [self cancelHide];
    if (!_clickMonitor)
        _clickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown
                                                               handler:^(NSEvent *e) {
                                                                 [self hide];
                                                               }];
    if (_panel.isVisible) return;
    _signature = nil;
    [self startWatching];
    [self refresh];
}

// Folder changes (new/removed/renamed entries) via the kernel instead of polling.
// The 1 s timer only runs while a download is in progress (progress bar, size).
- (void)startWatching {
    if (_watch) return;
    int fd = open(_dir.fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) return;
    _watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd,
                                    DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_EXTEND,
                                    dispatch_get_main_queue());
    __weak DLController *weakSelf = self;
    dispatch_source_set_event_handler(_watch, ^{
      DLController *s = weakSelf;
      if (s && s->_panel.isVisible) [s refresh];
    });
    dispatch_source_set_cancel_handler(_watch, ^{
      close(fd);
    });
    dispatch_resume(_watch);
}

- (void)stopWatching {
    if (_watch) dispatch_source_cancel(_watch);
    _watch = nil;
    [_refreshTimer invalidate];
    _refreshTimer = nil;
}

// The newest items, sorted by “date added”.
- (NSArray<NSURL *> *)newestEntries:(NSError **)error {
    NSArray *keys = @[ NSURLAddedToDirectoryDateKey, NSURLCreationDateKey, NSURLFileSizeKey, NSURLIsDirectoryKey ];
    NSArray<NSURL *> *urls = [NSFileManager.defaultManager contentsOfDirectoryAtURL:_dir
                                                         includingPropertiesForKeys:keys
                                                                            options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                              error:error];
    NSDate * (^added)(NSURL *) = ^NSDate *(NSURL *u) {
      NSDate *d = nil;
      [u getResourceValue:&d forKey:NSURLAddedToDirectoryDateKey error:nil];
      if (!d) [u getResourceValue:&d forKey:NSURLCreationDateKey error:nil];
      return d ?: NSDate.distantPast;
    };
    urls = [urls sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
      return [added(b) compare:added(a)];
    }];
    return [urls subarrayWithRange:NSMakeRange(0, MIN(kMaxRows, urls.count))];
}

- (NSProgress *)progressFor:(NSURL *)url {
    NSProgress *p = _progress[url.path];
    if (!p && isPartialDownload(url)) p = _progress[url.path.stringByDeletingPathExtension];
    return p;
}

- (NSString *)subtitleFor:(NSURL *)url {
    NSNumber *dir = nil, *size = nil;
    NSDate *date = nil;
    [url getResourceValue:&dir forKey:NSURLIsDirectoryKey error:nil];
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    [url getResourceValue:&date forKey:NSURLAddedToDirectoryDateKey error:nil];
    NSString *what = dir.boolValue && ![url.pathExtension isEqualToString:@"app"] ? @"Folder"
                                                                                  : [_bytes stringFromByteCount:size.longLongValue];
    return date ? [NSString stringWithFormat:@"%@ · %@", what, [_dates localizedStringForDate:date relativeToDate:NSDate.date]]
                : what;
}

- (void)refresh {
    NSError *error = nil;
    NSArray<NSURL *> *entries = [self newestEntries:&error];
    NSString *signature = [[entries valueForKey:@"path"] componentsJoinedByString:@"\n"];

    if (![signature isEqualToString:_signature]) {
        _signature = signature;
        [self buildRows:entries error:error];
    }
    BOOL running = NO;
    for (DLRow *row in _rows) {
        NSProgress *progress = [self progressFor:row.url];
        BOOL partial = isPartialDownload(row.url);
        running |= progress != nil || partial;
        [row updateWithProgress:progress partial:partial subtitle:[self subtitleFor:row.url]];
    }
    // Poll only while something is downloading (progress, growing size); also as a fallback
    // when the folder could not be watched.
    BOOL poll = _panel.isVisible && (running || !_watch);
    if (poll && !_refreshTimer) {
        _refreshTimer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
          [self refresh];
        }];
        _refreshTimer.tolerance = 0.2;
        [NSRunLoop.mainRunLoop addTimer:_refreshTimer forMode:NSRunLoopCommonModes];
    } else if (!poll && _refreshTimer) {
        [_refreshTimer invalidate];
        _refreshTimer = nil;
    }
}

- (void)buildRows:(NSArray<NSURL *> *)entries error:(NSError *)error {
    for (NSView *v in [_bg.subviews copy]) [v removeFromSuperview];
    NSUInteger n = MAX(entries.count, 1);
    CGFloat height = kHeaderH + n * kRowH + kPad;

    // Header: title + “Open in …”
    NSTextField *title = [NSTextField labelWithString:@"Downloads"];
    title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    title.frame = NSMakeRect(14, height - 26, 120, 18);
    [_bg addSubview:title];

    DLButton *open = [DLButton buttonWithImage:pixelFolderIcon() target:self action:@selector(openInDorian:)];
    open.bordered = NO;
    open.imagePosition = NSImageOnly;
    open.contentTintColor = NSColor.secondaryLabelColor;
    open.toolTip = [NSString stringWithFormat:@"Open in %@", [NSFileManager.defaultManager displayNameAtPath:dock_file_manager_path()].stringByDeletingPathExtension];
    open.frame = NSMakeRect(kW - 34, height - 31, 24, 24);
    [_bg addSubview:open];

    NSMutableArray *rows = [NSMutableArray array];
    __weak DLController *weakSelf = self;
    for (NSUInteger i = 0; i < entries.count; i++) {
        NSURL *url = entries[i];
        DLRow *row = [[DLRow alloc] initWithFrame:NSMakeRect(kPad, height - kHeaderH - (i + 1) * kRowH, kW - 2 * kPad, kRowH)
                                              url:url];
        row.onClick = ^{ // selection → open file, hide dock
          [weakSelf hide];
          [NSWorkspace.sharedWorkspace openURL:url];
          dock_dismiss();
        };
        [_bg addSubview:row];
        [rows addObject:row];
    }
    _rows = rows;

    if (entries.count == 0) {
        NSTextField *empty = [NSTextField
            labelWithString:error ? @"No access to the Downloads folder" : @"No Downloads"];
        empty.textColor = NSColor.secondaryLabelColor;
        empty.font = [NSFont systemFontOfSize:12];
        empty.frame = NSMakeRect(14, height - kHeaderH - kRowH + 14, kW - 28, 16);
        [_bg addSubview:empty];
    }

    // Place next to the icon (towards the screen center) and keep it on screen.
    [_panel setFrame:dock_popup_frame(_anchor, NSMakeSize(kW, height), _screen, 0) display:YES];
    [_panel orderFrontRegardless];
    // The content loads asynchronously: if the mouse left the icon in the meantime, no exit
    // event comes any more – close again unless the mouse is on the icon or the popup.
    [self scheduleHide];
}

- (void)openInDorian:(id)sender {
    dock_open_in_file_manager(_dir);
    [self hide];
    dock_dismiss();
}

// ---------- Hiding ----------

- (void)mouseEntered:(NSEvent *)e { [self cancelHide]; }
- (void)mouseExited:(NSEvent *)e { [self scheduleHide]; }

- (void)scheduleHide {
    if (!_panel.isVisible || _hideTimer) return;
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
    [self stopWatching];
    if (_clickMonitor) [NSEvent removeMonitor:_clickMonitor];
    _clickMonitor = nil;
    BOOL wasVisible = _panel.isVisible;
    [_panel orderOut:nil];
    if (wasVisible) [NSNotificationCenter.defaultCenter postNotificationName:DKPopupDidHideNotification object:nil];
}
@end

// ---------- C interface for dockbar.m ----------

static DLController *downloads;

void downloads_init(void) { downloads = [DLController new]; }
void downloads_show(NSRect anchor, NSScreen *screen) { [downloads showAnchor:anchor screen:screen]; }
void downloads_hide(void) { [downloads hide]; }
void downloads_schedule_hide(void) { [downloads scheduleHide]; }
BOOL downloads_visible(void) { return downloads.visible; }
NSString *downloads_path(void) { return downloads.dir.path.stringByStandardizingPath; }
