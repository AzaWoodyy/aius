#pragma once
#import <AppKit/AppKit.h>

/// Events for the Blood code. These values are in main.blood too.
enum { EV_NONE, EV_PRESS, EV_RELEASE, EV_CANCEL, EV_QUIT, EV_STT, EV_HTTP, EV_READY, EV_FINISH };
static const int64_t PASTE_EVENT_TAG = 0x61697573;
void post(uint32_t kind, uint64_t ident);
void note(NSString *line);

/// Loudness of the last 30 ms, dBFS.
float audio_loudness(void);

void overlay_make(void);
/// The wave's style: dots, or else silk. Kept in the user's preferences.
bool overlay_dots(void);
void overlay_set_dots(bool dots);
/// A still of each style.
NSImage *overlay_preview(bool dots);
/// Picks the screen index for the pill from the focused AX window rect (top-left origin) or mouse point (bottom-left origin).
NSInteger overlay_pick_screen(const NSRect *frames, NSInteger count, bool has_ax, CGRect ax_win, NSPoint mouse);

/// Starts watching the shortcut. Called again until Accessibility is granted.
void shortcut_try(void);
/// Clears held/foreign modifier latches after sleep, wake, or Secure Input transitions.
void shortcut_reset(void);
/// What to print on the key caps, for example ⌃ and ⌥.
NSArray<NSString *> *shortcut_caps(void);
/// Human-readable French trigger hint matching the active shortcut, hold, and tap settings.
NSString *shortcut_hint(void);
/// Reads the next keys pressed in the app's window. `shown` gets them as they go down. `done` gets nil once they are the shortcut or Escape was pressed.
void shortcut_record(void (^shown)(NSArray<NSString *> *caps), void (^done)(void), void (^refused)(NSString *why));
void shortcut_record_stop(void);
bool shortcut_hold(void);
/// Taps that start a hands-free dictation: 1, 2, or 0 for never.
NSInteger shortcut_taps(void);
/// One of the two ways must stay, so turning the last one off turns the other one on.
void shortcut_set_hold(bool on);
void shortcut_set_taps(NSInteger taps);

NSString *data_path(NSString *name);
bool cleanup_on(void);
void cleanup_set(bool on);
bool key_known(NSString *service);
/// Checks the key with its service, then keeps it in the Keychain. `done` gets nil, or what went wrong.
void key_save(NSString *service, NSString *key, void (^done)(NSString *why));

enum { PAGE_GENERAL, PAGE_DICTIONARY, PAGE_HISTORY, PAGE_CLEANUP };
void settings_open(NSInteger page);
void settings_refresh(void);
void welcome_open(void);
void welcome_open_if_needed(void);

/// Live status and hardware hooks between mac.m, overlay.m, and settings.m.
void status_refresh(void);
void status_set_overlay(uint32_t state);
bool model_is_ready(void);
bool model_is_loading(void);
void model_retry_load(void);
/// File size of model.gguf in bytes, or 0 if absent.
uint64_t model_file_bytes(void);
/// Downloads model.gguf, checks it, puts it in place and loads it. Main thread only, like the next three.
enum { MODEL_MB = 527 };
void model_download_start(void);
void model_download_cancel(void);
bool model_downloading(void);
/// How far the download is, or why the last one failed, or nil.
NSString *model_download_status(void);
/// Last cleanup provider result (`ok`, `status`, `ms`, `seen`), or nil if never called.
NSDictionary<NSString *, NSNumber *> *provider_health(NSString *service);
/// Available CoreAudio input devices (`uid`, `name`, `bt`).
NSArray<NSDictionary<NSString *, NSString *> *> *audio_inputs(void);
NSString *audio_preferred_uid(void);
void audio_set_preferred_uid(NSString *uid);

/// App kinds shared with `fit.blood`.
enum { CARET_PROSE = 0, CARET_SEARCH = 1, CARET_TERMINAL = 2, CARET_CODE = 3 };
uint32_t caret_classify_app(NSString *bundle_id, NSString *subrole);
void caret_split_window(NSString *chunk, NSUInteger before_units, NSString **out_before, NSString **out_after);
bool caret_last_secure(void);
