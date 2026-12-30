// The settings window (general, dictionary, history, cleanup) and first-run welcome sheet.
#import <ApplicationServices/ApplicationServices.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <ServiceManagement/ServiceManagement.h>
#include <fcntl.h>
#include <unistd.h>
#include "controls.h"
#include "native.h"

static const CGFloat WIDE = 580, TALL = 600, EDGE = 28, INNER = 524;
/// Enough for years of dictations, and still read at once.
static const NSUInteger HISTORY_BYTES = 8 << 20;
/// The cleanup services, in the order the app asks them.
static NSArray<NSString *> *services(void) { return @[ @"aius", @"cerebras", @"groq" ]; }
static NSArray<NSString *> *service_names(void) { return @[ @"Accès Aius", @"Cerebras", @"Groq" ]; }
static NSArray<NSString *> *service_help(void) { return @[ @"Sur invitation", @"Avec ta propre clé", @"Avec ta propre clé, en secours" ]; }
/// Where each service lets its user create a key.
static NSDictionary<NSString *, NSString *> *key_pages(void) { return @{@"aius" : @"https://aius.enzoneault.dev", @"groq" : @"https://console.groq.com/keys", @"cerebras" : @"https://cloud.cerebras.ai"}; }

static NSString *trim(NSString *s) { return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]; }

static NSTextField *wrapping_text(NSString *s, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *f = [NSTextField wrappingLabelWithString:s ?: @""];
    f.font = [NSFont systemFontOfSize:size weight:weight];
    f.textColor = color;
    f.selectable = NO;
    return f;
}

static CGFloat wrapped_height(NSString *s, CGFloat width, CGFloat font_size, NSFontWeight weight) {
    if (!s.length || width <= 0) return 0;
    NSTextField *f = wrapping_text(s, font_size, weight, ink());
    return ceil([f.cell cellSizeForBounds:NSMakeRect(0, 0, width, 10000)].height);
}

// ---- mots.txt: one line per word, `word = heard, heard` ----
@interface Word : NSObject
@property(copy) NSString *name, *heard;
@end
@implementation Word
@end

/// Nil when the file cannot be read, with the reason. A missing file is an empty list.
static NSMutableArray<Word *> *words_read(NSError **e) {
    NSError *why = nil;
    NSString *all = [NSString stringWithContentsOfFile:data_path(@"mots.txt") encoding:NSUTF8StringEncoding error:&why];
    if (!all && [why.domain isEqual:NSCocoaErrorDomain] && why.code == NSFileReadNoSuchFileError) all = @"";
    if (!all) { *e = why; return nil; }
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *line in [all componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSRange eq = [line rangeOfString:@"="];
        Word *w = [Word new];
        w.name = trim(eq.length ? [line substringToIndex:eq.location] : line);
        w.heard = eq.length ? trim([line substringFromIndex:NSMaxRange(eq)]) : @"";
        if (w.name.length) [out addObject:w];
    }
    return out;
}
static BOOL words_write(NSArray<Word *> *words, NSError **e) {
    NSMutableString *out = [NSMutableString new];
    for (Word *w in words) [out appendFormat:w.heard.length ? @"%@ = %@\n" : @"%@\n", w.name, w.heard];
    NSString *path = data_path(@"mots.txt");
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions : @0700} error:nil];
    return [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:e];
}
static NSArray<NSString *> *heard_list(NSString *heard) {
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *h in [heard componentsSeparatedByString:@","]) if (trim(h).length) [out addObject:trim(h)];
    return out;
}

// ---- history.jsonl, newest first ----
static NSArray<NSDictionary *> *history_read(void) {
    NSFileHandle *f = [NSFileHandle fileHandleForReadingAtPath:data_path(@"history.jsonl")];
    if (!f) return @[];
    unsigned long long size = 0;
    [f seekToEndReturningOffset:&size error:nil];
    [f seekToOffset:size > HISTORY_BYTES ? size - HISTORY_BYTES : 0 error:nil];
    NSData *d = [f readDataToEndOfFileAndReturnError:nil];
    NSMutableArray *out = [NSMutableArray new];
    const char *p = d.bytes, *end = p + d.length;
    while (p < end) { // by lines of bytes, so a file cut inside a character only loses its first line
        const char *stop = memchr(p, '\n', (size_t)(end - p)) ?: end;
        if (stop > p) {
            NSData *slice = [NSData dataWithBytesNoCopy:(void *)p length:(NSUInteger)(stop - p) freeWhenDone:NO];
            NSDictionary *one = [NSJSONSerialization JSONObjectWithData:slice options:0 error:nil];
            if ([one isKindOfClass:NSDictionary.class] && [one[@"clean"] isKindOfClass:NSString.class]) {
                NSMutableDictionary *copy = [one mutableCopy];
                NSString *rawLine = [[NSString alloc] initWithBytes:p length:(NSUInteger)(stop - p) encoding:NSUTF8StringEncoding];
                if (rawLine) copy[@"_line"] = rawLine;
                [out addObject:copy];
            }
        }
        p = stop < end ? stop + 1 : end;
    }
    return out.reverseObjectEnumerator.allObjects;
}

/// Removes only the latest line matching `target_line` from the full file on disk, keeping older and newly appended lines intact.
static BOOL history_delete_line(NSString *target_line) {
    if (!target_line.length) return NO;
    NSString *path = data_path(@"history.jsonl");
    NSData *raw = [NSData dataWithContentsOfFile:path];
    if (!raw.length) return NO;
    NSData *needle = [target_line dataUsingEncoding:NSUTF8StringEncoding];
    if (!needle.length) return NO;
    const char *bytes = raw.bytes, *nb = needle.bytes;
    size_t total = raw.length, nlen = needle.length;
    size_t match_start = SIZE_MAX, match_end = 0;
    size_t p = 0;
    while (p < total) {
        const char *nl = memchr(bytes + p, '\n', total - p);
        size_t line_end = nl ? (size_t)(nl - bytes) : total;
        size_t next = nl ? line_end + 1 : total;
        if (line_end - p == nlen && memcmp(bytes + p, nb, nlen) == 0) {
            match_start = p;
            match_end = next;
        }
        p = next;
    }
    if (match_start == SIZE_MAX) return NO;
    size_t kept = total - (match_end - match_start);
    if (kept == 0) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        return YES;
    }
    NSString *tmp = [path stringByAppendingString:@".tmp"];
    int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return NO;
    BOOL ok = YES;
    if (match_start > 0 && write(fd, bytes, match_start) != (ssize_t)match_start) ok = NO;
    if (ok && match_end < total && write(fd, bytes + match_end, total - match_end) != (ssize_t)(total - match_end)) ok = NO;
    close(fd);
    if (!ok) { unlink(tmp.fileSystemRepresentation); return NO; }
    return rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0;
}

static void request_mic_permission(void (^on_done)(void)) {
    AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (st == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                status_refresh();
                if (on_done) on_done();
            });
        }];
    } else {
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"]];
    }
}

static void request_ax_permission(void) {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES});
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

static NSString *provider_label(NSString *by) {
    if ([by isEqualToString:@"aius"]) return @"Aius";
    if ([by isEqualToString:@"cerebras"]) return @"Cerebras";
    if ([by isEqualToString:@"groq"]) return @"Groq";
    return nil;
}

static NSString *when(NSDictionary *one, BOOL expanded) {
    NSMutableArray *parts = [NSMutableArray new];
    if ([one[@"at"] isKindOfClass:NSNumber.class]) {
        NSDate *d = [NSDate dateWithTimeIntervalSince1970:[one[@"at"] doubleValue]];
        NSInteger minutes = (NSInteger)(-d.timeIntervalSinceNow / 60);
        if (minutes < 1) [parts addObject:@"À l’instant"];
        else if (minutes < 60) [parts addObject:[NSString stringWithFormat:@"Il y a %ld min", (long)minutes]];
        else {
            static NSDateFormatter *f;
            if (!f) f = [NSDateFormatter new];
            f.locale = [NSLocale localeWithLocaleIdentifier:@"fr_FR"];
            f.doesRelativeDateFormatting = YES;
            f.dateStyle = NSDateFormatterMediumStyle;
            f.timeStyle = NSDateFormatterShortStyle;
            NSString *s = [f stringFromDate:d];
            [parts addObject:[[s substringToIndex:1].localizedUppercaseString stringByAppendingString:[s substringFromIndex:1]]];
        }
    }
    if ([one[@"audio_ms"] isKindOfClass:NSNumber.class]) [parts addObject:[NSString stringWithFormat:@"%ld s de voix", lround([one[@"audio_ms"] doubleValue] / 1000)]];
    NSString *by = [one[@"by"] isKindOfClass:NSString.class] ? one[@"by"] : @"";
    if ([by isEqualToString:@"brut"]) [parts addObject:@"sans nettoyage"];
    else if (expanded && provider_label(by)) [parts addObject:provider_label(by)];
    return [parts componentsJoinedByString:@" · "];
}

static NSArray<NSString *> *word_tokens(NSString *s) {
    if (!s.length) return @[];
    NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:@" \t\n\r.,;:!?()[]{}\"'«»“”‘’/\\"];
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *part in [s componentsSeparatedByCharactersInSet:sep]) if (part.length) [out addObject:part];
    return out;
}

static NSString *fold_word(NSString *s) {
    return [[s stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch locale:NSLocale.currentLocale] lowercaseString];
}

/// Finds a high-confidence 1-word phonetic substitution between raw and clean (e.g. `Anouka` -> `Anouk`), or nil.
static NSDictionary<NSString *, NSString *> *suggest_dict_pair(NSString *raw, NSString *clean) {
    if (!raw.length || !clean.length) return nil;
    NSArray<NSString *> *rt = word_tokens(raw), *ct = word_tokens(clean);
    NSMutableSet<NSString *> *rfold = [NSMutableSet new], *cfold = [NSMutableSet new];
    for (NSString *w in rt) [rfold addObject:fold_word(w)];
    for (NSString *w in ct) [cfold addObject:fold_word(w)];
    for (NSString *cw in ct) {
        if (cw.length < 4) continue;
        NSString *cf = fold_word(cw);
        if ([rfold containsObject:cf]) continue;
        // Prefer capitalized words or distinctive terms corrected by cleanup/dictionary.
        unichar first = [cw characterAtIndex:0];
        BOOL cap = [[NSCharacterSet uppercaseLetterCharacterSet] characterIsMember:first];
        if (!cap) continue;
        NSString *prefix = cf.length >= 3 ? [cf substringToIndex:3] : cf;
        for (NSString *rw in rt) {
            if (rw.length < 4) continue;
            NSString *rf = fold_word(rw);
            if ([cfold containsObject:rf]) continue;
            NSInteger dlen = labs((NSInteger)rf.length - (NSInteger)cf.length);
            if (dlen <= 3 && [rf hasPrefix:prefix]) {
                return @{@"word" : cw, @"heard" : rw};
            }
        }
    }
    return nil;
}

static BOOL history_entry_matches(NSDictionary *one, NSArray<NSString *> *terms, NSInteger scope) {
    NSString *by = [one[@"by"] isKindOfClass:NSString.class] ? one[@"by"] : @"";
    BOOL is_raw = [by isEqualToString:@"brut"];
    if (scope == 1 && is_raw) return NO;
    if (scope == 2 && !is_raw) return NO;
    if (!terms.count) return YES;
    NSString *clean = [one[@"clean"] isKindOfClass:NSString.class] ? one[@"clean"] : @"";
    NSString *raw = [one[@"raw"] isKindOfClass:NSString.class] ? one[@"raw"] : @"";
    NSStringCompareOptions opts = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    for (NSString *t in terms) {
        BOOL in_clean = [clean rangeOfString:t options:opts].location != NSNotFound;
        BOOL in_raw = raw.length && [raw rangeOfString:t options:opts].location != NSNotFound;
        if (!in_clean && !in_raw) return NO;
    }
    return YES;
}

static CGFloat history_expanded_height(NSDictionary *one) {
    NSString *clean = [one[@"clean"] isKindOfClass:NSString.class] ? one[@"clean"] : @"";
    NSString *raw = [one[@"raw"] isKindOfClass:NSString.class] ? one[@"raw"] : @"";
    CGFloat w = INNER - 28;
    CGFloat clean_h = fmax(18, wrapped_height(clean, w, 13, NSFontWeightRegular));
    CGFloat y = 34 + clean_h;
    if (raw.length) {
        CGFloat raw_h = fmax(16, wrapped_height(raw, w, 12.5, NSFontWeightRegular));
        y += 10 + 1 + 8 + 16 + 4 + raw_h;
    }
    return y + 12 + 28 + 14;
}

static NSView *status_pill(NSString *label_text, NSColor *dot_color) {
    NSTextField *l = text([@"●  " stringByAppendingString:label_text], 12, NSFontWeightMedium, rgb(0xd4dbe4));
    NSMutableAttributedString *s = [l.attributedStringValue mutableCopy];
    [s addAttributes:@{NSForegroundColorAttributeName : dot_color, NSFontAttributeName : [NSFont systemFontOfSize:9], NSBaselineOffsetAttributeName : @1.2} range:NSMakeRange(0, 1)];
    l.attributedStringValue = s;
    [l sizeToFit];
    Pane *p = [[Pane alloc] initWithFrame:NSMakeRect(0, 0, ceil(l.frame.size.width) + 22, 26)];
    p.wantsLayer = YES;
    p.layer.cornerRadius = 13;
    p.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:high_contrast() ? 0.1 : 0.06].CGColor;
    p.layer.borderWidth = 1;
    p.layer.borderColor = [NSColor colorWithWhite:1 alpha:high_contrast() ? 0.3 : 0.1].CGColor;
    l.frameOrigin = NSMakePoint(11, round((26 - l.frame.size.height) / 2));
    [p addSubview:l];
    return p;
}

static NSView *icon_badge(NSString *symbol, CGFloat box, CGFloat pt) {
    Pane *p = [[Pane alloc] initWithFrame:NSMakeRect(0, 0, box, box)];
    p.wantsLayer = YES;
    p.layer.cornerRadius = 9;
    p.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:high_contrast() ? 0.09 : 0.05].CGColor;
    p.layer.borderWidth = 1;
    p.layer.borderColor = [NSColor colorWithWhite:1 alpha:high_contrast() ? 0.28 : 0.08].CGColor;
    NSImage *img = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil]
        imageWithSymbolConfiguration:[[NSImageSymbolConfiguration configurationWithPointSize:pt weight:NSFontWeightRegular]
            configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:soft()]]];
    NSImageView *iv = [NSImageView imageViewWithImage:img];
    iv.frame = NSMakeRect(round((box - img.size.width) / 2), round((box - img.size.height) / 2), img.size.width, img.size.height);
    [p addSubview:iv];
    return p;
}

@interface Settings : NSObject <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate>
@end
@implementation Settings {
    NSWindow *window;
    Pane *page;
    NSArray<Knob *> *tabs;
    NSInteger current;
    id contrast_obs;
    // General
    Caps *caps;
    Knob *change, *hold, *login, *missing_btn;
    NSPopUpButton *mic_popup;
    NSArray<NSDictionary<NSString *, NSString *> *> *mic_list;
    NSTextField *mic_help;
    NSUInteger heard_keys; // moves on at each recording and each key, so an old hint stays quiet
    NSTextField *shortcut_help, *taps_help, *login_help;
    NSArray<Knob *> *taps, *waves;
    Card *missing;
    NSTextField *missing_title, *missing_what;
    // Dictionary and history
    NSTableView *table;
    NSTextField *nothing, *trouble;
    Pane *dict_empty;
    Well *word, *heard, *find;
    Knob *add;
    NSString *editing; // the word being changed, or nil for a new one
    NSArray<Word *> *words;
    NSArray<NSDictionary *> *history, *found;
    NSDictionary *history_file; // its date and size when last read
    NSArray<Knob *> *history_scope_btns;
    NSInteger history_scope; // 0 Tout, 1 Propre, 2 Brut
    NSInteger expanded_row;
    Knob *erase;
    // Cleanup
    NSString *entering; // the service whose key is being typed
    NSString *key_trouble;
    BOOL checking;
    Well *key;
    Knob *cleanup_switch;
    NSArray<NSTextField *> *service_lines;
}

// ---- building ----
- (Card *)card:(CGFloat)y rows:(NSArray<NSNumber *> *)heights {
    CGFloat total = 0;
    NSMutableArray *cuts = [NSMutableArray new];
    for (NSNumber *h in heights) { if (total > 0) [cuts addObject:@(total)]; total += h.doubleValue; }
    Card *c = [[Card alloc] initWithFrame:NSMakeRect(EDGE, y, INNER, total)];
    c.cuts = cuts;
    [page addSubview:c];
    return c;
}
/// One row: a title, a line under it, and what sits on the right. Returns the line.
- (NSTextField *)row:(Card *)c at:(CGFloat)y height:(CGFloat)h title:(NSString *)title help:(NSString *)help right:(NSView *)right {
    CGFloat room = INNER - 48 - right.frame.size.width;
    NSTextField *t = text(title, 13, NSFontWeightRegular, ink()), *u = text(help ?: @"", 12, NSFontWeightRegular, soft());
    t.frame = NSMakeRect(14, y + (help ? h / 2 - 18 : h / 2 - 9), room, 18);
    u.frame = NSMakeRect(14, y + h / 2 + 1, room, 16);
    [c addSubview:t];
    if (help) [c addSubview:u];
    if (right) {
        NSSize s = right.frame.size;
        CGFloat inset = [right isKindOfClass:NSPopUpButton.class] ? 13 : 16;
        right.frameOrigin = NSMakePoint(INNER - inset - s.width, y + round((h - s.height) / 2));
        if (!right.accessibilityLabel.length) right.accessibilityLabel = title;
        [c addSubview:right];
    }
    return u;
}
- (void)heading:(NSString *)s at:(CGFloat)y {
    NSTextField *t = text(s, 13, NSFontWeightSemibold, rgb(0xc6ccd5));
    t.frame = NSMakeRect(EDGE + 2, y, 300, 18);
    [page addSubview:t];
}
- (Knob *)knob:(NSString *)title look:(Look)look action:(SEL)action {
    Knob *k = [Knob knob:title look:look target:self action:action];
    k.frameSize = k.intrinsicContentSize;
    return k;
}
static Pane *beside(NSArray<NSView *> *views, CGFloat gap) {
    Pane *p = [Pane new];
    CGFloat x = 0, tall = 0;
    for (NSView *v in views) tall = fmax(tall, v.frame.size.height);
    for (NSView *v in views) {
        v.frameOrigin = NSMakePoint(x, round((tall - v.frame.size.height) / 2));
        x += v.frame.size.width + gap;
        [p addSubview:v];
    }
    p.frameSize = NSMakeSize(x - gap, tall);
    return p;
}

- (void)general {
    [self heading:@"Dicter" at:108];
    Card *c = [self card:132 rows:@[ @52, @52, @52, @52 ]];
    caps = [[Caps alloc] initWithFrame:NSMakeRect(0, 0, 190, 32)];
    caps.accessibilityLabel = @"Raccourci";
    change = [self knob:@"Changer" look:LOOK_PUSH action:@selector(change)];
    shortcut_help = [self row:c at:0 height:52 title:@"Raccourci" help:@"" right:beside(@[ caps, change ], 12)];
    hold = [self knob:@"Maintenir pour parler" look:LOOK_SWITCH action:@selector(hold)];
    [self row:c at:52 height:52 title:@"Maintenir pour parler" help:@"Parle touches enfoncées, relâche pour coller" right:hold];
    NSMutableArray *t = [NSMutableArray new];
    for (NSString *name in @[ @"1 appui", @"2 appuis", @"Jamais" ]) {
        Knob *k = [self knob:name look:LOOK_SEGMENT action:@selector(taps:)];
        k.tag = t.count == 2 ? 0 : (NSInteger)t.count + 1;
        k.accessibilityLabel = [@"Mains libres : " stringByAppendingString:name];
        [t addObject:k];
    }
    taps = t;
    Pane *segments = beside(taps, 0);
    Well *groove = [[Well alloc] initWithFrame:NSMakeRect(0, 0, segments.frame.size.width + 6, 35)];
    segments.frameOrigin = NSMakePoint(3, 3);
    [groove addSubview:segments];
    taps_help = [self row:c at:104 height:52 title:@"Mains libres" help:@"" right:groove];

    mic_popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 204, 26) pullsDown:NO];
    mic_popup.font = [NSFont systemFontOfSize:12.5];
    mic_popup.target = self;
    mic_popup.action = @selector(mic_changed:);
    mic_popup.accessibilityLabel = @"Micro";
    mic_help = [self row:c at:156 height:52 title:@"Micro" help:@"" right:mic_popup];

    [self heading:@"Vague" at:354];
    NSMutableArray *w = [NSMutableArray new];
    for (NSInteger i = 0; i < 2; i++) {
        Knob *k = [Knob knob:i ? @"Points" : @"Soie" look:LOOK_WAVE target:self action:@selector(wave:)];
        k.tag = i;
        k.image = overlay_preview(i);
        k.accessibilityLabel = [@"Vague : " stringByAppendingString:k.title];
        k.frame = NSMakeRect(EDGE + i * (INNER / 2 + 6), 378, INNER / 2 - 6, 82);
        [page addSubview:k];
        [w addObject:k];
    }
    waves = w;

    c = [self card:472 rows:@[ @52 ]];
    login = [self knob:@"Ouvrir au démarrage du Mac" look:LOOK_SWITCH action:@selector(login)];
    login_help = [self row:c at:0 height:52 title:@"Ouvrir au démarrage du Mac" help:@"" right:login];

    missing = [self card:536 rows:@[ @50 ]];
    missing_btn = [self knob:@"Autoriser" look:LOOK_CHROME action:@selector(authorize)];
    missing_title = text(@"Il manque une autorisation", 13, NSFontWeightRegular, ink());
    missing_what = text(@"", 12, NSFontWeightRegular, soft());
    CGFloat room = INNER - 48 - missing_btn.frame.size.width;
    missing_title.frame = NSMakeRect(14, 8, room, 18);
    missing_what.frame = NSMakeRect(14, 26, room, 16);
    missing_btn.frameOrigin = NSMakePoint(INNER - 16 - missing_btn.frame.size.width, 8);
    for (NSView *v in @[ missing_title, missing_what, missing_btn ]) [missing addSubview:v];
}

- (NSScrollView *)list:(NSRect)frame height:(CGFloat)row {
    Card *c = [[Card alloc] initWithFrame:frame];
    [page addSubview:c];
    table = [NSTableView new];
    table.headerView = nil;
    table.rowHeight = row;
    table.intercellSpacing = NSZeroSize;
    table.backgroundColor = NSColor.clearColor;
    table.style = NSTableViewStylePlain;
    table.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    table.focusRingType = NSFocusRingTypeNone;
    [table addTableColumn:[[NSTableColumn alloc] initWithIdentifier:@"0"]];
    table.tableColumns[0].width = INNER;
    table.dataSource = self;
    table.delegate = self;
    table.target = self;
    NSScrollView *s = [[NSScrollView alloc] initWithFrame:NSInsetRect(c.bounds, 0, 2)];
    s.drawsBackground = NO;
    s.hasVerticalScroller = YES;
    s.scrollerStyle = NSScrollerStyleOverlay;
    s.automaticallyAdjustsContentInsets = NO;
    s.documentView = table;
    [c addSubview:s];
    nothing = text(@"", 13, NSFontWeightRegular, soft());
    nothing.alignment = NSTextAlignmentCenter;
    nothing.frame = NSMakeRect(16, frame.size.height / 2 - 9, INNER - 32, 18);
    [c addSubview:nothing];
    return s;
}
- (void)dictionary {
    add = [self knob:@"Enregistrer" look:LOOK_CHROME action:@selector(add)];
    add.frameOrigin = NSMakePoint(EDGE + INNER - add.frame.size.width, 112);
    CGFloat w = (add.frame.origin.x - EDGE - 20) / 2;
    word = [Well well:NSMakeRect(EDGE, 112, w - 20, 34) hint:@"Mot à bien écrire" secret:NO target:self action:@selector(add)];
    heard = [Well well:NSMakeRect(EDGE + w - 10, 112, w + 20, 34) hint:@"Entendu comme (facultatif)" secret:NO target:self action:@selector(add)];
    heard.field.toolTip = @"Plusieurs façons : sépare-les par des virgules";
    word.field.delegate = heard.field.delegate = self;
    for (NSView *v in @[ word, heard, add ]) [page addSubview:v];
    trouble = text(@"", 12, NSFontWeightRegular, soft());
    trouble.frame = NSMakeRect(EDGE + 2, 152, INNER - 4, 16);
    [page addSubview:trouble];
    NSScrollView *sc = [self list:NSMakeRect(EDGE, 178, INNER, TALL - 178 - EDGE) height:46];
    table.action = @selector(pick);

    // Calm empty state inside the dictionary card when there are no words yet.
    NSView *card = sc.superview;
    dict_empty = [[Pane alloc] initWithFrame:NSMakeRect(24, round((card.bounds.size.height - 118) / 2), INNER - 48, 118)];
    NSView *badge = icon_badge(@"character.book.closed", 38, 16);
    badge.frameOrigin = NSMakePoint(round((dict_empty.bounds.size.width - 38) / 2), 0);
    NSTextField *t1 = text(@"Aucun mot pour l’instant", 13, NSFontWeightSemibold, ink());
    t1.alignment = NSTextAlignmentCenter;
    t1.frame = NSMakeRect(0, 50, dict_empty.bounds.size.width, 18);
    NSTextField *t2 = text(@"Ajoute un prénom ou un terme technique mal transcrit.", 12, NSFontWeightRegular, soft());
    t2.alignment = NSTextAlignmentCenter;
    t2.frame = NSMakeRect(0, 72, dict_empty.bounds.size.width, 16);
    NSTextField *t3 = text(@"Exemple : Maëlys entendu comme Maélis, Maëlis", 12, NSFontWeightRegular, rgb(0x8893a2));
    t3.alignment = NSTextAlignmentCenter;
    t3.frame = NSMakeRect(0, 94, dict_empty.bounds.size.width, 16);
    for (NSView *v in @[ badge, t1, t2, t3 ]) [dict_empty addSubview:v];
    dict_empty.hidden = YES;
    [card addSubview:dict_empty];
    [self edit:nil];
}
- (void)past {
    NSMutableArray<Knob *> *sb = [NSMutableArray new];
    NSArray<NSString *> *labels = @[ @"Tout", @"Propre", @"Brut" ];
    for (NSUInteger i = 0; i < labels.count; i++) {
        Knob *k = [self knob:labels[i] look:LOOK_SEGMENT action:@selector(history_filter:)];
        k.tag = (NSInteger)i;
        k.accessibilityLabel = [@"Filtre historique : " stringByAppendingString:labels[i]];
        [sb addObject:k];
    }
    history_scope_btns = sb;
    Pane *segs = beside(sb, 0);
    Well *groove = [[Well alloc] initWithFrame:NSMakeRect(EDGE + INNER - segs.frame.size.width - 6, 112, segs.frame.size.width + 6, 34)];
    segs.frameOrigin = NSMakePoint(3, 3);
    [groove addSubview:segs];
    [page addSubview:groove];

    find = [Well well:NSMakeRect(EDGE, 112, groove.frame.origin.x - EDGE - 10, 34) hint:@"Chercher dans le texte nettoyé ou entendu" secret:NO target:nil action:NULL];
    find.field.delegate = self;
    [page addSubview:find];

    expanded_row = -1;
    [self list:NSMakeRect(EDGE, 160, INNER, TALL - 160 - 64) height:66];
    table.action = @selector(toggle_history_row);

    NSTextField *t = text(@"Gardé uniquement sur ce Mac · champs mot de passe exclus", 12, NSFontWeightRegular, soft());
    t.frame = NSMakeRect(EDGE + 2, TALL - 42, 370, 16);
    [page addSubview:t];
    erase = [self knob:@"Tout effacer…" look:LOOK_PUSH action:@selector(erase)];
    erase.frameOrigin = NSMakePoint(EDGE + INNER - erase.frame.size.width, TALL - 48);
    [page addSubview:erase];
}

static NSAttributedString *dot_status_line(NSColor *dot, NSString *body, NSColor *text_color) {
    NSMutableAttributedString *s = [[NSMutableAttributedString alloc] initWithString:[@"●  " stringByAppendingString:body]];
    [s addAttributes:@{NSForegroundColorAttributeName : dot, NSFontAttributeName : [NSFont systemFontOfSize:8.5], NSBaselineOffsetAttributeName : @1.3} range:NSMakeRange(0, 1)];
    [s addAttributes:@{NSForegroundColorAttributeName : text_color, NSFontAttributeName : [NSFont systemFontOfSize:12]} range:NSMakeRange(1, s.length - 1)];
    return s;
}

- (void)refresh_cleanup_lines {
    if (!cleanup_switch) return;
    cleanup_switch.state = cleanup_on();
    BOOL has_primary = NO; // a service listed before this one has a key
    for (NSUInteger i = 0; i < service_lines.count; i++) {
        NSTextField *line = service_lines[i];
        BOOL mine = [entering isEqual:services()[i]], known = key_known(services()[i]);
        if (mine && key_trouble) {
            line.stringValue = key_trouble;
            line.textColor = rgb(0xf0b49e);
        } else if (known) {
            NSDictionary<NSString *, NSNumber *> *h = provider_health(services()[i]);
            if (h && h[@"seen"].boolValue) {
                if (h[@"ok"].boolValue) {
                    line.attributedStringValue = dot_status_line(rgb(0x7fd3a5), [NSString stringWithFormat:@"Prêt · dernier appel %ld ms", (long)h[@"ms"].integerValue], soft());
                } else {
                    NSInteger st = h[@"status"].integerValue;
                    NSString *err = st > 0 ? [NSString stringWithFormat:@"Erreur HTTP %ld · dernier essai", (long)st] : @"Pas de réponse · dernier essai";
                    line.attributedStringValue = dot_status_line(rgb(0xf0b49e), err, rgb(0xf0b49e));
                }
            } else if (!has_primary) {
                line.attributedStringValue = dot_status_line(rgb(0x7fd3a5), @"Utilisé en premier · prêt", soft());
            } else {
                line.attributedStringValue = dot_status_line(rgb(0x8aa4c4), @"En veille · relais à 400 ms", soft());
            }
        } else {
            line.stringValue = service_help()[i];
            line.textColor = soft();
        }
        has_primary |= known;
    }
}

- (void)cleanup {
    Card *c = [self card:112 rows:@[ @58 ]];
    cleanup_switch = [self knob:@"Nettoyer le texte" look:LOOK_SWITCH action:@selector(cleanup:)];
    cleanup_switch.state = cleanup_on();
    [self row:c at:0 height:58 title:@"Nettoyer le texte" help:@"Enlève les euh et les répétitions, remet la ponctuation" right:cleanup_switch];
    [self heading:@"Services" at:188];
    c = [self card:214 rows:@[ @66, @66, @66 ]];
    NSArray<NSString *> *names = service_names();
    NSMutableArray<NSTextField *> *lines = [NSMutableArray new];
    key = nil;
    for (NSUInteger i = 0; i < services().count; i++) {
        BOOL mine = [entering isEqual:services()[i]], known = key_known(services()[i]);
        NSView *right;
        if (mine) {
            key = [Well well:NSMakeRect(0, 0, 185, 34) hint:@"Colle ta clé" secret:YES target:self action:@selector(save_key)];
            key.field.delegate = self;
            key.field.enabled = !checking;
            Knob *save = [self knob:checking ? @"Vérification…" : @"Enregistrer" look:LOOK_CHROME action:@selector(save_key)];
            save.enabled = !checking;
            right = beside(@[ key, save ], 10);
        } else {
            NSTextField *state = text(known ? @"●  Clé enregistrée" : @"Aucune clé", 13, NSFontWeightRegular, known ? rgb(0xc8d0da) : soft());
            if (known) {
                NSMutableAttributedString *s = [state.attributedStringValue mutableCopy];
                [s addAttributes:@{NSForegroundColorAttributeName : rgb(0x7fd3a5), NSFontAttributeName : [NSFont systemFontOfSize:9], NSBaselineOffsetAttributeName : @1.5} range:NSMakeRange(0, 1)];
                state.attributedStringValue = s;
            }
            [state sizeToFit];
            Knob *b = [self knob:known ? @"Changer" : @"Ajouter" look:LOOK_PUSH action:@selector(enter_key:)];
            b.identifier = services()[i];
            b.accessibilityLabel = [NSString stringWithFormat:@"%@ la clé %@", known ? @"Changer" : @"Ajouter", names[i]];
            right = beside(@[ state, b ], 14);
        }
        NSTextField *line = [self row:c at:66 * i height:66 title:names[i] help:service_help()[i] right:right];
        [lines addObject:line];
        Knob *site = [self knob:known ? @"Console" : @"Créer une clé" look:LOOK_SITE action:@selector(open_site:)];
        site.identifier = services()[i];
        site.accessibilityLabel = [NSString stringWithFormat:@"%@ %@ dans le navigateur", known ? @"Ouvrir la console" : @"Créer une clé", names[i]];
        site.toolTip = key_pages()[services()[i]];
        CGFloat after = [names[i] sizeWithAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:13]}].width;
        site.frameOrigin = NSMakePoint(16 + ceil(after) + 6, 66 * i + 14);
        [c addSubview:site];
    }
    service_lines = lines;
    [self refresh_cleanup_lines];

    // Privacy card with strictly symmetrical 14 pt top and bottom padding.
    NSString *privacy_body = @"Ta voix reste sur ce Mac. Seul le texte dicté et les noms pertinents du dictionnaire partent vers Cerebras ou Groq, en passant par le relais Aius si tu as un accès. En cas d’échec, le texte brut est collé.";
    CGFloat body_w = INNER - 32;
    CGFloat body_h = wrapped_height(privacy_body, body_w, 12, NSFontWeightRegular);
    CGFloat priv_h = 14 + 18 + 6 + body_h + 14;
    Card *priv = [self card:434 rows:@[ @(priv_h) ]];
    NSImage *lock = [[NSImage imageWithSystemSymbolName:@"lock.shield" accessibilityDescription:nil]
        imageWithSymbolConfiguration:[[NSImageSymbolConfiguration configurationWithPointSize:12.5 weight:NSFontWeightMedium]
            configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:soft()]]];
    NSImageView *lv = [NSImageView imageViewWithImage:lock];
    lv.frame = NSMakeRect(16, 15, lock.size.width, lock.size.height);
    NSTextField *pt = text(@"Confidentialité", 13, NSFontWeightSemibold, ink());
    pt.frame = NSMakeRect(16 + ceil(lock.size.width) + 7, 14, 240, 18);
    NSTextField *pb = wrapping_text(privacy_body, 12, NSFontWeightRegular, soft());
    pb.frame = NSMakeRect(16, 38, body_w, body_h);
    for (NSView *v in @[ lv, pt, pb ]) [priv addSubview:v];
}

- (void)show:(NSInteger)n {
    shortcut_record_stop();
    if (n != PAGE_CLEANUP) entering = key_trouble = nil;
    [window makeFirstResponder:nil];
    current = n;
    Pane *old = page; // the control that asked for this may still be running
    dispatch_async(dispatch_get_main_queue(), ^{ (void)old; });
    [page removeFromSuperview];
    page = [[Pane alloc] initWithFrame:NSMakeRect(0, 0, WIDE, TALL)];
    table = nil;
    dict_empty = nil;
    cleanup_switch = nil;
    service_lines = nil;
    [window.contentView addSubview:page positioned:NSWindowBelow relativeTo:tabs[0]];
    for (Knob *t in tabs) t.state = t.tag == n;
    switch (n) {
    case PAGE_GENERAL: [self general]; break;
    case PAGE_DICTIONARY: [self dictionary]; break;
    case PAGE_HISTORY: [self past]; break;
    default: [self cleanup];
    }
    [self refresh];
}
- (void)tab:(Knob *)k { [self show:k.tag]; }

- (void)refresh_mics {
    if (!mic_popup) return;
    mic_list = audio_inputs();
    NSString *pref = audio_preferred_uid();
    [mic_popup removeAllItems];
    [mic_popup addItemWithTitle:@"Automatique"];
    mic_popup.lastItem.representedObject = @"";
    if (mic_list.count) {
        [mic_popup.menu addItem:NSMenuItem.separatorItem];
        for (NSDictionary<NSString *, NSString *> *dev in mic_list) {
            NSString *title = dev[@"bt"].boolValue ? [dev[@"name"] stringByAppendingString:@" (Bluetooth)"] : dev[@"name"];
            NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
            mi.representedObject = dev[@"uid"];
            [mic_popup.menu addItem:mi];
        }
    }
    NSInteger chosen = 0;
    if (pref.length) {
        for (NSInteger i = 0; i < mic_popup.numberOfItems; i++) {
            NSString *u = [mic_popup itemAtIndex:i].representedObject;
            if ([u isEqualToString:pref]) { chosen = i; break; }
        }
    }
    [mic_popup selectItemAtIndex:chosen];
    mic_help.stringValue = chosen == 0 ? @"Évite Bluetooth HFP automatiquement" : @"Micro choisi pour chaque dictée";
}

- (void)refresh_missing {
    if (current != PAGE_GENERAL || !missing) return;
    BOOL mic = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    BOOL keys = AXIsProcessTrusted();
    BOOL mod_loading = model_is_loading();
    BOOL mod = model_is_ready();
    status_refresh();
    missing.hidden = mic && keys && mod;
    if (!keys) {
        missing_title.stringValue = @"Il manque une autorisation";
        missing_what.stringValue = @"Accessibilité, pour le raccourci et le collage";
        missing_btn.title = @"Autoriser";
        missing_btn.hidden = NO;
    } else if (!mic) {
        missing_title.stringValue = @"Il manque une autorisation";
        missing_what.stringValue = @"Micro, pour t’entendre";
        missing_btn.title = @"Autoriser";
        missing_btn.hidden = NO;
    } else if (mod_loading) {
        missing_title.stringValue = @"Chargement du modèle vocal…";
        missing_what.stringValue = @"Prêt dans un instant";
        missing_btn.hidden = YES;
    } else if (model_downloading()) {
        missing_title.stringValue = @"Téléchargement du modèle vocal";
        missing_what.stringValue = model_download_status();
        missing_btn.title = @"Annuler";
        missing_btn.hidden = NO;
    } else {
        missing_title.stringValue = model_file_bytes() > 0 ? @"Modèle vocal illisible" : @"Modèle vocal absent";
        missing_what.stringValue = model_download_status() ?: [NSString stringWithFormat:@"%d Mo, à télécharger une seule fois", MODEL_MB];
        missing_btn.title = @"Télécharger";
        missing_btn.hidden = NO;
    }
    missing_btn.frameSize = missing_btn.intrinsicContentSize;
    missing_btn.frameOrigin = NSMakePoint(INNER - 16 - missing_btn.frame.size.width, 8);
}

/// Shows what is true now: files and permissions change outside this window.
- (void)refresh {
    if (current == PAGE_GENERAL) {
        if (caps.recording) { // any other control ends the recording
            shortcut_record_stop();
            shortcut_help.stringValue = @"";
        }
        caps.recording = NO;
        caps.keys = shortcut_caps();
        change.title = @"Changer";
        change.accessibilityLabel = @"Changer le raccourci";
        if (!shortcut_help.stringValue.length) shortcut_help.stringValue = @"Une ou plusieurs touches";
        hold.state = shortcut_hold();
        NSInteger n = shortcut_taps();
        for (Knob *k in taps) k.state = k.tag == n;
        taps_help.stringValue = @[ @"Il faut garder les touches enfoncées", @"Un appui court démarre, un autre arrête", @"Deux appuis démarrent, un seul arrête" ][(NSUInteger)n];
        [self refresh_mics];
        for (Knob *k in waves) k.state = k.tag == overlay_dots();
        SMAppServiceStatus s = SMAppService.mainAppService.status;
        login.state = s == SMAppServiceStatusEnabled;
        login_help.stringValue = s == SMAppServiceStatusRequiresApproval ? @"À autoriser dans Réglages Système, Ouverture" : @"Prêt dès que tu ouvres ta session";
        [self refresh_missing];
    } else if (current == PAGE_DICTIONARY) {
        NSError *e = nil;
        words = words_read(&e);
        // The newest word comes first, as it is the one just added.
        words = words.reverseObjectEnumerator.allObjects;
        BOOL show_empty = !e && words.count == 0;
        dict_empty.hidden = !show_empty;
        nothing.stringValue = e ? @"Le dictionnaire est illisible" : @"";
        trouble.stringValue = e ? @"" : editing ? @"Échap pour ne rien changer" : words.count ? @"Clique sur un mot pour le modifier" : @"";
        add.enabled = !e;
        [table reloadData];
    } else if (current == PAGE_HISTORY) {
        NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:data_path(@"history.jsonl") error:nil];
        NSDictionary *file = a ? @{@"date" : a.fileModificationDate, @"size" : @(a.fileSize)} : @{};
        if (![file isEqual:history_file]) {
            history = history_read();
            expanded_row = -1;
        }
        history_file = file;
        for (Knob *k in history_scope_btns) k.state = k.tag == history_scope;
        [self search];
    } else if (current == PAGE_CLEANUP && !entering && !checking) {
        [self refresh_cleanup_lines];
    }
}

// ---- general ----
- (void)change {
    if (caps.recording) { [self refresh]; return; }
    caps.recording = YES;
    caps.keys = @[];
    change.title = change.accessibilityLabel = @"Annuler";
    shortcut_help.stringValue = @"Échap pour garder l’ancien";
    __weak Settings *me = self;
    NSUInteger mine = ++heard_keys;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [me silent:mine];
    });
    shortcut_record(^(NSArray *keys) { me.shown = keys; }, ^{ me.shown = nil; }, ^(NSString *why) { [me refused:why]; });
}
- (void)setShown:(NSArray<NSString *> *)keys {
    heard_keys++;
    if (keys) {
        caps.keys = keys;
        shortcut_help.stringValue = @"Échap pour garder l’ancien";
        return;
    }
    shortcut_help.stringValue = @"";
    [self refresh];
}
/// Another app can keep a key for itself, often fn, and then nothing arrives here.
- (void)silent:(NSUInteger)since {
    if (since == heard_keys && current == PAGE_GENERAL && caps.recording) shortcut_help.stringValue = @"Rien ? Une autre app la garde";
}
- (void)refused:(NSString *)why {
    heard_keys++;
    caps.keys = @[];
    shortcut_help.stringValue = why;
    [self announce:why];
}
- (void)announce:(NSString *)s { NSAccessibilityPostNotificationWithUserInfo(window, NSAccessibilityAnnouncementRequestedNotification, @{NSAccessibilityAnnouncementKey : s}); }
- (void)hold { shortcut_set_hold(hold.state); [self refresh]; }
- (void)taps:(Knob *)k { shortcut_set_taps(k.tag); [self refresh]; }
- (void)mic_changed:(NSPopUpButton *)p {
    NSString *uid = p.selectedItem.representedObject ?: @"";
    audio_set_preferred_uid(uid);
    [self refresh_mics];
}
- (void)wave:(Knob *)k { overlay_set_dots(k.tag == 1); [self refresh]; }
- (void)login {
    NSError *e = nil;
    BOOL on = login.state, done = on ? [SMAppService.mainAppService registerAndReturnError:&e] : [SMAppService.mainAppService unregisterAndReturnError:&e];
    if (SMAppService.mainAppService.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
    [self refresh];
    if (!done && SMAppService.mainAppService.status != SMAppServiceStatusRequiresApproval) login_help.stringValue = e.localizedDescription ?: @"macOS a refusé";
}
- (void)authorize {
    if (!AXIsProcessTrusted()) {
        request_ax_permission();
    } else if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) {
        __weak Settings *me = self;
        request_mic_permission(^{ [me refresh]; });
    } else if (model_downloading()) {
        model_download_cancel();
    } else {
        model_download_start();
    }
}

// ---- dictionary ----
- (void)edit:(Word *)w {
    editing = w.name;
    word.field.stringValue = w.name ?: @"";
    heard.field.stringValue = w.heard ?: @"";
    add.title = add.accessibilityLabel = w ? @"Enregistrer" : @"Ajouter";
    trouble.stringValue = w ? @"Échap pour ne rien changer" : words.count ? @"Clique sur un mot pour le modifier" : @"";
}
- (void)pick {
    if (table.clickedRow < 0) return;
    [self edit:words[(NSUInteger)table.clickedRow]];
    [window makeFirstResponder:heard.field];
}
- (void)edit_row:(Knob *)k {
    NSInteger r = [table rowForView:k];
    if (r < 0) return;
    [self edit:words[(NSUInteger)r]];
    [window makeFirstResponder:word.field];
}
static NSString *strip_marks(NSString *s) { return trim([s stringByReplacingOccurrencesOfString:@"=" withString:@" "]); }
- (void)add {
    NSString *name = strip_marks(word.field.stringValue), *forms = [heard_list(strip_marks(heard.field.stringValue)) componentsJoinedByString:@", "];
    if (!name.length) return;
    NSError *e = nil;
    NSMutableArray<Word *> *all = words_read(&e);
    if (!all) { [self refresh]; return; }
    NSUInteger at = [all indexOfObjectPassingTest:^BOOL(Word *w, NSUInteger i, BOOL *s) { return [w.name isEqual:self->editing ?: name]; }];
    if (at != NSNotFound && editing && ![editing isEqual:name]) { // renaming onto a word that is already there replaces it
        NSUInteger other = [all indexOfObjectPassingTest:^BOOL(Word *w, NSUInteger i, BOOL *s) { return i != at && [w.name isEqual:name]; }];
        if (other != NSNotFound) [all removeObjectAtIndex:other];
        at = [all indexOfObjectPassingTest:^BOOL(Word *w, NSUInteger i, BOOL *s) { return [w.name isEqual:self->editing]; }];
    }
    Word *entry = at != NSNotFound ? all[at] : [Word new];
    entry.name = name;
    entry.heard = forms;
    if (at == NSNotFound) [all addObject:entry];
    if (!words_write(all, &e)) { trouble.stringValue = e.localizedDescription; return; }
    [self edit:nil];
    [self refresh];
    [window makeFirstResponder:word.field];
}
- (void)drop:(Knob *)k {
    NSInteger r = [table rowForView:k];
    if (r < 0) return;
    NSString *target = words[(NSUInteger)r].name;
    NSError *e = nil;
    NSMutableArray<Word *> *all = words_read(&e);
    if (!all) { [self refresh]; return; }
    [all filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(Word *w, NSDictionary *b) { return ![w.name isEqual:target]; }]];
    if (!words_write(all, &e)) { trouble.stringValue = e.localizedDescription; return; }
    if ([editing isEqual:target]) [self edit:nil];
    [self refresh];
}

// ---- history ----
- (void)history_filter:(Knob *)k {
    history_scope = k.tag;
    expanded_row = -1;
    for (Knob *b in history_scope_btns) b.state = b.tag == history_scope;
    [self search];
}
- (void)search {
    NSString *q = trim(find.field.stringValue);
    NSMutableArray<NSString *> *terms = [NSMutableArray new];
    if (q.length) {
        for (NSString *p in [q componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
            if (p.length) [terms addObject:p];
        }
    }
    found = [history filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *one, NSDictionary *b) {
        return history_entry_matches(one, terms, self->history_scope);
    }]];
    if (expanded_row >= (NSInteger)found.count) expanded_row = -1;
    nothing.stringValue = found.count ? @"" : history.count ? @"Aucune dictée ne correspond" : @"Tes dictées apparaîtront ici";
    erase.enabled = history.count > 0;
    [table reloadData];
}
- (void)toggle_history_row {
    NSInteger r = table.clickedRow;
    if (r < 0 || r >= (NSInteger)found.count) return;
    expanded_row = (expanded_row == r) ? -1 : r;
    [table reloadData];
}
- (void)expand_row_btn:(Knob *)k {
    NSInteger r = [table rowForView:k];
    if (r < 0 || r >= (NSInteger)found.count) return;
    expanded_row = (expanded_row == r) ? -1 : r;
    [table reloadData];
}
// Not `copy:`, which the Edit menu would send here.
- (void)copy_row:(Knob *)k {
    NSInteger r = [table rowForView:k];
    if (r < 0) return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:found[(NSUInteger)r][@"clean"] forType:NSPasteboardTypeString];
    k.title = @"Copié";
    [self announce:k.title];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ k.title = @"Copier"; });
}
- (void)copy_raw_row:(Knob *)k {
    NSInteger r = [table rowForView:k];
    if (r < 0) return;
    NSString *raw = found[(NSUInteger)r][@"raw"];
    if (!raw.length) return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:raw forType:NSPasteboardTypeString];
    k.title = @"Copié";
    [self announce:k.title];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ k.title = @"Copier brut"; });
}
- (void)add_from_history:(Knob *)k {
    NSInteger r = [table rowForView:k];
    if (r < 0 || r >= (NSInteger)found.count) return;
    NSDictionary *one = found[(NSUInteger)r];
    NSDictionary<NSString *, NSString *> *pair = suggest_dict_pair(one[@"raw"], one[@"clean"]);
    [self show:PAGE_DICTIONARY];
    if (pair) {
        NSString *wname = pair[@"word"], *wform = pair[@"heard"];
        Word *existing = nil;
        for (Word *w in words) if ([w.name isEqualToString:wname]) { existing = w; break; }
        if (existing) {
            [self edit:existing];
            NSMutableArray<NSString *> *forms = [heard_list(existing.heard) mutableCopy];
            BOOL seen = NO;
            for (NSString *f in forms) if ([f caseInsensitiveCompare:wform] == NSOrderedSame) { seen = YES; break; }
            if (!seen) [forms addObject:wform];
            heard.field.stringValue = [forms componentsJoinedByString:@", "];
        } else {
            word.field.stringValue = wname;
            heard.field.stringValue = wform;
        }
    }
    [window makeFirstResponder:word.field];
}
- (void)delete_history_row:(Knob *)k {
    NSInteger r = [table rowForView:k];
    if (r < 0 || r >= (NSInteger)found.count) return;
    NSString *line = found[(NSUInteger)r][@"_line"];
    if (!history_delete_line(line)) return;
    expanded_row = -1;
    history_file = nil;
    [self refresh];
}
- (void)erase {
    NSAlert *a = [NSAlert new];
    a.messageText = @"Effacer toutes tes dictées ?";
    a.informativeText = @"Les textes gardés sur ce Mac seront supprimés pour de bon.";
    [a addButtonWithTitle:@"Tout effacer"].hasDestructiveAction = YES;
    [a addButtonWithTitle:@"Annuler"];
    // A sheet, because a modal alert would stop dictation.
    [a beginSheetModalForWindow:window completionHandler:^(NSModalResponse r) {
        if (r != NSAlertFirstButtonReturn) return;
        NSError *e = nil;
        [NSFileManager.defaultManager removeItemAtPath:data_path(@"history.jsonl") error:&e];
        self->expanded_row = -1;
        self->history_file = nil;
        [self refresh];
        if (e && self->history.count) self->nothing.stringValue = e.localizedDescription;
    }];
}

// ---- cleanup ----
- (void)cleanup:(Knob *)k { cleanup_set(k.state); }
/// Opens the service's site. Without a key yet, the field waits for the one the user brings back.
- (void)open_site:(Knob *)k {
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:key_pages()[k.identifier]]];
    if (!key_known(k.identifier) && ![entering isEqual:k.identifier]) [self enter_key:k];
}
- (void)enter_key:(Knob *)k {
    if (checking) return;
    entering = k.identifier;
    key_trouble = nil;
    [self show:PAGE_CLEANUP];
    [window makeFirstResponder:key.field];
}
- (void)save_key {
    NSString *typed = trim(key.field.stringValue), *service = entering;
    if (!typed.length || checking) return;
    checking = YES;
    [self show:PAGE_CLEANUP];
    key_save(service, typed, ^(NSString *why) {
        self->checking = NO;
        BOOL here = [self->entering isEqual:service]; // or the user left the page meanwhile
        if (here) self->key_trouble = why;
        if (!why) self->entering = nil;
        if (self->current == PAGE_CLEANUP) [self show:PAGE_CLEANUP];
        if (here && why) [self->window makeFirstResponder:self->key.field];
    });
}

// ---- lists ----
- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return (NSInteger)(current == PAGE_DICTIONARY ? words.count : found.count); }
- (CGFloat)tableView:(NSTableView *)t heightOfRow:(NSInteger)r {
    if (current == PAGE_DICTIONARY) return 46;
    if (r == expanded_row && r < (NSInteger)found.count) return history_expanded_height(found[(NSUInteger)r]);
    return 66;
}
- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)c row:(NSInteger)r {
    CGFloat row_h = [self tableView:t heightOfRow:r];
    Pane *cell = [[Pane alloc] initWithFrame:NSMakeRect(0, 0, INNER, row_h)];
    Pane *line = [[Pane alloc] initWithFrame:NSMakeRect(16, 0, INNER - 32, 1)];
    line.wantsLayer = YES;
    line.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:r ? (high_contrast() ? 0.22 : 0.07) : 0].CGColor;
    [cell addSubview:line];
    if (current == PAGE_DICTIONARY) {
        Word *w = words[(NSUInteger)r];
        Knob *x = [self knob:[@"Supprimer " stringByAppendingString:w.name] look:LOOK_LINK action:@selector(drop:)];
        x.image = [NSImage imageWithSystemSymbolName:@"xmark" accessibilityDescription:nil];
        x.toolTip = @"Supprimer";
        x.frame = NSMakeRect(INNER - 40, 9, 28, 28);
        [cell addSubview:x];
        Knob *name = [self knob:w.name look:LOOK_LINK action:@selector(edit_row:)];
        name.accessibilityLabel = [@"Modifier " stringByAppendingString:w.name];
        name.frame = NSMakeRect(12, 9, fmin(name.frame.size.width, 220), 28);
        [cell addSubview:name];
        // Tags from the right, as many as fit.
        NSArray<NSString *> *forms = heard_list(w.heard);
        CGFloat x1 = INNER - 48, left = NSMaxX(name.frame) + 80;
        NSUInteger shown = 0;
        NSMutableArray<NSView *> *tags = [NSMutableArray new];
        for (NSString *f in forms) {
            NSTextField *tag = text(f, 12, NSFontWeightRegular, rgb(0xc8d0da));
            [tag sizeToFit];
            CGFloat need = tag.frame.size.width + 21;
            if (x1 - need < left + (shown + 1 < forms.count ? 30 : 0)) break;
            Pane *back = [[Pane alloc] initWithFrame:NSMakeRect(0, 12, tag.frame.size.width + 14, 22)];
            back.wantsLayer = YES;
            back.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.08].CGColor;
            back.layer.cornerRadius = 6;
            tag.frameOrigin = NSMakePoint(7, 3);
            [back addSubview:tag];
            [tags addObject:back];
            x1 -= need;
            shown++;
        }
        NSTextField *before = text(shown < forms.count ? [NSString stringWithFormat:@"entendu  +%lu", (unsigned long)(forms.count - shown)] : @"entendu", 12, NSFontWeightRegular, soft());
        [before sizeToFit];
        CGFloat at = x1;
        for (NSView *v in tags) { v.frameOrigin = NSMakePoint(at + 7, 12); at += v.frame.size.width + 7; }
        before.frameOrigin = NSMakePoint(x1 - before.frame.size.width, 15);
        for (NSView *v in tags) [cell addSubview:v];
        if (forms.count) [cell addSubview:before];
        cell.toolTip = forms.count ? [NSString stringWithFormat:@"Entendu : %@", w.heard] : nil;
    } else if (r == expanded_row) {
        // Flat, calm expanded row inside the single outer card (no inner card border, no left vertical stripe).
        NSDictionary *one = found[(NSUInteger)r];
        NSString *clean = [one[@"clean"] isKindOfClass:NSString.class] ? one[@"clean"] : @"";
        NSString *raw = [one[@"raw"] isKindOfClass:NSString.class] ? one[@"raw"] : @"";
        BOOL is_raw = [one[@"by"] isEqual:@"brut"];

        Pane *wash = [[Pane alloc] initWithFrame:NSMakeRect(1, r ? 1 : 0, INNER - 2, row_h - (r ? 1 : 0))];
        wash.wantsLayer = YES;
        wash.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:high_contrast() ? 0.06 : 0.032].CGColor;
        [cell addSubview:wash positioned:NSWindowBelow relativeTo:line];

        NSString *meta = [NSString stringWithFormat:@"%@ · %@", is_raw ? @"Brut" : @"Nettoyé", when(one, YES)];
        NSTextField *head = text(meta, 11.5, NSFontWeightMedium, soft());
        head.frame = NSMakeRect(14, 12, INNER - 56, 16);
        [cell addSubview:head];

        Knob *chev = [self knob:@"Replier" look:LOOK_LINK action:@selector(expand_row_btn:)];
        chev.image = [NSImage imageWithSystemSymbolName:@"chevron.up" accessibilityDescription:nil];
        chev.frame = NSMakeRect(INNER - 36, 7, 26, 26);
        [cell addSubview:chev];

        CGFloat w = INNER - 28;
        CGFloat clean_h = fmax(18, wrapped_height(clean, w, 13, NSFontWeightRegular));
        NSTextField *clean_lbl = wrapping_text(clean, 13, NSFontWeightRegular, ink());
        clean_lbl.frame = NSMakeRect(14, 34, w, clean_h);
        [cell addSubview:clean_lbl];

        CGFloat y = 34 + clean_h;
        if (raw.length) {
            Pane *sep = [[Pane alloc] initWithFrame:NSMakeRect(14, y + 10, w, 1)];
            sep.wantsLayer = YES;
            sep.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:high_contrast() ? 0.18 : 0.06].CGColor;
            [cell addSubview:sep];
            NSTextField *cap = text(@"Entendu", 11, NSFontWeightSemibold, soft());
            cap.frame = NSMakeRect(14, y + 19, 120, 15);
            [cell addSubview:cap];
            CGFloat raw_h = fmax(16, wrapped_height(raw, w, 12.5, NSFontWeightRegular));
            NSTextField *raw_lbl = wrapping_text(raw, 12.5, NSFontWeightRegular, rgb(0xb0bac6));
            raw_lbl.frame = NSMakeRect(14, y + 38, w, raw_h);
            [cell addSubview:raw_lbl];
            y += 38 + raw_h;
        }

        CGFloat bar_y = y + 12;
        NSDictionary<NSString *, NSString *> *pair = suggest_dict_pair(raw, clean);
        NSString *dict_title = pair ? [NSString stringWithFormat:@"+ Dictionnaire : %@ → %@", pair[@"heard"], pair[@"word"]] : @"+ Dictionnaire";
        Knob *dict_btn = [self knob:dict_title look:LOOK_PUSH action:@selector(add_from_history:)];
        dict_btn.frame = NSMakeRect(14, bar_y, fmin(dict_btn.frame.size.width, 250), 28);
        [cell addSubview:dict_btn];

        Knob *del = [self knob:@"Supprimer cette dictée" look:LOOK_LINK action:@selector(delete_history_row:)];
        del.image = [NSImage imageWithSystemSymbolName:@"trash" accessibilityDescription:nil];
        del.toolTip = @"Supprimer cette dictée";
        del.frame = NSMakeRect(INNER - 40, bar_y, 28, 28);
        [cell addSubview:del];

        CGFloat rx = del.frame.origin.x - 8;
        if (raw.length) {
            Knob *cr = [self knob:@"Copier brut" look:LOOK_LINK action:@selector(copy_raw_row:)];
            rx -= cr.frame.size.width;
            cr.frame = NSMakeRect(rx, bar_y, cr.frame.size.width, 28);
            [cell addSubview:cr];
            rx -= 8;
        }
        Knob *cp = [self knob:@"Copier" look:LOOK_PUSH action:@selector(copy_row:)];
        rx -= cp.frame.size.width;
        cp.frame = NSMakeRect(rx, bar_y, cp.frame.size.width, 28);
        [cell addSubview:cp];
    } else {
        NSDictionary *one = found[(NSUInteger)r];
        BOOL is_raw = [one[@"by"] isEqual:@"brut"];
        Knob *chev = [self knob:@"Déplier" look:LOOK_LINK action:@selector(expand_row_btn:)];
        chev.image = [NSImage imageWithSystemSymbolName:@"chevron.down" accessibilityDescription:nil];
        chev.frame = NSMakeRect(INNER - 36, 19, 26, 28);
        Knob *k = [self knob:@"Copier" look:LOOK_LINK action:@selector(copy_row:)];
        k.frame = NSMakeRect(INNER - 98, 19, 58, 28);
        NSString *flat = [[one[@"clean"] componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
        NSTextField *said = text(flat, 13, NSFontWeightRegular, ink());
        said.frame = NSMakeRect(14, 14, INNER - 122, 18);
        said.toolTip = one[@"clean"];
        NSTextField *date = text(when(one, NO), 12, NSFontWeightRegular, soft());
        [date sizeToFit];
        date.frame = NSMakeRect(14, 36, fmin(ceil(date.frame.size.width), INNER - 180), 16);
        for (NSView *v in @[ said, date, k, chev ]) [cell addSubview:v];
        if (is_raw) {
            NSTextField *bt = text(@"Brut", 10.5, NSFontWeightMedium, rgb(0xe7b69d));
            [bt sizeToFit];
            Pane *badge = [[Pane alloc] initWithFrame:NSMakeRect(NSMaxX(date.frame) + 8, 35, ceil(bt.frame.size.width) + 12, 18)];
            badge.wantsLayer = YES;
            badge.layer.cornerRadius = 5;
            badge.layer.backgroundColor = [rgb(0xe7b69d) colorWithAlphaComponent:0.14].CGColor;
            bt.frameOrigin = NSMakePoint(6, 2);
            [badge addSubview:bt];
            [cell addSubview:badge];
        }
    }
    return cell;
}
- (BOOL)tableView:(NSTableView *)t shouldSelectRow:(NSInteger)r { return NO; }

// ---- typing and the window ----
- (void)controlTextDidChange:(NSNotification *)n {
    if (n.object == find.field) {
        expanded_row = -1;
        [self search];
    }
}
- (BOOL)control:(NSControl *)c textView:(NSTextView *)v doCommandBySelector:(SEL)s {
    if (s != @selector(cancelOperation:)) return NO;
    if (c == find.field) { find.field.stringValue = @""; expanded_row = -1; [self search]; }
    else if (current == PAGE_CLEANUP) { entering = nil; [self show:PAGE_CLEANUP]; }
    else { [self edit:nil]; [window makeFirstResponder:nil]; }
    return YES;
}
- (void)windowDidBecomeKey:(NSNotification *)n { [self refresh]; }
static Settings *settings;

- (void)windowWillClose:(NSNotification *)n {
    (void)n;
    shortcut_record_stop();
    if (contrast_obs) {
        [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:contrast_obs];
        contrast_obs = nil;
    }
    window.delegate = nil;
    if (settings == self) settings = nil;
}

- (void)windowDidResignKey:(NSNotification *)n {
    if (current != PAGE_GENERAL || !caps.recording) return;
    [self refresh];
}

- (void)open:(NSInteger)n {
    if (!window) {
        window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, WIDE, TALL)
                                             styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
        window.title = @"Aius";
        window.titleVisibility = NSWindowTitleHidden;
        window.titlebarAppearsTransparent = YES;
        window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        window.releasedWhenClosed = NO;
        window.delegate = self;
        window.contentView = [[Backdrop alloc] initWithFrame:NSMakeRect(0, 0, WIDE, TALL)];
        NSArray *names = @[ @"Général", @"Dictionnaire", @"Historique", @"Nettoyage" ], *icons = @[ @"slider.horizontal.3", @"character.book.closed", @"clock", @"sparkles" ];
        NSMutableArray *t = [NSMutableArray new];
        for (NSUInteger i = 0; i < names.count; i++) {
            Knob *k = [Knob knob:names[i] look:LOOK_TAB target:self action:@selector(tab:)];
            k.tag = (NSInteger)i;
            k.image = [NSImage imageWithSystemSymbolName:icons[i] accessibilityDescription:nil];
            k.frame = NSMakeRect((WIDE - 4 * 98 - 3 * 6) / 2 + i * 104, 14, 98, 79);
            [window.contentView addSubview:k];
            [t addObject:k];
        }
        tabs = t;
        __weak Settings *me = self;
        contrast_obs = [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
                                                                                   object:nil
                                                                                    queue:NSOperationQueue.mainQueue
                                                                               usingBlock:^(NSNotification *note) {
            Settings *s = me;
            if (s) [s show:s->current];
        }];
        [window center];
    }
    if (!page || current != n) [self show:n]; // the same page keeps what is being typed
    else [self refresh];
    [window makeKeyAndOrderFront:nil];
    [NSApp activate];
}
@end

void settings_open(NSInteger n) {
    if (!settings) settings = [Settings new];
    [settings open:n];
}
void settings_refresh(void) {
    if (settings) [settings refresh_missing];
}

// ---- first-run Welcome window (shown only when a prerequisite is missing) ----
@interface Welcome : NSObject <NSWindowDelegate, NSTextViewDelegate>
@end
@implementation Welcome {
    NSWindow *window;
    Pane *body;
    NSTimer *poll;
    NSTextView *sandbox;
    NSTextField *placeholder, *model_help;
    BOOL shown_busy; // the model row offers to cancel
}

- (void)stop_poll {
    [poll invalidate];
    poll = nil;
}

static Welcome *welcome;
- (void)windowWillClose:(NSNotification *)n {
    (void)n;
    [self stop_poll];
    window.delegate = nil;
    if (welcome == self) welcome = nil;
}

- (void)textDidChange:(NSNotification *)n {
    placeholder.hidden = sandbox.string.length > 0;
}

- (void)grant_mic {
    __weak Welcome *me = self;
    request_mic_permission(^{ [me rebuild]; });
}

- (void)grant_ax { request_ax_permission(); }

- (NSString *)model_missing {
    return model_download_status() ?: [NSString stringWithFormat:model_file_bytes() > 0 ? @"Fichier illisible · à télécharger de nouveau (%d Mo)" : @"%d Mo, à télécharger une seule fois", MODEL_MB];
}

- (void)download {
    shown_busy ? model_download_cancel() : model_download_start(); // what the button said
    [self rebuild];
}

- (void)open_settings {
    [self stop_poll];
    [window close];
    settings_open(PAGE_GENERAL);
}

- (NSTextField *)add_prereq_row:(Card *)c at:(CGFloat)y height:(CGFloat)h icon:(NSString *)sym title:(NSString *)title help:(NSString *)help right:(NSView *)right {
    NSView *b = icon_badge(sym, 34, 15);
    b.frameOrigin = NSMakePoint(14, y + round((h - 34) / 2));
    [c addSubview:b];
    CGFloat room = INNER - 62 - 20 - right.frame.size.width;
    NSTextField *t = text(title, 13, NSFontWeightMedium, ink());
    NSTextField *u = text(help, 12, NSFontWeightRegular, soft());
    t.frame = NSMakeRect(60, y + h / 2 - 18, room, 18);
    u.frame = NSMakeRect(60, y + h / 2 + 1, room, 16);
    right.frameOrigin = NSMakePoint(INNER - 16 - right.frame.size.width, y + round((h - right.frame.size.height) / 2));
    for (NSView *v in @[ t, u, right ]) [c addSubview:v];
    return u;
}

- (void)rebuild {
    NSString *kept = sandbox ? [sandbox.string copy] : @"";
    [body removeFromSuperview];
    body = [[Pane alloc] initWithFrame:NSMakeRect(0, 0, WIDE, 560)];
    [window.contentView addSubview:body];

    // Pill preview capsule
    Pane *cap = [[Pane alloc] initWithFrame:NSMakeRect(round((WIDE - 148) / 2), 22, 148, 36)];
    cap.wantsLayer = YES;
    cap.layer.cornerRadius = 18;
    cap.layer.backgroundColor = rgb(0x0c0f13).CGColor;
    cap.layer.borderWidth = 1;
    cap.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.14].CGColor;
    NSImage *pv = overlay_preview(overlay_dots());
    NSImageView *pvv = [NSImageView imageViewWithImage:pv];
    pvv.frame = NSMakeRect(round((148 - pv.size.width) / 2), round((36 - pv.size.height) / 2), pv.size.width, pv.size.height);
    [cap addSubview:pvv];
    [body addSubview:cap];

    NSTextField *h1 = text(@"Bienvenue dans Aius", 20, NSFontWeightBold, ink());
    h1.alignment = NSTextAlignmentCenter;
    h1.frame = NSMakeRect(EDGE, 70, INNER, 26);
    NSTextField *sub = text(@"Dicte dans n’importe quelle app. Ta voix reste sur ce Mac.", 13, NSFontWeightRegular, soft());
    sub.alignment = NSTextAlignmentCenter;
    sub.frame = NSMakeRect(EDGE, 98, INNER, 18);
    for (NSView *v in @[ h1, sub ]) [body addSubview:v];

    NSTextField *sec = text(@"Autorisations et moteur local", 13, NSFontWeightSemibold, rgb(0xc6ccd5));
    sec.frame = NSMakeRect(EDGE + 2, 132, 300, 18);
    [body addSubview:sec];

    Card *c = [[Card alloc] initWithFrame:NSMakeRect(EDGE, 156, INNER, 174)];
    c.cuts = @[ @58, @116 ];
    [body addSubview:c];

    BOOL mic_ok = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    BOOL ax_ok = AXIsProcessTrusted();
    BOOL mod_ok = model_is_ready();

    NSView *mic_r;
    if (mic_ok) mic_r = status_pill(@"Autorisé", rgb(0x7fd3a5));
    else {
        Knob *b = [Knob knob:@"Autoriser" look:LOOK_CHROME target:self action:@selector(grant_mic)];
        b.frameSize = b.intrinsicContentSize;
        mic_r = b;
    }
    [self add_prereq_row:c at:0 height:58 icon:@"mic.fill" title:@"Micro" help:@"Pour t’entendre quand tu dictes" right:mic_r];

    NSView *ax_r;
    if (ax_ok) ax_r = status_pill(@"Autorisé", rgb(0x7fd3a5));
    else {
        Knob *b = [Knob knob:@"Autoriser" look:LOOK_CHROME target:self action:@selector(grant_ax)];
        b.frameSize = b.intrinsicContentSize;
        ax_r = b;
    }
    [self add_prereq_row:c at:58 height:58 icon:@"hand.raised.fill" title:@"Accessibilité" help:@"Raccourci global et collage · détection auto chaque seconde" right:ax_r];

    NSView *mod_r;
    NSString *mod_help;
    if (mod_ok) {
        mod_r = status_pill(@"Prêt", rgb(0x7fd3a5));
        uint64_t bytes = model_file_bytes();
        mod_help = bytes > 0 ? [NSString stringWithFormat:@"Cohere Transcribe 2.0 Nano · prêt sur ce Mac (%llu Mo)", (unsigned long long)(bytes / (1000 * 1000))]
                             : @"Cohere Transcribe 2.0 Nano · prêt sur ce Mac";
    } else if (model_is_loading()) {
        mod_r = status_pill(@"Chargement…", rgb(0x8aa4c4));
        mod_help = @"Préparation du moteur vocal local…";
    } else {
        BOOL busy = shown_busy = model_downloading();
        Knob *b = [Knob knob:busy ? @"Annuler" : @"Télécharger" look:busy ? LOOK_PUSH : LOOK_CHROME target:self action:@selector(download)];
        b.frameSize = b.intrinsicContentSize;
        mod_r = b;
        mod_help = [self model_missing];
    }
    model_help = [self add_prereq_row:c at:116 height:58 icon:@"waveform" title:@"Modèle vocal local" help:mod_help right:mod_r];

    // Live dictation sandbox inside a clipped scroll view so multi-line text never overlaps the hint.
    NSTextField *st = text(@"Teste ta voix ici", 13, NSFontWeightSemibold, rgb(0xc6ccd5));
    st.frame = NSMakeRect(EDGE + 2, 352, 240, 18);
    [body addSubview:st];

    Caps *scaps = [[Caps alloc] initWithFrame:NSMakeRect(EDGE + INNER - 160, 344, 160, 32)];
    scaps.keys = shortcut_caps();
    [body addSubview:scaps];

    Pane *box = [[Pane alloc] initWithFrame:NSMakeRect(EDGE, 382, INNER, 112)];
    box.wantsLayer = YES;
    box.layer.cornerRadius = 12;
    box.layer.backgroundColor = rgb(0x0c0f13).CGColor;
    box.layer.borderWidth = 1;
    box.layer.borderColor = [NSColor colorWithWhite:1 alpha:high_contrast() ? 0.3 : 0.1].CGColor;
    [body addSubview:box];

    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 10, INNER - 24, 64)];
    sv.drawsBackground = NO;
    sv.hasVerticalScroller = YES;
    sv.scrollerStyle = NSScrollerStyleOverlay;
    sv.automaticallyAdjustsContentInsets = NO;

    sandbox = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, INNER - 24, 64)];
    sandbox.minSize = NSMakeSize(0, 64);
    sandbox.maxSize = NSMakeSize(INNER - 24, 10000);
    sandbox.verticallyResizable = YES;
    sandbox.horizontallyResizable = NO;
    sandbox.autoresizingMask = NSViewWidthSizable;
    sandbox.textContainer.containerSize = NSMakeSize(INNER - 24, 10000);
    sandbox.textContainer.widthTracksTextView = YES;
    sandbox.drawsBackground = NO;
    sandbox.font = [NSFont systemFontOfSize:13];
    sandbox.textColor = ink();
    sandbox.insertionPointColor = ink();
    sandbox.richText = NO;
    sandbox.delegate = self;
    sandbox.string = kept;
    sandbox.accessibilityLabel = @"Zone de test vocal";
    sv.documentView = sandbox;
    [box addSubview:sv];

    placeholder = text(@"Clique ici et dis une phrase pour voir le texte apparaître…", 13, NSFontWeightRegular, soft());
    placeholder.frame = NSMakeRect(17, 11, INNER - 34, 18);
    placeholder.hidden = kept.length > 0;
    [box addSubview:placeholder];

    Pane *bsep = [[Pane alloc] initWithFrame:NSMakeRect(12, 78, INNER - 24, 1)];
    bsep.wantsLayer = YES;
    bsep.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.07].CGColor;
    [box addSubview:bsep];

    NSString *hint_str = [NSString stringWithFormat:@"%@ · Échap pour annuler", shortcut_hint()];
    NSTextField *hint = text(hint_str, 11.5, NSFontWeightRegular, soft());
    hint.frame = NSMakeRect(14, 86, INNER - 28, 16);
    [box addSubview:hint];

    NSTextField *foot = text(@"Aius reste discret dans ta barre des menus", 12, NSFontWeightRegular, soft());
    foot.frame = NSMakeRect(EDGE + 2, 518, 320, 16);
    [body addSubview:foot];

    Knob *open_btn = [Knob knob:@"Ouvrir les réglages" look:LOOK_PUSH target:self action:@selector(open_settings)];
    open_btn.frameSize = open_btn.intrinsicContentSize;
    open_btn.frameOrigin = NSMakePoint(EDGE + INNER - open_btn.frame.size.width, 512);
    [body addSubview:open_btn];
}

- (void)open {
    if (!window) {
        window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, WIDE, 560)
                                             styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView
                                               backing:NSBackingStoreBuffered defer:NO];
        window.title = @"Bienvenue dans Aius";
        window.titleVisibility = NSWindowTitleHidden;
        window.titlebarAppearsTransparent = YES;
        window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        window.releasedWhenClosed = NO;
        window.delegate = self;
        Backdrop *bg = [[Backdrop alloc] initWithFrame:NSMakeRect(0, 0, WIDE, 560)];
        bg.flat = YES;
        window.contentView = bg;
        [window center];
    }
    [self rebuild];
    [window makeKeyAndOrderFront:nil];
    [NSApp activate];
    [self stop_poll];
    __weak Welcome *me = self;
    __block BOOL prev_mic = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    __block BOOL prev_ax = AXIsProcessTrusted();
    __block BOOL prev_mod = model_is_ready();
    __block BOOL prev_loading = model_is_loading();
    __block uint64_t prev_bytes = model_file_bytes();
    poll = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        Welcome *w = me;
        if (!w || !w->window.visible) { [t invalidate]; return; }
        if (!model_is_ready() && !model_is_loading() && model_file_bytes() > 0) model_retry_load();
        BOOL m = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
        BOOL a = AXIsProcessTrusted();
        BOOL d = model_is_ready();
        BOOL l = model_is_loading();
        uint64_t b = model_file_bytes();
        BOOL row = !d && !l; // the row shows the download
        if (row) w->model_help.stringValue = [w model_missing]; // no rebuild, so a click on Annuler is not lost
        if ((row && w->shown_busy != model_downloading()) || m != prev_mic || a != prev_ax || d != prev_mod || l != prev_loading || (!d && b != prev_bytes)) {
            prev_mic = m; prev_ax = a; prev_mod = d; prev_loading = l; prev_bytes = b;
            status_refresh();
            [w rebuild];
        }
    }];
}
@end

void welcome_open(void) {
    if (!welcome) welcome = [Welcome new];
    [welcome open];
}
void welcome_open_if_needed(void) {
    BOOL mic_ok = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    BOOL ax_ok = AXIsProcessTrusted();
    if (!mic_ok || !ax_ok || !model_is_ready()) welcome_open();
}
