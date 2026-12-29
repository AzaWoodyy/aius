#pragma once
#import <AppKit/AppKit.h>

/// Loudness of the last 30 ms, dBFS.
float audio_loudness(void);

void overlay_make(void);
/// The wave's style: dots, or else silk. Kept in the user's preferences.
bool overlay_dots(void);
void overlay_set_dots(bool dots);

NSString *words_path(void);
void dictionary_open(void);
