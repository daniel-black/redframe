// Shared declarations for Redframe's native layer (capture, rendering, events).
// Blood calls the `redframe_*` functions through `extern service redframe.native.Native`
// (src/native.blood). Slices arrive as (pointer, length) pairs.
#pragma once
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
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
// `exclude`: bundle ids of apps to leave out (the apps agents must never capture), or nil.
SCContentFilter *redframe_display_filter(SCShareableContent *content, SCDisplay *disp, BOOL hideDesktop, BOOL hideNotifications, NSSet<NSString *> *exclude);
// The bundle ids in a config's "exclude_bundles" array (empty set when there is none).
NSSet<NSString *> *redframe_exclude_set(NSDictionary *cfg);
// True when `exclude` (from redframe_exclude_set) covers `bundle`: the same id or a sub-ID.
BOOL redframe_bundle_excluded(NSString *bundle, NSSet<NSString *> *exclude);

// Drops the still shown in the preview (render.m). Opening a movie calls it.
void redframe_still_close(void);

// Drops cached library thumbnails for a file or folder that left the library (render.m).
void redframe_thumbs_forget_prefix(NSString *prefix);

// Feeds one microphone sample buffer (PCM) to the level meter (audio.m). Thread safe.
void redframe_meter_feed_sample(CMSampleBufferRef sb);

// ---------------------------------------------------------------------------------------------
// The camera session shared by the live bubble and the recorder (facecam.m). The names have no
// `redframe_` prefix, so they are clearly not for Blood.
// ---------------------------------------------------------------------------------------------

// Receives each camera frame on the camera's output queue, with its presentation time
// converted to the host clock (the clock of ScreenCaptureKit's timestamps).
typedef void (^RedframeCameraSink)(CMSampleBufferRef sb, CMTime hostPTS);
// Main thread. Returns a token, or 0 with `*err` when the camera cannot be used.
uint64_t facecam_attach(NSString *uid, RedframeCameraSink sink, NSString **name, NSString **err);
// Returns when no frame is in the sink of `token`.
void facecam_detach(uint64_t token);

// ---------------------------------------------------------------------------------------------
// Internal helpers (common.m). Main thread unless noted.
// ---------------------------------------------------------------------------------------------

@class NSScreen, NSWindow, AVAsset, AVAssetTrack;

// The display id of a screen.
CGDirectDisplayID redframe_screen_id(NSScreen *s);

// The height of the main screen in points (0 without screens). AppKit's origin is its bottom
// left; Redframe's global coordinates start at its top left.
double redframe_primary_height(void);

// The mouse pointer in global top-left points.
CGPoint redframe_mouse_top_left(void);

// The window of this app titled `title` (the last one if there are more), or nil.
NSWindow *redframe_window_titled(NSString *title);

// Calls `visit` for each on-screen normal window (layer 0) of another app, front to back, with
// its window-server info and bounds (global top-left points). `visit` returns YES to stop.
// Any thread.
void redframe_each_other_window(BOOL (^visit)(NSDictionary *info, CGRect bounds));

// Microphone or camera permission for `mediaType` (an AVMediaType): 0 not asked yet, 1 denied,
// 2 allowed. With `request` and not asked yet, shows the prompt and posts `EVENT 0|1` when the
// user answers.
uint64_t redframe_av_access(NSString *mediaType, uint64_t request, NSString *event);

// Attributes for BGRA pixel buffers in IOSurfaces that Metal (and so Core Image and the UI) can
// read as textures without a copy: for buffers drawn into or shown every frame. Any thread.
NSDictionary *redframe_metal_bgra_attrs(void);

// Reader output settings for interleaved mono 32-bit float PCM at `rate`. Any thread.
NSDictionary *redframe_pcm_mono_float(double rate);

// The first mono audio track of `asset` (the recorder writes the microphone that way), or nil.
// Loads the track list synchronously: call it off the main thread.
AVAssetTrack *redframe_mono_audio_track(AVAsset *asset);

// A growable float buffer. Start it zeroed; free `s` when done.
typedef struct {
    float *s;
    int64_t n, cap;
} RedframeFloatBuf;

// Appends `n` samples from `src` (silence when `src` is NULL). NO when memory runs out.
BOOL redframe_float_buf_push(RedframeFloatBuf *b, const float *src, int64_t n);
