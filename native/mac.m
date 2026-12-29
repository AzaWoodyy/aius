// What only macOS can do: microphone, hotkey, speech engine, HTTPS, paste, overlay.
// Every decision lives in the Blood code, which polls mac_next() for events.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <stdatomic.h>
#include "native.h"
#include "transcribe.h"

enum { MAX_SECONDS = 900, IDLE_MIC_SECONDS = 30, MAX_RATE = 192000 };

static NSString *str(const uint8_t *p, size_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// ---- events: any thread posts, the main thread reads ----
static NSMutableArray<NSArray *> *queue;
void post(uint32_t kind, uint64_t ident) {
    @synchronized(queue) { [queue addObject:@[ @(kind), @(ident) ]]; }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                           timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
    });
}

uint64_t mac_date(void) { return (uint64_t)NSDate.date.timeIntervalSince1970; }
uint64_t mac_now(void) { return (uint64_t)(CACurrentMediaTime() * 1000); }

// ---- log and history, in files only the user can read ----
static void append(NSString *path, NSString *line) {
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES
                                             attributes:@{NSFilePosixPermissions : @0700} error:nil];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return;
    NSData *d = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    write(fd, d.bytes, d.length);
    close(fd);
}
void note(NSString *line) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
    append([NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Aius/aius.log"],
           [NSString stringWithFormat:@"%@ %@", [f stringFromDate:NSDate.date], line]);
}
void mac_log(const uint8_t *p, size_t n) { note(str(p, n)); }

NSString *data_path(NSString *name) { return [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Aius"] stringByAppendingPathComponent:name]; }
// The user's own words, one per line, in a file they can edit.
size_t mac_words(uint8_t *out, size_t cap) {
    NSData *d = [NSData dataWithContentsOfFile:data_path(@"mots.txt")];
    if (d.length > cap) { note(@"mots.txt is too long"); return 0; }
    if (d.length) memcpy(out, d.bytes, d.length);
    return d.length;
}
void mac_history(const uint8_t *p, size_t n) {
    append(data_path(@"history.jsonl"), str(p, n));
}

// ---- microphone: a sink node hands over each hardware buffer, so nothing is still in flight on release ----
static float *samples;
static double rate = 48000;
static _Atomic uint64_t written;
static uint64_t session_start;
static AVAudioEngine *engine;
static uint64_t mic_use;

static void mic_close(void) { [engine stop]; engine = nil; }

static bool mic_open(void) {
    if (engine.isRunning) return true;
    engine = [AVAudioEngine new];
    AVAudioFormat *hw = [engine.inputNode outputFormatForBus:0];
    if (hw.sampleRate < 8000 || hw.sampleRate > MAX_RATE || hw.channelCount == 0) { engine = nil; return false; }
    rate = hw.sampleRate;
    const uint64_t cap = (uint64_t)(rate * MAX_SECONDS);
    AVAudioSinkNode *sink = [[AVAudioSinkNode alloc] initWithReceiverBlock:^OSStatus(const AudioTimeStamp *t, AVAudioFrameCount n, const AudioBufferList *in) {
        uint64_t w = atomic_load_explicit(&written, memory_order_relaxed);
        if (w + n <= cap) {
            memcpy(samples + w, in->mBuffers[0].mData, n * sizeof(float));
            atomic_store_explicit(&written, w + n, memory_order_release);
        }
        return noErr;
    }];
    @try { // a headset that changes profile makes these raise instead of returning an error
    [engine attachNode:sink];
    [engine connect:engine.inputNode to:sink format:hw]; // one buffer per channel, the first is kept
    NSError *e = nil;
    if (![engine startAndReturnError:&e]) { engine = nil; return false; }
    } @catch (NSException *x) { engine = nil; return false; }
    return true;
}

bool mac_audio_start(void) {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) return false;
    // Rewinding is only safe while the audio thread is stopped, so a warm microphone keeps appending.
    if (engine.isRunning && atomic_load(&written) > (uint64_t)(rate * MAX_SECONDS / 2)) mic_close();
    if (!engine.isRunning) {
        atomic_store(&written, 0);
        if (!mic_open()) return false;
    }
    session_start = atomic_load(&written);
    return true;
}
void mac_audio_stop(void) {
    uint64_t mine = ++mic_use;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, IDLE_MIC_SECONDS * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (mine == mic_use) mic_close();
    });
}
void mac_audio_hold(void) { mic_use++; }
uint64_t mac_audio_ms(void) { return (uint64_t)((atomic_load(&written) - session_start) * 1000 / rate); }

// The buffer has one second left.
bool mac_audio_full(void) { return atomic_load(&written) + (uint64_t)rate > (uint64_t)(rate * MAX_SECONDS); }

// One RMS level per 20 ms from `from_ms` on.
size_t mac_levels(uint64_t from_ms, float *out, size_t cap) {
    uint64_t end = atomic_load_explicit(&written, memory_order_acquire), step = (uint64_t)(rate / 50), at = session_start + (uint64_t)(from_ms * rate / 1000);
    size_t n = 0;
    for (; n < cap && at + step <= end; at += step) {
        float sum = 0;
        for (uint64_t i = at; i < at + step; i++) sum += samples[i] * samples[i];
        out[n++] = sqrtf(sum / step);
    }
    return n;
}

// The last 30 ms, dBFS.
float audio_loudness(void) {
    uint64_t end = atomic_load_explicit(&written, memory_order_acquire), n = (uint64_t)(rate * 0.03);
    if (end < session_start + n) return -120;
    float sum = 0;
    for (uint64_t i = end - n; i < end; i++) sum += samples[i] * samples[i];
    return 20 * log10f(sqrtf(sum / n) + 1e-6f);
}

// Feeds a recording instead of the microphone, at the speed it was spoken, then releases the key.
bool mac_audio_file(const uint8_t *p, size_t n) {
    AVAudioFile *f = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:str(p, n)] error:nil];
    if (!f) return false;
    AVAudioPCMBuffer *b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:f.processingFormat frameCapacity:(AVAudioFrameCount)f.length];
    if (![f readIntoBuffer:b error:nil]) return false;
    rate = f.processingFormat.sampleRate;
    session_start = 0;
    atomic_store(&written, 0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        uint64_t total = b.frameLength, step = (uint64_t)(rate / 100);
        CFTimeInterval t0 = CACurrentMediaTime();
        for (uint64_t at = 0; at < total; at += step) {
            uint64_t k = MIN(step, total - at);
            memcpy(samples + at, b.floatChannelData[0] + at, k * sizeof(float));
            atomic_store_explicit(&written, at + k, memory_order_release);
            CFTimeInterval wait = t0 + (at + k) / rate - CACurrentMediaTime();
            if (wait > 0) usleep((useconds_t)(wait * 1e6));
        }
        post(EV_RELEASE, 0);
    });
    return true;
}

// ---- speech to text, one job at a time off the main thread ----
static dispatch_queue_t stt_queue;
static struct transcribe_session *stt;
static NSMutableDictionary<NSNumber *, NSString *> *texts;

// Dropping a job stops it, or keeps it from starting.
static uint64_t stt_job;
static _Atomic bool stt_stop;
static NSMutableSet<NSNumber *> *stt_dropped;
static bool stt_stopped(void *u) { return stt_stop; }
void mac_stt_drop(uint64_t ident) {
    @synchronized(stt_dropped) {
        if (stt_job == ident) stt_stop = true;
        else [stt_dropped addObject:@(ident)];
    }
}

static NSString *run_stt(const float *pcm, int n) {
    struct transcribe_run_params p;
    transcribe_run_params_init(&p);
    p.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN;
    if (!stt || n <= 0) return nil;
    int status = transcribe_run(stt, pcm, n, &p);
    if (status == TRANSCRIBE_ERR_ABORTED) return nil;
    if (status != TRANSCRIBE_OK) {
        note([NSString stringWithFormat:@"speech model: %s", transcribe_status_string(status)]);
        // These two stop early but keep what was understood.
        if (status != TRANSCRIBE_ERR_OUTPUT_TRUNCATED && status != TRANSCRIBE_ERR_OUTPUT_REPETITION) return nil;
    }
    const char *t = transcribe_full_text(stt);
    return t ? [@(t) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
}

// Metal aborts the process when a model is still loaded at exit.
void mac_close(void) {
    mic_close();
    dispatch_sync(stt_queue, ^{ if (stt) transcribe_close(stt); stt = NULL; });
}

static NSMutableData *to_16k(uint64_t from, uint64_t to) {
    AVAudioFormat *in = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:rate channels:1 interleaved:NO];
    AVAudioFormat *out = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:16000 channels:1 interleaved:NO];
    AVAudioPCMBuffer *src = [[AVAudioPCMBuffer alloc] initWithPCMFormat:in frameCapacity:(AVAudioFrameCount)(to - from)];
    memcpy(src.floatChannelData[0], samples + from, (to - from) * sizeof(float));
    src.frameLength = (AVAudioFrameCount)(to - from);
    AVAudioPCMBuffer *dst = [[AVAudioPCMBuffer alloc] initWithPCMFormat:out frameCapacity:(AVAudioFrameCount)((to - from) * 16000 / rate + 512)];
    AVAudioConverter *c = [[AVAudioConverter alloc] initFromFormat:in toFormat:out];
    __block BOOL given = NO;
    [c convertToBuffer:dst error:nil withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount k, AVAudioConverterInputStatus *s) {
        *s = given ? AVAudioConverterInputStatus_EndOfStream : AVAudioConverterInputStatus_HaveData;
        if (given) return nil;
        given = YES;
        return src;
    }];
    return [NSMutableData dataWithBytes:dst.floatChannelData[0] length:dst.frameLength * sizeof(float)];
}

static void quiet(transcribe_log_level level, const char *msg, void *u) {}

// Loads the model and runs it once on silence: the first run compiles the GPU programs, about 0.6 s.
void mac_stt_load(const uint8_t *p, size_t n) {
    NSString *path = str(p, n);
    dispatch_async(stt_queue, ^{
        transcribe_log_set(quiet, NULL);
        transcribe_init_backends_default();
        if (transcribe_open(path.fileSystemRepresentation, NULL, NULL, &stt) == TRANSCRIBE_OK) {
            transcribe_set_abort_callback(stt, stt_stopped, NULL);
            float *silence = calloc(32000, sizeof(float));
            run_stt(silence, 32000);
            free(silence);
        }
        post(EV_READY, stt != NULL);
    });
}
void mac_stt(uint64_t ident, uint64_t from_ms, uint64_t to_ms) {
    uint64_t from = session_start + (uint64_t)(from_ms * rate / 1000), to = MIN(session_start + (uint64_t)(to_ms * rate / 1000), atomic_load(&written));
    NSMutableData *pcm = to > from ? to_16k(from, to) : nil;
    dispatch_async(stt_queue, ^{
        bool dropped;
        @synchronized(stt_dropped) {
            dropped = [stt_dropped containsObject:@(ident)];
            [stt_dropped removeObject:@(ident)];
            stt_job = ident;
            stt_stop = false;
        }
        NSString *t = pcm && !dropped ? run_stt(pcm.bytes, (int)(pcm.length / sizeof(float))) : nil;
        @synchronized(texts) { texts[@(ident)] = t ?: @""; }
        post(EV_STT, ident);
    });
}

// ---- HTTPS through the system stack, with keys kept in the Keychain ----
static NSURLSession *web;
static NSMutableDictionary<NSString *, NSString *> *keys;
static NSMutableDictionary<NSNumber *, NSNumber *> *statuses;

static NSString *const KEYCHAIN = @"dictation-relay";
static NSMutableDictionary<NSString *, NSString *> *bases;

static NSData *security(NSArray<NSString *> *arguments, NSString *input) {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/security"];
    t.arguments = arguments;
    NSPipe *in = [NSPipe pipe], *out = [NSPipe pipe];
    t.standardInput = in;
    t.standardOutput = out;
    t.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![t launchAndReturnError:nil]) return nil;
    [in.fileHandleForWriting writeData:[input ?: @"" dataUsingEncoding:NSUTF8StringEncoding] error:nil];
    [in.fileHandleForWriting closeFile];
    NSData *d = [out.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    return t.terminationStatus == 0 ? d : nil;
}
static NSString *stored_key(NSString *service) {
    NSData *d = security(@[ @"find-generic-password", @"-s", KEYCHAIN, @"-a", service, @"-w" ], nil);
    NSString *k = d ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
    return k.length ? k : nil;
}
void mac_key(const uint8_t *p, size_t n, const uint8_t *u, size_t un) {
    bases[str(p, n)] = str(u, un);
    keys[str(p, n)] = stored_key(str(p, n));
}
bool key_known(NSString *service) { return keys[service] != nil; }
bool mac_has_key(const uint8_t *p, size_t n) { return key_known(str(p, n)); }
static NSMutableURLRequest *request_with(NSString *url, NSString *secret) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [r setValue:[@"Bearer " stringByAppendingString:secret ?: @""] forHTTPHeaderField:@"Authorization"];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [r setValue:@"aius/0.1" forHTTPHeaderField:@"User-Agent"];
    return r;
}
static NSMutableURLRequest *request(NSString *url, NSString *service) { return request_with(url, keys[service]); }
// Opens the connection while the user speaks, so the real request skips the TLS handshake.
void mac_warm(const uint8_t *u, size_t un, const uint8_t *k, size_t kn) {
    [[web dataTaskWithRequest:request([str(u, un) stringByAppendingString:@"/models"], str(k, kn))
            completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {}] resume];
}
void mac_post(uint64_t ident, const uint8_t *u, size_t un, const uint8_t *k, size_t kn, const uint8_t *b, size_t bn) {
    NSMutableURLRequest *r = request([str(u, un) stringByAppendingString:@"/chat/completions"], str(k, kn));
    r.HTTPMethod = @"POST";
    r.HTTPBody = [NSData dataWithBytes:b length:bn];
    [[web dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *res, NSError *e) {
        @synchronized(texts) {
            texts[@(ident)] = (d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil) ?: @"";
            statuses[@(ident)] = @(e ? -(int)labs(e.code) : (int)((NSHTTPURLResponse *)res).statusCode);
        }
        post(EV_HTTP, ident);
    }] resume];
}
void key_save(NSString *service, NSString *key, void (^done)(NSString *)) {
    // The key goes on a command line read by `security`, so it may hold nothing that ends a word there.
    if ([key rangeOfString:@"^[A-Za-z0-9._-]{8,512}$" options:NSRegularExpressionSearch].location == NSNotFound) { dispatch_async(dispatch_get_main_queue(), ^{ done(@"Cette clé est mal formée"); }); return; }
    [[web dataTaskWithRequest:request_with([(bases[service] ?: @"") stringByAppendingString:@"/models"], key) completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger status = ((NSHTTPURLResponse *)r).statusCode;
        NSString *why = e ? @"Pas de réponse, réessaie" : status == 401 || status == 403 ? @"Le service refuse cette clé" : status != 200 ? [NSString stringWithFormat:@"Le service répond %ld", (long)status] : nil;
        // Off the network queue, where a slow Keychain would hold back a dictation's answer.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *trouble = why;
            if (!trouble) {
                // Through standard input: arguments can be read by every program on the Mac.
                security(@[ @"-i" ], [NSString stringWithFormat:@"add-generic-password -U -s %@ -a %@ -w %@\n", KEYCHAIN, service, key]);
                if (![stored_key(service) isEqual:key]) trouble = @"Le trousseau a refusé";
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!trouble) keys[service] = key;
                done(trouble);
            });
        });
    }] resume];
}

static NSString *const CLEANUP = @"nettoyage";
bool cleanup_on(void) { return [NSUserDefaults.standardUserDefaults objectForKey:CLEANUP] ? [NSUserDefaults.standardUserDefaults boolForKey:CLEANUP] : true; }
void cleanup_set(bool on) { [NSUserDefaults.standardUserDefaults setBool:on forKey:CLEANUP]; }
bool mac_cleanup(void) { return cleanup_on(); }

int32_t mac_status(uint64_t ident) {
    @synchronized(texts) { int32_t s = statuses[@(ident)].intValue; [statuses removeObjectForKey:@(ident)]; return s; }
}
// Copies a result out and forgets it. Returns its size, or 0 when it does not fit.
size_t mac_take(uint64_t ident, uint8_t *out, size_t cap) {
    NSData *d;
    @synchronized(texts) { d = [texts[@(ident)] dataUsingEncoding:NSUTF8StringEncoding]; [texts removeObjectForKey:@(ident)]; }
    if (d.length > cap) return 0;
    if (d.length) memcpy(out, d.bytes, d.length);
    return d.length;
}

// ---- paste into the front app, then give the clipboard back ----
void mac_paste(const uint8_t *p, size_t n) {
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    NSMutableArray<NSPasteboardItem *> *old = [NSMutableArray new];
    for (NSPasteboardItem *it in pb.pasteboardItems) {
        NSPasteboardItem *c = [NSPasteboardItem new];
        for (NSPasteboardType t in it.types) { NSData *d = [it dataForType:t]; if (d) [c setData:d forType:t]; }
        [old addObject:c];
    }
    NSPasteboardItem *mine = [NSPasteboardItem new];
    [mine setString:str(p, n) forType:NSPasteboardTypeString];
    [mine setString:@"" forType:@"org.nspasteboard.TransientType"];
    [pb clearContents];
    [pb writeObjects:@[ mine ]];
    NSInteger count = pb.changeCount;
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(src, 9, down);
        CGEventSetFlags(e, kCGEventFlagMaskCommand);
        CGEventPost(kCGSessionEventTap, e);
        CFRelease(e);
    }
    CFRelease(src);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (pb.changeCount != count) return;
        [pb clearContents];
        if (old.count) [pb writeObjects:old];
    });
}

// ---- the menu bar ----
@interface Menu : NSObject <NSMenuDelegate, NSApplicationDelegate>
@end
@implementation Menu
- (void)quit { post(EV_QUIT, 0); }
- (void)page:(NSMenuItem *)i { settings_open(i.tag); }
- (void)menuNeedsUpdate:(NSMenu *)m {
    NSString *keys = [shortcut_caps() componentsJoinedByString:@" "];
    m.itemArray[0].title = shortcut_hold() ? [NSString stringWithFormat:@"Maintiens %@ et parle", keys] : [NSString stringWithFormat:shortcut_taps() == 2 ? @"Appuie deux fois sur %@ et parle" : @"Appuie sur %@ et parle", keys];
}
// Opening the app again while it runs.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)a hasVisibleWindows:(BOOL)v { settings_open(PAGE_GENERAL); return NO; }
@end
/// The icon's ribbon A as a flat shape. The menu bar gives it the colour of its neighbours.
static NSImage *bar_icon(void) {
    NSImage *flat = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:YES drawingHandler:^BOOL(NSRect r) {
        // Measured on icon/source.png, where the letter goes from 250 to 770.
        NSAffineTransform *t = [NSAffineTransform transform];
        [t translateXBy:r.size.width / 2 yBy:r.size.height / 2];
        [t scaleBy:r.size.width * 14 / 18 / 520];
        [t translateXBy:-512 yBy:-510];
        [t concat];
        NSRectClip(NSMakeRect(200, 250, 624, 520)); // flat top and feet
        NSBezierPath *a = [NSBezierPath bezierPath];
        a.lineWidth = 86;
        [a moveToPoint:NSMakePoint(286, 820)];
        [a lineToPoint:NSMakePoint(516, 210)];
        [a moveToPoint:NSMakePoint(485, 210)];
        [a lineToPoint:NSMakePoint(640, 600)];
        [a moveToPoint:NSMakePoint(385, 625)];
        [a curveToPoint:NSMakePoint(612, 578) controlPoint1:NSMakePoint(470, 668) controlPoint2:NSMakePoint(540, 560)];
        [a curveToPoint:NSMakePoint(742, 820) controlPoint1:NSMakePoint(680, 596) controlPoint2:NSMakePoint(700, 700)];
        [a stroke];
        return YES;
    }];
    flat.template = YES;
    flat.accessibilityDescription = @"Aius";
    return flat;
}
static Menu *menu_target;
static NSStatusItem *item;

void mac_init(bool ui) {
    queue = [NSMutableArray new];
    texts = [NSMutableDictionary new];
    stt_dropped = [NSMutableSet new];
    statuses = [NSMutableDictionary new];
    keys = [NSMutableDictionary new];
    bases = [NSMutableDictionary new];
    samples = calloc((size_t)MAX_RATE * MAX_SECONDS, sizeof(float)); // pages are only used once written
    stt_queue = dispatch_queue_create("aius.stt", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    c.timeoutIntervalForRequest = 15;
    web = [NSURLSession sessionWithConfiguration:c];
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    if (!ui) return;
    overlay_make();
    // Without this menu, copy and paste do nothing in the settings window.
    NSMenu *bar = [NSMenu new], *edit = [[NSMenu alloc] initWithTitle:@"Édition"];
    [edit addItemWithTitle:@"Annuler" action:@selector(undo:) keyEquivalent:@"z"];
    [edit addItemWithTitle:@"Couper" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copier" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Coller" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Tout sélectionner" action:@selector(selectAll:) keyEquivalent:@"a"];
    [edit addItemWithTitle:@"Fermer" action:@selector(performClose:) keyEquivalent:@"w"];
    [bar addItemWithTitle:@"Édition" action:nil keyEquivalent:@""].submenu = edit;
    NSApp.mainMenu = bar;
    menu_target = [Menu new];
    NSApp.delegate = menu_target;
    item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    item.button.image = bar_icon();
    NSMenu *m = [NSMenu new];
    m.delegate = menu_target;
    [m addItemWithTitle:@"Aius" action:nil keyEquivalent:@""];
    [m addItem:NSMenuItem.separatorItem];
    NSArray *pages = @[ @"Réglages…", @"Dictionnaire…", @"Historique…" ];
    for (NSInteger i = PAGE_GENERAL; i <= PAGE_HISTORY; i++) {
        NSMenuItem *p = [m addItemWithTitle:pages[(NSUInteger)i] action:@selector(page:) keyEquivalent:@""];
        p.target = menu_target;
        p.tag = i;
    }
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Quitter" action:@selector(quit) keyEquivalent:@""].target = menu_target;
    item.menu = m;
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {}];
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES});
}

// Waits up to `ms` for the next event while the interface keeps running.
uint32_t mac_next(uint32_t ms, uint64_t *ident, bool ui) {
    @autoreleasepool {
        if (ui) shortcut_try();
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
        for (;;) {
            @synchronized(queue) {
                if (queue.count) {
                    NSArray *e = queue[0];
                    [queue removeObjectAtIndex:0];
                    *ident = [e[1] unsignedLongLongValue];
                    return [e[0] unsignedIntValue];
                }
            }
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
            if (!e) return EV_NONE;
            [NSApp sendEvent:e];
        }
    }
}
