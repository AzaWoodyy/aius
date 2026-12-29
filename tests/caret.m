// The caret probe against a fake Accessibility service: slow answers, and a focus that moves out of a password field.
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
static _Atomic bool password; static _Atomic int slow_ms, role_ms;
static AXError one(AXUIElementRef e, CFStringRef a, CFTypeRef *o) { *o = CFRetain(e); return kAXErrorSuccess; }
static AXError many(AXUIElementRef e, CFArrayRef a, AXCopyMultipleAttributeOptions x, CFArrayRef *o) {
    bool was = password;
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
#include "../native/caret.m"

static int failed;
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
    mac_caret_probe(5, false); usleep(3000); password = false; mac_caret_probe(5, true);
    ck("a password seen by a probe that was replaced still counts", mac_caret_secure(5));
    printf("%d failed\n", failed);
    return failed > 0;
}
