// Updates from the GitHub releases of the project.
//
// - Versions are always MAJOR.MID.MINOR – three numbers, nothing else (tag “v0.3.0” or “0.3.0”).
//   Tags of any other form are ignored. Newer = higher than CFBundleShortVersionString.
// - Install: download the release's .zip, unpack it with ditto, check that the app inside has the
//   same bundle identifier, then a small shell script waits until this process has quit, swaps
//   the app bundle (the old one is kept until the new one is in place) and opens it again.
// - Channel: Stable = the latest release; Beta = also pre-releases (GitHub “pre-release” flag), the
//   highest version of the recent releases wins. A beta is only marked by that flag, not by its
//   number – so a beta and the release after it need different numbers.
// - At launch (Advanced Settings → Updates): off (default), check and ask, or install right away.
//   Errors at launch are only shown on the Updates page, never as a dialog.
#import "modules.h"

static NSString *const kRepo = @"g1thubIsTrash/MacOsWithBlackJackAndHookers";
static NSString *const kAutoKey = @"update.auto";         // off | ask | install
static NSString *const kLastCheckKey = @"update.lastCheck"; // date of the last check
static NSString *const kBetaKey = @"update.beta";           // BOOL: also pre-releases

static NSString *status;   // shown on the Updates page
static NSString *available; // newer version found, nil if none
static BOOL availableBeta;  // … and it is a pre-release
static NSURL *availableZip;
static BOOL busy;

static NSString *currentVersion(void) {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0";
}

static BOOL betaChannel(void) { return [NSUserDefaults.standardUserDefaults boolForKey:kBetaKey]; }

// “v0.3.0” / “0.3.0” → @[0, 3, 0]; nil for anything that isn't exactly three numbers.
static NSArray<NSNumber *> *parseVersion(NSString *v) {
    if ([v hasPrefix:@"v"] || [v hasPrefix:@"V"]) v = [v substringFromIndex:1];
    NSArray<NSString *> *parts = [v componentsSeparatedByString:@"."];
    if (parts.count != 3) return nil;
    NSCharacterSet *nonDigits = NSCharacterSet.decimalDigitCharacterSet.invertedSet;
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *p in parts) {
        if (!p.length || [p rangeOfCharacterFromSet:nonDigits].location != NSNotFound) return nil;
        [out addObject:@(p.integerValue)];
    }
    return out;
}

static NSComparisonResult compareVersions(NSString *a, NSString *b) {
    NSArray *va = parseVersion(a) ?: @[ @0, @0, @0 ], *vb = parseVersion(b) ?: @[ @0, @0, @0 ];
    for (int i = 0; i < 3; i++) {
        NSComparisonResult r = [va[i] compare:vb[i]];
        if (r != NSOrderedSame) return r;
    }
    return NSOrderedSame;
}

static NSString *label(NSString *version, BOOL beta) {
    return beta ? [version stringByAppendingString:@" (beta)"] : version;
}

static NSString *autoMode(void) { return [NSUserDefaults.standardUserDefaults stringForKey:kAutoKey] ?: @"off"; }

static void changed(void) {
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
}

static void setStatus(NSString *s) {
    status = s;
    changed();
}

static NSAlert *alert(NSString *title, NSString *text) {
    NSAlert *a = [NSAlert new];
    a.messageText = title;
    a.informativeText = text ?: @"";
    [NSApp activateIgnoringOtherApps:YES];
    return a;
}

static void install(void);

// After a check: newer version → ask (or install), otherwise tell only when asked by hand.
static void found(NSString *version, BOOL beta, NSURL *zip, NSString *notes, BOOL manual) {
    BOOL newer = compareVersions(version, currentVersion()) == NSOrderedDescending;
    if (!newer) {
        available = nil;
        setStatus([NSString stringWithFormat:@"Up to date (%@)", currentVersion()]);
        if (manual) [alert(@"No update available", [NSString stringWithFormat:@"%@ is the latest version.", currentVersion()]) runModal];
        return;
    }
    available = version;
    availableBeta = beta;
    availableZip = zip;
    if (!zip) {
        setStatus([NSString stringWithFormat:@"Version %@ has no app download", label(version, beta)]);
        if (manual) [alert(@"Update not installable", @"The release has no .zip with the app.") runModal];
        return;
    }
    setStatus([NSString stringWithFormat:@"Version %@ available (you have %@)", label(version, beta), currentVersion()]);
    if (!manual && [autoMode() isEqualToString:@"install"]) {
        install();
        return;
    }
    if (notes.length > 600) notes = [[notes substringToIndex:600] stringByAppendingString:@"…"];
    NSAlert *a = alert([NSString stringWithFormat:@"Version %@ is available", label(version, beta)],
                       [NSString stringWithFormat:@"You have %@. The app downloads the update, replaces itself and "
                                                  @"restarts.%@\n\n%@", currentVersion(),
                                                  beta ? @" This is a beta: new features that may still have bugs." : @"",
                                                  notes ?: @""]);
    [a addButtonWithTitle:@"Install and Restart"];
    [a addButtonWithTitle:@"Later"];
    if ([a runModal] == NSAlertFirstButtonReturn) install();
}

static void check(BOOL manual) {
    if (busy) return;
    busy = YES;
    setStatus(@"Checking…");
    // Stable: the latest release (GitHub skips pre-releases there). Beta: the recent releases.
    BOOL beta = betaChannel();
    NSString *url = beta ? [NSString stringWithFormat:@"https://api.github.com/repos/%@/releases?per_page=20", kRepo]
                         : [NSString stringWithFormat:@"https://api.github.com/repos/%@/releases/latest", kRepo];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"MacOsWithBlackjackAndHookers-Updater" forHTTPHeaderField:@"User-Agent"];
    req.timeoutInterval = 20;
    [[NSURLSession.sharedSession dataTaskWithRequest:req
                                   completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                                     NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
                                     id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                                     // Beta: the highest version among the releases (drafts aren't listed without a token).
                                     NSDictionary *j = nil;
                                     if ([parsed isKindOfClass:NSDictionary.class]) j = parsed;
                                     else if (beta && [parsed isKindOfClass:NSArray.class]) {
                                         NSString *best = nil;
                                         for (NSDictionary *r in parsed) {
                                             if (![r isKindOfClass:NSDictionary.class] || [r[@"draft"] boolValue]) continue;
                                             NSString *t = r[@"tag_name"];
                                             if (![t isKindOfClass:NSString.class] || !parseVersion(t)) continue;
                                             NSString *v = [t hasPrefix:@"v"] || [t hasPrefix:@"V"] ? [t substringFromIndex:1] : t;
                                             if (!best || compareVersions(v, best) == NSOrderedDescending) {
                                                 best = v;
                                                 j = r;
                                             }
                                         }
                                         if (!j && code == 200) code = 404; // no release at all
                                     }
                                     dispatch_async(dispatch_get_main_queue(), ^{
                                       busy = NO;
                                       [NSUserDefaults.standardUserDefaults setObject:NSDate.date forKey:kLastCheckKey];
                                       NSString *tag = [j isKindOfClass:NSDictionary.class] ? j[@"tag_name"] : nil;
                                       BOOL usable = [tag isKindOfClass:NSString.class] && parseVersion(tag); // MAJOR.MID.MINOR
                                       if (err || code != 200 || !usable) {
                                           NSString *why = err ? err.localizedDescription
                                                         : code == 404 || code == 200 ? @"No release found"
                                                                       : [NSString stringWithFormat:@"GitHub answered %ld", (long)code];
                                           setStatus([@"Check failed: " stringByAppendingString:why]);
                                           if (manual) [alert(@"Couldn't check for updates", why) runModal];
                                           return;
                                       }
                                       NSString *version = [tag hasPrefix:@"v"] || [tag hasPrefix:@"V"] ? [tag substringFromIndex:1] : tag;
                                       NSURL *zip = nil;
                                       for (NSDictionary *a in j[@"assets"]) {
                                           NSString *name = a[@"name"], *u = a[@"browser_download_url"];
                                           if ([name isKindOfClass:NSString.class] && [name.lowercaseString hasSuffix:@".zip"] &&
                                               [u isKindOfClass:NSString.class] && [u hasPrefix:@"https://github.com/"]) {
                                               zip = [NSURL URLWithString:u];
                                               break;
                                           }
                                       }
                                       NSString *notes = [j[@"body"] isKindOfClass:NSString.class] ? j[@"body"] : nil;
                                       found(version, [j[@"prerelease"] boolValue], zip, notes, manual);
                                     });
                                   }] resume];
}

static void failInstall(NSString *why) {
    busy = NO;
    setStatus([@"Update failed: " stringByAppendingString:why]);
    [alert(@"Update failed", why) runModal];
}

static int run(NSString *tool, NSArray *args) {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:tool];
    t.arguments = args;
    t.standardOutput = t.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![t launchAndReturnError:nil]) return -1;
    [t waitUntilExit];
    return t.terminationStatus;
}

// Download, unpack and check on a background queue; the swap happens after the app has quit.
static void install(void) {
    if (busy || !availableZip) return;
    NSString *appPath = NSBundle.mainBundle.bundlePath;
    NSString *parent = appPath.stringByDeletingLastPathComponent;
    if (![NSFileManager.defaultManager isWritableFileAtPath:parent]) {
        failInstall([NSString stringWithFormat:@"No permission to replace the app in “%@”. Move it to a folder you can "
                                               @"write to, or download the update yourself.", parent]);
        return;
    }
    busy = YES;
    setStatus([NSString stringWithFormat:@"Downloading %@…", available]);
    [[NSURLSession.sharedSession downloadTaskWithURL:availableZip
                                   completionHandler:^(NSURL *file, NSURLResponse *resp, NSError *err) {
                                     NSString *problem = nil, *newApp = nil;
                                     NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
                                     NSFileManager *fm = NSFileManager.defaultManager;
                                     if (err || [(NSHTTPURLResponse *)resp statusCode] != 200) {
                                         problem = err ? err.localizedDescription : @"Download failed";
                                     } else {
                                         [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                                         NSString *zip = [dir stringByAppendingPathComponent:@"update.zip"];
                                         [fm moveItemAtPath:file.path toPath:zip error:nil];
                                         NSString *out = [dir stringByAppendingPathComponent:@"app"];
                                         if (run(@"/usr/bin/ditto", @[ @"-x", @"-k", zip, out ]) != 0) problem = @"Couldn't unpack the download";
                                         for (NSString *f in [fm contentsOfDirectoryAtPath:out error:nil])
                                             if ([f.pathExtension isEqualToString:@"app"]) newApp = [out stringByAppendingPathComponent:f];
                                         NSBundle *b = newApp ? [NSBundle bundleWithPath:newApp] : nil;
                                         if (!problem && !b) problem = @"The download contains no app";
                                         else if (!problem && ![b.bundleIdentifier isEqualToString:NSBundle.mainBundle.bundleIdentifier])
                                             problem = @"The download is a different app";
                                         else if (!problem && run(@"/usr/bin/codesign", @[ @"--verify", @"--deep", newApp ]) != 0)
                                             problem = @"The app in the download is damaged (signature check failed)";
                                     }
                                     dispatch_async(dispatch_get_main_queue(), ^{
                                       if (problem) {
                                           failInstall(problem);
                                           return;
                                       }
                                       // Swap after quitting; if moving the new app fails, the old one goes back.
                                       NSString *script = [NSString stringWithFormat:
                                           @"while kill -0 %d 2>/dev/null; do sleep 0.2; done; "
                                           @"rm -rf \"$0.old\"; mv \"$0\" \"$0.old\" && "
                                           @"{ mv \"$1\" \"$0\" && rm -rf \"$0.old\" || mv \"$0.old\" \"$0\"; }; "
                                           @"rm -rf \"$2\"; open \"$0\"",
                                           NSProcessInfo.processInfo.processIdentifier];
                                       NSTask *t = [NSTask new];
                                       t.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
                                       t.arguments = @[ @"-c", script, appPath, newApp, dir ];
                                       if (![t launchAndReturnError:nil]) {
                                           failInstall(@"Couldn't start the installer");
                                           return;
                                       }
                                       setStatus(@"Installing – restarting…");
                                       [NSApp terminate:nil];
                                     });
                                   }] resume];
}

void mb_update_launch(void) {
    if ([autoMode() isEqualToString:@"off"]) return;
    // A little after launch, so it doesn't compete with the start (and the network is up).
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      check(NO);
    });
}

NSString *mb_update_available(void) { return available ? label(available, availableBeta) : nil; }
void mb_update_install(void) {
    if (available) found(available, availableBeta, availableZip, nil, YES);
}

// ---------- Advanced Settings → Updates ----------

@interface MBUpdateTarget : NSObject
@end
@implementation MBUpdateTarget
- (void)checkNow { check(YES); }
- (void)channelChosen:(NSSegmentedControl *)s {
    [NSUserDefaults.standardUserDefaults setBool:s.selectedSegment == 1 forKey:kBetaKey];
    available = nil; // found on the other channel
    status = nil;
    changed();
}
- (void)autoChosen:(NSSegmentedControl *)s {
    NSArray *modes = @[ @"off", @"ask", @"install" ];
    [NSUserDefaults.standardUserDefaults setObject:modes[(NSUInteger)MAX(0, s.selectedSegment)] forKey:kAutoKey];
}
@end
static MBUpdateTarget *target;

void mb_update_add_settings(SettingsSection section, SettingsRow row) {
    if (!target) target = [MBUpdateTarget new];
    section(@"Updates");
    NSButton *b = [NSButton buttonWithTitle:busy ? @"Checking…" : @"Check Now" target:target action:@selector(checkNow)];
    b.enabled = !busy;
    NSStackView *v = [NSStackView stackViewWithViews:@[ [NSTextField labelWithString:currentVersion()], b ]];
    v.spacing = 10;
    row(@"Version", v,
        [NSString stringWithFormat:@"Looks for a newer release on GitHub (github.com/%@). If there is one, you're "
                                   @"asked first; then the app downloads it, replaces itself and restarts.", kRepo]);
    NSSegmentedControl *channel = [NSSegmentedControl segmentedControlWithLabels:@[ @"Stable", @"Beta" ]
                                                                    trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                          target:target
                                                                          action:@selector(channelChosen:)];
    channel.controlSize = NSControlSizeSmall;
    channel.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    channel.selectedSegment = betaChannel() ? 1 : 0;
    row(@"Channel", channel,
        @"Stable: only finished releases. Beta: also pre-releases – new features earlier, but they may still have "
        @"bugs. Back on Stable, the next finished release replaces a beta.");
    NSString *mode = autoMode();
    NSSegmentedControl *seg = [NSSegmentedControl segmentedControlWithLabels:@[ @"Off", @"Ask", @"Install" ]
                                                                trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                      target:target
                                                                      action:@selector(autoChosen:)];
    seg.controlSize = NSControlSizeSmall;
    seg.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    seg.selectedSegment = [mode isEqualToString:@"install"] ? 2 : [mode isEqualToString:@"ask"] ? 1 : 0;
    row(@"At launch", seg,
        @"Check for updates every time the app starts. Ask: you decide whether to install. Install: installs and "
        @"restarts without asking. Off: only when you click Check Now.");
    NSDate *last = [NSUserDefaults.standardUserDefaults objectForKey:kLastCheckKey];
    NSString *s = status;
    if (!s && [last isKindOfClass:NSDate.class])
        s = [@"Last checked: " stringByAppendingString:[NSDateFormatter localizedStringFromDate:last
                                                                                       dateStyle:NSDateFormatterShortStyle
                                                                                       timeStyle:NSDateFormatterShortStyle]];
    if (s) {
        NSTextField *t = [NSTextField wrappingLabelWithString:s];
        t.textColor = [s hasPrefix:@"Check failed"] || [s hasPrefix:@"Update failed"] ? NSColor.systemRedColor : NSColor.secondaryLabelColor;
        t.preferredMaxLayoutWidth = 270;
        row(@"Status", t, nil);
    }
}
