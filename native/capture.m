// Screen recording: permissions, the list of displays and windows, ScreenCaptureKit capture
// into a HEVC movie with optional system audio and microphone tracks, the input sampler that
// logs pointer moves, clicks, key presses and cursor shapes, the area picker and the global
// stop shortcut.
//
// The video is captured without the cursor. Redframe draws the cursor itself from `events.tsv`,
// so it can smooth it, enlarge it and add click effects.
#if !__has_feature(objc_arc)
#error "Redframe's native code requires ARC"
#endif
#import "redframe.h"
#import <AVFoundation/AVFoundation.h>
#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <stdlib.h>

// ---------------------------------------------------------------------------------------------
// Permissions
// ---------------------------------------------------------------------------------------------

// 1 when Redframe may record the screen. With `request`, asks macOS (once) and returns the result.
uint64_t redframe_screen_access(uint64_t request) {
    if (CGPreflightScreenCaptureAccess()) return 1;
    if (request) return CGRequestScreenCaptureAccess() ? 1 : 0;
    return 0;
}

// Microphone permission: 0 not asked yet, 1 denied, 2 allowed. With `request` and not asked
// yet, shows the prompt and posts `mic-access 0|1` when the user answers.
uint64_t redframe_mic_access(uint64_t request) {
    AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (st == AVAuthorizationStatusAuthorized) return 2;
    if (st == AVAuthorizationStatusDenied || st == AVAuthorizationStatusRestricted) return 1;
    if (request) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            redframe_post([NSString stringWithFormat:@"mic-access %d", granted ? 1 : 0]);
        }];
    }
    return 0;
}

// Opens a Privacy & Security pane: 0 screen recording, 1 microphone, 2 camera.
void redframe_open_privacy(uint64_t which) {
    NSString *pane = which == 1 ? @"Privacy_Microphone" : which == 2 ? @"Privacy_Camera" : which == 3 ? @"Privacy_ListenEvent" : @"Privacy_ScreenCapture";
    NSString *s = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:pane];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:s]];
}

// ---------------------------------------------------------------------------------------------
// Sources
// ---------------------------------------------------------------------------------------------

static NSString *g_sources_json = @"{\"displays\":[],\"windows\":[]}";
static NSDictionary<NSNumber *, NSString *> *g_screen_names;

static double primary_height(void) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    return screens.count ? screens[0].frame.size.height : 0;
}

static CGDirectDisplayID screen_id(NSScreen *s) {
    return (CGDirectDisplayID)[s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

static double scale_for_display(CGDirectDisplayID did) {
    for (NSScreen *s in [NSScreen screens]) {
        if (screen_id(s) == did) return s.backingScaleFactor;
    }
    return 2.0;
}

static NSSet<NSString *> *ignored_apps(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[@"com.apple.dock", @"com.apple.WindowManager", @"com.apple.controlcenter",
            @"com.apple.notificationcenterui", @"com.apple.Spotlight", @"com.apple.systemuiserver",
            @"com.apple.wallpaper.agent", @"com.apple.screencaptureui", @"com.apple.TextInputMenuAgent"]];
    });
    return set;
}

// Notification banners: the Notification Center app's windows above the desktop. Its desktop
// widgets sit at desktop level and stay in the capture.
static NSString *const NOTIFICATION_APP = @"com.apple.notificationcenterui";

static BOOL is_desktop_icon_window(SCWindow *w);

SCContentFilter *redframe_display_filter(SCShareableContent *content, SCDisplay *disp, BOOL hideDesktop, BOOL hideNotifications) {
    pid_t me = getpid();
    // Whole apps are left out, so windows they open later stay out too (a banner that shows
    // up mid-recording). The windows of those apps that must show are listed as exceptions.
    NSMutableArray<SCRunningApplication *> *apps = [NSMutableArray array];
    for (SCRunningApplication *a in content.applications) {
        BOOL out = a.processID == me
            || (hideNotifications && [a.bundleIdentifier isEqualToString:NOTIFICATION_APP])
            || (hideDesktop && [a.bundleIdentifier isEqualToString:@"com.apple.finder"]);
        if (out) [apps addObject:a];
    }
    NSMutableArray<SCWindow *> *keep = [NSMutableArray array];
    for (SCWindow *w in content.windows) {
        NSString *bundle = w.owningApplication.bundleIdentifier;
        if (hideNotifications && [bundle isEqualToString:NOTIFICATION_APP] && w.windowLayer < kCGNormalWindowLevel) [keep addObject:w];
        if (hideDesktop && [bundle isEqualToString:@"com.apple.finder"] && !is_desktop_icon_window(w)) [keep addObject:w];
    }
    return [[SCContentFilter alloc] initWithDisplay:disp excludingApplications:apps exceptingWindows:keep];
}

// Finder's desktop icon windows sit below normal windows. The wallpaper window (desktop level)
// and normal Finder windows stay in the capture.
static BOOL is_desktop_icon_window(SCWindow *w) {
    SCRunningApplication *app = w.owningApplication;
    if (![app.bundleIdentifier isEqualToString:@"com.apple.finder"]) return NO;
    NSInteger layer = w.windowLayer;
    if (layer == kCGDesktopWindowLevel) return NO;
    return layer < kCGNormalWindowLevel || layer == kCGDesktopIconWindowLevel;
}

// Starts fetching displays and windows. Posts `sources` when `redframe_sources_json` is ready, or
// `sources-error MESSAGE`.
void redframe_sources_refresh(void) {
    @autoreleasepool {
    // Screen names come from AppKit on this (main) thread.
    NSMutableDictionary *names = [NSMutableDictionary dictionary];
    for (NSScreen *s in [NSScreen screens]) names[@(screen_id(s))] = s.localizedName ?: @"Display";
    g_screen_names = names;
    pid_t me = getpid();
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
        if (error || !content) {
            redframe_post([NSString stringWithFormat:@"sources-error %@", error.localizedDescription ?: @"unknown"]);
            return;
        }
        NSMutableArray *displays = [NSMutableArray array];
        for (SCDisplay *d in content.displays) {
            [displays addObject:@{
                @"id": @(d.displayID), @"name": g_screen_names[@(d.displayID)] ?: @"Display",
                @"x": @(d.frame.origin.x), @"y": @(d.frame.origin.y),
                @"w": @(d.frame.size.width), @"h": @(d.frame.size.height),
                @"scale": @(scale_for_display(d.displayID)),
            }];
        }
        NSMutableArray *windows = [NSMutableArray array];
        for (SCWindow *w in content.windows) {
            SCRunningApplication *app = w.owningApplication;
            if (!app || app.processID == me || w.windowLayer != 0 || !w.isOnScreen) continue;
            if ([ignored_apps() containsObject:app.bundleIdentifier ?: @""]) continue;
            if (w.frame.size.width < 120 || w.frame.size.height < 80) continue;
            NSString *title = w.title ?: @"";
            NSString *appName = app.applicationName ?: @"";
            if (title.length == 0 && appName.length == 0) continue;
            [windows addObject:@{
                @"id": @(w.windowID), @"app": appName, @"title": title, @"bundle": app.bundleIdentifier ?: @"",
                @"x": @(w.frame.origin.x), @"y": @(w.frame.origin.y),
                @"w": @(w.frame.size.width), @"h": @(w.frame.size.height),
            }];
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"displays": displays, @"windows": windows} options:0 error:nil];
        NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (json) g_sources_json = json;
            redframe_post(@"sources");
        });
    }];
    }
}

// The latest source list as JSON. Returns the full length (call again with a bigger buffer if
// it exceeds `cap`).
uint64_t redframe_sources_json(uint8_t *buf, size_t cap) { return redframe_copy_out(g_sources_json, buf, cap); }

// ---------------------------------------------------------------------------------------------
// Cursor shapes
// ---------------------------------------------------------------------------------------------

// Cursor images are saved this many times larger than their point size, so the enlarged cursor
// stays sharp.
static const double CURSOR_RES = 4.0;

typedef struct {
    double w, h, hx, hy;
} CursorInfo;

@interface RedframeCursorBook : NSObject
@property(nonatomic, copy) NSString *dir;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *ids;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *list;
@end

@implementation RedframeCursorBook
- (instancetype)initWithDir:(NSString *)dir {
    if ((self = [super init])) {
        _dir = [dir copy];
        _ids = [NSMutableDictionary dictionary];
        _list = [NSMutableArray array];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return self;
}

// A key that tells cursor shapes apart: size, hot spot and a small rendering of the image.
static NSString *cursor_key(NSCursor *c) {
    NSImage *img = c.image;
    NSSize sz = img.size;
    NSPoint hs = c.hotSpot;
    uint8_t px[16 * 16 * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, 16, 16, 8, 64, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    uint64_t h = 1469598103934665603ULL;
    if (ctx) {
        NSGraphicsContext *g = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = g;
        [img drawInRect:NSMakeRect(0, 0, 16, 16) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1.0];
        [NSGraphicsContext restoreGraphicsState];
        CGContextRelease(ctx);
        for (size_t i = 0; i < sizeof px; i++) { h ^= (uint64_t)(px[i] >> 4); h *= 1099511628211ULL; }
    }
    return [NSString stringWithFormat:@"%.1fx%.1f@%.1f,%.1f#%llx", sz.width, sz.height, hs.x, hs.y, h];
}

// The id of `c`, saving its image the first time it is seen. Main thread only.
- (uint32_t)idFor:(NSCursor *)c {
    if (!c || !c.image) return 0;
    NSString *key = cursor_key(c);
    NSNumber *known = self.ids[key];
    if (known) return known.unsignedIntValue;
    uint32_t cid = (uint32_t)self.list.count + 1;
    NSSize sz = c.image.size;
    NSInteger pw = (NSInteger)ceil(sz.width * CURSOR_RES), ph = (NSInteger)ceil(sz.height * CURSOR_RES);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:pw pixelsHigh:ph
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
        bytesPerRow:0 bitsPerPixel:0];
    NSString *file = [NSString stringWithFormat:@"%u.png", cid];
    if (rep) {
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        [[NSColor clearColor] set];
        NSRectFill(NSMakeRect(0, 0, pw, ph));
        [c.image drawInRect:NSMakeRect(0, 0, pw, ph) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        [NSGraphicsContext restoreGraphicsState];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        [png writeToFile:[self.dir stringByAppendingPathComponent:file] atomically:YES];
    }
    self.ids[key] = @(cid);
    [self.list addObject:@{@"id": @(cid), @"file": file, @"w": @(sz.width), @"h": @(sz.height),
        @"hot_x": @(c.hotSpot.x), @"hot_y": @(c.hotSpot.y)}];
    return cid;
}
@end

// ---------------------------------------------------------------------------------------------
// The recorder
// ---------------------------------------------------------------------------------------------

static double host_seconds(void) { return CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())); }

// ---------------------------------------------------------------------------------------------
// Keyboard shortcuts
// ---------------------------------------------------------------------------------------------
//
// While recording with `"keys": true`, a listen-only event tap logs keyboard shortcuts to
// events.tsv as `s TIME MODS KEY`: MODS is a bit set (1 command, 2 shift, 4 option, 8 control)
// and KEY a name without spaces ("A", "4", "Return", "Left", "F5", ...). Only shortcuts are
// kept: a key with command, control or option held, or Esc or an F-key. Plain typing is never
// written (it stays a bare `k TIME`), and macOS hides keys typed into password fields.

// Input Monitoring: 2 allowed, 0 not allowed. `request` 1 asks the system (it shows its prompt
// the first time; after that the user turns it on in System Settings).
uint64_t redframe_keys_access(uint64_t request) {
    if (CGPreflightListenEventAccess()) return 2;
    if (request) CGRequestListenEventAccess();
    return 0;
}

static NSString *special_key_name(CGKeyCode code) {
    switch (code) {
        case kVK_Return: return @"Return";
        case kVK_ANSI_KeypadEnter: return @"Enter";
        case kVK_Tab: return @"Tab";
        case kVK_Space: return @"Space";
        case kVK_Delete: return @"Delete";
        case kVK_ForwardDelete: return @"FwdDelete";
        case kVK_Escape: return @"Esc";
        case kVK_LeftArrow: return @"Left";
        case kVK_RightArrow: return @"Right";
        case kVK_UpArrow: return @"Up";
        case kVK_DownArrow: return @"Down";
        case kVK_Home: return @"Home";
        case kVK_End: return @"End";
        case kVK_PageUp: return @"PageUp";
        case kVK_PageDown: return @"PageDown";
        case kVK_F1: return @"F1";
        case kVK_F2: return @"F2";
        case kVK_F3: return @"F3";
        case kVK_F4: return @"F4";
        case kVK_F5: return @"F5";
        case kVK_F6: return @"F6";
        case kVK_F7: return @"F7";
        case kVK_F8: return @"F8";
        case kVK_F9: return @"F9";
        case kVK_F10: return @"F10";
        case kVK_F11: return @"F11";
        case kVK_F12: return @"F12";
        default: return nil;
    }
}

static BOOL is_fkey_or_esc(CGKeyCode code) {
    NSString *n = special_key_name(code);
    return n && ([n isEqualToString:@"Esc"] || ([n hasPrefix:@"F"] && n.length <= 3 && ![n isEqualToString:@"FwdDelete"]));
}

// The key's character on the current keyboard layout with no modifiers, upper-cased ("A",
// "4", ","), or a name for keys without one. Main thread (the input source APIs want it).
static NSString *key_name(CGKeyCode code) {
    NSString *special = special_key_name(code);
    if (special) return special;
    TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
    if (!src) return nil;
    NSString *out = nil;
    CFDataRef data = (CFDataRef)TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData);
    if (data) {
        const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(data);
        UInt32 dead = 0;
        UniChar chars[4];
        UniCharCount n = 0;
        OSStatus st = UCKeyTranslate(layout, code, kUCKeyActionDisplay, 0, LMGetKbdType(),
            kUCKeyTranslateNoDeadKeysBit, &dead, 4, &n, chars);
        if (st == noErr && n > 0) out = [[NSString stringWithCharacters:chars length:n] uppercaseString];
    }
    CFRelease(src);
    out = [out stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return out.length ? out : nil;
}

// The camera session shared with the live bubble (facecam.m). The sink gets each camera frame
// on the camera's queue with its time on the host clock. `facecam_attach` runs on the main
// thread and returns 0 with `*err` when the camera cannot be used; `facecam_detach` returns
// when no frame is in the sink.
typedef void (^RedframeCameraSink)(CMSampleBufferRef sb, CMTime hostPTS);
uint64_t facecam_attach(NSString *uid, RedframeCameraSink sink, NSString **name, NSString **err);
void facecam_detach(uint64_t token);

// A retained copy of `sb` with every timing entry shifted back by `offset` seconds, at
// `timescale` (0 keeps each time's own timescale).
static CMSampleBufferRef copy_shifted_sample(CMSampleBufferRef sb, double offset, int32_t timescale) CF_RETURNS_RETAINED {
    CMItemCount count = 0;
    OSStatus st = CMSampleBufferGetSampleTimingInfoArray(sb, 0, NULL, &count);
    if (st != noErr || count <= 0) return NULL;
    CMSampleTimingInfo *timings = calloc((size_t)count, sizeof *timings);
    if (!timings) return NULL;
    CMItemCount got = count;
    st = CMSampleBufferGetSampleTimingInfoArray(sb, count, timings, &got);
    if (st != noErr || got <= 0) { free(timings); return NULL; }
    for (CMItemCount i = 0; i < got; i++) {
        if (CMTIME_IS_VALID(timings[i].presentationTimeStamp)) {
            CMTime t = timings[i].presentationTimeStamp;
            timings[i].presentationTimeStamp = CMTimeMakeWithSeconds(CMTimeGetSeconds(t) - offset, timescale ?: t.timescale);
        }
        if (CMTIME_IS_VALID(timings[i].decodeTimeStamp)) {
            CMTime t = timings[i].decodeTimeStamp;
            timings[i].decodeTimeStamp = CMTimeMakeWithSeconds(CMTimeGetSeconds(t) - offset, timescale ?: t.timescale);
        }
    }
    CMSampleBufferRef out = NULL;
    st = CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, sb, got, timings, &out);
    free(timings);
    return st == noErr ? out : NULL;
}

static CMSampleBufferRef copy_retimed_sample(CMSampleBufferRef sb, double offset) CF_RETURNS_RETAINED {
    return copy_shifted_sample(sb, offset, 0);
}

@interface RedframeRecorder : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic, copy) NSString *dir;
@property(nonatomic, copy) NSString *mode;
@property(nonatomic, copy) NSString *sourceName;
// The bundle id of the recorded window's app (window mode), for its icon in the library.
@property(nonatomic, copy) NSString *sourceBundle;
@property(nonatomic) BOOL wantMic, wantSystem, wantKeys;
@property(nonatomic) int fps;
@property(nonatomic) CGRect region;      // Global points, top-left origin.
@property(nonatomic) CGWindowID windowID; // For window mode: the region follows the window.
@property(nonatomic) double scale;
@property(nonatomic) size_t pixelW, pixelH;
@property(nonatomic, strong) SCStream *stream;
// Hiding desktop icons: the display, and a timer that brings the filter's list of Finder
// windows up to date while recording.
@property(nonatomic, strong) SCDisplay *filterDisplay;
@property(nonatomic) BOOL hideNotes;
@property(nonatomic, strong) dispatch_source_t filterTimer;
@property(nonatomic, strong) AVAssetWriter *writer;
@property(nonatomic, strong) AVAssetWriterInput *videoIn, *systemIn, *micIn;
@property(nonatomic, strong) dispatch_queue_t videoQ, audioQ, sampleQ;
@property(nonatomic, strong) dispatch_source_t sampler, cursorTimer;
@property(nonatomic, strong) RedframeCursorBook *cursors;
@property(nonatomic, copy) NSString *created;
// The facecam: the requested camera (nil: none), its name, and camera.mov's writer. The
// writer is made on the camera queue at the first camera frame after the screen's first frame.
@property(nonatomic, copy) NSString *cameraID, *cameraName;
@property(nonatomic, strong) AVAssetWriter *camWriter;
@property(nonatomic, strong) AVAssetWriterInput *camIn;
@end

@interface RedframeRecorder ()
- (void)stopRecordingWithFailure:(NSString *)failure discard:(BOOL)discard;
- (void)setPaused:(BOOL)on;
- (void)performStop:(BOOL)discard end:(double)end stream:(SCStream *)stream failure:(BOOL)failed;
- (void)closeWriterAt:(double)end;
- (BOOL)hasStarted;
@end

static RedframeRecorder *g_rec;

// How long the end of a recording waits for camera.mov after screen.mov is saved.
static const double CAMERA_GRACE = 5.0;

@implementation RedframeRecorder {
    FILE *_events;
    CFMachPortRef _keyTap;
    CFRunLoopSourceRef _keySource;
    _Atomic(bool) _started;
    _Atomic(bool) _stopping;
    _Atomic(bool) _footage;
    // Pause state. `_pausedTotal` holds completed pauses, `_pauseStart` the host time the
    // current pause began. All three are atomics read on capture and sample queues.
    _Atomic(bool) _paused;
    _Atomic(double) _pausedTotal;
    _Atomic(double) _pauseStart;
    double _t0;
    CMTime _t0Time;         // `_t0` as the first frame's exact time; camera.mov starts here too.
    double _lastVideo;      // Retimed presentation time of the last appended video frame.
    // Camera state. `_camToken` is set on the main thread; the rest is the camera queue's until
    // the camera is detached. `_camOK` is set when camera.mov is saved.
    uint64_t _camToken;
    _Atomic(bool) _camFailed;
    bool _camFrames;
    size_t _camW, _camH;
    BOOL _camOK;
    // Closing (main thread only): screen.mov is saved, camera.mov is still finishing, the
    // camera was dropped for being late, and the end of the recording was posted.
    BOOL _screenClosed, _camPending, _camGaveUp, _delivered;
    _Atomic(uint32_t) _cursorID;
    // Sampler state (sample queue only).
    double _lastX, _lastY, _lastBeat, _lastKeyAgo;
    uint32_t _lastCursor;
    bool _down[3];
    uint32_t _downCount[3];
    double _lastRegionPoll;
    BOOL _gotSystem, _gotMic;
    // Cursor shape cache (main thread only).
    NSImage *_cachedCursorImage;
    NSPoint _cachedCursorHotSpot;
    uint32_t _cachedCursorID;
}

- (instancetype)init {
    if ((self = [super init])) {
        _videoQ = dispatch_queue_create("redframe.video", DISPATCH_QUEUE_SERIAL);
        _audioQ = dispatch_queue_create("redframe.audio", DISPATCH_QUEUE_SERIAL);
        _sampleQ = dispatch_queue_create("redframe.sample", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

// The single failure path: posts rec-error, then finishes the movie and posts rec-done when
// footage was written, or removes the folder when none was. ALWAYS clears g_rec on main.
// Runs the rest of the stop on the main thread.
- (void)fail:(NSString *)msg {
    [self stopRecordingWithFailure:msg ?: @"capture stopped" discard:NO];
}

- (BOOL)setupWriterError:(NSString **)err {
    NSURL *url = [NSURL fileURLWithPath:[self.dir stringByAppendingPathComponent:@"screen.mov"]];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    NSError *e = nil;
    self.writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeQuickTimeMovie error:&e];
    if (!self.writer) { *err = e.localizedDescription ?: @"cannot create the movie file"; return NO; }
    double bits = (double)self.pixelW * (double)self.pixelH * self.fps * 0.11;
    if (bits < 8e6) bits = 8e6;
    if (bits > 80e6) bits = 80e6;
    NSDictionary *video = @{
        AVVideoCodecKey: AVVideoCodecTypeHEVC,
        AVVideoWidthKey: @(self.pixelW),
        AVVideoHeightKey: @(self.pixelH),
        AVVideoColorPropertiesKey: @{
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        },
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(bits),
            AVVideoExpectedSourceFrameRateKey: @(self.fps),
            AVVideoMaxKeyFrameIntervalKey: @(self.fps),
            AVVideoAllowFrameReorderingKey: @NO,
        },
    };
    self.videoIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:video];
    self.videoIn.expectsMediaDataInRealTime = YES;
    if (![self.writer canAddInput:self.videoIn]) { *err = @"the video encoder is not available"; return NO; }
    [self.writer addInput:self.videoIn];
    AudioChannelLayout stereo = {0};
    stereo.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
    NSDictionary *aac = @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2,
        AVChannelLayoutKey: [NSData dataWithBytes:&stereo length:sizeof stereo], AVEncoderBitRateKey: @192000,
    };
    if (self.wantSystem) {
        self.systemIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:aac];
        self.systemIn.expectsMediaDataInRealTime = YES;
        if ([self.writer canAddInput:self.systemIn]) [self.writer addInput:self.systemIn]; else self.systemIn = nil;
    }
    if (self.wantMic) {
        AudioChannelLayout mono = {0};
        mono.mChannelLayoutTag = kAudioChannelLayoutTag_Mono;
        NSDictionary *micAac = @{
            AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @1,
            AVChannelLayoutKey: [NSData dataWithBytes:&mono length:sizeof mono], AVEncoderBitRateKey: @128000,
        };
        self.micIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:micAac];
        self.micIn.expectsMediaDataInRealTime = YES;
        if ([self.writer canAddInput:self.micIn]) [self.writer addInput:self.micIn]; else self.micIn = nil;
    }
    return YES;
}

- (void)startWithFilter:(SCContentFilter *)filter config:(SCStreamConfiguration *)cfg {
    NSString *err = nil;
    if (![self setupWriterError:&err]) { [self fail:err]; return; }
    NSString *events = [self.dir stringByAppendingPathComponent:@"events.tsv"];
    _events = fopen(events.fileSystemRepresentation, "w");
    if (!_events) { [self fail:@"cannot write the events file"]; return; }
    setvbuf(_events, NULL, _IOFBF, 1 << 16);
    self.cursors = [[RedframeCursorBook alloc] initWithDir:[self.dir stringByAppendingPathComponent:@"cursors"]];
    self.stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
    NSError *e = nil;
    if (![self.stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self.videoQ error:&e]) {
        [self fail:e.localizedDescription ?: @"cannot capture the screen"];
        return;
    }
    if (self.systemIn) [self.stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:self.audioQ error:nil];
    if (self.micIn) {
        if (@available(macOS 15.0, *)) {
            [self.stream addStreamOutput:self type:SCStreamOutputTypeMicrophone sampleHandlerQueue:self.audioQ error:nil];
        }
    }
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    self.created = [f stringFromDate:[NSDate date]];
    [self startSampling];
    [self.stream startCaptureWithCompletionHandler:^(NSError *error) {
        if (error) {
            [self fail:error.localizedDescription ?: @"capture did not start"];
        }
    }];
    if (self.filterDisplay) {
        self.filterTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(self.filterTimer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC / 4);
        __weak RedframeRecorder *weak = self;
        dispatch_source_set_event_handler(self.filterTimer, ^{ [weak refreshFilter]; });
        dispatch_resume(self.filterTimer);
    }
}

// Makes the filter again from the windows on screen now (hiding desktop icons only).
- (void)refreshFilter {
    SCDisplay *disp = self.filterDisplay;
    if (!disp || !self.stream) return;
    BOOL notes = self.hideNotes;
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
        if (error || !content) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.stream || !self.filterTimer) return;
            [self.stream updateContentFilter:redframe_display_filter(content, disp, YES, notes) completionHandler:^(NSError *e) {}];
        });
    }];
}

// MARK: Input sampling

- (void)startSampling {
    _lastX = _lastY = -1e9;
    _lastBeat = 0;
    _lastKeyAgo = 1e9;
    _lastCursor = UINT32_MAX;
    for (int b = 0; b < 3; b++) {
        _down[b] = false;
        _downCount[b] = CGEventSourceCounterForEventType(kCGEventSourceStateHIDSystemState,
            b == 0 ? kCGEventLeftMouseDown : b == 1 ? kCGEventRightMouseDown : kCGEventOtherMouseDown);
    }
    // Cursor shapes come from AppKit on the main thread.
    self.cursorTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(self.cursorTimer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 30, NSEC_PER_MSEC);
    __weak RedframeRecorder *weak = self;
    dispatch_source_set_event_handler(self.cursorTimer, ^{
        RedframeRecorder *s = weak;
        if (!s) return;
        NSCursor *c = [NSCursor currentSystemCursor];
        NSImage *img = c.image;
        NSPoint hs = c.hotSpot;
        if (img != s->_cachedCursorImage || hs.x != s->_cachedCursorHotSpot.x || hs.y != s->_cachedCursorHotSpot.y) {
            s->_cachedCursorImage = img;
            s->_cachedCursorHotSpot = hs;
            s->_cachedCursorID = img ? [s.cursors idFor:c] : 0;
        }
        atomic_store(&s->_cursorID, s->_cachedCursorID);
    });
    dispatch_resume(self.cursorTimer);
    self.sampler = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.sampleQ);
    dispatch_source_set_timer(self.sampler, DISPATCH_TIME_NOW, NSEC_PER_SEC / 120, NSEC_PER_MSEC / 2);
    dispatch_source_set_event_handler(self.sampler, ^{ [weak sample]; });
    dispatch_resume(self.sampler);
    [self startKeys];
}

static CGEventRef key_tap(CGEventTapProxy proxy, CGEventType type, CGEventRef ev, void *info) {
    RedframeRecorder *rec = (__bridge RedframeRecorder *)info;
    [rec keyEvent:ev type:type];
    return ev;
}

// Main thread. The tap lives on the main run loop until stopSampling.
- (void)startKeys {
    if (!self.wantKeys || _keyTap || !CGPreflightListenEventAccess()) return;
    _keyTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly,
        CGEventMaskBit(kCGEventKeyDown), key_tap, (__bridge void *)self);
    if (!_keyTap) return;
    _keySource = CFMachPortCreateRunLoopSource(NULL, _keyTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), _keySource, kCFRunLoopCommonModes);
    CGEventTapEnable(_keyTap, true);
}

// The tap holds this recorder without retaining it: it must go first.
- (void)dealloc {
    [self stopKeys];
}

- (void)stopKeys {
    if (_keyTap) {
        CGEventTapEnable(_keyTap, false);
        if (_keySource) CFRunLoopRemoveSource(CFRunLoopGetMain(), _keySource, kCFRunLoopCommonModes);
        CFMachPortInvalidate(_keyTap);
        CFRelease(_keyTap);
        _keyTap = NULL;
    }
    if (_keySource) { CFRelease(_keySource); _keySource = NULL; }
}

- (void)keyEvent:(CGEventRef)ev type:(CGEventType)type {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (_keyTap) CGEventTapEnable(_keyTap, true);
        return;
    }
    if (type != kCGEventKeyDown || CGEventGetIntegerValueField(ev, kCGKeyboardEventAutorepeat)) return;
    if (atomic_load(&_stopping) || atomic_load(&_paused) || !atomic_load(&_started)) return;
    CGEventFlags f = CGEventGetFlags(ev);
    unsigned mods = ((f & kCGEventFlagMaskCommand) ? 1u : 0u) | ((f & kCGEventFlagMaskShift) ? 2u : 0u)
        | ((f & kCGEventFlagMaskAlternate) ? 4u : 0u) | ((f & kCGEventFlagMaskControl) ? 8u : 0u);
    CGKeyCode code = (CGKeyCode)CGEventGetIntegerValueField(ev, kCGKeyboardEventKeycode);
    // Only shortcuts: plain typing (with or without shift) is never written.
    if (!(mods & (1u | 4u | 8u)) && !is_fkey_or_esc(code)) return;
    NSString *name = key_name(code);
    if (!name.length) return;
    // No spaces or line breaks in the file's fields.
    name = [[name componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] componentsJoinedByString:@""];
    if (!name.length) return;
    double t = host_seconds() - atomic_load(&_pausedTotal);
    const char *utf8 = strdup(name.UTF8String);
    dispatch_async(self.sampleQ, ^{
        if (self->_events && !atomic_load(&self->_stopping)) fprintf(self->_events, "s %.6f %u %s\n", t, mods, utf8);
        free((void *)utf8);
    });
}

- (void)stopSampling {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self stopSampling]; });
        return;
    }
    [self stopKeys];
    if (self.sampler) { dispatch_source_cancel(self.sampler); self.sampler = nil; }
    if (self.cursorTimer) { dispatch_source_cancel(self.cursorTimer); self.cursorTimer = nil; }
    if (self.filterTimer) { dispatch_source_cancel(self.filterTimer); self.filterTimer = nil; }
    // Let a running sample finish before the file closes.
    if (self.sampleQ) dispatch_sync(self.sampleQ, ^{});
}

- (void)followWindow:(double)now {
    if (self.windowID == 0 || now - _lastRegionPoll < 0.1) return;
    _lastRegionPoll = now;
    CFArrayRef info = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, self.windowID);
    if (!info) return;
    if (CFArrayGetCount(info) > 0) {
        NSDictionary *d = (__bridge NSDictionary *)CFArrayGetValueAtIndex(info, 0);
        CGRect r;
        if (CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(id)kCGWindowBounds], &r)) self.region = r;
    }
    CFRelease(info);
}

- (void)setPaused:(BOOL)on {
    NSString *event = nil;
    @synchronized(self) {
        if (atomic_load(&_stopping) || !atomic_load(&_started)) return;
        if (on) {
            if (atomic_load(&_paused)) return;
            atomic_store(&_pauseStart, host_seconds());
            atomic_store(&_paused, true);
            event = @"rec-paused";
        } else {
            if (!atomic_load(&_paused)) return;
            double now = host_seconds();
            double total = atomic_load(&_pausedTotal) + (now - atomic_load(&_pauseStart));
            atomic_store(&_pausedTotal, total);
            atomic_store(&_paused, false);
            event = @"rec-resumed";
        }
    }
    redframe_post(event);
}

- (void)sample {
    if (!_events || atomic_load(&_stopping)) return;
    if (atomic_load(&_paused)) return;
    double now = host_seconds();
    double total = atomic_load(&_pausedTotal);
    if (atomic_load(&_paused)) return;
    double t = now - total;
    [self followWindow:now];
    CGEventRef ev = CGEventCreate(NULL);
    CGPoint p = ev ? CGEventGetLocation(ev) : CGPointZero;
    if (ev) CFRelease(ev);
    CGRect r = self.region;
    double x = r.size.width > 0 ? (p.x - r.origin.x) / r.size.width : 0;
    double y = r.size.height > 0 ? (p.y - r.origin.y) / r.size.height : 0;
    uint32_t cid = atomic_load(&_cursorID);
    bool moved = fabs(x - _lastX) > 1e-5 || fabs(y - _lastY) > 1e-5;
    if (moved || cid != _lastCursor || now - _lastBeat > 0.5) {
        fprintf(_events, "m %.6f %.6f %.6f %u\n", t, x, y, cid);
        _lastX = x;
        _lastY = y;
        _lastCursor = cid;
        _lastBeat = now;
    }
    for (int b = 0; b < 3; b++) {
        CGMouseButton mb = b == 0 ? kCGMouseButtonLeft : b == 1 ? kCGMouseButtonRight : kCGMouseButtonCenter;
        CGEventType downType = b == 0 ? kCGEventLeftMouseDown : b == 1 ? kCGEventRightMouseDown : kCGEventOtherMouseDown;
        bool isDown = CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, mb);
        uint32_t count = CGEventSourceCounterForEventType(kCGEventSourceStateHIDSystemState, downType);
        bool newPress = count != _downCount[b];
        _downCount[b] = count;
        if (newPress && !_down[b] && !isDown) {
            // A click shorter than one sample: log both edges.
            fprintf(_events, "d %.6f %d %.6f %.6f\nu %.6f %d %.6f %.6f\n", t, b, x, y, t + 0.05, b, x, y);
        } else if (isDown && (!_down[b] || newPress)) {
            if (_down[b]) fprintf(_events, "u %.6f %d %.6f %.6f\n", t, b, x, y);
            fprintf(_events, "d %.6f %d %.6f %.6f\n", t, b, x, y);
        } else if (!isDown && _down[b]) {
            fprintf(_events, "u %.6f %d %.6f %.6f\n", t, b, x, y);
        }
        _down[b] = isDown;
    }
    double ago = CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGEventKeyDown);
    if (ago < _lastKeyAgo - 1e-4 && ago < 0.05) fprintf(_events, "k %.6f\n", t - ago);
    _lastKeyAgo = ago;
}

// MARK: Stream output

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type {
    if (atomic_load(&_stopping) || !CMSampleBufferIsValid(sb)) return;
    if (atomic_load(&_paused)) return;
    if (type == SCStreamOutputTypeScreen) {
        CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
        if (!att || CFArrayGetCount(att) == 0) return;
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(att, 0);
        NSNumber *status = info[SCStreamFrameInfoStatus];
        if (!status || status.integerValue != SCFrameStatusComplete) return;
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
        if (!atomic_load(&_started)) {
            if (![self.writer startWriting]) {
                [self fail:self.writer.error.localizedDescription ?: @"the movie writer did not start"];
                return;
            }
            [self.writer startSessionAtSourceTime:pts];
            _t0Time = pts;
            _t0 = CMTimeGetSeconds(pts);
            atomic_store(&_started, true);
            redframe_post(@"rec-started");
        }
        if (self.videoIn.readyForMoreMediaData) {
            if (atomic_load(&_paused)) return;
            double offset = atomic_load(&_pausedTotal);
            CMSampleBufferRef copy = NULL;
            CMSampleBufferRef send = sb;
            if (offset > 0) {
                copy = copy_retimed_sample(sb, offset);
                if (!copy) {
                    [self fail:@"Redframe could not retime the recording."];
                    return;
                }
                send = copy;
            }
            BOOL ok = [self.videoIn appendSampleBuffer:send];
            if (copy) CFRelease(copy);
            if (!ok || self.writer.status == AVAssetWriterStatusFailed) {
                [self fail:@"Redframe could not write the recording (is the disk full?)"];
                return;
            }
            atomic_store(&_footage, true);
            _lastVideo = CMTimeGetSeconds(pts) - offset;
        }
        return;
    }
    if (!atomic_load(&_started)) return;
    if (atomic_load(&_paused)) return;
    double offset = atomic_load(&_pausedTotal);
    if (CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) < _t0) return;
    AVAssetWriterInput *input = nil;
    if (type == SCStreamOutputTypeAudio) { input = self.systemIn; _gotSystem = YES; }
    if (@available(macOS 15.0, *)) {
        if (type == SCStreamOutputTypeMicrophone) {
            input = self.micIn;
            _gotMic = YES;
            redframe_meter_feed_sample(sb);
        }
    }
    if (input && input.readyForMoreMediaData) {
        if (atomic_load(&_paused)) return;
        CMSampleBufferRef copy = NULL;
        CMSampleBufferRef send = sb;
        if (offset > 0) {
            copy = copy_retimed_sample(sb, offset);
            if (!copy) {
                [self fail:@"Redframe could not retime the recording."];
                return;
            }
            send = copy;
        }
        BOOL ok = [input appendSampleBuffer:send];
        if (copy) CFRelease(copy);
        if (!ok || self.writer.status == AVAssetWriterStatusFailed) {
            [self fail:@"Redframe could not write the recording (is the disk full?)"];
            return;
        }
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    if (atomic_load(&_stopping)) return;
    // The stream already stopped; do not wait for stopCapture to complete.
    self.stream = nil;
    [self fail:error.localizedDescription ?: @"capture stopped"];
}

// MARK: Camera

// Main thread. Starts taking frames from the shared camera session. A camera that cannot be
// used does not stop the recording: it is recorded without the camera.
- (void)attachCamera {
    if (!self.cameraID) return;
    NSString *name = nil, *err = nil;
    __weak RedframeRecorder *weak = self;
    _camToken = facecam_attach(self.cameraID, ^(CMSampleBufferRef sb, CMTime hostPTS) {
        [weak cameraFrame:sb at:hostPTS];
    }, &name, &err);
    if (!_camToken) {
        self.cameraID = nil;
        redframe_post([@"camera-error " stringByAppendingString:err ?: @"The camera is not available."]);
        return;
    }
    self.cameraName = name;
}

// Any thread except the camera queue. After this no camera frame arrives.
- (void)detachCamera {
    uint64_t token = _camToken;
    _camToken = 0;
    if (token) facecam_detach(token);
}

// Camera queue. Records the camera into its own movie, which shares screen.mov's timeline:
// the same start time, the same pauses removed.
- (void)cameraFrame:(CMSampleBufferRef)sb at:(CMTime)host {
    if (atomic_load(&_stopping) || !atomic_load(&_started) || atomic_load(&_camFailed)) return;
    if (atomic_load(&_paused)) return;
    double t = CMTimeGetSeconds(host);
    if (!(t >= _t0)) return;
    if (!self.camWriter) {
        NSString *err = [self openCameraWriterFor:sb];
        if (err) { [self cameraFailed:err]; return; }
    }
    if (!self.camIn.readyForMoreMediaData) return;
    if (atomic_load(&_paused)) return;
    double offset = atomic_load(&_pausedTotal);
    // One shift maps the session clock to the host clock and removes the pauses.
    double shift = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) - t + offset;
    CMSampleBufferRef copy = copy_shifted_sample(sb, shift, 1000000000);
    if (!copy) { [self cameraFailed:@"Redframe could not retime the camera."]; return; }
    BOOL ok = [self.camIn appendSampleBuffer:copy];
    CFRelease(copy);
    if (!ok || self.camWriter.status == AVAssetWriterStatusFailed) {
        [self cameraFailed:self.camWriter.error.localizedDescription ?: @"Redframe could not write the camera."];
        return;
    }
    _camFrames = true;
}

// Camera queue. Stops recording the camera; the screen recording goes on.
- (void)cameraFailed:(NSString *)msg {
    if (atomic_exchange(&_camFailed, true)) return;
    NSLog(@"Redframe camera: %@", msg);
    redframe_post([@"camera-error " stringByAppendingString:msg]);
}

// Camera queue. Makes camera.mov at the camera's frame size and starts it at `_t0`. Returns
// nil, or the reason it failed.
- (NSString *)openCameraWriterFor:(CMSampleBufferRef)sb {
    CVImageBufferRef px = CMSampleBufferGetImageBuffer(sb);
    if (!px) return @"The camera sent a frame without an image.";
    size_t w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px);
    if (w < 16 || h < 16) return @"The camera sent an empty frame.";
    NSURL *url = [NSURL fileURLWithPath:[self.dir stringByAppendingPathComponent:@"camera.mov"]];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    NSError *e = nil;
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeQuickTimeMovie error:&e];
    if (!writer) return e.localizedDescription ?: @"Redframe cannot create the camera file.";
    // About 6 Mbit/s at 1080p30.
    double bits = MIN(MAX((double)w * (double)h * 30 * 0.1, 2e6), 12e6);
    NSDictionary *video = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(w),
        AVVideoHeightKey: @(h),
        AVVideoColorPropertiesKey: @{
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        },
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(bits),
            AVVideoExpectedSourceFrameRateKey: @30,
            AVVideoMaxKeyFrameIntervalKey: @30,
            AVVideoAllowFrameReorderingKey: @NO,
        },
    };
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:video];
    input.expectsMediaDataInRealTime = YES;
    if (![writer canAddInput:input]) return @"The camera encoder is not available.";
    [writer addInput:input];
    if (![writer startWriting]) return writer.error.localizedDescription ?: @"The camera writer did not start.";
    [writer startSessionAtSourceTime:_t0Time];
    _camW = w;
    _camH = h;
    self.camIn = input;
    self.camWriter = writer;
    return nil;
}

// After the camera is detached. Starts finishing camera.mov at `stop` and returns YES; `done`
// runs later on the main thread. Returns NO (and drops camera.mov) when there is nothing to
// finish: no camera, or a broken or empty movie.
- (BOOL)closeCameraAt:(double)stop done:(void (^)(BOOL ok))done {
    AVAssetWriter *w = self.camWriter;
    if (!w) return NO;
    if (w.status != AVAssetWriterStatusWriting || atomic_load(&_camFailed) || !_camFrames) {
        [self cancelCamera];
        return NO;
    }
    [self.camIn markAsFinished];
    [w endSessionAtSourceTime:CMTimeMakeWithSeconds(stop, 600000)];
    [w finishWritingWithCompletionHandler:^{
        BOOL ok = w.status == AVAssetWriterStatusCompleted;
        if (!ok) NSLog(@"Redframe camera: %@", w.error.localizedDescription ?: @"camera.mov was not saved");
        dispatch_async(dispatch_get_main_queue(), ^{ done(ok); });
    }];
    return YES;
}

// Main thread. camera.mov did not finish in time: drop it so the screen recording is saved.
// cancelWriting can block while the finish is in flight, so it runs off the main thread.
- (void)abandonCamera {
    _camGaveUp = YES;
    _camPending = NO;
    _camOK = NO;
    AVAssetWriter *w = self.camWriter;
    NSLog(@"Redframe camera: camera.mov did not finish in time; it was dropped");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (w.status == AVAssetWriterStatusWriting) [w cancelWriting];
        [[NSFileManager defaultManager] removeItemAtURL:w.outputURL error:nil];
    });
}

// After the camera is detached. Drops camera.mov.
- (void)cancelCamera {
    AVAssetWriter *w = self.camWriter;
    if (!w) return;
    if (w.status == AVAssetWriterStatusWriting) [w cancelWriting];
    [[NSFileManager defaultManager] removeItemAtURL:w.outputURL error:nil];
    _camOK = NO;
}

// MARK: Stopping

- (double)elapsed {
    if (!atomic_load(&_started)) return 0;
    double t0 = _t0;
    for (;;) {
        bool paused = atomic_load(&_paused);
        double total = atomic_load(&_pausedTotal);
        if (paused) {
            double start = atomic_load(&_pauseStart);
            if (atomic_load(&_paused) && atomic_load(&_pausedTotal) == total) return start - total - t0;
        } else {
            double now = host_seconds();
            if (!atomic_load(&_paused) && atomic_load(&_pausedTotal) == total) return now - total - t0;
        }
    }
}
- (BOOL)hasStarted { return atomic_load(&_started); }

// One internal path for stopping, discarding and failures. `failure` is nil for a user stop.
// Runs from any queue; the stop itself runs on the main thread.
- (void)stopRecordingWithFailure:(NSString *)failure discard:(BOOL)discard {
    double end = 0;
    @synchronized(self) {
        if (atomic_exchange(&_stopping, true)) return;
        end = host_seconds();
    }
    SCStream *stream = self.stream;
    self.stream = nil;
    NSString *message = [failure copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (message) {
            if (g_rec == self) g_rec = nil;
            redframe_post([NSString stringWithFormat:@"rec-error %@", message]);
        }
        [self performStop:discard end:end stream:stream failure:message != nil];
    });
}

- (void)performStop:(BOOL)discard end:(double)end stream:(SCStream *)stream failure:(BOOL)failed {
    [self stopSampling];
    __block _Atomic(bool) fin = false;
    void (^finish)(void) = ^{
        bool expected = false;
        if (!atomic_compare_exchange_strong(&fin, &expected, true)) return;
        // Wait for in-flight frames before closing the inputs.
        if (self.videoQ) dispatch_sync(self.videoQ, ^{});
        if (self.audioQ) dispatch_sync(self.audioQ, ^{});
        // The camera keeps running for the bubble; this recording takes no more frames.
        [self detachCamera];
        if (self->_events) { fclose(self->_events); self->_events = NULL; }
        NSString *dir = self.dir;
        // A failure with no footage deletes the folder and posts only rec-error (already sent).
        if (failed && !atomic_load(&self->_footage)) {
            [self.writer cancelWriting];
            [self cancelCamera];
            [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
            return;
        }
        if (discard || !atomic_load(&self->_started)) {
            [self.writer cancelWriting];
            [self cancelCamera];
            [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
            redframe_post(discard ? @"rec-discarded" : @"rec-error The recording stopped before any frame arrived.");
            return;
        }
        [self closeWriterAt:end];
    };
    if (stream) {
        [stream stopCaptureWithCompletionHandler:^(NSError *error) { finish(); }];
        // Do not hang forever if the stream never confirms the stop.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), finish);
    } else {
        finish();
    }
}

- (void)closeWriterAt:(double)end {
    // The closing flags belong to the main thread; the stream's stop can finish elsewhere.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self closeWriterAt:end]; });
        return;
    }
    [self.videoIn markAsFinished];
    [self.systemIn markAsFinished];
    [self.micIn markAsFinished];
    // Retime the stop: subtract every completed pause and the current pause up to `end`.
    double paused = atomic_load(&_pausedTotal);
    if (atomic_load(&_paused)) {
        double start = atomic_load(&_pauseStart);
        if (end > start) paused += end - start;
    }
    double stop = MAX(end - paused, self->_lastVideo + 1.0 / self.fps);
    [self.writer endSessionAtSourceTime:CMTimeMakeWithSeconds(stop, 600000)];
    // Both movies end at the same time, and rec-done waits for both, but never more than
    // CAMERA_GRACE seconds for the camera after the screen movie is saved. A broken, late or
    // missing camera.mov is deleted and never costs the screen recording.
    _camPending = [self closeCameraAt:stop done:^(BOOL ok) {
        if (self->_camGaveUp) {
            // Too late: the recording was already delivered without the camera.
            [[NSFileManager defaultManager] removeItemAtURL:self.camWriter.outputURL error:nil];
            return;
        }
        if (!ok) [[NSFileManager defaultManager] removeItemAtURL:self.camWriter.outputURL error:nil];
        self->_camPending = NO;
        self->_camOK = ok;
        [self deliverAt:stop];
    }];
    [self.writer finishWritingWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_screenClosed = YES;
            if (self->_camPending) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(CAMERA_GRACE * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (!self->_camPending || self->_delivered) return;
                    [self abandonCamera];
                    [self deliverAt:stop];
                });
            }
            [self deliverAt:stop];
        });
    }];
}

// Main thread. Posts the end of the recording exactly once: rec-error when screen.mov failed
// (without waiting for the camera), else rec-done when the camera is finished or dropped.
- (void)deliverAt:(double)stop {
    if (_delivered || !_screenClosed) return;
    BOOL screenOK = self.writer.status == AVAssetWriterStatusCompleted;
    if (screenOK && _camPending) return;
    _delivered = YES;
    if (!screenOK) {
        redframe_post([NSString stringWithFormat:@"rec-error %@", self.writer.error.localizedDescription ?: @"the movie could not be saved"]);
        return;
    }
    [self writeMetaEnd:stop];
    redframe_post([NSString stringWithFormat:@"rec-done %@", self.dir]);
}

- (void)writeMetaEnd:(double)stop {
    NSDictionary *meta = @{
        @"version": @1, @"t0": @(_t0), @"duration": @(stop - _t0),
        @"width": @(self.pixelW), @"height": @(self.pixelH), @"scale": @(self.scale), @"fps": @(self.fps),
        @"mode": self.mode ?: @"display", @"source_name": self.sourceName ?: @"", @"source_bundle": self.sourceBundle ?: @"",
        @"has_system_audio": (self.systemIn != nil && _gotSystem) ? @YES : @NO, @"has_mic": (self.micIn != nil && _gotMic) ? @YES : @NO,
        @"created": self.created ?: @"", @"cursors": self.cursors.list ?: @[],
        // camera.mov shares screen.mov's timeline and is not mirrored.
        @"has_camera": _camOK ? @YES : @NO, @"camera_w": @(_camOK ? _camW : 0), @"camera_h": @(_camOK ? _camH : 0),
        @"camera_name": _camOK ? (self.cameraName ?: @"") : @"",
    };
    NSData *d = [NSJSONSerialization dataWithJSONObject:meta options:NSJSONWritingPrettyPrinted error:nil];
    [d writeToFile:[self.dir stringByAppendingPathComponent:@"meta.json"] atomically:YES];
    [self writeThumbnail];
}

// A small JPEG of the recording for the library.
- (void)writeThumbnail {
    AVURLAsset *asset = [AVURLAsset assetWithURL:[NSURL fileURLWithPath:[self.dir stringByAppendingPathComponent:@"screen.mov"]]];
    AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    gen.maximumSize = CGSizeMake(640, 640);
    gen.appliesPreferredTrackTransform = YES;
    NSString *path = [self.dir stringByAppendingPathComponent:@"thumb.jpg"];
    [gen generateCGImageAsynchronouslyForTime:CMTimeMakeWithSeconds(0.5, 600) completionHandler:^(CGImageRef image, CMTime t, NSError *error) {
        if (!image) return;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
        NSData *jpg = [rep representationUsingType:NSBitmapImageFileTypeJPEG properties:@{NSImageCompressionFactor: @0.8}];
        [jpg writeToFile:path atomically:YES];
        redframe_post(@"thumb");
    }];
}
@end

static uint64_t g_start_token;

// Starts recording. `config` is JSON:
//   {"dir": "...", "mode": "display"|"window"|"area", "display": ID, "window": ID,
//    "rect": [x, y, w, h] (area, global points from the top-left), "fps": 60,
//    "mic": bool, "system_audio": bool, "hide_desktop": bool, "hide_notifications": bool, "source_name": "...",
//    "camera": "ID"}
// "camera" (an id from `redframe_cameras_json`, or "default") also records that camera into
// camera.mov, on screen.mov's timeline; absent or "" records no camera. A camera that cannot
// be used posts `camera-error MESSAGE` and the recording goes on without it.
// Posts `rec-started` at the first frame, then `rec-done DIR` after `redframe_record_stop`, or
// `rec-error MESSAGE`.
uint64_t redframe_record_start(const uint8_t *cfg_p, size_t cfg_n) {
    @autoreleasepool {
    if (g_rec) return 0;
    NSData *data = [redframe_str(cfg_p, cfg_n) dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![cfg isKindOfClass:[NSDictionary class]]) return 0;
    RedframeRecorder *rec = [[RedframeRecorder alloc] init];
    rec.dir = cfg[@"dir"];
    rec.mode = cfg[@"mode"] ?: @"display";
    rec.sourceName = cfg[@"source_name"] ?: @"";
    rec.fps = [cfg[@"fps"] intValue] ?: 60;
    rec.wantMic = [cfg[@"mic"] boolValue];
    rec.wantSystem = [cfg[@"system_audio"] boolValue];
    rec.wantKeys = [cfg[@"keys"] boolValue];
    BOOL hideDesktop = [cfg[@"hide_desktop"] boolValue];
    BOOL hideNotes = [cfg[@"hide_notifications"] boolValue];
    id camera = cfg[@"camera"];
    if ([camera isKindOfClass:[NSString class]] && [camera length]) rec.cameraID = camera;
    [[NSFileManager defaultManager] createDirectoryAtPath:rec.dir withIntermediateDirectories:YES attributes:nil error:nil];
    g_rec = rec;
    // Start the camera now: it takes about a second to deliver frames, and frames before the
    // first screen frame are dropped anyway.
    [rec attachCamera];
    uint64_t start_token = ++g_start_token;
    // If the source query or stream start never answers, fail cleanly.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (g_rec != rec || g_start_token != start_token || [rec hasStarted]) return;
        g_rec = nil;
        [rec fail:@"The recording did not start in time."];
    });
    CGDirectDisplayID wantDisplay = (CGDirectDisplayID)[cfg[@"display"] unsignedIntValue];
    CGWindowID wantWindow = (CGWindowID)[cfg[@"window"] unsignedIntValue];
    NSArray *rect = cfg[@"rect"];
    pid_t me = getpid();
    // Display 0: the one under the pointer now (global top-left points).
    NSPoint mloc = [NSEvent mouseLocation];
    CGPoint mouse = CGPointMake(mloc.x, NSScreen.screens.firstObject.frame.size.height - mloc.y);
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_rec != rec) return;
            if (error || !content) {
                g_rec = nil;
                [rec fail:error.localizedDescription ?: @"Redframe cannot see the screen. Check Screen Recording permission."];
                return;
            }
            NSMutableArray *mine = [NSMutableArray array];
            for (SCRunningApplication *a in content.applications) {
                if (a.processID == me) [mine addObject:a];
            }
            SCContentFilter *filter = nil;
            SCStreamConfiguration *sc = [[SCStreamConfiguration alloc] init];
            CGRect region = CGRectZero;
            double scale = 2.0;
            if ([rec.mode isEqualToString:@"window"]) {
                SCWindow *win = nil;
                for (SCWindow *w in content.windows) if (w.windowID == wantWindow) win = w;
                if (!win) { g_rec = nil; [rec fail:@"That window is gone. Pick another one."]; return; }
                filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:win];
                region = win.frame;
                rec.windowID = win.windowID;
                rec.sourceBundle = win.owningApplication.bundleIdentifier ?: @"";
            } else {
                SCDisplay *disp = nil;
                if ([rec.mode isEqualToString:@"area"] && rect.count == 4) {
                    // The area's display: the one holding its center.
                    CGPoint c = CGPointMake([rect[0] doubleValue] + [rect[2] doubleValue] / 2, [rect[1] doubleValue] + [rect[3] doubleValue] / 2);
                    for (SCDisplay *d in content.displays) if (CGRectContainsPoint(d.frame, c)) { disp = d; break; }
                }
                if (!disp) {
                    for (SCDisplay *d in content.displays) {
                        if (d.displayID == wantDisplay) disp = d;
                    }
                }
                if (!disp && wantDisplay == 0) {
                    for (SCDisplay *d in content.displays) if (CGRectContainsPoint(d.frame, mouse)) { disp = d; break; }
                }
                if (!disp) disp = content.displays.firstObject;
                if (!disp) { g_rec = nil; [rec fail:@"No display to record."]; return; }
                filter = redframe_display_filter(content, disp, hideDesktop, hideNotes);
                // With Finder left out, its windows show by a list made now: the list follows
                // the windows opened and closed while recording.
                if (hideDesktop) rec.filterDisplay = disp;
                rec.hideNotes = hideNotes;
                region = disp.frame;
                if ([rec.mode isEqualToString:@"area"] && rect.count == 4) {
                    CGRect a = CGRectMake([rect[0] doubleValue], [rect[1] doubleValue], [rect[2] doubleValue], [rect[3] doubleValue]);
                    a = CGRectIntersection(CGRectIntegral(a), disp.frame);
                    if (a.size.width < 16 || a.size.height < 16) { g_rec = nil; [rec fail:@"The selected area is too small."]; return; }
                    sc.sourceRect = CGRectMake(a.origin.x - disp.frame.origin.x, a.origin.y - disp.frame.origin.y, a.size.width, a.size.height);
                    region = a;
                    // Named after the app under the area's middle (the desktop keeps "Area").
                    NSString *n = nil, *b = nil;
                    if ([rec.sourceName isEqualToString:@"Area"] && redframe_window_at(CGPointMake(CGRectGetMidX(a), CGRectGetMidY(a)), &n, &b)) {
                        rec.sourceName = n;
                        rec.sourceBundle = b;
                    }
                }
            }
            scale = filter.pointPixelScale > 0 ? filter.pointPixelScale : 2.0;
            size_t pw = (size_t)llround(region.size.width * scale) & ~(size_t)1;
            size_t ph = (size_t)llround(region.size.height * scale) & ~(size_t)1;
            rec.region = region;
            rec.scale = scale;
            rec.pixelW = pw;
            rec.pixelH = ph;
            sc.width = pw;
            sc.height = ph;
            sc.minimumFrameInterval = CMTimeMake(1, rec.fps);
            sc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
            sc.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
            sc.colorSpaceName = kCGColorSpaceSRGB;
            sc.showsCursor = NO;
            sc.queueDepth = 6;
            sc.capturesAudio = rec.wantSystem;
            sc.sampleRate = 48000;
            sc.channelCount = 2;
            sc.excludesCurrentProcessAudio = YES;
            if (@available(macOS 15.0, *)) {
                sc.captureMicrophone = rec.wantMic;
            } else {
                rec.wantMic = NO;
            }
            [rec startWithFilter:filter config:sc];
        });
    }];
    return 1;
    }
}

// Pauses (`on` != 0) or resumes the recording. No-op when none is running, it has not started,
// or it is stopping. Posts `rec-paused` / `rec-resumed` when the state changes.
void redframe_record_pause(uint64_t on) {
    RedframeRecorder *rec = g_rec;
    if (rec) [rec setPaused:on != 0];
}

// Stops the recording. With `discard`, deletes it (posts `rec-discarded`).
void redframe_record_stop(uint64_t discard) {
    RedframeRecorder *rec = g_rec;
    g_rec = nil;
    [rec stopRecordingWithFailure:nil discard:discard != 0];
}

double redframe_record_elapsed(void) { return g_rec ? [g_rec elapsed] : 0; }

// ---------------------------------------------------------------------------------------------
// The global shortcut (Command-Shift-2) that stops a recording
// ---------------------------------------------------------------------------------------------

static EventHotKeyRef g_hotkey;
static EventHandlerRef g_hotkey_handler;

static OSStatus hotkey_pressed(EventHandlerCallRef next, EventRef ev, void *ud) {
    (void)next; (void)ud;
    EventHotKeyID hid = {0, 0};
    GetEventParameter(ev, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof hid, NULL, &hid);
    switch (hid.id) {
        case 2: redframe_post(@"rec-hotkey"); break;
        case 3: redframe_post(@"shot display"); break;
        case 4: redframe_post(@"shot area"); break;
        case 5: redframe_post(@"shot window"); break;
        case 6: redframe_post(@"shot previous"); break;
        case 7: redframe_post(@"rec-display-hotkey"); break;
        case 8: redframe_post(@"rec-area-hotkey"); break;
        default: redframe_post(@"hotkey"); break;
    }
    return noErr;
}

static void ensure_hotkey_handler(void);

void redframe_hotkey(uint64_t on) {
    if (on && !g_hotkey) {
        ensure_hotkey_handler();
        EventHotKeyID hid = {'RDFM', 1};
        OSStatus st = RegisterEventHotKey(kVK_ANSI_2, cmdKey | shiftKey, hid, GetApplicationEventTarget(), 0, &g_hotkey);
        if (st != noErr) {
            g_hotkey = NULL;
            redframe_post([NSString stringWithFormat:@"hotkey-error %u", hid.id]);
        }
    } else if (!on && g_hotkey) {
        UnregisterEventHotKey(g_hotkey);
        g_hotkey = NULL;
    }
}

static void ensure_hotkey_handler(void) {
    if (g_hotkey_handler) return;
    EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
    InstallApplicationEventHandler(&hotkey_pressed, 1, &spec, NULL, &g_hotkey_handler);
}

// The global shortcuts: Option-Shift-2 (record a window: posts `rec-hotkey`), -3 (display),
// -4 (area), -5 (front window), -6 (the previous area again): `shot display|area|window|previous`;
// Control-Option-Shift-3 and -4 record the display under the pointer or an area
// (`rec-display-hotkey`, `rec-area-hotkey`). They stay on while Redframe runs.
static EventHotKeyRef g_shot_keys[7];

void redframe_shot_hotkeys(uint64_t on) {
    // Development only: REDFRAME_NO_HOTKEYS leaves the global shortcuts to another copy.
    if (on && getenv("REDFRAME_NO_HOTKEYS")) return;
    UInt32 codes[7] = {kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_3, kVK_ANSI_4};
    for (int i = 0; i < 7; i++) {
        if (on && !g_shot_keys[i]) {
            ensure_hotkey_handler();
            EventHotKeyID hid = {'RDFM', (UInt32)(2 + i)};
            UInt32 mods = optionKey | shiftKey | (i >= 5 ? controlKey : 0);
            OSStatus st = RegisterEventHotKey(codes[i], mods, hid, GetApplicationEventTarget(), 0, &g_shot_keys[i]);
            if (st != noErr) {
                g_shot_keys[i] = NULL;
                redframe_post([NSString stringWithFormat:@"hotkey-error %u", hid.id]);
            }
        } else if (!on && g_shot_keys[i]) {
            UnregisterEventHotKey(g_shot_keys[i]);
            g_shot_keys[i] = NULL;
        }
    }
}

// ---------------------------------------------------------------------------------------------
// The area picker: dims every screen; drag a rectangle, Return or release to accept, Esc to cancel
// ---------------------------------------------------------------------------------------------

@class RedframeAreaView;
static NSMutableArray<NSWindow *> *g_area_windows;
static void area_finish(NSRect global, BOOL ok);

// The pickers are non-activating panels: they take the mouse and Esc without activating
// Redframe, so Home or the editor never jumps in front of what is being picked, and the app
// that was in front keeps its place.
@interface RedframeAreaWindow : NSPanel
@end
@implementation RedframeAreaWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

static RedframeAreaWindow *picker_window(NSScreen *s) {
    RedframeAreaWindow *w = [[RedframeAreaWindow alloc] initWithContentRect:s.frame
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
    w.opaque = NO;
    w.backgroundColor = [NSColor clearColor];
    w.level = NSScreenSaverWindowLevel;
    w.ignoresMouseEvents = NO;
    w.releasedWhenClosed = NO;
    w.floatingPanel = YES;
    w.hidesOnDeactivate = NO;
    w.becomesKeyOnlyIfNeeded = NO;
    w.worksWhenModal = YES;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    return w;
}

// Shows the picker windows, the one under the pointer as the key window (it gets Esc).
static void picker_show(NSArray<NSWindow *> *windows) {
    NSPoint m = [NSEvent mouseLocation];
    NSWindow *key = windows.firstObject;
    for (NSWindow *w in windows) {
        [w orderFrontRegardless];
        if (NSPointInRect(m, w.frame)) key = w;
    }
    [key makeKeyWindow];
    [key makeFirstResponder:key.contentView];
}

// While a picker is open, Redframe's own windows step aside: captures leave them out, so the
// dimmed screen then shows exactly what the capture gets. They come back shortly after, once the
// capture has its frame (or the recording has closed Home).
static NSMutableArray<NSWindow *> *g_stepped_aside;
static uint64_t g_aside_gen;

static void own_windows_aside(void) {
    if (g_stepped_aside) return;
    g_stepped_aside = [NSMutableArray array];
    g_aside_gen++;
    for (NSWindow *w in NSApp.windows) {
        if (!w.isVisible || w.alphaValue < 0.01 || [w isKindOfClass:[RedframeAreaWindow class]]) continue;
        // The menu bar item lives in a window too.
        if ([NSStringFromClass([w class]) containsString:@"StatusBar"]) continue;
        w.alphaValue = 0;
        [g_stepped_aside addObject:w];
    }
}

static void own_windows_back(void) {
    NSArray<NSWindow *> *list = g_stepped_aside;
    g_stepped_aside = nil;
    uint64_t gen = g_aside_gen;
    if (!list.count) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        // A new picker opened in the meantime: it brings them back when it closes.
        if (g_stepped_aside && g_aside_gen != gen) { [g_stepped_aside addObjectsFromArray:list]; return; }
        for (NSWindow *w in list) w.alphaValue = 1;
    });
}

@interface RedframeAreaView : NSView
@property(nonatomic) NSPoint start, now;
@property(nonatomic) BOOL dragging;
@end

@implementation RedframeAreaView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:[NSCursor crosshairCursor]]; }
- (void)cursorUpdate:(NSEvent *)e { [[NSCursor crosshairCursor] set]; }

- (NSRect)selection {
    return NSMakeRect(MIN(self.start.x, self.now.x), MIN(self.start.y, self.now.y),
        fabs(self.now.x - self.start.x), fabs(self.now.y - self.start.y));
}

- (void)drawRect:(NSRect)dirty {
    // Start from a clear view, then dim everything except the selection. The selection is cut
    // out of the dim shape (even-odd fill), so it is never painted and stays at full brightness.
    [[NSColor clearColor] set];
    NSRectFillUsingOperation(self.bounds, NSCompositingOperationCopy);
    NSRect sel = self.dragging ? [self selection] : NSZeroRect;
    NSBezierPath *dim = [NSBezierPath bezierPathWithRect:self.bounds];
    if (self.dragging && sel.size.width > 0 && sel.size.height > 0) {
        [dim appendBezierPathWithRect:sel];
        dim.windingRule = NSWindingRuleEvenOdd;
    }
    [[NSColor colorWithWhite:0 alpha:0.42] setFill];
    [dim fill];
    if (!self.dragging) {
        NSString *hint = @"Drag to select an area  ·  Esc to cancel";
        NSDictionary *a = @{NSFontAttributeName: [NSFont systemFontOfSize:15 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [NSColor colorWithWhite:1 alpha:0.92]};
        NSSize sz = [hint sizeWithAttributes:a];
        NSRect pill = NSMakeRect(NSMidX(self.bounds) - sz.width / 2 - 18, NSMidY(self.bounds) - sz.height / 2 - 10, sz.width + 36, sz.height + 20);
        [[NSColor colorWithWhite:0.08 alpha:0.85] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:pill xRadius:pill.size.height / 2 yRadius:pill.size.height / 2] fill];
        [hint drawAtPoint:NSMakePoint(NSMinX(pill) + 18, NSMinY(pill) + 10) withAttributes:a];
        return;
    }
    NSRect r = sel;
    NSBezierPath *border = [NSBezierPath bezierPathWithRect:NSInsetRect(r, -1, -1)];
    border.lineWidth = 2;
    [[NSColor colorWithRed:1 green:0.27 blue:0.33 alpha:1] setStroke];
    [border stroke];
    NSString *size = [NSString stringWithFormat:@"%.0f × %.0f", r.size.width, r.size.height];
    NSDictionary *a = @{NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor whiteColor]};
    NSSize sz = [size sizeWithAttributes:a];
    NSRect tag = NSMakeRect(NSMinX(r), NSMinY(r) - sz.height - 12, sz.width + 14, sz.height + 6);
    if (tag.origin.y < 4) tag.origin.y = NSMinY(r) + 6;
    [[NSColor colorWithWhite:0.05 alpha:0.85] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:tag xRadius:5 yRadius:5] fill];
    [size drawAtPoint:NSMakePoint(NSMinX(tag) + 7, NSMinY(tag) + 3) withAttributes:a];
}

- (void)mouseDown:(NSEvent *)e {
    self.start = self.now = [self convertPoint:e.locationInWindow fromView:nil];
    self.dragging = YES;
    for (NSWindow *w in g_area_windows) [w.contentView setNeedsDisplay:YES];
}

- (void)mouseDragged:(NSEvent *)e {
    self.now = [self convertPoint:e.locationInWindow fromView:nil];
    [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent *)e {
    self.now = [self convertPoint:e.locationInWindow fromView:nil];
    NSRect r = [self selection];
    if (r.size.width < 24 || r.size.height < 24) {
        self.dragging = NO;
        [self setNeedsDisplay:YES];
        return;
    }
    NSRect screenRect = [self.window convertRectToScreen:r];
    area_finish(screenRect, YES);
}

- (void)keyDown:(NSEvent *)e {
    if (e.keyCode == kVK_Escape) area_finish(NSZeroRect, NO);
}
@end

static void area_finish(NSRect r, BOOL ok) {
    for (NSWindow *w in g_area_windows) [w orderOut:nil];
    g_area_windows = nil;
    own_windows_back();
    if (!ok) { redframe_post(@"area-cancel"); return; }
    // AppKit's origin is the bottom-left of the main screen; Redframe uses the top-left.
    double top = primary_height() - (r.origin.y + r.size.height);
    redframe_post([NSString stringWithFormat:@"area %.0f %.0f %.0f %.0f", r.origin.x, top, r.size.width, r.size.height]);
}

// The full frame of every screen, 4 doubles each (x, y, w, h in global points from the top-left
// of the main screen, as `area` reports). Returns the number of screens, which can exceed what
// fits in `out`. Capture Previous Area fits the remembered area to these.
uint64_t redframe_screens(double *out, size_t n) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    double ph = primary_height();
    size_t i = 0;
    for (NSScreen *s in screens) {
        if (i + 4 > n) break;
        NSRect f = s.frame;
        out[i] = f.origin.x;
        out[i + 1] = ph - (f.origin.y + f.size.height);
        out[i + 2] = f.size.width;
        out[i + 3] = f.size.height;
        i += 4;
    }
    return screens.count;
}

void redframe_pick_area(void) {
    if (g_area_windows) return;
    own_windows_aside();
    g_area_windows = [NSMutableArray array];
    for (NSScreen *s in [NSScreen screens]) {
        RedframeAreaWindow *w = picker_window(s);
        RedframeAreaView *v = [[RedframeAreaView alloc] initWithFrame:NSMakeRect(0, 0, s.frame.size.width, s.frame.size.height)];
        // The crosshair shows on every screen, key or not.
        [v addTrackingArea:[[NSTrackingArea alloc] initWithRect:v.bounds
            options:NSTrackingCursorUpdate | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:v userInfo:nil]];
        w.contentView = v;
        [g_area_windows addObject:w];
    }
    picker_show(g_area_windows);
    [[NSCursor crosshairCursor] set];
}

// ---------------------------------------------------------------------------------------------
// The window picker: dims every screen except the window under the pointer. Click picks it
// (posts "window-picked ID NAME"); Esc or a click on no window cancels ("window-pick-cancel").
// ---------------------------------------------------------------------------------------------

@interface RedframePickWindow : NSObject
@property(nonatomic) uint32_t wid;
@property(nonatomic) NSRect frame;  // global, top-left origin, points
@property(nonatomic, copy) NSString *name;
@end
@implementation RedframePickWindow
@end

static NSMutableArray<NSWindow *> *g_pick_windows;
static NSArray<RedframePickWindow *> *g_pick_list;  // front to back
static RedframePickWindow *g_pick_hot;

// Normal windows of other apps on screen, front to back. Taken once when the picker opens.
static NSArray<RedframePickWindow *> *pick_candidates(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    pid_t me = getpid();
    for (NSDictionary *w in list) {
        if ([w[(id)kCGWindowLayer] intValue] != 0) continue;
        if ([w[(id)kCGWindowOwnerPID] intValue] == me) continue;
        if ([w[(id)kCGWindowAlpha] doubleValue] < 0.05) continue;
        CGRect b;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &b)) continue;
        if (b.size.width < 60 || b.size.height < 40) continue;
        RedframePickWindow *p = [RedframePickWindow new];
        p.wid = [w[(id)kCGWindowNumber] unsignedIntValue];
        p.frame = NSRectFromCGRect(b);
        NSString *app = w[(id)kCGWindowOwnerName] ?: @"";
        NSString *title = w[(id)kCGWindowName] ?: @"";
        p.name = title.length && app.length ? [NSString stringWithFormat:@"%@ — %@", app, title] : (title.length ? title : app);
        [out addObject:p];
    }
    return out;
}

// The window under a global top-left point.
static RedframePickWindow *pick_at(NSPoint p) {
    for (RedframePickWindow *w in g_pick_list) {
        if (NSPointInRect(p, w.frame)) return w;
    }
    return nil;
}

static void pick_finish(RedframePickWindow *w);

@interface RedframePickView : NSView
@end

@implementation RedframePickView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:[NSCursor pointingHandCursor]]; }
- (void)cursorUpdate:(NSEvent *)e { [[NSCursor pointingHandCursor] set]; }

// A global top-left rect, in this view's coordinates.
- (NSRect)local:(NSRect)g {
    NSRect screen = NSMakeRect(g.origin.x, primary_height() - g.origin.y - g.size.height, g.size.width, g.size.height);
    return [self convertRect:[self.window convertRectFromScreen:screen] fromView:nil];
}

- (void)updateHot:(NSEvent *)e {
    NSPoint m = [NSEvent mouseLocation];
    RedframePickWindow *hot = pick_at(NSMakePoint(m.x, primary_height() - m.y));
    if (hot != g_pick_hot) {
        g_pick_hot = hot;
        for (NSWindow *w in g_pick_windows) [w.contentView setNeedsDisplay:YES];
    }
}

- (void)drawRect:(NSRect)dirty {
    [[NSColor clearColor] set];
    NSRectFillUsingOperation(self.bounds, NSCompositingOperationCopy);
    NSBezierPath *dim = [NSBezierPath bezierPathWithRect:self.bounds];
    NSRect hot = g_pick_hot ? [self local:g_pick_hot.frame] : NSZeroRect;
    BOOL here = g_pick_hot && NSIntersectsRect(hot, self.bounds);
    if (here) {
        [dim appendBezierPath:[NSBezierPath bezierPathWithRoundedRect:hot xRadius:10 yRadius:10]];
        dim.windingRule = NSWindingRuleEvenOdd;
    }
    [[NSColor colorWithWhite:0 alpha:0.42] setFill];
    [dim fill];
    NSString *hint = @"Click a window to record it  ·  Esc to cancel";
    NSDictionary *a = @{NSFontAttributeName: [NSFont systemFontOfSize:15 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor colorWithWhite:1 alpha:0.92]};
    if (here) {
        NSBezierPath *border = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(hot, -1, -1) xRadius:11 yRadius:11];
        border.lineWidth = 3;
        [[NSColor colorWithRed:1 green:0.27 blue:0.33 alpha:1] setStroke];
        [border stroke];
        hint = g_pick_hot.name.length ? g_pick_hot.name : @"Window";
    }
    NSSize sz = [hint sizeWithAttributes:a];
    CGFloat maxw = self.bounds.size.width - 80;
    if (sz.width > maxw) sz.width = maxw;
    NSRect box = here ? NSIntersectionRect(hot, self.bounds) : self.bounds;
    NSRect pill = NSMakeRect(NSMidX(box) - sz.width / 2 - 18, NSMidY(box) - sz.height / 2 - 10, sz.width + 36, sz.height + 20);
    [[NSColor colorWithWhite:0.08 alpha:0.85] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:pill xRadius:pill.size.height / 2 yRadius:pill.size.height / 2] fill];
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSMutableDictionary *a2 = [a mutableCopy];
    a2[NSParagraphStyleAttributeName] = ps;
    [hint drawInRect:NSMakeRect(NSMinX(pill) + 18, NSMinY(pill) + 10, sz.width, sz.height) withAttributes:a2];
}

- (void)mouseMoved:(NSEvent *)e { [self updateHot:e]; }
- (void)mouseDown:(NSEvent *)e {
    [self updateHot:e];
    pick_finish(g_pick_hot);
}
- (void)keyDown:(NSEvent *)e {
    if (e.keyCode == kVK_Escape) pick_finish(nil);
}
@end

static void pick_finish(RedframePickWindow *w) {
    for (NSWindow *win in g_pick_windows) [win orderOut:nil];
    g_pick_windows = nil;
    own_windows_back();
    g_pick_list = nil;
    g_pick_hot = nil;
    if (!w) { redframe_post(@"window-pick-cancel"); return; }
    NSString *name = [[w.name stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    redframe_post([NSString stringWithFormat:@"window-picked %u %@", w.wid, name]);
}

void redframe_pick_window(void) {
    if (g_pick_windows || g_area_windows) return;
    g_pick_list = pick_candidates();
    own_windows_aside();
    g_pick_windows = [NSMutableArray array];
    for (NSScreen *s in [NSScreen screens]) {
        RedframeAreaWindow *w = picker_window(s);
        w.acceptsMouseMovedEvents = YES;
        RedframePickView *v = [[RedframePickView alloc] initWithFrame:NSMakeRect(0, 0, s.frame.size.width, s.frame.size.height)];
        w.contentView = v;
        // Mouse moves reach only the key window; a tracking area on each screen's view gets them all.
        [v addTrackingArea:[[NSTrackingArea alloc] initWithRect:v.bounds
            options:NSTrackingMouseMoved | NSTrackingCursorUpdate | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:v userInfo:nil]];
        [g_pick_windows addObject:w];
    }
    picker_show(g_pick_windows);
    [[NSCursor pointingHandCursor] set];
    NSPoint m = [NSEvent mouseLocation];
    g_pick_hot = pick_at(NSMakePoint(m.x, primary_height() - m.y));
    for (NSWindow *w in g_pick_windows) [w.contentView setNeedsDisplay:YES];
}

// Closes the window picker without a pick (the shortcut pressed again).
void redframe_pick_window_cancel(void) {
    if (g_pick_windows) pick_finish(nil);
}

// ---------------------------------------------------------------------------------------------
// The recorded area: while an area recording runs, the rest of every screen is dimmed
// ---------------------------------------------------------------------------------------------
//
// Click-through windows just above normal windows (Redframe's recording controls and floating
// panels stay above them). Recordings leave out Redframe's windows, so the dim never shows in
// the video.

@interface RedframeDimView : NSView
@property(nonatomic) NSRect hole;  // window coordinates
@end

@implementation RedframeDimView
- (void)drawRect:(NSRect)dirty {
    [[NSColor clearColor] set];
    NSRectFillUsingOperation(self.bounds, NSCompositingOperationCopy);
    NSBezierPath *dim = [NSBezierPath bezierPathWithRect:self.bounds];
    BOOL here = NSIntersectsRect(self.hole, self.bounds);
    if (here) {
        [dim appendBezierPathWithRect:self.hole];
        dim.windingRule = NSWindingRuleEvenOdd;
    }
    [[NSColor colorWithWhite:0 alpha:0.4] setFill];
    [dim fill];
    if (here) {
        // A thin line just outside the area marks its edge.
        NSBezierPath *edge = [NSBezierPath bezierPathWithRect:NSInsetRect(self.hole, -1, -1)];
        edge.lineWidth = 1;
        [[NSColor colorWithWhite:1 alpha:0.55] setStroke];
        [edge stroke];
    }
}
@end

static NSMutableArray<NSWindow *> *g_dim_windows;

// `on` 1 dims everything outside the area (global top-left points); 0 removes the dim.
void redframe_area_dim(uint64_t on, double x, double y, double w, double h) {
    for (NSWindow *win in g_dim_windows) [win orderOut:nil];
    g_dim_windows = nil;
    if (!on || w < 1 || h < 1) return;
    g_dim_windows = [NSMutableArray array];
    NSRect area = NSMakeRect(x, primary_height() - y - h, w, h);
    for (NSScreen *s in [NSScreen screens]) {
        NSWindow *win = [[NSWindow alloc] initWithContentRect:s.frame styleMask:NSWindowStyleMaskBorderless
            backing:NSBackingStoreBuffered defer:NO];
        win.opaque = NO;
        win.backgroundColor = [NSColor clearColor];
        win.hasShadow = NO;
        win.ignoresMouseEvents = YES;
        win.releasedWhenClosed = NO;
        win.level = NSFloatingWindowLevel - 1;
        win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary
            | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
        RedframeDimView *v = [[RedframeDimView alloc] initWithFrame:NSMakeRect(0, 0, s.frame.size.width, s.frame.size.height)];
        v.hole = NSOffsetRect(area, -s.frame.origin.x, -s.frame.origin.y);
        win.contentView = v;
        [win orderFrontRegardless];
        [g_dim_windows addObject:win];
    }
}

// ---------------------------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------------------------

// Shows a file or folder in Finder.
void redframe_reveal(const uint8_t *p, size_t n) {
    NSURL *url = [NSURL fileURLWithPath:redframe_str(p, n)];
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
}

// Opens a file with its default app.
void redframe_open_file(const uint8_t *p, size_t n) {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:redframe_str(p, n)]];
}

// Brings Redframe to the front.
void redframe_activate(void) { [NSApp activateIgnoringOtherApps:YES]; }

// Hides or shows Redframe's Dock icon (used while recording a display, so the icon does not
// bounce in the video). 0 regular, 1 accessory.
void redframe_set_accessory(uint64_t on) {
    [NSApp setActivationPolicy:on ? NSApplicationActivationPolicyAccessory : NSApplicationActivationPolicyRegular];
}

// Seconds since boot on the host clock (the clock event times use).
double redframe_host_now(void) { return host_seconds(); }

// The global top-left point of the main screen's center and its size, for placing panels:
// writes x, y, w, h (points, AppKit coordinates) into `out`.
void redframe_main_screen(double *out, size_t n) {
    NSScreen *s = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    if (!s || n < 4) return;
    NSRect v = s.visibleFrame;
    out[0] = v.origin.x;
    out[1] = v.origin.y;
    out[2] = v.size.width;
    out[3] = v.size.height;
}

// The folder that holds every recording (~/Movies/Redframe), created if needed. The app was
// called Bloodshot, and Reel before that: the first time, the old library (~/Movies/Bloodshot, or
// else ~/Movies/Reel) is renamed to the new name, so recordings, screenshots and settings carry
// over. It is never merged into an existing folder.
static NSString *library_dir(void) {
    // Development only: REDFRAME_LIBRARY points the app at another library (no migration).
    const char *over = getenv("REDFRAME_LIBRARY");
    if (over && over[0]) {
        NSString *d = @(over);
        [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
        return d;
    }
    NSString *movies = NSSearchPathForDirectoriesInDomains(NSMoviesDirectory, NSUserDomainMask, YES).firstObject
        ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Movies"];
    NSString *dir = [movies stringByAppendingPathComponent:@"Redframe"];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in @[@"Bloodshot", @"Reel"]) {
        NSString *old = [movies stringByAppendingPathComponent:name];
        BOOL isdir = NO;
        if (![fm fileExistsAtPath:dir] && [fm fileExistsAtPath:old isDirectory:&isdir] && isdir) {
            [fm moveItemAtPath:old toPath:dir error:nil];
        }
    }
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

uint64_t redframe_library_dir(uint8_t *buf, size_t cap) { return redframe_copy_out(library_dir(), buf, cap); }

// Creates a new, empty recording folder named after the local time and returns its path.
uint64_t redframe_new_recording_dir(uint8_t *buf, size_t cap) {
    @autoreleasepool {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"yyyy-MM-dd 'at' HH.mm.ss";
    NSString *base = [library_dir() stringByAppendingPathComponent:[f stringFromDate:[NSDate date]]];
    NSString *dir = base;
    for (int i = 2; [[NSFileManager defaultManager] fileExistsAtPath:dir]; i++) dir = [NSString stringWithFormat:@"%@ %d", base, i];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return redframe_copy_out(dir, buf, cap);
    }
}

// ---------------------------------------------------------------------------------------------
// Dev self-test: posts mouse events into Redframe's own event queue (never system-wide).
// REDFRAME_CLICKS="x,y;x,y;..." in window points from the top left; REDFRAME_CLICK_MS spaces them out.
// ---------------------------------------------------------------------------------------------

static void post_mouse(NSWindow *w, NSEventType type, NSPoint top_left) {
    NSRect cr = [w contentRectForFrameRect:w.frame];
    NSPoint p = NSMakePoint(top_left.x, cr.size.height - top_left.y);
    NSEvent *e = [NSEvent mouseEventWithType:type location:p modifierFlags:0
        timestamp:[NSProcessInfo processInfo].systemUptime windowNumber:w.windowNumber context:nil
        eventNumber:0 clickCount:1 pressure:(type == NSEventTypeLeftMouseDown ? 1.0 : 0.0)];
    [NSApp postEvent:e atStart:NO];
}

void redframe_selftest(void) {
    const char *spec = getenv("REDFRAME_CLICKS");
    if (!spec) return;
    const char *ms = getenv("REDFRAME_CLICK_MS");
    double gap = (ms ? atof(ms) : 400.0) / 1000.0;
    NSArray *pts = [[NSString stringWithUTF8String:spec] componentsSeparatedByString:@";"];
    double t = getenv("REDFRAME_CLICK_START") ? atof(getenv("REDFRAME_CLICK_START")) : 2.0;
    for (NSString *ps in pts) {
        NSArray *xy = [ps componentsSeparatedByString:@","];
        if (xy.count != 2) continue;
        NSPoint p = NSMakePoint([xy[0] doubleValue], [xy[1] doubleValue]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSWindow *w = nil;
            for (NSWindow *c in NSApp.windows) if ([c.title isEqualToString:@"Redframe"]) w = c;
            if (!w) { fprintf(stderr, "selftest: no window\n"); return; }
            fprintf(stderr, "selftest: click %.0f,%.0f\n", p.x, p.y);
            post_mouse(w, NSEventTypeMouseMoved, p);
            post_mouse(w, NSEventTypeLeftMouseDown, p);
            const char *jit = getenv("REDFRAME_CLICK_JITTER");
            double j = jit ? atof(jit) : 0.0;
            double hold = getenv("REDFRAME_CLICK_HOLD") ? atof(getenv("REDFRAME_CLICK_HOLD")) / 1000.0 : 0.0;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * 0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (j > 0) post_mouse(w, NSEventTypeLeftMouseDragged, NSMakePoint(p.x + j, p.y + j));
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * 0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    post_mouse(w, NSEventTypeLeftMouseUp, NSMakePoint(p.x + j, p.y + j));
                });
            });
        });
        t += gap;
    }
}

void redframe_log(const uint8_t *p, size_t n) { fprintf(stderr, "%.*s\n", (int)n, (const char *)p); }

// The recording controls are a rounded pill in a borderless panel. macOS gives such a panel a
// rectangular shadow and rim (it cannot read the rounded shape from Metal content), so turn the
// window shadow off and clip the window to the pill's corners. Returns 1 once the panel exists.
uint64_t redframe_style_panel(const uint8_t *tp, size_t tn, double radius) {
    NSString *title = redframe_str(tp, tn);
    for (NSWindow *w in NSApp.windows) {
        if (![w.title isEqualToString:title]) continue;
        w.hasShadow = NO;
        w.opaque = NO;
        w.backgroundColor = [NSColor clearColor];
        NSView *root = w.contentView;
        root.wantsLayer = YES;
        root.layer.cornerRadius = radius;
        root.layer.masksToBounds = YES;
        return 1;
    }
    return 0;
}

// ---------------------------------------------------------------------------------------------
// Tooltips: standard AppKit tooltip rects on the window's drawing view.
// `spec` has one line per tip: "x y w h<TAB>text", in points from the window's top left.
// ---------------------------------------------------------------------------------------------

static NSMutableDictionary<NSString *, NSMutableArray *> *g_tip_texts;

static NSView *drawing_view(NSView *v) {
    Class metal = NSClassFromString(@"UiMetalView");
    if (metal && [v isKindOfClass:metal]) return v;
    for (NSView *c in v.subviews) {
        NSView *f = drawing_view(c);
        if (f) return f;
    }
    return nil;
}

void redframe_set_tooltips(const uint8_t *tp, size_t tn, const uint8_t *sp, size_t sn) {
    @autoreleasepool {
    NSString *title = redframe_str(tp, tn);
    NSString *spec = redframe_str(sp, sn);
    NSWindow *win = nil;
    for (NSWindow *w in NSApp.windows) if ([w.title isEqualToString:title]) win = w;
    if (!win) return;
    NSView *view = drawing_view(win.contentView) ?: win.contentView;
    [view removeAllToolTips];
    if (!g_tip_texts) g_tip_texts = [NSMutableDictionary dictionary];
    // AppKit does not retain the owner, so keep the strings alive until the next update.
    NSMutableArray *keep = [NSMutableArray array];
    g_tip_texts[title] = keep;
    for (NSString *line in [spec componentsSeparatedByString:@"\n"]) {
        NSArray *parts = [line componentsSeparatedByString:@"\t"];
        if (parts.count != 2) continue;
        NSArray *n = [parts[0] componentsSeparatedByString:@" "];
        if (n.count != 4) continue;
        NSRect r = NSMakeRect([n[0] doubleValue], [n[1] doubleValue], [n[2] doubleValue], [n[3] doubleValue]);
        // Rects arrive in window points from the top left; map them into the view.
        NSPoint top_left = NSMakePoint(r.origin.x, win.contentView.bounds.size.height - r.origin.y);
        NSPoint in_view = [view convertPoint:top_left fromView:nil];
        if (view.isFlipped) r.origin = in_view;
        else r.origin = NSMakePoint(in_view.x, in_view.y - r.size.height);
        NSString *text = [parts[1] copy];
        [keep addObject:text];
        [view addToolTipRect:r owner:text userData:NULL];
    }
    }
}
