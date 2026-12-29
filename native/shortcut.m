// The dictation shortcut: modifiers alone are watched without swallowing anything, a key with modifiers is reserved with the system,
// and fn alone is taken before other apps, because one that uses it too hides it from everyone after it.
#import <Carbon/Carbon.h>
#include "native.h"

static const NSEventModifierFlags FOUR = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagShift | NSEventModifierFlagCommand;
static const NSEventModifierFlags FN = NSEventModifierFlagFunction;
static NSString *const SHORTCUT = @"raccourci", *const HOLD = @"maintien", *const TAPS = @"mainsLibres";

static NSUserDefaults *prefs(void) { return NSUserDefaults.standardUserDefaults; }
bool shortcut_hold(void) { return [prefs() objectForKey:HOLD] ? [prefs() boolForKey:HOLD] : true; }
NSInteger shortcut_taps(void) {
    NSInteger n = [prefs() objectForKey:TAPS] ? [prefs() integerForKey:TAPS] : 1;
    return n < 0 || n > 2 ? 1 : n;
}
void shortcut_set_hold(bool on) {
    [prefs() setBool:on forKey:HOLD];
    if (!on && shortcut_taps() == 0) [prefs() setInteger:1 forKey:TAPS];
}
void shortcut_set_taps(NSInteger taps) {
    [prefs() setInteger:taps forKey:TAPS];
    if (taps == 0) [prefs() setBool:YES forKey:HOLD];
}
bool mac_hold(void) { return shortcut_hold(); }
uint32_t mac_taps(void) { return (uint32_t)shortcut_taps(); }

// ---- the shortcut itself ----
/// `key` is -1 for modifiers alone. `side` is the key code of a modifier used alone, so left and right differ, or 0.
typedef struct { NSEventModifierFlags mods; int key, side; } Shortcut;
static Shortcut current;
static NSString *name; // of the key, as printed on the user's keyboard
static bool loaded;

static bool held, ready, recording;
// Another key or modifier joined in: this is some other shortcut, until every modifier is up.
static bool foreign;
static NSTimeInterval held_since;
static EventHotKeyRef hot;

static NSArray<NSString *> *caps(Shortcut s, NSString *key) {
    NSMutableArray *out = [NSMutableArray new];
    bool right = s.side == kVK_RightControl || s.side == kVK_RightOption || s.side == kVK_RightCommand;
    NSString *tail = right ? @" droite" : s.side && s.side != kVK_Function ? @" gauche" : @"";
    if (s.mods & FN) [out addObject:@"fn"];
    if (s.mods & NSEventModifierFlagControl) [out addObject:[@"⌃" stringByAppendingString:tail]];
    if (s.mods & NSEventModifierFlagOption) [out addObject:[@"⌥" stringByAppendingString:tail]];
    if (s.mods & NSEventModifierFlagShift) [out addObject:@"⇧"];
    if (s.mods & NSEventModifierFlagCommand) [out addObject:[@"⌘" stringByAppendingString:tail]];
    if (key.length) [out addObject:key];
    return out;
}
static void load(void) {
    if (loaded) return;
    loaded = true;
    current = (Shortcut){NSEventModifierFlagControl | NSEventModifierFlagOption, -1, 0};
    NSDictionary *d = [prefs() dictionaryForKey:SHORTCUT];
    if (![d[@"mods"] isKindOfClass:NSNumber.class] || ![d[@"touche"] isKindOfClass:NSNumber.class] || ![d[@"cote"] isKindOfClass:NSNumber.class]) return;
    Shortcut s = {[d[@"mods"] unsignedIntegerValue] & (FOUR | FN), [d[@"touche"] intValue], [d[@"cote"] intValue]};
    if (s.mods == 0 && s.key < 0) return;
    current = s;
    name = [d[@"nom"] isKindOfClass:NSString.class] ? d[@"nom"] : nil;
}
NSArray<NSString *> *shortcut_caps(void) { load(); return caps(current, name); }

static OSStatus on_hot(EventHandlerCallRef c, EventRef e, void *u) {
    if (GetEventKind(e) == kEventHotKeyPressed) {
        if (held) return noErr;
        held = true;
        held_since = GetEventTime(e);
        post(EV_PRESS, 0);
    } else if (held) {
        held = false;
        post(EV_RELEASE, (uint64_t)((GetEventTime(e) - held_since) * 1000));
    }
    return noErr;
}
static bool reserve(Shortcut s) {
    if (s.key < 0) return true;
    static bool handler;
    if (!handler) {
        EventTypeSpec kinds[] = {{kEventClassKeyboard, kEventHotKeyPressed}, {kEventClassKeyboard, kEventHotKeyReleased}};
        handler = InstallEventHandler(GetEventDispatcherTarget(), on_hot, 2, kinds, NULL, NULL) == noErr;
    }
    UInt32 m = (s.mods & NSEventModifierFlagControl ? controlKey : 0) | (s.mods & NSEventModifierFlagOption ? optionKey : 0) | (s.mods & NSEventModifierFlagShift ? shiftKey : 0) |
               (s.mods & NSEventModifierFlagCommand ? cmdKey : 0);
    return handler && RegisterEventHotKey((UInt32)s.key, m, (EventHotKeyID){'aius', 1}, GetEventDispatcherTarget(), 0, &hot) == noErr;
}
static void release(void) {
    if (hot) UnregisterEventHotKey(hot);
    hot = NULL;
    held = false;
}

// ---- fn alone, on its own thread so that a busy app never delays the keyboard ----
static const int GLOBE = 179; // a key press macOS adds when fn goes up
static CFMachPortRef fn_tap;
static void on_key(NSEvent *e);
static void record(NSEvent *e);

static CGEventRef on_fn(CGEventTapProxy p, CGEventType type, CGEventRef e, void *u) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CFMachPortRef tap = fn_tap;
        if (tap) CGEventTapEnable(tap, true);
        return e;
    }
    if (CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode) != kVK_Function) return e;
    id kept = (__bridge_transfer id)CGEventCreateCopy(e);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSEvent *k = [NSEvent eventWithCGEvent:(__bridge CGEventRef)kept];
        if (recording) record(k);
        else on_key(k);
    });
    return NULL;
}
static void fn_thread_run(void) {
    [NSThread currentThread].name = @"aius.fn";
    [NSRunLoop.currentRunLoop addPort:[NSMachPort port] forMode:NSDefaultRunLoopMode]; // keeps it alive without a tap
    [NSRunLoop.currentRunLoop run];
}
/// Takes fn while it is the shortcut or may become it. The last app to ask is the first served, so asking again puts Aius back in front.
static void take_fn(void) {
    static NSThread *thread;
    static CFRunLoopRef loop;
    if (fn_tap) {
        CFMachPortRef old = fn_tap;
        fn_tap = NULL;
        CFMachPortInvalidate(old);
        CFRelease(old);
    }
    if (!AXIsProcessTrusted() || !(recording || current.mods == FN)) return;
    if (!thread) {
        dispatch_semaphore_t up = dispatch_semaphore_create(0);
        thread = [[NSThread alloc] initWithBlock:^{
            loop = CFRunLoopGetCurrent();
            dispatch_semaphore_signal(up);
            fn_thread_run();
        }];
        thread.qualityOfService = NSQualityOfServiceUserInteractive;
        [thread start];
        dispatch_semaphore_wait(up, DISPATCH_TIME_FOREVER);
    }
    fn_tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, CGEventMaskBit(kCGEventFlagsChanged), on_fn, NULL);
    if (!fn_tap) { note(@"macOS refused to watch fn"); return; }
    CFRunLoopSourceRef s = CFMachPortCreateRunLoopSource(NULL, fn_tap, 0);
    CFRunLoopAddSource(loop, s, kCFRunLoopCommonModes);
    CFRelease(s);
    CFRunLoopWakeUp(loop);
}

// A release carries how long the keys were down, timed by the keyboard and not by a busy main thread.
static void on_key(NSEvent *e) {
    if (e.type == NSEventTypeKeyDown) {
        if (e.keyCode == GLOBE) return;
        if (e.keyCode == kVK_Escape) post(EV_CANCEL, 0);
        else if (held && current.key < 0) { held = false; foreign = true; post(EV_CANCEL, 1); }
        return;
    }
    if (current.key >= 0) return;
    if (e.type != NSEventTypeFlagsChanged) { // ⌘-click or ⌃-click, when that key alone is the shortcut. A later click only moves the cursor while speaking.
        if (held && current.side && current.side != kVK_Function && e.timestamp - held_since < 1) { held = false; foreign = true; post(EV_CANCEL, 1); }
        return;
    }
    // The arrow keys raise the fn flag too, so it only counts when it is the shortcut.
    NSEventModifierFlags f = e.modifierFlags & (FOUR | current.mods);
    if (f == 0) foreign = false;
    if (f & ~current.mods) foreign = true;
    if (f == current.mods && !held && current.side && e.keyCode != current.side) foreign = true;
    uint64_t ms = (uint64_t)((e.timestamp - held_since) * 1000);
    if (f == current.mods && !held && !foreign) { held = true; held_since = e.timestamp; post(EV_PRESS, 0); }
    else if (f != current.mods && held) { held = false; foreign && ms < 300 ? post(EV_CANCEL, 1) : post(EV_RELEASE, ms); } // 300 is TAP_MS in press.blood
}

// ---- choosing another one ----
static void (^on_shown)(NSArray<NSString *> *);
static void (^on_done)(void);
static void (^on_refused)(NSString *);
static NSEventModifierFlags peak;
static int peak_code;
// Modifiers still down from before: nothing counts until they are all up.
static bool stale;

static NSString *key_name(NSEvent *e) {
    static const struct { int code; const char *name; } known[] = {{kVK_Space, "Espace"}, {kVK_Return, "↩"}, {kVK_Tab, "⇥"}, {kVK_Delete, "⌫"}, {kVK_ForwardDelete, "⌦"},
        {kVK_LeftArrow, "←"}, {kVK_RightArrow, "→"}, {kVK_UpArrow, "↑"}, {kVK_DownArrow, "↓"}, {kVK_ANSI_KeypadEnter, "⌤"}, {kVK_Home, "↖"}, {kVK_End, "↘"}, {kVK_PageUp, "⇞"}, {kVK_PageDown, "⇟"}};
    for (size_t i = 0; i < sizeof known / sizeof *known; i++) if (known[i].code == e.keyCode) return @(known[i].name);
    NSString *c = e.charactersIgnoringModifiers;
    unichar u = c.length ? [c characterAtIndex:0] : 0;
    if (u >= NSF1FunctionKey && u <= NSF35FunctionKey) return [NSString stringWithFormat:@"F%d", u - NSF1FunctionKey + 1];
    c = [e charactersByApplyingModifiers:0]; // without shift
    u = c.length ? [c characterAtIndex:0] : 0;
    return u > ' ' && (u < 0xF700 || u > 0xF8FF) ? c.uppercaseString : [NSString stringWithFormat:@"Touche %d", e.keyCode];
}
static NSString *problem(Shortcut s, NSString *key) {
    if (s.key < 0) return s.mods == NSEventModifierFlagShift ? @"⇧ seule sert à écrire" : nil;
    bool function = [key hasPrefix:@"F"] && key.length > 1;
    if (!function && !(s.mods & (NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand))) return @"Ajoute ⌃, ⌥ ou ⌘";
    if (!function && s.mods == NSEventModifierFlagCommand) return @"⌘ et une touche sert déjà aux apps";
    return nil;
}
static void choose(Shortcut s, NSString *key) {
    NSString *why = problem(s, key);
    peak = 0;
    if (!why && !reserve(s)) why = @"Le système refuse ce raccourci";
    if (why) { stale = s.key >= 0 && s.mods; on_refused(why); return; }
    current = s;
    name = key;
    [prefs() setObject:@{@"mods" : @(s.mods), @"touche" : @(s.key), @"cote" : @(s.side), @"nom" : key ?: @""} forKey:SHORTCUT];
    recording = false;
    foreign = false;
    take_fn();
    on_done();
}
static void record(NSEvent *e) {
    NSEventModifierFlags f = e.modifierFlags & FOUR;
    if (e.type == NSEventTypeKeyDown) {
        if (e.isARepeat || e.keyCode == GLOBE) return;
        if (e.keyCode == kVK_Escape) { void (^done)(void) = on_done; shortcut_record_stop(); done(); return; }
        choose((Shortcut){f, e.keyCode, 0}, key_name(e));
        return;
    }
    if (stale) { stale = f != 0; return; }
    if (f == 0 && e.keyCode == kVK_Function && e.modifierFlags & FN) f = FN;
    if (f & ~peak) {
        peak = (peak | f) & (f & FOUR ? FOUR : FN);
        peak_code = e.keyCode;
        on_shown(caps((Shortcut){peak, -1, 0}, nil));
    } else if (f == 0 && peak) {
        bool alone = (peak & (peak - 1)) == 0;
        choose((Shortcut){peak, -1, alone ? peak_code : 0}, nil);
    }
}
void shortcut_record(void (^shown)(NSArray<NSString *> *), void (^done)(void), void (^refused)(NSString *)) {
    load();
    if (held) post(EV_CANCEL, 0); // its release will not be seen
    release();
    stale = NSEvent.modifierFlags & FOUR;
    on_shown = shown;
    on_done = done;
    on_refused = refused;
    peak = 0;
    recording = true;
    take_fn();
}
void shortcut_record_stop(void) {
    if (!recording) return;
    recording = false;
    foreign = false;
    take_fn();
    reserve(current);
}

void shortcut_try(void) {
    static bool started;
    const NSEventMask m = NSEventMaskFlagsChanged | NSEventMaskKeyDown;
    if (!started) {
        started = true;
        load();
        if (!reserve(current)) note(@"the system refused the shortcut");
        // Keys pressed in Aius's own window.
        [NSEvent addLocalMonitorForEventsMatchingMask:m handler:^NSEvent *(NSEvent *e) {
            if (recording) { record(e); return nil; }
            on_key(e);
            return e;
        }];
    }
    // The system delivers other apps' keys only once Accessibility is granted, so this is retried until it is.
    if (ready || !AXIsProcessTrusted()) return;
    ready = true;
    take_fn();
    // An app that starts later, or comes back after sleep, may have put itself in front.
    for (NSNotificationName n in @[ NSWorkspaceDidLaunchApplicationNotification, NSWorkspaceDidWakeNotification ])
        [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:n object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *x) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (fn_tap && !held) take_fn(); });
        }];
    [NSEvent addGlobalMonitorForEventsMatchingMask:m | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown handler:^(NSEvent *e) { if (!recording) on_key(e); }];
    note(@"hotkey ready");
}
