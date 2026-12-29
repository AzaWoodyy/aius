// The pill at the bottom of the screen: bars that follow the voice, then a coloured wave while the text is cleaned.
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include "native.h"

enum { HIDDEN, LISTENING, CLEANING, BLOCKED };
enum { BARS = BANDS * 2 - 1 };
static const CGFloat WIDTH = 152, HEIGHT = 36, BAR = 3, GAP = 3, REST = 3, TALL = 24;

static NSPanel *pill;
static NSTextField *label;
static CALayer *bars[BARS];
static CGFloat heights[BARS];
static CADisplayLink *display;
static uint32_t state;
static double since;

NSView *overlay_view(void) { return pill.contentView; }

@interface Ticker : NSObject
@end
@implementation Ticker
- (void)tick:(CADisplayLink *)l { overlay_frame(l.targetTimestamp); }
@end
static Ticker *ticker;

void overlay_make(void) {
    pill = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, WIDTH, HEIGHT) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                        backing:NSBackingStoreBuffered defer:NO];
    pill.level = NSStatusWindowLevel;
    pill.opaque = NO;
    pill.backgroundColor = NSColor.clearColor;
    pill.ignoresMouseEvents = YES;
    pill.hidesOnDeactivate = NO;
    pill.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    NSView *v = pill.contentView;
    v.wantsLayer = YES;
    v.layer.backgroundColor = [NSColor colorWithWhite:0.06 alpha:0.94].CGColor;
    v.layer.cornerRadius = HEIGHT / 2;
    v.layer.borderWidth = 1;
    v.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.12].CGColor;
    CGFloat left = (WIDTH - (BARS * BAR + (BARS - 1) * GAP)) / 2;
    for (int i = 0; i < BARS; i++) {
        bars[i] = [CALayer layer];
        bars[i].cornerRadius = BAR / 2;
        bars[i].position = CGPointMake(left + i * (BAR + GAP) + BAR / 2, HEIGHT / 2);
        [v.layer addSublayer:bars[i]];
    }
    label = [NSTextField labelWithString:@"Micro bloqué"];
    label.alignment = NSTextAlignmentCenter;
    label.frame = NSMakeRect(0, 9, WIDTH, 18);
    label.textColor = NSColor.whiteColor;
    label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    [v addSubview:label];
    ticker = [Ticker new];
    display = [v displayLinkWithTarget:ticker selector:@selector(tick:)];
    display.paused = YES;
    [display addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

void overlay_frame(double t) {
    static double last;
    // Speeds are per 60 Hz frame, so a 120 Hz screen moves the same.
    double frames = fmin(4, fmax(0.25, (t - last) * 60));
    last = t;
    bool still = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    float bands[BANDS] = {0};
    float loud = 0;
    if (state == LISTENING) {
        audio_bands(bands);
        for (int i = 0; i < BANDS; i++) loud += bands[i] / BANDS;
    }
    [CATransaction begin];
    CATransaction.disableActions = YES;
    for (int i = 0; i < BARS; i++) {
        int from_centre = abs(i - BARS / 2);
        CGFloat goal, r = 1, g = 1, b = 1, alpha = 1;
        if (state == LISTENING) {
            // A voice has gaps between its harmonics. Neighbours and overall loudness fill them, so the bars read as one wave.
            float near = bands[from_centre] * 0.5f + bands[abs(from_centre - 1)] * 0.25f + bands[from_centre + 1 < BANDS ? from_centre + 1 : from_centre] * 0.25f;
            double bell = exp(-pow(from_centre / 6.5, 2));
            goal = REST + (TALL - REST) * fmin(1, (0.65 * near + 0.9 * loud) * (0.25 + 0.95 * bell));
            alpha = 0.55 + 0.45 * (heights[i] - REST) / (TALL - REST);
        } else {
            double phase = (t - since) * 9 - i * 0.5, wave = 0.5 + 0.5 * sin(phase);
            goal = still ? 8 : REST + 13 * wave * wave;
            // Blue to pink along the pill, drifting with the wave.
            double k = 0.5 + 0.5 * sin(still ? i * 0.3 : (t - since) * 4 - i * 0.3);
            r = 0.36 + 0.60 * k; g = 0.62 - 0.17 * k; b = 1.0 - 0.18 * k;
            alpha = still ? 0.6 + 0.4 * sin((t - since) * 5) : 0.65 + 0.35 * wave;
        }
        // Fast up, slow down: a syllable is seen at once and does not flicker away.
        double speed = goal > heights[i] ? 0.55 : 0.2;
        heights[i] += (goal - heights[i]) * (1 - pow(1 - speed, frames));
        bars[i].bounds = CGRectMake(0, 0, BAR, heights[i]);
        bars[i].backgroundColor = [NSColor colorWithSRGBRed:r green:g blue:b alpha:alpha].CGColor;
    }
    [CATransaction commit];
}

// 0 hidden, 1 listening, 2 cleaning, 3 microphone refused.
void mac_overlay(uint32_t next) {
    static uint64_t turn;
    uint64_t mine = ++turn;
    state = next;
    since = CACurrentMediaTime();
    display.paused = next == HIDDEN || next == BLOCKED;
    if (next == HIDDEN) {
        // Appearing is instant, leaving is a short fade, which a new dictation interrupts.
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = 0.12; pill.animator.alphaValue = 0; }
                            completionHandler:^{ if (mine == turn) [pill orderOut:nil]; }];
        return;
    }
    label.hidden = next != BLOCKED;
    for (int i = 0; i < BARS; i++) {
        bars[i].hidden = next == BLOCKED;
        if (next == LISTENING) heights[i] = REST;
    }
    NSRect s = NSScreen.mainScreen.visibleFrame;
    [pill setFrameOrigin:NSMakePoint(NSMidX(s) - WIDTH / 2, NSMinY(s) + 24)];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = 0; pill.animator.alphaValue = 1; }];
    if (next != BLOCKED) overlay_frame(since);
    [pill orderFrontRegardless];
    if (next == BLOCKED) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (mine == turn) mac_overlay(HIDDEN); });
}
