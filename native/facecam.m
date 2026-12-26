// The facecam: the camera list and permission, the camera capture session shared by the live
// bubble and the recorder, and the live bubble window.
//
// One AVCaptureSession serves both users. It runs while the bubble is shown or a recording
// takes camera frames, and stops when neither does. The bubble shows the session through a
// mirrored preview layer (a self view). The recorder gets the unmirrored frames through a sink
// block (see `facecam_attach` below), so camera.mov is not mirrored; the editor mirrors it.
#if !__has_feature(objc_arc)
#error "Redframe's native code requires ARC"
#endif
#import "redframe.h"
#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#include <os/lock.h>

// Receives each camera frame on the camera's output queue, with its presentation time
// converted to the host clock (the clock of ScreenCaptureKit's timestamps).
typedef void (^RedframeCameraSink)(CMSampleBufferRef sb, CMTime hostPTS);

// Internal to the native layer (capture.m declares them). The names have no `redframe_` prefix,
// so Blood does not bind them.
uint64_t facecam_attach(NSString *uid, RedframeCameraSink sink, NSString **name, NSString **err);
void facecam_detach(uint64_t token);

// ---------------------------------------------------------------------------------------------
// Permission and the camera list
// ---------------------------------------------------------------------------------------------

// Camera permission: 0 not asked yet, 1 denied, 2 allowed (like `redframe_mic_access`). With
// `request` and not asked yet, shows the prompt and posts `camera-access 0|1` when the user
// answers.
uint64_t redframe_camera_access(uint64_t request) {
    AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (st == AVAuthorizationStatusAuthorized) return 2;
    if (st == AVAuthorizationStatusDenied || st == AVAuthorizationStatusRestricted) return 1;
    if (request) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            redframe_post([NSString stringWithFormat:@"camera-access %d", granted ? 1 : 0]);
        }];
    }
    return 0;
}

static BOOL camera_allowed(void) {
    return [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] == AVAuthorizationStatusAuthorized;
}

// Built-in, external and Continuity cameras. Desk View is left out: it is a crop of the
// iPhone's ultra wide camera that points at the desk, not at the face.
static NSArray<AVCaptureDevice *> *camera_devices(void) {
    NSMutableArray<AVCaptureDeviceType> *types = [NSMutableArray arrayWithObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];
    if (@available(macOS 14.0, *)) {
        [types addObject:AVCaptureDeviceTypeExternal];
        [types addObject:AVCaptureDeviceTypeContinuityCamera];
    }
    AVCaptureDeviceDiscoverySession *ds = [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types
        mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionUnspecified];
    return ds.devices;
}

// The device for `uid`. An empty id or "default" picks the system's default camera.
static AVCaptureDevice *camera_device(NSString *uid) {
    if (!uid.length || [uid isEqualToString:@"default"]) return [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    return [AVCaptureDevice deviceWithUniqueID:uid];
}

static BOOL g_post_camera_changes;
static void watch_devices(void);

// The cameras as JSON: [{"id": "...", "name": "..."}, ...]. The id goes to
// `redframe_camera_bubble` and to the record config's "camera" key. Returns the full length (call
// again with a bigger buffer if it exceeds `cap`). The first call also starts posting
// `cameras-changed` each time a camera connects or disconnects.
uint64_t redframe_cameras_json(uint8_t *buf, size_t cap) {
    @autoreleasepool {
    g_post_camera_changes = YES;
    watch_devices();
    NSMutableArray *list = [NSMutableArray array];
    for (AVCaptureDevice *d in camera_devices()) {
        [list addObject:@{@"id": d.uniqueID ?: @"", @"name": d.localizedName ?: @"Camera"}];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:list options:0 error:nil];
    NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"[]";
    return redframe_copy_out(json, buf, cap);
    }
}

// ---------------------------------------------------------------------------------------------
// The shared camera session
// ---------------------------------------------------------------------------------------------

// The device format closest to 1080p that can run at 30 fps, or nil.
static AVCaptureDeviceFormat *best_format(AVCaptureDevice *dev) {
    AVCaptureDeviceFormat *best = nil;
    double bestScore = 1e18;
    for (AVCaptureDeviceFormat *f in dev.formats) {
        BOOL can30 = NO;
        for (AVFrameRateRange *r in f.videoSupportedFrameRateRanges) {
            if (r.minFrameRate <= 30.01 && r.maxFrameRate >= 29.99) can30 = YES;
        }
        if (!can30) continue;
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(f.formatDescription);
        if (d.width <= 0 || d.height <= 0) continue;
        // Distance in pixel count on a log scale, so 720p and 4K are both "one step" away.
        double score = fabs(log((double)d.width * d.height / (1920.0 * 1080.0)));
        // Same size: prefer the camera's native 4:2:0 format (no conversion before encoding).
        FourCharCode sub = CMFormatDescriptionGetMediaSubType(f.formatDescription);
        if (sub != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) score += 1e-3;
        if (score < bestScore) { bestScore = score; best = f; }
    }
    return best;
}

// The frame duration nearest to 1/30 s that `f` supports.
static CMTime frame_duration_30(AVCaptureDeviceFormat *f) {
    for (AVFrameRateRange *r in f.videoSupportedFrameRateRanges) {
        if (r.minFrameRate <= 30.0 && r.maxFrameRate >= 30.0) return CMTimeMake(1, 30);
    }
    for (AVFrameRateRange *r in f.videoSupportedFrameRateRanges) {
        if (r.minFrameRate <= 30.01 && r.maxFrameRate >= 29.99) return r.maxFrameRate < 30.0 ? r.minFrameDuration : r.maxFrameDuration;
    }
    return kCMTimeInvalid;
}

@interface RedframeCamera : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property(nonatomic, strong) AVCaptureSession *session;
@property(nonatomic, strong) AVCaptureVideoDataOutput *output;
@property(nonatomic, strong) AVCaptureVideoPreviewLayer *preview;
@property(nonatomic, strong) dispatch_queue_t sessionQ, outputQ;
- (void)apply:(BOOL)force;
@end

static RedframeCamera *g_cam;
static void *const OUTPUT_QUEUE_KEY = (void *)&OUTPUT_QUEUE_KEY;

@implementation RedframeCamera {
@public
    // Who wants the camera (main thread only). `_recID` is nil when no recording uses it.
    BOOL _bubbleOn;
    NSString *_bubbleID;
    NSString *_recID;
    uint64_t _recToken, _nextToken;
    // What `apply` last sent to the session queue (main thread only).
    NSString *_lastKey;
    NSString *_lastUID;
    // The recorder's sink, read on the output queue.
    os_unfair_lock _lock;
    RedframeCameraSink _sink;
    uint64_t _sinkToken;
    // The configured device (session queue only).
    NSString *_activeUID;
    AVCaptureDeviceInput *_input;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        // startRunning and stopRunning block, so the session changes on its own queue.
        _sessionQ = dispatch_queue_create("redframe.camera.session", DISPATCH_QUEUE_SERIAL);
        _outputQ = dispatch_queue_create("redframe.camera.frames", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_outputQ, OUTPUT_QUEUE_KEY, OUTPUT_QUEUE_KEY, NULL);
        _session = [[AVCaptureSession alloc] init];
        _output = [[AVCaptureVideoDataOutput alloc] init];
        _output.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)};
        _output.alwaysDiscardsLateVideoFrames = YES;
        [_output setSampleBufferDelegate:self queue:_outputQ];
        if ([_session canAddOutput:_output]) [_session addOutput:_output];
        _preview = [AVCaptureVideoPreviewLayer layerWithSession:_session];
        _preview.videoGravity = AVLayerVideoGravityResizeAspectFill;
        [[NSNotificationCenter defaultCenter] addObserverForName:AVCaptureSessionRuntimeErrorNotification
            object:_session queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            NSError *e = note.userInfo[AVCaptureSessionErrorKey];
            redframe_post([@"camera-error " stringByAppendingString:e.localizedDescription ?: @"The camera stopped."]);
        }];
    }
    return self;
}

// Sends the wanted state to the session queue. Repeating the same state does nothing, so the
// bubble can be updated often. The recording's camera wins over the bubble's.
- (void)apply:(BOOL)force {
    BOOL want = _bubbleOn || _recID != nil;
    NSString *uid = nil;
    NSString *key = @"<off>";
    if (want && !camera_allowed()) {
        key = @"<denied>";
    } else if (want) {
        uid = camera_device(_recID ?: _bubbleID).uniqueID;
        key = uid ?: @"<missing>";
    }
    if (!force && [key isEqualToString:_lastKey ?: @""]) return;
    _lastKey = key;
    _lastUID = uid;
    if ([key isEqualToString:@"<denied>"]) redframe_post(@"camera-error Redframe has no camera access.");
    if ([key isEqualToString:@"<missing>"]) redframe_post(@"camera-error The camera is not connected.");
    dispatch_async(self.sessionQ, ^{ [self runDevice:uid]; });
}

// Session queue: runs the session on `uid`, or stops it when `uid` is nil.
- (void)runDevice:(NSString *)uid {
    if (!uid) {
        if (self.session.isRunning) [self.session stopRunning];
        return;
    }
    // A camera that was unplugged and plugged back keeps its id but needs a new input.
    if (![uid isEqualToString:_activeUID ?: @""] || !_input.device.isConnected) {
        if (![self configure:uid]) return;
    }
    if (!self.session.isRunning) [self.session startRunning];
}

// Session queue: makes `uid` the session's only input, at the format closest to 1080p30.
- (BOOL)configure:(NSString *)uid {
    _activeUID = nil;
    AVCaptureDevice *dev = [AVCaptureDevice deviceWithUniqueID:uid];
    NSError *e = nil;
    AVCaptureDeviceInput *input = dev ? [AVCaptureDeviceInput deviceInputWithDevice:dev error:&e] : nil;
    [self.session beginConfiguration];
    for (AVCaptureInput *old in self.session.inputs) [self.session removeInput:old];
    _input = nil;
    if (!input || ![self.session canAddInput:input]) {
        [self.session commitConfiguration];
        redframe_post([@"camera-error " stringByAppendingString:e.localizedDescription ?: @"Redframe cannot open the camera."]);
        return NO;
    }
    [self.session addInput:input];
    _input = input;
    if (![self setFormatOf:dev] && [self.session canSetSessionPreset:AVCaptureSessionPresetHigh]) {
        self.session.sessionPreset = AVCaptureSessionPresetHigh;
    }
    [self.session commitConfiguration];
    [self setMirroring];
    _activeUID = uid;
    return YES;
}

// Session queue: picks the 1080p30 format. NO when the camera has no format that runs at 30 fps.
- (BOOL)setFormatOf:(AVCaptureDevice *)dev {
    AVCaptureDeviceFormat *f = best_format(dev);
    CMTime frame = f ? frame_duration_30(f) : kCMTimeInvalid;
    if (!f || !CMTIME_IS_VALID(frame) || ![dev lockForConfiguration:nil]) return NO;
    BOOL ok = YES;
    @try {
        dev.activeFormat = f;
        dev.activeVideoMinFrameDuration = frame;
        dev.activeVideoMaxFrameDuration = frame;
    } @catch (NSException *ex) {
        // A camera that rejects the frame rate still runs at its default rate.
        ok = NO;
    }
    [dev unlockForConfiguration];
    return ok;
}

// The preview is a self view, so it is mirrored. The recorded frames are not.
- (void)setMirroring {
    AVCaptureConnection *pc = self.preview.connection;
    if (pc.isVideoMirroringSupported) {
        pc.automaticallyAdjustsVideoMirroring = NO;
        pc.videoMirrored = YES;
    }
    AVCaptureConnection *oc = [self.output connectionWithMediaType:AVMediaTypeVideo];
    if (oc.isVideoMirroringSupported) {
        oc.automaticallyAdjustsVideoMirroring = NO;
        oc.videoMirrored = NO;
    }
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)c {
    os_unfair_lock_lock(&_lock);
    RedframeCameraSink sink = _sink;
    os_unfair_lock_unlock(&_lock);
    if (!sink || !CMSampleBufferIsValid(sb)) return;
    // Camera times are on the session's clock; the screen's are on the host clock.
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    CMClockRef clock = self.session.synchronizationClock;
    CMTime host = clock ? CMSyncConvertTime(pts, clock, CMClockGetHostTimeClock()) : pts;
    sink(sb, host);
}

// A device came or went: tell Blood, and reopen or switch the camera if it is in use.
- (void)deviceChanged:(AVCaptureDevice *)dev connected:(BOOL)connected {
    BOOL inUse = _lastUID != nil && [dev.uniqueID isEqualToString:_lastUID];
    if (!connected && inUse) redframe_post(@"camera-error The camera disconnected.");
    if (_bubbleOn || _recID) [self apply:YES];
}
@end

static RedframeCamera *camera_shared(void) {
    if (!g_cam) g_cam = [[RedframeCamera alloc] init];
    return g_cam;
}

static void watch_devices(void) {
    static id connected, disconnected;
    if (connected || disconnected) return;
    void (^changed)(NSNotification *, BOOL) = ^(NSNotification *note, BOOL on) {
        AVCaptureDevice *dev = note.object;
        if (![dev hasMediaType:AVMediaTypeVideo]) return;
        if (g_post_camera_changes) redframe_post(@"cameras-changed");
        [g_cam deviceChanged:dev connected:on];
    };
    connected = [[NSNotificationCenter defaultCenter] addObserverForName:AVCaptureDeviceWasConnectedNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) { changed(note, YES); }];
    disconnected = [[NSNotificationCenter defaultCenter] addObserverForName:AVCaptureDeviceWasDisconnectedNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) { changed(note, NO); }];
}

// Main thread. Sends the camera's frames to `sink` until `facecam_detach(token)`, starting the
// session on `uid` ("" or "default": the default camera) if needed. Returns the token, with
// the camera's name in `*name`. Returns 0 with the reason in `*err` when the camera cannot be
// used (no permission, not connected); this never shows the permission prompt.
uint64_t facecam_attach(NSString *uid, RedframeCameraSink sink, NSString **name, NSString **err) {
    if (!camera_allowed()) { *err = @"Redframe has no camera access, so the camera was not recorded."; return 0; }
    AVCaptureDevice *dev = camera_device(uid);
    if (!dev) { *err = @"The camera is not connected, so it was not recorded."; return 0; }
    watch_devices();
    RedframeCamera *c = camera_shared();
    uint64_t token = ++c->_nextToken;
    os_unfair_lock_lock(&c->_lock);
    c->_sink = [sink copy];
    c->_sinkToken = token;
    os_unfair_lock_unlock(&c->_lock);
    c->_recID = dev.uniqueID;
    c->_recToken = token;
    [c apply:NO];
    *name = dev.localizedName ?: @"Camera";
    return token;
}

// Any thread except the camera's output queue. Stops sending frames to the sink of `token`.
// When it returns, no frame is in the sink, so the recorder can close its writer. The session
// keeps running if the bubble still shows it.
void facecam_detach(uint64_t token) {
    RedframeCamera *c = g_cam;
    if (!c || !token) return;
    os_unfair_lock_lock(&c->_lock);
    BOOL mine = c->_sinkToken == token;
    if (mine) { c->_sink = nil; c->_sinkToken = 0; }
    os_unfair_lock_unlock(&c->_lock);
    if (!mine) return;
    if (!dispatch_get_specific(OUTPUT_QUEUE_KEY)) dispatch_sync(c.outputQ, ^{});
    dispatch_async(dispatch_get_main_queue(), ^{
        if (c->_recToken != token) return;
        c->_recID = nil;
        c->_recToken = 0;
        [c apply:NO];
    });
}

// ---------------------------------------------------------------------------------------------
// The live bubble
// ---------------------------------------------------------------------------------------------

// The room around the bubble for its shadow, and the gap between the bubble and the screen edge.
static const CGFloat BUBBLE_PAD = 20;
static const CGFloat BUBBLE_MARGIN = 24;

// The bubble's size in points for `shape` (0 circle, 1 rounded square, 2 rounded 4:3) and height.
static NSSize bubble_size(uint64_t shape, double height) {
    return shape == 2 ? NSMakeSize(round(height * 4 / 3), height) : NSMakeSize(height, height);
}

static CGFloat bubble_radius(uint64_t shape, NSSize sz) {
    if (shape == 0) return sz.height / 2;
    return round(sz.height * (shape == 1 ? 0.22 : 0.12));
}

// Never key, main or activating: clicking the bubble leaves the user's app in front.
@interface RedframeBubblePanel : NSPanel
@end

@implementation RedframeBubblePanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// Draws the shadow, the clipped camera image and the border, and moves the window on drag.
@interface RedframeBubbleView : NSView
@property(nonatomic) uint64_t shape;
@property(nonatomic, strong) CALayer *shadowLayer, *clipLayer;
@end

static void bubble_snap(void);

@implementation RedframeBubbleView {
    NSPoint _downMouse, _downOrigin;
    BOOL _moved;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = [NSColor clearColor].CGColor;
        _shadowLayer = [CALayer layer];
        _shadowLayer.shadowColor = [NSColor blackColor].CGColor;
        _shadowLayer.shadowOpacity = 0.38;
        _shadowLayer.shadowRadius = 12;
        _shadowLayer.shadowOffset = CGSizeMake(0, -4);
        _clipLayer = [CALayer layer];
        _clipLayer.masksToBounds = YES;
        _clipLayer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:1].CGColor;
        // A layer's border is drawn above its sublayers, so it stays on top of the video.
        _clipLayer.borderWidth = 1;
        _clipLayer.borderColor = [NSColor colorWithWhite:1 alpha:0.35].CGColor;
        [self.layer addSublayer:_shadowLayer];
        [self.layer addSublayer:_clipLayer];
    }
    return self;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (NSRect)bubbleRect { return NSInsetRect(self.bounds, BUBBLE_PAD, BUBBLE_PAD); }

// Clicks in the shadow margin are not the bubble's.
- (NSView *)hitTest:(NSPoint)p {
    NSPoint local = [self convertPoint:p fromView:self.superview];
    return NSPointInRect(local, [self bubbleRect]) ? self : nil;
}

- (void)layout {
    [super layout];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    NSRect r = [self bubbleRect];
    CGFloat radius = bubble_radius(self.shape, r.size);
    self.shadowLayer.frame = r;
    CGPathRef path = CGPathCreateWithRoundedRect(CGRectMake(0, 0, r.size.width, r.size.height), radius, radius, NULL);
    self.shadowLayer.shadowPath = path;
    CGPathRelease(path);
    self.clipLayer.frame = r;
    self.clipLayer.cornerRadius = radius;
    for (CALayer *l in self.clipLayer.sublayers) l.frame = self.clipLayer.bounds;
    [CATransaction commit];
}

- (void)mouseDown:(NSEvent *)e {
    _downMouse = [NSEvent mouseLocation];
    _downOrigin = self.window.frame.origin;
    _moved = NO;
}

- (void)mouseDragged:(NSEvent *)e {
    NSPoint m = [NSEvent mouseLocation];
    CGFloat dx = m.x - _downMouse.x, dy = m.y - _downMouse.y;
    if (!_moved && hypot(dx, dy) < 3) return;
    _moved = YES;
    [self.window setFrameOrigin:NSMakePoint(_downOrigin.x + dx, _downOrigin.y + dy)];
}

- (void)mouseUp:(NSEvent *)e {
    if (_moved) bubble_snap();
    _moved = NO;
}
@end

static RedframeBubblePanel *g_bubble;
static RedframeBubbleView *g_bubble_view;
static uint64_t g_bubble_shape = UINT64_MAX, g_bubble_corner = UINT64_MAX;
static double g_bubble_height;
// The screen the user last dragged the bubble to (0: the main screen).
static CGDirectDisplayID g_bubble_screen;

static CGDirectDisplayID display_of(NSScreen *s) {
    return (CGDirectDisplayID)[s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

static NSScreen *bubble_screen(void) {
    for (NSScreen *s in [NSScreen screens]) if (g_bubble_screen && display_of(s) == g_bubble_screen) return s;
    return [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
}

// The window frame (bubble plus shadow margin) for `corner` (0 top left, 1 top right,
// 2 bottom left, 3 bottom right) of `screen`'s visible area.
static NSRect bubble_frame(NSScreen *screen, uint64_t corner, NSSize sz) {
    NSRect v = screen.visibleFrame;
    CGFloat x = corner % 2 == 0 ? NSMinX(v) + BUBBLE_MARGIN : NSMaxX(v) - BUBBLE_MARGIN - sz.width;
    CGFloat y = corner < 2 ? NSMaxY(v) - BUBBLE_MARGIN - sz.height : NSMinY(v) + BUBBLE_MARGIN;
    return NSInsetRect(NSMakeRect(x, y, sz.width, sz.height), -BUBBLE_PAD, -BUBBLE_PAD);
}

static void bubble_place(void) {
    NSSize sz = bubble_size(g_bubble_shape, g_bubble_height);
    [g_bubble setFrame:bubble_frame(bubble_screen(), g_bubble_corner, sz) display:YES];
}

// After a drag: glide to the nearest corner of the screen under the bubble's center.
static void bubble_snap(void) {
    NSRect f = g_bubble.frame;
    NSPoint c = NSMakePoint(NSMidX(f), NSMidY(f));
    NSScreen *screen = nil;
    for (NSScreen *s in [NSScreen screens]) if (NSPointInRect(c, s.frame)) screen = s;
    if (!screen) screen = bubble_screen();
    NSRect v = screen.visibleFrame;
    uint64_t corner = (c.y >= NSMidY(v) ? 0 : 2) + (c.x >= NSMidX(v) ? 1 : 0);
    g_bubble_screen = display_of(screen);
    g_bubble_corner = corner;
    NSRect target = bubble_frame(screen, corner, bubble_size(g_bubble_shape, g_bubble_height));
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.2;
        ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [[g_bubble animator] setFrame:target display:YES];
    } completionHandler:nil];
    redframe_post([NSString stringWithFormat:@"camera-corner %llu", corner]);
}

static void bubble_create(void) {
    RedframeBubblePanel *w = [[RedframeBubblePanel alloc] initWithContentRect:NSMakeRect(0, 0, 200, 200)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    w.title = @"Redframe Camera";
    w.opaque = NO;
    w.backgroundColor = [NSColor clearColor];
    // The view draws a soft shadow; the window's own shadow would follow the square frame.
    w.hasShadow = NO;
    w.level = NSFloatingWindowLevel;
    w.floatingPanel = YES;
    w.becomesKeyOnlyIfNeeded = YES;
    w.hidesOnDeactivate = NO;
    w.releasedWhenClosed = NO;
    w.ignoresMouseEvents = NO;
    w.excludedFromWindowsMenu = YES;
    w.animationBehavior = NSWindowAnimationBehaviorNone;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary
        | NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenAuxiliary;
    RedframeBubbleView *v = [[RedframeBubbleView alloc] initWithFrame:NSMakeRect(0, 0, 200, 200)];
    v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    w.contentView = v;
    [v.clipLayer addSublayer:camera_shared().preview];
    g_bubble = w;
    g_bubble_view = v;
    // A display that is removed or rearranged must not strand the bubble off screen.
    [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidChangeScreenParametersNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (g_bubble.isVisible) bubble_place();
    }];
}

// Shows (`on` != 0) or hides the live camera bubble: a small floating window with the camera
// `id` (from `redframe_cameras_json`; "" or "default": the default camera), mirrored like a
// mirror. `shape`: 0 circle, 1 rounded square, 2 rounded 4:3 rectangle. `corner`: 0 top left,
// 1 top right, 2 bottom left, 3 bottom right of the main screen's visible area. `size`: the
// bubble's height in points. Repeating the same values is cheap. While a recording uses the
// camera, the bubble shows the recorded camera. The user can drag the bubble; it snaps to the
// nearest corner and posts `camera-corner N`. Posts `camera-error MESSAGE` when the camera is
// not allowed, missing or fails. The window title is "Redframe Camera". Main thread.
void redframe_camera_bubble(const uint8_t *id, size_t n, uint64_t on, uint64_t shape, uint64_t corner, double size) {
    @autoreleasepool {
    if (!on) {
        [g_bubble orderOut:nil];
        if (g_cam && g_cam->_bubbleOn) {
            g_cam->_bubbleOn = NO;
            [g_cam apply:NO];
        }
        return;
    }
    watch_devices();
    RedframeCamera *c = camera_shared();
    c->_bubbleOn = YES;
    c->_bubbleID = redframe_str(id, n);
    [c apply:NO];
    if (!g_bubble) bubble_create();
    if (shape > 2) shape = 0;
    if (corner > 3) corner = 3;
    double height = round(MIN(MAX(size, 60), 600));
    BOOL changed = shape != g_bubble_shape || corner != g_bubble_corner || height != g_bubble_height;
    if (changed || !g_bubble.isVisible) {
        g_bubble_shape = shape;
        g_bubble_corner = corner;
        g_bubble_height = height;
        g_bubble_view.shape = shape;
        bubble_place();
        g_bubble_view.needsLayout = YES;
    }
    if (!g_bubble.isVisible) [g_bubble orderFrontRegardless];
    }
}
