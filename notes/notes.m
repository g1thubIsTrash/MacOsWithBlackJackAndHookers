// Notes in the menu bar: icon → popover with the list on the left and the editor on the right.
// The first line of a note is its title (and file name). Saving happens shortly after typing;
// files and WebDAV sync are in Go (store.go).
#import <Cocoa/Cocoa.h>
#import <Security/Security.h>
#import "notes.h"
#import "../macapp/modules.h"
#import "_cgo_export.h"

static NSString *const kURLKey = @"notes.url";
static NSString *const kUserKey = @"notes.user";
static NSString *const kKeychainService = @"local.topbar.notes";

// ---------- Keychain ----------

static NSDictionary *keychainQuery(NSString *user) {
    return @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : kKeychainService,
        (__bridge id)kSecAttrAccount : user ?: @"",
    };
}

static NSString *keychainPassword(NSString *user) {
    NSMutableDictionary *q = [keychainQuery(user) mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef data = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &data) != errSecSuccess || !data) return nil;
    return [[NSString alloc] initWithData:CFBridgingRelease(data) encoding:NSUTF8StringEncoding];
}

static void keychainSetPassword(NSString *user, NSString *pass) {
    NSDictionary *q = keychainQuery(user);
    SecItemDelete((__bridge CFDictionaryRef)q);
    if (!pass.length) return;
    NSMutableDictionary *add = [q mutableCopy];
    add[(__bridge id)kSecValueData] = [pass dataUsingEncoding:NSUTF8StringEncoding];
    add[(__bridge id)kSecAttrLabel] = @"MacOsWithBlackjackAndHookers – Notes (WebDAV)";
    SecItemAdd((__bridge CFDictionaryRef)add, NULL);
}

// Takes a malloc'd C string from Go.
static NSString *take(char *s) {
    if (!s) return nil;
    NSString *r = @(s);
    free(s);
    return r;
}

static void configureSync(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *url = [d stringForKey:kURLKey], *user = [d stringForKey:kUserKey];
    NSString *pass = url.length ? keychainPassword(user) : nil;
    if (!url.length || !pass.length) url = @"";
    notesConfigure((char *)url.UTF8String, (char *)(user ?: @"").UTF8String, (char *)(pass ?: @"").UTF8String);
}

// ---------- Controller ----------

@interface NTController : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate, NSPopoverDelegate>
@end

static NTController *controller;

@implementation NTController {
    NSStatusItem *_item;
    NSPopover *_popover;
    NSTableView *_table;
    NSTextView *_text;
    NSTextField *_status;
    NSButton *_delete;
    NSArray<NSDictionary *> *_notes;
    NSString *_current; // file name of the open note
    NSTimer *_saveTimer;  // pending save after typing
    NSTimer *_disarm;     // “Delete?” confirmation runs out
    NSDateFormatter *_time, *_date;
}

- (instancetype)init {
    self = [super init];
    // First launch: place it next to the date, not on the far left (= hidden part of the menu bar).
    NSString *posKey = @"NSStatusItem Preferred Position tbx.notes";
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (![d objectForKey:posKey]) {
        double date = [d doubleForKey:@"NSStatusItem Preferred Position tbx.date"];
        [d setDouble:(date > 0 ? date : 100) + 34 forKey:posKey];
    }
    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    _item.autosaveName = @"tbx.notes";
    _item.button.image = [NSImage imageWithSystemSymbolName:@"note.text" accessibilityDescription:@"Notes"];
    _item.button.image.template = YES;
    _item.button.toolTip = @"Notes · Right-click: Settings";
    _item.button.target = self;
    _item.button.action = @selector(clicked:);
    [_item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    _time = [NSDateFormatter new];
    _time.timeStyle = NSDateFormatterShortStyle;
    _date = [NSDateFormatter new];
    _date.dateStyle = NSDateFormatterShortStyle;
    configureSync();
    return self;
}

- (void)clicked:(NSStatusBarButton *)sender {
    NSEvent *e = NSApp.currentEvent;
    if (e.type == NSEventTypeRightMouseUp || (e.modifierFlags & NSEventModifierFlagControl)) {
        [_popover close];
        NSMenu *m = mb_settings_menu();
        [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, NSHeight(sender.bounds) + 4) inView:sender];
        return;
    }
    if (_popover.shown) [_popover close];
    else [self show];
}

// ---------- Popover ----------

- (void)buildPopover {
    const CGFloat W = 620, H = 420, L = 210, bar = 30;
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];

    _table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"note"];
    col.width = L - 4;
    [_table addTableColumn:col];
    _table.headerView = nil;
    _table.rowHeight = 42;
    _table.style = NSTableViewStyleSourceList;
    _table.dataSource = self;
    _table.delegate = self;
    NSScrollView *ls = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, bar, L, H - bar)];
    ls.documentView = _table;
    ls.hasVerticalScroller = YES;
    ls.drawsBackground = NO;
    [root addSubview:ls];

    NSButton *add = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"square.and.pencil" accessibilityDescription:@"New note"]
                                       target:self
                                       action:@selector(addNote)];
    add.bordered = NO;
    add.toolTip = @"New note (⌘N)";
    add.keyEquivalent = @"n";
    add.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    add.frame = NSMakeRect(8, 5, 22, 20);
    [root addSubview:add];
    _delete = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"trash" accessibilityDescription:@"Delete note"]
                                 target:self
                                 action:@selector(deleteNote)];
    _delete.bordered = NO;
    _delete.toolTip = @"Delete note (click twice)";
    _delete.frame = NSMakeRect(34, 5, 22, 20);
    [root addSubview:_delete];
    _status = [NSTextField labelWithString:@""];
    _status.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _status.textColor = NSColor.secondaryLabelColor;
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    _status.frame = NSMakeRect(62, 7, L - 66, 16);
    [root addSubview:_status];

    NSBox *line = [[NSBox alloc] initWithFrame:NSMakeRect(L, 0, 1, H)];
    line.boxType = NSBoxSeparator;
    [root addSubview:line];

    NSScrollView *ts = [[NSScrollView alloc] initWithFrame:NSMakeRect(L + 1, 0, W - L - 1, H)];
    ts.hasVerticalScroller = YES;
    ts.drawsBackground = NO;
    _text = [[NSTextView alloc] initWithFrame:ts.bounds];
    _text.autoresizingMask = NSViewWidthSizable;
    _text.richText = NO;
    _text.allowsUndo = YES;
    _text.font = [NSFont systemFontOfSize:13];
    _text.textContainerInset = NSMakeSize(10, 12);
    _text.drawsBackground = NO;
    _text.automaticQuoteSubstitutionEnabled = NO;
    _text.automaticDashSubstitutionEnabled = NO;
    _text.delegate = self;
    ts.documentView = _text;
    [root addSubview:ts];

    NSViewController *vc = [NSViewController new];
    vc.view = root;
    _popover = [NSPopover new];
    _popover.contentViewController = vc;
    _popover.contentSize = root.frame.size;
    _popover.behavior = NSPopoverBehaviorTransient;
    _popover.delegate = self;
}

- (void)show {
    if (!_popover) [self buildPopover];
    notesSync();
    [self reloadList];
    if (!_current && _notes.count) [self open:_notes[0][@"file"]];
    else if (!_current) [self addNote];
    [NSApp activateIgnoringOtherApps:YES];
    [_popover showRelativeToRect:_item.button.bounds ofView:_item.button preferredEdge:NSRectEdgeMinY];
    [_popover.contentViewController.view.window makeFirstResponder:_text];
}

- (void)popoverDidClose:(NSNotification *)n { [self saveNow]; }

// ---------- List ----------

- (void)reloadList {
    NSData *json = [take(notesList()) dataUsingEncoding:NSUTF8StringEncoding];
    NSArray *a = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
    _notes = [a isKindOfClass:NSArray.class] ? a : @[];
    BOOL found = NO;
    for (NSDictionary *n in _notes) found |= [n[@"file"] isEqualToString:_current];
    if (!found) _current = nil;
    [_table reloadData];
    [self selectCurrent];
    NSString *st = take(notesStatus());
    _status.stringValue = st.length ? [@"⚠︎ " stringByAppendingString:st] : @"";
    _status.toolTip = st;
}

- (void)selectCurrent {
    for (NSUInteger i = 0; i < _notes.count; i++)
        if ([_notes[i][@"file"] isEqualToString:_current]) {
            [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
            [_table scrollRowToVisible:(NSInteger)i];
            return;
        }
    [_table deselectAll:nil];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)_notes.count; }

- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)c row:(NSInteger)row {
    NSTableCellView *v = [t makeViewWithIdentifier:@"cell" owner:self];
    if (!v) {
        v = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, c.width, 42)];
        v.identifier = @"cell";
        NSTextField *title = [NSTextField labelWithString:@""];
        title.font = [NSFont boldSystemFontOfSize:12];
        title.lineBreakMode = NSLineBreakByTruncatingTail;
        title.frame = NSMakeRect(4, 21, c.width - 8, 16);
        title.autoresizingMask = NSViewWidthSizable;
        NSTextField *sub = [NSTextField labelWithString:@""];
        sub.font = [NSFont systemFontOfSize:11];
        sub.textColor = NSColor.secondaryLabelColor;
        sub.lineBreakMode = NSLineBreakByTruncatingTail;
        sub.frame = NSMakeRect(4, 4, c.width - 8, 15);
        sub.autoresizingMask = NSViewWidthSizable;
        [v addSubview:title];
        [v addSubview:sub];
        v.textField = title;
        sub.tag = 2;
    }
    NSDictionary *n = _notes[row];
    v.textField.stringValue = n[@"title"] ?: @"";
    NSDate *mod = [NSDate dateWithTimeIntervalSince1970:[n[@"mod"] doubleValue]];
    NSString *when = [NSCalendar.currentCalendar isDateInToday:mod] ? [_time stringFromDate:mod] : [_date stringFromDate:mod];
    NSString *preview = n[@"preview"];
    [(NSTextField *)[v viewWithTag:2] setStringValue:preview.length ? [NSString stringWithFormat:@"%@  %@", when, preview] : when];
    return v;
}

- (void)tableViewSelectionDidChange:(NSNotification *)n {
    NSInteger row = _table.selectedRow;
    if (row < 0 || row >= (NSInteger)_notes.count) return;
    NSString *file = _notes[row][@"file"];
    if (![file isEqualToString:_current]) [self open:file];
}

// ---------- Editing ----------

- (void)open:(NSString *)file {
    [self saveNow];
    _current = file;
    NSString *t = take(notesRead((char *)file.UTF8String));
    _text.string = t ?: @"";
    _text.selectedRange = NSMakeRange(0, 0);
    [_text.undoManager removeAllActions];
    [self selectCurrent];
}

- (void)textDidChange:(NSNotification *)n {
    [_saveTimer invalidate];
    _saveTimer = [NSTimer scheduledTimerWithTimeInterval:0.6 target:self selector:@selector(saveNow) userInfo:nil repeats:NO];
}

- (void)saveNow {
    if (!_saveTimer) return;
    [_saveTimer invalidate];
    _saveTimer = nil;
    if (!_current) return;
    NSString *name = take(notesWrite((char *)_current.UTF8String, (char *)_text.string.UTF8String));
    if (!name) {
        _status.stringValue = @"⚠︎ Could not save";
        return;
    }
    _current = name;
    [self reloadList]; // title, order and preview
}

- (void)addNote {
    [self saveNow];
    NSString *name = take(notesCreate());
    if (!name) return;
    [self reloadList];
    [self open:name];
    _text.selectedRange = NSMakeRange(0, [_text.string rangeOfString:@"\n"].location); // title selected: type to replace
    [_text.window makeFirstResponder:_text];
}

// First click arms, second click (within 3 s) deletes – no dialog that would close the popover.
- (void)deleteNote {
    if (!_current) return;
    if (!_disarm) {
        _delete.contentTintColor = NSColor.systemRedColor;
        _status.stringValue = @"Click again to delete";
        _disarm = [NSTimer scheduledTimerWithTimeInterval:3 repeats:NO block:^(NSTimer *t) {
          self->_disarm = nil;
          self->_delete.contentTintColor = nil;
          [self reloadList];
        }];
        return;
    }
    [_disarm invalidate];
    _disarm = nil;
    _delete.contentTintColor = nil;
    [_saveTimer invalidate];
    _saveTimer = nil;
    NSInteger row = _table.selectedRow;
    notesDelete((char *)_current.UTF8String);
    _current = nil;
    [self reloadList];
    if (_notes.count) [self open:_notes[MIN(MAX(row, 0), (NSInteger)_notes.count - 1)][@"file"]];
    else _text.string = @"";
}

// Go changed something (sync): refresh the list, and the open note if it isn't being edited.
- (void)changed {
    if (!_popover.shown) return;
    [self reloadList];
    if (_current && !_saveTimer) {
        NSString *t = take(notesRead((char *)_current.UTF8String));
        if (t && ![t isEqualToString:_text.string]) {
            NSRange sel = _text.selectedRange;
            _text.string = t;
            _text.selectedRange = NSMakeRange(MIN(sel.location, t.length), 0);
        }
    } else if (!_current && _notes.count) {
        [self open:_notes[0][@"file"]];
    }
}

// ---------- Settings: WebDAV ----------

- (void)connect {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *url = [d stringForKey:kURLKey], *user = [d stringForKey:kUserKey];
    NSAlert *a = [NSAlert new];
    a.messageText = @"Sync Notes via WebDAV";
    a.informativeText = @"Nextcloud: the server address is enough – the notes then go to the “Notes” folder, the same "
                        @"one the Nextcloud Notes app uses. Other servers: the full URL of a WebDAV folder.\n"
                        @"Tip: use an app password (Nextcloud → Settings → Security).";
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 340, 88)];
    NSArray *labels = @[ @"Server", @"User", @"Password" ];
    NSMutableArray<NSTextField *> *fields = [NSMutableArray array];
    for (NSUInteger i = 0; i < 3; i++) {
        CGFloat y = 64 - i * 30;
        NSTextField *l = [NSTextField labelWithString:labels[i]];
        l.alignment = NSTextAlignmentRight;
        l.frame = NSMakeRect(0, y + 3, 70, 17);
        [v addSubview:l];
        NSTextField *f = i == 2 ? [NSSecureTextField new] : [NSTextField new];
        f.frame = NSMakeRect(78, y, 262, 22);
        [v addSubview:f];
        [fields addObject:f];
    }
    fields[0].placeholderString = @"https://cloud.example.com";
    fields[0].stringValue = url ?: @"";
    fields[1].stringValue = user ?: @"";
    fields[2].stringValue = (url.length ? keychainPassword(user) : nil) ?: @"";
    fields[0].nextKeyView = fields[1];
    fields[1].nextKeyView = fields[2];
    a.accessoryView = v;
    [a addButtonWithTitle:@"Connect"];
    [a addButtonWithTitle:@"Cancel"];
    if (url.length) [a addButtonWithTitle:@"Disconnect"];
    [NSApp activateIgnoringOtherApps:YES];
    [a layout];
    a.window.initialFirstResponder = fields[0];
    NSModalResponse r = [a runModal];
    if (r == NSAlertSecondButtonReturn) return;
    if (r == NSAlertThirdButtonReturn) { // local notes stay
        keychainSetPassword(user, nil);
        [d removeObjectForKey:kURLKey];
        [d removeObjectForKey:kUserKey];
    } else {
        NSString *u = [fields[0].stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSString *n = [fields[1].stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!u.length || !n.length || !fields[2].stringValue.length) {
            NSBeep();
            return;
        }
        if (user.length && ![user isEqualToString:n]) keychainSetPassword(user, nil);
        [d setObject:u forKey:kURLKey];
        [d setObject:n forKey:kUserKey];
        keychainSetPassword(n, fields[2].stringValue);
    }
    configureSync();
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
}

- (NSString *)connectTitle {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *url = [d stringForKey:kURLKey];
    if (!url.length) return @"Connect…";
    NSString *host = [NSURL URLWithString:[url containsString:@"://"] ? url : [@"https://" stringByAppendingString:url]].host ?: url;
    return [NSString stringWithFormat:@"%@@%@ – Edit…", [d stringForKey:kUserKey] ?: @"", host];
}
@end

void notes_start(void) {
    if (!module_enabled(kModuleNotesKey) || controller) return;
    controller = [NTController new];
}

void notes_did_change(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [controller changed]; });
}

void notes_add_settings(SettingsSection section, SettingsRow row) {
    if (!controller) return;
    section(@"Notes");
    NSButton *b = [NSButton buttonWithTitle:[controller connectTitle] target:controller action:@selector(connect)];
    row(@"WebDAV sync", b, @"Sync the notes with a WebDAV folder (Nextcloud …). Without it they stay on this Mac.");
    NSString *st = take(notesStatus());
    if (st.length) {
        NSTextField *t = [NSTextField wrappingLabelWithString:st];
        t.preferredMaxLayoutWidth = 280;
        t.textColor = NSColor.systemRedColor;
        row(@"Status", t, st);
    }
}
