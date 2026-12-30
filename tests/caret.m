// The caret probe against a fake Accessibility service: slow answers, and a focus that moves out of a password field.
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
static _Atomic bool password, asleep; static _Atomic int slow_ms, role_ms, asked, front = 1;
@interface FakeApp : NSObject @end
@implementation FakeApp
- (pid_t)processIdentifier { return front; }
- (NSString *)bundleIdentifier { return @"test"; }
@end
@interface FakeSpace : NSObject @end
@implementation FakeSpace
- (FakeApp *)frontmostApplication { return [FakeApp new]; }
@end
static FakeSpace *space(void) { return [FakeSpace new]; }
// Like Chromium: no focused element until something reads the role of the app.
static AXError one(AXUIElementRef e, CFStringRef a, CFTypeRef *o) {
    if (CFEqual(a, kAXRoleAttribute)) { asleep = false; *o = CFRetain(kAXApplicationRole); return kAXErrorSuccess; }
    if (asleep) return kAXErrorNoValue;
    *o = CFRetain(e);
    return kAXErrorSuccess;
}
static AXError many(AXUIElementRef e, CFArrayRef a, AXCopyMultipleAttributeOptions x, CFArrayRef *o) {
    bool was = password; asked++;
    usleep(role_ms * 1000);
    CFRange r = {7, 0};
    AXValueRef v = AXValueCreate(kAXValueCFRangeType, &r);
    *o = (CFArrayRef)CFBridgingRetain(@[ was ? (__bridge NSString *)kAXSecureTextFieldSubrole : @"", (__bridge_transfer id)v, @7 ]);
    return kAXErrorSuccess;
}
static AXError text(AXUIElementRef e, CFStringRef a, CFTypeRef p, CFTypeRef *o) { usleep(slow_ms * 1000); *o = CFBridgingRetain(@"Bonjour"); return kAXErrorSuccess; }
static AXError owner(AXUIElementRef e, pid_t *p) { *p = 1; return kAXErrorSuccess; }
#define AXUIElementCopyAttributeValue one
#define AXUIElementCopyMultipleAttributeValues many
#define AXUIElementCopyParameterizedAttributeValue text
#define AXUIElementGetPid owner
#define AXIsProcessTrusted() true
#define IsSecureEventInputEnabled() false
#define NSWorkspace FakeWorkspace
@interface FakeWorkspace : NSObject @property (class, readonly) FakeSpace *sharedWorkspace; @end
@implementation FakeWorkspace + (FakeSpace *)sharedWorkspace { return space(); } @end
#include "../native/caret.m"

static int failed;
// Starts a probe and returns once it is reading the field.
static void probe_begun(uint64_t session) { int n = asked; mac_caret_probe(session, false); while (asked == n) usleep(100); }
static void ck(const char *name, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", name); failed += !ok; }
int main(void) {
    uint8_t b[64];
    slow_ms = 20;
    mac_caret_probe(1, true);
    ck("a normal field is not secure", !mac_caret_secure(1));
    ck("text pasted at once still knows what stands before the caret", (mac_caret_settle(1), mac_caret_before(1, b, 64) == 7));

    slow_ms = 45;
    mac_caret_probe(2, false); usleep(3000); mac_caret_probe(2, true);
    ck("a pause just before the end does not make a normal field look secure", !mac_caret_secure(2));
    mac_caret_settle(2);

    slow_ms = 0; password = true;
    mac_caret_probe(3, true);
    ck("a password field is secure", mac_caret_secure(3));
    password = false;
    mac_caret_probe(3, true);
    ck("a dictation that began in a password field stays secure", mac_caret_secure(3));
    mac_caret_probe(4, true);
    ck("the next dictation is not", !mac_caret_secure(4));
    role_ms = 8; password = true;
    probe_begun(5); password = false; mac_caret_probe(5, true);
    ck("a password seen by a probe that was replaced still counts", mac_caret_secure(5));
    front = 2;
    ck("a password dictation stays out of the history after a change of app", caret_last_secure());
    front = 1; password = true;
    probe_begun(6); password = false; front = getpid(); mac_caret_probe(6, true);
    ck("a password still counts when the dictation ends in a window of Aius", mac_caret_secure(6));
    front = 1; password = true;
    probe_begun(7); password = false; front = 0; mac_caret_probe(7, true);
    ck("and when no app is in front", mac_caret_secure(7));
    front = 1; role_ms = 0; asleep = true;
    mac_caret_probe(9, false); mac_caret_settle(9); mac_caret_probe(9, true); mac_caret_settle(9);
    ck("an app whose accessibility sleeps is woken, and its text is read", mac_caret_before(9, b, 64) == 7);
    front = getpid();
    mac_caret_probe(8, true);
    ck("a window of Aius is not secure", !mac_caret_secure(8) && !caret_last_secure());
    printf("%d failed\n", failed);
    return failed > 0;
}
