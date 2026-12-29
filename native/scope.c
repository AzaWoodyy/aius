// The motion of the voice wave, ported from Hex's "Dot scope" with its "Flow" look.
// Hex: https://github.com/anomalyco/hex, MIT License, Copyright (c) 2026 Christopher Langton (vendor/LICENSE-hex).
#include "scope.h"
#include <math.h>
#include <string.h>

#define TAU 6.2831853f
static const float STEP = 1.0f / 240;
enum { HISTORY = 512, PER_COL = 3 };
static const float LISTEN_WIDTH = 112, WORK_WIDTH = 76;
static const float PERIOD = 1.1f, SPACING = 0.7f * 76; // seconds and points between two bands of light
static const float WIPE = 0.3f, WIPE_SPEED = 1.5f * (76 / 2.0f + 12) / (1.4f * 1.1f);
static const float SPATIAL[4] = {1.4f, 2.4f, 3.8f, 5.6f}, SPEEDS[4] = {0.8f, 1.25f, 1.85f, 2.6f}, BASE[4] = {0.55f, 0.42f, 0.3f, 0.2f};

typedef struct {
    float level, reservoir, energy, band;
    float envelope, amplitude, velocity;
    float phase[4];
    float past[HISTORY][5];
    int head;
} Trace;

static struct {
    ScopeStage stage;
    float elapsed, pending, carrier, turn, flow, width_v, cool_v;
    unsigned steps;
    Trace trace[2];
    float head[2][SCOPE_ROWS * SCOPE_COLS], tail[2][SCOPE_ROWS * SCOPE_COLS];
} s;
static ScopeView view;
// The speaker's recent peak and the room, dBFS. They outlive a dictation.
static float peak = -30, room = -55;

static float smooth(float a, float b, float x) {
    float t = fminf(1, fmaxf(0, (x - a) / (b - a)));
    return t * t * (3 - 2 * t);
}
static float bump(float d, float w) { return expf(-(d / w) * (d / w)); }
static void follow(float *v, float target, float time) { *v += (target - *v) * (1 - expf(-STEP / time)); }
static void spring(float *x, float *v, float target, float bounce) {
    float w = TAU / 0.3f;
    *v += (-w * w * (*x - target) - 2 * (1 - bounce) * w * *v) * STEP;
    *x += *v * STEP;
}

void scope_restart(void) {
    memset(&s, 0, sizeof s);
    memset(&view, 0, sizeof view);
    static const float phases[2][4] = {{0.1f, 1.7f, 3.3f, 4.6f}, {2.4f, 0.6f, 5.1f, 1.9f}};
    for (int k = 0; k < 2; k++) memcpy(s.trace[k].phase, phases[k], sizeof phases[k]);
    view.width = LISTEN_WIDTH;
}

// 0 to 1 between the room and the speaker's peak, so a quiet voice fills the pill too.
static float level_of(float db) {
    follow(&room, db, db < room ? 0.3f : 6);
    float floor = fmaxf(room, -60);
    follow(&peak, db > peak ? db : floor + 16, db > peak ? 0.04f : 3);
    peak = fmaxf(peak, floor + 16);
    float low = fmaxf(floor + 5, peak - 24);
    return fminf(1, fmaxf(0, (db - low) / fmaxf(1, peak - low)));
}

static void trace_step(Trace *t, float level, bool still) {
    follow(&t->level, level, level > t->level ? 0.035f : 0.095f);
    t->reservoir += (1.75f * t->level * t->level - t->reservoir / 1.8f) * STEP;
    t->energy = 1 - expf(-t->reservoir * 1.45f);
    follow(&t->band, level, level > t->band ? 0.025f : 0.14f);
    follow(&t->envelope, t->level, t->level > t->envelope ? 0.022f : 0.15f);
    float w = TAU * 6.5f;
    t->velocity += (-w * w * (t->amplitude - t->envelope) - 2 * 0.52f * w * t->velocity) * STEP;
    t->amplitude += t->velocity * STEP;
    float pace = still ? 0 : 0.6f + 1.1f * fminf(1, t->envelope * 1.6f);
    float emphasis = 0.35f + 0.65f * t->band / (t->band + 0.06f), a = fmaxf(0, t->amplitude) * view.live;
    t->past[t->head][0] = a;
    for (int c = 0; c < 4; c++) {
        t->phase[c] = fmodf(t->phase[c] + STEP * TAU * SPEEDS[c] * pace, TAU);
        t->past[t->head][1 + c] = a * BASE[c] * emphasis;
    }
    t->head = (t->head + 1) % HISTORY;
}
static float past(const Trace *t, float delay, int channel) {
    float d = fminf(delay / STEP, HISTORY - 2);
    int i = (int)d, a = (t->head + 2 * HISTORY - 1 - i) % HISTORY, b = (a + HISTORY - 1) % HISTORY;
    return t->past[a][channel] + (t->past[b][channel] - t->past[a][channel]) * (d - i);
}

// Both traces as they are now: the voice leaves the middle and travels to the ends.
static void curves(bool still) {
    float w = view.width, half_w = w / 2, e = s.elapsed, half = (SCOPE_ROWS - 1) / 2.0f - 0.55f;
    float helix = s.stage == SCOPE_VOICE || still ? 1 : s.stage == SCOPE_WORK ? 1 + 1.6f * smooth(0, 0.35f, e) : 2.6f;
    float breath = still ? 0.5f : 0.5f + 0.5f * sinf(view.clock * TAU / 5.5f), rest = (0.55f + 0.35f * breath) * (0.4f + 0.6f * view.live) * helix;
    float p = fminf(1, e / WIPE), front = (p * p * p - 2 * p * p + p) * WIPE * WIPE_SPEED + (3 * p * p - 2 * p * p * p) * (half_w + 8);
    float reach = (half_w + 12) * (0.5f - 0.5f * cosf(TAU / 2 * fminf(1, e / 0.42f))), opening = 1 - smooth(0.08f, 0.42f, e), unfold = smooth(0, 0.1f, e);
    for (int k = 0; k < 2; k++) {
        const Trace *t = &s.trace[k];
        for (int i = 0; i < SCOPE_SAMPLES; i++) {
            float x = ((float)i / PER_COL - (SCOPE_COLS - 1) / 2.0f) * SCOPE_PITCH, d = fabsf(x), amp = 1, light = 1, swell = 0;
            view.y[k][i] = view.light[k][i] = 0;
            if (d > half_w) continue;
            if (!still && s.stage == SCOPE_VOICE && e < 0.6f) {
                amp = unfold * (1 - smooth(fmaxf(reach - 14, 0), fmaxf(reach, 0.001f), d)) * (1 - smooth(fmaxf(reach - 22, 0), fmaxf(reach - 3, 0.001f), d));
                light = amp + 2.8f * opening * bump(d - reach, 6);
                swell = 1.8f * unfold * opening * bump(d - fmaxf(reach - 14, 0), 14);
            } else if (!still && s.stage != SCOPE_VOICE) {
                float at = fmodf(x - s.flow + 100.5f * SPACING, SPACING) - SPACING / 2, band = bump(at, 7);
                if (s.stage == SCOPE_WORK) {
                    light = 1 + 2.5f * smooth(0.05f, 0.3f, e) * band;
                    swell = 0.9f * smooth(0, 0.35f, e) * band;
                } else {
                    amp = smooth(front - 12, front - 2, d);
                    light = amp * (1 + 2.5f * (1 - smooth(0, 0.18f, e)) * band) + 2.8f * smooth(0, 0.04f, e) * (1 - smooth(0.22f, 0.32f, e)) * bump(d - front, 6);
                    swell = amp * 0.9f * band;
                }
            }
            float along = (x + half_w) / w, ends = smooth(3, 17, half_w - d), near = 1 - 0.8f * smooth(14, half_w, d), delay = d / 150;
            float a = past(t, delay, 0), spread = 0;
            for (int c = 0; c < 4; c++) spread += past(t, delay, 1 + c) * sinf(TAU * SPATIAL[c] * along - t->phase[c]);
            float braid = (rest + swell + half * 0.55f * a * near) * sinf(TAU * 1.6f * along - s.carrier);
            view.y[k][i] = (k ? -1 : 1) * half * tanhf((braid + half * 0.7f * spread * near) / half) * ends * amp;
            view.light[k][i] = (0.3f + 0.7f * fminf(1, a * 1.8f)) * (0.45f + 0.55f * ends) * amp + 0.36f * fmaxf(0, light - amp);
        }
    }
}

// Lights the dots each trace passes over, with an afterglow.
static void field(void) {
    bool done = s.stage == SCOPE_DONE;
    float decay = done ? 1 - 0.6f * smooth(0, 0.12f, s.elapsed) : 1, tail = done ? 1 - smooth(0, 0.15f, s.elapsed) : 1;
    float head_keep = expf(-2 * STEP / (0.15f * decay)), tail_keep = expf(-2 * STEP / (0.6f * decay)), dx = 1.0f / PER_COL, mid = (SCOPE_ROWS - 1) / 2.0f;
    for (int n = 0; n < SCOPE_ROWS * SCOPE_COLS; n++) {
        int col = n % SCOPE_COLS, from = (col > 3 ? col - 3 : 0) * PER_COL, to = (col + 3) * PER_COL;
        if (to > SCOPE_SAMPLES - 1) to = SCOPE_SAMPLES - 1;
        float row = mid - n / SCOPE_COLS, now = 0, total = 0, dark = 1;
        for (int k = 0; k < 2; k++) {
            const float *y = view.y[k];
            float best = 1e9f;
            int nearest = from;
            for (int i = from; i < to; i++) {
                float dy = y[i + 1] - y[i], px = col - i * dx, py = row - y[i], t = fminf(1, fmaxf(0, (px * dx + py * dy) / (dx * dx + dy * dy)));
                float ex = px - t * dx, ey = py - t * dy, d2 = ex * ex + ey * ey;
                if (d2 < best) { best = d2; nearest = i; }
            }
            float slope = (y[nearest + 1] - y[nearest ? nearest - 1 : 0]) * PER_COL / 2.0f;
            float light = view.light[k][nearest] * (0.45f + 0.55f / sqrtf(1 + 0.22f * slope * slope)), beam = expf(-best / 0.25f);
            float instant = fminf(1.2f, beam + 0.5f * expf(-sqrtf(best) / 0.8f)) * light;
            s.head[k][n] = fmaxf(s.head[k][n] * head_keep, beam * light);
            s.tail[k][n] = fmaxf(s.tail[k][n] * tail_keep, beam * light);
            float lit = fmaxf(instant, fmaxf(s.head[k][n], 0.55f * tail * s.tail[k][n]));
            now += instant;
            total += lit;
            dark *= 1 - fminf(1, lit);
        }
        view.power[n] = 1 - dark;
        view.fresh[n] = fminf(1, now / fmaxf(total, 1e-4f));
    }
}

const ScopeView *scope_advance(float dt, ScopeStage stage, float loudness, bool dots, bool still) {
    if (stage != s.stage) {
        if (stage == SCOPE_WORK) s.flow = -view.width / 2 - 4;
        s.stage = stage;
        s.elapsed = 0;
    }
    bool working = stage != SCOPE_VOICE;
    s.pending += fminf(0.25f, fmaxf(0, dt));
    for (; s.pending >= STEP; s.pending -= STEP) {
        float level = working ? 0 : level_of(loudness);
        follow(&view.live, !working, 0.55f);
        trace_step(&s.trace[0], level, still);
        trace_step(&s.trace[1], level * 0.85f, still);
        // While working the braid turns at the speed of the light running through it.
        follow(&s.turn, working, 0.25f);
        if (working) s.flow = fmodf(s.flow + SPACING / PERIOD * STEP, SPACING);
        float idle = 0.14f + 0.22f * s.trace[0].energy, turning = SPACING / PERIOD * 1.6f / view.width;
        if (!still) s.carrier = fmodf(s.carrier + STEP * TAU * (idle + (turning - idle) * s.turn), TAU);
        if (still) view.width = working ? WORK_WIDTH : LISTEN_WIDTH;
        else spring(&view.width, &s.width_v, working ? WORK_WIDTH : LISTEN_WIDTH, 0.15f);
        spring(&view.cool, &s.cool_v, working, 0);
        s.elapsed += STEP;
        view.clock += STEP;
        view.grid = stage == SCOPE_DONE ? 1 - smooth(0.2f, 0.4f, s.elapsed) : 1;
        if (dots && ++s.steps % 2 == 0) {
            curves(still);
            field();
        }
    }
    if (!dots) curves(still);
    return &view;
}
