// The settings window: the shortcut and the wave, the dictionary, past dictations, and the cleanup services.
#import <ApplicationServices/ApplicationServices.h>
#import <AVFoundation/AVFoundation.h>
#import <ServiceManagement/ServiceManagement.h>
#include "controls.h"
#include "native.h"

static const CGFloat WIDE = 580, TALL = 600, EDGE = 28, INNER = 524;
/// Enough for years of dictations, and still read at once.
static const NSUInteger HISTORY_BYTES = 8 << 20;
/// Where each service lets its user create a key.
static NSDictionary<NSString *, NSString *> *key_pages(void) { return @{@"groq" : @"https://console.groq.com/keys", @"cerebras" : @"https://cloud.cerebras.ai"}; }

static NSString *trim(NSString *s) { return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]; }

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
        NSDictionary *one = stop > p ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:(void *)p length:(NSUInteger)(stop - p) freeWhenDone:NO] options:0 error:nil] : nil;
        if ([one isKindOfClass:NSDictionary.class] && [one[@"clean"] isKindOfClass:NSString.class]) [out addObject:one];
        p = stop < end ? stop + 1 : end;
    }
    return out.reverseObjectEnumerator.allObjects;
}
static NSString *when(NSDictionary *one) {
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
    if ([one[@"by"] isEqual:@"brut"]) [parts addObject:@"sans nettoyage"];
    return [parts componentsJoinedByString:@" · "];
}

@interface Settings : NSObject <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate>
@end
@implementation Settings {
    NSWindow *window;
    Pane *page;
    NSArray<Knob *> *tabs;
    NSInteger current;
    // General
    Caps *caps;
    Knob *change, *hold, *login;
    NSUInteger heard_keys; // moves on at each recording and each key, so an old hint stays quiet
    NSTextField *shortcut_help, *taps_help, *login_help;
    NSArray<Knob *> *taps, *waves;
    Card *missing;
    NSTextField *missing_what;
    // Dictionary and history
    NSTableView *table;
    NSTextField *nothing, *trouble;
    Well *word, *heard, *find;
    Knob *add;
    NSString *editing; // the word being changed, or nil for a new one
    NSArray<Word *> *words;
    NSArray<NSDictionary *> *history, *found;
    NSDictionary *history_file; // its date and size when last read
    Knob *erase;
    // Cleanup
    NSString *entering; // the service whose key is being typed
    NSString *key_trouble;
    BOOL checking;
    Well *key;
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
        right.frameOrigin = NSMakePoint(INNER - 16 - s.width, y + round((h - s.height) / 2));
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
    [self heading:@"Dicter" at:112];
    Card *c = [self card:138 rows:@[ @56, @56, @56 ]];
    caps = [[Caps alloc] initWithFrame:NSMakeRect(0, 0, 190, 32)];
    caps.accessibilityLabel = @"Raccourci";
    change = [self knob:@"Changer" look:LOOK_PUSH action:@selector(change)];
    shortcut_help = [self row:c at:0 height:56 title:@"Raccourci" help:@"" right:beside(@[ caps, change ], 12)];
    hold = [self knob:@"Maintenir pour parler" look:LOOK_SWITCH action:@selector(hold)];
    [self row:c at:56 height:56 title:@"Maintenir pour parler" help:@"Parle touches enfoncées, relâche pour coller" right:hold];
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
    taps_help = [self row:c at:112 height:56 title:@"Mains libres" help:@"" right:groove];

    [self heading:@"Vague" at:324];
    NSMutableArray *w = [NSMutableArray new];
    for (NSInteger i = 0; i < 2; i++) {
        Knob *k = [Knob knob:i ? @"Points" : @"Soie" look:LOOK_WAVE target:self action:@selector(wave:)];
        k.tag = i;
        k.image = overlay_preview(i);
        k.accessibilityLabel = [@"Vague : " stringByAppendingString:k.title];
        k.frame = NSMakeRect(EDGE + i * (INNER / 2 + 6), 350, INNER / 2 - 6, 90);
        [page addSubview:k];
        [w addObject:k];
    }
    waves = w;

    c = [self card:458 rows:@[ @56 ]];
    login = [self knob:@"Ouvrir au démarrage du Mac" look:LOOK_SWITCH action:@selector(login)];
    login_help = [self row:c at:0 height:56 title:@"Ouvrir au démarrage du Mac" help:@"" right:login];

    missing = [self card:526 rows:@[ @52 ]];
    missing_what = [self row:missing at:0 height:52 title:@"Il manque une autorisation" help:@"" right:[self knob:@"Autoriser" look:LOOK_CHROME action:@selector(authorize)]];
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
    [self list:NSMakeRect(EDGE, 178, INNER, TALL - 178 - EDGE) height:46];
    table.action = @selector(pick);
    [self edit:nil];
}
- (void)past {
    find = [Well well:NSMakeRect(EDGE, 112, INNER, 34) hint:@"Chercher dans tes dictées" secret:NO target:nil action:NULL];
    find.field.delegate = self;
    [page addSubview:find];
    [self list:NSMakeRect(EDGE, 162, INNER, TALL - 162 - 68) height:66];
    NSTextField *t = text(@"Gardé uniquement sur ce Mac", 12, NSFontWeightRegular, soft());
    t.frame = NSMakeRect(EDGE + 2, TALL - 44, 300, 16);
    [page addSubview:t];
    erase = [self knob:@"Tout effacer…" look:LOOK_PUSH action:@selector(erase)];
    erase.frameOrigin = NSMakePoint(EDGE + INNER - erase.frame.size.width, TALL - 50);
    [page addSubview:erase];
}
- (void)cleanup {
    Card *c = [self card:112 rows:@[ @60 ]];
    Knob *k = [self knob:@"Nettoyer le texte" look:LOOK_SWITCH action:@selector(cleanup:)];
    k.state = cleanup_on();
    [self row:c at:0 height:60 title:@"Nettoyer le texte" help:@"Enlève les euh et les répétitions, remet la ponctuation" right:k];
    [self heading:@"Services" at:192];
    c = [self card:218 rows:@[ @60, @60 ]];
    NSArray *services = @[ @"cerebras", @"groq" ], *names = @[ @"Cerebras", @"Groq" ], *help = @[ @"Utilisé en premier", @"Prend le relais si besoin" ];
    key = nil;
    for (NSUInteger i = 0; i < 2; i++) {
        BOOL mine = [entering isEqual:services[i]], known = key_known(services[i]);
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
            b.identifier = services[i];
            b.accessibilityLabel = [NSString stringWithFormat:@"%@ la clé %@", known ? @"Changer" : @"Ajouter", names[i]];
            right = beside(@[ state, b ], 14);
        }
        NSTextField *line = [self row:c at:60 * i height:60 title:names[i] help:mine && key_trouble ? key_trouble : help[i] right:right];
        if (mine && key_trouble) line.textColor = rgb(0xf0b49e);
        Knob *site = [self knob:known ? @"Console" : @"Créer une clé" look:LOOK_SITE action:@selector(open_site:)];
        site.identifier = services[i];
        site.accessibilityLabel = [NSString stringWithFormat:@"%@ %@ dans le navigateur", known ? @"Ouvrir la console" : @"Créer une clé", names[i]];
        site.toolTip = key_pages()[services[i]];
        CGFloat after = [names[i] sizeWithAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:13]}].width;
        site.frameOrigin = NSMakePoint(16 + ceil(after) + 6, 60 * i + 11);
        [c addSubview:site];
    }
    NSTextField *t = [NSTextField wrappingLabelWithString:@"Ta voix reste sur ce Mac. Seul le texte part vers ces services.\nSi aucun ne répond, le texte est collé sans nettoyage."];
    t.font = [NSFont systemFontOfSize:12];
    t.textColor = soft();
    t.selectable = NO;
    t.frame = NSMakeRect(EDGE + 2, 352, INNER - 4, 40);
    [page addSubview:t];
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
        for (Knob *k in waves) k.state = k.tag == overlay_dots();
        SMAppServiceStatus s = SMAppService.mainAppService.status;
        login.state = s == SMAppServiceStatusEnabled;
        login_help.stringValue = s == SMAppServiceStatusRequiresApproval ? @"À autoriser dans Réglages Système, Ouverture" : @"Prêt dès que tu ouvres ta session";
        BOOL mic = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized, keys = AXIsProcessTrusted();
        missing.hidden = mic && keys;
        missing_what.stringValue = !keys ? @"Accessibilité, pour le raccourci et le collage" : @"Micro, pour t’entendre";
    } else if (current == PAGE_DICTIONARY) {
        NSError *e = nil;
        words = words_read(&e);
        // The newest word comes first, as it is the one just added.
        words = words.reverseObjectEnumerator.allObjects;
        nothing.stringValue = e ? @"Le dictionnaire est illisible" : words.count ? @"" : @"Aucun mot pour l’instant";
        trouble.stringValue = e ? @"" : editing ? @"Échap pour ne rien changer" : words.count ? @"Clique sur un mot pour le modifier" : @"";
        add.enabled = !e;
        [table reloadData];
    } else if (current == PAGE_HISTORY) {
        NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:data_path(@"history.jsonl") error:nil];
        NSDictionary *file = a ? @{@"date" : a.fileModificationDate, @"size" : @(a.fileSize)} : @{};
        if (![file isEqual:history_file]) history = history_read();
        history_file = file;
        [self search];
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
- (void)wave:(Knob *)k { overlay_set_dots(k.tag == 1); [self refresh]; }
- (void)login {
    NSError *e = nil;
    BOOL on = login.state, done = on ? [SMAppService.mainAppService registerAndReturnError:&e] : [SMAppService.mainAppService unregisterAndReturnError:&e];
    if (SMAppService.mainAppService.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
    [self refresh];
    if (!done && SMAppService.mainAppService.status != SMAppServiceStatusRequiresApproval) login_help.stringValue = e.localizedDescription ?: @"macOS a refusé";
}
- (void)authorize {
    NSString *what = AXIsProcessTrusted() ? @"Privacy_Microphone" : @"Privacy_Accessibility";
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:[@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:what]]];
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
    [window makeFirstResponder:heard.field];
}
/// Applies one change to the file as it is now, so an edit made elsewhere is kept.
- (void)alter:(void (^)(NSMutableArray<Word *> *))apply {
    NSError *e = nil;
    NSMutableArray<Word *> *all = words_read(&e);
    BOOL saved = NO;
    if (all) { apply(all); saved = words_write(all, &e); }
    if (saved) [self edit:nil];
    [self refresh];
    if (!saved) trouble.stringValue = e.localizedDescription;
}
static NSUInteger place(NSArray<Word *> *all, NSString *name) { return name ? [all indexOfObjectPassingTest:^BOOL(Word *w, NSUInteger i, BOOL *stop) { return [w.name isEqual:name]; }] : NSNotFound; }
- (void)add {
    // "=" and new lines separate entries in the file.
    NSCharacterSet *marks = [NSCharacterSet characterSetWithCharactersInString:@"=\n\r"];
    NSString *(^clean)(NSString *) = ^(NSString *s) { return trim([[s componentsSeparatedByCharactersInSet:marks] componentsJoinedByString:@" "]); };
    Word *w = [Word new];
    w.name = clean(word.field.stringValue);
    NSArray *forms = heard_list(clean(heard.field.stringValue));
    if (!w.name.length) { [window makeFirstResponder:word.field]; return; }
    NSString *old = editing;
    [self alter:^(NSMutableArray<Word *> *all) {
        NSUInteger same = place(all, w.name), at = place(all, old);
        NSMutableOrderedSet *merged = [NSMutableOrderedSet new];
        // Adding a word that is already there completes it.
        if (same != NSNotFound && same != at) [merged addObjectsFromArray:heard_list(all[same].heard)];
        [merged addObjectsFromArray:forms];
        w.heard = [merged.array componentsJoinedByString:@", "];
        if (at != NSNotFound) all[at] = w;
        else if (same != NSNotFound) all[same] = w;
        else [all addObject:w];
        if (at != NSNotFound && same != NSNotFound && same != at) [all removeObjectAtIndex:same];
    }];
    [window makeFirstResponder:word.field];
}
- (void)drop:(Knob *)k {
    NSInteger r = [table rowForView:k];
    if (r < 0) return;
    NSString *name = words[(NSUInteger)r].name;
    [self alter:^(NSMutableArray<Word *> *all) {
        NSUInteger at = place(all, name);
        if (at != NSNotFound) [all removeObjectAtIndex:at];
    }];
}

// ---- history ----
- (void)search {
    NSString *q = trim(find.field.stringValue);
    found = q.length ? [history filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *one, NSDictionary *b) {
        return [one[@"clean"] rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound;
    }]] : history;
    nothing.stringValue = found.count ? @"" : history.count ? @"Aucune dictée ne contient ça" : @"Tes dictées apparaîtront ici";
    erase.enabled = history.count > 0;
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
- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)c row:(NSInteger)r {
    Pane *line = [[Pane alloc] initWithFrame:NSMakeRect(16, 0, INNER - 32, 1)];
    Pane *cell = [[Pane alloc] initWithFrame:NSMakeRect(0, 0, INNER, t.rowHeight)];
    line.wantsLayer = YES;
    line.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:r ? 0.07 : 0].CGColor;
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
    } else {
        NSDictionary *one = found[(NSUInteger)r];
        Knob *k = [self knob:@"Copier" look:LOOK_LINK action:@selector(copy_row:)];
        k.frame = NSMakeRect(INNER - 70, 19, 58, 28);
        NSString *flat = [[one[@"clean"] componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
        NSTextField *said = text(flat, 13, NSFontWeightRegular, ink()), *date = text(when(one), 12, NSFontWeightRegular, soft());
        said.frame = NSMakeRect(14, 14, INNER - 100, 18);
        said.toolTip = one[@"clean"];
        date.frame = NSMakeRect(14, 34, INNER - 100, 16);
        for (NSView *v in @[ said, date, k ]) [cell addSubview:v];
    }
    return cell;
}
- (BOOL)tableView:(NSTableView *)t shouldSelectRow:(NSInteger)r { return NO; }

// ---- typing and the window ----
- (void)controlTextDidChange:(NSNotification *)n { if (n.object == find.field) [self search]; }
- (BOOL)control:(NSControl *)c textView:(NSTextView *)v doCommandBySelector:(SEL)s {
    if (s != @selector(cancelOperation:)) return NO;
    if (c == find.field) { find.field.stringValue = @""; [self search]; }
    else if (current == PAGE_CLEANUP) { entering = nil; [self show:PAGE_CLEANUP]; }
    else { [self edit:nil]; [window makeFirstResponder:nil]; }
    return YES;
}
- (void)windowDidBecomeKey:(NSNotification *)n { [self refresh]; }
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
        [window center];
    }
    if (!page || current != n) [self show:n]; // the same page keeps what is being typed
    [window makeKeyAndOrderFront:nil];
    [NSApp activate];
}
@end

static Settings *settings;
void settings_open(NSInteger n) {
    if (!settings) settings = [Settings new];
    [settings open:n];
}
