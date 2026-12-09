// Global shortcuts for the modules (Carbon hot keys: no polling, cost nothing while idle) and the
// "Record Shortcut…" control for Advanced Settings. Setting: combo:<keyCode>:<NSEventModifierFlags>:<display>.
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import "modules.h"

@interface MBHotKey : NSObject
@property(copy) NSString *key;
@property(copy) dispatch_block_t action;
@property UInt32 ident;
@property EventHotKeyRef ref;
@end
@implementation MBHotKey
@end

static NSMutableArray<MBHotKey *> *hotKeys;
static EventHandlerRef handler;
static id recordMonitor;
static NSString *recordingKey;
static const OSType kSignature = 'tbhk';

static OSStatus pressed(EventHandlerCallRef ref, EventRef e, void *ctx) {
    EventHotKeyID hid;
    if (GetEventParameter(e, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof hid, NULL, &hid) != noErr ||
        hid.signature != kSignature)
        return eventNotHandledErr; // another module's hot key (dock)
    for (MBHotKey *h in hotKeys)
        if (h.ident == hid.id) {
            dispatch_block_t a = h.action;
            dispatch_async(dispatch_get_main_queue(), a);
            return noErr;
        }
    return eventNotHandledErr;
}

static NSArray<NSString *> *combo(NSString *key) {
    NSArray<NSString *> *parts = [[NSUserDefaults.standardUserDefaults stringForKey:key] componentsSeparatedByString:@":"];
    return parts.count >= 4 && [parts[0] isEqualToString:@"combo"] ? parts : nil;
}

static void apply(MBHotKey *h) {
    if (h.ref) UnregisterEventHotKey(h.ref);
    h.ref = NULL;
    NSArray<NSString *> *parts = combo(h.key);
    if (!parts) return;
    NSEventModifierFlags f = (NSEventModifierFlags)parts[2].longLongValue;
    UInt32 mods = ((f & NSEventModifierFlagCommand) ? cmdKey : 0) | ((f & NSEventModifierFlagOption) ? optionKey : 0) |
                  ((f & NSEventModifierFlagControl) ? controlKey : 0) | ((f & NSEventModifierFlagShift) ? shiftKey : 0);
    EventHotKeyID hid = {kSignature, h.ident};
    EventHotKeyRef ref = NULL;
    RegisterEventHotKey((UInt32)parts[1].intValue, mods, hid, GetApplicationEventTarget(), 0, &ref);
    h.ref = ref;
}

void mb_hotkey_register(NSString *key, dispatch_block_t action) {
    if (!hotKeys) {
        hotKeys = [NSMutableArray array];
        EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
        InstallApplicationEventHandler(pressed, 1, &spec, NULL, &handler);
    }
    MBHotKey *h = [MBHotKey new];
    h.key = key;
    h.action = action;
    h.ident = (UInt32)hotKeys.count + 1;
    [hotKeys addObject:h];
    apply(h);
}

static void changed(NSString *key) {
    for (MBHotKey *h in hotKeys)
        if ([h.key isEqualToString:key]) apply(h);
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
}

static NSString *keyName(NSEvent *e) {
    switch (e.keyCode) {
    case 49: return @"Space";
    case 36: return @"↩";
    case 48: return @"⇥";
    case 51: return @"⌫";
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

static void stopRecording(void) {
    if (recordMonitor) [NSEvent removeMonitor:recordMonitor];
    recordMonitor = nil;
    NSString *key = recordingKey;
    recordingKey = nil;
    changed(key);
}

// While recording: the next key combination with ⌘, ⌥ or ⌃ (Esc or a click cancels).
static BOOL recordEvent(NSEvent *e) {
    if (e.type == NSEventTypeLeftMouseDown) {
        stopRecording();
        return NO;
    }
    NSEventModifierFlags f = e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                                NSEventModifierFlagControl | NSEventModifierFlagShift);
    if (e.keyCode == 53 && !f) {
        stopRecording();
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
    NSString *value = [NSString stringWithFormat:@"combo:%u:%lu:%@", e.keyCode, (unsigned long)f, display];
    // One combination, one action: take it away from another module's shortcut.
    for (MBHotKey *h in hotKeys)
        if (![h.key isEqualToString:recordingKey] && [combo(h.key)[1] isEqualToString:@(e.keyCode).stringValue] &&
            [combo(h.key)[2] isEqualToString:@((unsigned long)f).stringValue]) {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:h.key];
            apply(h);
        }
    [NSUserDefaults.standardUserDefaults setObject:value forKey:recordingKey];
    stopRecording();
    return YES;
}

@interface MBHotKeyTarget : NSObject
@end
@implementation MBHotKeyTarget
- (void)record:(NSButton *)b {
    if (recordMonitor) stopRecording();
    recordingKey = b.identifier;
    recordMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskLeftMouseDown
                                                          handler:^NSEvent *(NSEvent *e) { return recordEvent(e) ? nil : e; }];
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil]; // "Type a shortcut…"
}
- (void)clear:(NSButton *)b {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:b.identifier];
    changed(b.identifier);
}
@end

NSView *mb_hotkey_control(NSString *key) {
    static MBHotKeyTarget *target;
    if (!target) target = [MBHotKeyTarget new];
    NSString *display = combo(key)[3];
    BOOL recording = [recordingKey isEqualToString:key];
    NSButton *rec = [NSButton buttonWithTitle:recording ? @"Type a shortcut… (Esc cancels)" : display ?: @"Record Shortcut…"
                                       target:target
                                       action:@selector(record:)];
    rec.identifier = key;
    NSButton *clear = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"xmark.circle.fill" accessibilityDescription:@"Clear"]
                                         target:target
                                         action:@selector(clear:)];
    clear.identifier = key;
    clear.bordered = NO;
    clear.toolTip = @"No shortcut";
    clear.hidden = display == nil;
    NSStackView *s = [NSStackView stackViewWithViews:@[ rec, clear ]];
    s.spacing = 4;
    return s;
}
