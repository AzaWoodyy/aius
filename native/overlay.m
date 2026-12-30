// The pill at the bottom of the screen: a wave that follows the voice, then takes colour while the text is cleaned.
#import <ApplicationServices/ApplicationServices.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <simd/simd.h>
#include "native.h"
#include "scope.h"

enum { HIDDEN, LISTENING, CLEANING, BLOCKED, PASTED, MODEL_MISSING, LOADING };
static const CGFloat WIDTH = 152, HEIGHT = 36;
/// The wave is drawn larger than its model.
static const float ZOOM = 1.35f;

static NSPanel *pill;
static NSTextField *label;
static CALayer *plate, *canvas;
static CADisplayLink *display;
static uint32_t state;
static double last;

static float glow_lut[4097];
static bool glow_lut_ready;
static simd_float4 *px_buf;
static int surf_cols, surf_rows, surf_idx;
static IOSurfaceRef surfs[2];
static CGFloat cached_scale, cached_plate_w = -1;

static void init_glow_lut(void) {
    if (glow_lut_ready) return;
    glow_lut_ready = true;
    for (int i = 0; i <= 4096; i++) {
        float d = (float)i * (11.0f / 4096.0f);
        glow_lut[i] = 0.26f * expf(-d * d / 7.0f) + 0.12f * expf(-d * d / 34.0f);
    }
}
static inline float lut_glow(float d) {
    float idx = d * (4096.0f / 11.0f);
    int i = (int)idx;
    if (i >= 4096) return glow_lut[4096];
    float f = idx - i;
    return glow_lut[i] + (glow_lut[i + 1] - glow_lut[i]) * f;
}

static IOSurfaceRef make_surface(int cols, int rows) {
    NSDictionary *props = @{
        (id)kIOSurfaceWidth : @(cols),
        (id)kIOSurfaceHeight : @(rows),
        (id)kIOSurfaceBytesPerElement : @4,
        (id)kIOSurfacePixelFormat : @((uint32_t)'BGRA'),
    };
    IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (s) {
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CFPropertyListRef name = CGColorSpaceCopyName(cs);
        if (name) { IOSurfaceSetValue(s, kIOSurfaceColorSpace, name); CFRelease(name); }
        CGColorSpaceRelease(cs);
    }
    return s;
}

static void release_surfaces(void) {
    for (int i = 0; i < 2; i++) {
        if (surfs[i]) { CFRelease(surfs[i]); surfs[i] = NULL; }
    }
    free(px_buf);
    px_buf = NULL;
    surf_cols = surf_rows = surf_idx = 0;
}

static bool ensure_surfaces(int cols, int rows) {
    if (surf_cols == cols && surf_rows == rows && surfs[0] && surfs[1] && px_buf) return true;
    release_surfaces();
    px_buf = calloc((size_t)(cols * rows), sizeof *px_buf);
    surfs[0] = make_surface(cols, rows);
    surfs[1] = make_surface(cols, rows);
    if (!px_buf || !surfs[0] || !surfs[1]) { release_surfaces(); return false; }
    surf_cols = cols;
    surf_rows = rows;
    return true;
}

static NSString *const STYLE = @"vague";
bool overlay_dots(void) { return [[NSUserDefaults.standardUserDefaults stringForKey:STYLE] isEqual:@"points"]; }
void overlay_set_dots(bool dots) { [NSUserDefaults.standardUserDefaults setObject:dots ? @"points" : @"soie" forKey:STYLE]; }

static void overlay_frame(double t);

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
    init_glow_lut();
    NSDictionary *no_anim = @{@"contents" : NSNull.null, @"bounds" : NSNull.null, @"position" : NSNull.null, @"hidden" : NSNull.null};
    plate = [CALayer layer];
    plate.backgroundColor = [NSColor colorWithWhite:0.06 alpha:0.95].CGColor;
    plate.cornerRadius = HEIGHT / 2;
    plate.borderWidth = 1;
    plate.borderColor = [NSColor colorWithWhite:1 alpha:0.14].CGColor;
    plate.frame = v.bounds;
    plate.actions = no_anim;
    canvas = [CALayer layer];
    canvas.frame = v.bounds;
    canvas.actions = no_anim;
    [v.layer addSublayer:plate];
    [v.layer addSublayer:canvas];
    label = [NSTextField labelWithString:@"Micro bloqué"];
    label.alignment = NSTextAlignmentCenter;
    label.frame = NSMakeRect(0, 9, WIDTH, 18);
    label.textColor = NSColor.whiteColor;
    label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    [v addSubview:label];
    ticker = [Ticker new];
    display = [v displayLinkWithTarget:ticker selector:@selector(tick:)];
    display.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
    display.paused = YES;
    [display addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    for (int d = 0; d < 2; d++) overlay_preview(d);
}

// ---- drawing, straight into pixels: a curve is a height per column, so a glow is only a distance ----
static float ramp(float a, float b, float x) {
    float t = simd_clamp((x - a) / (b - a), 0.0f, 1.0f);
    return t * t * (3 - 2 * t);
}
static simd_float4 over(simd_float4 below, simd_float3 color, float alpha) { return simd_make_float4(color * alpha, alpha) + below * (1 - alpha); }
/// Pearl while listening, then blue to pink, drifting along the wave.
static simd_float3 tint(const ScopeView *w, float x, float light, bool still) {
    float k = 0.5f + 0.5f * sinf((still ? 0 : w->clock * 4) - x * 0.055f);
    simd_float3 pearl = {0.98f, 0.96f, 0.91f}, colour = {0.36f + 0.60f * k, 0.62f - 0.17f * k, 1.0f - 0.18f * k};
    colour += (1 - colour) * (0.25f + 0.35f * light);
    return pearl + (colour - pearl) * simd_clamp(w->cool, 0.0f, 1.0f);
}

static void draw_silk(const ScopeView *w, simd_float4 *px, int cols, int rows, float scale, bool still) {
    init_glow_lut();
    float inv_scale = 1.0f / scale, half_r = rows * 0.5f;
    for (int k = 1; k >= 0; k--) {
        float y[SCOPE_SAMPLES], thick = k ? 0.75f : 1, strength = k ? 0.5f : 1;
        // A short average removes corners that the dots never show.
        for (int i = 0; i < SCOPE_SAMPLES; i++) {
            float sum = 0, n = 0;
            for (int d = -3; d <= 3; d++) {
                if (i + d < 0 || i + d >= SCOPE_SAMPLES) continue;
                sum += (4 - abs(d)) * w->y[k][i + d];
                n += 4 - abs(d);
            }
            y[i] = sum / n * SCOPE_PITCH * ZOOM;
        }
        for (int c = 0; c < cols; c++) {
            float x = ((c + 0.5f) - cols * 0.5f) * inv_scale / ZOOM, at = (x / SCOPE_PITCH + (SCOPE_COLS - 1) * 0.5f) * 3;
            if (at < 0 || at >= SCOPE_SAMPLES - 1) continue;
            int i = (int)at;
            float light = simd_min(1.0f, simd_mix(w->light[k][i], w->light[k][i + 1], at - i));
            float alpha = strength * ramp(4, 30, w->width * 0.5f - fabsf(x)) * simd_min(1.0f, 0.45f + 0.75f * light) * (state == PASTED ? ramp(0, 0.05f, light) : 1);
            if (alpha < 0.004f) continue;
            float middle = simd_mix(y[i], y[i + 1], at - i), slope = (y[i + 1] - y[i]) * 3 / (SCOPE_PITCH * ZOOM), lean = 1 / sqrtf(1 + slope * slope);
            simd_float3 color = tint(w, x, light, still);
            float r_center = half_r - middle * scale - 0.5f;
            float r_span = (11.0f / lean) * scale + 1.0f;
            int r0 = (int)floorf(r_center - r_span);
            int r1 = (int)ceilf(r_center + r_span);
            if (r0 < 0) r0 = 0;
            if (r1 >= rows) r1 = rows - 1;
            for (int r = r0; r <= r1; r++) {
                float d = fabsf((half_r - (r + 0.5f)) * inv_scale - middle) * lean;
                if (d > 11) continue;
                float line = simd_clamp((thick - d) * scale + 0.5f, 0.0f, 1.0f), glow = lut_glow(d);
                px[r * cols + c] = over(px[r * cols + c], color, alpha * simd_max(line, glow));
            }
        }
    }
}

static void draw_dots(const ScopeView *w, simd_float4 *px, int cols, int rows, float scale, bool still) {
    float pitch = SCOPE_PITCH * ZOOM * scale, half_w = w->width / 2;
    for (int n = 0; n < SCOPE_ROWS * SCOPE_COLS; n++) {
        float x = (n % SCOPE_COLS - (SCOPE_COLS - 1) / 2.0f) * SCOPE_PITCH, y = (n / SCOPE_COLS - (SCOPE_ROWS - 1) / 2.0f) * SCOPE_PITCH;
        // Dots near the pill's edge fade, so its round ends stay clean.
        float ex = simd_max(0.0f, fabsf(x) - (half_w - 13));
        float inside = fabsf(x) > half_w ? 0 : ramp(1.4f, 4.6f, 13 - sqrtf(ex * ex + y * y));
        if (inside <= 0) continue;
        float power = simd_max(1e-5f, w->power[n]), fresh = w->fresh[n];
        float unlit = 0.07f * (1 - 0.7f * ramp(0.35f, 0.95f, fabsf(y) / 13)) * (0.5f + 0.5f * simd_max(w->live, w->cool)) * w->grid;
        float alpha = (unlit + (0.96f - unlit) * powf(power, 0.9f * (1.4f - 0.4f * fresh))) * inside, halo = power > 0.05f ? 0.132f * power * power * inside : 0;
        float radius = (0.25f + 0.17f * powf(power, 0.6f)) * (1 - 0.18f * (1 - fresh) * ramp(0.03f, 0.2f, power)) * pitch;
        simd_float3 color = tint(w, x, power * power, still);
        float cx = cols / 2.0f + x * ZOOM * scale, cy = rows / 2.0f + y * ZOOM * scale, reach = 2 * radius + 1;
        int r0 = (int)simd_max(0.0f, cy - reach), r1 = (int)simd_min((float)rows, cy + reach);
        int c0 = (int)simd_max(0.0f, cx - reach), c1 = (int)simd_min((float)cols, cx + reach);
        for (int r = r0; r < r1; r++) {
            float dy = r + 0.5f - cy;
            for (int c = c0; c < c1; c++) {
                float dx = c + 0.5f - cx;
                float d = sqrtf(dx * dx + dy * dy);
                float a = simd_max(alpha * simd_clamp(radius - d + 0.5f, 0.0f, 1.0f), halo * simd_clamp(2 * radius - d + 0.5f, 0.0f, 1.0f));
                if (a > 0) px[r * cols + c] = over(px[r * cols + c], color, a);
            }
        }
    }
}

static CGImageRef draw(const ScopeView *w, float scale, bool dots, bool still) CF_RETURNS_RETAINED {
    int cols = (int)(WIDTH * scale), rows = (int)(HEIGHT * scale);
    size_t count = (size_t)(cols * rows);
    simd_float4 *px = calloc(count, sizeof *px);
    (dots ? draw_dots : draw_silk)(w, px, cols, rows, scale, still);
    NSMutableData *bytes = [NSMutableData dataWithLength:count * 4];
    simd_uchar4 *out = bytes.mutableBytes;
    for (size_t i = 0; i < count; i++) out[i] = simd_uchar(px[i] * 255 + 0.5f);
    free(px);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef data = CGDataProviderCreateWithCFData((__bridge CFDataRef)bytes);
    CGImageRef image = CGImageCreate((size_t)cols, (size_t)rows, 8, 32, (size_t)cols * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast, data, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(data);
    CGColorSpaceRelease(space);
    return image;
}

NSImage *overlay_preview(bool dots) {
    static NSImage *kept[2];
    if (!kept[dots] && state == HIDDEN) { // the wave has one state, which a dictation may be using
        const ScopeView *w = NULL;
        scope_restart();
        for (int i = 0; i < 96; i++) w = scope_advance(1 / 60.0f, SCOPE_VOICE, -26 + 8 * sinf(i * 0.35f), dots, false);
        CGImageRef image = draw(w, 2, dots, false);
        kept[dots] = [[NSImage alloc] initWithCGImage:image size:NSMakeSize(WIDTH, HEIGHT)];
        CGImageRelease(image);
    }
    return kept[dots];
}

static void overlay_frame(double t) {
    bool still = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion, dots = overlay_dots();
    ScopeStage stage = state == LISTENING ? SCOPE_VOICE : state == PASTED ? SCOPE_DONE : SCOPE_WORK;
    const ScopeView *w = scope_advance((float)(t - last), stage, state == LISTENING ? audio_loudness() : -120, dots, still);
    last = t;
    CGFloat scale = pill.backingScaleFactor > 0 ? pill.backingScaleFactor : 2.0;
    CGFloat width = fmin(WIDTH, w->width * ZOOM);
    if (fabs(width - cached_plate_w) > 0.05) {
        plate.frame = CGRectMake((WIDTH - width) / 2, 0, width, HEIGHT);
        cached_plate_w = width;
    }
    if (scale != cached_scale) {
        canvas.contentsScale = scale;
        cached_scale = scale;
    }
    int cols = (int)(WIDTH * scale), rows = (int)(HEIGHT * scale);
    if (ensure_surfaces(cols, rows)) {
        memset(px_buf, 0, (size_t)(cols * rows) * sizeof *px_buf);
        (dots ? draw_dots : draw_silk)(w, px_buf, cols, rows, (float)scale, still);
        IOSurfaceRef s = surfs[surf_idx];
        if (IOSurfaceIsInUse(s)) {
            surf_idx ^= 1;
            s = surfs[surf_idx];
            if (IOSurfaceIsInUse(s)) return;
        }
        surf_idx ^= 1;
        IOSurfaceLock(s, 0, NULL);
        uint8_t *base = (uint8_t *)IOSurfaceGetBaseAddress(s);
        size_t stride = IOSurfaceGetBytesPerRow(s);
        for (int r = 0; r < rows; r++) {
            uint8_t *dst = base + (size_t)r * stride;
            const simd_float4 *src = px_buf + r * cols;
            for (int c = 0; c < cols; c++) {
                simd_uchar4 u = simd_uchar(src[c] * 255.0f + 0.5f);
                dst[c * 4 + 0] = u.z;
                dst[c * 4 + 1] = u.y;
                dst[c * 4 + 2] = u.x;
                dst[c * 4 + 3] = u.w;
            }
        }
        IOSurfaceUnlock(s, 0, NULL);
        canvas.contents = (__bridge id)s;
    } else {
        CGImageRef image = draw(w, (float)scale, dots, still);
        canvas.contents = (__bridge id)image;
        CGImageRelease(image);
    }
}

static void leave(double seconds, double delay, uint64_t mine, const uint64_t *turn) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (mine != *turn) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = seconds; pill.animator.alphaValue = 0; }
                            completionHandler:^{
                                if (mine != *turn) return;
                                display.paused = YES;
                                canvas.contents = nil;
                                release_surfaces();
                                // Not ordered out: macOS would drop it from every full screen space when one closes, for good.
                            }];
    });
}

NSInteger overlay_pick_screen(const NSRect *frames, NSInteger count, bool has_ax, CGRect ax_win, NSPoint mouse) {
    if (count <= 0) return -1;
    if (has_ax && ax_win.size.width > 0 && ax_win.size.height > 0) {
        NSRect win = NSMakeRect(ax_win.origin.x, frames[0].size.height - ax_win.origin.y - ax_win.size.height, ax_win.size.width, ax_win.size.height);
        NSInteger best = -1;
        CGFloat best_area = 0;
        for (NSInteger i = 0; i < count; i++) {
            NSRect inter = NSIntersectionRect(win, frames[i]);
            CGFloat area = inter.size.width * inter.size.height;
            if (area > best_area) { best_area = area; best = i; }
        }
        if (best >= 0) return best;
    }
    for (NSInteger i = 0; i < count; i++) {
        if (NSMouseInRect(mouse, frames[i], NO)) return i;
    }
    return 0;
}

static bool front_window_rect(CGRect *out) {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!front) return false;
    pid_t pid = front.processIdentifier;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!list) return false;
    // CGWindowListCopyWindowInfo is ordered front-to-back; pick the frontmost non-chrome layer-0 window, falling back to largest.
    CGFloat best_area = 0;
    CGRect best = CGRectZero;
    bool picked = false;
    for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
        NSDictionary *w = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
        if ([w[(__bridge id)kCGWindowOwnerPID] intValue] != pid) continue;
        if ([w[(__bridge id)kCGWindowLayer] intValue] != 0) continue;
        CGRect b = CGRectZero;
        if (CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge id)kCGWindowBounds], &b)) {
            if (b.size.width >= 100 && b.size.height >= 80) {
                *out = b;
                picked = true;
                break;
            }
            CGFloat area = b.size.width * b.size.height;
            if (area > best_area) { best_area = area; best = b; }
        }
    }
    CFRelease(list);
    if (picked) return true;
    if (best_area <= 0) return false;
    *out = best;
    return true;
}

static NSScreen *active_screen(void) {
    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (!screens.count) return NSScreen.mainScreen;
    if (screens.count == 1) return screens[0];
    if (NSApp.keyWindow.screen) return NSApp.keyWindow.screen;
    NSInteger n = (NSInteger)screens.count;
    NSRect *frames = malloc((size_t)n * sizeof(NSRect));
    if (!frames) return NSScreen.mainScreen ?: screens[0];
    for (NSInteger i = 0; i < n; i++) frames[i] = screens[(NSUInteger)i].frame;
    CGRect ax_win = CGRectZero;
    bool has_ax = front_window_rect(&ax_win);
    NSInteger idx = overlay_pick_screen(frames, n, has_ax, ax_win, NSEvent.mouseLocation);
    free(frames);
    return idx >= 0 && idx < n ? screens[(NSUInteger)idx] : screens[0];
}

// 0 hidden, 1 listening, 2 cleaning, 3 microphone refused, 4 text pasted, 5 model missing, 6 loading.
void mac_overlay(uint32_t next) {
    static uint64_t turn;
    uint64_t mine = ++turn;
    status_set_overlay(next);
    if (next == HIDDEN) {
        // Appearing is instant, leaving is a short fade, which a new dictation interrupts.
        display.paused = YES;
        state = next;
        leave(0.12, 0, mine, &turn);
        return;
    }
    state = next;
    if (next == PASTED) {
        // The wave clears from the middle, then the pill goes.
        leave(0.12, 0.2, mine, &turn);
        return;
    }
    bool notice = next == BLOCKED || next == MODEL_MISSING || next == LOADING;
    display.paused = notice;
    label.hidden = !notice;
    if (notice) label.stringValue = next == MODEL_MISSING ? @"Modèle absent" : next == LOADING ? @"Chargement…" : @"Micro bloqué";
    if (notice) {
        plate.frame = pill.contentView.bounds;
        cached_plate_w = WIDTH;
    }
    canvas.hidden = notice;
    if (next == LISTENING) {
        scope_restart();
        last = CACurrentMediaTime();
    }
    if (next != CLEANING || pill.alphaValue == 0) {
        NSRect s = active_screen().visibleFrame;
        [pill setFrameOrigin:NSMakePoint(NSMidX(s) - WIDTH / 2, NSMinY(s) + 24)];
    }
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = 0; pill.animator.alphaValue = 1; }];
    if (!notice) overlay_frame(CACurrentMediaTime());
    [pill orderFrontRegardless];
    if (notice) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (mine == turn) mac_overlay(HIDDEN); });
}
