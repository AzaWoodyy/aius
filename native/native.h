#pragma once
#import <AppKit/AppKit.h>

enum { BANDS = 11 };
/// Loudness of the last 20 ms in each voice band, 0 to 1, low to high.
void audio_bands(float out[BANDS]);

void overlay_make(void);
NSView *overlay_view(void);
/// Draws one frame at `t` seconds. The display calls it; the preview tool drives it by hand.
void overlay_frame(double t);

NSString *words_path(void);
void dictionary_open(void);
