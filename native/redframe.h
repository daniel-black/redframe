// Shared declarations for Redframe's native layer (capture, rendering, events).
// Blood calls the `redframe_*` functions through `extern service redframe.native.Native`
// (src/native.blood). Slices arrive as (pointer, length) pairs.
#pragma once
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stddef.h>

// Queues one event line for Blood and wakes its event fd. Thread safe.
void redframe_post(NSString *line);

// Builds an NSString from a Blood byte slice.
NSString *redframe_str(const uint8_t *p, size_t n);

// Copies `s` (UTF-8) into `buf`. Returns the full length, which can exceed `cap`.
uint64_t redframe_copy_out(NSString *s, uint8_t *buf, size_t cap);
// Adds "Check for Updates…" to the menus, sent to `target` (Sparkle's updater controller).
void redframe_menubar_updates(id target);

// Field indexes of one frame spec (must match src/plan.blood).
enum {
    SPEC_LEN = 32,
    F_SRC_T = 0,
    F_ZOOM = 1,
    F_CAM_X = 2,
    F_CAM_Y = 3,
    F_CUR_X = 4,
    F_CUR_Y = 5,
    F_CUR_SCALE = 6,
    F_CUR_ALPHA = 7,
    F_CUR_SHAPE = 8,
    F_CUR_VX = 9,
    F_CUR_VY = 10,
    F_RIPPLES = 11,
    MAX_RIPPLES = 4,
    // The facecam: how shown it is (0 hidden .. 1 shown), how far it has grown to fill the
    // canvas (0 bubble .. 1 full canvas), and the bubble's center in canvas fractions from the
    // top left.
    F_FACE_SHOW = 23,
    F_FACE_FULL = 24,
    F_FACE_X = 25,
    F_FACE_Y = 26,
    // Captions: the cue shown (an index into the style's "captions.cues", -1 for none), how
    // shown it is (0..1, for the fade), and the word being spoken in it (-1 for none).
    F_CAP_CUE = 27,
    F_CAP_SHOW = 28,
    F_CAP_WORD = 29,
    // Keyboard shortcuts: the shortcut shown (an index into the style's "keys.cues", -1 for
    // none) and how shown it is (0..1, for the fade).
    F_KEY_CUE = 30,
    F_KEY_SHOW = 31,
};

// The frontmost window of another app under `p` (global top-left points), to name an area
// capture after: "App — Title" (or the app's name) and the app's bundle id (still.m). NO when
// there is none, such as over the desktop.
BOOL redframe_window_at(CGPoint p, NSString **name, NSString **bundle);

// The capture filter for a display (or an area of it), shared by recordings and screenshots
// (capture.m). It always leaves out Redframe's own windows. `hideDesktop` leaves out Finder's
// desktop icons; `hideNotifications` leaves out notification banners (desktop widgets stay).
@class SCShareableContent, SCDisplay, SCContentFilter;
SCContentFilter *redframe_display_filter(SCShareableContent *content, SCDisplay *disp, BOOL hideDesktop, BOOL hideNotifications);

// Drops the still shown in the preview (render.m). Opening a movie calls it.
void redframe_still_close(void);

// Drops cached library thumbnails for a file or folder that left the library (render.m).
void redframe_thumbs_forget_prefix(NSString *prefix);

// Feeds one microphone sample buffer (PCM) to the level meter (audio.m). Thread safe.
#import <CoreMedia/CoreMedia.h>
void redframe_meter_feed_sample(CMSampleBufferRef sb);
