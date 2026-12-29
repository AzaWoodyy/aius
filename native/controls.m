// The settings window's look, taken from the icon: satin graphite, raised keys, and chrome for what is active.
#import <QuartzCore/QuartzCore.h>
#include "controls.h"

NSColor *rgb(uint32_t hex) { return [NSColor colorWithSRGBRed:(hex >> 16) / 255.0 green:(hex >> 8 & 255) / 255.0 blue:(hex & 255) / 255.0 alpha:1]; }
static NSColor *white(CGFloat alpha) { return [NSColor colorWithWhite:1 alpha:alpha]; }
static NSColor *black(CGFloat alpha) { return [NSColor colorWithWhite:0 alpha:alpha]; }
static int contrast_override = -1;
void controls_set_contrast_override(int mode) { contrast_override = mode; }
bool high_contrast(void) {
    if (contrast_override >= 0) return contrast_override != 0;
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;
}

NSColor *ink(void) { return high_contrast() ? rgb(0xf4f6f9) : rgb(0xe9ebef); }
NSColor *soft(void) { return high_contrast() ? rgb(0xc2cbd6) : rgb(0x9fa8b5); }
NSGradient *chrome(void) {
    static NSGradient *g;
    if (!g) g = [[NSGradient alloc] initWithColorsAndLocations:rgb(0xf3f0f7), 0.0, rgb(0xb4b1c6), 0.16, rgb(0xcdb9e2), 0.32, rgb(0x8b9fc0), 0.5, rgb(0xe3e9f0), 0.63, rgb(0xa5c8d6), 0.78, rgb(0xc9a9cc), 0.92, rgb(0xeeeaf3), 1.0, nil];
    return g;
}
NSTextField *text(NSString *s, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *f = [NSTextField labelWithString:s];
    f.font = [NSFont systemFontOfSize:size weight:weight];
    f.textColor = color;
    f.lineBreakMode = NSLineBreakByTruncatingTail;
    return f;
}
static NSBezierPath *round_rect(NSRect r, CGFloat radius) { return [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius]; }
static void fill(NSRect r, CGFloat radius, NSColor *c) { [c set]; [round_rect(r, radius) fill]; }
static void stroke(NSRect r, CGFloat radius, NSColor *c) { [c set]; [round_rect(NSInsetRect(r, 0.5, 0.5), radius - 0.5) stroke]; }
static void shine(NSRect r, CGFloat radius) { [chrome() drawInBezierPath:round_rect(r, radius) angle:22]; }
/// Dark and pressed into the plate.
static void sunken(NSRect r, CGFloat radius) {
    fill(NSOffsetRect(r, 0, 1), radius, white(high_contrast() ? 0.14 : 0.09));
    fill(r, radius, rgb(0x0c0f13));
    stroke(r, radius, high_contrast() ? white(0.32) : black(0.6));
}
static void raised(NSRect r, CGFloat radius, bool down) {
    fill(NSOffsetRect(r, 0, 1), radius, black(0.45));
    [[[NSGradient alloc] initWithStartingColor:rgb(down ? 0x252b33 : 0x3d464f) endingColor:rgb(down ? 0x2b323a : 0x282e36)] drawInBezierPath:round_rect(r, radius) angle:90];
    if (high_contrast()) stroke(r, radius, white(down ? 0.28 : 0.38));
    if (down) return;
    [NSGraphicsContext saveGraphicsState];
    [round_rect(r, radius) addClip];
    [white(0.2) set];
    NSRectFillUsingOperation(NSMakeRect(r.origin.x + radius / 2, r.origin.y, r.size.width - radius, 1), NSCompositingOperationSourceOver);
    [NSGraphicsContext restoreGraphicsState];
}
static void print(NSString *s, NSRect r, CGFloat size, NSFontWeight weight, NSColor *c) {
    NSDictionary *a = @{NSFontAttributeName : [NSFont systemFontOfSize:size weight:weight], NSForegroundColorAttributeName : c};
    NSSize n = [s sizeWithAttributes:a];
    if (n.width > r.size.width) {
        NSMutableParagraphStyle *cut = [NSMutableParagraphStyle new];
        cut.lineBreakMode = NSLineBreakByTruncatingTail;
        NSMutableDictionary *b = [a mutableCopy];
        b[NSParagraphStyleAttributeName] = cut;
        [s drawInRect:NSMakeRect(r.origin.x, round(NSMidY(r) - n.height / 2), r.size.width, n.height) withAttributes:b];
    } else [s drawAtPoint:NSMakePoint(round(NSMidX(r) - n.width / 2), round(NSMidY(r) - n.height / 2)) withAttributes:a];
}

@implementation Pane
- (BOOL)isFlipped { return YES; }
@end

@implementation Backdrop
- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    [[[NSGradient alloc] initWithColorsAndLocations:rgb(0x2a3139), 0.0, rgb(0x1a1e25), 0.45, rgb(0x14171d), 1.0, nil] drawInRect:b angle:80];
    if (self.flat) return;
    [[[NSGradient alloc] initWithStartingColor:[rgb(0x3a444f) colorWithAlphaComponent:0.6] endingColor:[rgb(0x2a3139) colorWithAlphaComponent:0]] drawInRect:NSMakeRect(0, 0, b.size.width, 92) angle:90];
    [black(0.55) set];
    NSRectFillUsingOperation(NSMakeRect(0, 91, b.size.width, 1), NSCompositingOperationSourceOver);
    [white(high_contrast() ? 0.22 : 0.07) set];
    NSRectFillUsingOperation(NSMakeRect(0, 92, b.size.width, 1), NSCompositingOperationSourceOver);
}
// A click beside a field ends typing.
- (void)mouseDown:(NSEvent *)e { [self.window makeFirstResponder:nil]; [super mouseDown:e]; }
@end

@implementation Card
- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    bool hc = high_contrast();
    fill(b, 12, white(hc ? 0.06 : 0.045));
    stroke(b, 12, white(hc ? 0.32 : 0.07));
    [white(hc ? 0.22 : 0.07) set];
    for (NSNumber *y in self.cuts) NSRectFillUsingOperation(NSMakeRect(16, y.doubleValue, b.size.width - 32, 1), NSCompositingOperationSourceOver);
}
@end

@implementation Caps
- (void)setKeys:(NSArray<NSString *> *)k { _keys = [k copy]; self.needsDisplay = YES; }
- (void)setRecording:(BOOL)r { _recording = r; self.needsDisplay = YES; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityStaticTextRole; }
- (id)accessibilityValue { return self.recording && !self.keys.count ? @"Appuie sur tes touches" : [self.keys componentsJoinedByString:@" "]; }
- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    CGFloat x = NSMaxX(b);
    if (self.recording) {
        shine(b, 9);
        fill(NSInsetRect(b, 1.5, 1.5), 7.5, rgb(0x0c0f13));
        print(self.keys.count ? [self.keys componentsJoinedByString:@"  "] : @"Appuie sur tes touches…", b, 13, NSFontWeightRegular, ink());
        return;
    }
    for (NSString *k in self.keys.reverseObjectEnumerator) {
        CGFloat w = fmax(28, ceil([k sizeWithAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:13]}].width) + 16);
        x -= w;
        NSRect r = NSMakeRect(x, NSMidY(b) - 14, w, 28);
        raised(r, 7, false);
        print(k, r, 13, NSFontWeightRegular, ink());
        x -= 5;
    }
}
@end

@implementation Knob
+ (Knob *)knob:(NSString *)title look:(Look)look target:(id)target action:(SEL)action {
    Knob *k = [Knob new];
    k.title = title;
    k.look = look;
    k.target = target;
    k.action = action;
    k.bordered = NO;
    [k setButtonType:look == LOOK_SWITCH ? NSButtonTypeSwitch : look >= LOOK_SEGMENT ? NSButtonTypeRadio : NSButtonTypeMomentaryPushIn];
    return k;
}
+ (id)defaultAnimationForKey:(NSAnimatablePropertyKey)key { return [key isEqual:@"slide"] ? [CABasicAnimation animation] : [super defaultAnimationForKey:key]; }
- (void)setSlide:(CGFloat)s { _slide = s; self.needsDisplay = YES; }
- (void)setState:(NSControlStateValue)s {
    [super setState:s];
    if (self.look == LOOK_SWITCH) self.slide = s;
    self.needsDisplay = YES;
}
// A click on the switch moves it. State set by code is there at once.
- (BOOL)sendAction:(SEL)a to:(id)t {
    CGFloat from = !self.state;
    BOOL sent = [super sendAction:a to:t]; // which may put the switch back
    if (self.look != LOOK_SWITCH) return sent;
    CGFloat to = self.state;
    bool move = to != from && self.window.visible && !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    self.slide = move ? from : to;
    if (move) [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = 0.14; self.animator.slide = to; }];
    return sent;
}
- (NSSize)intrinsicContentSize {
    CGFloat w = [self.title sizeWithAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold]}].width;
    if (self.look == LOOK_SWITCH) return NSMakeSize(38, 22);
    if (self.look == LOOK_SITE) return NSMakeSize(ceil([self.title sizeWithAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:12]}].width) + 24, 20);
    return NSMakeSize(ceil(w) + (self.look == LOOK_LINK ? 8 : 24), self.look == LOOK_SEGMENT ? 28 : self.look == LOOK_CHROME ? 34 : 28);
}
- (CGFloat)corner { return self.look == LOOK_SWITCH ? 11 : self.look == LOOK_WAVE ? 12 : self.look == LOOK_TAB ? 10 : 7; }
- (void)drawFocusRingMask { [round_rect(self.focusRingMaskBounds, self.corner) fill]; }
- (NSRect)focusRingMaskBounds { return self.look == LOOK_TAB ? NSMakeRect(0, 0, self.bounds.size.width, 64) : self.bounds; }
- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    bool on = self.state == NSControlStateValueOn, down = self.highlighted;
    if (!self.enabled) CGContextSetAlpha(NSGraphicsContext.currentContext.CGContext, 0.45);
    switch (self.look) {
    case LOOK_PUSH:
        raised(NSMakeRect(0, 0, b.size.width, b.size.height - 1), 7, down);
        print(self.title, b, 13, NSFontWeightMedium, ink());
        break;
    case LOOK_CHROME:
        shine(b, 8);
        if (down) fill(b, 8, black(0.2));
        print(self.title, b, 13, NSFontWeightSemibold, rgb(0x15181d));
        break;
    case LOOK_LINK:
        if (self.image) {
            NSImage *i = [self.image imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:down ? ink() : soft()]];
            [i drawInRect:NSMakeRect(round(NSMidX(b) - i.size.width / 2), round(NSMidY(b) - i.size.height / 2), i.size.width, i.size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        } else print(self.title, b, 13, NSFontWeightMedium, down ? soft() : ink());
        break;
    case LOOK_SITE: {
        NSColor *c = down ? ink() : rgb(0xb9c6dd);
        print(self.title, NSMakeRect(4, 0, b.size.width - 24, b.size.height), 12, NSFontWeightRegular, c);
        NSImage *i = [[NSImage imageWithSystemSymbolName:@"arrow.up.forward.square" accessibilityDescription:nil]
            imageWithSymbolConfiguration:[[NSImageSymbolConfiguration configurationWithPointSize:11 weight:NSFontWeightRegular] configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:c]]];
        [i drawInRect:NSMakeRect(NSMaxX(b) - 4 - i.size.width, round(NSMidY(b) - i.size.height / 2), i.size.width, i.size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        break;
    }
    case LOOK_SWITCH: {
        sunken(b, 11);
        CGContextRef c = NSGraphicsContext.currentContext.CGContext;
        CGContextSaveGState(c);
        CGContextSetAlpha(c, self.slide);
        shine(b, 11);
        CGContextRestoreGState(c);
        fill(NSMakeRect(2 + 16 * self.slide, 2, 18, 18), 9, [rgb(0x8c95a1) blendedColorWithFraction:self.slide ofColor:rgb(0x1a1e25)]);
        break;
    }
    case LOOK_SEGMENT:
        if (on) shine(b, 7);
        else if (down) fill(b, 7, white(0.06));
        print(self.title, b, 13, on ? NSFontWeightSemibold : NSFontWeightRegular, on ? rgb(0x15181d) : soft());
        break;
    case LOOK_TAB: {
        NSRect top = NSMakeRect(0, 0, b.size.width, 64);
        if (on) sunken(top, 10);
        else if (down) fill(top, 10, white(0.05));
        NSImage *i = [self.image imageWithSymbolConfiguration:[[NSImageSymbolConfiguration configurationWithPointSize:18 weight:NSFontWeightRegular] configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:soft()]]];
        NSRect at = NSMakeRect(round(NSMidX(b) - i.size.width / 2), round(24 - i.size.height / 2), i.size.width, i.size.height);
        CGContextRef c = NSGraphicsContext.currentContext.CGContext;
        CGContextBeginTransparencyLayer(c, NULL);
        [i drawInRect:at fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        if (on) {
            CGContextSetBlendMode(c, kCGBlendModeSourceAtop);
            [chrome() drawInRect:at angle:22];
        }
        CGContextEndTransparencyLayer(c);
        print(self.title, NSMakeRect(0, 40, b.size.width, 16), 12, on ? NSFontWeightSemibold : NSFontWeightRegular, on ? NSColor.whiteColor : soft());
        if (on) shine(NSMakeRect(NSMidX(b) - 19, b.size.height - 3, 38, 3), 1.5);
        break;
    }
    case LOOK_WAVE: {
        if (on) shine(b, 12);
        else stroke(b, 12, white(high_contrast() ? 0.32 : 0.08));
        fill(NSInsetRect(b, 1.5, 1.5), 10.5, rgb(down ? 0x14181e : 0x0f1217));
        NSSize s = self.image.size;
        [self.image drawInRect:NSMakeRect(NSMidX(b) - s.width / 2, 12, s.width, s.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:on ? 1 : 0.75 respectFlipped:YES hints:nil];
        print(self.title, NSMakeRect(0, b.size.height - 26, b.size.width, 18), 13, NSFontWeightRegular, on ? ink() : soft());
        break;
    }
    }
}
@end

// The field's border lights up while typing, in place of the system ring that would sit inside it.
@interface PlainField : NSTextField
@end
@implementation PlainField
- (BOOL)becomeFirstResponder { self.superview.needsDisplay = YES; return [super becomeFirstResponder]; }
- (void)textDidEndEditing:(NSNotification *)n { [super textDidEndEditing:n]; self.superview.needsDisplay = YES; }
@end
@interface SecretField : NSSecureTextField
@end
@implementation SecretField
- (BOOL)becomeFirstResponder { self.superview.needsDisplay = YES; return [super becomeFirstResponder]; }
- (void)textDidEndEditing:(NSNotification *)n { [super textDidEndEditing:n]; self.superview.needsDisplay = YES; }
@end

@implementation Well
+ (Well *)well:(NSRect)frame hint:(NSString *)hint secret:(BOOL)secret target:(id)target action:(SEL)action {
    Well *w = [[Well alloc] initWithFrame:frame];
    NSTextField *f = secret ? [SecretField new] : [PlainField new];
    f.bordered = NO;
    f.drawsBackground = NO;
    f.focusRingType = NSFocusRingTypeNone;
    f.font = [NSFont systemFontOfSize:13];
    f.textColor = ink();
    f.placeholderAttributedString = [[NSAttributedString alloc] initWithString:hint attributes:@{NSForegroundColorAttributeName : soft(), NSFontAttributeName : f.font}];
    f.accessibilityLabel = hint;
    f.cell.scrollable = YES;
    f.cell.usesSingleLineMode = YES;
    f.cell.sendsActionOnEndEditing = NO;
    f.target = target;
    f.action = action;
    f.frame = NSMakeRect(10, round((frame.size.height - 17) / 2), frame.size.width - 20, 17);
    [w addSubview:f];
    w->_field = f;
    return w;
}
- (void)drawRect:(NSRect)dirty {
    if (self.field.currentEditor) {
        shine(self.bounds, 8);
        fill(NSInsetRect(self.bounds, 1.5, 1.5), 6.5, rgb(0x0c0f13));
    } else sunken(NSMakeRect(0, 0, self.bounds.size.width, self.bounds.size.height - 1), 8);
}
- (void)mouseDown:(NSEvent *)e { [self.window makeFirstResponder:self.field]; }
@end
