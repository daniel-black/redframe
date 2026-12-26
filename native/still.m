// Screenshots: one still frame of a display, a window or an area, saved as a library folder.
//
// A still folder holds `still.png` (full resolution, with alpha for window shots), `thumb.jpg`
// for the library, and `meta.json` with `"kind": "still"`. The look (background, padding...) is
// applied later by the compositor in render.m, exactly as for video frames.
#if !__has_feature(objc_arc)
#error "Bloodshot's native code requires ARC"
#endif
#import "reel.h"
#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static BOOL g_shooting;
static uint64_t g_shot_token;

// Finder's desktop icon windows sit below normal windows. The wallpaper window (desktop level)
// and normal Finder windows stay in the capture.
static BOOL is_desktop_icon_window(SCWindow *w) {
    SCRunningApplication *app = w.owningApplication;
    if (![app.bundleIdentifier isEqualToString:@"com.apple.finder"]) return NO;
    NSInteger layer = w.windowLayer;
    if (layer == kCGDesktopWindowLevel) return NO;
    return layer < kCGNormalWindowLevel || layer == kCGDesktopIconWindowLevel;
}

static void still_fail(NSString *dir, NSString *msg) {
    if (dir.length) [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
    g_shooting = NO;
    g_shot_token++;
    reel_post([NSString stringWithFormat:@"still-error %@", msg]);
}

// Writes `img` as PNG (with `scale` recorded as DPI, so it pastes at its point size).
static BOOL write_png(CGImageRef img, NSString *path, double scale) {
    CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
        (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    if (!d) return NO;
    NSDictionary *props = @{(id)kCGImagePropertyDPIWidth: @(72.0 * scale), (id)kCGImagePropertyDPIHeight: @(72.0 * scale)};
    CGImageDestinationAddImage(d, img, (__bridge CFDictionaryRef)props);
    BOOL ok = CGImageDestinationFinalize(d);
    CFRelease(d);
    return ok;
}

static void write_thumb(CGImageRef img, NSString *path) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    double k = MIN(1.0, 640.0 / MAX(w, h));
    size_t tw = MAX((size_t)1, (size_t)(w * k)), th = MAX((size_t)1, (size_t)(h * k));
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, tw, th, 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!c) return;
    // JPEG has no alpha: window shots get a dark backdrop like the library cards.
    CGContextSetRGBFillColor(c, 0.04, 0.04, 0.05, 1);
    CGContextFillRect(c, CGRectMake(0, 0, tw, th));
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
    CGContextDrawImage(c, CGRectMake(0, 0, tw, th), img);
    CGImageRef small = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    if (!small) return;
    CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
        (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
    if (d) {
        CGImageDestinationAddImage(d, small, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.8});
        CGImageDestinationFinalize(d);
        CFRelease(d);
    }
    CGImageRelease(small);
}

// The frontmost normal window of another app, from the window server's front-to-back list.
static CGWindowID front_window(void) {
    pid_t me = getpid();
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    CGWindowID found = 0;
    for (NSDictionary *w in (__bridge NSArray *)list) {
        if ([w[(id)kCGWindowLayer] intValue] != 0) continue;
        if ([w[(id)kCGWindowOwnerPID] intValue] == me) continue;
        if ([w[(id)kCGWindowAlpha] doubleValue] <= 0.01) continue;
        CGRect b;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &b)) continue;
        if (b.size.width < 80 || b.size.height < 60) continue;
        found = [w[(id)kCGWindowNumber] unsignedIntValue];
        break;
    }
    if (list) CFRelease(list);
    return found;
}

// The display under the mouse pointer, in global top-left points.
static CGPoint mouse_top_left(void) {
    NSPoint m = [NSEvent mouseLocation];
    CGFloat top = NSScreen.screens.firstObject.frame.size.height;
    return CGPointMake(m.x, top - m.y);
}

// The camera sound macOS plays for its own screenshots (loaded once, played from memory).
static void play_shutter(void) {
    static NSSound *snd;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        snd = [[NSSound alloc] initWithContentsOfFile:@"/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif" byReference:YES];
    });
    if (!snd) return;
    [snd stop];
    [snd play];
}

// A view that paints the flash: a red wash that is clear in the middle and deepest at the
// edges, with a bright red rim.
@interface ReelFlashView : NSView
@end

@implementation ReelFlashView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    CGContextRef c = NSGraphicsContext.currentContext.CGContext;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    // Bloodshot red (#FF3B30).
    CGFloat r = 1.0, g = 0.23, bl = 0.19;
    CGFloat comps[8] = {r, g, bl, 0.0, r, g, bl, 0.34};
    CGFloat locs[2] = {0.35, 1.0};
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
    CGPoint mid = CGPointMake(NSMidX(b), NSMidY(b));
    double rad = hypot(b.size.width, b.size.height) / 2;
    // Stretched to the shape of the area, so a wide area glows on all four sides alike.
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, mid.x, mid.y);
    CGContextScaleCTM(c, b.size.width / (2 * rad) * 1.42, b.size.height / (2 * rad) * 1.42);
    CGContextDrawRadialGradient(c, grad, CGPointZero, 0, CGPointZero, rad, kCGGradientDrawsAfterEndLocation);
    CGContextRestoreGState(c);
    CGGradientRelease(grad);
    CGColorSpaceRelease(cs);
    CGContextSetRGBStrokeColor(c, r, g, bl, 0.9);
    CGContextSetLineWidth(c, 4);
    CGContextStrokeRect(c, NSInsetRect(b, 2, 2));
}
@end

// A quick red flash over `region` (global top-left points): on at once, faded out in 0.3 s. It
// lets clicks through, and screen captures leave it out.
static void flash_region(CGRect region) {
    if (region.size.width < 4 || region.size.height < 4) return;
    CGFloat top = NSScreen.screens.firstObject.frame.size.height;
    NSRect frame = NSMakeRect(region.origin.x, top - region.origin.y - region.size.height, region.size.width, region.size.height);
    NSPanel *w = [[NSPanel alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
    w.opaque = NO;
    w.backgroundColor = NSColor.clearColor;
    w.hasShadow = NO;
    w.ignoresMouseEvents = YES;
    w.level = NSScreenSaverWindowLevel;
    w.sharingType = NSWindowSharingNone;
    w.releasedWhenClosed = NO;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenAuxiliary;
    w.contentView = [[ReelFlashView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    [w orderFrontRegardless];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.3;
        ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        w.animator.alphaValue = 0;
    } completionHandler:^{
        [w orderOut:nil];
    }];
}

// Takes a screenshot. `config` is JSON:
//   {"dir": "...", "mode": "display"|"window"|"front"|"area", "display": ID (0 = under the
//    mouse), "window": ID, "rect": [x, y, w, h] (area, global top-left points),
//    "cursor": bool, "hide_desktop": bool, "source_name": "..." (empty = name it after the source),
//    "sound": bool (the camera sound), "flash": bool (a red flash over what was captured)}
// Posts `still-done DIR` or `still-error MESSAGE`. Returns 0 if a shot is already running.
uint64_t reel_still_capture(const uint8_t *cfg_p, size_t cfg_n) {
    @autoreleasepool {
    NSData *data = [reel_str(cfg_p, cfg_n) dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![cfg isKindOfClass:[NSDictionary class]]) return 0;
    if (g_shooting) {
        // The caller made a folder for this shot; do not leave it empty.
        NSString *d = cfg[@"dir"];
        if (d.length) [[NSFileManager defaultManager] removeItemAtPath:d error:nil];
        return 0;
    }
    if (@available(macOS 14.0, *)) {} else {
        still_fail(cfg[@"dir"], @"Screenshots need macOS 14 or later.");
        return 1;
    }
    g_shooting = YES;
    uint64_t token = ++g_shot_token;
    NSString *dir = cfg[@"dir"] ?: @"";
    // If ScreenCaptureKit never answers, fail once and ignore late callbacks.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!g_shooting || g_shot_token != token) return;
        still_fail(dir, @"The screenshot took too long.");
    });
    NSString *mode = cfg[@"mode"] ?: @"display";
    NSString *sourceName = cfg[@"source_name"] ?: @"";
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *created = [df stringFromDate:[NSDate date]];
    BOOL cursor = [cfg[@"cursor"] boolValue];
    BOOL hideDesktop = [cfg[@"hide_desktop"] boolValue];
    BOOL sound = [cfg[@"sound"] boolValue], flash = [cfg[@"flash"] boolValue];
    CGDirectDisplayID wantDisplay = (CGDirectDisplayID)[cfg[@"display"] unsignedIntValue];
    CGWindowID wantWindow = [mode isEqualToString:@"front"] ? front_window() : (CGWindowID)[cfg[@"window"] unsignedIntValue];
    NSArray *rect = cfg[@"rect"];
    CGPoint mouse = mouse_top_left();
    pid_t me = getpid();
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!g_shooting || g_shot_token != token) return;
            if (error || !content) { still_fail(dir, error.localizedDescription ?: @"Bloodshot cannot see the screen. Check Screen Recording permission."); return; }
            NSMutableArray *mine = [NSMutableArray array];
            for (SCRunningApplication *a in content.applications) if (a.processID == me) [mine addObject:a];
            SCContentFilter *filter = nil;
            SCStreamConfiguration *sc = [[SCStreamConfiguration alloc] init];
            CGRect region = CGRectZero;
            NSString *name = sourceName;
            NSString *metaMode = mode;
            NSString *bundle = @"";
            if ([mode isEqualToString:@"window"] || [mode isEqualToString:@"front"]) {
                SCWindow *win = nil;
                for (SCWindow *w in content.windows) if (w.windowID == wantWindow) win = w;
                if (!win) { still_fail(dir, @"There is no window to capture. Click the window first, then try again."); return; }
                filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:win];
                region = win.frame;
                metaMode = @"window";
                bundle = win.owningApplication.bundleIdentifier ?: @"";
                if (name.length == 0) {
                    NSString *app = win.owningApplication.applicationName ?: @"";
                    NSString *title = win.title ?: @"";
                    name = title.length && app.length ? [NSString stringWithFormat:@"%@ — %@", app, title] : (title.length ? title : app);
                }
                // Keep the window's rounded corners transparent.
                sc.pixelFormat = kCVPixelFormatType_32BGRA;
                if (@available(macOS 14.0, *)) sc.ignoreShadowsSingleWindow = YES;
            } else {
                SCDisplay *disp = nil;
                CGPoint probe = mouse;
                if ([mode isEqualToString:@"area"] && rect.count == 4) {
                    probe = CGPointMake([rect[0] doubleValue] + [rect[2] doubleValue] / 2, [rect[1] doubleValue] + [rect[3] doubleValue] / 2);
                }
                if ([mode isEqualToString:@"area"] && rect.count == 4) {
                    for (SCDisplay *d in content.displays) if (CGRectContainsPoint(d.frame, probe)) { disp = d; break; }
                }
                if (!disp) for (SCDisplay *d in content.displays) if (wantDisplay != 0 && d.displayID == wantDisplay) disp = d;
                if (!disp) for (SCDisplay *d in content.displays) if (CGRectContainsPoint(d.frame, probe)) disp = d;
                if (!disp) disp = content.displays.firstObject;
                if (!disp) { still_fail(dir, @"No display to capture."); return; }
                if (hideDesktop) {
                    NSMutableArray<SCWindow *> *excluded = [NSMutableArray array];
                    for (SCWindow *w in content.windows) {
                        if (w.owningApplication.processID == me || is_desktop_icon_window(w)) [excluded addObject:w];
                    }
                    filter = [[SCContentFilter alloc] initWithDisplay:disp excludingWindows:excluded];
                } else {
                    filter = [[SCContentFilter alloc] initWithDisplay:disp excludingApplications:mine exceptingWindows:@[]];
                }
                region = disp.frame;
                if (name.length == 0) {
                    for (NSScreen *s in NSScreen.screens) {
                        if ([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == disp.displayID) name = s.localizedName ?: @"Display";
                    }
                }
                if ([mode isEqualToString:@"area"] && rect.count == 4) {
                    CGRect a = CGRectMake([rect[0] doubleValue], [rect[1] doubleValue], [rect[2] doubleValue], [rect[3] doubleValue]);
                    a = CGRectIntersection(CGRectIntegral(a), disp.frame);
                    if (a.size.width < 4 || a.size.height < 4) { still_fail(dir, @"The selected area is too small."); return; }
                    sc.sourceRect = CGRectMake(a.origin.x - disp.frame.origin.x, a.origin.y - disp.frame.origin.y, a.size.width, a.size.height);
                    region = a;
                    name = @"Area";
                }
            }
            double scale = filter.pointPixelScale > 0 ? filter.pointPixelScale : 2.0;
            size_t pw = (size_t)llround(region.size.width * scale);
            size_t ph = (size_t)llround(region.size.height * scale);
            sc.width = pw;
            sc.height = ph;
            sc.showsCursor = cursor;
            sc.colorSpaceName = kCGColorSpaceSRGB;
            sc.scalesToFit = NO;
            if (@available(macOS 14.0, *)) {
                [SCScreenshotManager captureImageWithFilter:filter configuration:sc completionHandler:^(CGImageRef image, NSError *err) {
                    if (!image) {
                        NSString *msg = err.localizedDescription ?: @"The screenshot failed.";
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (!g_shooting || g_shot_token != token) return;
                            still_fail(dir, msg);
                        });
                        return;
                    }
                    CGImageRetain(image);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        @autoreleasepool {
                        if (!g_shooting || g_shot_token != token) { CGImageRelease(image); return; }
                        // The shot is taken: say so at once, before the file is written.
                        if (sound) play_shutter();
                        if (flash) flash_region(region);
                        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                        BOOL ok = write_png(image, [dir stringByAppendingPathComponent:@"still.png"], scale);
                        if (ok) write_thumb(image, [dir stringByAppendingPathComponent:@"thumb.jpg"]);
                        NSDictionary *meta = @{
                            @"version": @1, @"kind": @"still", @"duration": @0,
                            @"width": @(CGImageGetWidth(image)), @"height": @(CGImageGetHeight(image)), @"scale": @(scale),
                            @"mode": metaMode, @"source_name": name ?: @"", @"source_bundle": bundle, @"created": created,
                        };
                        CGImageRelease(image);
                        if (!ok) { still_fail(dir, @"Bloodshot could not save the screenshot."); return; }
                        NSData *d = [NSJSONSerialization dataWithJSONObject:meta options:NSJSONWritingPrettyPrinted error:nil];
                        [d writeToFile:[dir stringByAppendingPathComponent:@"meta.json"] atomically:YES];
                        g_shooting = NO;
                        g_shot_token++;
                        reel_post([NSString stringWithFormat:@"still-done %@", dir]);
                        }
                    });
                }];
            }
        });
    }];
    return 1;
    }
}
