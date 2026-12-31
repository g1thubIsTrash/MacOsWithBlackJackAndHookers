// Timers and alarms that also go off while the Mac sleeps.
//
// - One wall-clock dispatch timer for the next deadline (keeps counting during sleep).
// - Wake event: the root helper (helper.h, protocol 2) schedules a wake “wake lead” seconds
//   before every deadline. After waking, the app turns the display on (user activity) and
//   keeps the Mac awake until the deadline.
// - Without the helper (or with the old one) only idle sleep is prevented while something
//   is pending; manual sleep would delay the timer.
// - Closed lid: macOS allows no sound there (a wake event only gives a dark wake), and a ringing
//   alarm can only be stopped when logged in – so nothing extra is done for it.
// - Ringing: the alarm sound in a loop + a window on top of everything, for at most 10 minutes.
//   The sound is real playback, so the app is the “now playing” app meanwhile: the play/pause
//   key (F8) goes to the alarm only (not to a paused browser video) and the controls show on the
//   lock screen. Locked: F8 snoozes; unlocked: F8 stops. In addition a notification with Snooze /
//   Stop buttons, the only thing of the app that shows on the lock screen.
// - Cheap when idle: no timer runs when nothing is pending; the menu bar countdown ticks
//   once per second only while a timer runs.
#import <Cocoa/Cocoa.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <IOKit/IOMessage.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>
#import "../macapp/modules.h"
#import "clockinternal.h"
#import "../helper/helper.h"

static NSString *const kWakeLeadKey = @"clock.wakeLead"; // seconds before the deadline, default 2
static NSString *const kPresetsKey = @"clock.presets";   // quick timers in minutes
static NSString *const kSnoozeKey = @"clock.snooze";     // snooze length in minutes, default 5

static double defaultSnooze(void) {
    double v = [NSUserDefaults.standardUserDefaults doubleForKey:kSnoozeKey];
    return v > 0 ? v : 5;
}

static NSArray<NSNumber *> *snoozeChoices(void) { return @[ @1, @2, @3, @5, @10, @15, @20, @30, @60 ]; }

static NSTimeInterval wakeLead(void) {
    id v = [NSUserDefaults.standardUserDefaults objectForKey:kWakeLeadKey];
    return v ? MAX(0.1, [v doubleValue]) : 2;
}

static NSArray<NSNumber *> *presets(void) {
    NSArray *a = [NSUserDefaults.standardUserDefaults arrayForKey:kPresetsKey];
    NSMutableArray *out = [NSMutableArray array];
    for (id m in a)
        if ([m isKindOfClass:NSNumber.class] && [m doubleValue] > 0) [out addObject:m];
    return out.count ? out : @[ @1, @5, @10, @15, @30, @60 ];
}

// "30″", "5′", "1 h", "1.5 h"
static NSString *presetLabel(double minutes) {
    if (minutes < 1) return [NSString stringWithFormat:@"%.0f″", minutes * 60];
    if (minutes >= 60) {
        double h = minutes / 60;
        return h == floor(h) ? [NSString stringWithFormat:@"%.0f h", h] : [NSString stringWithFormat:@"%g h", round(h * 100) / 100];
    }
    return [NSString stringWithFormat:@"%g′", minutes];
}
static const NSTimeInterval kRingMax = 600;  // ringing stops by itself after 10 minutes
static NSString *const kItemsKey = @"clock.timers";
static NSString *const kHotKeyKey = @"clock.timerHotKey"; // shortcut for the “new timer or alarm” window, none by default
static const NSUInteger kBarNameMax = 14;                  // name of the next timer in the menu bar

typedef NS_ENUM(NSInteger, TMKind) { TMTimer, TMAlarm };
static const CGFloat kListWidth = 320, kCreateWidth = 266; // rows of the list menu / of the date menu

static BOOL screenLocked(void) {
    NSDictionary *d = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return [d[@"CGSSessionScreenIsLocked"] boolValue];
}

static NSString *const kAlarmNote = @"alarm.ringing";

static NSString *const kHelperWhy =
    @"While the Mac sleeps (Apple menu → Sleep, or by itself), apps don't run – a timer would only ring "
    @"after you wake the Mac yourself. Only a system service may wake the Mac at a set time.\n\n"
    @"The helper is a tiny background service of this app (the same one that controls the fans). "
    @"It only schedules wake times for your timers and alarms and cancels them when the app quits. "
    @"Installing it asks for your administrator password once.\n\n"
    @"Please note:\n"
    @"• With the lid closed, nothing rings – macOS doesn't allow sound there.\n"
    @"• To stop a ringing alarm on the lock screen you have to log in – the play/pause key (F8) "
    @"snoozes it there (5 minutes, adjustable). When unlocked, F8 stops it.\n\n"
    @"Without the helper, the app only keeps the Mac from falling asleep by itself while a timer runs.";

@interface TMItem : NSObject
@property(copy) NSString *ident, *label;
@property(strong) NSDate *fire;
@property TMKind kind;
@property NSTimeInterval duration; // timer: total length
@property double snooze;           // minutes; 0 = the default from Advanced Settings
@end
@implementation TMItem
- (double)snoozeMinutes { return self.snooze > 0 ? self.snooze : defaultSnooze(); }
@end

@interface TMController : NSObject <NSWindowDelegate, NSMenuDelegate>
@end

static TMController *tm;

static NSString *formatRemaining(NSTimeInterval s) {
    long t = (long)ceil(MAX(s, 0));
    if (t >= 3600) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", t / 3600, t / 60 % 60, t % 60];
    return [NSString stringWithFormat:@"%ld:%02ld", t / 60, t % 60];
}

static NSString *formatDuration(NSTimeInterval s) {
    long t = (long)round(s);
    if (t % 3600 == 0) return [NSString stringWithFormat:@"%ld h", t / 3600];
    if (t % 60 == 0 && t < 3600) return [NSString stringWithFormat:@"%ld min", t / 60];
    return formatRemaining(s);
}

@implementation TMController {
    NSStatusItem *_item;              // next timer + alarm symbol; click: list of all
    NSMenu *_listMenu;                // open list menu
    NSMutableArray<TMItem *> *_items; // sorted by fire date
    dispatch_source_t _deadline;
    NSTimer *_tick;           // 1 s: countdown in the menu bar / open menu
    int _helperFd;
    int _helperVersion;       // -1 = not checked yet
    IOPMAssertionID _noIdleSleep, _awake, _activity;
    BOOL _remoteCommands; // play/pause key while ringing
    AVAudioPlayer *_player; // alarm sound, looped while ringing
    NSTextField *_leadField; // Advanced Settings
    NSStepper *_leadStepper;
    io_connect_t _rootPort;
    IONotificationPortRef _notifyPort;
    io_object_t _notifier;
    // ringing
    NSPanel *_ringPanel;
    NSTextField *_ringText;
    NSMutableArray<TMItem *> *_ringing;
    NSButton *_ringSnooze;
    NSPopUpButton *_editSnooze;
    NSTimer *_ringTimer;
    NSDate *_ringSince;
    // open menu
    NSMutableArray<NSTextField *> *_menuLabels;
    NSArray<TMItem *> *_menuItems;
    NSPanel *_editPanel;
    NSSegmentedControl *_editKindSwitch;
    NSTextField *_editPickerLabel;
    NSDatePicker *_editPicker;
    NSTextField *_editLabel;
    TMKind _editKind;
    TMItem *_editing;     // the item being edited, nil = new one
    NSDate *_editInitial; // what the picker showed at first
}

- (instancetype)init {
    if ((self = [super init])) {
        _helperFd = -1;
        _helperVersion = -1;
        _items = [NSMutableArray array];
        _ringing = [NSMutableArray array];
        for (NSDictionary *d in [NSUserDefaults.standardUserDefaults arrayForKey:kItemsKey]) {
            TMItem *it = [TMItem new];
            it.ident = d[@"id"];
            it.label = d[@"label"] ?: @"";
            it.fire = d[@"fire"];
            it.kind = [d[@"kind"] integerValue];
            it.duration = [d[@"duration"] doubleValue];
            it.snooze = [d[@"snooze"] doubleValue];
            if (it.ident && it.fire) [_items addObject:it];
        }
        __weak TMController *weakSelf = self;
        mb_hotkey_register(kHotKeyKey, ^{ [weakSelf editPanel:TMTimer]; });
        [self registerPower];
        mb_notifications_route(@"alarm.", ^(NSString *ident, NSString *action, NSDictionary *info) {
          [weakSelf notificationAction:action];
        });
        // The notification is only for the lock screen (unlocked, the ring window is enough).
        NSDistributedNotificationCenter *dc = NSDistributedNotificationCenter.defaultCenter;
        [dc addObserver:self selector:@selector(lockChanged) name:@"com.apple.screenIsLocked" object:nil];
        [dc addObserver:self selector:@selector(lockChanged) name:@"com.apple.screenIsUnlocked" object:nil];
        [self changed]; // missed while the app wasn't running: rings right away
    }
    return self;
}

// ---------- Model ----------

- (void)add:(TMItem *)it {
    it.ident = NSUUID.UUID.UUIDString;
    [_items addObject:it];
    [self changed];
}

// nil once it went off or was cancelled.
- (TMItem *)itemWithIdent:(NSString *)ident {
    for (TMItem *it in _items)
        if ([it.ident isEqualToString:ident]) return it;
    return nil;
}

// Moves a timer's end; its total length changes by the same amount.
- (void)setTimer:(TMItem *)it fire:(NSDate *)fire {
    it.duration += [fire timeIntervalSinceDate:it.fire];
    it.fire = fire;
}

- (void)removeIdent:(NSString *)ident {
    [_items filterUsingPredicate:[NSPredicate predicateWithFormat:@"ident != %@", ident]];
    [self changed];
}

- (void)save {
    NSMutableArray *a = [NSMutableArray array];
    for (TMItem *it in _items)
        [a addObject:@{@"id" : it.ident, @"label" : it.label ?: @"", @"fire" : it.fire, @"kind" : @(it.kind), @"duration" : @(it.duration),
                        @"snooze" : @(it.snooze)}];
    [NSUserDefaults.standardUserDefaults setObject:a forKey:kItemsKey];
}

// Something was added, removed or went off: save, reschedule, update the display.
- (void)changed {
    [_items sortUsingComparator:^NSComparisonResult(TMItem *a, TMItem *b) { return [a.fire compare:b.fire]; }];
    // Due ones ring now.
    NSDate *now = NSDate.date;
    NSMutableArray *due = [NSMutableArray array];
    for (TMItem *it in _items)
        if ([it.fire compare:[now dateByAddingTimeInterval:0.05]] != NSOrderedDescending) [due addObject:it];
    if (due.count) {
        [_items removeObjectsInArray:due];
        [self ring:due];
    }
    [self save];
    [self schedule];
    [self scheduleWakes];
    [self updateTick];
    [self updateBar];
    // Kept awake for a deadline that was deleted meanwhile: let the Mac sleep again.
    TMItem *next = _items.firstObject;
    if (!_ringTimer && !(next && next.fire.timeIntervalSinceNow < 60)) [self stayAwake:NO];
}

- (void)schedule {
    if (_deadline) dispatch_source_cancel(_deadline);
    _deadline = nil;
    TMItem *next = _items.firstObject;
    if (!next) return;
    // Wall-clock timer: counts on during sleep and fires right after waking if it was due.
    struct timespec ts;
    NSTimeInterval t = next.fire.timeIntervalSince1970;
    ts.tv_sec = (time_t)t;
    ts.tv_nsec = (long)((t - floor(t)) * 1e9);
    _deadline = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, dispatch_get_main_queue());
    dispatch_source_set_timer(_deadline, dispatch_walltime(&ts, 0), DISPATCH_TIME_FOREVER, 0);
    __weak TMController *weakSelf = self;
    dispatch_source_set_event_handler(_deadline, ^{ [weakSelf changed]; });
    dispatch_resume(_deadline);
}

// 1 s tick only while a timer counts down (menu bar) or the menu is open.
- (void)updateTick {
    BOOL timerRuns = NO;
    for (TMItem *it in _items) timerRuns |= it.kind == TMTimer;
    BOOL need = timerRuns || _menuLabels.count; // alarms: the menu bar only shows a symbol
    if (need && !_tick) {
        _tick = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { [tm tick]; }];
        // Fire just after the full second of the next deadline, so 0:01 → 0:00 matches the bell.
        TMItem *first = _items.firstObject;
        if (first) {
            NSTimeInterval left = first.fire.timeIntervalSinceNow;
            _tick.fireDate = [NSDate dateWithTimeIntervalSinceNow:fmod(MAX(left, 0), 1) + 0.02];
        }
        _tick.tolerance = 0.1;
        [NSRunLoop.mainRunLoop addTimer:_tick forMode:NSRunLoopCommonModes];
    } else if (!need && _tick) {
        [_tick invalidate];
        _tick = nil;
    }
}

- (void)tick {
    [self updateBar];
    [self updateMenuLabels];
}

// ---------- Menu bar item ----------

// Created when needed, removed when nothing is set (a hidden or zero-width item still takes space
// or gets moved by macOS). The position – wherever the user dragged it – is kept across that;
// only the very first time it goes right next to the date.
static NSString *const kPosKey = @"NSStatusItem Preferred Position tbx.timer";
static NSString *const kSavedPosKey = @"clock.timerItemPosition"; // own copy: macOS deletes kPosKey on removal

- (void)showItem:(BOOL)show {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (!show) {
        if (!_item) return;
        id pos = [d objectForKey:kPosKey]; // where it is now (possibly dragged there)
        if (pos) [d setObject:pos forKey:kSavedPosKey];
        [NSStatusBar.systemStatusBar removeStatusItem:_item];
        _item = nil;
        return;
    }
    if (_item) return;
    id saved = [d objectForKey:kSavedPosKey];
    if (saved) [d setObject:saved forKey:kPosKey];
    else if (![d objectForKey:kPosKey]) {
        double date = [d doubleForKey:@"NSStatusItem Preferred Position tbx.date"];
        [d setDouble:(date > 0 ? date : 100) + 1 forKey:kPosKey];
    }
    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _item.autosaveName = @"tbx.timer";
    _item.button.target = self;
    _item.button.action = @selector(clicked:);
    [_item.button sendActionOn:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown];
    _item.button.toolTip = @"Timers & alarms · Right-click: Settings";
}

// Countdown of the next timer (with its name), an alarm clock while alarms are set. Otherwise
// (nothing set) a timer symbol to start one – if turned on in Advanced Settings, and always
// without the calendar, where the item is the only way in.
- (void)updateBar {
    TMItem *timer = nil;
    BOOL alarm = NO;
    for (TMItem *it in _items) {
        if (it.kind == TMTimer && !timer) timer = it;
        alarm |= it.kind == TMAlarm;
    }
    BOOL show = timer || alarm || !module_enabled(kModuleCalendarKey) ||
                [NSUserDefaults.standardUserDefaults boolForKey:kTimerIconKey];
    [self showItem:show];
    if (!show) return;
    static NSFont *font, *mono;
    static NSImage *alarmIcon, *timerIcon;
    if (!font) {
        font = [NSFont menuBarFontOfSize:0];
        mono = [NSFont monospacedDigitSystemFontOfSize:font.pointSize weight:NSFontWeightRegular];
        alarmIcon = [NSImage imageWithSystemSymbolName:@"alarm" accessibilityDescription:@"Alarm set"];
        timerIcon = [NSImage imageWithSystemSymbolName:@"timer" accessibilityDescription:@"Timer"];
    }
    NSMutableAttributedString *s = [NSMutableAttributedString new];
    if (timer) {
        NSString *name = timer.label;
        if (name.length > kBarNameMax) name = [[name substringToIndex:kBarNameMax - 1] stringByAppendingString:@"…"];
        NSString *head = name.length ? [NSString stringWithFormat:@"⏱ %@ ", name] : @"⏱ ";
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:head attributes:@{NSFontAttributeName : font}]];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:formatRemaining(timer.fire.timeIntervalSinceNow)
                                                                  attributes:@{NSFontAttributeName : mono}]];
    }
    if (s.length && alarm) // a little air before the alarm clock
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:@" " attributes:@{NSFontAttributeName : font}]];
    NSImage *img = alarm ? alarmIcon : timer ? nil : timerIcon;
    if (_item.button.image != img) _item.button.image = img;
    _item.button.imagePosition = s.length ? NSImageTrailing : NSImageOnly;
    _item.button.attributedTitle = s;
}

- (void)clicked:(NSStatusBarButton *)sender {
    NSEvent *e = NSApp.currentEvent;
    BOOL right = e.type == NSEventTypeRightMouseDown || (e.modifierFlags & NSEventModifierFlagControl);
    _item.menu = right ? mb_settings_menu() : [self listMenu];
    [sender performClick:nil];
    _item.menu = nil;
}

// All timers and alarms, below that the ways to start new ones.
- (NSMenu *)listMenu {
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    menu.delegate = self;
    _listMenu = menu;
    _menuLabels = [NSMutableArray array];
    _menuItems = [_items copy];
    for (TMKind kind = TMTimer; kind <= TMAlarm; kind++) {
        BOOL header = NO;
        for (TMItem *it in _menuItems) {
            if (it.kind != kind) continue;
            if (!header) [menu addItem:[NSMenuItem sectionHeaderWithTitle:kind == TMTimer ? @"Timers" : @"Alarms"]];
            header = YES;
            [menu addItem:[self rowFor:it]];
        }
    }
    if (!_menuItems.count) {
        NSMenuItem *none = [[NSMenuItem alloc] initWithTitle:@"No timers or alarms" action:nil keyEquivalent:@""];
        none.enabled = NO;
        [menu addItem:none];
    }
    [menu addItem:NSMenuItem.separatorItem];
    [self addCreateItems:menu width:kListWidth];
    [self updateTick];
    return menu;
}

- (void)menuDidClose:(NSMenu *)menu {
    if (menu != _listMenu) return;
    _listMenu = nil;
    [self menuClosed];
}

// ---------- Wake from sleep ----------

- (int)helperVersion {
    if (_helperVersion < 0) _helperVersion = helper_version();
    return _helperVersion;
}

- (void)scheduleWakes {
    BOOL wakes = [self helperVersion] >= HELPER_WAKE_VERSION;
    if (wakes) {
        // Few items: simply replace all wake events of this connection.
        NSMutableString *cmd = [NSMutableString stringWithString:@"clear\n"];
        for (TMItem *it in _items)
            [cmd appendFormat:@"wake %.3f\n", it.fire.timeIntervalSince1970 - wakeLead()];
        if (!helper_send(&_helperFd, cmd.UTF8String)) {
            _helperVersion = -1; // helper gone – check again next time
            wakes = NO;
        }
        if (!_items.count) helper_close(&_helperFd);
    }
    // Fallback without wake events: at least no idle sleep while something is pending.
    BOOL needAssertion = !wakes && _items.count;
    if (needAssertion && !_noIdleSleep) {
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep, kIOPMAssertionLevelOn,
                                    CFSTR("Timer/alarm pending (wake helper not installed)"), &_noIdleSleep);
    } else if (!needAssertion && _noIdleSleep) {
        IOPMAssertionRelease(_noIdleSleep);
        _noIdleSleep = 0;
    }
}

static void powerCallback(void *ref, io_service_t service, natural_t type, void *arg) {
    TMController *c = (__bridge TMController *)ref;
    [c power:type arg:arg];
}

- (void)registerPower {
    _rootPort = IORegisterForSystemPower((__bridge void *)self, &_notifyPort, powerCallback, &_notifier);
    if (_rootPort) CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(_notifyPort), kCFRunLoopCommonModes);
}

- (void)power:(natural_t)type arg:(void *)arg {
    switch (type) {
    case kIOMessageCanSystemSleep:
        IOAllowPowerChange(_rootPort, (long)arg); // never delay sleep
        break;
    case kIOMessageSystemWillSleep:
        // Ringing and the user puts the Mac to sleep (lid, power button, Apple menu): that's a “stop”.
        if (_ringTimer) [self stopRinging];
        IOAllowPowerChange(_rootPort, (long)arg);
        break;
    case kIOMessageSystemHasPoweredOn: {
        // Woken (possibly only a “dark wake” from our wake event): if a deadline is close,
        // turn the display on and stay awake until it rings.
        TMItem *next = _items.firstObject;
        NSTimeInterval left = next ? next.fire.timeIntervalSinceNow : 1e9;
        NSLog(@"[Timer] powered on, next deadline in %.2f s", left);
        if (left < 60) [self stayAwake:YES];
        [self changed]; // anything overdue rings now
        break;
    }
    }
}

- (void)stayAwake:(BOOL)on {
    if (on) {
        [self userActive]; // display on
        if (!_awake)
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep, kIOPMAssertionLevelOn,
                                        CFSTR("Timer/alarm ringing"), &_awake);
    } else {
        if (_awake) IOPMAssertionRelease(_awake);
        if (_activity) IOPMAssertionRelease(_activity);
        _awake = _activity = 0;
    }
}

// One user-activity assertion, renewed (the API wants the same ID passed again).
- (void)userActive {
    IOPMAssertionDeclareUserActivity(CFSTR("Timer/alarm"), kIOPMUserActiveLocal, &_activity);
}

// ---------- Ringing ----------

- (void)ring:(NSArray<TMItem *> *)items {
    for (TMItem *it in items) NSLog(@"[Timer] ring %@ late by %.3f s", it.label, -it.fire.timeIntervalSinceNow);
    [_ringing addObjectsFromArray:items];
    [self stayAwake:YES];
    [self showRingPanel];
    [self notifyRinging];
    if (!_ringTimer) {
        _ringSince = NSDate.date;
        [self playSound];
        _ringTimer = [NSTimer timerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *t) {
          if (-[self->_ringSince timeIntervalSinceNow] > kRingMax) [self stopRinging];
          else {
              if (!self->_player.playing) [self playSound]; // e.g. after the output device changed
              // Keep the display on: on the lock screen it would otherwise go dark after a minute.
              [self userActive];
          }
        }];
        [NSRunLoop.mainRunLoop addTimer:_ringTimer forMode:NSRunLoopCommonModes];
    }
    [self remoteCommands:YES]; // after the sound started: only a playing app becomes “now playing”
}

// Looped playback (not single system sounds): only an app that really plays audio becomes the
// “now playing” app that gets the media keys.
- (void)playSound {
    if (!_player) {
        NSURL *u = [NSURL fileURLWithPath:@"/System/Library/Sounds/Glass.aiff"];
        _player = [[AVAudioPlayer alloc] initWithContentsOfURL:u error:nil];
        _player.numberOfLoops = -1;
    }
    if (_player) [_player play];
    else [[NSSound soundNamed:@"Glass"] play];
}

- (void)showRingPanel {
    if (!_ringPanel) {
        _ringPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 360, 140)
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                          NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
        _ringPanel.title = @"Timer & Alarm";
        _ringPanel.level = NSScreenSaverWindowLevel; // also above full-screen apps
        _ringPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        _ringPanel.releasedWhenClosed = NO;
        _ringPanel.hidesOnDeactivate = NO; // the app is never active in the background
        _ringPanel.delegate = self;
        NSView *v = _ringPanel.contentView;
        _ringText = [NSTextField wrappingLabelWithString:@""];
        _ringText.font = [NSFont systemFontOfSize:20 weight:NSFontWeightSemibold];
        _ringText.alignment = NSTextAlignmentCenter;
        _ringText.frame = NSMakeRect(16, 60, 328, 64);
        [v addSubview:_ringText];
        NSButton *stop = [NSButton buttonWithTitle:@"Stop" target:self action:@selector(stopRinging)];
        stop.frame = NSMakeRect(360 - 16 - 120, 16, 120, 32);
        [v addSubview:stop];
        _ringSnooze = [NSButton buttonWithTitle:@"Snooze" target:self action:@selector(snooze)];
        _ringSnooze.frame = NSMakeRect(16, 16, 130, 32);
        [v addSubview:_ringSnooze];
    }
    _ringSnooze.title = [self snoozeTitle];
    NSMutableArray *lines = [NSMutableArray array];
    for (TMItem *it in _ringing) {
        NSString *what = it.kind == TMTimer ? [NSString stringWithFormat:@"⏱ Timer %@", formatDuration(it.duration)]
                                            : [NSString stringWithFormat:@"⏰ Alarm %@", [self clockTime:it.fire]];
        [lines addObject:it.label.length ? [NSString stringWithFormat:@"%@ – %@", what, it.label] : what];
    }
    _ringText.stringValue = [lines componentsJoinedByString:@"\n"];
    NSScreen *screen = NSScreen.mainScreen;
    NSRect sf = screen.visibleFrame;
    [_ringPanel setFrameOrigin:NSMakePoint(NSMidX(sf) - 180, NSMidY(sf))];
    // Never steal the focus: typing in another app must not stop the alarm by accident.
    [_ringPanel orderFrontRegardless];
}

- (void)stopRinging {
    [_ringTimer invalidate];
    _ringTimer = nil;
    [_player stop];
    _player = nil;
    [_ringing removeAllObjects];
    _ringPanel.delegate = nil;
    [_ringPanel orderOut:nil];
    _ringPanel.delegate = self;
    [self stayAwake:NO];
    [self remoteCommands:NO];
    [self removeNotification];
}

- (void)removeNotification {
    if (!NSBundle.mainBundle.bundleIdentifier) return;
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center removePendingNotificationRequestsWithIdentifiers:@[ kAlarmNote ]];
    [center removeDeliveredNotificationsWithIdentifiers:@[ kAlarmNote ]];
}

- (void)lockChanged {
    dispatch_async(dispatch_get_main_queue(), ^{ // the lock state is read after the switch
      if (self->_ringTimer) [self notifyRinging];
    });
}

// ---------- Notification ----------

// A notification while ringing on the lock screen (the ring window doesn't show there), with
// Snooze and Stop buttons. Stop on the lock screen snoozes (stopping needs a login there).
- (void)notifyRinging {
    if (!NSBundle.mainBundle.bundleIdentifier) return;
    if (!screenLocked()) {
        [self removeNotification];
        return;
    }
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    // Buttons: with the alert style (Info.plist default, System Settings → Notifications) they show
    // on the notification; with banners only on hover.
    UNNotificationAction *snooze = [UNNotificationAction actionWithIdentifier:@"snooze" title:[self snoozeTitle] options:0];
    UNNotificationAction *stop = [UNNotificationAction actionWithIdentifier:@"stop" title:@"Stop" options:0];
    [center setNotificationCategories:[NSSet setWithObject:[UNNotificationCategory categoryWithIdentifier:@"alarm"
                                                                                                  actions:@[ stop, snooze ]
                                                                                        intentIdentifiers:@[]
                                                                                                  options:UNNotificationCategoryOptionCustomDismissAction]]];
    NSMutableArray *names = [NSMutableArray array];
    for (TMItem *it in _ringing) [names addObject:it.label.length ? it.label : (it.kind == TMAlarm ? @"Alarm" : @"Timer")];
    UNMutableNotificationContent *c = [UNMutableNotificationContent new];
    c.title = [names componentsJoinedByString:@", "];
    c.body = @"'Pause' to stop (if the Mac is locked, this will snooze)";
    c.categoryIdentifier = @"alarm";
    c.interruptionLevel = UNNotificationInterruptionLevelTimeSensitive;
    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:kAlarmNote content:c trigger:nil];
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert
                          completionHandler:^(BOOL granted, NSError *err) {
                            if (!granted) return;
                            dispatch_async(dispatch_get_main_queue(), ^{ // may have stopped meanwhile
                              if (self->_ringTimer && screenLocked()) [center addNotificationRequest:req withCompletionHandler:nil];
                            });
                          }];
}

- (void)notificationAction:(NSString *)action {
    if (!_ringTimer) return;
    BOOL locked = screenLocked();
    NSLog(@"[Timer] notification %@, locked %d", action, locked);
    if ([action isEqualToString:@"snooze"] || ([action isEqualToString:@"stop"] && locked)) [self snooze];
    else if ([action isEqualToString:@"stop"]) [self stopRinging];
    else if ([action isEqualToString:UNNotificationDefaultActionIdentifier]) [self showRingPanel];
    // Dismissed (swiped away): keeps ringing – the ring window or F8 still stops it.
}

// ---------- Play/pause key ----------

// While ringing, the app is the “now playing” app (also shown on the lock screen): the play/pause
// key – or the pause button of the now playing controls – snoozes the alarm on the lock screen
// (stopping needs a login there) and stops it when unlocked.
- (void)remoteCommands:(BOOL)on {
    if (on == _remoteCommands) return;
    _remoteCommands = on;
    MPRemoteCommandCenter *cc = MPRemoteCommandCenter.sharedCommandCenter;
    NSArray<MPRemoteCommand *> *cmds = @[ cc.togglePlayPauseCommand, cc.pauseCommand, cc.playCommand, cc.stopCommand ];
    MPNowPlayingInfoCenter *np = MPNowPlayingInfoCenter.defaultCenter;
    if (on) {
        for (MPRemoteCommand *c in cmds) {
            c.enabled = YES;
            [c addTarget:self action:@selector(mediaKey:)];
        }
        NSString *title = @"Alarm";
        for (TMItem *it in _ringing)
            if (it.label.length) title = it.label;
        // Complete like a music player's entry – the system leaves incomplete ones out of some places.
        NSImage *icon = [NSImage imageWithSystemSymbolName:@"alarm.fill" accessibilityDescription:nil];
        NSImage *art = [NSImage imageWithSize:NSMakeSize(300, 300) flipped:NO drawingHandler:^BOOL(NSRect r) {
          [NSColor.systemOrangeColor setFill];
          NSRectFill(r);
          NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:160 weight:NSFontWeightRegular];
          NSImage *sym = [[icon imageWithSymbolConfiguration:cfg] copy];
          [sym lockFocus];
          [NSColor.whiteColor set];
          NSRectFillUsingOperation((NSRect){NSZeroPoint, sym.size}, NSCompositingOperationSourceAtop);
          [sym unlockFocus];
          [sym drawInRect:NSMakeRect((300 - sym.size.width) / 2, (300 - sym.size.height) / 2, sym.size.width, sym.size.height)];
          return YES;
        }];
        MPMediaItemArtwork *artwork = [[MPMediaItemArtwork alloc] initWithBoundsSize:art.size
                                                                      requestHandler:^NSImage *(CGSize size) { return art; }];
        np.nowPlayingInfo = @{
            MPMediaItemPropertyTitle : title,
            MPMediaItemPropertyArtist : @"'Pause' to stop (if the Mac is locked, this will snooze)",
            MPMediaItemPropertyAlbumTitle : @"Timer & Alarm",
            MPMediaItemPropertyArtwork : artwork,
            MPMediaItemPropertyPlaybackDuration : @(kRingMax),
            MPNowPlayingInfoPropertyElapsedPlaybackTime : @0,
            MPNowPlayingInfoPropertyPlaybackRate : @1,
            MPNowPlayingInfoPropertyMediaType : @(MPNowPlayingInfoMediaTypeAudio),
            MPNowPlayingInfoPropertyIsLiveStream : @NO,
        };
        np.playbackState = MPNowPlayingPlaybackStatePlaying;
    } else {
        for (MPRemoteCommand *c in cmds) {
            [c removeTarget:self];
            c.enabled = NO; // the key goes back to other players
        }
        np.playbackState = MPNowPlayingPlaybackStateStopped;
        np.nowPlayingInfo = nil;
    }
}

- (MPRemoteCommandHandlerStatus)mediaKey:(MPRemoteCommandEvent *)e {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!self->_ringTimer) return;
      BOOL locked = screenLocked();
      NSLog(@"[Timer] media key while ringing, locked %d → %@", locked, locked ? @"snooze" : @"stop");
      if (locked) [self snooze];
      else [self stopRinging];
    });
    return MPRemoteCommandHandlerStatusSuccess;
}

// "Snooze 5 min"; just "Snooze" if the ringing items snooze for different lengths.
- (NSString *)snoozeTitle {
    NSMutableSet *mins = [NSMutableSet set];
    for (TMItem *it in _ringing) [mins addObject:@([it snoozeMinutes])];
    if (mins.count != 1) return @"Snooze";
    return [NSString stringWithFormat:@"Snooze %@", formatDuration([[mins anyObject] doubleValue] * 60)];
}

- (void)snooze {
    NSArray<TMItem *> *ringing = [_ringing copy];
    [self stopRinging]; // first: adding may ring another due item, which must not be stopped
    for (TMItem *r in ringing) {
        TMItem *it = [TMItem new];
        it.ident = NSUUID.UUID.UUIDString;
        it.kind = r.kind;
        it.label = r.label;
        it.snooze = r.snooze;
        it.duration = [r snoozeMinutes] * 60;
        it.fire = [NSDate dateWithTimeIntervalSinceNow:it.duration];
        if (it.kind == TMAlarm) it.kind = TMTimer; // snoozed alarm counts down like a timer
        [_items addObject:it];
    }
    [self changed];
}

- (void)windowWillClose:(NSNotification *)n {
    if (n.object == _ringPanel) [self stopRinging];
    if (n.object == _editPanel) {
        _editPanel = nil;
        _editing = nil;
    }
}

- (NSString *)clockTime:(NSDate *)d {
    static NSDateFormatter *f;
    if (!f) {
        f = [NSDateFormatter new];
        f.dateFormat = @"HH:mm";
    }
    f.timeZone = NSTimeZone.localTimeZone;
    return [f stringFromDate:d];
}

// ---------- Menu ----------

// Date menu: only the ways to start one – the list is behind the timer item.
- (void)addMenuItems:(NSMenu *)menu {
    [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"Timer & Alarm"]];
    [self addCreateItems:menu width:kCreateWidth];
}

- (void)addCreateItems:(NSMenu *)menu width:(CGFloat)width {
    // Quick timers
    NSMutableArray *labels = [NSMutableArray array];
    for (NSNumber *m in presets()) [labels addObject:presetLabel(m.doubleValue)];
    NSSegmentedControl *quick = [NSSegmentedControl segmentedControlWithLabels:labels
                                                                  trackingMode:NSSegmentSwitchTrackingMomentary
                                                                        target:self
                                                                        action:@selector(quickTimer:)];
    quick.controlSize = NSControlSizeSmall;
    quick.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    [quick sizeToFit];
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, width, 30)];
    quick.frame = NSMakeRect(14, 4, width - 28, quick.frame.size.height);
    for (NSInteger i = 0; i < quick.segmentCount; i++) [quick setWidth:(width - 28 - 8) / quick.segmentCount forSegment:i];
    quick.toolTip = @"Start a timer";
    [row addSubview:quick];
    [menu addItem:clock_view_item(row)];

    NSMenuItem *custom = [[NSMenuItem alloc] initWithTitle:@"Custom Timer…" action:@selector(customTimer) keyEquivalent:@""];
    custom.target = self;
    [menu addItem:custom];
    NSMenuItem *alarm = [[NSMenuItem alloc] initWithTitle:@"New Alarm…" action:@selector(newAlarm) keyEquivalent:@""];
    alarm.target = self;
    [menu addItem:alarm];

    int hv = [self helperVersion];
    if (hv < HELPER_VERSION) {
        NSMenuItem *inst = [[NSMenuItem alloc] initWithTitle:@"Install Wake Helper…"
                                                      action:@selector(installHelper)
                                               keyEquivalent:@""];
        inst.target = self;
        inst.image = [NSImage imageWithSystemSymbolName:@"info.circle" accessibilityDescription:@"Info"];
        inst.subtitle = @"Needed so timers can wake the Mac from sleep";
        inst.toolTip = kHelperWhy;
        [menu addItem:inst];
    }
}

// Time and name, then +1 min (timers), edit, cancel.
- (NSMenuItem *)rowFor:(TMItem *)it {
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kListWidth, 24)];
    __block CGFloat right = kListWidth - 14;
    NSButton * (^icon)(NSString *, NSString *, SEL) = ^(NSString *symbol, NSString *tip, SEL action) {
      NSButton *b = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tip] target:self action:action];
      b.bordered = NO;
      b.contentTintColor = NSColor.secondaryLabelColor;
      b.identifier = it.ident;
      b.toolTip = tip;
      right -= 18;
      b.frame = NSMakeRect(right, 3, 18, 18);
      right -= 4;
      [row addSubview:b];
      return b;
    };
    icon(@"xmark.circle.fill", @"Cancel", @selector(cancelItem:));
    icon(@"pencil.circle.fill", @"Edit…", @selector(editItem:));
    if (it.kind == TMTimer) {
        NSButton *plus = [NSButton buttonWithTitle:@"+1 min" target:self action:@selector(addMinute:)];
        plus.controlSize = NSControlSizeSmall;
        plus.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        plus.identifier = it.ident;
        plus.toolTip = @"One minute longer";
        [plus sizeToFit];
        right -= NSWidth(plus.frame);
        [plus setFrameOrigin:NSMakePoint(right, round((24 - NSHeight(plus.frame)) / 2))];
        right -= 4;
        [row addSubview:plus];
    }
    NSTextField *l = [NSTextField labelWithString:@""];
    l.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular];
    l.frame = NSMakeRect(14, 3, right - 14, 18);
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    l.identifier = it.ident;
    [row addSubview:l];
    [_menuLabels addObject:l];
    [self updateLabel:l item:it];
    return clock_view_item(row);
}

- (void)updateLabel:(NSTextField *)l item:(TMItem *)it {
    NSString *s = it.kind == TMTimer
                      ? [NSString stringWithFormat:@"⏱ %@  of %@", formatRemaining(it.fire.timeIntervalSinceNow), formatDuration(it.duration)]
                      : [NSString stringWithFormat:@"⏰ %@", [self clockTime:it.fire]];
    if (it.label.length) s = [s stringByAppendingFormat:@"  ·  %@", it.label];
    l.stringValue = s;
    l.toolTip = it.label.length ? it.label : nil;
}

- (void)updateMenuLabels {
    for (NSTextField *l in _menuLabels) {
        TMItem *it = [self itemWithIdent:l.identifier];
        if (it) [self updateLabel:l item:it];
        else {
            l.stringValue = @"done";
            l.textColor = NSColor.tertiaryLabelColor;
        }
    }
}

- (void)menuClosed {
    _menuLabels = nil;
    _menuItems = nil;
    [self updateTick];
}

- (void)quickTimer:(NSSegmentedControl *)sender {
    NSArray *mins = presets();
    if (sender.selectedSegment < 0 || sender.selectedSegment >= (NSInteger)mins.count) return;
    [self startTimer:[mins[sender.selectedSegment] doubleValue] * 60 label:@""];
    [sender.enclosingMenuItem.menu cancelTracking];
}

- (void)startTimer:(NSTimeInterval)secs label:(NSString *)label {
    [self startTimer:secs label:label snooze:0];
}

- (void)startTimer:(NSTimeInterval)secs label:(NSString *)label snooze:(double)snooze {
    TMItem *it = [TMItem new];
    it.kind = TMTimer;
    it.duration = secs;
    it.label = label;
    it.snooze = snooze;
    it.fire = [NSDate dateWithTimeIntervalSinceNow:secs];
    [self add:it];
}

- (void)cancelItem:(NSButton *)sender {
    [self removeIdent:sender.identifier];
    [self updateMenuLabels];
}

- (void)addMinute:(NSButton *)sender {
    TMItem *it = [self itemWithIdent:sender.identifier];
    if (!it) return;
    [self setTimer:it fire:[it.fire dateByAddingTimeInterval:60]];
    [self changed];
    [self updateMenuLabels];
}

- (void)editItem:(NSButton *)sender {
    TMItem *it = [self itemWithIdent:sender.identifier];
    [sender.enclosingMenuItem.menu cancelTracking];
    if (it) dispatch_async(dispatch_get_main_queue(), ^{ [self editPanel:it.kind item:it]; }); // after the menu has closed
}

- (void)installHelper {
    NSAlert *a = [NSAlert new];
    a.messageText = @"Install the wake helper?";
    a.informativeText = kHelperWhy;
    a.icon = [NSImage imageWithSystemSymbolName:@"info.circle" accessibilityDescription:nil];
    [a addButtonWithTitle:@"Install…"];
    [a addButtonWithTitle:@"Cancel"];
    [NSApp activateIgnoringOtherApps:YES];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    helper_install(@"Timers and alarms need a small helper service to wake the Mac from sleep (also used for fan control). "
                   @"With the lid closed nothing rings; to stop an alarm on the lock screen, log in (play/pause, F8, snoozes it there).",
                   ^(BOOL ok) {
                     self->_helperVersion = -1;
                     [self changed];
                   });
}

// ---------- Advanced Settings ----------

- (void)addSettings:(SettingsSection)section row:(SettingsRow)row {
    section(@"Timer & Alarm");
    // Wake ahead: free input in ms, arrows in 0.5 s steps.
    NSTextField *ms = [NSTextField textFieldWithString:@""];
    NSNumberFormatter *nf = [NSNumberFormatter new];
    nf.numberStyle = NSNumberFormatterDecimalStyle;
    nf.maximumFractionDigits = 0;
    nf.minimum = @0;
    nf.maximum = @600000;
    ms.formatter = nf;
    ms.alignment = NSTextAlignmentRight;
    ms.integerValue = (NSInteger)llround(wakeLead() * 1000);
    ms.target = self;
    ms.action = @selector(leadTyped:);
    NSStepper *st = [NSStepper new];
    st.minValue = 0;
    st.maxValue = 600000;
    st.increment = 500;
    st.valueWraps = NO;
    st.integerValue = ms.integerValue;
    st.target = self;
    st.action = @selector(leadStepped:);
    _leadField = ms;
    _leadStepper = st;
    NSTextField *unit = [NSTextField labelWithString:@"ms"];
    NSStackView *lead = [NSStackView stackViewWithViews:@[ ms, st, unit ]];
    lead.spacing = 4;
    [ms.widthAnchor constraintEqualToConstant:80].active = YES;
    row(@"Wake ahead", lead,
        @"How long before a timer or alarm the Mac is woken from sleep (needs the wake helper). Default: 2000 ms");

    NSMutableArray *parts = [NSMutableArray array];
    for (NSNumber *m in presets()) [parts addObject:[NSString stringWithFormat:@"%g", m.doubleValue]];
    NSTextField *pf = [NSTextField textFieldWithString:[parts componentsJoinedByString:@"; "]];
    pf.placeholderString = @"1; 5; 10; 15; 30; 60";
    pf.target = self;
    pf.action = @selector(presetsTyped:);
    [pf.widthAnchor constraintEqualToConstant:220].active = YES;
    NSPopUpButton *sn = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    for (NSNumber *m in snoozeChoices()) {
        [sn addItemWithTitle:formatDuration(m.doubleValue * 60)];
        sn.lastItem.representedObject = m;
        if (m.doubleValue == defaultSnooze()) [sn selectItem:sn.lastItem];
    }
    sn.target = self;
    sn.action = @selector(snoozeChosen:);
    row(@"Snooze", sn, @"How long Snooze (button, notification, play/pause on the lock screen) postpones the ringing. "
                       @"Can be set per timer or alarm when creating it. Default: 5 min");
    NSTextField *keys = [NSTextField wrappingLabelWithString:
        @"While a timer or alarm rings, the play/pause key (F8) stops it. On the lock screen it snoozes it "
        @"instead – stopping needs a login there. A notification on the lock screen has Stop and Snooze too."];
    keys.textColor = NSColor.secondaryLabelColor;
    keys.preferredMaxLayoutWidth = 270;
    [keys.widthAnchor constraintEqualToConstant:270].active = YES;
    row(@"Play/pause key", keys, nil);
    NSSwitch *icon = [NSSwitch new];
    icon.controlSize = NSControlSizeSmall;
    BOOL calendar = module_enabled(kModuleCalendarKey);
    icon.state = !calendar || [NSUserDefaults.standardUserDefaults boolForKey:kTimerIconKey] ? NSControlStateValueOn : NSControlStateValueOff;
    icon.enabled = calendar; // without the calendar it's the only way in
    icon.target = self;
    icon.action = @selector(iconSwitched:);
    row(@"Menu bar icon", icon,
        calendar ? @"Always show the timer symbol in the menu bar – click it to start a timer or an alarm. Off: it only "
                   @"shows while a timer or alarm is set; start them from the calendar menu"
                 : @"Without the calendar module the timer symbol is always shown – it's the only way to start a timer");
    row(@"Shortcut", mb_hotkey_control(kHotKeyKey), @"Opens a window to start a timer or an alarm. Default: none");
    row(@"Timer presets (min)", pf,
        @"Quick timer buttons in the clock menu: minutes separated by ; (up to 8). 0.5 = 30 seconds, 90 = 1.5 hours. "
        @"Empty = defaults.");
}

- (void)setLeadMs:(NSInteger)v {
    v = MAX(0, MIN(v, 600000));
    _leadField.integerValue = v;
    _leadStepper.integerValue = v;
    [NSUserDefaults.standardUserDefaults setDouble:v / 1000.0 forKey:kWakeLeadKey];
    [self scheduleWakes];
}

- (void)snoozeChosen:(NSPopUpButton *)p {
    [NSUserDefaults.standardUserDefaults setDouble:[p.selectedItem.representedObject doubleValue] forKey:kSnoozeKey];
}

- (void)iconSwitched:(NSSwitch *)sw {
    [NSUserDefaults.standardUserDefaults setBool:sw.state == NSControlStateValueOn forKey:kTimerIconKey];
    [self updateBar];
}

- (void)leadTyped:(NSTextField *)f { [self setLeadMs:f.integerValue]; }
- (void)leadStepped:(NSStepper *)s { [self setLeadMs:s.integerValue]; }

- (void)presetsTyped:(NSTextField *)f {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *part in [f.stringValue componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@";| "]]) {
        double v = [[part stringByReplacingOccurrencesOfString:@"," withString:@"."] doubleValue];
        if (v > 0 && v <= 24 * 60 && out.count < 8) [out addObject:@(v)];
    }
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (out.count) [d setObject:out forKey:kPresetsKey];
    else [d removeObjectForKey:kPresetsKey];
    NSMutableArray *parts = [NSMutableArray array];
    for (NSNumber *m in presets()) [parts addObject:[NSString stringWithFormat:@"%g", m.doubleValue]];
    f.stringValue = [parts componentsJoinedByString:@"; "]; // show what was understood
}

// Dialog for a custom timer (duration) or an alarm (time of day).
- (void)customTimer { [self editPanel:TMTimer]; }
- (void)newAlarm { [self editPanel:TMAlarm]; }

// One window for both: switch at the top, then duration or time, name, Start.
- (void)editPanel:(TMKind)kind { [self editPanel:kind item:nil]; }

// item: change this one instead of starting a new one (its kind stays).
- (void)editPanel:(TMKind)kind item:(TMItem *)item {
    if (item || _editing) [_editPanel close]; // the open window is for something else
    _editing = item;
    if (_editPanel) { // already open (shortcut pressed again): just switch
        _editKindSwitch.selectedSegment = kind;
        [self configurePicker];
        [NSApp activateIgnoringOtherApps:YES];
        [_editPanel makeKeyAndOrderFront:nil];
        return;
    }
    _editPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 300, 210)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    _editPanel.title = !item ? @"New Timer or Alarm" : kind == TMTimer ? @"Edit Timer" : @"Edit Alarm";
    _editPanel.releasedWhenClosed = NO;
    _editPanel.hidesOnDeactivate = NO; // the app is never active in the background
    _editPanel.level = NSFloatingWindowLevel;
    _editPanel.delegate = self;
    NSView *v = _editPanel.contentView;
    _editKindSwitch = [NSSegmentedControl segmentedControlWithLabels:@[ @"Timer", @"Alarm" ]
                                                        trackingMode:NSSegmentSwitchTrackingSelectOne
                                                              target:self
                                                              action:@selector(configurePicker)];
    _editKindSwitch.selectedSegment = kind;
    [_editKindSwitch sizeToFit];
    _editKindSwitch.frame = NSMakeRect((300 - 160) / 2, 170, 160, _editKindSwitch.frame.size.height);
    [_editKindSwitch setWidth:76 forSegment:0];
    [_editKindSwitch setWidth:76 forSegment:1];
    _editKindSwitch.enabled = !item;
    [v addSubview:_editKindSwitch];
    _editPickerLabel = [NSTextField labelWithString:@""];
    _editPickerLabel.alignment = NSTextAlignmentRight;
    _editPickerLabel.frame = NSMakeRect(10, 130, 80, 22);
    [v addSubview:_editPickerLabel];
    _editPicker = [[NSDatePicker alloc] initWithFrame:NSMakeRect(98, 130, 120, 22)];
    _editPicker.datePickerStyle = NSDatePickerStyleTextFieldAndStepper;
    _editPicker.locale = [NSLocale localeWithLocaleIdentifier:@"en_GB"]; // 24 h
    [v addSubview:_editPicker];
    NSTextField *l2 = [NSTextField labelWithString:@"Name:"];
    l2.alignment = NSTextAlignmentRight;
    l2.frame = NSMakeRect(10, 96, 80, 22);
    [v addSubview:l2];
    _editLabel = [NSTextField textFieldWithString:@""];
    _editLabel.stringValue = item.label ?: @"";
    _editLabel.placeholderString = @"optional";
    _editLabel.frame = NSMakeRect(98, 96, 186, 22);
    [v addSubview:_editLabel];
    NSTextField *l3 = [NSTextField labelWithString:@"Snooze:"];
    l3.alignment = NSTextAlignmentRight;
    l3.frame = NSMakeRect(10, 60, 80, 22);
    [v addSubview:l3];
    _editSnooze = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(95, 56, 160, 26) pullsDown:NO];
    [_editSnooze addItemWithTitle:[NSString stringWithFormat:@"Default (%@)", formatDuration(defaultSnooze() * 60)]];
    _editSnooze.lastItem.representedObject = @0;
    [_editSnooze.menu addItem:NSMenuItem.separatorItem];
    for (NSNumber *m in snoozeChoices()) {
        [_editSnooze addItemWithTitle:formatDuration(m.doubleValue * 60)];
        _editSnooze.lastItem.representedObject = m;
        if (m.doubleValue == item.snooze) [_editSnooze selectItem:_editSnooze.lastItem];
    }
    [v addSubview:_editSnooze];
    NSButton *ok = [NSButton buttonWithTitle:item ? @"Save" : @"Start" target:self action:@selector(editDone)];
    ok.keyEquivalent = @"\r";
    ok.frame = NSMakeRect(300 - 16 - 90, 12, 90, 30);
    [v addSubview:ok];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:_editPanel action:@selector(performClose:)];
    cancel.keyEquivalent = @"\033";
    cancel.frame = NSMakeRect(300 - 16 - 90 - 94, 12, 90, 30);
    [v addSubview:cancel];
    [self configurePicker];
    [_editPanel center];
    [NSApp activateIgnoringOtherApps:YES];
    [_editPanel makeKeyAndOrderFront:nil];
}

- (void)configurePicker {
    _editKind = _editKindSwitch.selectedSegment == 1 ? TMAlarm : TMTimer;
    _editPickerLabel.stringValue = _editKind == TMAlarm ? @"Time:" : _editing ? @"Time left:" : @"Duration:";
    if (_editKind == TMTimer) {
        // A duration as a time of day in UTC: 00:25:00 = 25 minutes.
        _editPicker.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        _editPicker.datePickerElements = NSDatePickerElementFlagHourMinuteSecond;
        _editPicker.dateValue = [NSDate dateWithTimeIntervalSince1970:_editing ? MAX(1, ceil(_editing.fire.timeIntervalSinceNow)) : 25 * 60];
    } else {
        _editPicker.timeZone = NSTimeZone.localTimeZone;
        _editPicker.datePickerElements = NSDatePickerElementFlagHourMinute;
        NSDate *def = [NSUserDefaults.standardUserDefaults objectForKey:@"clock.lastAlarm"];
        _editPicker.dateValue = _editing.fire ?: def ?: [NSCalendar.currentCalendar dateBySettingHour:7 minute:0 second:0 ofDate:NSDate.date options:0];
    }
    _editInitial = _editPicker.dateValue;
    [_editPanel makeFirstResponder:_editPicker];
}

- (void)editDone {
    NSString *label = _editLabel.stringValue;
    double snooze = [_editSnooze.selectedItem.representedObject doubleValue];
    TMItem *old = [self itemWithIdent:_editing.ident]; // went off meanwhile: starts a new one
    BOOL sameTime = old && [_editPicker.dateValue isEqualToDate:_editInitial]; // only name or snooze: keeps counting
    if (_editKind == TMTimer) {
        NSTimeInterval secs = fmod(_editPicker.dateValue.timeIntervalSince1970, 86400);
        if (secs < 1) {
            NSBeep();
            return;
        }
        if (!old) [self startTimer:secs label:label snooze:snooze];
        else if (!sameTime) [self setTimer:old fire:[NSDate dateWithTimeIntervalSinceNow:secs]];
    } else if (!sameTime) {
        NSCalendar *c = NSCalendar.currentCalendar;
        NSDateComponents *hm = [c components:NSCalendarUnitHour | NSCalendarUnitMinute fromDate:_editPicker.dateValue];
        NSDate *fire = [c dateBySettingHour:hm.hour minute:hm.minute second:0 ofDate:NSDate.date options:0];
        if ([fire compare:NSDate.date] != NSOrderedDescending)
            fire = [c nextDateAfterDate:NSDate.date matchingHour:hm.hour minute:hm.minute second:0 options:NSCalendarMatchNextTime];
        [NSUserDefaults.standardUserDefaults setObject:_editPicker.dateValue forKey:@"clock.lastAlarm"];
        if (old) old.fire = fire;
        else {
            TMItem *it = [TMItem new];
            it.kind = TMAlarm;
            it.label = label;
            it.fire = fire;
            it.snooze = snooze;
            [self add:it];
        }
    }
    if (old) {
        old.label = label;
        old.snooze = snooze;
        [_tick invalidate]; // the seconds now change at another moment
        _tick = nil;
        [self changed];
    }
    [_editPanel close];
}
@end

void timer_init(void) { tm = [TMController new]; }
void timer_add_menu_items(NSMenu *menu) { [tm addMenuItems:menu]; }
void timer_menu_closed(void) { [tm menuClosed]; }
NSMenu *timer_list_menu(void) { return [tm listMenu]; }
void timer_add_settings(SettingsSection section, SettingsRow row) { [tm addSettings:section row:row]; }
void timer_update_bar(void) { [tm updateBar]; }
