// Notes in the menu bar: scroll icon → popover with the folder tree on the left and the editor on
// the right. The first line of a note is its title (and file name). A note can be a to-do list
// (Markdown checkboxes), edited like in Google Keep. Saving happens shortly after typing; files,
// folders and the WebDAV sync are in Go (store.go). Several servers can be set up, one is active.
#import <Cocoa/Cocoa.h>
#import <Security/Security.h>
#import "notes.h"
#import "../macapp/modules.h"
#import "_cgo_export.h"

static NSString *const kAccountsKey = @"notes.accounts"; // [{id, name, url, user}]
static NSString *const kActiveKey = @"notes.active";     // account id, "local" = on this Mac
static NSString *const kLocalID = @"local";
static NSString *const kKeychainService = @"local.topbar.notes";
static NSPasteboardType const kNotePathType = @"local.topbar.notes.path";

// ---------- Keychain (account = account id) ----------

static NSDictionary *keychainQuery(NSString *account) {
    return @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : kKeychainService,
        (__bridge id)kSecAttrAccount : account ?: @"",
    };
}

static NSString *keychainPassword(NSString *account) {
    NSMutableDictionary *q = [keychainQuery(account) mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef data = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &data) != errSecSuccess || !data) return nil;
    return [[NSString alloc] initWithData:CFBridgingRelease(data) encoding:NSUTF8StringEncoding];
}

static void keychainSetPassword(NSString *account, NSString *pass) {
    NSDictionary *q = keychainQuery(account);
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

static const char *cs(NSString *s) { return (s ?: @"").UTF8String; }

// ---------- Accounts ----------

static NSArray<NSDictionary *> *accounts(void) {
    NSArray *a = [NSUserDefaults.standardUserDefaults arrayForKey:kAccountsKey];
    return [a isKindOfClass:NSArray.class] ? a : @[];
}

static NSDictionary *accountWithID(NSString *aid) {
    for (NSDictionary *a in accounts())
        if ([a[@"id"] isEqualToString:aid]) return a;
    return nil;
}

static NSString *activeID(void) {
    NSString *aid = [NSUserDefaults.standardUserDefaults stringForKey:kActiveKey];
    return accountWithID(aid) ? aid : kLocalID;
}

static NSString *hostOf(NSString *url) {
    return [NSURL URLWithString:[url containsString:@"://"] ? url : [@"https://" stringByAppendingString:url]].host ?: url;
}

static NSString *newID(void) {
    return [[NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] substringToIndex:12].lowercaseString;
}

// Once: the old single-server settings (notes.url/notes.user, password under the user name)
// become the first account; loose note files move into its folder (or into “On this Mac”).
static void migrateOldSettings(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([d boolForKey:@"notes.migrated"]) return;
    NSString *url = [d stringForKey:@"notes.url"], *user = [d stringForKey:@"notes.user"];
    NSString *target = kLocalID;
    if (url.length && user.length) {
        target = newID();
        [d setObject:@[ @{@"id" : target, @"name" : hostOf(url), @"url" : url, @"user" : user} ] forKey:kAccountsKey];
        [d setObject:target forKey:kActiveKey];
        keychainSetPassword(target, keychainPassword(user));
        keychainSetPassword(user, nil);
    }
    notesMigrate((char *)cs(target));
    [d removeObjectForKey:@"notes.url"];
    [d removeObjectForKey:@"notes.user"];
    [d setBool:YES forKey:@"notes.migrated"];
}

static void configureSync(void) {
    NSString *aid = activeID();
    NSDictionary *a = accountWithID(aid);
    NSString *pass = a ? keychainPassword(aid) : nil;
    NSString *url = pass.length ? a[@"url"] : @"";
    notesConfigure((char *)cs(aid), (char *)cs(url), (char *)cs(a[@"user"]), (char *)cs(pass));
}

// ---------- Checklists (Markdown “- [ ] item” / “- [x] item”) ----------

@interface NTItem : NSObject
@property(copy) NSString *text;
@property BOOL done;
@end
@implementation NTItem
@end

static NSRegularExpression *checkRE(void) {
    static NSRegularExpression *re;
    if (!re) re = [NSRegularExpression regularExpressionWithPattern:@"^\\s*[-*] \\[([ xX])\\](?: |$)(.*)$" options:0 error:nil];
    return re;
}

// Parses a checklist note: title = first line, every non-empty line after it a checkbox line.
// NO if it's a text note.
static BOOL parseChecklist(NSString *text, NSString **title, NSMutableArray<NTItem *> *items) {
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *l = lines[i];
        if (![l stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length) continue;
        NSTextCheckingResult *m = [checkRE() firstMatchInString:l options:0 range:NSMakeRange(0, l.length)];
        if (!m) return NO;
        NTItem *it = [NTItem new];
        it.done = ![[l substringWithRange:[m rangeAtIndex:1]] isEqualToString:@" "];
        it.text = [l substringWithRange:[m rangeAtIndex:2]];
        [items addObject:it];
    }
    if (title) *title = lines.firstObject ?: @"";
    return items.count > 0;
}

static NSString *serializeChecklist(NSString *title, NSArray<NTItem *> *items) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@\n", title];
    for (NTItem *it in items) [s appendFormat:@"- [%@] %@\n", it.done ? @"x" : @" ", it.text];
    return s;
}

// Body lines of a text note become unchecked items (bullets removed).
static NSString *textToChecklist(NSString *text) {
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSMutableArray *items = [NSMutableArray array];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *l = [lines[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!l.length) continue;
        for (NSString *p in @[ @"- ", @"* ", @"• " ])
            if ([l hasPrefix:p]) l = [l substringFromIndex:p.length];
        NTItem *it = [NTItem new];
        it.text = l;
        [items addObject:it];
    }
    if (!items.count) [items addObject:[NTItem new]];
    for (NTItem *it in items) if (!it.text) it.text = @"";
    return serializeChecklist(lines.firstObject ?: @"", items);
}

static NSString *checklistToText(NSString *text) {
    NSString *title;
    NSMutableArray<NTItem *> *items = [NSMutableArray array];
    if (!parseChecklist(text, &title, items)) return text;
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@\n", title];
    for (NTItem *it in items) [s appendFormat:@"%@\n", it.text];
    return s;
}

// ---------- Checklist editor ----------

@interface NTFlipped : NSView
@end
@implementation NTFlipped
- (BOOL)isFlipped { return YES; }
@end

@interface NTChecklistView : NSView <NSTextFieldDelegate>
@property(copy) void (^onChange)(void);
- (void)setNoteText:(NSString *)text;
- (NSString *)noteText;
- (void)focusTitle;
@end

@implementation NTChecklistView {
    NSStackView *_stack;
    NSString *_title;
    NSMutableArray<NTItem *> *_items;
    NSMutableDictionary<NSNumber *, NSTextField *> *_fields; // item index → field (-1 = title)
    BOOL _showChecked;
}

- (instancetype)initWithFrame:(NSRect)f {
    self = [super initWithFrame:f];
    _items = [NSMutableArray array];
    _fields = [NSMutableDictionary dictionary];
    _showChecked = YES;
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:self.bounds];
    sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    sv.hasVerticalScroller = YES;
    sv.drawsBackground = NO;
    NTFlipped *doc = [NTFlipped new];
    doc.translatesAutoresizingMaskIntoConstraints = NO;
    sv.documentView = doc;
    _stack = [NSStackView new];
    _stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _stack.alignment = NSLayoutAttributeLeading;
    _stack.spacing = 2;
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    [doc addSubview:_stack];
    [NSLayoutConstraint activateConstraints:@[
        [doc.widthAnchor constraintEqualToAnchor:sv.contentView.widthAnchor],
        [doc.topAnchor constraintEqualToAnchor:sv.contentView.topAnchor],
        [doc.leadingAnchor constraintEqualToAnchor:sv.contentView.leadingAnchor],
        [_stack.topAnchor constraintEqualToAnchor:doc.topAnchor constant:12],
        [_stack.leadingAnchor constraintEqualToAnchor:doc.leadingAnchor constant:12],
        [_stack.trailingAnchor constraintEqualToAnchor:doc.trailingAnchor constant:-12],
        [_stack.bottomAnchor constraintEqualToAnchor:doc.bottomAnchor constant:-12],
    ]];
    [self addSubview:sv];
    return self;
}

- (void)setNoteText:(NSString *)text {
    NSString *title = @"";
    [_items removeAllObjects];
    parseChecklist(text, &title, _items);
    _title = title;
    [self rebuild];
}

- (NSString *)noteText { return serializeChecklist(_title ?: @"", _items); }

- (NSTextField *)field:(NSString *)value tag:(NSInteger)tag font:(NSFont *)font {
    NSTextField *f = [NSTextField textFieldWithString:value ?: @""];
    f.bordered = NO;
    f.bezeled = NO;
    f.drawsBackground = NO;
    f.focusRingType = NSFocusRingTypeNone;
    f.font = font;
    f.tag = tag;
    f.delegate = self;
    f.lineBreakMode = NSLineBreakByWordWrapping;
    f.usesSingleLineMode = NO;
    f.cell.wraps = YES;
    f.cell.scrollable = NO;
    _fields[@(tag)] = f;
    return f;
}

- (void)addFull:(NSView *)v {
    [_stack addArrangedSubview:v];
    [v.widthAnchor constraintEqualToAnchor:_stack.widthAnchor].active = YES;
}

- (NSView *)rowFor:(NSUInteger)i {
    NTItem *it = _items[i];
    NSButton *cb = [NSButton checkboxWithTitle:@"" target:self action:@selector(toggle:)];
    cb.tag = (NSInteger)i;
    cb.state = it.done ? NSControlStateValueOn : NSControlStateValueOff;
    NSTextField *f = [self field:it.text tag:(NSInteger)i font:[NSFont systemFontOfSize:13]];
    if (it.done) {
        f.textColor = NSColor.tertiaryLabelColor;
        f.attributedStringValue = [[NSAttributedString alloc]
            initWithString:it.text ?: @""
                attributes:@{NSStrikethroughStyleAttributeName : @(NSUnderlineStyleSingle),
                             NSForegroundColorAttributeName : NSColor.tertiaryLabelColor,
                             NSFontAttributeName : [NSFont systemFontOfSize:13]}];
    }
    f.placeholderString = @"List item";
    [f setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [f setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *row = [NSStackView stackViewWithViews:@[ cb, f ]];
    row.alignment = NSLayoutAttributeFirstBaseline;
    row.spacing = 4;
    return row;
}

- (void)rebuild {
    for (NSView *v in _stack.arrangedSubviews.copy) [v removeFromSuperview];
    [_fields removeAllObjects];
    NSTextField *title = [self field:_title tag:-1 font:[NSFont boldSystemFontOfSize:16]];
    title.placeholderString = @"Title";
    [self addFull:title];
    [_stack setCustomSpacing:10 afterView:title];
    NSUInteger checked = 0;
    for (NSUInteger i = 0; i < _items.count; i++) {
        if (_items[i].done) checked++;
        else [self addFull:[self rowFor:i]];
    }
    NSButton *add = [NSButton buttonWithTitle:@"+ List item" target:self action:@selector(addItem)];
    add.bordered = NO;
    add.contentTintColor = NSColor.secondaryLabelColor;
    [_stack addArrangedSubview:add];
    if (!checked) return;
    NSBox *line = [NSBox new];
    line.boxType = NSBoxSeparator;
    [self addFull:line];
    NSButton *disc = [NSButton buttonWithTitle:[NSString stringWithFormat:@"%@ %lu checked item%@", _showChecked ? @"▾" : @"▸",
                                                                         (unsigned long)checked, checked == 1 ? @"" : @"s"]
                                        target:self
                                        action:@selector(toggleChecked)];
    disc.bordered = NO;
    disc.contentTintColor = NSColor.secondaryLabelColor;
    [_stack addArrangedSubview:disc];
    if (_showChecked)
        for (NSUInteger i = 0; i < _items.count; i++)
            if (_items[i].done) [self addFull:[self rowFor:i]];
}

- (void)changed {
    if (_onChange) _onChange();
}

// Focus a field (after a rebuild: next run loop turn, the old field editor is gone by then).
- (void)focus:(NSInteger)tag {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSTextField *f = self->_fields[@(tag)];
      if (!f || !f.window) return;
      [f.window makeFirstResponder:f];
      f.currentEditor.selectedRange = NSMakeRange(f.stringValue.length, 0);
    });
}

- (void)focusTitle {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSTextField *f = self->_fields[@(-1)];
      [f.window makeFirstResponder:f];
      [f selectText:nil];
    });
}

- (void)restructure:(NSInteger)focusTag {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self rebuild];
      [self focus:focusTag];
    });
    [self changed];
}

- (void)toggle:(NSButton *)cb {
    if (cb.tag < 0 || cb.tag >= (NSInteger)_items.count) return;
    _items[cb.tag].done = cb.state == NSControlStateValueOn;
    dispatch_async(dispatch_get_main_queue(), ^{ [self rebuild]; });
    [self changed];
}

- (void)addItem {
    NTItem *it = [NTItem new];
    it.text = @"";
    // after the last open item, so it shows at the end of the open list
    NSUInteger at = _items.count;
    while (at > 0 && _items[at - 1].done) at--;
    [_items insertObject:it atIndex:at];
    [self restructure:(NSInteger)at];
}

- (void)toggleChecked {
    _showChecked = !_showChecked;
    [self rebuild];
}

- (void)controlTextDidChange:(NSNotification *)n {
    NSTextField *f = n.object;
    if (f.tag == -1) _title = f.stringValue;
    else if (f.tag < (NSInteger)_items.count) _items[f.tag].text = f.stringValue;
    [self changed];
}

// Previous open item before index i (in display order), -1 = title.
- (NSInteger)previousOpen:(NSInteger)i {
    for (NSInteger k = i - 1; k >= 0; k--)
        if (!_items[k].done) return k;
    return -1;
}

- (BOOL)control:(NSControl *)c textView:(NSTextView *)tv doCommandBySelector:(SEL)sel {
    NSInteger tag = c.tag;
    if (sel == @selector(insertNewline:)) { // Enter: new item below
        NTItem *it = [NTItem new];
        it.text = @"";
        NSUInteger at = tag < 0 ? 0 : (NSUInteger)tag + 1;
        if (tag >= 0) it.done = NO;
        if (tag < 0) { // from the title: to the first open item, or a new one
            for (NSUInteger k = 0; k < _items.count; k++)
                if (!_items[k].done) {
                    [self focus:(NSInteger)k];
                    return YES;
                }
        }
        [_items insertObject:it atIndex:MIN(at, _items.count)];
        [self restructure:(NSInteger)MIN(at, _items.count - 1)];
        return YES;
    }
    if (sel == @selector(deleteBackward:) && tag >= 0 && tag < (NSInteger)_items.count && tv.string.length == 0) {
        NSInteger prev = [self previousOpen:tag];
        [_items removeObjectAtIndex:(NSUInteger)tag];
        [self restructure:prev];
        return YES;
    }
    return NO;
}
@end

// ---------- Controller ----------

@interface NTController : NSObject <NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextViewDelegate, NSTextFieldDelegate,
                                    NSPopoverDelegate>
@end

static NTController *controller;

@implementation NTController {
    NSStatusItem *_item;
    NSPopover *_popover;
    NSPopUpButton *_accountPopup;
    NSOutlineView *_outline;
    NSScrollView *_textScroll;
    NSTextView *_text;
    NTChecklistView *_check;
    NSButton *_modeButton;
    NSTextField *_status;
    NSButton *_delete;
    NSArray<NSDictionary *> *_tree;
    NSMutableSet<NSString *> *_expanded; // folder paths, per account
    BOOL _restoring;                     // expanding programmatically
    NSString *_current;                  // path of the open note
    BOOL _checklist;                     // current note is shown as a checklist
    NSTimer *_saveTimer;                 // pending save after typing
    NSTimer *_disarm;                    // “delete” confirmation runs out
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
    NSImage *icon = [NSImage imageWithSystemSymbolName:@"scroll" accessibilityDescription:@"Notes"]
                        ?: [NSImage imageWithSystemSymbolName:@"doc.plaintext" accessibilityDescription:@"Notes"];
    icon.template = YES;
    _item.button.image = icon;
    _item.button.toolTip = @"Notes · Right-click: Settings";
    _item.button.target = self;
    _item.button.action = @selector(clicked:);
    [_item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    _time = [NSDateFormatter new];
    _time.timeStyle = NSDateFormatterShortStyle;
    _date = [NSDateFormatter new];
    _date.dateStyle = NSDateFormatterShortStyle;
    migrateOldSettings();
    configureSync();
    [self loadExpanded];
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

- (NSButton *)symbolButton:(NSString *)symbol tip:(NSString *)tip action:(SEL)action x:(CGFloat)x {
    NSButton *b = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tip] target:self action:action];
    b.bordered = NO;
    b.toolTip = tip;
    b.frame = NSMakeRect(x, 5, 24, 20);
    return b;
}

- (void)buildPopover {
    const CGFloat W = 680, H = 440, L = 230, bar = 30, top = 34;
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];

    _accountPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(8, H - top + 3, L - 16, 26) pullsDown:NO];
    _accountPopup.controlSize = NSControlSizeSmall;
    _accountPopup.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _accountPopup.target = self;
    _accountPopup.action = @selector(accountPicked:);
    [root addSubview:_accountPopup];

    _outline = [[NSOutlineView alloc] initWithFrame:NSZeroRect];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"node"];
    col.resizingMask = NSTableColumnAutoresizingMask;
    [_outline addTableColumn:col];
    _outline.outlineTableColumn = col;
    _outline.headerView = nil;
    _outline.style = NSTableViewStyleSourceList;
    _outline.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    _outline.indentationPerLevel = 12;
    _outline.dataSource = self;
    _outline.delegate = self;
    _outline.target = self;
    _outline.doubleAction = @selector(doubleClicked:);
    [_outline registerForDraggedTypes:@[ kNotePathType ]];
    [_outline setDraggingSourceOperationMask:NSDragOperationMove forLocal:YES];
    NSScrollView *ls = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, bar, L, H - bar - top)];
    ls.documentView = _outline;
    ls.hasVerticalScroller = YES;
    ls.drawsBackground = NO;
    [root addSubview:ls];
    [col setWidth:L - 20];

    NSButton *add = [self symbolButton:@"plus" tip:@"New note (⌘N)" action:@selector(addNote) x:6];
    add.keyEquivalent = @"n";
    add.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [root addSubview:add];
    [root addSubview:[self symbolButton:@"folder.badge.plus" tip:@"New folder" action:@selector(addFolder) x:32]];
    _delete = [self symbolButton:@"trash" tip:@"Delete note or folder (click twice)" action:@selector(deleteSelected) x:62];
    [root addSubview:_delete];
    _status = [NSTextField labelWithString:@""];
    _status.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _status.textColor = NSColor.secondaryLabelColor;
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    _status.frame = NSMakeRect(90, 7, L - 94, 16);
    [root addSubview:_status];

    NSBox *line = [[NSBox alloc] initWithFrame:NSMakeRect(L, 0, 1, H)];
    line.boxType = NSBoxSeparator;
    [root addSubview:line];

    NSRect editor = NSMakeRect(L + 1, 0, W - L - 1, H - top);
    _modeButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"checklist" accessibilityDescription:@"Checklist"]
                                     target:self
                                     action:@selector(toggleMode)];
    _modeButton.bordered = NO;
    _modeButton.toolTip = @"Switch between text and checklist";
    _modeButton.frame = NSMakeRect(W - 34, H - top + 6, 24, 22);
    [root addSubview:_modeButton];

    _textScroll = [[NSScrollView alloc] initWithFrame:editor];
    _textScroll.hasVerticalScroller = YES;
    _textScroll.drawsBackground = NO;
    _text = [[NSTextView alloc] initWithFrame:_textScroll.bounds];
    _text.autoresizingMask = NSViewWidthSizable;
    _text.richText = NO;
    _text.allowsUndo = YES;
    _text.font = [NSFont systemFontOfSize:13];
    _text.textContainerInset = NSMakeSize(10, 4);
    _text.drawsBackground = NO;
    _text.automaticQuoteSubstitutionEnabled = NO;
    _text.automaticDashSubstitutionEnabled = NO;
    _text.delegate = self;
    _textScroll.documentView = _text;
    [root addSubview:_textScroll];

    _check = [[NTChecklistView alloc] initWithFrame:editor];
    _check.hidden = YES;
    __weak NTController *weakSelf = self;
    _check.onChange = ^{ [weakSelf scheduleSave]; };
    [root addSubview:_check];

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
    [self fillAccountPopup];
    [self reloadTree];
    if (!_current) {
        NSDictionary *first = [self firstNote:_tree];
        if (first) [self open:first[@"path"]];
        else [self showEditor:@""];
    }
    [NSApp activateIgnoringOtherApps:YES];
    [_popover showRelativeToRect:_item.button.bounds ofView:_item.button preferredEdge:NSRectEdgeMinY];
    if (!_checklist) [_popover.contentViewController.view.window makeFirstResponder:_text];
}

- (void)popoverDidClose:(NSNotification *)n { [self saveNow]; }

// ---------- Accounts ----------

- (void)fillAccountPopup {
    [_accountPopup removeAllItems];
    NSMenu *m = _accountPopup.menu;
    NSString *active = activeID();
    NSMenuItem *local = [[NSMenuItem alloc] initWithTitle:@"On this Mac" action:nil keyEquivalent:@""];
    local.representedObject = kLocalID;
    local.image = [NSImage imageWithSystemSymbolName:@"laptopcomputer" accessibilityDescription:nil];
    [m addItem:local];
    for (NSDictionary *a in accounts()) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:a[@"name"] ?: @"" action:nil keyEquivalent:@""];
        it.representedObject = a[@"id"];
        it.image = [NSImage imageWithSystemSymbolName:@"cloud" accessibilityDescription:nil];
        [m addItem:it];
    }
    for (NSMenuItem *it in m.itemArray)
        if ([it.representedObject isEqualToString:active]) [_accountPopup selectItem:it];
    [m addItem:NSMenuItem.separatorItem];
    NSMenuItem *add = [[NSMenuItem alloc] initWithTitle:@"Add Server…" action:nil keyEquivalent:@""];
    add.representedObject = @"+add";
    [m addItem:add];
    if (![active isEqualToString:kLocalID]) {
        NSString *name = accountWithID(active)[@"name"];
        NSMenuItem *edit = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Edit “%@”…", name] action:nil keyEquivalent:@""];
        edit.representedObject = @"+edit";
        [m addItem:edit];
        NSMenuItem *rm = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Remove “%@”…", name] action:nil keyEquivalent:@""];
        rm.representedObject = @"+remove";
        [m addItem:rm];
    }
}

- (void)accountPicked:(NSPopUpButton *)sender {
    NSString *v = sender.selectedItem.representedObject;
    if ([v isEqualToString:@"+add"]) [self editAccount:nil];
    else if ([v isEqualToString:@"+edit"]) [self editAccount:activeID()];
    else if ([v isEqualToString:@"+remove"]) [self removeAccount:activeID()];
    else if (v) [self switchTo:v];
    [self fillAccountPopup];
}

- (void)switchTo:(NSString *)aid {
    if ([aid isEqualToString:activeID()]) return;
    [self saveNow];
    [NSUserDefaults.standardUserDefaults setObject:aid forKey:kActiveKey];
    configureSync();
    [self loadExpanded];
    _current = nil;
    if (_popover) {
        [self reloadTree];
        NSDictionary *first = [self firstNote:_tree];
        if (first) [self open:first[@"path"]];
        else [self showEditor:@""];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
}

// Add (aid nil) or edit a server.
- (void)editAccount:(NSString *)aid {
    NSDictionary *acc = aid ? accountWithID(aid) : nil;
    [_popover close];
    NSAlert *a = [NSAlert new];
    a.messageText = acc ? @"Edit Notes Server" : @"Add Notes Server";
    a.informativeText = @"Nextcloud: the server address is enough – the notes then go to the “Notes” folder, the same "
                        @"one the Nextcloud Notes app uses (subfolders = categories). Other servers: the full URL of a "
                        @"WebDAV folder.\nTip: use an app password (Nextcloud → Settings → Security).";
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 340, 118)];
    NSArray *labels = @[ @"Name", @"Server", @"User", @"Password" ];
    NSMutableArray<NSTextField *> *fields = [NSMutableArray array];
    for (NSUInteger i = 0; i < 4; i++) {
        CGFloat y = 94 - i * 30;
        NSTextField *l = [NSTextField labelWithString:labels[i]];
        l.alignment = NSTextAlignmentRight;
        l.frame = NSMakeRect(0, y + 3, 70, 17);
        [v addSubview:l];
        NSTextField *f = i == 3 ? [NSSecureTextField new] : [NSTextField new];
        f.frame = NSMakeRect(78, y, 262, 22);
        [v addSubview:f];
        [fields addObject:f];
        if (i) fields[i - 1].nextKeyView = f;
    }
    fields[0].placeholderString = @"e.g. Nextcloud (default: server name)";
    fields[1].placeholderString = @"https://cloud.example.com";
    fields[0].stringValue = acc[@"name"] ?: @"";
    fields[1].stringValue = acc[@"url"] ?: @"";
    fields[2].stringValue = acc[@"user"] ?: @"";
    fields[3].stringValue = (aid ? keychainPassword(aid) : nil) ?: @"";
    a.accessoryView = v;
    [a addButtonWithTitle:acc ? @"Save" : @"Add"];
    [a addButtonWithTitle:@"Cancel"];
    [NSApp activateIgnoringOtherApps:YES];
    [a layout];
    a.window.initialFirstResponder = acc ? fields[3] : fields[1];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    NSCharacterSet *ws = NSCharacterSet.whitespaceCharacterSet;
    NSString *name = [fields[0].stringValue stringByTrimmingCharactersInSet:ws];
    NSString *url = [fields[1].stringValue stringByTrimmingCharactersInSet:ws];
    NSString *user = [fields[2].stringValue stringByTrimmingCharactersInSet:ws];
    if (!url.length || !user.length || !fields[3].stringValue.length) {
        NSBeep();
        return;
    }
    if (!name.length) name = hostOf(url);
    NSString *saveID = aid ?: newID();
    NSMutableArray *list = [accounts() mutableCopy];
    NSDictionary *entry = @{@"id" : saveID, @"name" : name, @"url" : url, @"user" : user};
    NSUInteger idx = [list indexOfObjectPassingTest:^BOOL(NSDictionary *o, NSUInteger i, BOOL *stop) { return [o[@"id"] isEqualToString:saveID]; }];
    if (idx == NSNotFound) [list addObject:entry];
    else list[idx] = entry;
    [NSUserDefaults.standardUserDefaults setObject:list forKey:kAccountsKey];
    keychainSetPassword(saveID, fields[3].stringValue);
    if ([saveID isEqualToString:activeID()]) configureSync(); // changed the active one
    else [self switchTo:saveID];
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
}

- (void)removeAccount:(NSString *)aid {
    NSDictionary *acc = accountWithID(aid);
    if (!acc) return;
    [_popover close];
    NSAlert *a = [NSAlert new];
    a.messageText = [NSString stringWithFormat:@"Remove “%@”?", acc[@"name"]];
    a.informativeText = @"The notes stay on the server. The copy on this Mac is deleted.";
    [a addButtonWithTitle:@"Remove"];
    [a addButtonWithTitle:@"Cancel"];
    a.buttons[0].hasDestructiveAction = YES;
    [NSApp activateIgnoringOtherApps:YES];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    if ([aid isEqualToString:activeID()]) [self switchTo:kLocalID];
    NSMutableArray *list = [accounts() mutableCopy];
    [list removeObject:acc];
    [NSUserDefaults.standardUserDefaults setObject:list forKey:kAccountsKey];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:[@"notes.expanded." stringByAppendingString:aid]];
    keychainSetPassword(aid, nil);
    notesRemoveAccount((char *)cs(aid));
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
}

// ---------- Tree ----------

- (NSString *)expandedKey { return [@"notes.expanded." stringByAppendingString:activeID()]; }

- (void)loadExpanded {
    NSArray *a = [NSUserDefaults.standardUserDefaults arrayForKey:[self expandedKey]];
    _expanded = [NSMutableSet setWithArray:[a isKindOfClass:NSArray.class] ? a : @[]];
}

- (void)saveExpanded {
    [NSUserDefaults.standardUserDefaults setObject:_expanded.allObjects forKey:[self expandedKey]];
}

- (NSDictionary *)firstNote:(NSArray<NSDictionary *> *)nodes {
    for (NSDictionary *n in nodes)
        if ([n[@"type"] isEqualToString:@"note"]) return n;
    for (NSDictionary *n in nodes) {
        NSDictionary *f = [self firstNote:n[@"children"]];
        if (f) return f;
    }
    return nil;
}

- (NSDictionary *)find:(NSString *)p in:(NSArray<NSDictionary *> *)nodes {
    for (NSDictionary *n in nodes) {
        if ([n[@"path"] isEqualToString:p]) return n;
        if ([p hasPrefix:[n[@"path"] stringByAppendingString:@"/"]]) return [self find:p in:n[@"children"]];
    }
    return nil;
}

static BOOL isFolder(NSDictionary *n) { return [n[@"type"] isEqualToString:@"folder"]; }

- (void)expandSaved:(NSArray<NSDictionary *> *)nodes {
    for (NSDictionary *n in nodes)
        if (isFolder(n) && [_expanded containsObject:n[@"path"]]) {
            [_outline expandItem:n];
            [self expandSaved:n[@"children"]];
        }
}

- (void)reloadTree {
    NSData *json = [take(notesTree()) dataUsingEncoding:NSUTF8StringEncoding];
    NSArray *a = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
    _tree = [a isKindOfClass:NSArray.class] ? a : @[];
    if (_current && ![self find:_current in:_tree]) _current = nil;
    _restoring = YES;
    [_outline reloadData];
    [self expandSaved:_tree];
    _restoring = NO;
    [self selectPath:_current];
    NSString *st = take(notesStatus());
    _status.stringValue = st.length ? [@"⚠︎ " stringByAppendingString:st] : @"";
    _status.toolTip = st;
}

- (void)selectPath:(NSString *)p {
    NSDictionary *n = p ? [self find:p in:_tree] : nil;
    if (!n) {
        [_outline deselectAll:nil];
        return;
    }
    // open the folders above it
    NSArray *parts = [p componentsSeparatedByString:@"/"];
    NSString *prefix = @"";
    _restoring = YES;
    for (NSUInteger i = 0; i + 1 < parts.count; i++) {
        prefix = i ? [prefix stringByAppendingFormat:@"/%@", parts[i]] : parts[i];
        NSDictionary *f = [self find:prefix in:_tree];
        if (f) {
            [_outline expandItem:f];
            [_expanded addObject:prefix];
        }
    }
    _restoring = NO;
    NSInteger row = [_outline rowForItem:n];
    if (row >= 0) {
        [_outline selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
        [_outline scrollRowToVisible:row];
    }
}

- (NSDictionary *)selectedNode {
    NSInteger r = _outline.selectedRow;
    return r >= 0 ? [_outline itemAtRow:r] : nil;
}

// Folder for new notes/folders: the selected folder, or the folder of the selected note.
- (NSString *)targetFolder {
    NSDictionary *n = [self selectedNode];
    if (!n) return @"";
    if (isFolder(n)) return n[@"path"];
    return [n[@"path"] stringByDeletingLastPathComponent];
}

- (NSInteger)outlineView:(NSOutlineView *)ov numberOfChildrenOfItem:(NSDictionary *)item {
    return (NSInteger)[(item ? item[@"children"] : _tree) count];
}

- (id)outlineView:(NSOutlineView *)ov child:(NSInteger)i ofItem:(NSDictionary *)item {
    return (item ? item[@"children"] : _tree)[(NSUInteger)i];
}

- (BOOL)outlineView:(NSOutlineView *)ov isItemExpandable:(NSDictionary *)item { return isFolder(item); }

- (CGFloat)outlineView:(NSOutlineView *)ov heightOfRowByItem:(NSDictionary *)item { return isFolder(item) ? 24 : 40; }

- (NSView *)outlineView:(NSOutlineView *)ov viewForTableColumn:(NSTableColumn *)c item:(NSDictionary *)item {
    BOOL folder = isFolder(item);
    NSString *ident = folder ? @"folder" : @"note";
    NSTableCellView *v = [ov makeViewWithIdentifier:ident owner:self];
    if (!v) {
        v = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 200, folder ? 24 : 40)];
        v.identifier = ident;
        if (folder) {
            NSImageView *img = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:@"folder" accessibilityDescription:nil]];
            img.frame = NSMakeRect(2, 4, 18, 16);
            img.contentTintColor = NSColor.controlAccentColor;
            NSTextField *name = [NSTextField labelWithString:@""];
            name.frame = NSMakeRect(24, 4, 172, 16);
            name.autoresizingMask = NSViewWidthSizable;
            name.lineBreakMode = NSLineBreakByTruncatingTail;
            name.editable = YES; // rename: double-click
            name.delegate = self;
            [v addSubview:img];
            [v addSubview:name];
            v.imageView = img;
            v.textField = name;
        } else {
            NSTextField *title = [NSTextField labelWithString:@""];
            title.font = [NSFont boldSystemFontOfSize:12];
            title.lineBreakMode = NSLineBreakByTruncatingTail;
            title.frame = NSMakeRect(2, 21, 196, 16);
            title.autoresizingMask = NSViewWidthSizable;
            NSTextField *sub = [NSTextField labelWithString:@""];
            sub.font = [NSFont systemFontOfSize:11];
            sub.textColor = NSColor.secondaryLabelColor;
            sub.lineBreakMode = NSLineBreakByTruncatingTail;
            sub.frame = NSMakeRect(2, 4, 196, 15);
            sub.autoresizingMask = NSViewWidthSizable;
            sub.tag = 2;
            [v addSubview:title];
            [v addSubview:sub];
            v.textField = title;
        }
    }
    v.textField.stringValue = item[@"name"] ?: @"";
    if (!folder) {
        NSDate *mod = [NSDate dateWithTimeIntervalSince1970:[item[@"mod"] doubleValue]];
        NSString *when = [NSCalendar.currentCalendar isDateInToday:mod] ? [_time stringFromDate:mod] : [_date stringFromDate:mod];
        NSString *preview = item[@"preview"];
        [(NSTextField *)[v viewWithTag:2] setStringValue:preview.length ? [NSString stringWithFormat:@"%@  %@", when, preview] : when];
    }
    return v;
}

- (void)outlineViewSelectionDidChange:(NSNotification *)n {
    NSDictionary *node = [self selectedNode];
    if (node && !isFolder(node) && ![node[@"path"] isEqualToString:_current]) [self open:node[@"path"]];
}

- (void)outlineViewItemDidExpand:(NSNotification *)n {
    if (_restoring) return;
    [_expanded addObject:n.userInfo[@"NSObject"][@"path"]];
    [self saveExpanded];
}

- (void)outlineViewItemDidCollapse:(NSNotification *)n {
    if (_restoring) return;
    [_expanded removeObject:n.userInfo[@"NSObject"][@"path"]];
    [self saveExpanded];
}

- (void)doubleClicked:(id)sender {
    NSInteger r = _outline.clickedRow;
    if (r >= 0 && isFolder([_outline itemAtRow:r])) [_outline editColumn:0 row:r withEvent:nil select:YES];
}

// A path moved or was renamed: carry the open note and expanded folders along.
- (void)movedPath:(NSString *)from to:(NSString *)to {
    NSString *pre = [from stringByAppendingString:@"/"];
    if ([_current isEqualToString:from]) _current = to;
    else if ([_current hasPrefix:pre]) _current = [to stringByAppendingString:[_current substringFromIndex:from.length]];
    for (NSString *e in _expanded.allObjects)
        if ([e isEqualToString:from] || [e hasPrefix:pre]) {
            [_expanded removeObject:e];
            [_expanded addObject:[to stringByAppendingString:[e substringFromIndex:from.length]]];
        }
    [self saveExpanded];
}

// Folder renamed in place.
- (void)controlTextDidEndEditing:(NSNotification *)n {
    NSTextField *f = n.object;
    NSInteger row = [_outline rowForView:f];
    NSDictionary *node = row >= 0 ? [_outline itemAtRow:row] : nil;
    if (!node || !isFolder(node)) return;
    if ([f.stringValue isEqualToString:node[@"name"]] || !f.stringValue.length) {
        f.stringValue = node[@"name"];
        return;
    }
    [self saveNow];
    NSString *to = take(notesRename((char *)cs(node[@"path"]), (char *)cs(f.stringValue)));
    if (to) [self movedPath:node[@"path"] to:to];
    dispatch_async(dispatch_get_main_queue(), ^{
      [self reloadTree];
      if (to) [self selectPath:to];
    });
}

// Drag & drop: notes and folders onto a folder (or the empty area = top level).
- (id<NSPasteboardWriting>)outlineView:(NSOutlineView *)ov pasteboardWriterForItem:(NSDictionary *)item {
    NSPasteboardItem *p = [NSPasteboardItem new];
    [p setString:item[@"path"] forType:kNotePathType];
    return p;
}

- (NSDragOperation)outlineView:(NSOutlineView *)ov
                  validateDrop:(id<NSDraggingInfo>)info
                  proposedItem:(NSDictionary *)item
            proposedChildIndex:(NSInteger)index {
    NSString *src = [info.draggingPasteboard stringForType:kNotePathType];
    if (!src) return NSDragOperationNone;
    NSDictionary *target = item;
    while (target && !isFolder(target)) target = [ov parentForItem:target];
    NSString *dest = target ? target[@"path"] : @"";
    if ([dest isEqualToString:src] || [dest hasPrefix:[src stringByAppendingString:@"/"]]) return NSDragOperationNone;
    if ([[src stringByDeletingLastPathComponent] isEqualToString:dest]) return NSDragOperationNone; // already there
    [ov setDropItem:target dropChildIndex:NSOutlineViewDropOnItemIndex];
    return NSDragOperationMove;
}

- (BOOL)outlineView:(NSOutlineView *)ov acceptDrop:(id<NSDraggingInfo>)info item:(NSDictionary *)item childIndex:(NSInteger)index {
    NSString *src = [info.draggingPasteboard stringForType:kNotePathType];
    if (!src) return NO;
    [self saveNow];
    NSString *dest = item ? item[@"path"] : @"";
    NSString *to = take(notesMove((char *)cs(src), (char *)cs(dest)));
    if (!to) return NO;
    [self movedPath:src to:to];
    if (dest.length) [_expanded addObject:dest];
    [self saveExpanded];
    [self reloadTree];
    [self selectPath:to];
    return YES;
}

// ---------- Editing ----------

- (void)showEditor:(NSString *)text {
    NSMutableArray *items = [NSMutableArray array];
    _checklist = parseChecklist(text, NULL, items);
    _textScroll.hidden = _checklist;
    _check.hidden = !_checklist;
    _modeButton.contentTintColor = _checklist ? NSColor.controlAccentColor : nil;
    _modeButton.enabled = _current != nil;
    if (_checklist) [_check setNoteText:text];
    else {
        _text.string = text;
        _text.selectedRange = NSMakeRange(0, 0);
        [_text.undoManager removeAllActions];
    }
    _text.editable = _current != nil;
}

- (NSString *)editorText { return _checklist ? _check.noteText : _text.string; }

- (void)open:(NSString *)p {
    [self saveNow];
    _current = p;
    [self showEditor:take(notesRead((char *)cs(p))) ?: @""];
    [self selectPath:p];
}

- (void)textDidChange:(NSNotification *)n { [self scheduleSave]; }

- (void)scheduleSave {
    [_saveTimer invalidate];
    _saveTimer = [NSTimer scheduledTimerWithTimeInterval:0.6 target:self selector:@selector(saveNow) userInfo:nil repeats:NO];
}

- (void)saveNow {
    if (!_saveTimer) return;
    [_saveTimer invalidate];
    _saveTimer = nil;
    if (!_current) return;
    NSString *p = take(notesWrite((char *)cs(_current), (char *)cs(self.editorText)));
    if (!p) {
        _status.stringValue = @"⚠︎ Could not save";
        return;
    }
    _current = p;
    [self reloadTree]; // title, order and preview
}

// Text ↔ checklist (Google Keep style).
- (void)toggleMode {
    if (!_current) return;
    NSString *t = self.editorText;
    NSString *converted = _checklist ? checklistToText(t) : textToChecklist(t);
    [self showEditor:converted];
    if (!_checklist && [converted isEqualToString:t]) return;
    _saveTimer = [NSTimer scheduledTimerWithTimeInterval:60 target:self selector:@selector(saveNow) userInfo:nil repeats:NO];
    [self saveNow];
    if (!_checklist) [_text.window makeFirstResponder:_text];
}

- (void)addNote {
    [self saveNow];
    NSString *folder = [self targetFolder];
    NSString *p = take(notesCreate((char *)cs(folder)));
    if (!p) return;
    if (folder.length) [_expanded addObject:folder];
    [self saveExpanded];
    _current = p;
    [self reloadTree];
    [self open:p];
    if (_checklist) [_check focusTitle];
    else {
        _text.selectedRange = NSMakeRange(0, [_text.string rangeOfString:@"\n"].location); // title selected: type to replace
        [_text.window makeFirstResponder:_text];
    }
}

- (void)addFolder {
    [self saveNow];
    NSString *in = [self targetFolder];
    NSString *p = take(notesCreateFolder((char *)cs(in)));
    if (!p) return;
    if (in.length) [_expanded addObject:in];
    [self saveExpanded];
    [self reloadTree];
    [self selectPath:p];
    NSInteger row = _outline.selectedRow;
    if (row >= 0) [_outline editColumn:0 row:row withEvent:nil select:YES]; // name it right away
}

// First click arms, second click (within 3 s) deletes – no dialog that would close the popover.
- (void)deleteSelected {
    NSDictionary *node = [self selectedNode];
    if (!node && _current) node = [self find:_current in:_tree];
    if (!node) return;
    if (!_disarm) {
        _delete.contentTintColor = NSColor.systemRedColor;
        _status.stringValue = isFolder(node) ? [NSString stringWithFormat:@"Click again: delete “%@” and its notes", node[@"name"]]
                                             : @"Click again to delete";
        _disarm = [NSTimer scheduledTimerWithTimeInterval:3 repeats:NO block:^(NSTimer *t) {
          self->_disarm = nil;
          self->_delete.contentTintColor = nil;
          [self reloadTree];
        }];
        return;
    }
    [_disarm invalidate];
    _disarm = nil;
    _delete.contentTintColor = nil;
    NSString *p = node[@"path"];
    if ([_current isEqualToString:p] || [_current hasPrefix:[p stringByAppendingString:@"/"]]) {
        [_saveTimer invalidate];
        _saveTimer = nil;
        _current = nil;
    }
    notesDelete((char *)cs(p));
    [self reloadTree];
    if (!_current) {
        NSDictionary *first = [self firstNote:_tree];
        if (first) [self open:first[@"path"]];
        else [self showEditor:@""];
    }
}

// Go changed something (sync): refresh the tree, and the open note if it isn't being edited.
- (void)changed {
    if (!_popover.shown) return;
    [self reloadTree];
    if (_current && !_saveTimer) {
        NSString *t = take(notesRead((char *)cs(_current)));
        if (t && ![t isEqualToString:self.editorText]) {
            NSRange sel = _text.selectedRange;
            [self showEditor:t];
            if (!_checklist) _text.selectedRange = NSMakeRange(MIN(sel.location, t.length), 0);
        }
    } else if (!_current) {
        NSDictionary *first = [self firstNote:_tree];
        if (first) [self open:first[@"path"]];
    }
}

// ---------- Advanced Settings ----------

- (NSPopUpButton *)settingsPopup {
    NSPopUpButton *b = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    NSMenuItem *local = [[NSMenuItem alloc] initWithTitle:@"On this Mac" action:nil keyEquivalent:@""];
    local.representedObject = kLocalID;
    [b.menu addItem:local];
    for (NSDictionary *a in accounts()) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@ (%@)", a[@"name"], a[@"user"]]
                                                    action:nil
                                             keyEquivalent:@""];
        it.representedObject = a[@"id"];
        [b.menu addItem:it];
    }
    for (NSMenuItem *it in b.itemArray)
        if ([it.representedObject isEqualToString:activeID()]) [b selectItem:it];
    b.target = self;
    b.action = @selector(settingsPicked:);
    return b;
}

- (void)settingsPicked:(NSPopUpButton *)b { [self switchTo:b.selectedItem.representedObject]; }
- (void)settingsAdd { [self editAccount:nil]; }
- (void)settingsEdit { [self editAccount:activeID()]; }
- (void)settingsRemove { [self removeAccount:activeID()]; }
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
    NSButton *add = [NSButton buttonWithTitle:@"Add…" target:controller action:@selector(settingsAdd)];
    NSMutableArray *views = [NSMutableArray arrayWithObjects:[controller settingsPopup], add, nil];
    if (![activeID() isEqualToString:kLocalID]) {
        [views addObject:[NSButton buttonWithTitle:@"Edit…" target:controller action:@selector(settingsEdit)]];
        [views addObject:[NSButton buttonWithTitle:@"Remove" target:controller action:@selector(settingsRemove)]];
    }
    NSStackView *s = [NSStackView stackViewWithViews:views];
    s.spacing = 6;
    row(@"Notes on", s,
        @"Where the notes are: only on this Mac, or synced with a WebDAV server (Nextcloud …). "
        @"Switch any time; each server keeps its own notes.");
    NSString *st = take(notesStatus());
    if (st.length) {
        NSTextField *t = [NSTextField wrappingLabelWithString:st];
        t.preferredMaxLayoutWidth = 280;
        t.textColor = NSColor.systemRedColor;
        row(@"Status", t, st);
    }
}
