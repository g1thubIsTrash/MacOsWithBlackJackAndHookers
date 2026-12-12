// Export and import of all settings (Advanced Settings → Backup).
//
// The file is a property list: {format, app, version, exported, settings}, where settings is the
// whole user-defaults domain of the app (modules, menu bar, dock, calendar, timers, notes servers,
// positions of the menu bar icons …). Passwords are in the keychain and not part of it.
// Import replaces all settings and restarts the app, so every module reads them fresh.
#import "modules.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString *domain(void) { return NSBundle.mainBundle.bundleIdentifier ?: @"local.topbar"; }

static void message(NSString *title, NSString *text) {
    NSAlert *a = [NSAlert new];
    a.messageText = title;
    a.informativeText = text ?: @"";
    [a runModal];
}

@interface MBBackupTarget : NSObject
@end
@implementation MBBackupTarget

- (void)export {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d synchronize];
    NSDictionary *settings = [d persistentDomainForName:domain()] ?: @{};
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"yyyy-MM-dd";
    NSSavePanel *p = [NSSavePanel savePanel];
    p.nameFieldStringValue = [NSString stringWithFormat:@"MacOsWithBlackjackAndHookers Settings %@.plist", [f stringFromDate:NSDate.date]];
    p.allowedContentTypes = @[ UTTypePropertyList ];
    [NSApp activateIgnoringOtherApps:YES];
    if ([p runModal] != NSModalResponseOK) return;
    NSDictionary *file = @{
        @"format" : @1,
        @"app" : domain(),
        @"version" : [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"",
        @"exported" : NSDate.date,
        @"settings" : settings,
    };
    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:file format:NSPropertyListXMLFormat_v1_0 options:0 error:&err];
    if (!data || ![data writeToURL:p.URL options:NSDataWritingAtomic error:&err])
        message(@"Export failed", err.localizedDescription);
}

- (void)import {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.allowedContentTypes = @[ UTTypePropertyList ];
    p.allowsMultipleSelection = NO;
    [NSApp activateIgnoringOtherApps:YES];
    if ([p runModal] != NSModalResponseOK) return;
    NSData *data = [NSData dataWithContentsOfURL:p.URL];
    NSDictionary *file = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
    NSDictionary *settings = [file isKindOfClass:NSDictionary.class] ? file[@"settings"] : nil;
    if (![settings isKindOfClass:NSDictionary.class] || ![file[@"app"] isEqual:domain()]) {
        message(@"Import failed", @"The file is not a settings export of this app.");
        return;
    }
    NSAlert *a = [NSAlert new];
    a.messageText = @"Replace all settings?";
    NSDate *when = [file[@"exported"] isKindOfClass:NSDate.class] ? file[@"exported"] : nil;
    a.informativeText = [NSString stringWithFormat:@"The settings from %@ (version %@) replace the current ones, then the app "
                                                   @"restarts. Passwords stay as they are – they're in the keychain.",
                                                   when ? [NSDateFormatter localizedStringFromDate:when
                                                                                         dateStyle:NSDateFormatterMediumStyle
                                                                                         timeStyle:NSDateFormatterShortStyle]
                                                        : @"the file",
                                                   file[@"version"] ?: @"?"];
    [a addButtonWithTitle:@"Import and Restart"];
    [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setPersistentDomain:settings forName:domain()];
    [d synchronize];
    mb_restart();
}
@end

static MBBackupTarget *target;

void mb_backup_add_settings(SettingsSection section, SettingsRow row) {
    if (!target) target = [MBBackupTarget new];
    section(@"Backup");
    row(@"Settings", [NSButton buttonWithTitle:@"Export…" target:target action:@selector(export)],
        @"Saves all settings of the app to a file – modules, menu bar, dock, calendar, timers, notes servers and the "
        @"order of the menu bar icons. Passwords are not included (they're in the keychain)");
    row(@"", [NSButton buttonWithTitle:@"Import…" target:target action:@selector(import)],
        @"Replaces all settings with those from an exported file and restarts the app");
}
