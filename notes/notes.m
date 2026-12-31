// Notes in the menu bar: scroll icon → popover with the folder tree on the left and the editor on
// the right. The first line of a note is its title (and file name). A note can be a to-do list
// (Markdown checkboxes), edited like in Google Keep, a list, text (which may contain lists) or
// Markdown (shown raw); the type follows from the content (store.go: analyze). Saving happens
// shortly after typing; files, folders and the WebDAV sync are in Go (store.go). The sync runs
// when the notes open or close (or lose focus) and on the sync button – never in the background.
// Several servers can be set up, one is active.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <UserNotifications/UserNotifications.h>
#import <WebKit/WebKit.h>
#import "notes.h"
#import "../macapp/modules.h"
#import "_cgo_export.h"

static NSString *const kAccountsKey = @"notes.accounts"; // [{id, name, url, user}]
static NSString *const kActiveKey = @"notes.active";     // account id, "local" = on this Mac
static NSString *const kLocalID = @"local";
static NSString *const kKeychainService = @"local.topbar.notes";
static NSPasteboardType const kNotePathType = @"local.topbar.notes.path";

// ---------- Keychain (account = account id) ----------

static NSString *keychainPassword(NSString *account) { return mb_keychain_get(kKeychainService, account); }
static void keychainSetPassword(NSString *account, NSString *pass) {
    mb_keychain_set(kKeychainService, account, pass, @"MacOsWithBlackjackAndHookers – Notes (WebDAV)");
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

static void configureSync(void) {
    NSString *aid = activeID();
    NSDictionary *a = accountWithID(aid);
    NSString *pass = a ? keychainPassword(aid) : nil;
    NSString *url = pass.length ? a[@"url"] : @"";
    notesConfigure((char *)cs(aid), (char *)cs(url), (char *)cs(a[@"user"]), (char *)cs(pass));
}

// ---------- Lists (Markdown “- [ ] item”, “- [x] item”, “- item”; two spaces per level) ----------

// Same numbers as the kinds in store.go.
typedef NS_ENUM(NSInteger, NTMode) { NTModeText, NTModeTodo, NTModeList, NTModeMarkdown };

@interface NTItem : NSObject
@property(copy) NSString *text;
@property BOOL done;
@property NSInteger level;
@end
@implementation NTItem
@end

static const NSInteger kMaxLevel = 5;

static NSRegularExpression *todoRE(void) {
    static NSRegularExpression *re;
    if (!re) re = [NSRegularExpression regularExpressionWithPattern:@"^([ \\t]*)[-*] \\[([ xX])\\](?: |$)(.*)$" options:0 error:nil];
    return re;
}

static NSRegularExpression *bulletRE(void) {
    static NSRegularExpression *re;
    if (!re) re = [NSRegularExpression regularExpressionWithPattern:@"^([ \\t]*)[-*•](?: |$)(.*)$" options:0 error:nil];
    return re;
}

static NSInteger levelOf(NSString *indent) {
    NSInteger w = 0;
    for (NSUInteger i = 0; i < indent.length; i++) w += [indent characterAtIndex:i] == '\t' ? 2 : 1;
    return MIN(w / 2, kMaxLevel);
}

// Levels must grow by at most one from item to item.
static void normalizeLevels(NSArray<NTItem *> *items) {
    NSInteger prev = -1;
    for (NTItem *it in items) {
        it.level = MAX(0, MIN(it.level, prev + 1));
        prev = it.level;
    }
}

// Mode of a note: to-do list or list if every non-empty line after the title is such a line.
static NTMode parseNote(NSString *text, NSString **title, NSMutableArray<NTItem *> *items) {
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    if (title) *title = lines.firstObject ?: @"";
    NSUInteger todos = 0, bullets = 0;
    NSMutableArray<NTItem *> *out = [NSMutableArray array];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *l = lines[i];
        if (![l stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length) continue;
        NSRange all = NSMakeRange(0, l.length);
        NTItem *it = [NTItem new];
        NSTextCheckingResult *m = [todoRE() firstMatchInString:l options:0 range:all];
        if (m) {
            todos++;
            it.level = levelOf([l substringWithRange:[m rangeAtIndex:1]]);
            it.done = ![[l substringWithRange:[m rangeAtIndex:2]] isEqualToString:@" "];
            it.text = [l substringWithRange:[m rangeAtIndex:3]];
        } else if ((m = [bulletRE() firstMatchInString:l options:0 range:all])) {
            bullets++;
            it.level = levelOf([l substringWithRange:[m rangeAtIndex:1]]);
            it.text = [l substringWithRange:[m rangeAtIndex:2]];
        } else {
            return NTModeText;
        }
        [out addObject:it];
    }
    if (!out.count || (todos && bullets)) return NTModeText;
    normalizeLevels(out);
    [items addObjectsFromArray:out];
    return todos ? NTModeTodo : NTModeList;
}

// A line pasted into a list, with or without a list mark.
static NTItem *itemFromLine(NSString *l) {
    NSRange all = NSMakeRange(0, l.length);
    NTItem *it = [NTItem new];
    NSTextCheckingResult *m = [todoRE() firstMatchInString:l options:0 range:all];
    if (m) {
        it.done = ![[l substringWithRange:[m rangeAtIndex:2]] isEqualToString:@" "];
        it.text = [l substringWithRange:[m rangeAtIndex:3]];
    } else if ((m = [bulletRE() firstMatchInString:l options:0 range:all])) {
        it.text = [l substringWithRange:[m rangeAtIndex:2]];
    }
    if (m) it.level = levelOf([l substringWithRange:[m rangeAtIndex:1]]);
    else it.text = [l stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    return it;
}

static NSString *serializeList(NSString *title, NSArray<NTItem *> *items, NTMode mode) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@\n", title ?: @""];
    for (NTItem *it in items) {
        for (NSInteger k = 0; k < it.level; k++) [s appendString:@"  "];
        if (mode == NTModeTodo) [s appendFormat:@"- [%@] %@\n", it.done ? @"x" : @" ", it.text ?: @""];
        else [s appendFormat:@"- %@\n", it.text ?: @""];
    }
    return s;
}

// ---------- List editor ----------

@interface NTFlipped : NSView
@end
@implementation NTFlipped
- (BOOL)isFlipped { return YES; }
@end

// Drag handle of a list row: reports the drag to the editor (no pasteboard needed).
@interface NTHandle : NSImageView
@property NSInteger index;
@property(copy) void (^dragged)(NTHandle *h, NSEvent *e, BOOL done);
@end
@implementation NTHandle
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.openHandCursor]; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
// Plain mouseDragged:/mouseUp: (no event loop of its own: a lost mouse-up must not block the app).
- (void)mouseDown:(NSEvent *)e { [NSCursor.closedHandCursor set]; }
- (void)mouseDragged:(NSEvent *)e {
    if (_dragged) _dragged(self, e, NO);
}
- (void)mouseUp:(NSEvent *)e {
    [NSCursor.arrowCursor set];
    if (_dragged) _dragged(self, e, YES);
}
@end

// Text field that wraps and grows with its text – also while typing (a plain NSTextField keeps the
// height of one line while editing and scrolls inside it). Height = the text laid out at the
// field's width; recomputed on every change and when the width changes.
@interface NTWrapField : NSTextField
@end

@class NTListView;

// The editor inside the fields. Every item is a field of its own, so text can't be selected across
// them: dragging out of a field selects whole rows instead (NTListView).
@interface NTFieldEditor : NSTextView
@end

@interface NTFieldCell : NSTextFieldCell
@end
@implementation NTFieldCell
- (NSTextView *)fieldEditorForView:(NSView *)v {
    static NTFieldEditor *editor; // the notes are in one window
    if (!editor) {
        editor = [NTFieldEditor new];
        editor.fieldEditor = YES;
        editor.allowsUndo = YES;
    }
    return editor;
}
@end

@implementation NTWrapField
+ (Class)cellClass { return NTFieldCell.class; }
- (NSSize)intrinsicContentSize {
    CGFloat width = NSWidth(self.frame);
    if (width <= 0) return [super intrinsicContentSize];
    NSTextFieldCell *cell = [self.cell copy];
    NSText *editor = self.currentEditor;
    if (editor) cell.stringValue = editor.string; // what is typed right now
    NSSize s = [cell cellSizeForBounds:NSMakeRect(0, 0, width, CGFLOAT_MAX)];
    return NSMakeSize(NSViewNoIntrinsicMetric, ceil(s.height));
}
- (void)textDidChange:(NSNotification *)n {
    [super textDidChange:n];
    [self invalidateIntrinsicContentSize];
}
- (void)setFrameSize:(NSSize)size {
    BOOL widthChanged = size.width != NSWidth(self.frame);
    [super setFrameSize:size];
    if (widthChanged) [self invalidateIntrinsicContentSize];
}
@end

@interface NTListView : NSView <NSTextFieldDelegate>
@property(copy) void (^onChange)(void);
@property(readonly) NTMode mode;
- (void)setNoteText:(NSString *)text mode:(NTMode)mode;
- (NSString *)noteText;
- (void)focusTitle;
// Selected rows
- (NSInteger)rowAt:(NSEvent *)e;
- (void)selectFrom:(NSInteger)from to:(NSInteger)to;
- (void)takeRows;
- (void)selectAllRows;
- (BOOL)hasRows;
- (BOOL)extendTo:(NSInteger)tag;
- (void)fieldActive:(NSInteger)tag;
- (NSMenu *)rowMenu;
- (BOOL)pasteLines:(NSString *)text at:(NSInteger)tag;
@end

static const NSInteger kTitleTag = -1, kAddTag = -2;

@implementation NTFieldEditor {
    BOOL _dragging;
    NSUInteger _anchor;
}
- (NSUndoManager *)undoManager { return self.window.undoManager; } // not the list's: that one is for rows
- (NSTextField *)field { return (NSTextField *)self.delegate; }
- (NTListView *)list { return (NTListView *)self.field.delegate; }

// A plain click and drag is handled here, everything else (double-click, ⇧, dragging selected
// text) by the system. No event loop: see NTHandle.
- (void)mouseDown:(NSEvent *)e {
    _dragging = NO;
    NSUInteger i = [self characterIndexForInsertionAtPoint:[self convertPoint:e.locationInWindow fromView:nil]];
    NSEventModifierFlags mods = e.modifierFlags & (NSEventModifierFlagShift | NSEventModifierFlagControl |
                                                   NSEventModifierFlagOption | NSEventModifierFlagCommand);
    if (e.clickCount != 1 || mods || NSLocationInRange(i, self.selectedRange)) {
        [super mouseDown:e];
        return;
    }
    _dragging = YES;
    _anchor = i;
    self.selectedRange = NSMakeRange(i, 0);
}
- (void)mouseDragged:(NSEvent *)e {
    if (!_dragging) {
        [super mouseDragged:e];
        return;
    }
    NSInteger own = self.field.tag, row = [self.list rowAt:e];
    if (own != kAddTag && row != own) {
        self.selectedRange = NSMakeRange(_anchor, 0);
        [self.list selectFrom:own to:row];
        return;
    }
    [self.list selectFrom:NSNotFound to:NSNotFound];
    NSUInteger i = [self characterIndexForInsertionAtPoint:[self convertPoint:e.locationInWindow fromView:nil]];
    self.selectedRange = NSMakeRange(MIN(i, _anchor), i > _anchor ? i - _anchor : _anchor - i);
}
- (void)mouseUp:(NSEvent *)e {
    if (!_dragging) {
        [super mouseUp:e];
        return;
    }
    _dragging = NO;
    if (self.list.hasRows) [self.list takeRows];
}
// ⌘A: the text of the field, again (or in an empty field): all rows.
- (void)selectAll:(id)sender {
    if (self.selectedRange.length == self.string.length) [self.list selectAllRows];
    else [super selectAll:sender];
}
- (void)paste:(id)sender {
    if (![self.list pasteLines:[NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString] at:self.field.tag]) [super paste:sender];
}
- (void)pasteAsPlainText:(id)sender { [self paste:sender]; }
@end

// The click that starts editing goes to the field, so its drag arrives here.
@implementation NTWrapField (Rows)
- (BOOL)becomeFirstResponder {
    [(NTListView *)self.delegate fieldActive:self.tag];
    return [super becomeFirstResponder];
}
- (void)mouseDown:(NSEvent *)e {
    if ((e.modifierFlags & NSEventModifierFlagShift) && [(NTListView *)self.delegate extendTo:self.tag]) return;
    [super mouseDown:e];
}
- (void)mouseDragged:(NSEvent *)e {
    if (self.currentEditor) [self.currentEditor mouseDragged:e];
}
- (void)mouseUp:(NSEvent *)e {
    if (self.currentEditor) [self.currentEditor mouseUp:e];
}
- (void)rightMouseDown:(NSEvent *)e {
    NTListView *list = (NTListView *)self.delegate;
    if (list.hasRows) [NSMenu popUpContextMenu:list.rowMenu withEvent:e forView:list];
    else [super rightMouseDown:e];
}
@end

@implementation NTListView {
    NSStackView *_stack;
    NSString *_title;
    NSMutableArray<NTItem *> *_items;
    NSMutableDictionary<NSNumber *, NSTextField *> *_fields; // item index → field (title, add row)
    NSMutableDictionary<NSNumber *, NSView *> *_rows;        // item index → row
    NSMutableArray<NSNumber *> *_visible;                    // tags of the fields in display order
    NSBox *_dropLine;                                        // insertion mark while dragging
    BOOL _showChecked;
    NSInteger _selFrom, _selTo; // selected rows: tags of both ends, NSNotFound = none
    NSInteger _dragFrom;
    NSInteger _active, _before; // the active row or field and the one before it (⇧-click)
    NSUndoManager *_undo;       // deleted rows
}

- (instancetype)initWithFrame:(NSRect)f {
    self = [super initWithFrame:f];
    _items = [NSMutableArray array];
    _fields = [NSMutableDictionary dictionary];
    _rows = [NSMutableDictionary dictionary];
    _visible = [NSMutableArray array];
    _showChecked = YES;
    _selFrom = _selTo = NSNotFound;
    _undo = [NSUndoManager new];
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
        [_stack.leadingAnchor constraintEqualToAnchor:doc.leadingAnchor constant:8],
        [_stack.trailingAnchor constraintEqualToAnchor:doc.trailingAnchor constant:-12],
        [_stack.bottomAnchor constraintEqualToAnchor:doc.bottomAnchor constant:-12],
    ]];
    [self addSubview:sv];
    _dropLine = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, 10, 2)];
    _dropLine.boxType = NSBoxCustom;
    _dropLine.borderWidth = 0;
    _dropLine.fillColor = NSColor.controlAccentColor;
    _dropLine.hidden = YES;
    [doc addSubview:_dropLine];
    return self;
}

- (void)setNoteText:(NSString *)text mode:(NTMode)mode {
    NSString *title = @"";
    [_undo removeAllActions];
    [_items removeAllObjects];
    parseNote(text, &title, _items);
    _title = title;
    _mode = mode;
    [self rebuild];
}

- (NSString *)noteText { return serializeList(_title, _items, _mode); }

// End of the subtree of item i (exclusive).
- (NSUInteger)subtreeEnd:(NSUInteger)i {
    NSUInteger e = i + 1;
    while (e < _items.count && _items[e].level > _items[i].level) e++;
    return e;
}

// Done = the item and all its sub-items are checked.
- (BOOL)itemDone:(NSUInteger)i {
    NSUInteger end = [self subtreeEnd:i];
    for (NSUInteger k = i; k < end; k++)
        if (!_items[k].done) return NO;
    return YES;
}

- (NSUInteger)rootOf:(NSUInteger)i {
    while (i > 0 && _items[i].level > 0) i--;
    return i;
}

// To-do lists: a top-level item that is done moves (with its sub-items) to the checked section.
- (BOOL)shownOpen:(NSUInteger)i { return _mode != NTModeTodo || ![self itemDone:[self rootOf:i]]; }

- (NSTextField *)field:(NSString *)value tag:(NSInteger)tag font:(NSFont *)font {
    NSTextField *f = [NTWrapField textFieldWithString:value ?: @""];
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
    [f setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [f setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    _fields[@(tag)] = f;
    [_visible addObject:@(tag)];
    return f;
}

- (void)addFull:(NSView *)v {
    [_stack addArrangedSubview:v];
    [v.widthAnchor constraintEqualToAnchor:_stack.widthAnchor].active = YES;
}

- (NSView *)rowFor:(NSUInteger)i {
    NTItem *it = _items[i];
    NTHandle *h = [NTHandle new];
    h.image = [NSImage imageWithSystemSymbolName:@"line.3.horizontal" accessibilityDescription:@"Move"];
    h.contentTintColor = NSColor.tertiaryLabelColor;
    h.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:9 weight:NSFontWeightRegular];
    h.toolTip = @"Drag to move · ⌥⌘↑ ⌥⌘↓";
    h.index = (NSInteger)i;
    __weak NTListView *weakSelf = self;
    h.dragged = ^(NTHandle *hh, NSEvent *e, BOOL done) { [weakSelf drag:hh event:e done:done]; };
    [h.widthAnchor constraintEqualToConstant:12].active = YES;
    NSView *mark;
    if (_mode == NTModeTodo) {
        NSButton *cb = [NSButton checkboxWithTitle:@"" target:self action:@selector(toggle:)];
        cb.tag = (NSInteger)i;
        cb.state = it.done ? NSControlStateValueOn : NSControlStateValueOff;
        mark = cb;
    } else {
        NSTextField *dot = [NSTextField labelWithString:it.level % 2 ? @"◦" : @"•"];
        dot.textColor = NSColor.secondaryLabelColor;
        mark = dot;
    }
    NSTextField *f = [self field:it.text tag:(NSInteger)i font:[NSFont systemFontOfSize:13]];
    if (_mode == NTModeTodo && [self itemDone:i]) {
        f.textColor = NSColor.tertiaryLabelColor;
        f.attributedStringValue = [[NSAttributedString alloc]
            initWithString:it.text ?: @""
                attributes:@{NSStrikethroughStyleAttributeName : @(NSUnderlineStyleSingle),
                             NSForegroundColorAttributeName : NSColor.tertiaryLabelColor,
                             NSFontAttributeName : [NSFont systemFontOfSize:13]}];
    }
    f.placeholderString = @"List item";
    NSView *indent = [NSView new];
    [indent.widthAnchor constraintEqualToConstant:it.level * 20].active = YES;
    NSStackView *row = [NSStackView stackViewWithViews:@[ h, indent, mark, f ]];
    row.alignment = NSLayoutAttributeFirstBaseline;
    row.spacing = 4;
    [row setCustomSpacing:0 afterView:indent];
    _rows[@(i)] = row;
    return row;
}

- (void)rebuild {
    for (NSView *v in _stack.arrangedSubviews.copy) [v removeFromSuperview];
    [_fields removeAllObjects];
    [_rows removeAllObjects];
    [_visible removeAllObjects];
    _selFrom = _selTo = _active = _before = NSNotFound;
    NSTextField *title = [self field:_title tag:kTitleTag font:[NSFont boldSystemFontOfSize:16]];
    title.placeholderString = @"Title";
    [self addFull:title];
    [_stack setCustomSpacing:10 afterView:title];
    NSUInteger checked = 0;
    for (NSUInteger i = 0; i < _items.count; i++) {
        if ([self shownOpen:i]) [self addFull:[self rowFor:i]];
        else checked++;
    }
    NSTextField *add = [self field:@"" tag:kAddTag font:[NSFont systemFontOfSize:13]];
    add.placeholderString = @"+ List item";
    NSView *pad = [NSView new];
    [pad.widthAnchor constraintEqualToConstant:_mode == NTModeTodo ? 36 : 28].active = YES;
    NSStackView *addRow = [NSStackView stackViewWithViews:@[ pad, add ]];
    addRow.alignment = NSLayoutAttributeFirstBaseline;
    [self addFull:addRow];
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
            if (![self shownOpen:i]) [self addFull:[self rowFor:i]];
}

- (void)changed {
    [_undo removeAllActions]; // bringing back deleted rows would drop this change
    if (_onChange) _onChange();
}

// Focus a field (after a rebuild: next run loop turn, the old field editor is gone by then).
// caret < 0 = end.
- (void)focus:(NSInteger)tag caret:(NSInteger)caret {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSTextField *f = self->_fields[@(tag)];
      if (!f || !f.window) return;
      [f.window makeFirstResponder:f];
      NSUInteger len = f.stringValue.length;
      f.currentEditor.selectedRange = NSMakeRange(caret < 0 ? len : MIN((NSUInteger)caret, len), 0);
    });
}

- (void)focusTitle {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSTextField *f = self->_fields[@(kTitleTag)];
      [f.window makeFirstResponder:f];
      [f selectText:nil];
    });
}

- (void)restructure:(NSInteger)focusTag caret:(NSInteger)caret {
    normalizeLevels(_items);
    dispatch_async(dispatch_get_main_queue(), ^{
      [self rebuild];
      [self focus:focusTag caret:caret];
    });
    [self changed];
}

// Checking an item checks its sub-items; unchecking changes only the item (its parents are
// then not done anyway).
- (void)toggle:(NSButton *)cb {
    NSUInteger i = (NSUInteger)cb.tag;
    if (i >= _items.count) return;
    BOOL done = cb.state == NSControlStateValueOn;
    NSUInteger end = done ? [self subtreeEnd:i] : i + 1;
    for (NSUInteger k = i; k < end; k++) _items[k].done = done;
    dispatch_async(dispatch_get_main_queue(), ^{ [self rebuild]; });
    [self changed];
}

// New item at the end of the open items (before trailing done blocks).
- (NSUInteger)appendOpen:(NSString *)text {
    NTItem *it = [NTItem new];
    it.text = text;
    NSUInteger at = _items.count;
    while (at > 0 && ![self shownOpen:at - 1]) at = [self rootOf:at - 1];
    [_items insertObject:it atIndex:at];
    return at;
}

- (void)toggleChecked {
    _showChecked = !_showChecked;
    [self rebuild];
}

- (void)controlTextDidChange:(NSNotification *)n {
    NSTextField *f = n.object;
    if (f.tag == kTitleTag) _title = f.stringValue;
    else if (f.tag == kAddTag) { // typing into “+ List item” creates the item
        NSUInteger at = [self appendOpen:f.stringValue];
        [self restructure:(NSInteger)at caret:-1];
        return;
    } else if (f.tag < (NSInteger)_items.count) _items[f.tag].text = f.stringValue;
    [self changed];
}

// ---------- Selected rows ----------
// Whole rows, to copy, cut or delete several at once: drag across rows, ⇧-click, ⇧↑/⇧↓ or ⌘A twice.
// The list itself is the first responder then.

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)canBecomeKeyView { return NO; } // not with Tab
- (NSUndoManager *)undoManager { return _undo; }
- (BOOL)hasRows { return _selFrom != NSNotFound; }

- (NSView *)viewFor:(NSInteger)tag { return tag == kTitleTag ? _fields[@(tag)] : _rows[@(tag)]; }

// Rows that can be selected, in display order: all but “+ List item”.
- (NSArray<NSNumber *> *)selectable {
    NSMutableArray *a = [_visible mutableCopy];
    [a removeObject:@(kAddTag)];
    return a;
}

- (NSArray<NSNumber *> *)selected {
    NSArray<NSNumber *> *all = [self selectable];
    NSUInteger a = [all indexOfObject:@(_selFrom)], b = [all indexOfObject:@(_selTo)];
    if (a == NSNotFound || b == NSNotFound) return @[];
    return [all subarrayWithRange:NSMakeRange(MIN(a, b), MAX(a, b) - MIN(a, b) + 1)];
}

// The row at the mouse, or the nearest one above it.
- (NSInteger)rowAt:(NSEvent *)e {
    NSView *doc = _stack.superview;
    CGFloat y = [doc convertPoint:e.locationInWindow fromView:nil].y;
    NSInteger row = kTitleTag;
    for (NSNumber *t in [self selectable]) {
        NSView *v = [self viewFor:t.integerValue];
        if (NSMinY([doc convertRect:v.bounds fromView:v]) <= y) row = t.integerValue;
    }
    return row;
}

- (void)selectFrom:(NSInteger)from to:(NSInteger)to {
    if (from == _selFrom && to == _selTo) return;
    for (NSNumber *t in [self selected]) [self viewFor:t.integerValue].layer.backgroundColor = nil;
    _selFrom = from;
    _selTo = to;
    if (from != NSNotFound) _active = from;
    for (NSNumber *t in [self selected]) {
        NSView *v = [self viewFor:t.integerValue];
        v.wantsLayer = YES;
        v.layer.cornerRadius = 4;
        v.layer.backgroundColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.3].CGColor;
    }
    if (to == NSNotFound) return;
    NSView *end = [self viewFor:to];
    [end scrollRectToVisible:end.bounds];
}

- (void)takeRows { [self.window makeFirstResponder:self]; }

- (BOOL)resignFirstResponder {
    [self selectFrom:NSNotFound to:NSNotFound];
    return YES;
}

- (void)selectAllRows {
    NSArray<NSNumber *> *all = [self selectable];
    [self takeRows];
    [self selectFrom:all.firstObject.integerValue to:all.lastObject.integerValue];
}
- (void)selectAll:(id)sender { [self selectAllRows]; }

// The window makes a clicked field active before the field gets the click: note the one before it.
- (void)fieldActive:(NSInteger)tag {
    _before = _active;
    _active = tag;
}

// ⇧-click: from the row being edited (or where the selection began) to this one.
- (BOOL)extendTo:(NSInteger)tag {
    NSInteger from = _before;
    if (tag == kAddTag || ![[self selectable] containsObject:@(from)]) return NO;
    [self takeRows];
    [self selectFrom:from to:tag];
    return YES;
}

// Dragging from beside the text.
- (void)mouseDown:(NSEvent *)e {
    [self selectFrom:NSNotFound to:NSNotFound];
    _dragFrom = [self rowAt:e];
}
- (void)mouseDragged:(NSEvent *)e {
    if (self.window.firstResponder != self) [self takeRows];
    [self selectFrom:_dragFrom to:[self rowAt:e]];
}

- (void)keyDown:(NSEvent *)e { [self interpretKeyEvents:@[ e ]]; }
- (void)insertText:(id)s { }
- (void)extend:(NSInteger)dir {
    NSArray<NSNumber *> *all = [self selectable];
    NSUInteger i = [all indexOfObject:@(_selTo)];
    if (i == NSNotFound || (dir < 0 && i == 0) || (dir > 0 && i + 1 >= all.count)) return;
    [self selectFrom:_selFrom to:all[i + dir].integerValue];
}
- (void)moveUpAndModifySelection:(id)s { [self extend:-1]; }
- (void)moveDownAndModifySelection:(id)s { [self extend:1]; }
- (void)leaveRows {
    if (self.hasRows) [self focus:_selTo caret:-1];
}
- (void)moveUp:(id)s { [self leaveRows]; }
- (void)moveDown:(id)s { [self leaveRows]; }
- (void)insertNewline:(id)s { [self leaveRows]; }
- (void)cancelOperation:(id)s {
    if (self.hasRows) [self leaveRows];
    else [self.nextResponder tryToPerform:_cmd with:s];
}

// As in the file (Markdown), indentation relative to the outermost selected item.
- (NSString *)selectedText {
    NSArray<NSNumber *> *sel = [self selected];
    NSMutableArray<NTItem *> *items = [NSMutableArray array];
    NSInteger min = kMaxLevel;
    for (NSNumber *t in sel)
        if (t.integerValue >= 0) min = MIN(min, _items[t.unsignedIntegerValue].level);
    for (NSNumber *t in sel) {
        if (t.integerValue < 0) continue;
        NTItem *it = _items[t.unsignedIntegerValue], *c = [NTItem new];
        c.text = it.text;
        c.done = it.done;
        c.level = it.level - min;
        [items addObject:c];
    }
    NSString *s = serializeList(_title, items, _mode);
    if (![sel containsObject:@(kTitleTag)]) s = [s substringFromIndex:_title.length + 1];
    return [s hasSuffix:@"\n"] ? [s substringToIndex:s.length - 1] : s;
}

- (void)copy:(id)sender {
    if (!self.hasRows) return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:[self selectedText] forType:NSPasteboardTypeString];
}
- (void)cut:(id)sender {
    [self copy:sender];
    [self delete:sender];
}

// Undo and redo both go back to the items as they were.
- (void)restore:(NSArray<NTItem *> *)items {
    [[_undo prepareWithInvocationTarget:self] restore:[self snapshot]];
    [_items setArray:items];
    [self rebuild];
    if (_onChange) _onChange();
}
- (NSArray<NTItem *> *)snapshot {
    NSMutableArray *a = [NSMutableArray array];
    for (NTItem *it in _items) {
        NTItem *c = [NTItem new];
        c.text = it.text;
        c.done = it.done;
        c.level = it.level;
        [a addObject:c];
    }
    return a;
}

// The title stays.
- (void)delete:(id)sender {
    NSMutableIndexSet *gone = [NSMutableIndexSet indexSet];
    for (NSNumber *t in [self selected])
        if (t.integerValue >= 0) [gone addIndex:t.unsignedIntegerValue];
    if (!gone.count) return;
    NSMutableArray<NTItem *> *left = [[self snapshot] mutableCopy];
    [left removeObjectsAtIndexes:gone];
    normalizeLevels(left);
    [self restore:left];
}
- (void)deleteBackward:(id)sender { [self delete:sender]; }
- (void)deleteForward:(id)sender { [self delete:sender]; }

- (BOOL)validateMenuItem:(NSMenuItem *)it {
    SEL a = it.action;
    return a == @selector(copy:) || a == @selector(cut:) || a == @selector(delete:) ? self.hasRows : YES;
}

- (NSMenu *)rowMenu {
    NSMenu *m = [NSMenu new];
    [m addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@""];
    [m addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@""];
    [m addItemWithTitle:@"Delete" action:@selector(delete:) keyEquivalent:@""];
    for (NSMenuItem *it in m.itemArray) it.target = self;
    return m;
}

// Several lines pasted into an item become items below it (an empty item is replaced). NO: a
// single line or the title – pasted as text.
- (BOOL)pasteLines:(NSString *)text at:(NSInteger)tag {
    if (tag == kTitleTag || !text) return NO;
    NSMutableArray<NTItem *> *new = [NSMutableArray array];
    for (NSString *l in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet])
        if ([l stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length) [new addObject:itemFromLine(l)];
    if (new.count < 2) return NO;
    NSUInteger at = tag == kAddTag ? [self appendOpen:@""] : (NSUInteger)tag;
    NSInteger level = _items[at].level;
    if (_items[at].text.length) at++;
    else [_items removeObjectAtIndex:at];
    for (NTItem *it in new) it.level = MIN(it.level + level, kMaxLevel);
    [_items insertObjects:new atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(at, new.count)]];
    [self restructure:(NSInteger)(at + new.count - 1) caret:-1];
    return YES;
}

// ---------- Moving and indenting ----------

// Moves the block [from, end) so it starts at model index `to` (an index outside the block).
- (NSUInteger)moveBlock:(NSUInteger)from end:(NSUInteger)end to:(NSUInteger)to {
    NSArray *block = [_items subarrayWithRange:NSMakeRange(from, end - from)];
    [_items removeObjectsInRange:NSMakeRange(from, end - from)];
    if (to > from) to -= end - from;
    [_items insertObjects:block atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(to, block.count)]];
    return to;
}

// Swaps item i (with its sub-items) with the previous/next sibling.
- (void)moveItem:(NSInteger)i by:(NSInteger)dir caret:(NSInteger)caret {
    NSUInteger end = [self subtreeEnd:(NSUInteger)i];
    NSInteger lvl = _items[i].level;
    if (dir < 0) {
        NSInteger j = i - 1;
        while (j >= 0 && _items[j].level > lvl) j--;
        if (j < 0 || _items[j].level != lvl) return;
        NSUInteger at = [self moveBlock:(NSUInteger)i end:end to:(NSUInteger)j];
        [self restructure:(NSInteger)at caret:caret];
    } else {
        if (end >= _items.count || _items[end].level != lvl) return;
        NSUInteger end2 = [self subtreeEnd:end];
        NSUInteger at = [self moveBlock:(NSUInteger)i end:end to:end2];
        [self restructure:(NSInteger)at caret:caret];
    }
}

- (void)indent:(NSInteger)i by:(NSInteger)d caret:(NSInteger)caret {
    NSUInteger end = [self subtreeEnd:(NSUInteger)i];
    NSInteger lvl = _items[i].level;
    if (d > 0 && (i == 0 || lvl > _items[i - 1].level || lvl >= kMaxLevel)) return; // needs an item above to go under
    if (d < 0 && lvl == 0) return;
    for (NSUInteger k = (NSUInteger)i; k < end; k++) _items[k].level += d;
    [self restructure:i caret:caret];
}

// Drag via the handle: insertion line between rows, drop moves the item with its sub-items.
- (void)drag:(NTHandle *)h event:(NSEvent *)e done:(BOOL)done {
    NSUInteger i = (NSUInteger)h.index;
    if (i >= _items.count) return;
    NSView *doc = _stack.superview;
    NSPoint p = [doc convertPoint:e.locationInWindow fromView:nil];
    // rows of the same section (open or checked), in display order
    BOOL open = [self shownOpen:i];
    NSMutableArray<NSNumber *> *order = [NSMutableArray array];
    for (NSUInteger k = 0; k < _items.count; k++)
        if (_rows[@(k)] && [self shownOpen:k] == open) [order addObject:@(k)];
    NSUInteger end = [self subtreeEnd:i];
    // target: before the first row whose middle is below the mouse
    NSInteger target = -1; // model index to insert before, -1 = after the last row of the section
    CGFloat lineY = 0;
    for (NSNumber *k in order) {
        NSRect r = [doc convertRect:_rows[k].bounds fromView:_rows[k]];
        lineY = NSMaxY(r);
        if (p.y < NSMidY(r)) {
            target = k.integerValue;
            lineY = NSMinY(r);
            break;
        }
    }
    if (!done) {
        _dropLine.frame = NSMakeRect(NSMinX(_stack.frame), lineY - 1, NSWidth(_stack.frame), 2);
        _dropLine.hidden = NO;
        return;
    }
    _dropLine.hidden = YES;
    if (target >= (NSInteger)i && target <= (NSInteger)end) return; // onto itself
    NSUInteger to = target < 0 ? [self subtreeEnd:[order.lastObject unsignedIntegerValue]] : (NSUInteger)target;
    if (to >= i && to <= end) return;
    NSInteger newLevel = target >= 0 ? _items[target].level : 0;
    NSInteger delta = newLevel - _items[i].level;
    for (NSUInteger k = i; k < end; k++) _items[k].level += delta;
    NSUInteger at = [self moveBlock:i end:end to:to];
    [self restructure:(NSInteger)at caret:-1];
}

// Neighbouring field in display order (title, items, “+ List item”, checked items).
- (NSInteger)neighbour:(NSInteger)tag dir:(NSInteger)dir {
    NSUInteger idx = [_visible indexOfObject:@(tag)];
    if (idx == NSNotFound) return NSNotFound;
    NSInteger n = (NSInteger)idx + dir;
    return n >= 0 && n < (NSInteger)_visible.count ? _visible[n].integerValue : NSNotFound;
}

- (BOOL)control:(NSControl *)c textView:(NSTextView *)tv doCommandBySelector:(SEL)sel {
    NSInteger tag = c.tag;
    NSInteger caret = (NSInteger)tv.selectedRange.location;
    BOOL item = tag >= 0 && tag < (NSInteger)_items.count;
    NSEvent *ev = NSApp.currentEvent;
    NSEventModifierFlags mods = ev.type == NSEventTypeKeyDown ? ev.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask : 0;
    BOOL optCmd = (mods & NSEventModifierFlagOption) && (mods & NSEventModifierFlagCommand);
    if (item && optCmd && (ev.keyCode == 126 || ev.keyCode == 125)) { // ⌥⌘↑ ⌥⌘↓: move
        [self moveItem:tag by:ev.keyCode == 126 ? -1 : 1 caret:caret];
        return YES;
    }
    if (sel == @selector(moveUp:) || sel == @selector(moveDown:)) {
        NSInteger n = [self neighbour:tag dir:sel == @selector(moveUp:) ? -1 : 1];
        if (n != NSNotFound) [self focus:n caret:caret];
        return YES;
    }
    if (sel == @selector(insertTab:) && item) {
        [self indent:tag by:1 caret:caret];
        return YES;
    }
    if (sel == @selector(insertBacktab:) && item) {
        [self indent:tag by:-1 caret:caret];
        return YES;
    }
    if (sel == @selector(insertNewline:)) { // Enter: new item below
        if (tag == kTitleTag) {
            NSInteger n = [self neighbour:tag dir:1];
            if (n == kAddTag || n == NSNotFound) { // no items yet: start the first one
                NSUInteger at = [self appendOpen:@""];
                [self restructure:(NSInteger)at caret:0];
            } else {
                [self focus:n caret:-1];
            }
            return YES;
        }
        if (!item) return YES;
        NSUInteger at = (NSUInteger)tag + 1;
        if (![self shownOpen:(NSUInteger)tag]) { // from the checked section: a new open one at the end
            at = [self appendOpen:@""];
        } else {
            NTItem *it = [NTItem new];
            it.text = @"";
            // first child if the item has children, otherwise a sibling
            it.level = at < _items.count && _items[at].level > _items[tag].level ? _items[at].level : _items[tag].level;
            [_items insertObject:it atIndex:at];
        }
        [self restructure:(NSInteger)at caret:0];
        return YES;
    }
    if (sel == @selector(deleteBackward:) && item && tv.string.length == 0) {
        NSInteger prev = [self neighbour:tag dir:-1];
        NSUInteger end = [self subtreeEnd:(NSUInteger)tag];
        for (NSUInteger k = (NSUInteger)tag + 1; k < end; k++) _items[k].level--; // children move up a level
        [_items removeObjectAtIndex:(NSUInteger)tag];
        if (prev != NSNotFound && prev > tag) prev--;
        [self restructure:prev == NSNotFound ? kTitleTag : prev caret:-1];
        return YES;
    }
    return NO;
}
@end

// ---------- Text editor ----------
// Text notes are edited as the Markdown itself (nothing is lost or converted). Lists in them get
// some help: "- [ ]" boxes toggle on click, Enter continues a list, Tab/⇧Tab indent; checked
// items stay where they are (no checked section) and are struck through once done.

static NSRegularExpression *listLineRE(void) { // 1 indent, 2 marker, 3 box (to-do), 4 text
    static NSRegularExpression *re;
    if (!re) re = [NSRegularExpression regularExpressionWithPattern:@"^([ \\t]*)([-*] (?:\\[([ xX])\\](?: |$))?|[-*]$)(.*)$" options:0 error:nil];
    return re;
}

@interface NTTextView : NSTextView
@property BOOL lists; // text note: list help on
@end

@implementation NTTextView
// Range of the box character (" " or "x") of the to-do line at a point, location NSNotFound if none.
- (NSRange)boxAt:(NSPoint)p {
    NSRange none = NSMakeRange(NSNotFound, 0);
    NSLayoutManager *lm = self.layoutManager;
    NSPoint q = NSMakePoint(p.x - self.textContainerOrigin.x, p.y - self.textContainerOrigin.y);
    if (!self.string.length) return none;
    NSUInteger g = [lm glyphIndexForPoint:q inTextContainer:self.textContainer fractionOfDistanceThroughGlyph:NULL];
    NSRect r = [lm boundingRectForGlyphRange:NSMakeRange(g, 1) inTextContainer:self.textContainer];
    if (!NSPointInRect(q, NSInsetRect(r, -2, -2))) return none;
    NSUInteger ci = [lm characterIndexForGlyphAtIndex:g];
    NSString *str = self.string;
    NSRange line = [str lineRangeForRange:NSMakeRange(ci, 0)];
    if (line.location == 0) return none; // title
    NSString *l = [[str substringWithRange:line] stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
    NSTextCheckingResult *m = [listLineRE() firstMatchInString:l options:0 range:NSMakeRange(0, l.length)];
    if (!m || [m rangeAtIndex:3].location == NSNotFound) return none;
    NSRange box = [m rangeAtIndex:3];
    NSUInteger start = line.location + [m rangeAtIndex:2].location, end = line.location + box.location + 2;
    return ci >= start && ci < end ? NSMakeRange(line.location + box.location, 1) : none;
}

- (void)mouseDown:(NSEvent *)e {
    if (_lists && self.editable && e.clickCount == 1) {
        NSRange box = [self boxAt:[self convertPoint:e.locationInWindow fromView:nil]];
        if (box.location != NSNotFound) {
            NSString *to = [[self.string substringWithRange:box] isEqualToString:@" "] ? @"x" : @" ";
            [self replace:box with:to];
            return;
        }
    }
    [super mouseDown:e];
}

// Undoable replacement that keeps the caret where it was (relative to the text around it).
- (void)replace:(NSRange)r with:(NSString *)s {
    if (![self shouldChangeTextInRange:r replacementString:s]) return;
    NSRange sel = self.selectedRange;
    [self.textStorage replaceCharactersInRange:r withString:s];
    [self didChangeText];
    NSInteger delta = (NSInteger)s.length - (NSInteger)r.length;
    if (sel.location >= NSMaxRange(r)) sel.location = (NSUInteger)((NSInteger)sel.location + delta);
    else if (sel.location > r.location) sel.location = MIN(sel.location, r.location + s.length);
    sel.length = MIN(sel.length, self.string.length - MIN(sel.location, self.string.length));
    self.selectedRange = NSMakeRange(MIN(sel.location, self.string.length), sel.length);
}

// The list line at the caret (not the title): match, line range without the newline.
- (NSTextCheckingResult *)listLineAtCaret:(NSRange *)lineOut {
    NSString *str = self.string;
    NSRange sel = self.selectedRange;
    NSRange line = [str lineRangeForRange:NSMakeRange(sel.location, 0)];
    if (line.location == 0) return nil;
    if (NSMaxRange(line) > line.location && [str characterAtIndex:NSMaxRange(line) - 1] == '\n') line.length--;
    *lineOut = line;
    NSString *l = [str substringWithRange:line];
    return [listLineRE() firstMatchInString:l options:0 range:NSMakeRange(0, l.length)];
}

// Enter continues a list (an empty item ends it), Tab/⇧Tab indent list items.
- (BOOL)listCommand:(SEL)sel {
    if (!_lists || self.selectedRange.length) return NO;
    NSRange line;
    NSTextCheckingResult *m = [self listLineAtCaret:&line];
    if (!m) return NO;
    NSString *indent = [self.string substringWithRange:NSMakeRange(line.location, [m rangeAtIndex:1].length)];
    BOOL todo = [m rangeAtIndex:3].location != NSNotFound;
    if (sel == @selector(insertNewline:)) {
        if ([m rangeAtIndex:4].length == 0) { // empty item: end the list
            [self replace:line with:@""];
            return YES;
        }
        [self insertText:[NSString stringWithFormat:@"\n%@%@", indent, todo ? @"- [ ] " : @"- "] replacementRange:self.selectedRange];
        return YES;
    }
    if (sel == @selector(insertTab:)) {
        if (indent.length < 10) [self replace:NSMakeRange(line.location, 0) with:@"  "];
        return YES;
    }
    if (sel == @selector(insertBacktab:)) {
        NSUInteger n = [indent hasPrefix:@"\t"] ? 1 : MIN(indent.length, (NSUInteger)2);
        if (n) [self replace:NSMakeRange(line.location, n) with:@""];
        return YES;
    }
    return NO;
}

// Insert a list (todo: to-do list) at the caret, or turn the selected lines into one
// (again: back to plain lines).
- (void)insertList:(BOOL)todo {
    NSString *str = self.string, *prefix = todo ? @"- [ ] " : @"- ";
    NSRange sel = self.selectedRange;
    NSRange lines = [str lineRangeForRange:sel];
    if (lines.location == 0) { // title line: start the list below it
        NSRange title = [str lineRangeForRange:NSMakeRange(0, 0)];
        if (NSMaxRange(lines) <= NSMaxRange(title)) {
            BOOL nl = title.length && [str characterAtIndex:NSMaxRange(title) - 1] == '\n';
            NSUInteger at = nl ? NSMaxRange(title) - 1 : NSMaxRange(title);
            [self replace:NSMakeRange(at, 0) with:[@"\n" stringByAppendingString:prefix]];
            self.selectedRange = NSMakeRange(at + 1 + prefix.length, 0);
            return;
        }
        lines = NSMakeRange(NSMaxRange(title), NSMaxRange(lines) - NSMaxRange(title));
    }
    BOOL nl = lines.length && [str characterAtIndex:NSMaxRange(lines) - 1] == '\n';
    NSString *block = [str substringWithRange:NSMakeRange(lines.location, lines.length - (nl ? 1 : 0))];
    NSArray<NSString *> *ls = [block componentsSeparatedByString:@"\n"];
    BOOL all = YES; // all lines are such items already → remove the marks
    for (NSString *l in ls) {
        NSTextCheckingResult *m = [listLineRE() firstMatchInString:l options:0 range:NSMakeRange(0, l.length)];
        BOOL isTodo = m && [m rangeAtIndex:3].location != NSNotFound;
        if ([l stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length && (!m || isTodo != todo)) all = NO;
    }
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *l in ls) {
        NSTextCheckingResult *m = [listLineRE() firstMatchInString:l options:0 range:NSMakeRange(0, l.length)];
        NSString *indent = m ? [l substringWithRange:[m rangeAtIndex:1]] : @"";
        NSString *text = m ? [l substringWithRange:[m rangeAtIndex:4]] : l;
        if (!m) { // keep the indentation of plain lines
            NSUInteger k = 0;
            while (k < l.length && ([l characterAtIndex:k] == ' ' || [l characterAtIndex:k] == '\t')) k++;
            indent = [l substringToIndex:k];
            text = [l substringFromIndex:k];
        }
        if (all) [out addObject:[indent stringByAppendingString:text]];
        else if (!text.length && ls.count > 1) [out addObject:l]; // blank line inside a selection
        else [out addObject:[NSString stringWithFormat:@"%@%@%@", indent, prefix, text]];
    }
    NSString *repl = [out componentsJoinedByString:@"\n"];
    NSRange r = NSMakeRange(lines.location, block.length);
    [self replace:r with:repl];
    self.selectedRange = ls.count == 1 ? NSMakeRange(r.location + repl.length, 0) : NSMakeRange(r.location, repl.length);
}
@end

// Styling of a text note (attributes only, the text stays as it is): bold title, dimmed list
// marks with a clickable box, done to-do items (item and sub-items checked) struck through.
static void styleText(NSTextStorage *ts, NSRange range) {
    NSString *str = ts.string;
    NSFont *body = [NSFont systemFontOfSize:13];
    [ts setAttributes:@{NSFontAttributeName : body, NSForegroundColorAttributeName : NSColor.labelColor} range:range];
    // lines of the range, with their to-do state, for "done" (= all deeper lines below checked)
    NSMutableArray<NSValue *> *lines = [NSMutableArray array];
    [str enumerateSubstringsInRange:range options:NSStringEnumerationByLines usingBlock:^(NSString *l, NSRange r, NSRange enc, BOOL *stop) {
      [lines addObject:[NSValue valueWithRange:r]];
    }];
    NSUInteger n = lines.count;
    NSInteger *level = calloc(n ?: 1, sizeof(NSInteger));
    signed char *box = calloc(n ?: 1, 1); // -1 no to-do, 0 open, 1 checked
    NSMutableArray *match = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) {
        NSRange r = lines[i].rangeValue;
        NSString *l = [str substringWithRange:r];
        NSTextCheckingResult *m = r.location ? [listLineRE() firstMatchInString:l options:0 range:NSMakeRange(0, l.length)] : nil;
        [match addObject:m ?: NSNull.null];
        box[i] = -1;
        if (m && [m rangeAtIndex:3].location != NSNotFound) box[i] = [[l substringWithRange:[m rangeAtIndex:3]] isEqualToString:@" "] ? 0 : 1;
        level[i] = m ? levelOf([l substringWithRange:[m rangeAtIndex:1]]) : -1;
    }
    for (NSUInteger i = 0; i < n; i++) {
        NSRange r = lines[i].rangeValue;
        if (r.location == 0) {
            [ts addAttribute:NSFontAttributeName value:[NSFont boldSystemFontOfSize:15] range:r];
            continue;
        }
        NSTextCheckingResult *m = match[i];
        if ((id)m == NSNull.null) continue;
        NSRange mark = NSMakeRange(r.location + [m rangeAtIndex:2].location, [m rangeAtIndex:2].length);
        [ts addAttribute:NSForegroundColorAttributeName value:NSColor.secondaryLabelColor range:mark];
        if (box[i] < 0) continue;
        [ts addAttribute:NSCursorAttributeName value:NSCursor.pointingHandCursor range:mark];
        BOOL done = box[i] == 1;
        for (NSUInteger k = i + 1; done && k < n && level[k] > level[i]; k++)
            if (box[k] == 0) done = NO;
        if (done) {
            NSRange rest = NSMakeRange(NSMaxRange(mark), NSMaxRange(r) - NSMaxRange(mark));
            [ts addAttributes:@{NSStrikethroughStyleAttributeName : @(NSUnderlineStyleSingle),
                                NSForegroundColorAttributeName : NSColor.tertiaryLabelColor}
                        range:rest];
        }
    }
    free(level);
    free(box);
}

// The part to restyle after an edit: the edited lines, grown to the whole list around them
// (a sub-item decides whether its parent is done).
static NSRange styleRange(NSString *str, NSRange edited) {
    NSRange r = [str lineRangeForRange:NSMakeRange(MIN(edited.location, str.length), MIN(edited.length, str.length - MIN(edited.location, str.length)))];
    BOOL (^isList)(NSRange) = ^BOOL(NSRange line) {
        NSString *l = [str substringWithRange:line];
        return [listLineRE() firstMatchInString:l options:0 range:NSMakeRange(0, l.length)] != nil;
    };
    while (r.location > 0) {
        NSRange prev = [str lineRangeForRange:NSMakeRange(r.location - 1, 0)];
        if (!isList(prev)) break;
        r = NSUnionRange(prev, r);
    }
    while (NSMaxRange(r) < str.length) {
        NSRange next = [str lineRangeForRange:NSMakeRange(NSMaxRange(r), 0)];
        if (!isList(next)) break;
        r = NSUnionRange(r, next);
    }
    return r;
}

// ---------- Controller ----------

@interface NTController : NSObject <NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextViewDelegate, NSTextFieldDelegate,
                                    NSPopoverDelegate, NSTextStorageDelegate,
                                    WKNavigationDelegate>
@end

static NSString *const kHotKeyKey = @"notes.hotKey"; // combo:<keyCode>:<NSEventModifierFlags>:<display>, none = off

static NSString *modeSymbol(NTMode m) {
    switch (m) {
    case NTModeTodo: return @"checklist";
    case NTModeList: return @"list.bullet";
    case NTModeMarkdown: return @"number";
    default: return @"text.alignleft";
    }
}

static id parseJSON(NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    return d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
}

static BOOL textual(NTMode m) { return m == NTModeText || m == NTModeMarkdown; }

static NTController *controller;

@implementation NTController {
    NSStatusItem *_item;
    NSPopover *_popover;
    NSPopUpButton *_accountPopup;
    NSOutlineView *_outline;
    NSScrollView *_textScroll;
    NTTextView *_text;
    NTListView *_list;
    NSButton *_modeButton, *_insertButton, *_syncButton; // _modeButton: preview / edit
    NSView *_conflictBar;
    NSRect _editorFrame;
    NSTextField *_status;
    NSButton *_delete;
    NSArray<NSDictionary *> *_tree;
    NSMutableSet<NSString *> *_expanded; // folder paths, per account
    BOOL _restoring;                     // expanding programmatically
    NSString *_current;                  // path of the open note
    NTMode _mode;                        // how the open note is shown
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *_order; // folder → custom order of names
    NSTimer *_saveTimer;                 // pending save after typing
    BOOL _pending;                       // unsaved changes in the editor
    NSRange _restyle;                    // text notes: range to style after the current edit
    WKWebView *_preview;                 // Markdown notes: rendered view (toggled with the type button)
    NSString *_baseText;                 // file content the editor started from (conflict check)
    id _resignObserver;
    NSTimer *_disarm;                    // “delete” confirmation runs out
    NSDateFormatter *_time, *_date;
}

- (instancetype)init {
    self = [super init];
    _restyle = NSMakeRange(NSNotFound, 0);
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
    configureSync();
    [self loadExpanded];
    __weak NTController *weakSelf = self;
    mb_notifications_route(@"notes.", ^(NSString *ident, NSString *action, NSDictionary *info) {
      [weakSelf notificationOpened:info];
    });
    mb_hotkey_register(kHotKeyKey, ^{ [weakSelf toggle]; });
    return self;
}

- (void)toggle {
    if (_popover.shown) [_popover close];
    else [self show];
}

- (void)clicked:(NSStatusBarButton *)sender {
    NSEvent *e = NSApp.currentEvent;
    if (e.type == NSEventTypeRightMouseUp || (e.modifierFlags & NSEventModifierFlagControl)) {
        [_popover close];
        NSMenu *m = mb_settings_menu();
        [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, NSHeight(sender.bounds) + 4) inView:sender];
        return;
    }
    [self toggle];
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

    NSButton *add = [self symbolButton:@"plus" tip:@"New note: text, to-do list, list or Markdown (⌘N: text)" action:@selector(addClicked:) x:6];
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
    _editorFrame = editor;
    // top right: sync, type, insert list / to-do list (text notes)
    _syncButton = [self symbolButton:@"arrow.triangle.2.circlepath" tip:@"Sync now" action:@selector(syncClicked) x:W - 32];
    _modeButton = [self symbolButton:@"number" tip:@"Preview" action:@selector(modeClicked) x:W - 60];
    _insertButton = [self symbolButton:@"plus" tip:@"Insert a to-do list or a list" action:@selector(insertClicked:) x:W - 92];
    for (NSButton *b in @[ _syncButton, _modeButton, _insertButton ]) {
        b.frame = NSMakeRect(NSMinX(b.frame), H - top + 6, 24, 22);
        [root addSubview:b];
    }
    _syncButton.hidden = YES; // only with a server
    _syncButton.wantsLayer = YES;

    _conflictBar = [self buildConflictBar:NSMakeRect(L + 1, H - top - 30, W - L - 1, 30)];
    _conflictBar.hidden = YES;
    [root addSubview:_conflictBar];

    _textScroll = [[NSScrollView alloc] initWithFrame:editor];
    _textScroll.hasVerticalScroller = YES;
    _textScroll.drawsBackground = NO;
    _text = [[NTTextView alloc] initWithFrame:_textScroll.bounds];
    _text.autoresizingMask = NSViewWidthSizable;
    _text.richText = NO;
    _text.allowsUndo = YES;
    _text.font = [NSFont systemFontOfSize:13];
    _text.textContainerInset = NSMakeSize(10, 4);
    _text.drawsBackground = NO;
    _text.automaticQuoteSubstitutionEnabled = NO;
    _text.automaticDashSubstitutionEnabled = NO;
    _text.delegate = self;
    _text.textStorage.delegate = self;
    _textScroll.documentView = _text;
    [root addSubview:_textScroll];

    _list = [[NTListView alloc] initWithFrame:editor];
    _list.hidden = YES;
    __weak NTController *weakSelf = self;
    _list.onChange = ^{ [weakSelf scheduleSave]; };
    [root addSubview:_list];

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
    notesSync(1);
    [self fillAccountPopup];
    [self reloadFromDisk];
    [self updateSyncButton];
    [NSApp activateIgnoringOtherApps:YES];
    [_popover showRelativeToRect:_item.button.bounds ofView:_item.button preferredEdge:NSRectEdgeMinY];
    if (textual(_mode) && !self.previewing) [_popover.contentViewController.view.window makeFirstResponder:_text];
}

- (void)popoverDidShow:(NSNotification *)n {
    if (self.previewing) [self updatePreview]; // the web view is dropped while closed
    NSWindow *w = _popover.contentViewController.view.window;
    if (_resignObserver || !w) return;
    __weak NTController *weakSelf = self;
    _resignObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidResignKeyNotification
                                                                      object:w
                                                                       queue:NSOperationQueue.mainQueue
                                                                  usingBlock:^(NSNotification *note) { [weakSelf leave]; }];
}

- (void)popoverDidClose:(NSNotification *)n {
    if (_resignObserver) [NSNotificationCenter.defaultCenter removeObserver:_resignObserver];
    _resignObserver = nil;
    [self leave];
    [_preview removeFromSuperview]; // ends its WebContent process
    _preview = nil;
}

// Closed or lost focus: save, and push local changes (sync only if there are any).
- (void)leave {
    [self saveNow];
    notesSync(0);
}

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
    if (_popover.shown) notesSync(1);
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
                        @"WebDAV folder. A Nextcloud share link (…/s/…) works too: leave the user empty and enter "
                        @"the share's password, if it has one.\nTip: use an app password (Nextcloud → Settings → Security).";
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
    // Share link: no user, the password only if the share has one.
    BOOL share = [url rangeOfString:@"^(https?://)?[^/]+(/index\\.php)?/s/[A-Za-z0-9]+/?$"
                            options:NSRegularExpressionSearch]
                     .location != NSNotFound;
    if (!url.length || (!share && (!user.length || !fields[3].stringValue.length))) {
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
    [NSUserDefaults.standardUserDefaults removeObjectForKey:[@"notes.order." stringByAppendingString:aid]];
    keychainSetPassword(aid, nil);
    notesRemoveAccount((char *)cs(aid));
    [NSNotificationCenter.defaultCenter postNotificationName:kAdvancedSettingsChanged object:nil];
}

// ---------- Tree ----------

- (NSString *)expandedKey { return [@"notes.expanded." stringByAppendingString:activeID()]; }

- (NSString *)orderKey { return [@"notes.order." stringByAppendingString:activeID()]; }

// Per-account view state: expanded folders and the custom order (only on this Mac, not synced).
- (void)loadExpanded {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSArray *a = [d arrayForKey:[self expandedKey]];
    _expanded = [NSMutableSet setWithArray:[a isKindOfClass:NSArray.class] ? a : @[]];
    NSDictionary *o = [d dictionaryForKey:[self orderKey]];
    _order = [NSMutableDictionary dictionaryWithDictionary:[o isKindOfClass:NSDictionary.class] ? o : @{}];
}

- (void)saveExpanded {
    [NSUserDefaults.standardUserDefaults setObject:_expanded.allObjects forKey:[self expandedKey]];
}

- (void)saveOrder { [NSUserDefaults.standardUserDefaults setObject:_order forKey:[self orderKey]]; }

static NSString *parentOf(NSString *p) { return p.stringByDeletingLastPathComponent; }

// Children in the custom order: stored names first (in that order), the rest after them in
// the store's order (folders, then notes, alphabetical).
- (NSArray<NSDictionary *> *)ordered:(NSArray<NSDictionary *> *)nodes folder:(NSString *)folder {
    NSArray<NSString *> *stored = _order[folder];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:nodes.count];
    for (NSDictionary *n in nodes) {
        NSMutableDictionary *m = [n mutableCopy];
        if ([n[@"type"] isEqualToString:@"folder"]) m[@"children"] = [self ordered:n[@"children"] ?: @[] folder:n[@"path"]];
        [out addObject:m];
    }
    if (!stored.count) return out;
    NSMutableDictionary<NSString *, NSNumber *> *rank = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < stored.count; i++) rank[stored[i]] = @(i);
    NSMutableArray *known = [NSMutableArray array], *rest = [NSMutableArray array];
    for (NSDictionary *n in out) [(rank[[n[@"path"] lastPathComponent]] ? known : rest) addObject:n];
    [known sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
      return [rank[[a[@"path"] lastPathComponent]] compare:rank[[b[@"path"] lastPathComponent]]];
    }];
    return [known arrayByAddingObjectsFromArray:rest];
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
    _tree = [self ordered:[a isKindOfClass:NSArray.class] ? a : @[] folder:@""];
    if (_current && ![self find:_current in:_tree]) _current = nil;
    _restoring = YES;
    [_outline reloadData];
    [self expandSaved:_tree];
    _restoring = NO;
    [self selectPath:_current];
    [self showStatus];
    [self updateConflictBar];
}

- (void)showStatus {
    if (_disarm) return; // the delete confirmation is shown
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
        BOOL conflict = [item[@"conflict"] boolValue];
        if (conflict) v.textField.stringValue = [@"⚠︎ " stringByAppendingString:item[@"name"] ?: @""];
        v.textField.textColor = conflict ? NSColor.systemOrangeColor : NSColor.labelColor;
        v.toolTip = conflict ? @"Conflict with the server version – open the note to resolve it" : nil;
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
    // custom order: same folder → keep the place under the new name, else drop it there
    NSString *fromParent = parentOf(from), *toParent = parentOf(to);
    NSMutableArray *list = [_order[fromParent] mutableCopy];
    NSUInteger i = [list indexOfObject:from.lastPathComponent];
    if (i != NSNotFound) {
        if ([fromParent isEqualToString:toParent]) list[i] = to.lastPathComponent;
        else [list removeObjectAtIndex:i];
        _order[fromParent] = list;
    }
    for (NSString *k in _order.allKeys) // order lists of the moved folder and its subfolders
        if ([k isEqualToString:from] || [k hasPrefix:pre]) {
            NSArray *v = _order[k];
            [_order removeObjectForKey:k];
            _order[[to stringByAppendingString:[k substringFromIndex:from.length]]] = v;
        }
    [self saveOrder];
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
    if (index == NSOutlineViewDropOnItemIndex) // onto a note → into its folder
        while (target && !isFolder(target)) target = [ov parentForItem:target];
    NSString *dest = target ? target[@"path"] : @"";
    if ([dest isEqualToString:src] || [dest hasPrefix:[src stringByAppendingString:@"/"]]) return NSDragOperationNone;
    if (index == NSOutlineViewDropOnItemIndex) {
        if ([parentOf(src) isEqualToString:dest]) return NSDragOperationNone; // already there
        [ov setDropItem:target dropChildIndex:NSOutlineViewDropOnItemIndex];
    }
    return NSDragOperationMove;
}

// Drop onto a folder = move into it; drop between items = move there and/or reorder.
- (BOOL)outlineView:(NSOutlineView *)ov acceptDrop:(id<NSDraggingInfo>)info item:(NSDictionary *)item childIndex:(NSInteger)index {
    NSString *src = [info.draggingPasteboard stringForType:kNotePathType];
    if (!src) return NO;
    [self saveNow];
    NSString *dest = item ? item[@"path"] : @"";
    NSArray<NSDictionary *> *siblings = item ? item[@"children"] : _tree; // as shown, before the move
    NSString *to = src;
    if (![parentOf(src) isEqualToString:dest]) {
        to = take(notesMove((char *)cs(src), (char *)cs(dest)));
        if (!to) return NO;
        [self movedPath:src to:to];
    }
    if (index != NSOutlineViewDropOnItemIndex) {
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        NSInteger at = index;
        for (NSUInteger i = 0; i < siblings.count; i++) {
            NSString *p = siblings[i][@"path"];
            if ([p isEqualToString:src]) {
                if ((NSInteger)i < index) at--;
                continue;
            }
            [names addObject:p.lastPathComponent];
        }
        [names insertObject:to.lastPathComponent atIndex:(NSUInteger)MAX(0, MIN(at, (NSInteger)names.count))];
        _order[dest] = names;
        [self saveOrder];
    }
    if (dest.length) [_expanded addObject:dest];
    [self saveExpanded];
    [self reloadTree];
    [self selectPath:to];
    return YES;
}

// ---------- Editing ----------

// Shows text in the editor for its type (derived from the content).
- (void)showEditor:(NSString *)text {
    NTMode m = (NTMode)notesKind((char *)cs(_current), (char *)cs(text)); // fixed at creation
    _mode = m;
    _textScroll.hidden = !textual(m);
    _list.hidden = textual(m);
    _modeButton.hidden = !_current;
    _insertButton.hidden = m != NTModeText || !_current; // no lists inside lists
    if (!textual(m)) [_list setNoteText:text mode:m];
    else {
        NSFont *font = m == NTModeMarkdown ? [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular] : [NSFont systemFontOfSize:13];
        _text.lists = m == NTModeText;
        _text.font = font;
        _text.typingAttributes = @{NSFontAttributeName : font, NSForegroundColorAttributeName : NSColor.labelColor};
        _text.string = text;
        [self applyStyle];
        _text.selectedRange = NSMakeRange(0, 0);
        [_text.undoManager removeAllActions];
    }
    _text.editable = _current != nil;
    [self updatePreview];
}

// ---------- Markdown preview ----------

static NSString *const kPreviewKey = @"notes.markdownPreview";

- (BOOL)previewing { return _current && [NSUserDefaults.standardUserDefaults boolForKey:kPreviewKey]; }

// The # button switches every note between editing and the rendered view (remembered).
- (void)modeClicked {
    if (!_current) return;
    [self saveNow];
    [NSUserDefaults.standardUserDefaults setBool:!self.previewing forKey:kPreviewKey];
    [self updatePreview];
    if (self.previewing) return;
    if (textual(_mode)) [_text.window makeFirstResponder:_text];
    else [_list focusTitle];
}

// The preview's web view (and its WebContent process) exists only while the preview is shown.
- (void)updatePreview {
    BOOL on = self.previewing && _current;
    if (on && !_preview) {
        WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
        cfg.defaultWebpagePreferences.allowsContentJavaScript = NO;
        _preview = [[WKWebView alloc] initWithFrame:_textScroll.frame configuration:cfg];
        _preview.navigationDelegate = self;
        [_preview setValue:@NO forKey:@"drawsBackground"];
        [_textScroll.superview addSubview:_preview];
    } else if (!on && _preview) {
        [_preview removeFromSuperview];
        _preview = nil;
    }
    _textScroll.hidden = on || !textual(_mode);
    _list.hidden = on || textual(_mode);
    _insertButton.hidden = on || _mode != NTModeText || !_current;
    _modeButton.hidden = !_current;
    _modeButton.contentTintColor = on ? NSColor.controlAccentColor : nil;
    _modeButton.toolTip = on ? @"Preview – click to edit" : @"Click for the preview";
    if (!on) return;
    NSResponder *fr = _preview.window.firstResponder; // no typing into the hidden editor
    if ([fr isKindOfClass:NSView.class] && ([(NSView *)fr isDescendantOf:_textScroll] || [(NSView *)fr isDescendantOf:_list]))
        [_preview.window makeFirstResponder:nil];
    [_preview loadHTMLString:take(notesPreview((char *)cs(self.editorText))) ?: @"" baseURL:nil];
}

// Text notes: + offers the two lists to insert.
- (void)insertClicked:(NSButton *)sender {
    NSMenu *m = [NSMenu new];
    NSArray *titles = @[ @"Insert To-do List", @"Insert List" ], *symbols = @[ @"checklist", @"list.bullet" ];
    SEL actions[2] = {@selector(insertTodo), @selector(insertList)};
    for (NSUInteger i = 0; i < 2; i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:titles[i] action:actions[i] keyEquivalent:@""];
        it.target = self;
        it.image = [NSImage imageWithSystemSymbolName:symbols[i] accessibilityDescription:nil];
        [m addItem:it];
    }
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, NSHeight(sender.bounds) + 4) inView:sender];
}

// Links open in the browser; the preview itself only shows the note.
- (void)webView:(WKWebView *)wv decidePolicyForNavigationAction:(WKNavigationAction *)a decisionHandler:(void (^)(WKNavigationActionPolicy))done {
    if (a.navigationType == WKNavigationTypeLinkActivated) {
        NSURL *u = a.request.URL;
        if ([@[ @"http", @"https", @"mailto" ] containsObject:u.scheme.lowercaseString]) [NSWorkspace.sharedWorkspace openURL:u];
        done(WKNavigationActionPolicyCancel);
        return;
    }
    done(WKNavigationActionPolicyAllow);
}

// Styling (bold title, grey list marks) happens after an edit, not inside it: attributes set
// while the text storage processes an edit widen the edited range to whole lines, and the text
// system then puts the caret at its end – the start of the next line.
- (void)textStorage:(NSTextStorage *)ts
    willProcessEditing:(NSTextStorageEditActions)actions
                 range:(NSRange)r
        changeInLength:(NSInteger)delta {
    if (!(actions & NSTextStorageEditedCharacters) || _mode != NTModeText) return;
    BOOL first = _restyle.location == NSNotFound;
    if (!first) r = NSUnionRange(_restyle, r); // clamped in applyStyle
    _restyle = r;
    if (first) dispatch_async(dispatch_get_main_queue(), ^{ [self applyStyle]; }); // edits without textDidChange
}

- (void)applyStyle {
    NSRange r = _restyle;
    _restyle = NSMakeRange(NSNotFound, 0);
    NSTextStorage *ts = _text.textStorage;
    if (r.location == NSNotFound || _mode != NTModeText || !ts.length) return;
    r.location = MIN(r.location, ts.length);
    r.length = MIN(r.length, ts.length - r.location);
    NSArray *sel = _text.selectedRanges;
    [ts beginEditing];
    styleText(ts, styleRange(ts.string, r));
    [ts endEditing];
    _text.selectedRanges = sel;
}

// A copy: NSTextView's string is the live storage and changes with every keystroke – kept as
// _baseText it would silently follow the typing (every save a “conflict”, every reload a jump).
- (NSString *)editorText { return textual(_mode) ? [_text.string copy] : _list.noteText; }

- (void)open:(NSString *)p {
    [self saveNow];
    _current = p;
    NSString *t = take(notesRead((char *)cs(p))) ?: @"";
    [self showEditor:t];
    _baseText = t;
    [self selectPath:p];
    [self updateConflictBar];
}

- (void)textDidChange:(NSNotification *)n {
    [self applyStyle];
    [self scheduleSave];
}

- (BOOL)textView:(NSTextView *)tv doCommandBySelector:(SEL)sel { return tv == _text && [_text listCommand:sel]; }

- (NSMenu *)textView:(NSTextView *)tv menu:(NSMenu *)menu forEvent:(NSEvent *)e atIndex:(NSUInteger)i {
    if (_mode != NTModeText || !_current) return menu;
    [menu insertItem:NSMenuItem.separatorItem atIndex:0];
    NSArray *titles = @[ @"Insert To-do List", @"Insert List" ];
    SEL actions[2] = {@selector(insertTodo), @selector(insertList)};
    for (NSInteger k = 1; k >= 0; k--) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:titles[k] action:actions[k] keyEquivalent:@""];
        it.target = self;
        [menu insertItem:it atIndex:0];
    }
    return menu;
}

- (void)insertTodo {
    [_text.window makeFirstResponder:_text];
    [_text insertList:YES];
}

- (void)insertList {
    [_text.window makeFirstResponder:_text];
    [_text insertList:NO];
}

- (void)scheduleSave {
    _pending = YES;
    [_saveTimer invalidate];
    _saveTimer = [NSTimer scheduledTimerWithTimeInterval:0.6 target:self selector:@selector(saveNow) userInfo:nil repeats:NO];
}

// Saves pending changes. Updates only the note's row – the whole list only on a rename or a
// new conflict copy.
- (void)saveNow {
    [_saveTimer invalidate];
    _saveTimer = nil;
    if (!_pending) return;
    _pending = NO;
    if (!_current) return;
    NSString *text = self.editorText;
    NSDictionary *n = parseJSON(take(notesWrite((char *)cs(_current), (char *)cs(text), _baseText ? (char *)_baseText.UTF8String : NULL)));
    if (![n isKindOfClass:NSDictionary.class]) {
        _status.stringValue = @"⚠︎ Could not save";
        return;
    }
    _baseText = text;
    NSString *p = n[@"path"];
    BOOL wasConflict = [[self find:_current in:_tree][@"conflict"] boolValue], conflict = [n[@"conflict"] boolValue];
    if (![p isEqualToString:_current]) {
        [self movedPath:_current to:p];
        _current = p;
        [self reloadTree];
    } else if (conflict != wasConflict) {
        [self reloadTree];
    } else {
        [self updateNode:n];
    }
    if (conflict && !wasConflict) [self checkConflicts];
}

- (void)updateNode:(NSDictionary *)n {
    NSMutableDictionary *node = (NSMutableDictionary *)[self find:n[@"path"] in:_tree];
    if (![node isKindOfClass:NSMutableDictionary.class]) {
        [self reloadTree];
        return;
    }
    node[@"name"] = n[@"name"] ?: @"";
    node[@"mod"] = n[@"mod"] ?: @0;
    node[@"preview"] = n[@"preview"] ?: @"";
    [_outline reloadItem:node];
}

// Plus button: menu of the note types; ⌘N makes a text note.
- (void)addClicked:(NSButton *)sender {
    if (NSApp.currentEvent.type == NSEventTypeKeyDown) {
        [self addNote:NTModeText];
        return;
    }
    NSMenu *m = [NSMenu new];
    NSArray *names = @[ @"Text", @"To-do List", @"List", @"Markdown" ];
    for (NSInteger i = 0; i < 4; i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:names[i] action:@selector(addChosen:) keyEquivalent:@""];
        it.target = self;
        it.tag = i;
        it.image = [NSImage imageWithSystemSymbolName:modeSymbol(i) accessibilityDescription:nil];
        [m addItem:it];
    }
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, NSHeight(sender.bounds) + 4) inView:sender];
}

- (void)addChosen:(NSMenuItem *)it { [self addNote:it.tag]; }

// New note of a type; the type stays (notes/kinds.go).
- (void)addNote:(NTMode)kind {
    [self saveNow];
    NSString *folder = [self targetFolder];
    NSString *p = take(notesCreate((char *)cs(folder), kind));
    if (!p) return;
    if (folder.length) [_expanded addObject:folder];
    [self saveExpanded];
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kPreviewKey]; // a new note is for writing
    _current = p;
    [self reloadTree];
    [self open:p];
    if (!textual(_mode)) [_list focusTitle];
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
          [self showStatus];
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
        _pending = NO;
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

// Go changed something (what: 1 files, 2 status, 4 sync started/ended).
- (void)changed:(int)what {
    if (what & 4) [self updateSyncButton];
    if (_popover.shown) {
        if (what & 1) [self reloadFromDisk];
        else if (what & 2) [self showStatus];
    }
    if (what & 4) [self checkConflicts];
}

// Changed on disk (sync): replace only the part that differs, so the caret and the scroll
// position stay where they are. NO if the note's type changed (then the editor is rebuilt).
- (BOOL)patchEditor:(NSString *)t {
    if ((NTMode)notesKind((char *)cs(_current), (char *)cs(t)) != _mode) return NO;
    NSString *cur = [_text.string copy];
    NSUInteger a = cur.length, b = t.length, p = 0, q = 0;
    while (p < a && p < b && [cur characterAtIndex:p] == [t characterAtIndex:p]) p++;
    while (q < a - p && q < b - p && [cur characterAtIndex:a - 1 - q] == [t characterAtIndex:b - 1 - q]) q++;
    NSRange r = NSMakeRange(p, a - p - q);
    NSString *repl = [t substringWithRange:NSMakeRange(p, b - p - q)];
    NSRange sel = _text.selectedRange;
    NSInteger delta = (NSInteger)repl.length - (NSInteger)r.length;
    [_text.textStorage replaceCharactersInRange:r withString:repl];
    [self applyStyle];
    if (sel.location >= NSMaxRange(r)) sel.location = (NSUInteger)((NSInteger)sel.location + delta);
    else if (sel.location > r.location) sel.location = MIN(sel.location, r.location + repl.length);
    sel.location = MIN(sel.location, _text.string.length);
    sel.length = MIN(sel.length, _text.string.length - sel.location);
    _text.selectedRange = sel;
    [_text.undoManager removeAllActions]; // undo steps refer to the old text
    return YES;
}

// Refresh the tree, and the open note if it has no unsaved changes.
- (void)reloadFromDisk {
    [self reloadTree];
    if (_current && !_pending) {
        NSString *t = take(notesRead((char *)cs(_current)));
        if (t && ![t isEqualToString:_baseText]) {
            if (!textual(_mode) || ![self patchEditor:t]) [self showEditor:t];
            else if (self.previewing) [self updatePreview];
            _baseText = t;
        }
    } else if (!_current) {
        NSDictionary *first = [self firstNote:_tree];
        if (first) [self open:first[@"path"]];
        else [self showEditor:@""];
    }
}

// ---------- Sync button ----------

- (void)syncClicked {
    [self saveNow];
    notesSync(1);
}

// Shown with a server; turns (and is disabled) while a sync runs.
- (void)updateSyncButton {
    if (!_syncButton) return;
    _syncButton.hidden = accountWithID(activeID()) == nil;
    BOOL busy = notesSyncing() != 0;
    _syncButton.enabled = !busy;
    CALayer *l = _syncButton.layer;
    if (busy && ![l animationForKey:@"spin"]) {
        CGRect f = l.frame;
        l.anchorPoint = CGPointMake(0.5, 0.5);
        l.position = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        a.fromValue = @0;
        a.toValue = @(-2 * M_PI);
        a.duration = 1;
        a.repeatCount = HUGE_VALF;
        [l addAnimation:a forKey:@"spin"];
    } else if (!busy) {
        [l removeAnimationForKey:@"spin"];
    }
}

// ---------- Conflicts ----------

- (NSView *)buildConflictBar:(NSRect)frame {
    NSBox *bar = [[NSBox alloc] initWithFrame:frame];
    bar.boxType = NSBoxCustom;
    bar.borderWidth = 0;
    bar.contentViewMargins = NSZeroSize;
    bar.fillColor = [NSColor.systemOrangeColor colorWithAlphaComponent:0.15];
    NSTextField *label = [NSTextField labelWithString:@"⚠︎ Conflict with the server version"];
    label.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    label.toolTip = @"This note was changed here and on the server. The server version is kept as a "
                    @"note of its own named “… (conflict …)”.";
    [label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSMutableArray *views = [NSMutableArray arrayWithObject:label];
    NSArray *titles = @[ @"Keep Mine", @"Keep Server", @"Keep Both" ];
    NSArray *tips = @[ @"Keep this note as it is and delete the server version",
                       @"Replace this note with the server version", @"Keep the server version as a separate note" ];
    for (NSInteger i = 0; i < 3; i++) {
        NSButton *b = [NSButton buttonWithTitle:titles[i] target:self action:@selector(resolveClicked:)];
        b.controlSize = NSControlSizeSmall;
        b.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        b.tag = i;
        b.toolTip = tips[i];
        [views addObject:b];
    }
    NSStackView *s = [NSStackView stackViewWithViews:views];
    s.spacing = 6;
    s.edgeInsets = NSEdgeInsetsMake(0, 10, 0, 8);
    [s setCustomSpacing:12 afterView:label];
    s.frame = bar.contentView.bounds;
    s.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [bar.contentView addSubview:s];
    return bar;
}

// Shows the bar above the editor when the open note has a conflict.
- (void)updateConflictBar {
    if (!_conflictBar) return;
    BOOL show = _current && [[self find:_current in:_tree][@"conflict"] boolValue];
    if (show == !_conflictBar.hidden) return;
    _conflictBar.hidden = !show;
    NSRect f = _editorFrame;
    if (show) f.size.height -= NSHeight(_conflictBar.frame);
    _textScroll.frame = f;
    _list.frame = f;
    _preview.frame = f;
}

- (void)resolveClicked:(NSButton *)b {
    if (!_current || b.tag < 0 || b.tag > 2) return;
    [self saveNow];
    NSString *p = take(notesResolve((char *)cs(_current), (char *)cs(@[ @"mine", @"server", @"both" ][(NSUInteger)b.tag])));
    if (!p) {
        _status.stringValue = @"⚠︎ Could not resolve the conflict";
        return;
    }
    if (![p isEqualToString:_current]) [self movedPath:_current to:p];
    _current = p;
    [self reloadTree];
    NSString *t = take(notesRead((char *)cs(p))) ?: @"";
    if (![t isEqualToString:_baseText]) [self showEditor:t];
    _baseText = t;
}

// New conflicts: a notification, unless the notes are open in front (then the list shows them).
- (void)checkConflicts {
    NSArray *fresh = parseJSON(take(notesFreshConflicts()));
    if (![fresh isKindOfClass:NSArray.class] || !fresh.count) return;
    if (_popover.shown && _popover.contentViewController.view.window.isKeyWindow) return;
    if (!NSBundle.mainBundle.bundleIdentifier) return;
    NSString *first = fresh.firstObject;
    NSString *name = first.lastPathComponent.stringByDeletingPathExtension;
    UNMutableNotificationContent *c = [UNMutableNotificationContent new];
    c.title = @"Notes: sync conflict";
    c.body = fresh.count == 1 ? [NSString stringWithFormat:@"“%@” was changed here and on the server. Click to choose which version to keep.", name]
                              : [NSString stringWithFormat:@"“%@” and %lu more notes were changed here and on the server.", name,
                                                           (unsigned long)fresh.count - 1];
    c.userInfo = @{@"notesPath" : first, @"account" : activeID()};
    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:@"notes.conflict" content:c trigger:nil];
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                          completionHandler:^(BOOL granted, NSError *err) {
                            if (granted) [center addNotificationRequest:req withCompletionHandler:nil];
                          }];
}

- (void)notificationOpened:(NSDictionary *)info {
    NSString *p = info[@"notesPath"], *acc = info[@"account"];
    if (![p isKindOfClass:NSString.class]) return;
    if (!_popover.shown) [self show];
    if ([acc isEqualToString:activeID()] && [self find:p in:_tree]) [self open:p];
}

// ---------- Advanced Settings ----------

- (NSPopUpButton *)settingsPopup {
    NSPopUpButton *b = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    NSMenuItem *local = [[NSMenuItem alloc] initWithTitle:@"On this Mac" action:nil keyEquivalent:@""];
    local.representedObject = kLocalID;
    [b.menu addItem:local];
    for (NSDictionary *a in accounts()) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:([a[@"user"] length] ? [NSString stringWithFormat:@"%@ (%@)", a[@"name"], a[@"user"]] : a[@"name"])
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

void notes_did_change(int what) {
    dispatch_async(dispatch_get_main_queue(), ^{ [controller changed:what]; });
}

void notes_add_settings(SettingsSection section, SettingsRow row) {
    if (!controller) return;
    section(@"Notes");
    // Popup and buttons in two rows – side by side they don't fit the settings page.
    NSPopUpButton *popup = [controller settingsPopup];
    [popup.widthAnchor constraintLessThanOrEqualToConstant:280].active = YES;
    row(@"Notes on", popup,
        @"Where the notes are: only on this Mac, or synced with a WebDAV server (Nextcloud …). "
        @"Switch any time; each server keeps its own notes.");
    NSMutableArray *views = [NSMutableArray arrayWithObject:[NSButton buttonWithTitle:@"Add…" target:controller action:@selector(settingsAdd)]];
    if (![activeID() isEqualToString:kLocalID]) {
        [views addObject:[NSButton buttonWithTitle:@"Edit…" target:controller action:@selector(settingsEdit)]];
        [views addObject:[NSButton buttonWithTitle:@"Remove" target:controller action:@selector(settingsRemove)]];
    }
    NSStackView *buttons = [NSStackView stackViewWithViews:views];
    buttons.spacing = 6;
    row(@"", buttons, @"Add a WebDAV server, or edit or remove the one selected above");
    row(@"Shortcut", mb_hotkey_control(kHotKeyKey),
        @"Opens and closes the notes from anywhere. None by default (⌘⇧N is taken by Finder and browsers).");
    NSString *st = take(notesStatus());
    if (st.length) {
        NSTextField *t = [NSTextField wrappingLabelWithString:st];
        t.preferredMaxLayoutWidth = 280;
        t.textColor = NSColor.systemRedColor;
        row(@"Status", t, st);
    }
}
