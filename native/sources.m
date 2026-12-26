// Helpers for Home's source list: app icons, a small live preview of the selected display or
// window, and a notice when Redframe becomes the active app.
//
// Icons and preview frames are BGRA CVPixelBuffers backed by IOSurfaces. Blood binds them to
// external image slots of the Home window (`Window.bind_external`), the same way as library
// thumbnails. A bound slot retains its buffer, so native code may drop its own reference later.
#if !__has_feature(objc_arc)
#error "Redframe's native code requires ARC"
#endif
#import "redframe.h"
#import <Cocoa/Cocoa.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

static NSDictionary *pixel_buffer_attrs(void) {
    return @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES};
}

// ---------------------------------------------------------------------------------------------
// App icons
// ---------------------------------------------------------------------------------------------

// Icons by "bundle|name|px". A failed lookup stores NSNull, so it is not tried again.
static NSMutableDictionary<NSString *, id> *g_icons;
static const NSUInteger REDFRAME_ICON_MAX = 256;

// An app bundle with this display name: a running app first, then the usual folders.
static NSString *app_path_named(NSString *name) {
    for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications) {
        if ([a.localizedName isEqualToString:name] && a.bundleURL) return a.bundleURL.path;
    }
    NSArray<NSString *> *dirs = @[@"/Applications", @"/System/Applications", @"/System/Applications/Utilities",
        @"/Applications/Utilities", [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"],
        @"/System/Library/CoreServices"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *d in dirs) {
        NSString *p = [d stringByAppendingPathComponent:[name stringByAppendingString:@".app"]];
        if ([fm fileExistsAtPath:p]) return p;
    }
    return nil;
}

static NSImage *app_icon_image(NSString *bundle, NSString *name) {
    NSWorkspace *ws = NSWorkspace.sharedWorkspace;
    if (bundle.length) {
        NSURL *u = [ws URLForApplicationWithBundleIdentifier:bundle];
        if (u) return [ws iconForFile:u.path];
        for (NSRunningApplication *a in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle]) {
            if (a.icon) return a.icon;
        }
    }
    if (name.length) {
        NSString *p = app_path_named(name);
        if (p) return [ws iconForFile:p];
    }
    return nil;
}

// Draws `img` into a new `px` x `px` BGRA pixel buffer (premultiplied alpha). Retained (+1).
static CVPixelBufferRef icon_pixels(NSImage *img, size_t px) CF_RETURNS_RETAINED {
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(NULL, px, px, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)pixel_buffer_attrs(), &pb);
    if (!pb) return NULL;
    CVPixelBufferLockBaseAddress(pb, 0);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t row = CVPixelBufferGetBytesPerRow(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = base ? CGBitmapContextCreate(base, px, px, 8, row, cs,
        (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little) : NULL;
    CGColorSpaceRelease(cs);
    BOOL ok = c != NULL;
    if (c) {
        CGContextClearRect(c, CGRectMake(0, 0, px, px));
        CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
        NSGraphicsContext *g = [NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = g;
        [img drawInRect:NSMakeRect(0, 0, px, px) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        [NSGraphicsContext restoreGraphicsState];
        CGContextRelease(c);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    if (!ok) { CVPixelBufferRelease(pb); return NULL; }
    return pb;
}

// The icon of the app with bundle id `bundle` (or, without one, the app named `name`) as a
// BGRA CVPixelBufferRef of `px` x `px` pixels with premultiplied alpha. Cached; Redframe keeps
// it alive. 0 when no such app is found.
uint64_t redframe_app_icon(const uint8_t *bp, size_t bn, const uint8_t *np, size_t nn, uint64_t px) {
    @autoreleasepool {
    if (px == 0 || px > 512) return 0;
    NSString *bundle = redframe_str(bp, bn), *name = redframe_str(np, nn);
    if (!bundle.length && !name.length) return 0;
    NSString *key = [NSString stringWithFormat:@"%@|%@|%llu", bundle, name, px];
    if (!g_icons) g_icons = [NSMutableDictionary dictionary];
    id known = g_icons[key];
    if (known == [NSNull null]) return 0;
    if (known) return (uint64_t)(uintptr_t)(__bridge void *)known;
    if (g_icons.count >= REDFRAME_ICON_MAX) [g_icons removeAllObjects];
    NSImage *img = app_icon_image(bundle, name);
    CVPixelBufferRef pb = img ? icon_pixels(img, (size_t)px) : NULL;
    if (!pb) { g_icons[key] = [NSNull null]; return 0; }
    id obj = (__bridge_transfer id)pb;
    g_icons[key] = obj;
    return (uint64_t)(uintptr_t)(__bridge void *)obj;
    }
}

// ---------------------------------------------------------------------------------------------
// Live preview of the selected source
// ---------------------------------------------------------------------------------------------

static CVPixelBufferRef g_peek;          // the latest preview frame (retained), main thread
static BOOL g_peek_busy;                 // a grab is running
static double g_peek_started;            // when it started (a lost callback frees the slot)
static uint64_t g_peek_token;
static SCShareableContent *g_peek_content API_AVAILABLE(macos(14.0));
static double g_peek_content_at;

static double now_seconds(void) { return CFAbsoluteTimeGetCurrent(); }

// Finds the source in `content`: kind 0 a display, 1 a window. Fills `frame`.
static id peek_find(SCShareableContent *content, uint64_t kind, uint64_t sid, CGRect *frame) {
    if (kind == 1) {
        for (SCWindow *w in content.windows) if (w.windowID == sid) { *frame = w.frame; return w; }
    } else {
        for (SCDisplay *d in content.displays) if (d.displayID == sid) { *frame = d.frame; return d; }
    }
    return nil;
}

static void peek_finish(uint64_t token, CVPixelBufferRef pb, uint64_t kind, uint64_t sid) {
    // Runs on the main queue. `pb` is retained (+1) or NULL.
    if (token != g_peek_token) { if (pb) CVPixelBufferRelease(pb); return; }
    g_peek_busy = NO;
    if (!pb) return;
    if (g_peek) CVPixelBufferRelease(g_peek);
    g_peek = pb;
    redframe_post([NSString stringWithFormat:@"source-preview %llu %llu", kind, sid]);
}

static void peek_capture(SCShareableContent *content, uint64_t token, uint64_t kind, uint64_t sid, uint64_t max_w, uint64_t max_h) API_AVAILABLE(macos(14.0)) {
    CGRect frame = CGRectZero;
    id src = peek_find(content, kind, sid, &frame);
    if (!src || frame.size.width < 1 || frame.size.height < 1) { peek_finish(token, NULL, kind, sid); return; }
    SCContentFilter *filter = nil;
    SCStreamConfiguration *sc = [[SCStreamConfiguration alloc] init];
    if (kind == 1) {
        filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:(SCWindow *)src];
        sc.ignoreShadowsSingleWindow = YES;
    } else {
        // Like a recording: Redframe's own windows are not in the picture.
        pid_t me = getpid();
        NSMutableArray *mine = [NSMutableArray array];
        for (SCRunningApplication *a in content.applications) if (a.processID == me) [mine addObject:a];
        filter = [[SCContentFilter alloc] initWithDisplay:(SCDisplay *)src excludingApplications:mine exceptingWindows:@[]];
    }
    double k = MIN((double)max_w / frame.size.width, (double)max_h / frame.size.height);
    sc.width = MAX((size_t)2, (size_t)llround(frame.size.width * k));
    sc.height = MAX((size_t)2, (size_t)llround(frame.size.height * k));
    sc.pixelFormat = kCVPixelFormatType_32BGRA;
    sc.colorSpaceName = kCGColorSpaceSRGB;
    sc.showsCursor = NO;
    sc.scalesToFit = YES;
    [SCScreenshotManager captureSampleBufferWithFilter:filter configuration:sc completionHandler:^(CMSampleBufferRef sb, NSError *err) {
        CVPixelBufferRef pb = sb ? CMSampleBufferGetImageBuffer(sb) : NULL;
        if (pb) CVPixelBufferRetain(pb);
        dispatch_async(dispatch_get_main_queue(), ^{ peek_finish(token, pb, kind, sid); });
    }];
}

// Starts grabbing a small picture of a display (`kind` 0) or a window (`kind` 1), fitted inside
// `max_w` x `max_h` pixels, off the main thread. Posts `source-preview KIND ID` when
// `redframe_source_preview_image` has it. Returns 0 when it did not start (one is running, no
// permission, macOS older than 14).
uint64_t redframe_source_preview_start(uint64_t kind, uint64_t sid, uint64_t max_w, uint64_t max_h) {
    if (@available(macOS 14.0, *)) {
        if (max_w < 2 || max_h < 2 || max_w > 2048 || max_h > 2048 || sid == 0) return 0;
        if (g_peek_busy && now_seconds() - g_peek_started < 5.0) return 0;
        if (!CGPreflightScreenCaptureAccess()) return 0;
        uint64_t token = ++g_peek_token;
        g_peek_busy = YES;
        g_peek_started = now_seconds();
        // The source list is fetched again every few seconds, or when the source is not in it.
        SCShareableContent *cached = g_peek_content;
        if (cached && now_seconds() - g_peek_content_at < 5.0) {
            CGRect f;
            if (peek_find(cached, kind, sid, &f)) {
                peek_capture(cached, token, kind, sid, max_w, max_h);
                return 1;
            }
        }
        [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
            completionHandler:^(SCShareableContent *content, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (token != g_peek_token) return;
                if (!content) { peek_finish(token, NULL, kind, sid); return; }
                g_peek_content = content;
                g_peek_content_at = now_seconds();
                peek_capture(content, token, kind, sid, max_w, max_h);
            });
        }];
        return 1;
    }
    return 0;
}

// The latest preview frame as a CVPixelBufferRef (0 = none yet). Valid until the next frame
// arrives; bind it right away.
uint64_t redframe_source_preview_image(void) { return (uint64_t)(uintptr_t)g_peek; }

// ---------------------------------------------------------------------------------------------
// Window and app state
// ---------------------------------------------------------------------------------------------

// 1 when a window titled `title` is on screen and not covered completely.
uint64_t redframe_window_visible(const uint8_t *tp, size_t tn) {
    NSString *title = redframe_str(tp, tn);
    for (NSWindow *w in NSApp.windows) {
        if (![w.title isEqualToString:title]) continue;
        if (w.isVisible && !w.isMiniaturized && (w.occlusionState & NSWindowOcclusionStateVisible)) return 1;
    }
    return 0;
}

// Posts `app-active` each time Redframe becomes the active app, and `app-inactive` each time
// another app does. Call once.
void redframe_watch_active(void) {
    static id observer, resign;
    if (observer || resign) return;
    observer = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { redframe_post(@"app-active"); }];
    resign = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidResignActiveNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { redframe_post(@"app-inactive"); }];
}
