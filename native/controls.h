#pragma once
#import <AppKit/AppKit.h>

NSColor *rgb(uint32_t hex);
/// The icon's chrome. Only what is active or chosen wears it.
NSGradient *chrome(void);
NSColor *ink(void);
NSColor *soft(void);
bool high_contrast(void);
/// Test hook: -1 follows macOS Increase Contrast, 0 forces off, 1 forces on.
void controls_set_contrast_override(int mode);
NSTextField *text(NSString *s, CGFloat size, NSFontWeight weight, NSColor *color);

/// A view measured from its top left corner.
@interface Pane : NSView
@end

/// The window's satin graphite, with the darker line under the menu (omitted when `flat` is YES).
@interface Backdrop : Pane
@property(nonatomic) BOOL flat;
@end

/// A raised plate. Lines separate rows at the heights in `cuts`.
@interface Card : Pane
@property(copy) NSArray<NSNumber *> *cuts;
@end

/// Key caps, or while recording the prompt in a chrome ring.
@interface Caps : Pane
@property(nonatomic, copy) NSArray<NSString *> *keys;
@property(nonatomic) BOOL recording;
@end

/// `LOOK_SITE` is a small link that leaves for the browser.
typedef enum { LOOK_PUSH, LOOK_CHROME, LOOK_LINK, LOOK_SITE, LOOK_SWITCH, LOOK_SEGMENT, LOOK_TAB, LOOK_WAVE } Look;
/// Every button of the window. It stays a real NSButton, for the keyboard and VoiceOver.
@interface Knob : NSButton
@property(nonatomic) Look look;
@property(nonatomic) CGFloat slide;
+ (Knob *)knob:(NSString *)title look:(Look)look target:(id)target action:(SEL)action;
@end

/// A sunken text field.
@interface Well : Pane
@property(readonly) NSTextField *field;
+ (Well *)well:(NSRect)frame hint:(NSString *)hint secret:(BOOL)secret target:(id)target action:(SEL)action;
@end
