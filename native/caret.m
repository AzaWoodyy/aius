// Asynchronous, bounded macOS Accessibility caret-context probe for zero-overhead local seam stitching.
// Runs off the main thread: at the press, at each pause, and when dictation finishes, in parallel with STT and cleanup.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#include <os/lock.h>
#include <string.h>
#include <unistd.h>
#include "native.h"

enum { CARET_WINDOW = 32, CARET_MAX_VALUE_FALLBACK = 4096, CARET_BUF_CAP = 128 };
static const float CARET_AX_TIMEOUT = 0.03f;

uint32_t caret_classify_app(NSString *bundle_id, NSString *subrole) {
    if (subrole && [subrole isEqualToString:(__bridge NSString *)kAXSearchFieldSubrole]) return CARET_SEARCH;
    if (!bundle_id.length) return CARET_PROSE;
    if ([bundle_id isEqualToString:@"com.apple.Spotlight"] ||
        [bundle_id isEqualToString:@"com.raycast.macos"] ||
        [bundle_id isEqualToString:@"com.runningwithcrayons.Alfred"]) {
        return CARET_SEARCH;
    }
    if ([bundle_id isEqualToString:@"com.apple.Terminal"] ||
        [bundle_id isEqualToString:@"com.googlecode.iterm2"] ||
        [bundle_id isEqualToString:@"dev.warp.Warp-Stable"] ||
        [bundle_id isEqualToString:@"dev.warp.Warp-Preview"] ||
        [bundle_id isEqualToString:@"com.mitchellh.ghostty"] ||
        [bundle_id isEqualToString:@"net.kovidgoyal.kitty"] ||
        [bundle_id isEqualToString:@"org.alacritty"] ||
        [bundle_id isEqualToString:@"com.github.wez.wezterm"] ||
        [bundle_id isEqualToString:@"co.zeit.hyper"] ||
        [bundle_id isEqualToString:@"com.raphaelamorim.rio"]) {
        return CARET_TERMINAL;
    }
    if ([bundle_id isEqualToString:@"dev.zed.Zed"] ||
        [bundle_id isEqualToString:@"dev.zed.Zed-Preview"] ||
        [bundle_id isEqualToString:@"com.microsoft.VSCode"] ||
        [bundle_id isEqualToString:@"com.microsoft.VSCodeInsiders"] ||
        [bundle_id isEqualToString:@"com.todesktop.230313mzl4w4u92"] ||
        [bundle_id isEqualToString:@"com.exafunction.windsurf"] ||
        [bundle_id isEqualToString:@"com.apple.dt.Xcode"] ||
        [bundle_id isEqualToString:@"com.sublimetext.4"] ||
        [bundle_id isEqualToString:@"com.sublimetext.3"] ||
        [bundle_id isEqualToString:@"com.panic.Nova"] ||
        [bundle_id isEqualToString:@"com.barebones.bbedit"] ||
        [bundle_id hasPrefix:@"com.jetbrains."]) {
        return CARET_CODE;
    }
    return CARET_PROSE;
}

static NSString *trim_edge_surrogates(NSString *s, BOOL trim_leading, BOOL trim_trailing) {
    NSUInteger start = 0, end = s.length;
    if (trim_leading && start < end) {
        unichar c = [s characterAtIndex:start];
        if (c >= 0xDC00 && c <= 0xDFFF) start++;
    }
    if (trim_trailing && start < end) {
        unichar c = [s characterAtIndex:end - 1];
        if (c >= 0xD800 && c <= 0xDBFF) end--;
    }
    if (start == 0 && end == s.length) return s;
    return start < end ? [s substringWithRange:NSMakeRange(start, end - start)] : @"";
}

void caret_split_window(NSString *chunk, NSUInteger before_units, NSString **out_before, NSString **out_after) {
    if (!chunk.length) {
        *out_before = @"";
        *out_after = @"";
        return;
    }
    NSUInteger split = MIN(before_units, chunk.length);
    NSString *b = split ? [chunk substringToIndex:split] : @"";
    NSString *a = split < chunk.length ? [chunk substringFromIndex:split] : @"";
    *out_before = trim_edge_surrogates(b, YES, YES);
    *out_after = trim_edge_surrogates(a, YES, YES);
}

static size_t copy_utf8_capped(NSString *s, uint8_t *dst, size_t cap, bool keep_tail) {
    if (!s.length || cap == 0) return 0;
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    if (!d.length) return 0;
    const uint8_t *bytes = (const uint8_t *)d.bytes;
    if (d.length <= cap) {
        memcpy(dst, bytes, d.length);
        return d.length;
    }
    if (keep_tail) {
        size_t start = d.length - cap;
        while (start < d.length && (bytes[start] & 0xC0) == 0x80) start++;
        size_t n = d.length - start;
        if (n) memcpy(dst, bytes + start, n);
        return n;
    }
    size_t n = cap;
    while (n > 0 && (bytes[n] & 0xC0) == 0x80) n--;
    if (n) memcpy(dst, bytes, n);
    return n;
}

typedef struct {
    uint64_t session;
    uint64_t probe; // one session probes several times, and only the last probe may answer
    pid_t front_pid;
    uint32_t bundle_kind;
    uint32_t kind;
    bool ready;
    bool secure_known;
    bool password; // seen in this session: its words may hold the password even after the focus moved
    bool secure;
    uint8_t before[CARET_BUF_CAP];
    size_t before_len;
    uint8_t after[CARET_BUF_CAP];
    size_t after_len;
} CaretCache;

static os_unfair_lock caret_lock = OS_UNFAIR_LOCK_INIT;
static CaretCache caret_cache;
static dispatch_semaphore_t caret_done;
static dispatch_queue_t caret_queue;

static NSString *ax_string_for_range(AXUIElementRef el, NSInteger loc, NSInteger len) {
    if (loc < 0 || len <= 0) return nil;
    CFRange r = {loc, len};
    AXValueRef rv = AXValueCreate(kAXValueCFRangeType, &r);
    if (!rv) return nil;
    CFTypeRef chunk = NULL;
    NSString *out = nil;
    if (AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute, rv, &chunk) == kAXErrorSuccess && chunk) {
        if (CFGetTypeID(chunk) == CFStringGetTypeID()) out = [(__bridge NSString *)chunk copy];
        CFRelease(chunk);
    }
    CFRelease(rv);
    return out;
}

static void publish_secure(uint64_t probe, bool sec, dispatch_semaphore_t sem) {
    bool wake = false;
    os_unfair_lock_lock(&caret_lock);
    if (caret_cache.probe == probe && !caret_cache.secure_known) {
        caret_cache.secure = sec || caret_cache.password;
        caret_cache.secure_known = true;
        wake = true;
    }
    os_unfair_lock_unlock(&caret_lock);
    if (wake && sem) dispatch_semaphore_signal(sem);
}

static void run_caret_probe(uint64_t session, uint64_t probe, bool text, pid_t front_pid, NSString *front_bundle, dispatch_semaphore_t sem) {
    os_unfair_lock_lock(&caret_lock);
    bool stale = (caret_cache.probe != probe);
    os_unfair_lock_unlock(&caret_lock);
    if (stale || front_pid <= 0 || front_pid == getpid()) return;

    // Chromium and Electron show no focused field until something reads the role of the app.
    // The press and the pauses do it, so the last probe answers without one more round trip.
    if (!text) {
        AXUIElementRef app = AXUIElementCreateApplication(front_pid);
        AXUIElementSetMessagingTimeout(app, CARET_AX_TIMEOUT);
        CFTypeRef role = NULL;
        if (AXUIElementCopyAttributeValue(app, kAXRoleAttribute, &role) == kAXErrorSuccess && role) CFRelease(role);
        CFRelease(app);
    }

    AXUIElementRef sys = AXUIElementCreateSystemWide();
    static dispatch_once_t ax_timeout_once;
    dispatch_once(&ax_timeout_once, ^{ AXUIElementSetMessagingTimeout(sys, CARET_AX_TIMEOUT); });
    CFTypeRef focused = NULL;
    AXError ferr = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute, &focused);
    CFRelease(sys);
    if (ferr != kAXErrorSuccess || !focused) {
        publish_secure(probe, ferr == kAXErrorCannotComplete, sem);
        return;
    }

    AXUIElementRef el = (AXUIElementRef)focused;
    pid_t ax_pid = 0;
    AXUIElementGetPid(el, &ax_pid);
    if (ax_pid == getpid()) {
        CFRelease(focused);
        publish_secure(probe, false, sem);
        return;
    }
    AXUIElementSetMessagingTimeout(el, CARET_AX_TIMEOUT);

    CFStringRef attrs[] = {kAXSubroleAttribute, kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute};
    CFArrayRef attrArray = CFArrayCreate(kCFAllocatorDefault, (const void **)attrs, 3, &kCFTypeArrayCallBacks);
    CFArrayRef values = NULL;
    AXError err = AXUIElementCopyMultipleAttributeValues(el, attrArray, 0, &values);
    CFRelease(attrArray);
    if (err != kAXErrorSuccess || !values || CFGetTypeID(values) != CFArrayGetTypeID() || CFArrayGetCount(values) != 3) {
        if (values) CFRelease(values);
        CFRelease(focused);
        publish_secure(probe, err == kAXErrorCannotComplete, sem);
        return;
    }

    NSString *subrole = nil;
    bool secure = IsSecureEventInputEnabled();
    CFTypeRef sub = CFArrayGetValueAtIndex(values, 0);
    if (sub && CFGetTypeID(sub) == CFStringGetTypeID()) {
        subrole = [(__bridge NSString *)sub copy];
        if (CFEqual(sub, kAXSecureTextFieldSubrole)) secure = true;
    }
    if (secure) {
        os_unfair_lock_lock(&caret_lock);
        if (caret_cache.session == session) caret_cache.password = true;
        os_unfair_lock_unlock(&caret_lock);
    }
    // Publish secure status immediately before slower surrounding-text AX queries.
    publish_secure(probe, secure, sem);
    if (!text) {
        CFRelease(values);
        CFRelease(focused);
        return;
    }

    NSString *effective_bundle = front_bundle;
    if (ax_pid > 0 && ax_pid != front_pid) {
        NSRunningApplication *axApp = [NSRunningApplication runningApplicationWithProcessIdentifier:ax_pid];
        if (axApp.bundleIdentifier.length) effective_bundle = axApp.bundleIdentifier;
    }
    uint32_t kind = caret_classify_app(effective_bundle, subrole);

    int64_t totalChars = -1;
    CFTypeRef num = CFArrayGetValueAtIndex(values, 2);
    if (num && CFGetTypeID(num) == CFNumberGetTypeID()) {
        CFNumberGetValue((CFNumberRef)num, kCFNumberSInt64Type, &totalChars);
    }

    CFRange sel = {0, 0};
    CFTypeRef rng = CFArrayGetValueAtIndex(values, 1);
    bool hasRange = !secure && rng && CFGetTypeID(rng) == AXValueGetTypeID() &&
                    AXValueGetType((AXValueRef)rng) == kAXValueCFRangeType &&
                    AXValueGetValue((AXValueRef)rng, kAXValueCFRangeType, &sel) &&
                    sel.location >= 0 && sel.length >= 0 &&
                    sel.location != (CFIndex)NSNotFound &&
                    (totalChars < 0 || (sel.location <= totalChars && sel.length <= totalChars - sel.location));
    CFRelease(values);

    NSString *before = @"";
    NSString *after = @"";
    if (hasRange) {
        NSInteger loc = (NSInteger)sel.location;
        NSInteger slen = (NSInteger)sel.length;
        NSInteger bStart = MAX(0, loc - CARET_WINDOW);
        NSInteger bLen = loc - bStart;
        NSInteger aStart = loc + slen;
        NSInteger aLen = totalChars >= 0 ? MAX(0, MIN(CARET_WINDOW, (NSInteger)totalChars - aStart)) : CARET_WINDOW;
        // Guard against Electron/VSCode reporting bogus {0, 0} with unknown totalChars and no readable text.
        bool got = (bLen == 0 && aLen == 0 && totalChars == 0);

        if (!got && slen == 0) {
            NSString *chunk = ax_string_for_range(el, bStart, bLen + aLen);
            if (chunk) {
                caret_split_window(chunk, (NSUInteger)bLen, &before, &after);
                got = true;
            } else if (totalChars < 0 && bLen > 0) {
                // App did not report total character count and rejected an out-of-range tail; fetch `before` alone.
                NSString *bOnly = ax_string_for_range(el, bStart, bLen);
                if (bOnly) {
                    before = trim_edge_surrogates(bOnly, YES, YES);
                    got = true;
                }
            }
        } else if (!got) {
            if (bLen > 0) {
                NSString *bChunk = ax_string_for_range(el, bStart, bLen);
                if (bChunk) {
                    before = trim_edge_surrogates(bChunk, YES, YES);
                    got = true;
                }
            }
            if (aLen > 0) {
                NSString *aChunk = ax_string_for_range(el, aStart, aLen);
                if (aChunk) {
                    after = trim_edge_surrogates(aChunk, YES, YES);
                    got = true;
                }
            }
        }

        // Bounded fallback only for small text controls whose AXValue length matches totalChars.
        if (!got && totalChars >= 0 && totalChars <= CARET_MAX_VALUE_FALLBACK) {
            CFTypeRef val = NULL;
            if (AXUIElementCopyAttributeValue(el, kAXValueAttribute, &val) == kAXErrorSuccess && val) {
                if (CFGetTypeID(val) == CFStringGetTypeID()) {
                    NSString *s = (__bridge NSString *)val;
                    NSInteger len = (NSInteger)s.length;
                    if (len == totalChars) {
                        NSInteger cloc = MIN(loc, len);
                        NSInteger cend = MIN(cloc + slen, len);
                        NSInteger bs = MAX(0, cloc - CARET_WINDOW);
                        NSInteger ae = MIN(len, cend + CARET_WINDOW);
                        if (cloc > bs) before = trim_edge_surrogates([s substringWithRange:NSMakeRange((NSUInteger)bs, (NSUInteger)(cloc - bs))], YES, YES);
                        if (ae > cend) after = trim_edge_surrogates([s substringWithRange:NSMakeRange((NSUInteger)cend, (NSUInteger)(ae - cend))], YES, YES);
                    }
                }
                CFRelease(val);
            }
        }
    }
    CFRelease(focused);

    os_unfair_lock_lock(&caret_lock);
    if (caret_cache.probe == probe) {
        bool sec = caret_cache.secure || secure;
        caret_cache.kind = kind;
        caret_cache.before_len = sec ? 0 : copy_utf8_capped(before, caret_cache.before, CARET_BUF_CAP, true);
        caret_cache.after_len = sec ? 0 : copy_utf8_capped(after, caret_cache.after, CARET_BUF_CAP, false);
        caret_cache.ready = true;
    }
    os_unfair_lock_unlock(&caret_lock);
}

/// `text`: also read what stands around the caret. The press wakes the app, and like a pause it only checks whether the field is a password.
void mac_caret_probe(uint64_t session, bool text) {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    pid_t pid = front.processIdentifier;
    NSString *bundle = [front.bundleIdentifier copy] ?: @"";
    uint32_t bkind = caret_classify_app(bundle, nil);
    bool sec = IsSecureEventInputEnabled();
    bool trusted = AXIsProcessTrusted();

    os_unfair_lock_lock(&caret_lock);
    caret_cache.password = sec || (caret_cache.session == session && caret_cache.password);
    sec = caret_cache.password;
    // Even with no field to read: it waits its turn behind a probe that may be reading a password.
    bool should_probe = !sec && trusted;
    dispatch_semaphore_t sem = should_probe ? dispatch_semaphore_create(0) : nil;
    caret_cache.session = session;
    uint64_t probe = ++caret_cache.probe;
    caret_cache.front_pid = pid;
    caret_cache.bundle_kind = bkind;
    caret_cache.kind = bkind;
    caret_cache.ready = !should_probe;
    caret_cache.secure_known = !should_probe;
    caret_cache.secure = sec;
    caret_cache.before_len = 0;
    caret_cache.after_len = 0;
    caret_done = sem;
    os_unfair_lock_unlock(&caret_lock);

    if (!should_probe) return;
    if (!caret_queue) caret_queue = dispatch_queue_create("aius.caret", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    dispatch_async(caret_queue, ^{
        @autoreleasepool { run_caret_probe(session, probe, text, pid, bundle, sem); }
        publish_secure(probe, false, sem);
        os_unfair_lock_lock(&caret_lock);
        if (caret_cache.probe == probe) caret_cache.ready = true;
        os_unfair_lock_unlock(&caret_lock);
    });
}

bool caret_last_secure(void) {
    if (IsSecureEventInputEnabled()) return true;
    os_unfair_lock_lock(&caret_lock);
    bool sec = (caret_cache.session && (!caret_cache.secure_known || caret_cache.secure));
    os_unfair_lock_unlock(&caret_lock);
    return sec;
}

bool mac_caret_secure(uint64_t session) {
    if (IsSecureEventInputEnabled()) return true;
    dispatch_semaphore_t sem = nil;
    os_unfair_lock_lock(&caret_lock);
    if (caret_cache.session != session) {
        os_unfair_lock_unlock(&caret_lock);
        return false;
    }
    if (caret_cache.secure_known) {
        bool sec = caret_cache.secure;
        os_unfair_lock_unlock(&caret_lock);
        return sec;
    }
    sem = caret_done;
    os_unfair_lock_unlock(&caret_lock);

    if (sem && dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 35 * NSEC_PER_MSEC)) == 0) {
        dispatch_semaphore_signal(sem);
    }

    os_unfair_lock_lock(&caret_lock);
    bool sec = false;
    if (caret_cache.session == session) {
        if (!caret_cache.secure_known) {
            // Latch fail-private on timeout so neither cleanup nor history leaks a slow password field.
            caret_cache.secure = true;
            caret_cache.secure_known = true;
        }
        sec = caret_cache.secure;
    }
    os_unfair_lock_unlock(&caret_lock);
    return sec;
}

/// With an early cleanup the paste can come before the probe has read the text: wait for it, 60 ms at most.
void mac_caret_settle(uint64_t session) {
    for (int i = 0; i < 60; i++) {
        os_unfair_lock_lock(&caret_lock);
        bool wait = caret_cache.session == session && !caret_cache.ready;
        os_unfair_lock_unlock(&caret_lock);
        if (!wait) return;
        usleep(1000);
    }
}

uint32_t mac_caret_kind(uint64_t session) {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    pid_t pid = front.processIdentifier;
    os_unfair_lock_lock(&caret_lock);
    bool match = (caret_cache.session == session && caret_cache.front_pid == pid);
    uint32_t kind = match ? (caret_cache.ready ? caret_cache.kind : caret_cache.bundle_kind) : UINT32_MAX;
    os_unfair_lock_unlock(&caret_lock);
    if (kind != UINT32_MAX) return kind;
    return caret_classify_app(front.bundleIdentifier, nil);
}

size_t mac_caret_before(uint64_t session, uint8_t *out, size_t cap) {
    pid_t pid = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    os_unfair_lock_lock(&caret_lock);
    size_t n = 0;
    if (caret_cache.session == session && caret_cache.ready && !caret_cache.secure && caret_cache.front_pid == pid) {
        n = caret_cache.before_len < cap ? caret_cache.before_len : cap;
        if (n) memcpy(out, caret_cache.before, n);
    }
    os_unfair_lock_unlock(&caret_lock);
    return n;
}

size_t mac_caret_after(uint64_t session, uint8_t *out, size_t cap) {
    pid_t pid = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    os_unfair_lock_lock(&caret_lock);
    size_t n = 0;
    if (caret_cache.session == session && caret_cache.ready && !caret_cache.secure && caret_cache.front_pid == pid) {
        n = caret_cache.after_len < cap ? caret_cache.after_len : cap;
        if (n) memcpy(out, caret_cache.after, n);
    }
    os_unfair_lock_unlock(&caret_lock);
    return n;
}
