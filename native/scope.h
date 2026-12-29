#pragma once
#include <stdbool.h>

enum { SCOPE_COLS = 43, SCOPE_ROWS = 9, SCOPE_SAMPLES = (SCOPE_COLS - 1) * 3 + 1 };
/// Points between two dots.
#define SCOPE_PITCH 2.6f

typedef enum { SCOPE_VOICE, SCOPE_WORK, SCOPE_DONE } ScopeStage;

/// What to draw: two braided traces, as curves and as a field of dots.
typedef struct {
    /// Pill width in points, springing between listening and working.
    float width;
    /// 0 while listening, 1 while working.
    float cool;
    float live, grid, clock;
    /// Height of each trace in rows from the middle, up is positive, and its light from 0 to 1.
    float y[2][SCOPE_SAMPLES], light[2][SCOPE_SAMPLES];
    /// Light of each dot, and how much of it is the beam rather than its afterglow.
    float power[SCOPE_ROWS * SCOPE_COLS], fresh[SCOPE_ROWS * SCOPE_COLS];
} ScopeView;

void scope_restart(void);
/// Advances by `dt` seconds at `loudness` dBFS. `dots` also computes the dot field.
const ScopeView *scope_advance(float dt, ScopeStage stage, float loudness, bool dots, bool still);
