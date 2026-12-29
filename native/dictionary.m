// The dictionary window: an editable view of mots.txt, saved at every change.
#include "native.h"

NSString *words_path(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Dicte/mots.txt"]; }

@interface Dictionary : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate>
@end
@implementation Dictionary {
    NSWindow *window;
    NSTableView *table;
    NSMutableArray<NSMutableArray<NSString *> *> *rows;
}

static NSString *trim(NSString *s) { return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]; }

- (void)load {
    rows = [NSMutableArray new];
    NSString *text = [NSString stringWithContentsOfFile:words_path() encoding:NSUTF8StringEncoding error:nil] ?: @"";
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSRange eq = [line rangeOfString:@"="];
        NSString *name = trim(eq.length ? [line substringToIndex:eq.location] : line), *heard = eq.length ? trim([line substringFromIndex:NSMaxRange(eq)]) : @"";
        if (name.length) [rows addObject:[@[ name, heard ] mutableCopy]];
    }
}
- (void)save {
    NSMutableString *out = [NSMutableString new];
    for (NSArray<NSString *> *r in rows) {
        if (r[0].length == 0) continue;
        [out appendString:r[0]];
        if (r[1].length) [out appendFormat:@" = %@", r[1]];
        [out appendString:@"\n"];
    }
    NSError *e = nil;
    if (![out writeToFile:words_path() atomically:YES encoding:NSUTF8StringEncoding error:&e]) [NSApp presentError:e];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)rows.count; }
- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)c row:(NSInteger)r {
    NSTableCellView *cell = [t makeViewWithIdentifier:c.identifier owner:self];
    if (!cell) {
        cell = [NSTableCellView new];
        cell.identifier = c.identifier;
        NSTextField *f = [NSTextField textFieldWithString:@""];
        f.bordered = NO;
        f.drawsBackground = NO;
        f.delegate = self;
        f.lineBreakMode = NSLineBreakByTruncatingTail;
        f.placeholderString = [c.identifier isEqual:@"0"] ? @"Nouveau mot" : @"Facultatif";
        f.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:f];
        cell.textField = f;
        [NSLayoutConstraint activateConstraints:@[
            [f.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4], [f.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4],
            [f.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor]
        ]];
    }
    cell.textField.stringValue = rows[(NSUInteger)r][(NSUInteger)c.identifier.integerValue];
    return cell;
}
- (void)controlTextDidEndEditing:(NSNotification *)n {
    NSTextField *f = n.object;
    NSInteger r = [table rowForView:f], c = [table columnForView:f];
    if (r < 0 || c < 0) return;
    // "=" and new lines separate entries in the file.
    NSString *v = [[f.stringValue stringByReplacingOccurrencesOfString:@"=" withString:@" "] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    rows[(NSUInteger)r][(NSUInteger)c] = trim(v);
    [self save];
}
- (void)change:(NSSegmentedControl *)s {
    [window makeFirstResponder:nil]; // commits a cell being edited
    if (s.selectedSegment == 0) {
        [rows addObject:[@[ @"", @"" ] mutableCopy]];
        [table reloadData];
        NSInteger r = (NSInteger)rows.count - 1;
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)r] byExtendingSelection:NO];
        [table scrollRowToVisible:r];
        [table editColumn:0 row:r withEvent:nil select:YES];
    } else if (table.selectedRow >= 0) {
        [rows removeObjectAtIndex:(NSUInteger)table.selectedRow];
        [table reloadData];
        [self save];
    }
}

- (NSWindow *)open {
    if (!window) {
        window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 460, 360)
                                             styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
        window.title = @"Dictionnaire";
        window.releasedWhenClosed = NO;
        window.minSize = NSMakeSize(360, 240);
        NSView *v = window.contentView;
        NSTextField *help = [NSTextField wrappingLabelWithString:@"Ajoute tes noms propres et tes mots techniques. À droite, note ce que Dicte écrit à la place, séparé par des virgules."];
        help.textColor = NSColor.secondaryLabelColor;
        help.frame = NSMakeRect(20, 306, 420, 36);
        help.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
        [v addSubview:help];
        table = [NSTableView new];
        table.rowHeight = 26;
        table.usesAlternatingRowBackgroundColors = YES;
        table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
        NSArray *titles = @[ @"Mot juste", @"Entendu à la place" ];
        for (NSUInteger i = 0; i < 2; i++) {
            NSTableColumn *c = [[NSTableColumn alloc] initWithIdentifier:@(i).stringValue];
            c.title = titles[i];
            c.width = i ? 230 : 160;
            [table addTableColumn:c];
        }
        table.dataSource = self;
        table.delegate = self;
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 52, 420, 246)];
        scroll.documentView = table;
        scroll.hasVerticalScroller = YES;
        scroll.borderType = NSBezelBorder;
        scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [v addSubview:scroll];
        NSSegmentedControl *s = [NSSegmentedControl segmentedControlWithImages:@[
            [NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:@"Ajouter un mot"], [NSImage imageWithSystemSymbolName:@"minus" accessibilityDescription:@"Supprimer le mot"]
        ] trackingMode:NSSegmentSwitchTrackingMomentary target:self action:@selector(change:)];
        s.frame = NSMakeRect(19, 16, 70, 24);
        [v addSubview:s];
        [window center];
    }
    [self load];
    [table reloadData];
    return window;
}
@end

static Dictionary *dictionary;
void dictionary_open(void) {
    if (!dictionary) dictionary = [Dictionary new];
    [[dictionary open] makeKeyAndOrderFront:nil];
    [NSApp activate];
}
