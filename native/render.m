// Rendering: the Core Image compositor, the preview player and the exporter.
//
// Blood decides everything about a frame (which source moment, the camera, the cursor, the
// ripples) and passes it as a frame spec (`redframe.h`). This file only draws: the background,
// the shadowed and rounded recording, ripples and the cursor, then the camera crop.
//
// The preview plays an AVComposition built from Blood's pieces (kept stretches of the source
// with their speeds), so AVFoundation handles decoding, audio sync and time stretching. Export
// reads the same composition frame by frame.
#if !__has_feature(objc_arc)
#error "Redframe's native code requires ARC"
#endif
#import "redframe.h"
#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Vision/Vision.h>
#include <os/lock.h>
#include <stdatomic.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#define RLOG(...) do { if (getenv("REDFRAME_LOG")) { fprintf(stderr, "redframe: " __VA_ARGS__); fputc(10, stderr); } } while (0)

// ---------------------------------------------------------------------------------------------
// Shared Core Image context
// ---------------------------------------------------------------------------------------------

// The shared context. `ctx_reset` drops it so its GPU working memory is freed; the next call
// makes a new one. Threads that already hold the old one keep it alive until they finish.
static CIContext *g_ctx;
static NSObject *g_ctx_lock;

// A Metal context (or a software one without a GPU). No intermediate cache: every frame is new,
// so cached intermediates only pile up.
static CIContext *new_ctx(NSString *name) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    NSDictionary *opts = @{kCIContextCacheIntermediates: @NO, kCIContextName: name};
    return dev ? [CIContext contextWithMTLDevice:dev options:opts] : [CIContext contextWithOptions:opts];
}

static CIContext *ctx(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g_ctx_lock = [NSObject new]; });
    @synchronized (g_ctx_lock) {
        if (!g_ctx) g_ctx = new_ctx(@"redframe");
        return g_ctx;
    }
}

static void ctx_reset(void) {
    (void)ctx();
    @synchronized (g_ctx_lock) { g_ctx = nil; }
}

static CGColorSpaceRef srgb(void) {
    static CGColorSpaceRef cs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); });
    return cs;
}

// BGRA pixel buffers in IOSurfaces, as AVFoundation hands them over.
static NSDictionary *bgra_attrs(void) {
    return @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
}

// Renders `img` once into GPU memory and returns the pixels as an image, or `img` itself when
// that fails. For layers that stay the same for many frames (the background): each frame then
// samples the texture directly. A CGImage would be uploaded to the GPU again on every frame,
// because the shared context keeps no caches.
// The baking context is kept, but its caches are emptied after each use: the big shadow blur
// needs large working buffers (hundreds of MB on a wide display).
static CIImage *bake(CIImage *img, CGRect canvas) {
    static CIContext *baker;
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(NULL, (size_t)canvas.size.width, (size_t)canvas.size.height, kCVPixelFormatType_32BGRA,
        (__bridge CFDictionaryRef)redframe_metal_bgra_attrs(), &pb);
    if (!pb) return img;
    @synchronized (lock) {
        if (!baker) baker = new_ctx(@"redframe-base");
        [baker render:img toCVPixelBuffer:pb bounds:canvas colorSpace:srgb()];
        [baker clearCaches];
    }
    CIImage *out = [CIImage imageWithCVPixelBuffer:pb options:@{kCIImageColorSpace: (__bridge id)srgb()}];
    CVPixelBufferRelease(pb);
    return out;
}

static CIColor *rgb(uint32_t c, double a) {
    return [CIColor colorWithRed:((c >> 16) & 255) / 255.0 green:((c >> 8) & 255) / 255.0 blue:(c & 255) / 255.0 alpha:a colorSpace:srgb()];
}

// ---------------------------------------------------------------------------------------------
// The style (parsed from Blood's RenderStyle JSON) and its cached layers
// ---------------------------------------------------------------------------------------------

@interface RedframeCursorSprite : NSObject
@property(nonatomic, strong) CIImage *image;
@property(nonatomic) double w, h, hx, hy; // points
@end
@implementation RedframeCursorSprite
@end

@interface RedframeStyle : NSObject
@property(nonatomic) double W, H;           // canvas pixels
@property(nonatomic) CGRect content;        // canvas pixels, Core Image coordinates
@property(nonatomic) CGRect crop;           // the part of the source to show: fractions from the top left
@property(nonatomic) double radius, shadow, blur, rippleSize, srcScale;
@property(nonatomic) double jpegQ;          // JPEG quality for a .jpg file (0..1)
@property(nonatomic) double srcW, srcH;
@property(nonatomic) BOOL showCursor, ripples;
@property(nonatomic) uint32_t rippleColor;
@property(nonatomic, strong) CIImage *base;  // background + shadow, rendered once
@property(nonatomic, strong) CIImage *mask;  // rounded content mask
@property(nonatomic, strong) NSDictionary<NSNumber *, RedframeCursorSprite *> *cursors;
// Markup (screenshots): the marks as parsed JSON, and the layers drawn from them for one source
// size. `markOver` holds arrows, boxes, text and steps; `markHi` the highlights (multiplied);
// `markDim` the spotlights' dimming.
@property(nonatomic, strong) NSArray<NSDictionary *> *marks;
@property(nonatomic, strong) CIImage *markOver, *markHi, *markDim;
@property(nonatomic) CGSize markSize;
// The facecam bubble ("face" in the JSON; absent or null draws no camera). `faceSize` is the
// bubble's height as a fraction of the canvas height; `faceBorderW` a fraction of the bubble's.
@property(nonatomic) BOOL faceOn, faceMirror, faceBorder, faceShadow;
@property(nonatomic) int faceShape, faceBg;
@property(nonatomic) double faceSize, faceBlur, faceBorderW, faceZoom, faceFX, faceFY;
@property(nonatomic) uint32_t faceBorderColor;
// Burned-in captions ("captions" in the JSON; absent or null draws none). `capWords` holds each
// cue's words, `capHl` whether the cue can highlight its spoken word. Sizes are canvas pixels.
@property(nonatomic) BOOL capOn, capHlOn;
@property(nonatomic, strong) NSArray<NSArray<NSString *> *> *capWords;
@property(nonatomic, strong) NSArray<NSNumber *> *capHl;
@property(nonatomic) int capPos, capStyle;
@property(nonatomic) double capSize, capMargin, capMaxW;
@property(nonatomic) uint32_t capColor, capHi;
// The rendered captions, most recently used last (see `caption_for`).
@property(nonatomic, strong) NSMutableArray *capCache;
// The keyboard shortcut overlay ("keys" in the JSON; absent or null draws none). `keyCaps` holds
// each cue's key caps, `keyCounts` how many times it was pressed in a row.
@property(nonatomic) BOOL keyOn;
@property(nonatomic, strong) NSArray<NSArray<NSString *> *> *keyCaps;
@property(nonatomic, strong) NSArray<NSNumber *> *keyCounts;
@property(nonatomic) int keyPos;
@property(nonatomic) double keySize, keyMargin;
// The rendered key groups, most recently used last (see `keys_for`).
@property(nonatomic, strong) NSMutableArray *keyCache;
@end

@implementation RedframeStyle
@end

// A decoded background source (a wallpaper, a still, or one movie frame), at most `max_px` on
// its long side. Cached by path, time, size and file date: sliders rebuild the style often.
static CIImage *bg_source(NSString *path, double t, double max_px) {
    static NSCache<NSString *, CIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[NSCache alloc] init]; cache.countLimit = 6; });
    if (!path.length) return nil;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (!attrs) return nil;
    NSString *key = [NSString stringWithFormat:@"%@|%.3f|%.0f|%@|%llu", path, t, max_px, attrs.fileModificationDate, attrs.fileSize];
    CIImage *hit = [cache objectForKey:key];
    if (hit) return hit;
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageRef cg = NULL;
    NSString *ext = path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"mov"] || [ext isEqualToString:@"mp4"]) {
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:[AVURLAsset URLAssetWithURL:url options:nil]];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(max_px, max_px);
        // Any nearby frame will do under a heavy blur; a keyframe is quick to decode.
        gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(1, 600);
        gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(1, 600);
        cg = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(MAX(t, 0), 600) actualTime:NULL error:nil];
        if (!cg && t > 0) cg = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:nil];
    } else {
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (src) {
            NSDictionary *opts = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                (id)kCGImageSourceThumbnailMaxPixelSize: @(max_px)};
            cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
            CFRelease(src);
        }
    }
    if (!cg) return nil;
    CIImage *img = [CIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    [cache setObject:img forKey:key];
    return img;
}

// `img` scaled to cover a W × H canvas, centered, cropped to it.
static CIImage *aspect_fill(CIImage *img, double W, double H) {
    CGRect e = img.extent;
    double k = MAX(W / MAX(e.size.width, 1), H / MAX(e.size.height, 1));
    double ox = (W - e.size.width * k) / 2, oy = (H - e.size.height * k) / 2;
    CIImage *out = [img imageByApplyingTransform:CGAffineTransformConcat(
        CGAffineTransformMakeTranslation(-e.origin.x, -e.origin.y),
        CGAffineTransformConcat(CGAffineTransformMakeScale(k, k), CGAffineTransformMakeTranslation(ox, oy)))];
    return [out imageByCroppingToRect:CGRectMake(0, 0, W, H)];
}

// The content as a backdrop: cover the canvas, blur heavily, a little richer and darker.
static CIImage *blurred_backdrop(CIImage *img, CGRect crop, double W, double H) {
    // The style's crop (fractions from the top left) applies to the backdrop too.
    CGRect e = img.extent;
    if (crop.size.width > 0 && crop.size.height > 0 && (crop.size.width < 0.9995 || crop.size.height < 0.9995)) {
        CGRect r = CGRectMake(e.origin.x + crop.origin.x * e.size.width, e.origin.y + (1 - crop.origin.y - crop.size.height) * e.size.height,
            crop.size.width * e.size.width, crop.size.height * e.size.height);
        img = [img imageByCroppingToRect:CGRectIntegral(r)];
    }
    // Work small: the blur removes the detail anyway, and style changes stay quick.
    double k = MIN(1.0, 400.0 / MAX(W, H));
    double w = MAX(round(W * k), 2), h = MAX(round(H * k), 2);
    CGRect small = CGRectMake(0, 0, w, h);
    CIImage *b = [[aspect_fill(img, w, h) imageByClampingToExtent] imageByApplyingGaussianBlurWithSigma:MAX(w, h) * 0.05];
    CIFilter *cc = [CIFilter filterWithName:@"CIColorControls"];
    [cc setValue:b forKey:kCIInputImageKey];
    [cc setValue:@1.35 forKey:kCIInputSaturationKey];
    [cc setValue:@0.0 forKey:kCIInputBrightnessKey];
    [cc setValue:@1.0 forKey:kCIInputContrastKey];
    CIFilter *dim = [CIFilter filterWithName:@"CIColorMatrix"];
    [dim setValue:cc.outputImage forKey:kCIInputImageKey];
    [dim setValue:[CIVector vectorWithX:0.8 Y:0 Z:0 W:0] forKey:@"inputRVector"];
    [dim setValue:[CIVector vectorWithX:0 Y:0.8 Z:0 W:0] forKey:@"inputGVector"];
    [dim setValue:[CIVector vectorWithX:0 Y:0 Z:0.8 W:0] forKey:@"inputBVector"];
    b = [dim.outputImage imageByCroppingToRect:small];
    return [[[b imageByClampingToExtent] imageByApplyingTransform:CGAffineTransformMakeScale(W / w, H / h)]
        imageByCroppingToRect:CGRectMake(0, 0, W, H)];
}

static CIImage *background(NSDictionary *j, double W, double H) {
    NSArray *cols = j[@"bg_colors"];
    uint32_t c[4] = {0};
    for (NSUInteger i = 0; i < 4 && i < cols.count; i++) c[i] = [cols[i] unsignedIntValue];
    CGRect canvas = CGRectMake(0, 0, W, H);
    // No background: transparent, so window shots keep their own shape in a PNG.
    if ([j[@"bg_none"] boolValue]) return [[CIImage imageWithColor:[CIColor clearColor]] imageByCroppingToRect:canvas];
    int kind = [j[@"bg_kind"] intValue];
    if (kind == 3 || kind == 4) {
        NSString *path = [j[@"bg_image"] isKindOfClass:[NSString class]] ? j[@"bg_image"] : @"";
        CIImage *img = bg_source(path, [j[@"bg_time"] doubleValue], kind == 3 ? 1024 : 4096);
        if (img && kind == 4) return aspect_fill(img, W, H);
        if (img) {
            NSArray *crop = j[@"crop"];
            CGRect k = crop.count == 4 ? CGRectMake([crop[0] doubleValue], [crop[1] doubleValue], [crop[2] doubleValue], [crop[3] doubleValue]) : CGRectMake(0, 0, 1, 1);
            return blurred_backdrop(img, k, W, H);
        }
        // The source is missing: a quiet dark fill.
        return [[CIImage imageWithColor:rgb(0x1C1C1E, 1)] imageByCroppingToRect:canvas];
    }
    if (kind == 2) {
        return [[CIImage imageWithColor:rgb(c[0], 1)] imageByCroppingToRect:canvas];
    }
    if (kind == 0) {
        // Angle 0 runs left to right, 90 top to bottom.
        double a = [j[@"bg_angle"] doubleValue] * M_PI / 180.0;
        double dx = cos(a), dy = -sin(a);
        double half = 0.5 * (fabs(dx) * W + fabs(dy) * H);
        CIFilter *g = [CIFilter filterWithName:@"CILinearGradient"];
        [g setValue:[CIVector vectorWithX:W / 2 - dx * half Y:H / 2 - dy * half] forKey:@"inputPoint0"];
        [g setValue:[CIVector vectorWithX:W / 2 + dx * half Y:H / 2 + dy * half] forKey:@"inputPoint1"];
        [g setValue:rgb(c[0], 1) forKey:@"inputColor0"];
        [g setValue:rgb(c[1], 1) forKey:@"inputColor1"];
        return [g.outputImage imageByCroppingToRect:canvas];
    }
    // Mesh: soft color blobs over a base color.
    CIImage *img = [[CIImage imageWithColor:rgb(c[0], 1)] imageByCroppingToRect:canvas];
    double R = MAX(W, H);
    double spots[3][3] = {{0.18, 0.82, 0.85}, {0.88, 0.70, 0.75}, {0.55, 0.05, 0.95}};
    for (int i = 0; i < 3; i++) {
        CIFilter *g = [CIFilter filterWithName:@"CIRadialGradient"];
        [g setValue:[CIVector vectorWithX:spots[i][0] * W Y:spots[i][1] * H] forKey:@"inputCenter"];
        [g setValue:@0 forKey:@"inputRadius0"];
        [g setValue:@(spots[i][2] * R) forKey:@"inputRadius1"];
        [g setValue:rgb(c[i + 1], 0.95) forKey:@"inputColor0"];
        [g setValue:rgb(c[i + 1], 0.0) forKey:@"inputColor1"];
        img = [[g.outputImage imageByCroppingToRect:canvas] imageByCompositingOverImage:img];
    }
    return img;
}

static double clampd(double v, double lo, double hi) { return v < lo ? lo : v > hi ? hi : v; }

// One tile of a texture pattern, `n` pixels square: 2 dots, 3 grid lines, 4 diagonal lines. The
// ink is white (`light`) or black at `alpha`.
static CIImage *pattern_tile(int kind, int n, BOOL light, double alpha) {
    CGContextRef g = CGBitmapContextCreate(NULL, (size_t)n, (size_t)n, 8, 0, srgb(), (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!g) return nil;
    CGFloat v = light ? 1 : 0;
    CGContextSetRGBFillColor(g, v, v, v, alpha);
    CGContextSetRGBStrokeColor(g, v, v, v, alpha);
    if (kind == 2) {
        double r = MAX(n * 0.07, 1.0);
        CGContextFillEllipseInRect(g, CGRectMake(n / 2.0 - r, n / 2.0 - r, 2 * r, 2 * r));
    } else if (kind == 3) {
        double w = MAX(round(n * 0.025), 1.0);
        CGContextFillRect(g, CGRectMake(0, 0, n, w));
        CGContextFillRect(g, CGRectMake(0, w, w, n - w));
    } else {
        // 45° lines: one across the middle and the two corner pieces, so the tiles join up.
        CGContextSetLineWidth(g, MAX(n * 0.08, 1.0));
        for (int k = -1; k <= 1; k++) {
            CGContextMoveToPoint(g, k * n, 0);
            CGContextAddLineToPoint(g, k * n + n, n);
        }
        CGContextStrokePath(g);
    }
    CGImageRef cg = CGBitmapContextCreateImage(g);
    CGContextRelease(g);
    if (!cg) return nil;
    CIImage *img = [CIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

// A texture over the background ("tex_kind": 1 grain, 2 dots, 3 grid, 4 lines). "tex_amount"
// (0..1) is its strength, "tex_size" the pattern's spacing in canvas pixels, "tex_light" white
// ink (for dark backgrounds) instead of black.
static CIImage *textured(CIImage *base, NSDictionary *j, double W, double H) {
    int kind = [j[@"tex_kind"] intValue];
    double amount = clampd([j[@"tex_amount"] doubleValue], 0, 1);
    if (kind < 1 || kind > 4 || amount < 0.001) return base;
    BOOL light = [j[@"tex_light"] boolValue];
    CGRect canvas = CGRectMake(0, 0, W, H);
    if (kind == 1) {
        // Film grain: gray noise blended in soft light (it shows on mid tones), plus a little ink
        // noise (so it also shows on black or white). About one grain per pixel at 1080p.
        double unit = MAX(MIN(W, H) / 1080.0, 0.5);
        CIImage *noise = [[CIFilter filterWithName:@"CIRandomGenerator"].outputImage
            imageByApplyingTransform:CGAffineTransformMakeScale(unit, unit)];
        double k = 0.5 * amount;
        CIFilter *gray = [CIFilter filterWithName:@"CIColorMatrix"];
        [gray setValue:noise forKey:kCIInputImageKey];
        [gray setValue:[CIVector vectorWithX:k Y:0 Z:0 W:0] forKey:@"inputRVector"];
        [gray setValue:[CIVector vectorWithX:k Y:0 Z:0 W:0] forKey:@"inputGVector"];
        [gray setValue:[CIVector vectorWithX:k Y:0 Z:0 W:0] forKey:@"inputBVector"];
        [gray setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:0] forKey:@"inputAVector"];
        [gray setValue:[CIVector vectorWithX:0.5 - k / 2 Y:0.5 - k / 2 Z:0.5 - k / 2 W:1] forKey:@"inputBiasVector"];
        CIImage *soft = [[gray.outputImage imageByCroppingToRect:canvas] imageByApplyingFilter:@"CISoftLightBlendMode"
            withInputParameters:@{kCIInputBackgroundImageKey: base}];
        double a = 0.14 * amount, v = light ? 1 : 0;
        CIFilter *ink = [CIFilter filterWithName:@"CIColorMatrix"];
        [ink setValue:noise forKey:kCIInputImageKey];
        [ink setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:0] forKey:@"inputRVector"];
        [ink setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:0] forKey:@"inputGVector"];
        [ink setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:0] forKey:@"inputBVector"];
        [ink setValue:[CIVector vectorWithX:0 Y:a Z:0 W:0] forKey:@"inputAVector"];
        [ink setValue:[CIVector vectorWithX:v Y:v Z:v W:0] forKey:@"inputBiasVector"];
        // Color matrix output is unpremultiplied; premultiply before compositing.
        CIImage *dots = [[ink.outputImage imageByPremultiplyingAlpha] imageByCroppingToRect:canvas];
        return [[dots imageByCompositingOverImage:soft] imageByCroppingToRect:canvas];
    }
    int n = (int)MAX(round(clampd([j[@"tex_size"] doubleValue], 4, 1000)), 4);
    CIImage *tile = pattern_tile(kind, n, light, 0.42 * amount);
    if (!tile) return base;
    CIFilter *f = [CIFilter filterWithName:@"CIAffineTile"];
    [f setValue:tile forKey:kCIInputImageKey];
    [f setValue:[NSAffineTransform transform] forKey:kCIInputTransformKey];
    // Centered, so the pattern sits evenly around the picture.
    CGFloat ox = fmod(W / 2 - n / 2.0, n), oy = fmod(H / 2 - n / 2.0, n);
    CIImage *pat = [[f.outputImage imageByApplyingTransform:CGAffineTransformMakeTranslation(ox, oy)] imageByCroppingToRect:canvas];
    return [[pat imageByCompositingOverImage:base] imageByCroppingToRect:canvas];
}

static CIImage *rounded(CGRect r, double radius, CIColor *color) {
    CIFilter *f = [CIFilter filterWithName:@"CIRoundedRectangleGenerator"];
    [f setValue:[CIVector vectorWithCGRect:r] forKey:@"inputExtent"];
    [f setValue:@(MAX(radius, 0)) forKey:@"inputRadius"];
    [f setValue:color forKey:@"inputColor"];
    return f.outputImage;
}


// A number from the face object, or `def` when the key is missing (or null).
static double face_num(NSDictionary *f, NSString *key, double def) {
    id v = f[key];
    return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : def;
}

// Reads the facecam look. Blood sends null for "no facecam"; only an object turns it on.
static void parse_face(RedframeStyle *s, id f) {
    s.faceOn = [f isKindOfClass:[NSDictionary class]];
    if (!s.faceOn) return;
    s.faceShape = (int)clampd(face_num(f, @"shape", 0), 0, 2);
    s.faceSize = clampd(face_num(f, @"size", 0.28), 0.02, 1);
    s.faceMirror = face_num(f, @"mirror", 1) != 0;
    s.faceBg = (int)clampd(face_num(f, @"bg", 0), 0, 2);
    s.faceBlur = clampd(face_num(f, @"blur", 0.6), 0, 1);
    s.faceBorder = face_num(f, @"border", 0) != 0;
    s.faceBorderColor = (uint32_t)face_num(f, @"border_color", 0xFFFFFF);
    s.faceBorderW = clampd(face_num(f, @"border_w", 0.015), 0, 0.2);
    s.faceShadow = face_num(f, @"shadow", 0) != 0;
    s.faceZoom = clampd(face_num(f, @"frame_zoom", 1), 1, 2.5);
    s.faceFX = clampd(face_num(f, @"frame_x", 0.5), 0, 1);
    s.faceFY = clampd(face_num(f, @"frame_y", 0.5), 0, 1);
}

// Reads the captions. Only an object with cues turns them on. A cue that is not an object keeps
// its place (cue indexes must stay aligned with Blood's) with no words, so it draws nothing.
static void parse_captions(RedframeStyle *s, id c) {
    s.capCache = [NSMutableArray array];
    s.capOn = NO;
    if (![c isKindOfClass:[NSDictionary class]]) return;
    NSArray *cues = c[@"cues"];
    if (![cues isKindOfClass:[NSArray class]] || !cues.count) return;
    NSMutableArray *words = [NSMutableArray arrayWithCapacity:cues.count];
    NSMutableArray *hl = [NSMutableArray arrayWithCapacity:cues.count];
    for (id cue in cues) {
        NSMutableArray *w = [NSMutableArray array];
        BOOL h = NO;
        if ([cue isKindOfClass:[NSDictionary class]]) {
            NSArray *ws = cue[@"words"];
            if ([ws isKindOfClass:[NSArray class]]) {
                for (id x in ws) [w addObject:[x isKindOfClass:[NSString class]] ? x : @""];
            }
            h = face_num(cue, @"hl", 0) != 0;
        }
        [words addObject:w];
        [hl addObject:@(h)];
    }
    s.capOn = YES;
    s.capWords = words;
    s.capHl = hl;
    s.capSize = clampd(face_num(c, @"size", 0.0426 * s.H), 4, MAX(s.H / 3, 4));
    s.capPos = (int)clampd(face_num(c, @"pos", 0), 0, 1);
    s.capMargin = clampd(face_num(c, @"margin", 0.05 * s.H), 0, s.H);
    s.capMaxW = clampd(face_num(c, @"max_w", 0.7 * s.W), 2 * s.capSize, s.W);
    s.capStyle = (int)clampd(face_num(c, @"style", 0), 0, 1);
    s.capColor = (uint32_t)face_num(c, @"color", 0xFFFFFF);
    s.capHi = (uint32_t)face_num(c, @"highlight", 0x8C5CFF);
    s.capHlOn = face_num(c, @"hl_on", 1) != 0;
}

// Reads the keyboard shortcut overlay, like the captions: only an object with cues turns it on,
// and a cue that is not an object keeps its place with no caps.
static void parse_keys(RedframeStyle *s, id k) {
    s.keyCache = [NSMutableArray array];
    s.keyOn = NO;
    if (![k isKindOfClass:[NSDictionary class]]) return;
    NSArray *cues = k[@"cues"];
    if (![cues isKindOfClass:[NSArray class]] || !cues.count) return;
    NSMutableArray *caps = [NSMutableArray arrayWithCapacity:cues.count];
    NSMutableArray *counts = [NSMutableArray arrayWithCapacity:cues.count];
    for (id cue in cues) {
        NSMutableArray *c = [NSMutableArray array];
        double n = 1;
        if ([cue isKindOfClass:[NSDictionary class]]) {
            NSArray *cs = cue[@"caps"];
            if ([cs isKindOfClass:[NSArray class]]) {
                for (id x in cs) if ([x isKindOfClass:[NSString class]] && [x length]) [c addObject:x];
            }
            n = face_num(cue, @"count", 1);
        }
        [caps addObject:c];
        [counts addObject:@((long)clampd(n, 1, 9999))];
    }
    s.keyOn = YES;
    s.keyCaps = caps;
    s.keyCounts = counts;
    s.keySize = clampd(face_num(k, @"size", 0.037 * s.H), 4, MAX(s.H / 4, 4));
    s.keyPos = (int)clampd(face_num(k, @"pos", 0), 0, 1);
    s.keyMargin = clampd(face_num(k, @"margin", 0.05 * s.H), 0, s.H);
}

static RedframeStyle *parse_style(NSString *json) {
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![j isKindOfClass:[NSDictionary class]]) return nil;
    RedframeStyle *s = [[RedframeStyle alloc] init];
    s.W = [j[@"out_w"] doubleValue];
    s.H = [j[@"out_h"] doubleValue];
    if (s.W < 2 || s.H < 2) return nil;
    s.jpegQ = j[@"jpeg_quality"] ? MIN(MAX([j[@"jpeg_quality"] doubleValue], 0.1), 1.0) : 0.85;
    double cy = [j[@"content_y"] doubleValue], ch = [j[@"content_h"] doubleValue];
    s.content = CGRectMake([j[@"content_x"] doubleValue], s.H - cy - ch, [j[@"content_w"] doubleValue], ch);
    s.radius = [j[@"radius"] doubleValue];
    s.shadow = [j[@"shadow"] doubleValue];
    s.blur = [j[@"blur"] doubleValue];
    s.marks = [j[@"marks"] isKindOfClass:[NSArray class]] ? j[@"marks"] : @[];
    s.srcW = MAX([j[@"src_w"] doubleValue], 1);
    s.srcH = MAX([j[@"src_h"] doubleValue], 1);
    s.srcScale = MAX([j[@"src_scale"] doubleValue], 1);
    NSArray *crop = j[@"crop"];
    s.crop = crop.count == 4 ? CGRectMake([crop[0] doubleValue], [crop[1] doubleValue], [crop[2] doubleValue], [crop[3] doubleValue]) : CGRectMake(0, 0, 1, 1);
    s.showCursor = [j[@"show_cursor"] boolValue];
    s.ripples = [j[@"ripples"] boolValue];
    s.rippleColor = [j[@"ripple_color"] unsignedIntValue];
    s.rippleSize = [j[@"ripple_size"] doubleValue];
    parse_face(s, j[@"face"]);
    parse_captions(s, j[@"captions"]);
    parse_keys(s, j[@"keys"]);
    CGRect canvas = CGRectMake(0, 0, s.W, s.H);
    CIImage *base = background(j, s.W, s.H);
    if (![j[@"bg_none"] boolValue]) base = textured(base, j, s.W, s.H);
    if (s.shadow > 0.001) {
        // Sized from the picture, not the canvas: with heavy padding a small picture keeps a
        // shadow in proportion to itself.
        double unit = MIN(s.content.size.width, s.content.size.height) / 900.0;
        // A wide soft shadow below the recording...
        // It is drawn at a quarter of the size, blurred there and scaled up: the shadow is soft,
        // so it looks the same, at about a sixteenth of the work and memory.
        const double k = 0.25;
        CGRect sc = CGRectOffset(s.content, 0, -14 * unit * s.shadow);
        sc = CGRectMake(sc.origin.x * k, sc.origin.y * k, sc.size.width * k, sc.size.height * k);
        CIImage *wide = rounded(sc, s.radius * k,
            [CIColor colorWithRed:0 green:0 blue:0 alpha:0.55 * s.shadow colorSpace:srgb()]);
        // No clamping before the blur: the shape is a solid rect, and clamping would smear its
        // edge pixels out to the canvas edges as hard bands. Outside the shape is transparent.
        wide = [wide imageByApplyingGaussianBlurWithSigma:(18 + 34 * s.shadow) * unit * k];
        wide = [[wide imageByApplyingTransform:CGAffineTransformMakeScale(1 / k, 1 / k)] imageByCroppingToRect:canvas];
        // ...and a tight contact shadow that keeps the edge crisp.
        CIImage *contact = rounded(CGRectOffset(s.content, 0, -2 * unit), s.radius,
            [CIColor colorWithRed:0 green:0 blue:0 alpha:0.25 * s.shadow colorSpace:srgb()]);
        contact = [[contact imageByApplyingGaussianBlurWithSigma:3 * unit] imageByCroppingToRect:canvas];
        base = [contact imageByCompositingOverImage:[wide imageByCompositingOverImage:base]];
    }
    // Render the static layers once; every frame then reuses the pixels.
    s.base = bake(base, canvas);
    s.mask = rounded(s.content, s.radius, [CIColor colorWithRed:1 green:1 blue:1 alpha:1 colorSpace:srgb()]);
    NSMutableDictionary *sprites = [NSMutableDictionary dictionary];
    NSString *dir = j[@"cursor_dir"] ?: @"";
    for (NSDictionary *c in j[@"cursors"]) {
        NSString *path = [dir stringByAppendingPathComponent:c[@"file"]];
        CIImage *img = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:path]];
        if (!img) continue;
        RedframeCursorSprite *sp = [[RedframeCursorSprite alloc] init];
        sp.image = img;
        sp.w = [c[@"w"] doubleValue];
        sp.h = [c[@"h"] doubleValue];
        sp.hx = [c[@"hot_x"] doubleValue];
        sp.hy = [c[@"hot_y"] doubleValue];
        sprites[@([c[@"id"] unsignedIntValue])] = sp;
    }
    s.cursors = sprites;
    return s;
}

// A plain arrow, for recordings that saved no cursor image.
static RedframeCursorSprite *fallback_cursor(void) {
    static RedframeCursorSprite *sp;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSCursor *c = [NSCursor arrowCursor];
        NSSize sz = c.image.size;
        NSInteger pw = (NSInteger)(sz.width * 4), ph = (NSInteger)(sz.height * 4);
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:pw pixelsHigh:ph
            bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        [c.image drawInRect:NSMakeRect(0, 0, pw, ph)];
        [NSGraphicsContext restoreGraphicsState];
        sp = [[RedframeCursorSprite alloc] init];
        sp.image = [[CIImage alloc] initWithBitmapImageRep:rep];
        sp.w = sz.width;
        sp.h = sz.height;
        sp.hx = c.hotSpot.x;
        sp.hy = c.hotSpot.y;
    });
    return sp;
}

// ---------------------------------------------------------------------------------------------
// The compositor
// ---------------------------------------------------------------------------------------------

static CIImage *ripple(CGPoint c, double r, double alpha, uint32_t color) {
    double th = MAX(r * 0.14, 1.5);
    CIFilter *ring = [CIFilter filterWithName:@"CIRadialGradient"];
    [ring setValue:[CIVector vectorWithCGPoint:c] forKey:@"inputCenter"];
    [ring setValue:@(MAX(r - th, 0)) forKey:@"inputRadius0"];
    [ring setValue:@(r) forKey:@"inputRadius1"];
    [ring setValue:rgb(color, 0.06 * alpha) forKey:@"inputColor0"];
    [ring setValue:rgb(color, 0.85 * alpha) forKey:@"inputColor1"];
    CIFilter *fill = [CIFilter filterWithName:@"CIRadialGradient"];
    [fill setValue:[CIVector vectorWithCGPoint:c] forKey:@"inputCenter"];
    [fill setValue:@0 forKey:@"inputRadius0"];
    [fill setValue:@(MAX(r - th, 0.5)) forKey:@"inputRadius1"];
    [fill setValue:rgb(color, 0.22 * alpha) forKey:@"inputColor0"];
    [fill setValue:rgb(color, 0.06 * alpha) forKey:@"inputColor1"];
    CIFilter *edge = [CIFilter filterWithName:@"CIRadialGradient"];
    [edge setValue:[CIVector vectorWithCGPoint:c] forKey:@"inputCenter"];
    [edge setValue:@(r) forKey:@"inputRadius0"];
    [edge setValue:@(r + 1.2) forKey:@"inputRadius1"];
    [edge setValue:[CIColor colorWithRed:1 green:1 blue:1 alpha:1] forKey:@"inputColor0"];
    [edge setValue:[CIColor colorWithRed:0 green:0 blue:0 alpha:0] forKey:@"inputColor1"];
    CGRect box = CGRectMake(c.x - r - 2, c.y - r - 2, 2 * r + 4, 2 * r + 4);
    CIImage *disc = [ring.outputImage imageByCompositingOverImage:fill.outputImage];
    CIFilter *mask = [CIFilter filterWithName:@"CIBlendWithAlphaMask"];
    [mask setValue:[disc imageByCroppingToRect:box] forKey:kCIInputImageKey];
    [mask setValue:[CIImage emptyImage] forKey:kCIInputBackgroundImageKey];
    [mask setValue:[edge.outputImage imageByCroppingToRect:box] forKey:kCIInputMaskImageKey];
    return mask.outputImage;
}

// The finished frame for `spec`, with `src` (the recording's frame, or nil) at its size.
// ---------------------------------------------------------------------------------------------
// Markup
// ---------------------------------------------------------------------------------------------

// Mark kinds and colors; they match src/markup.blood.
enum { MK_ARROW = 0, MK_RECT = 1, MK_TEXT = 2, MK_HIGHLIGHT = 3, MK_REDACT = 4, MK_STEP = 5, MK_SPOTLIGHT = 6 };
static const uint32_t MK_COLORS[8] = {0xFF3B30, 0xFF9F0A, 0xFFD60A, 0x30D158, 0x0A84FF, 0x8C5CFF, 0xFFFFFF, 0x1C1C1E};

static CGColorRef mk_color(uint32_t c, double a) {
    return CGColorCreateSRGB(((c >> 16) & 255) / 255.0, ((c >> 8) & 255) / 255.0, (c & 255) / 255.0, a);
}

// Sizes in image pixels; src/markup.blood uses the same numbers for hit testing.
static double mk_unit(double w, double h) { return MAX(MAX(w, h) / 1000.0, 1.0); }
static double mk_stroke(int size, double unit) { return (size == 0 ? 3.0 : size == 2 ? 8.0 : 5.0) * unit; }
static double mk_step_r(int size, double unit) { return (size == 0 ? 11.0 : size == 2 ? 22.0 : 15.0) * unit; }
static double mk_text_h(int size, double unit) { return (size == 0 ? 16.0 : size == 2 ? 40.0 : 26.0) * unit; }

// Light text on dark colors, dark text on light ones.
static BOOL mk_is_light(uint32_t c) {
    double r = ((c >> 16) & 255) / 255.0, g = ((c >> 8) & 255) / 255.0, b = (c & 255) / 255.0;
    return 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.6;
}

// Draws one mark into a context whose origin is the image's top left (y grows down), in pixels.
static void mk_draw(CGContextRef g, NSDictionary *m, double W, double H) {
    int kind = [m[@"kind"] intValue];
    int size = [m[@"size"] intValue];
    uint32_t col = MK_COLORS[MIN(MAX([m[@"color"] intValue], 0), 7)];
    double unit = mk_unit(W, H);
    double x0 = [m[@"x0"] doubleValue] * W, y0 = [m[@"y0"] doubleValue] * H;
    double x1 = [m[@"x1"] doubleValue] * W, y1 = [m[@"y1"] doubleValue] * H;
    double lw = mk_stroke(size, unit);
    CGColorRef ink = mk_color(col, 1);
    CGContextSaveGState(g);
    // A soft shadow lifts marks off busy screenshots.
    CGColorRef sh = mk_color(0x000000, 0.35);
    CGContextSetShadowWithColor(g, CGSizeMake(0, -1.5 * unit), 4 * unit, sh);
    CGColorRelease(sh);
    CGContextSetStrokeColorWithColor(g, ink);
    CGContextSetFillColorWithColor(g, ink);
    CGContextSetLineCap(g, kCGLineCapRound);
    CGContextSetLineJoin(g, kCGLineJoinRound);
    if (kind == MK_ARROW) {
        double dx = x1 - x0, dy = y1 - y0, len = sqrt(dx * dx + dy * dy);
        if (len > 1) {
            double ux = dx / len, uy = dy / len;
            double head = MIN(lw * 4.2, len * 0.6), half = head * 0.62;
            double bx = x1 - ux * head, by = y1 - uy * head;
            // The shaft stops inside the head so its round cap does not poke out of the tip.
            CGContextSetLineWidth(g, lw);
            CGContextMoveToPoint(g, x0, y0);
            CGContextAddLineToPoint(g, bx + ux * head * 0.3, by + uy * head * 0.3);
            CGContextStrokePath(g);
            CGContextMoveToPoint(g, x1, y1);
            CGContextAddLineToPoint(g, bx - uy * half, by + ux * half);
            CGContextAddLineToPoint(g, bx + uy * half, by - ux * half);
            CGContextClosePath(g);
            CGContextFillPath(g);
        }
    } else if (kind == MK_RECT) {
        CGRect r = CGRectStandardize(CGRectMake(x0, y0, x1 - x0, y1 - y0));
        CGPathRef path = CGPathCreateWithRoundedRect(r, MIN(4 * unit, r.size.width / 2), MIN(4 * unit, r.size.height / 2), NULL);
        CGContextSetLineWidth(g, lw);
        CGContextAddPath(g, path);
        CGContextStrokePath(g);
        CGPathRelease(path);
    } else if (kind == MK_STEP) {
        double r = mk_step_r(size, unit);
        CGContextFillEllipseInRect(g, CGRectMake(x0 - r, y0 - r, r * 2, r * 2));
        CGContextSetShadowWithColor(g, CGSizeZero, 0, NULL);
        NSString *num = [NSString stringWithFormat:@"%d", MAX([m[@"n"] intValue], 1)];
        NSFont *font = [NSFont monospacedDigitSystemFontOfSize:r * 1.15 weight:NSFontWeightBold];
        NSColor *tc = mk_is_light(col) ? [NSColor blackColor] : [NSColor whiteColor];
        NSAttributedString *a = [[NSAttributedString alloc] initWithString:num attributes:@{(id)kCTFontAttributeName: font, (id)kCTForegroundColorAttributeName: (id)tc.CGColor}];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)a);
        // Center by the font's metrics: the advance width across, the cap height up and down.
        double adv = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        // The context is flipped (y down); text needs y up, so flip it locally.
        CGContextSaveGState(g);
        CGContextTranslateCTM(g, x0 - adv / 2, y0 + font.capHeight / 2);
        CGContextScaleCTM(g, 1, -1);
        CGContextSetTextPosition(g, 0, 0);
        CTLineDraw(line, g);
        CGContextRestoreGState(g);
        CFRelease(line);
    } else if (kind == MK_TEXT) {
        NSString *text = m[@"text"] ?: @"";
        if (text.length) {
            double h = mk_text_h(size, unit);
            NSFont *font = [NSFont systemFontOfSize:h weight:NSFontWeightBold];
            // A thin outline in the opposite tone keeps text readable on any background.
            NSColor *edge = mk_is_light(col) ? [NSColor colorWithWhite:0 alpha:0.8] : [NSColor colorWithWhite:1 alpha:0.9];
            NSColor *fill = [NSColor colorWithSRGBRed:((col >> 16) & 255) / 255.0 green:((col >> 8) & 255) / 255.0 blue:(col & 255) / 255.0 alpha:1];
            NSArray *lines = [text componentsSeparatedByString:@"\n"];
            double y = y0;
            for (NSString *one in lines) {
                for (int pass = 0; pass < 2; pass++) {
                    NSDictionary *attrs = pass == 0
                        ? @{(id)kCTFontAttributeName: font, (id)kCTForegroundColorAttributeName: (id)edge.CGColor, (id)kCTStrokeWidthAttributeName: @(9.0), (id)kCTStrokeColorAttributeName: (id)edge.CGColor}
                        : @{(id)kCTFontAttributeName: font, (id)kCTForegroundColorAttributeName: (id)fill.CGColor};
                    NSAttributedString *a = [[NSAttributedString alloc] initWithString:one attributes:attrs];
                    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)a);
                    CGContextSaveGState(g);
                    if (pass == 1) CGContextSetShadowWithColor(g, CGSizeZero, 0, NULL);
                    CGContextTranslateCTM(g, x0, y + h * 0.95);
                    CGContextScaleCTM(g, 1, -1);
                    CGContextSetTextPosition(g, 0, 0);
                    CTLineDraw(line, g);
                    CGContextRestoreGState(g);
                    CFRelease(line);
                }
                y += h * 1.25;
            }
        }
    }
    CGContextRestoreGState(g);
    CGColorRelease(ink);
}

// Draws marks of the kinds in `want` into a new transparent image the size of the source.
static CIImage *mk_layer(NSArray<NSDictionary *> *marks, double W, double H, BOOL highlights) {
    size_t w = (size_t)W, h = (size_t)H;
    if (w < 2 || h < 2) return nil;
    CGContextRef g = CGBitmapContextCreate(NULL, w, h, 8, 0, srgb(), (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!g) return nil;
    // Top-left origin, y down, like the marks.
    CGContextTranslateCTM(g, 0, H);
    CGContextScaleCTM(g, 1, -1);
    BOOL any = NO;
    for (NSDictionary *m in marks) {
        int kind = [m[@"kind"] intValue];
        if (kind == MK_REDACT || kind == MK_SPOTLIGHT) continue;
        if ((kind == MK_HIGHLIGHT) != highlights) continue;
        any = YES;
        if (kind == MK_HIGHLIGHT) {
            uint32_t col = MK_COLORS[MIN(MAX([m[@"color"] intValue], 0), 7)];
            CGColorRef c = mk_color(col, 1);
            CGContextSetFillColorWithColor(g, c);
            double x0 = [m[@"x0"] doubleValue] * W, y0 = [m[@"y0"] doubleValue] * H, x1 = [m[@"x1"] doubleValue] * W, y1 = [m[@"y1"] doubleValue] * H;
            CGContextFillRect(g, CGRectStandardize(CGRectMake(x0, y0, x1 - x0, y1 - y0)));
            CGColorRelease(c);
        } else {
            mk_draw(g, m, W, H);
        }
    }
    CGImageRef cg = any ? CGBitmapContextCreateImage(g) : NULL;
    CGContextRelease(g);
    if (!cg) return nil;
    CIImage *img = [CIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

// The spotlights' dimming: black over the whole image, with a hole for each spotlight. One
// layer for all of them, so a spotlight never darkens another. The holes have round corners
// (1.5% of the image's shorter side) and a soft edge of about one pixel unit. The strength is
// the spotlights' size (they share one): 35%, 55% or 75% black. Nil when there are none.
static CIImage *mk_dim_layer(NSArray<NSDictionary *> *marks, double W, double H) {
    size_t w = (size_t)W, h = (size_t)H;
    if (w < 2 || h < 2) return nil;
    int size = -1;
    for (NSDictionary *m in marks) if ([m[@"kind"] intValue] == MK_SPOTLIGHT) size = [m[@"size"] intValue];
    if (size < 0) return nil;
    double alpha = size == 0 ? 0.35 : size == 2 ? 0.75 : 0.55;
    CGContextRef g = CGBitmapContextCreate(NULL, w, h, 8, 0, srgb(), (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!g) return nil;
    CGContextTranslateCTM(g, 0, H);
    CGContextScaleCTM(g, 1, -1);
    CGColorRef black = mk_color(0x000000, alpha);
    CGContextSetFillColorWithColor(g, black);
    CGContextFillRect(g, CGRectMake(0, 0, W, H));
    CGColorRelease(black);
    CGContextSetBlendMode(g, kCGBlendModeClear);
    double radius = MIN(W, H) * 0.015;
    for (NSDictionary *m in marks) {
        if ([m[@"kind"] intValue] != MK_SPOTLIGHT) continue;
        double x0 = [m[@"x0"] doubleValue] * W, y0 = [m[@"y0"] doubleValue] * H, x1 = [m[@"x1"] doubleValue] * W, y1 = [m[@"y1"] doubleValue] * H;
        CGRect r = CGRectStandardize(CGRectMake(x0, y0, x1 - x0, y1 - y0));
        if (r.size.width < 1 || r.size.height < 1) continue;
        double rr = MIN(radius, MIN(r.size.width, r.size.height) / 2);
        CGPathRef p = CGPathCreateWithRoundedRect(r, rr, rr, NULL);
        CGContextAddPath(g, p);
        CGContextFillPath(g);
        CGPathRelease(p);
    }
    CGImageRef cg = CGBitmapContextCreateImage(g);
    CGContextRelease(g);
    if (!cg) return nil;
    CIImage *img = [CIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    // The soft edge: a small blur, clamped so the image's own edges stay dimmed.
    return [[[img imageByClampingToExtent] imageByApplyingGaussianBlurWithSigma:0.8 * mk_unit(W, H)] imageByCroppingToRect:img.extent];
}

// The source with its marks: redactions pixelate the real pixels, highlights multiply, the
// spotlights dim the rest, and the other marks go on top. `src` is the whole image (before the crop), origin at (0, 0).
static CIImage *apply_marks(RedframeStyle *st, CIImage *src) {
    if (!st.marks.count || !src) return src;
    CGRect e = src.extent;
    double W = e.size.width, H = e.size.height;
    if (!CGSizeEqualToSize(st.markSize, e.size)) {
        st.markOver = mk_layer(st.marks, W, H, NO);
        st.markHi = mk_layer(st.marks, W, H, YES);
        st.markDim = mk_dim_layer(st.marks, W, H);
        st.markSize = e.size;
    }
    CIImage *out = src;
    for (NSDictionary *m in st.marks) {
        if ([m[@"kind"] intValue] != MK_REDACT) continue;
        double x0 = [m[@"x0"] doubleValue] * W, y0 = [m[@"y0"] doubleValue] * H, x1 = [m[@"x1"] doubleValue] * W, y1 = [m[@"y1"] doubleValue] * H;
        CGRect r = CGRectIntegral(CGRectStandardize(CGRectMake(e.origin.x + MIN(x0, x1), e.origin.y + H - MAX(y0, y1), fabs(x1 - x0), fabs(y1 - y0))));
        if (r.size.width < 2 || r.size.height < 2) continue;
        // Big blocks, so nothing underneath can be read back.
        double block = MAX(MAX(W, H) / 45.0, 10.0);
        // Blur first, so each block shows the average of its pixels (a plain pixelate samples one
        // pixel per block: mostly background, with stray lines of text).
        CIImage *soft = [[[src imageByCroppingToRect:r] imageByClampingToExtent] imageByApplyingGaussianBlurWithSigma:block * 0.45];
        CIFilter *px = [CIFilter filterWithName:@"CIPixellate"];
        [px setValue:soft forKey:kCIInputImageKey];
        [px setValue:@(block) forKey:kCIInputScaleKey];
        [px setValue:[CIVector vectorWithX:r.origin.x Y:r.origin.y] forKey:kCIInputCenterKey];
        out = [[px.outputImage imageByCroppingToRect:r] imageByCompositingOverImage:out];
    }
    if (st.markHi) {
        CIImage *hi = [st.markHi imageByApplyingTransform:CGAffineTransformMakeTranslation(e.origin.x, e.origin.y)];
        CIFilter *mul = [CIFilter filterWithName:@"CIMultiplyBlendMode"];
        [mul setValue:hi forKey:kCIInputImageKey];
        [mul setValue:out forKey:kCIInputBackgroundImageKey];
        out = [mul.outputImage imageByCroppingToRect:e];
    }
    // Under the other marks: an arrow outside a spotlight stays bright.
    if (st.markDim) {
        CIImage *dim = [st.markDim imageByApplyingTransform:CGAffineTransformMakeTranslation(e.origin.x, e.origin.y)];
        out = [dim imageByCompositingOverImage:out];
    }
    if (st.markOver) {
        CIImage *ov = [st.markOver imageByApplyingTransform:CGAffineTransformMakeTranslation(e.origin.x, e.origin.y)];
        out = [ov imageByCompositingOverImage:out];
    }
    return out;
}

// ---------------------------------------------------------------------------------------------
// The facecam
// ---------------------------------------------------------------------------------------------

// Person segmentation for one stream of camera frames (the preview, or one export). Vision's
// sequence handler keeps state between frames, so each stream has its own.
@interface RedframeSeg : NSObject
@property(nonatomic, strong) VNSequenceRequestHandler *handler;
@property(nonatomic, strong) VNGeneratePersonSegmentationRequest *req;
// The last result, keyed by buffer and time: a paused preview redraws often with one frame.
@property(nonatomic) const void *lastPB;
@property(nonatomic) double lastT;
@property(nonatomic, strong) CIImage *lastMask;
// The smoothed mask (8-bit, accW x accH) and the time of the frame it belongs to.
@property(nonatomic, strong) NSMutableData *acc;
@property(nonatomic) size_t accW, accH;
@property(nonatomic) double accT;
@end

@implementation RedframeSeg
@end

// Measured on an M2 for a 1080p frame: .accurate takes about 44 ms and .balanced about 12 ms.
// Exports would use .accurate only under ~25 ms a frame, so they use .balanced too.
static const BOOL SEG_EXPORT_ACCURATE = NO;

static RedframeSeg *seg_new(BOOL accurate) {
    RedframeSeg *s = [[RedframeSeg alloc] init];
    s.handler = [[VNSequenceRequestHandler alloc] init];
    s.req = [[VNGeneratePersonSegmentationRequest alloc] init];
    s.req.qualityLevel = accurate ? VNGeneratePersonSegmentationRequestQualityLevelAccurate : VNGeneratePersonSegmentationRequestQualityLevelBalanced;
    s.req.outputPixelFormat = kCVPixelFormatType_OneComponent8;
    s.accT = -1;
    return s;
}

// The person mask for one camera frame (`pb`, or `cg` when there is no buffer) at time `t`, in
// the frame's own pixel coordinates (`extent`): white is the person. Consecutive frames are
// averaged with the previous mask, so the edge does not flicker. nil when Vision fails.
static CIImage *seg_mask(RedframeSeg *seg, CVPixelBufferRef pb, CGImageRef cg, double t, CGRect extent) {
    const void *key = pb ? (const void *)pb : (const void *)cg;
    // The same buffer again within a camera frame's time is the same frame (the preview composes
    // at 60 fps from a 30 fps camera; a paused preview redraws one frame). Decoders reuse
    // buffers, so a buffer seen much earlier may hold a new frame.
    if (seg.lastMask && key == seg.lastPB && fabs(t - seg.lastT) < 0.034) return seg.lastMask;
    NSError *err = nil;
    BOOL ok = pb ? [seg.handler performRequests:@[seg.req] onCVPixelBuffer:pb error:&err]
                 : [seg.handler performRequests:@[seg.req] onCGImage:cg error:&err];
    CVPixelBufferRef m = ok ? seg.req.results.firstObject.pixelBuffer : NULL;
    if (!m || CVPixelBufferGetPixelFormatType(m) != kCVPixelFormatType_OneComponent8) return nil;
    size_t w = CVPixelBufferGetWidth(m), h = CVPixelBufferGetHeight(m);
    BOOL blend = seg.acc && seg.accW == w && seg.accH == h && t > seg.accT && t - seg.accT <= 0.12;
    if (!blend) seg.acc = [NSMutableData dataWithLength:w * h];
    uint8_t *acc = seg.acc.mutableBytes;
    CVPixelBufferLockBaseAddress(m, kCVPixelBufferLock_ReadOnly);
    const uint8_t *base = CVPixelBufferGetBaseAddress(m);
    size_t row = CVPixelBufferGetBytesPerRow(m);
    for (size_t y = 0; y < h; y++) {
        const uint8_t *s = base + y * row;
        uint8_t *d = acc + y * w;
        if (blend) for (size_t x = 0; x < w; x++) d[x] = (uint8_t)((d[x] + s[x] + 1) >> 1);
        else memcpy(d, s, w);
    }
    CVPixelBufferUnlockBaseAddress(m, kCVPixelBufferLock_ReadOnly);
    seg.accW = w;
    seg.accH = h;
    seg.accT = t;
    // A copy: Core Image reads the bytes lazily, and the next frame changes `acc`.
    CIImage *small = [CIImage imageWithBitmapData:[NSData dataWithData:seg.acc] bytesPerRow:w size:CGSizeMake(w, h) format:kCIFormatL8 colorSpace:nil];
    // Feather a little at the mask's size, then scale it up to the frame.
    small = [[small imageByClampingToExtent] imageByApplyingGaussianBlurWithSigma:0.8];
    CIImage *mask = [[small imageByApplyingTransform:CGAffineTransformConcat(
        CGAffineTransformMakeScale(extent.size.width / w, extent.size.height / h),
        CGAffineTransformMakeTranslation(extent.origin.x, extent.origin.y))] imageByCroppingToRect:extent];
    seg.lastPB = key;
    seg.lastT = t;
    seg.lastMask = mask;
    return mask;
}

// The orientation that displays a track with `t` as its preferred transform upright.
static CGImagePropertyOrientation orientation_of(CGAffineTransform t) {
    if (t.a == 0 && t.b == 1 && t.c == -1 && t.d == 0) return kCGImagePropertyOrientationRight;
    if (t.a == 0 && t.b == -1 && t.c == 1 && t.d == 0) return kCGImagePropertyOrientationLeft;
    if (t.a == -1 && t.d == -1) return kCGImagePropertyOrientationDown;
    return kCGImagePropertyOrientationUp;
}

static CIImage *upright(CIImage *img, CGImagePropertyOrientation o) {
    if (o != kCGImagePropertyOrientationUp) img = [img imageByApplyingCGOrientation:o];
    CGRect e = img.extent;
    if (e.origin.x != 0 || e.origin.y != 0) img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(-e.origin.x, -e.origin.y)];
    return img;
}

// The camera frame for one output frame, upright with its origin at (0, 0), and in `mask` the
// person mask in the same coordinates when the style blurs or removes the background (`seg` set).
// nil when no bubble shows: no facecam in the style, hidden, or no camera frame at this moment.
// `ready`, when set, is the mask already made for this frame (in stored coordinates).
static CIImage *face_input(RedframeStyle *st, const double *spec, CVPixelBufferRef pb, CGImageRef cg, double t,
    CGImagePropertyOrientation o, RedframeSeg *seg, CIImage *ready, CIImage **mask) {
    *mask = nil;
    if (!st.faceOn || spec[F_FACE_SHOW] < 0.002 || (!pb && !cg)) return nil;
    CIImage *raw = pb ? [CIImage imageWithCVPixelBuffer:pb] : [CIImage imageWithCGImage:cg];
    if (st.faceBg && (ready || seg)) {
        // Vision sees the frame as stored; its mask turns upright with the frame.
        CIImage *m = ready ?: seg_mask(seg, pb, cg, t, raw.extent);
        if (m) *mask = upright(m, o);
    }
    return upright(raw, o);
}

static CIImage *with_alpha(CIImage *img, double a) {
    if (a >= 0.999) return img;
    CIFilter *f = [CIFilter filterWithName:@"CIColorMatrix"];
    [f setValue:img forKey:kCIInputImageKey];
    [f setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:a] forKey:@"inputAVector"];
    return f.outputImage;
}

static CIImage *masked(CIImage *img, CIImage *mask, CIImage *under) {
    CIFilter *b = [CIFilter filterWithName:@"CIBlendWithMask"];
    [b setValue:img forKey:kCIInputImageKey];
    [b setValue:under ?: [CIImage emptyImage] forKey:kCIInputBackgroundImageKey];
    [b setValue:mask forKey:kCIInputMaskImageKey];
    return b.outputImage;
}

// A soft shadow of `shape` (anything with alpha), drawn at a quarter size like the content's.
static CIImage *soft_shadow(CIImage *shape, double sigma, double dy, double alpha, CGRect canvas) {
    const double k = 0.25;
    CIFilter *black = [CIFilter filterWithName:@"CIColorMatrix"];
    [black setValue:[shape imageByApplyingTransform:CGAffineTransformMakeScale(k, k)] forKey:kCIInputImageKey];
    [black setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:0] forKey:@"inputRVector"];
    [black setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:0] forKey:@"inputGVector"];
    [black setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:0] forKey:@"inputBVector"];
    [black setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:alpha] forKey:@"inputAVector"];
    CIImage *s = [black.outputImage imageByApplyingGaussianBlurWithSigma:MAX(sigma * k, 0.5)];
    s = [s imageByApplyingTransform:CGAffineTransformConcat(CGAffineTransformMakeScale(1 / k, 1 / k), CGAffineTransformMakeTranslation(0, -dy))];
    return [s imageByCroppingToRect:canvas];
}

// The facecam layer on the canvas (Core Image coordinates), or nil. `cam` comes from face_input.
static CIImage *face_layer(RedframeStyle *st, const double *spec, CIImage *cam, CIImage *mask) {
    double show = clampd(spec[F_FACE_SHOW], 0, 1);
    if (!cam || !st.faceOn || show < 0.002) return nil;
    double W = st.W, H = st.H, full = clampd(spec[F_FACE_FULL], 0, 1);
    CGRect canvas = CGRectMake(0, 0, W, H);
    // The bubble grows in gently as it appears, around its center.
    double grow = 0.92 + 0.08 * show;
    double bh = st.faceSize * H * grow, bw = st.faceShape == 2 ? bh * 4.0 / 3.0 : bh;
    double cx = spec[F_FACE_X] * W, cy = (1 - spec[F_FACE_Y]) * H;
    double r0 = st.faceShape == 0 ? bh / 2 : st.faceShape == 1 ? 0.22 * bh : 0.12 * bh;
    // Toward the whole canvas as it fills.
    CGRect box = CGRectMake((cx - bw / 2) * (1 - full), (cy - bh / 2) * (1 - full), bw + (W - bw) * full, bh + (H - bh) * full);
    double radius = r0 * (1 - full);
    if (box.size.width < 1 || box.size.height < 1) return nil;
    // The part of the camera image to show: 1/zoom of it around the chosen point, kept inside
    // the image, then aspect-filled into the box.
    CGRect e = cam.extent;
    double rw = e.size.width / st.faceZoom, rh = e.size.height / st.faceZoom;
    double rx = clampd(st.faceFX * e.size.width - rw / 2, 0, e.size.width - rw);
    double ry = clampd((1 - st.faceFY) * e.size.height - rh / 2, 0, e.size.height - rh);
    double k = MAX(box.size.width / rw, box.size.height / rh);
    CGAffineTransform t = CGAffineTransformMakeTranslation(-rx, -ry);
    t = CGAffineTransformConcat(t, CGAffineTransformMakeScale(k, k));
    t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(box.origin.x + (box.size.width - rw * k) / 2, box.origin.y + (box.size.height - rh * k) / 2));
    if (st.faceMirror) {
        double mx = CGRectGetMidX(box);
        t = CGAffineTransformConcat(t, CGAffineTransformMake(-1, 0, 0, 1, 2 * mx, 0));
    }
    CIImage *img = [[cam imageByApplyingTransform:t] imageByCroppingToRect:box];
    CIImage *m = mask ? [[mask imageByApplyingTransform:t] imageByCroppingToRect:box] : nil;
    if (st.faceBg == 1 && m) {
        // The person stays sharp over a blurred room; the blur follows the bubble's size.
        double sigma = MAX(st.faceBlur * 0.08 * box.size.height, 0.5);
        CIImage *room = [[[img imageByClampingToExtent] imageByApplyingGaussianBlurWithSigma:sigma] imageByCroppingToRect:box];
        img = [masked(img, m, room) imageByCroppingToRect:box];
    }
    CIImage *layer = nil;
    double shadowA = st.faceShadow ? 0.45 * (1 - full) : 0;
    if (st.faceBg == 2 && m) {
        // The cutout floats over the screen: no shape, no border; the shadow follows the person.
        // The mask fades out near the box's edges, so a shoulder or an arm that leaves the
        // camera's view dissolves instead of ending in a straight line.
        double f = 0.10 * MIN(box.size.width, box.size.height);
        CIImage *edge = [[[[CIImage imageWithColor:[CIColor colorWithRed:1 green:1 blue:1 alpha:1 colorSpace:srgb()]]
            imageByCroppingToRect:CGRectInset(box, f, f)] imageByApplyingGaussianBlurWithSigma:f * 0.45] imageByCroppingToRect:box];
        CIFilter *mul = [CIFilter filterWithName:@"CIMultiplyCompositing"];
        [mul setValue:m forKey:kCIInputImageKey];
        [mul setValue:edge forKey:kCIInputBackgroundImageKey];
        layer = [masked(img, [mul.outputImage imageByCroppingToRect:box], nil) imageByCroppingToRect:box];
        if (shadowA > 0.002) layer = [layer imageByCompositingOverImage:soft_shadow(layer, 0.05 * bh, 0.02 * bh, shadowA, canvas)];
    } else {
        CIColor *white = [CIColor colorWithRed:1 green:1 blue:1 alpha:1 colorSpace:srgb()];
        CIImage *shape = rounded(box, radius, white);
        layer = [masked(img, shape, nil) imageByCroppingToRect:box];
        double bwid = st.faceBorder ? st.faceBorderW * bh : 0;
        if (bwid >= 0.3) {
            // An inside stroke: the shape minus the shape inset by the border width.
            CIFilter *out = [CIFilter filterWithName:@"CISourceOutCompositing"];
            [out setValue:rounded(box, radius, rgb(st.faceBorderColor, 1)) forKey:kCIInputImageKey];
            [out setValue:rounded(CGRectInset(box, bwid, bwid), MAX(radius - bwid, 0), white) forKey:kCIInputBackgroundImageKey];
            layer = [[out.outputImage imageByCroppingToRect:box] imageByCompositingOverImage:layer];
        }
        if (shadowA > 0.002) layer = [layer imageByCompositingOverImage:soft_shadow(shape, 0.06 * bh, 0.025 * bh, shadowA, canvas)];
    }
    return with_alpha(layer, show);
}

// ---------------------------------------------------------------------------------------------
// Captions
// ---------------------------------------------------------------------------------------------

// One rendered caption: the image (origin at 0, 0) and the caption block inside it (the box, or
// for the shadow style where the box would be), in Core Image coordinates. `size` is the font
// size used, after any shrinking.
@interface RedframeCaption : NSObject
@property(nonatomic, strong) NSString *key;
@property(nonatomic, strong) CIImage *image;
@property(nonatomic) double bx, by, bw, bh, size;
@end
@implementation RedframeCaption
@end

static const NSUInteger CAP_CACHE_MAX = 8;

static CTFontRef cap_font(double size) {
    return (CTFontRef)CFBridgingRetain([NSFont systemFontOfSize:size weight:NSFontWeightSemibold]);
}

// Words [a, b) of a cue as one line, ending in an ellipsis when `dots`. The word at `hi` (an
// index into the cue) takes `hiColor`.
static CTLineRef cap_line_dots(NSArray<NSString *> *words, NSUInteger a, NSUInteger b, CTFontRef font, CGColorRef color,
    CGColorRef hiColor, long hi, BOOL dots) {
    NSMutableString *text = [NSMutableString string];
    NSRange hr = NSMakeRange(NSNotFound, 0);
    for (NSUInteger i = a; i < b; i++) {
        if (i > a) [text appendString:@" "];
        if ((long)i == hi) hr = NSMakeRange(text.length, words[i].length);
        [text appendString:words[i]];
    }
    if (dots) [text appendString:@"\u2026"];
    NSMutableAttributedString *s = [[NSMutableAttributedString alloc] initWithString:text attributes:@{
        (id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorAttributeName: (__bridge id)color}];
    if (hr.location != NSNotFound && hiColor) [s addAttribute:(id)kCTForegroundColorAttributeName value:(__bridge id)hiColor range:hr];
    return CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)s);
}

static CTLineRef cap_line(NSArray<NSString *> *words, NSUInteger a, NSUInteger b, CTFontRef font, CGColorRef color,
    CGColorRef hiColor, long hi) {
    return cap_line_dots(words, a, b, font, color, hiColor, hi, NO);
}

static double cap_width(NSArray<NSString *> *words, NSUInteger a, NSUInteger b, CTFontRef font, CGColorRef color) {
    CTLineRef l = cap_line(words, a, b, font, color, NULL, -1);
    double w = CTLineGetTypographicBounds(l, NULL, NULL, NULL);
    CFRelease(l);
    return w;
}

// `line` cut to `maxW` with an ellipsis in `color` when it is wider (consumes `line`).
static CTLineRef cap_fit(CTLineRef line, double maxW, CTFontRef font, CGColorRef color) {
    if (CTLineGetTypographicBounds(line, NULL, NULL, NULL) <= maxW + 0.5) return line;
    NSAttributedString *dots = [[NSAttributedString alloc] initWithString:@"\u2026" attributes:@{
        (id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorAttributeName: (__bridge id)color}];
    CTLineRef token = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)dots);
    CTLineRef cut = CTLineCreateTruncatedLine(line, maxW, kCTLineTruncationEnd, token);
    CFRelease(token);
    if (!cut) return line;
    CFRelease(line);
    return cut;
}

// Words [a, b) as a line no wider than `maxW`: whole words are dropped from the end for an
// ellipsis; a single word that is still too wide is cut inside.
static CTLineRef cap_line_fit(NSArray<NSString *> *words, NSUInteger a, NSUInteger b, CTFontRef font, CGColorRef color,
    CGColorRef hiColor, long hi, double maxW) {
    CTLineRef line = cap_line(words, a, b, font, color, hiColor, hi);
    if (CTLineGetTypographicBounds(line, NULL, NULL, NULL) <= maxW + 0.5) return line;
    for (NSUInteger m = b - 1; m > a; m--) {
        CTLineRef cut = cap_line_dots(words, a, m, font, color, hiColor, hi, YES);
        if (CTLineGetTypographicBounds(cut, NULL, NULL, NULL) <= maxW + 0.5) { CFRelease(line); return cut; }
        CFRelease(cut);
    }
    return cap_fit(line, maxW, font, color);
}

// Renders cue `cue` with word `hi` highlighted (-1 for none) at exact canvas pixels.
//
// Layout: one line when it fits; else two lines split where the longer one is shortest (a
// balanced pair reads better than a full line over a stub); else the font shrinks down to 70%;
// else the first line takes what fits and the second ends in an ellipsis.
static RedframeCaption *caption_render(RedframeStyle *st, NSArray<NSString *> *words, long hi) {
    NSUInteger n = words.count;
    double base = st.capSize;
    double padX0 = 0.42, padY0 = 0.22;
    CGColorRef color = CGColorCreateSRGB(((st.capColor >> 16) & 255) / 255.0, ((st.capColor >> 8) & 255) / 255.0, (st.capColor & 255) / 255.0, 1);
    CGColorRef hiColor = hi >= 0 ? CGColorCreateSRGB(((st.capHi >> 16) & 255) / 255.0, ((st.capHi >> 8) & 255) / 255.0, (st.capHi & 255) / 255.0, 1) : NULL;
    double size = base;
    CTFontRef font = NULL;
    NSUInteger split = n; // first line is [0, split); split == n means one line
    for (int pass = 0; pass < 4; pass++) {
        if (font) CFRelease(font);
        font = cap_font(size);
        // One pixel spare: the block's width is the text's rounded up.
        double maxW = st.capMaxW - 2 * round(padX0 * size) - 1;
        double full = cap_width(words, 0, n, font, color);
        double worst = full;
        split = n;
        if (full > maxW && n > 1) {
            for (NSUInteger k = 1; k < n; k++) {
                double m = MAX(cap_width(words, 0, k, font, color), cap_width(words, k, n, font, color));
                // The first best split wins: on a tie the first line is the shorter one, and a
                // caption that widens downward sits better.
                if (m < worst) { worst = m; split = k; }
            }
        }
        if (worst <= maxW + 0.5) break;
        double min = 0.7 * base;
        if (size <= min + 1e-6) {
            if (n > 1) {
                // Greedy: the first line takes all the words that fit (at least one).
                split = 1;
                while (split + 1 < n && cap_width(words, 0, split + 1, font, color) <= maxW) split++;
            }
            break;
        }
        // Widths scale with the size (optical sizes shift them a little, hence the loop).
        size = MAX(min, size * maxW / worst * 0.999);
    }
    double padX = round(padX0 * size), padY = round(padY0 * size);
    double maxW = st.capMaxW - 2 * padX - 1;
    CTLineRef lines[2] = {NULL, NULL};
    int nl = split < n ? 2 : 1;
    lines[0] = cap_line_fit(words, 0, split, font, color, hiColor, hi, maxW);
    if (nl == 2) lines[1] = cap_line_fit(words, split, n, font, color, hiColor, hi, maxW);
    double lw[2] = {0, 0}, textW = 0;
    for (int i = 0; i < nl; i++) {
        lw[i] = CTLineGetTypographicBounds(lines[i], NULL, NULL, NULL);
        textW = MAX(textW, lw[i]);
    }
    double asc = CTFontGetAscent(font), desc = CTFontGetDescent(font);
    double lineAdv = round(asc + desc);
    double bw = ceil(textW) + 2 * padX, bh = nl * lineAdv + 2 * padY;
    // Room around the block for the shadow style's shadow.
    double sp = st.capStyle == 1 ? ceil(0.6 * size) : 1;
    size_t iw = (size_t)(bw + 2 * sp), ih = (size_t)(bh + 2 * sp);
    CGContextRef g = CGBitmapContextCreate(NULL, iw, ih, 8, 0, srgb(), (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    RedframeCaption *cap = nil;
    if (g) {
        CGContextSetShouldSmoothFonts(g, false);
        CGContextSetShouldSubpixelQuantizeFonts(g, false);
        CGContextSetTextMatrix(g, CGAffineTransformIdentity);
        if (st.capStyle == 0) {
            double r = MIN(0.32 * size, bh / 2);
            CGPathRef p = CGPathCreateWithRoundedRect(CGRectMake(sp, sp, bw, bh), r, r, NULL);
            CGContextSetRGBFillColor(g, 0, 0, 0, 0.62);
            CGContextAddPath(g, p);
            CGContextFillPath(g);
            CGPathRelease(p);
        }
        CGPoint at[2];
        for (int i = 0; i < nl; i++) at[i] = CGPointMake(sp + round((bw - lw[i]) / 2), sp + bh - padY - round(asc) - i * lineAdv);
        if (st.capStyle == 1) {
            // Shadows only: the text goes far off the bitmap and its shadow is offset back, so the
            // glyphs themselves are drawn once, crisp, afterwards.
            const double away = 20000;
            struct { double dy, blur, a; } passes[2] = {{0.05 * size, 0.38 * size, 0.55}, {0.02 * size, 0.09 * size, 0.75}};
            for (int k = 0; k < 2; k++) {
                CGColorRef sc = CGColorCreateSRGB(0, 0, 0, passes[k].a);
                CGContextSetShadowWithColor(g, CGSizeMake(away, -passes[k].dy), passes[k].blur, sc);
                CGColorRelease(sc);
                for (int i = 0; i < nl; i++) {
                    CGContextSetTextPosition(g, at[i].x - away, at[i].y);
                    CTLineDraw(lines[i], g);
                }
            }
            CGContextSetShadowWithColor(g, CGSizeZero, 0, NULL);
        }
        for (int i = 0; i < nl; i++) {
            CGContextSetTextPosition(g, at[i].x, at[i].y);
            CTLineDraw(lines[i], g);
        }
        CGImageRef img = CGBitmapContextCreateImage(g);
        CGContextRelease(g);
        if (img) {
            cap = [[RedframeCaption alloc] init];
            cap.image = [CIImage imageWithCGImage:img];
            CGImageRelease(img);
            cap.bx = sp;
            cap.by = sp;
            cap.bw = bw;
            cap.bh = bh;
            cap.size = size;
        }
    }
    for (int i = 0; i < nl; i++) CFRelease(lines[i]);
    CFRelease(font);
    CGColorRelease(color);
    if (hiColor) CGColorRelease(hiColor);
    return cap;
}

// The rendered caption for cue `cue` with word `hi` highlighted (-1 for none), from the style's
// small cache when it was drawn lately. Thread safe: the preview and an export can share it.
// A small most-recently-used cache of rendered overlays (captions, key groups). Thread safe.
static RedframeCaption *overlay_cached(NSMutableArray *cache, NSString *key) {
    @synchronized (cache) {
        for (NSUInteger i = cache.count; i-- > 0;) {
            RedframeCaption *c = cache[i];
            if ([c.key isEqualToString:key]) {
                if (i + 1 != cache.count) { [cache removeObjectAtIndex:i]; [cache addObject:c]; }
                return c;
            }
        }
    }
    return nil;
}

static void overlay_keep(NSMutableArray *cache, RedframeCaption *c, NSString *key) {
    c.key = key;
    @synchronized (cache) {
        [cache addObject:c];
        while (cache.count > CAP_CACHE_MAX) [cache removeObjectAtIndex:0];
    }
}

static RedframeCaption *caption_for(RedframeStyle *st, long cue, long hi) {
    NSString *key = [NSString stringWithFormat:@"%ld|%ld", cue, hi];
    RedframeCaption *c = overlay_cached(st.capCache, key);
    if (c) return c;
    c = caption_render(st, st.capWords[cue], hi);
    if (c) overlay_keep(st.capCache, c, key);
    return c;
}

// The caption layer on the canvas (Core Image coordinates), or nil when no caption shows.
// `block` gets the caption block where it is drawn this frame, and `shown` its fade.
static CIImage *caption_layer(RedframeStyle *st, const double *spec, CGRect *block, double *shown) {
    *block = CGRectNull;
    *shown = 0;
    if (!st.capOn) return nil;
    double show = spec[F_CAP_SHOW], fc = spec[F_CAP_CUE];
    if (!(show >= 0.002) || !(fc >= 0) || fc >= (double)st.capWords.count) return nil;
    long cue = (long)fc;
    NSArray<NSString *> *words = st.capWords[cue];
    BOOL any = NO;
    for (NSString *w in words) any = any || w.length > 0;
    if (!any) return nil;
    show = MIN(show, 1);
    double fw = spec[F_CAP_WORD];
    long hi = st.capHlOn && st.capHl[cue].boolValue && fw >= 0 && fw < (double)words.count ? (long)fw : -1;
    RedframeCaption *c = caption_for(st, cue, hi);
    if (!c) return nil;
    // Whole pixels keep the text crisp; it rises toward the center as it fades in.
    double rise = round((1 - show) * 0.25 * c.size);
    double x = round((st.W - c.bw) / 2) - c.bx;
    double y = st.capPos == 1 ? round(st.H - st.capMargin) - c.bh + rise - c.by : round(st.capMargin) - rise - c.by;
    *block = CGRectMake(x + c.bx, y + c.by, c.bw, c.bh);
    *shown = show;
    return with_alpha([c.image imageByApplyingTransform:CGAffineTransformMakeTranslation(x, y)], show);
}

// ---------------------------------------------------------------------------------------------
// The keyboard shortcut overlay
// ---------------------------------------------------------------------------------------------

// The rounded outline of one key cap.
static CGPathRef key_path(CGRect r, double radius) {
    return CGPathCreateWithRoundedRect(r, radius, radius, NULL);
}

// Renders the key group of cue `cue`: one dark rounded key per cap, then "×N" when the shortcut
// was pressed N times in a row. Same layout as a caption: the block (the keys and the count) at
// (bx, by) inside an image with room for the soft shadow.
static RedframeCaption *keys_render(RedframeStyle *st, long cue) {
    NSArray<NSString *> *caps = st.keyCaps[cue];
    long count = st.keyCounts[cue].longValue;
    double size = st.keySize;
    double ch = round(1.75 * size), padX = round(0.45 * size), gap = round(0.22 * size);
    double radius = 0.28 * ch;
    CTFontRef font = cap_font(size);
    CTFontRef small = cap_font(0.8 * size);
    CGColorRef white = CGColorCreateSRGB(1, 1, 1, 1);
    CGColorRef dim = CGColorCreateSRGB(1, 1, 1, 0.75);
    NSUInteger n = caps.count;
    CTLineRef lines[n ? n : 1];
    double tw[n ? n : 1], kw[n ? n : 1];
    double bw = 0;
    for (NSUInteger i = 0; i < n; i++) {
        lines[i] = cap_line(@[caps[i]], 0, 1, font, white, NULL, -1);
        tw[i] = CTLineGetTypographicBounds(lines[i], NULL, NULL, NULL);
        // Square for a glyph (⌘ is wide, so a glyph gets less padding), wider for a word
        // ("Space", "esc", "F5").
        __block NSUInteger glyphs = 0;
        [caps[i] enumerateSubstringsInRange:NSMakeRange(0, caps[i].length) options:NSStringEnumerationByComposedCharacterSequences
            usingBlock:^(NSString *s, NSRange r, NSRange e, BOOL *stop) { glyphs++; }];
        kw[i] = MAX(ch, ceil(tw[i]) + 2 * (glyphs > 1 ? padX : round(0.2 * size)));
        bw += kw[i] + (i ? gap : 0);
    }
    CTLineRef times = NULL;
    double timesW = 0, timesGap = round(0.32 * size);
    if (count > 1) {
        times = cap_line(@[[NSString stringWithFormat:@"\u00D7%ld", count]], 0, 1, small, dim, NULL, -1);
        timesW = ceil(CTLineGetTypographicBounds(times, NULL, NULL, NULL));
        bw += timesGap + timesW;
    }
    double bh = ch;
    double sp = ceil(0.6 * size);
    size_t iw = (size_t)(bw + 2 * sp), ih = (size_t)(bh + 2 * sp);
    CGContextRef g = CGBitmapContextCreate(NULL, iw, ih, 8, 0, srgb(), (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    RedframeCaption *out = nil;
    if (g) {
        CGContextSetShouldSmoothFonts(g, false);
        CGContextSetShouldSubpixelQuantizeFonts(g, false);
        CGContextSetTextMatrix(g, CGAffineTransformIdentity);
        // Glyphs sit on the optical middle of the key: cap height centered.
        double baseline = sp + round((bh - CTFontGetCapHeight(font)) / 2);
        double lw = MAX(1, round(size / 36));
        CGFloat comps[8] = {0.22, 0.22, 0.235, 0.90, 0.085, 0.085, 0.095, 0.90};
        CGGradientRef grad = CGGradientCreateWithColorComponents(srgb(), comps, NULL, 2);
        double x = sp;
        for (NSUInteger i = 0; i < n; i++) {
            CGRect r = CGRectMake(x, sp, kw[i], bh);
            CGPathRef p = key_path(r, radius);
            // A soft shadow under the key lifts it off busy pictures.
            CGColorRef sc = CGColorCreateSRGB(0, 0, 0, 0.35);
            CGContextSetShadowWithColor(g, CGSizeMake(0, -round(0.06 * size)), 0.3 * size, sc);
            CGColorRelease(sc);
            CGContextSetRGBFillColor(g, 0.08, 0.08, 0.09, 0.88);
            CGContextAddPath(g, p);
            CGContextFillPath(g);
            CGContextSetShadowWithColor(g, CGSizeZero, 0, NULL);
            // The fill: lighter at the top, like a lit key, over the shadowed base.
            CGContextSaveGState(g);
            CGContextAddPath(g, p);
            CGContextClip(g);
            CGContextSetBlendMode(g, kCGBlendModeCopy);
            CGContextDrawLinearGradient(g, grad, CGPointMake(0, sp + bh), CGPointMake(0, sp), 0);
            CGContextSetBlendMode(g, kCGBlendModeNormal);
            // A hairline border, brighter along the top edge.
            CGContextAddPath(g, p);
            CGContextSetLineWidth(g, 2 * lw);
            CGContextSetRGBStrokeColor(g, 1, 1, 1, 0.18);
            CGContextStrokePath(g);
            CGPathRef top = key_path(CGRectOffset(r, 0, -lw), radius);
            CGContextAddPath(g, p);
            CGContextAddPath(g, top);
            CGContextEOClip(g);
            CGContextSetRGBFillColor(g, 1, 1, 1, 0.10);
            CGContextAddPath(g, p);
            CGContextFillPath(g);
            CGPathRelease(top);
            CGContextRestoreGState(g);
            CGPathRelease(p);
            CGContextSetTextPosition(g, x + round((kw[i] - tw[i]) / 2), baseline);
            CTLineDraw(lines[i], g);
            x += kw[i] + gap;
        }
        CGGradientRelease(grad);
        if (times) {
            x += timesGap - gap;
            // Soft shadow so the count reads over bright pictures too.
            CGColorRef sc = CGColorCreateSRGB(0, 0, 0, 0.55);
            CGContextSetShadowWithColor(g, CGSizeMake(0, -round(0.04 * size)), 0.25 * size, sc);
            CGColorRelease(sc);
            CGContextSetTextPosition(g, x, baseline);
            CTLineDraw(times, g);
        }
        CGImageRef img = CGBitmapContextCreateImage(g);
        CGContextRelease(g);
        if (img) {
            out = [[RedframeCaption alloc] init];
            out.image = [CIImage imageWithCGImage:img];
            CGImageRelease(img);
            out.bx = sp;
            out.by = sp;
            out.bw = bw;
            out.bh = bh;
            out.size = size;
        }
    }
    for (NSUInteger i = 0; i < n; i++) CFRelease(lines[i]);
    if (times) CFRelease(times);
    CFRelease(font);
    CFRelease(small);
    CGColorRelease(white);
    CGColorRelease(dim);
    return out;
}

static RedframeCaption *keys_for(RedframeStyle *st, long cue) {
    NSString *key = [NSString stringWithFormat:@"%ld", cue];
    RedframeCaption *c = overlay_cached(st.keyCache, key);
    if (c) return c;
    c = keys_render(st, cue);
    if (c) overlay_keep(st.keyCache, c, key);
    return c;
}

// The key group on the canvas (Core Image coordinates), or nil when none shows. A caption on the
// same side (`capBlock`, drawn this frame with fade `capShow`) pushes the group past it; the
// push follows the caption's fade, so the keys glide instead of jumping.
static CIImage *keys_layer(RedframeStyle *st, const double *spec, CGRect capBlock, double capShow) {
    if (!st.keyOn) return nil;
    double show = spec[F_KEY_SHOW], fc = spec[F_KEY_CUE];
    if (!(show >= 0.002) || !(fc >= 0) || fc >= (double)st.keyCaps.count) return nil;
    long cue = (long)fc;
    if (!st.keyCaps[cue].count) return nil;
    show = MIN(show, 1);
    RedframeCaption *c = keys_for(st, cue);
    if (!c) return nil;
    double edge = st.keyPos == 1 ? st.H - st.keyMargin : st.keyMargin;
    if (!CGRectIsNull(capBlock) && st.capPos == st.keyPos) {
        double gap = 0.35 * st.keySize;
        double past = st.keyPos == 1 ? CGRectGetMinY(capBlock) - gap : CGRectGetMaxY(capBlock) + gap;
        double f = MIN(1, capShow / 0.6);
        f = f * f * (3 - 2 * f);
        // Only ever away from the edge: a caption that sits beyond the margin needs no room.
        if (st.keyPos == 1 ? past < edge : past > edge) edge += (past - edge) * f;
    }
    double x = round((st.W - c.bw) / 2) - c.bx;
    double y = st.keyPos == 1 ? round(edge) - c.bh - c.by : round(edge) - c.by;
    CGAffineTransform t = CGAffineTransformMakeTranslation(x, y);
    if (show < 0.999) {
        // Scale in around the group's center: 0.92 -> 1.
        double k = 0.92 + 0.08 * show;
        double cx = x + c.bx + c.bw / 2, cy = y + c.by + c.bh / 2;
        t = CGAffineTransformConcat(t, CGAffineTransformMake(k, 0, 0, k, cx * (1 - k), cy * (1 - k)));
    }
    return with_alpha([c.image imageByApplyingTransform:t], show);
}

static CIImage *compose(RedframeStyle *st, CIImage *src, const double *spec, CIImage *cam, CIImage *camMask) {
    double W = st.W, H = st.H;
    CGRect canvas = CGRectMake(0, 0, W, H);
    CGRect c = st.content;
    CIImage *scene = st.base;
    src = apply_marks(st, src);
    CGRect k = st.crop;
    if (src && (k.origin.x > 0.0005 || k.origin.y > 0.0005 || k.size.width < 0.9995 || k.size.height < 0.9995)) {
        // Crop the source first (Core Image's origin is the bottom left).
        CGRect e = src.extent;
        CGRect r = CGRectMake(e.origin.x + k.origin.x * e.size.width, e.origin.y + (1 - k.origin.y - k.size.height) * e.size.height,
            k.size.width * e.size.width, k.size.height * e.size.height);
        src = [src imageByCroppingToRect:CGRectIntegral(r)];
    }
    if (src) {
        CGRect e = src.extent;
        double sx = c.size.width / MAX(e.size.width, 1), sy = c.size.height / MAX(e.size.height, 1);
        CIImage *fit = [src imageByApplyingTransform:CGAffineTransformConcat(
            CGAffineTransformMakeTranslation(-e.origin.x, -e.origin.y),
            CGAffineTransformConcat(CGAffineTransformMakeScale(sx, sy), CGAffineTransformMakeTranslation(c.origin.x, c.origin.y)))];
        fit = [fit imageByCroppingToRect:c];
        if (st.radius > 0.5) {
            CIFilter *b = [CIFilter filterWithName:@"CIBlendWithAlphaMask"];
            [b setValue:fit forKey:kCIInputImageKey];
            [b setValue:[CIImage emptyImage] forKey:kCIInputBackgroundImageKey];
            [b setValue:st.mask forKey:kCIInputMaskImageKey];
            fit = b.outputImage;
        }
        scene = [fit imageByCompositingOverImage:scene];
    }
    // Content-space mapping for overlays: fractions of the recording to canvas pixels.
    double kx = c.size.width, ky = c.size.height;
    CIImage *overlay = nil;
    if (st.ripples) {
        for (int i = 0; i < MAX_RIPPLES; i++) {
            double p = spec[F_RIPPLES + i * 3 + 2];
            if (p < 0 || p >= 1) continue;
            CGPoint at = CGPointMake(c.origin.x + spec[F_RIPPLES + i * 3] * kx, c.origin.y + (1 - spec[F_RIPPLES + i * 3 + 1]) * ky);
            double grow = 1 - pow(1 - p, 3);
            double r = st.rippleSize * (0.3 + 0.7 * grow);
            double a = pow(1 - p, 1.6);
            CIImage *rp = ripple(at, r, a, st.rippleColor);
            overlay = overlay ? [rp imageByCompositingOverImage:overlay] : rp;
        }
    }
    double alpha = spec[F_CUR_ALPHA];
    if (st.showCursor && alpha > 0.002) {
        RedframeCursorSprite *sp = st.cursors[@((uint32_t)spec[F_CUR_SHAPE])];
        if (!sp) sp = st.cursors.count ? nil : fallback_cursor();
        if (!sp && st.cursors.count) sp = st.cursors.allValues.firstObject;
        if (sp && sp.h > 0) {
            CGRect ie = sp.image.extent;
            // Points -> recording pixels -> canvas pixels, times the cursor size.
            double px_per_pt = st.srcScale * (kx / st.srcW) * spec[F_CUR_SCALE];
            double k = sp.h * px_per_pt / MAX(ie.size.height, 1);
            CGPoint tip = CGPointMake(c.origin.x + spec[F_CUR_X] * kx, c.origin.y + (1 - spec[F_CUR_Y]) * ky);
            double hx = sp.hx * px_per_pt, hy = sp.hy * px_per_pt;
            double h = ie.size.height * k;
            CIImage *cur = [sp.image imageByApplyingTransform:CGAffineTransformConcat(
                CGAffineTransformMakeScale(k, k), CGAffineTransformMakeTranslation(tip.x - hx, tip.y - (h - hy)))];
            // Motion blur along fast moves.
            double vx = spec[F_CUR_VX] * kx / 60.0, vy = -spec[F_CUR_VY] * ky / 60.0;
            double speed = hypot(vx, vy);
            if (st.blur > 0.01 && speed > 2.0) {
                double radius = MIN(speed * 0.55 * st.blur, 40.0 * st.blur * (H / 1080.0) + 1);
                CIFilter *mb = [CIFilter filterWithName:@"CIMotionBlur"];
                [mb setValue:[cur imageByClampingToExtent] forKey:kCIInputImageKey];
                [mb setValue:@(radius) forKey:kCIInputRadiusKey];
                [mb setValue:@(atan2(vy, vx)) forKey:kCIInputAngleKey];
                CGRect grown = CGRectInset(cur.extent, -radius - 2, -radius - 2);
                cur = [mb.outputImage imageByCroppingToRect:grown];
            }
            cur = with_alpha(cur, alpha);
            overlay = overlay ? [cur imageByCompositingOverImage:overlay] : cur;
        }
    }
    if (overlay) scene = [[overlay imageByCroppingToRect:c] imageByCompositingOverImage:scene];
    // The camera: show 1/zoom of the canvas around its center (top-left fractions).
    double z = MAX(spec[F_ZOOM], 1.0);
    if (z > 1.0001) {
        double vw = W / z, vh = H / z;
        double x0 = spec[F_CAM_X] * W - vw / 2;
        double y0 = H - (spec[F_CAM_Y] * H + vh / 2);
        scene = [scene imageByApplyingTransform:CGAffineTransformConcat(
            CGAffineTransformMakeTranslation(-x0, -y0), CGAffineTransformMakeScale(z, z))];
    }
    // The facecam goes over the zoomed picture, so it keeps its size while the screen zooms.
    CIImage *face = face_layer(st, spec, cam, camMask);
    if (face) scene = [face imageByCompositingOverImage:scene];
    // Captions go over everything, in canvas pixels: the zoom does not move them.
    // They blend in sRGB, as CoreText and designers expect: in Core Image's linear space a 0.62
    // black box looks washed out over bright pictures and the glyph edges look thin.
    // The keyboard shortcuts join them, past the caption when both are on one side.
    CGRect capBlock;
    double capShow;
    CIImage *caption = caption_layer(st, spec, &capBlock, &capShow);
    CIImage *keys = keys_layer(st, spec, capBlock, capShow);
    if (keys) caption = caption ? [keys imageByCompositingOverImage:caption] : keys;
    if (caption) {
        CGColorSpaceRef cs = srgb();
        scene = [[[caption imageByColorMatchingWorkingSpaceToColorSpace:cs]
            imageByCompositingOverImage:[scene imageByColorMatchingWorkingSpaceToColorSpace:cs]]
            imageByColorMatchingColorSpaceToWorkingSpace:cs];
    }
    return [scene imageByCroppingToRect:canvas];
}

// ---------------------------------------------------------------------------------------------
// Compositions from Blood's pieces
// ---------------------------------------------------------------------------------------------

typedef struct {
    AVMutableComposition *comp;
    AVMutableAudioMix *mix;
    AVMutableCompositionTrack *video;
    NSArray<AVMutableCompositionTrack *> *audio;
    // For each audio track, its kind (TRACK_SYSTEM, TRACK_MIC or TRACK_CLICKS); and the
    // fast-forwarded stretches, which are silent. With these the mix can be made again for new volumes.
    NSArray<NSNumber *> *mics;
    NSArray<NSValue *> *mutes;
    // The facecam (camera.mov) on the same timeline, or nil when there is none, and the output
    // stretches where it has frames. Readers fill the holes with blank frames, so these decide.
    AVMutableCompositionTrack *camera;
    NSArray<NSValue *> *cameraSpans;
} Built;

static AVURLAsset *g_asset;
static NSString *g_asset_path;
// The isolated voice (`voice.m4a`) that stands in for the microphone track, or nil. The asset
// is kept too: a track does not keep its asset alive.
static AVURLAsset *g_voice_asset;
static AVAssetTrack *g_voice;
// The facecam (`camera.mov` next to the recording), its asset kept alive the same way, and the
// orientation that shows it upright. Its time t is the recording's time t.
static AVURLAsset *g_cam_asset;
static AVAssetTrack *g_cam;
static CGImagePropertyOrientation g_cam_orient = kCGImagePropertyOrientationUp;
// The stretches of the camera track that hold frames (CMTimeRange values, in order). The track
// starts with an empty edit when the camera came up after the screen; inserting that edit as
// part of a time range would show the first frame early, so only these stretches are used.
static NSArray<NSValue *> *g_cam_spans;

// The stretches of `t` that hold media, in track time.
static NSArray<NSValue *> *track_spans(AVAssetTrack *t) {
    NSMutableArray<NSValue *> *spans = [NSMutableArray array];
    for (AVAssetTrackSegment *s in t.segments) {
        if (!s.empty && s.timeMapping.target.duration.value > 0) [spans addObject:[NSValue valueWithCMTimeRange:s.timeMapping.target]];
    }
    return spans;
}

static BOOL spans_have(NSArray<NSValue *> *spans, CMTime t) {
    for (NSValue *v in spans) if (CMTimeRangeContainsTime(v.CMTimeRangeValue, t)) return YES;
    return NO;
}

// The camera starts a moment after the screen: it takes a few frames to turn on (about 40-60
// ms). Its first frame stands in for that short gap, so the face shows from the first frame.
// Longer gaps (the camera was really off) stay empty.
static const double CAM_LEAD_MAX = 0.5;

// The gap before the facecam's first frame, in recording time; 0 when there is none, or when
// it is too long to fill.
static CMTime cam_lead(void) {
    if (!g_cam_spans.count) return kCMTimeZero;
    CMTime first = g_cam_spans.firstObject.CMTimeRangeValue.start;
    double s = CMTimeGetSeconds(first);
    return s > 1e-6 && s <= CAM_LEAD_MAX ? first : kCMTimeZero;
}

// 1 when the facecam has a frame at recording time `t` (its first frame covers the lead).
static BOOL cam_has(CMTime t) {
    CMTime lead = cam_lead();
    if (CMTimeCompare(t, lead) < 0 && CMTimeGetSeconds(t) >= 0 && lead.value > 0) return YES;
    return spans_have(g_cam_spans, t);
}

// Uses the audio file at `path` in place of the open recording's microphone track in the preview
// and exports (it starts where the microphone track starts). An empty path uses the microphone
// track itself. Returns 1 when the file is in use.
uint64_t redframe_media_voice(const uint8_t *p, size_t n) {
    @autoreleasepool {
    NSString *path = redframe_str(p, n);
    g_voice = nil;
    g_voice_asset = nil;
    if (!path.length) return 0;
    g_voice_asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    g_voice = [g_voice_asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!g_voice) g_voice_asset = nil;
    return g_voice ? 1 : 0;
    }
}

// ---------------------------------------------------------------------------------------------
// Click sounds
// ---------------------------------------------------------------------------------------------
//
// Redframe makes its own click sound, so it is free to use in any video. Each sound is a short
// noise burst over a few fast-decaying tones: a crisp "tick" for a press and a softer, lower
// "tock" for a release, lower again for the right button. Five small pitch changes of each keep
// fast clicking from sounding mechanical. All of them sit in one mono WAV file, each in a slot
// of CLICK_SLOT samples, and the composition takes each click from its slot.

enum { CLICK_RATE = 48000, CLICK_SLOT = 3840 /* 80 ms */, CLICK_VARIANTS = 5, CLICK_KINDS = 4 };
static AVURLAsset *g_click_asset;
static AVAssetTrack *g_click;

typedef struct { double freq, decay, gain; } ClickTone;

// Writes one sound into `out` (CLICK_SLOT samples): `up` is a release, `pitch` scales every tone.
static void click_synth(float *out, BOOL up, double pitch, uint32_t seed) {
    static const ClickTone down_tones[] = {{3200, 0.0035, 0.35}, {1250, 0.009, 0.30}, {190, 0.016, 0.25}};
    static const ClickTone up_tones[] = {{2300, 0.0025, 0.25}, {900, 0.007, 0.22}, {150, 0.012, 0.15}};
    const ClickTone *tones = up ? up_tones : down_tones;
    double noise_gain = up ? 0.25 : 0.5, noise_decay = up ? 0.0006 : 0.0008;
    double last = 0;
    for (int i = 0; i < CLICK_SLOT; i++) {
        double t = (double)i / CLICK_RATE;
        seed = seed * 1664525u + 1013904223u;
        double white = (double)(seed >> 8) / (double)(1u << 24) * 2.0 - 1.0;
        // The difference of white noise leans high: a crisp edge with no rumble.
        double v = (white - last) * 0.5 * noise_gain * exp(-t / noise_decay);
        last = white;
        for (int k = 0; k < 3; k++) v += sin(2 * M_PI * tones[k].freq * pitch * t) * tones[k].gain * exp(-t / tones[k].decay);
        // A 0.5 ms fade in and a 2 ms fade out: no pop at either end.
        double fin = fmin(1.0, i / 24.0), fout = fmin(1.0, (CLICK_SLOT - 1 - i) / 96.0);
        out[i] = (float)(v * fin * fout * (up ? 0.85 : 1.0));
    }
}

static os_unfair_lock g_click_lock = OS_UNFAIR_LOCK_INIT;
static AVAssetTrack *click_track_locked(void);

// The click sounds' track, made on first use in the temporary folder (and again if the system
// cleaned it away). Nil when it cannot be written. The preview and an export both call it.
static AVAssetTrack *click_track(void) {
    os_unfair_lock_lock(&g_click_lock);
    AVAssetTrack *t = click_track_locked();
    os_unfair_lock_unlock(&g_click_lock);
    return t;
}

static AVAssetTrack *click_track_locked(void) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"redframe-clicks-2.wav"];
    BOOL there = [[NSFileManager defaultManager] fileExistsAtPath:path];
    if (g_click && there) return g_click;
    g_click = nil;
    g_click_asset = nil;
    if (!there) {
        static const double pitches[CLICK_VARIANTS] = {0.97, 0.985, 1.0, 1.015, 1.03};
        size_t n = (size_t)CLICK_KINDS * CLICK_VARIANTS * CLICK_SLOT;
        float *pcm = calloc(n, sizeof(float));
        if (!pcm) return nil;
        for (int kind = 0; kind < CLICK_KINDS; kind++) {
            for (int v = 0; v < CLICK_VARIANTS; v++) {
                double pitch = pitches[v] * (kind >= 2 ? 0.84 : 1.0);
                click_synth(pcm + (size_t)(kind * CLICK_VARIANTS + v) * CLICK_SLOT, kind % 2 == 1, pitch, 0x9e3779b9u * (uint32_t)(kind * CLICK_VARIANTS + v + 1));
            }
        }
        // The press peaks at -9 dBFS; the editor's volume (0.5 by default) brings it lower.
        float peak = 0;
        for (size_t i = 0; i < n; i++) peak = fmaxf(peak, fabsf(pcm[i]));
        float scale = peak > 0 ? 0.355f / peak : 1;
        NSMutableData *wav = [NSMutableData dataWithLength:44 + n * 2];
        uint8_t *h = wav.mutableBytes;
        uint32_t data_len = (uint32_t)(n * 2), riff_len = 36 + data_len, fmt_len = 16, rate = CLICK_RATE, byte_rate = CLICK_RATE * 2;
        uint16_t pcm_fmt = 1, channels = 1, align = 2, bits = 16;
        memcpy(h, "RIFF", 4); memcpy(h + 4, &riff_len, 4); memcpy(h + 8, "WAVEfmt ", 8);
        memcpy(h + 16, &fmt_len, 4); memcpy(h + 20, &pcm_fmt, 2); memcpy(h + 22, &channels, 2);
        memcpy(h + 24, &rate, 4); memcpy(h + 28, &byte_rate, 4); memcpy(h + 32, &align, 2); memcpy(h + 34, &bits, 2);
        memcpy(h + 36, "data", 4); memcpy(h + 40, &data_len, 4);
        int16_t *d = (int16_t *)(h + 44);
        for (size_t i = 0; i < n; i++) d[i] = (int16_t)lrintf(fmaxf(-1, fminf(1, pcm[i] * scale)) * 32767);
        free(pcm);
        // Written whole, then moved in place: a second process never reads half a file.
        NSString *tmp = [path stringByAppendingFormat:@".%d", getpid()];
        if (![wav writeToFile:tmp atomically:NO]) return nil;
        if (rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) != 0) { unlink(tmp.fileSystemRepresentation); return nil; }
    }
    g_click_asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    g_click = [g_click_asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!g_click) g_click_asset = nil;
    return g_click;
}

// Audio track kinds in a composition, for the mix.
enum { TRACK_SYSTEM = 0, TRACK_MIC = 1, TRACK_CLICKS = 2 };

// The most click tracks: one track cannot hold sounds that overlap, so each sound goes on the
// first track that is free at its time. A sound with no free track (a fourth sound within 80
// ms) is left out.
enum { CLICK_TRACKS = 3 };

// Adds the click sounds `ev` (output time, kind pairs, in time order) to `comp`, each cut short
// at `total` (the output's length). The new tracks go on `audio` and `kinds`.
static void add_clicks(AVMutableComposition *comp, NSMutableArray *audio, NSMutableArray<NSNumber *> *kinds, const double *ev, size_t n, CMTime total) {
    if (n < 2) return;
    AVAssetTrack *src = click_track();
    if (!src) return;
    int64_t end_all = CMTimeConvertScale(total, CLICK_RATE, kCMTimeRoundingMethod_RoundTowardZero).value;
    AVMutableCompositionTrack *tracks[CLICK_TRACKS] = {nil};
    int64_t ends[CLICK_TRACKS] = {0};
    for (size_t i = 0; i + 2 <= n; i += 2) {
        int64_t at = llround(ev[i] * CLICK_RATE);
        int kind = (int)ev[i + 1];
        if (at < 0 || kind < 0 || kind >= CLICK_KINDS) continue;
        int64_t len = MIN((int64_t)CLICK_SLOT, end_all - at);
        if (len < CLICK_RATE / 200) continue; // under 5 ms
        int k = 0;
        while (k < CLICK_TRACKS && tracks[k] && ends[k] > at) k++;
        if (k == CLICK_TRACKS) continue;
        if (!tracks[k]) {
            tracks[k] = [comp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            [audio addObject:tracks[k]];
            [kinds addObject:@(TRACK_CLICKS)];
        }
        if (at > ends[k]) [tracks[k] insertEmptyTimeRange:CMTimeRangeMake(CMTimeMake(ends[k], CLICK_RATE), CMTimeMake(at - ends[k], CLICK_RATE))];
        // The variant follows the sound's place in the list, so the preview and the export match.
        int64_t slot = (int64_t)kind * CLICK_VARIANTS + (int64_t)((i / 2 * 3) % CLICK_VARIANTS);
        CMTimeRange from = CMTimeRangeMake(CMTimeMake(slot * CLICK_SLOT, CLICK_RATE), CMTimeMake(len, CLICK_RATE));
        if ([tracks[k] insertTimeRange:from ofTrack:src atTime:CMTimeMake(at, CLICK_RATE) error:nil]) ends[k] = at + len;
        else if (at > ends[k]) ends[k] = at;
    }
}

static BOOL is_mic_track(AVAssetTrack *t) {
    return t.formatDescriptions.count &&
        CMAudioFormatDescriptionGetStreamBasicDescription((__bridge CMAudioFormatDescriptionRef)t.formatDescriptions[0])->mChannelsPerFrame == 1;
}

// The audio mix: each track at the system, microphone or click volume. The recorded tracks are
// silent in fast-forwarded stretches (sped-up audio is noise); click sounds are not sped up.
static AVMutableAudioMix *make_mix(NSArray<AVMutableCompositionTrack *> *audio, NSArray<NSNumber *> *kinds, NSArray<NSValue *> *mutes, double sys_vol, double mic_vol, double click_vol) {
    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
    NSMutableArray *params = [NSMutableArray array];
    for (NSUInteger k = 0; k < audio.count; k++) {
        int kind = kinds[k].intValue;
        double vol = kind == TRACK_CLICKS ? click_vol : kind == TRACK_MIC ? mic_vol : sys_vol;
        AVMutableAudioMixInputParameters *p = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:audio[k]];
        [p setVolume:vol atTime:kCMTimeZero];
        if (kind == TRACK_CLICKS) { [params addObject:p]; continue; }
        for (NSValue *m in mutes) {
            CMTimeRange r = m.CMTimeRangeValue;
            [p setVolume:0 atTime:r.start];
            [p setVolume:vol atTime:CMTimeRangeGetEnd(r)];
        }
        [params addObject:p];
    }
    mix.inputParameters = params;
    return mix;
}

static Built build_composition(AVAsset *asset, const double *pieces, size_t n, const double *clicks, size_t clicks_n, double sys_vol, double mic_vol, double click_vol) {
    Built b = {0};
    AVMutableComposition *comp = [AVMutableComposition composition];
    AVAssetTrack *srcVideo = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    NSArray<AVAssetTrack *> *srcAudio = [asset tracksWithMediaType:AVMediaTypeAudio];
    AVMutableCompositionTrack *v = srcVideo ? [comp addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid] : nil;
    NSMutableArray *audio = [NSMutableArray array];
    for (NSUInteger i = 0; i < srcAudio.count; i++) {
        [audio addObject:[comp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid]];
    }
    // The isolated voice replaces the microphone track when one is set.
    AVAssetTrack *voice = g_voice;
    NSUInteger micIx = NSNotFound;
    for (NSUInteger k = 0; k < srcAudio.count; k++) if (is_mic_track(srcAudio[k])) { micIx = k; break; }
    if (micIx == NSNotFound) voice = nil;
    AVAssetTrack *srcCam = g_cam;
    NSArray<NSValue *> *camSpans = g_cam_spans;
    AVMutableCompositionTrack *cam = srcCam ? [comp addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid] : nil;
    BOOL camUsed = NO;
    // The lead before the camera's first frame, and that frame's length (it is held over the lead).
    CMTime lead = srcCam ? cam_lead() : kCMTimeZero;
    CMTime leadFrame = kCMTimeZero;
    if (lead.value > 0) {
        leadFrame = CMTIME_IS_NUMERIC(srcCam.minFrameDuration) && srcCam.minFrameDuration.value > 0 ? srcCam.minFrameDuration : CMTimeMake(1, 30);
        CMTime spanLen = camSpans.firstObject.CMTimeRangeValue.duration;
        if (CMTimeCompare(leadFrame, spanLen) > 0) leadFrame = spanLen;
    }
    const int32_t TS = 600000;
    CMTime at = kCMTimeZero;
    NSMutableArray<NSValue *> *mutes = [NSMutableArray array];
    for (size_t i = 0; i + 3 <= n; i += 3) {
        double s0 = pieces[i], s1 = pieces[i + 1], speed = pieces[i + 2];
        if (s1 - s0 < 0.0005 || speed <= 0) continue;
        CMTimeRange src = CMTimeRangeMake(CMTimeMakeWithSeconds(s0, TS), CMTimeMakeWithSeconds(s1 - s0, TS));
        if (srcVideo) {
            CMTimeRange clip = CMTimeRangeGetIntersection(src, srcVideo.timeRange);
            if (clip.duration.value > 0) [v insertTimeRange:clip ofTrack:srcVideo atTime:at error:nil];
            else [v insertEmptyTimeRange:CMTimeRangeMake(at, src.duration)];
        }
        for (NSUInteger k = 0; k < srcAudio.count; k++) {
            CMTimeRange clip = CMTimeRangeGetIntersection(src, srcAudio[k].timeRange);
            if (clip.duration.value > 0) {
                CMTime off = CMTimeSubtract(clip.start, src.start);
                if (voice && k == micIx) {
                    // The voice file's time 0 is the microphone track's start.
                    CMTimeRange vr = CMTimeRangeMake(CMTimeSubtract(clip.start, srcAudio[k].timeRange.start), clip.duration);
                    vr = CMTimeRangeGetIntersection(vr, voice.timeRange);
                    if (vr.duration.value > 0) [audio[k] insertTimeRange:vr ofTrack:voice atTime:CMTimeAdd(at, off) error:nil];
                } else {
                    [audio[k] insertTimeRange:clip ofTrack:srcAudio[k] atTime:CMTimeAdd(at, off) error:nil];
                }
            }
        }
        if (cam) {
            // The camera may start late, end early or have holes. Empty edits fill the rest of
            // the piece, so the track stays exactly in step with the screen and scales with it.
            CMTime filled = kCMTimeZero; // into the piece
            // The lead before the camera's first frame: that frame, held.
            CMTimeRange gap = CMTimeRangeGetIntersection(src, CMTimeRangeMake(kCMTimeZero, lead));
            if (lead.value > 0 && gap.duration.value > 0) {
                CMTime off = CMTimeSubtract(gap.start, src.start);
                CMTimeRange first = CMTimeRangeMake(camSpans.firstObject.CMTimeRangeValue.start, leadFrame);
                if ([cam insertTimeRange:first ofTrack:srcCam atTime:CMTimeAdd(at, off) error:nil]) {
                    [cam scaleTimeRange:CMTimeRangeMake(CMTimeAdd(at, off), leadFrame) toDuration:gap.duration];
                    camUsed = YES;
                    filled = CMTimeAdd(off, gap.duration);
                }
            }
            for (NSValue *span in camSpans) {
                CMTimeRange clip = CMTimeRangeGetIntersection(src, span.CMTimeRangeValue);
                if (clip.duration.value <= 0) continue;
                CMTime off = CMTimeSubtract(clip.start, src.start);
                if (CMTimeGetSeconds(CMTimeSubtract(off, filled)) > 1e-6)
                    [cam insertEmptyTimeRange:CMTimeRangeMake(CMTimeAdd(at, filled), CMTimeSubtract(off, filled))];
                if ([cam insertTimeRange:clip ofTrack:srcCam atTime:CMTimeAdd(at, off) error:nil]) camUsed = YES;
                filled = CMTimeAdd(off, clip.duration);
            }
            if (CMTimeGetSeconds(CMTimeSubtract(src.duration, filled)) > 1e-6)
                [cam insertEmptyTimeRange:CMTimeRangeMake(CMTimeAdd(at, filled), CMTimeSubtract(src.duration, filled))];
        }
        CMTime outLen = CMTimeMakeWithSeconds((s1 - s0) / speed, TS);
        if (fabs(speed - 1.0) > 1e-6) {
            CMTimeRange range = CMTimeRangeMake(at, src.duration);
            [v scaleTimeRange:range toDuration:outLen];
            [cam scaleTimeRange:range toDuration:outLen];
            for (AVMutableCompositionTrack *a in audio) [a scaleTimeRange:range toDuration:outLen];
            if (speed >= 2.5) [mutes addObject:[NSValue valueWithCMTimeRange:CMTimeRangeMake(at, outLen)]];
        }
        at = CMTimeAdd(at, outLen);
    }
    NSMutableArray<NSNumber *> *mics = [NSMutableArray array];
    for (NSUInteger k = 0; k < audio.count; k++) [mics addObject:@(is_mic_track(srcAudio[k]) ? TRACK_MIC : TRACK_SYSTEM)];
    add_clicks(comp, audio, mics, clicks, clicks_n, at);
    b.comp = comp;
    b.mix = make_mix(audio, mics, mutes, sys_vol, mic_vol, click_vol);
    b.mics = mics;
    b.mutes = mutes;
    b.video = v;
    b.audio = audio;
    // A camera track with no frames in the edit only costs work: drop it.
    if (cam && !camUsed) { [comp removeTrack:cam]; cam = nil; }
    if (cam) cam.preferredTransform = srcCam.preferredTransform;
    b.camera = cam;
    b.cameraSpans = cam ? track_spans(cam) : nil;
    return b;
}

// The preview's current item output and its last decoded source frame.
static AVPlayerItemVideoOutput *g_output;
static CVPixelBufferRef g_last_src;

// ---------------------------------------------------------------------------------------------
// The facecam in the preview
// ---------------------------------------------------------------------------------------------
//
// With a camera track, the player item gets a video composition whose compositor passes the
// screen frame through untouched and keeps the camera frame it was handed for the same
// composition time. redframe_preview_render then takes the camera frame for the exact time of the
// screen frame it shows, so the two never drift apart, during playback or seeks.

// The player composes frames about 0.2 s ahead of the screen (12 to 15 frames at 60 fps), so
// the ring has room for well over that. Frames already shown are dropped on every lookup, so it
// only holds the frames in flight, not 48 camera frames.
enum { CAM_RING = 48 };
typedef struct {
    CMTime t;
    CVPixelBufferRef pb; // NULL: no camera frame at this time
    CFTypeRef mask;      // its person mask (a retained CIImage), when the look wanted one
    uint64_t seq;        // insertion order; 0 = free
} CamSlot;
static CamSlot g_cam_ring[CAM_RING];
static uint64_t g_cam_seq;
static os_unfair_lock g_cam_lock = OS_UNFAIR_LOCK_INIT;
// Bumped for every new player item, so a late frame from the old item is not kept.
static _Atomic(uint64_t) g_cam_gen;
// The last camera frame matched to the shown screen frame, its time and its person mask.
static CVPixelBufferRef g_last_cam;
static double g_last_cam_t;
static CIImage *g_last_cam_mask;
// The preview look's background mode (0 none, 1 blur, 2 remove): the compositor makes the
// person masks ahead of time, on its own thread, when it is not 0.
static _Atomic(int) g_preview_face_bg;
// The current item composites the camera, at this frame duration (seconds); 0 when it does not.
static double g_cam_fd;
static RedframeSeg *g_preview_seg;

static void cam_slot_free(CamSlot *s) {
    if (s->pb) CVPixelBufferRelease(s->pb);
    if (s->mask) CFRelease(s->mask);
    *s = (CamSlot){0};
}

static void cam_ring_clear(void) {
    os_unfair_lock_lock(&g_cam_lock);
    for (int i = 0; i < CAM_RING; i++) cam_slot_free(&g_cam_ring[i]);
    os_unfair_lock_unlock(&g_cam_lock);
}

static void cam_ring_put(uint64_t gen, CMTime t, CVPixelBufferRef pb, CIImage *mask) {
    os_unfair_lock_lock(&g_cam_lock);
    if (gen == atomic_load(&g_cam_gen)) {
        // A frame drawn again (a seek back to the same time) replaces its old entry; else a free
        // slot, else the oldest entry (after a seek, the frames composed for the old position).
        int at = -1, oldest = 0;
        for (int i = 0; i < CAM_RING && at < 0; i++) if (g_cam_ring[i].seq && CMTimeCompare(g_cam_ring[i].t, t) == 0) at = i;
        for (int i = 0; i < CAM_RING && at < 0; i++) if (!g_cam_ring[i].seq) at = i;
        for (int i = 1; i < CAM_RING && at < 0; i++) if (g_cam_ring[i].seq < g_cam_ring[oldest].seq) oldest = i;
        if (at < 0) at = oldest;
        cam_slot_free(&g_cam_ring[at]);
        g_cam_ring[at] = (CamSlot){t, pb ? CVPixelBufferRetain(pb) : NULL, pb && mask ? CFBridgingRetain(mask) : NULL, ++g_cam_seq};
    }
    os_unfair_lock_unlock(&g_cam_lock);
}

// The camera frame stashed for composition time `t` (retained, or NULL for none): the exact
// time, else the newest one at or before it within one frame duration. Entries more than two
// frames older than `t` are shown already and dropped.
static CVPixelBufferRef cam_ring_get(CMTime t, double fd, CIImage **mask) {
    CVPixelBufferRef out = NULL;
    double want = CMTimeGetSeconds(t), best = -1;
    os_unfair_lock_lock(&g_cam_lock);
    int hit = -1;
    for (int i = 0; i < CAM_RING; i++) {
        if (!g_cam_ring[i].seq) continue;
        if (CMTimeCompare(g_cam_ring[i].t, t) == 0) { hit = i; best = want; continue; }
        double at = CMTimeGetSeconds(g_cam_ring[i].t);
        if (best != want && at <= want + 1e-6 && want - at < fd && at > best) { best = at; hit = i; }
    }
    *mask = nil;
    if (hit >= 0 && g_cam_ring[hit].pb) {
        out = CVPixelBufferRetain(g_cam_ring[hit].pb);
        if (g_cam_ring[hit].mask) *mask = (__bridge CIImage *)g_cam_ring[hit].mask;
    }
    for (int i = 0; i < CAM_RING; i++) {
        if (g_cam_ring[i].seq && CMTimeGetSeconds(g_cam_ring[i].t) < want - 2 * fd) cam_slot_free(&g_cam_ring[i]);
    }
    os_unfair_lock_unlock(&g_cam_lock);
    return out;
}

// The one instruction of a camera composition: which track is the screen, which the camera.
@interface RedframeFaceInstruction : NSObject <AVVideoCompositionInstruction>
@property(nonatomic) CMTimeRange timeRange;
@property(nonatomic) BOOL enablePostProcessing;
@property(nonatomic) BOOL containsTweening;
@property(nonatomic, strong) NSArray<NSValue *> *requiredSourceTrackIDs;
@property(nonatomic) CMPersistentTrackID passthroughTrackID;
@property(nonatomic) CMPersistentTrackID screenID, cameraID;
// Where the camera track has frames (composition time); elsewhere it hands over blank ones.
@property(nonatomic, strong) NSArray<NSValue *> *cameraSpans;
@property(nonatomic) uint64_t gen;
@end

@implementation RedframeFaceInstruction
@end

// Passes the screen frame through and stashes the camera frame for the same time.
@interface RedframeFaceCompositor : NSObject <AVVideoCompositing>
@end

@implementation RedframeFaceCompositor {
    // The last screen frame, shown again where the screen track has a hole.
    CVPixelBufferRef _lastScreen;
    // Person segmentation for this item's camera frames.
    RedframeSeg *_seg;
}

- (void)dealloc {
    if (_lastScreen) CVPixelBufferRelease(_lastScreen);
}

- (NSDictionary *)sourcePixelBufferAttributes { return bgra_attrs(); }

- (NSDictionary *)requiredPixelBufferAttributesForRenderContext { return bgra_attrs(); }

- (void)renderContextChanged:(AVVideoCompositionRenderContext *)newRenderContext {}

- (void)startVideoCompositionRequest:(AVAsynchronousVideoCompositionRequest *)r {
    RedframeFaceInstruction *ins = (RedframeFaceInstruction *)r.videoCompositionInstruction;
    CVPixelBufferRef screen = [r sourceFrameByTrackID:ins.screenID];
    // Stashed before the frame is finished, so it is there when the output hands the frame on.
    CVPixelBufferRef cam = spans_have(ins.cameraSpans, r.compositionTime) ? [r sourceFrameByTrackID:ins.cameraID] : NULL;
    // The person mask is made here, off the main thread and ahead of display, so it matches its
    // frame exactly and the preview's redraws never wait for Vision.
    CIImage *mask = nil;
    if (cam && atomic_load(&g_preview_face_bg)) {
        @synchronized (self) {
            if (!_seg) _seg = seg_new(NO);
            mask = seg_mask(_seg, cam, NULL, CMTimeGetSeconds(r.compositionTime),
                CGRectMake(0, 0, CVPixelBufferGetWidth(cam), CVPixelBufferGetHeight(cam)));
        }
    }
    cam_ring_put(ins.gen, r.compositionTime, cam, mask);
    @synchronized (self) {
        if (screen) {
            if (_lastScreen) CVPixelBufferRelease(_lastScreen);
            _lastScreen = CVPixelBufferRetain(screen);
        }
        CVPixelBufferRef out = _lastScreen;
        if (out) {
            [r finishWithComposedVideoFrame:out];
            return;
        }
    }
    // Nothing shown yet: a black frame.
    CVPixelBufferRef blank = [r.renderContext newPixelBuffer];
    if (!blank) { [r finishWithError:[NSError errorWithDomain:@"redframe" code:1 userInfo:nil]]; return; }
    CVPixelBufferLockBaseAddress(blank, 0);
    memset(CVPixelBufferGetBaseAddress(blank), 0, CVPixelBufferGetBytesPerRow(blank) * CVPixelBufferGetHeight(blank));
    CVPixelBufferUnlockBaseAddress(blank, 0);
    [r finishWithComposedVideoFrame:blank];
    CVPixelBufferRelease(blank);
}

- (void)cancelAllPendingVideoCompositionRequests {}
@end

// Forgets the camera frames the preview holds.
static void cam_preview_clear(void) {
    cam_ring_clear();
    if (g_last_cam) { CVPixelBufferRelease(g_last_cam); g_last_cam = NULL; }
    g_last_cam_mask = nil;
    g_cam_fd = 0;
    g_preview_seg = nil;
}

// Forgets the open facecam (a still, or a recording without one).
static void cam_close(void) {
    g_cam = nil;
    g_cam_asset = nil;
    g_cam_spans = nil;
    g_cam_orient = kCGImagePropertyOrientationUp;
    cam_preview_clear();
}

// Opens `camera.mov` next to the recording at `path`, if there is one.
static void cam_open(NSString *path) {
    cam_close();
    NSString *cp = [[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"camera.mov"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:cp]) return;
    AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:cp] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetTrack *t = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!t || t.timeRange.duration.value <= 0) return;
    NSArray<NSValue *> *spans = track_spans(t);
    if (!spans.count) return;
    g_cam_spans = spans;
    g_cam_asset = a;
    g_cam = t;
    g_cam_orient = orientation_of(t.preferredTransform);
}

static void timeline_forget(void);

// Opens the recording movie. Returns 1 on success. `info` receives duration, width, height and
// the number of audio tracks; with room for six, also 1 when a facecam (`camera.mov`) is there
// (else 0) and the facecam's aspect (width / height, upright; 0 without one).
uint64_t redframe_media_open(const uint8_t *p, size_t n, double *info, size_t info_n) {
    @autoreleasepool {
    NSString *path = redframe_str(p, n);
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetTrack *v = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!v) return 0;
    redframe_still_close();
    timeline_forget();
    if (g_last_src) { CVPixelBufferRelease(g_last_src); g_last_src = NULL; }
    g_output = nil;
    g_voice = nil;
    g_voice_asset = nil;
    g_asset = asset;
    g_asset_path = path;
    cam_open(path);
    if (info && info_n >= 4) {
        info[0] = CMTimeGetSeconds(asset.duration);
        info[1] = v.naturalSize.width;
        info[2] = v.naturalSize.height;
        info[3] = [asset tracksWithMediaType:AVMediaTypeAudio].count;
    }
    if (info && info_n >= 6) {
        info[4] = g_cam ? 1 : 0;
        CGSize cs = g_cam ? CGRectApplyAffineTransform(CGRectMake(0, 0, g_cam.naturalSize.width, g_cam.naturalSize.height), g_cam.preferredTransform).size : CGSizeZero;
        info[5] = cs.height > 0 ? fabs(cs.width) / fabs(cs.height) : 0;
    }
    return 1;
    }
}

// ---------------------------------------------------------------------------------------------
// The preview player
// ---------------------------------------------------------------------------------------------

static AVPlayer *g_player;
static RedframeStyle *g_preview_style;
static CVPixelBufferPoolRef g_pool;
static size_t g_pool_w, g_pool_h;
// The part of the canvas the preview shows (fractions from the top left) and the pixel size it
// is drawn at. The whole canvas by default; a smaller rect zooms in.
static CGRect g_view = {{0, 0}, {1, 1}};
static size_t g_view_w, g_view_h;
// The last preview frames handed to the UI.
static CVPixelBufferRef g_shown[3];
static int g_shown_next;
static BOOL g_seeking;
static double g_seek_pending = -1;
static double g_seek_target = 0;
static uint64_t g_seek_gen;
static id g_end_observer;
static double g_pending_rate;

// A new player item takes about 50 to 150 ms to show its first frame. A drag (a trim, or the
// edge of a speed-up or a cut) sends an edit on each pointer move, faster than that. If each
// edit replaced the item at once, no item would ever show a frame, and the preview would stay
// frozen until the pointer stopped. So until the newest item shows its first frame (or for at
// most TL_WAIT seconds), a new edit waits, and a newer edit replaces the waiting one.
static const double TL_WAIT = 0.3;
static BOOL g_tl_awaiting;  // the newest item has not shown a frame yet
static double g_tl_built;   // when it was made
static BOOL g_tl_pending;   // an edit waits
static BOOL g_tl_timer;     // a timer will put the waiting edit in
static NSData *g_tl_pieces, *g_tl_clicks;
static double g_tl_sys, g_tl_mic, g_tl_click, g_tl_at;

static void seek_now(double t);

static void seek_done(void) {
    g_seeking = NO;
    if (g_seek_pending >= 0) {
        double t = g_seek_pending;
        g_seek_pending = -1;
        seek_now(t);
    } else {
        redframe_post(@"seeked");
    }
}

static void seek_now(double t) {
    g_seeking = YES;
    g_seek_target = t;
    uint64_t gen = ++g_seek_gen;
    [g_player seekToTime:CMTimeMakeWithSeconds(t, 600000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Ignore a completion from an older seek: a newer one is in flight. The current seek
            // clears the flag even when cancelled, so the preview never stays stuck.
            if (gen != g_seek_gen) return;
            seek_done();
        });
    }];
}

// Rebuilds the preview from `pieces` (src_start, src_end, speed triples) and the click sounds
// (output time, kind pairs), and seeks to `at` (output seconds).
// The preview item's audio tracks, which are the microphone, and its silent stretches: what a
// volume change needs to make a new mix.
static NSArray<AVMutableCompositionTrack *> *g_mix_audio;
static NSArray<NSNumber *> *g_mix_mics;
static NSArray<NSValue *> *g_mix_mutes;

// New volumes for the preview, while it keeps playing: only its audio mix changes.
void redframe_preview_volumes(double sys_vol, double mic_vol, double click_vol) {
    if (g_tl_pending) {
        g_tl_sys = sys_vol;
        g_tl_mic = mic_vol;
        g_tl_click = click_vol;
    }
    @autoreleasepool {
    AVPlayerItem *item = g_player.currentItem;
    if (!item || !g_mix_audio) return;
    item.audioMix = make_mix(g_mix_audio, g_mix_mics, g_mix_mutes, sys_vol, mic_vol, click_vol);
    }
}

static uint64_t timeline_apply(const double *pieces, size_t n, const double *clicks, size_t clicks_n,
    double sys_vol, double mic_vol, double click_vol, double at);

static void timeline_drop_pending(void) {
    g_tl_pending = NO;
    g_tl_pieces = nil;
    g_tl_clicks = nil;
}

// Forgets a waiting edit and the newest item's wait (a new recording, or the editor closed).
static void timeline_forget(void) {
    timeline_drop_pending();
    g_tl_awaiting = NO;
}

// Puts the waiting edit in, if there is one.
static void timeline_flush(void) {
    if (!g_tl_pending) return;
    NSData *p = g_tl_pieces, *c = g_tl_clicks;
    timeline_drop_pending();
    timeline_apply(p.bytes, p.length / sizeof(double), c.bytes, c.length / sizeof(double), g_tl_sys, g_tl_mic, g_tl_click, g_tl_at);
}

// Rebuilds the preview from `pieces` and the click sounds, and seeks to `at`. While the newest
// item has not shown its first frame, the edit waits (see TL_WAIT). Returns 1 when the edit is
// taken.
uint64_t redframe_preview_timeline(const double *pieces, size_t n, const double *clicks, size_t clicks_n,
    double sys_vol, double mic_vol, double click_vol, double at) {
    if (!g_asset) return 0;
    double wait = g_tl_awaiting && g_player.currentItem ? TL_WAIT - (CACurrentMediaTime() - g_tl_built) : 0;
    if (wait <= 0) {
        timeline_drop_pending();
        return timeline_apply(pieces, n, clicks, clicks_n, sys_vol, mic_vol, click_vol, at);
    }
    g_tl_pieces = [NSData dataWithBytes:pieces length:n * sizeof(double)];
    g_tl_clicks = [NSData dataWithBytes:clicks length:clicks_n * sizeof(double)];
    g_tl_sys = sys_vol;
    g_tl_mic = mic_vol;
    g_tl_click = click_vol;
    g_tl_at = at;
    g_tl_pending = YES;
    // The first frame may never come (the editor stopped drawing): the edit goes in anyway.
    if (!g_tl_timer) {
        g_tl_timer = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            g_tl_timer = NO;
            @autoreleasepool { timeline_flush(); }
        });
    }
    return 1;
}

static uint64_t timeline_apply(const double *pieces, size_t n, const double *clicks, size_t clicks_n,
    double sys_vol, double mic_vol, double click_vol, double at) {
    @autoreleasepool {
    if (!g_asset) return 0;
    Built b = build_composition(g_asset, pieces, n, clicks, clicks_n, sys_vol, mic_vol, click_vol);
    g_mix_audio = b.audio;
    g_mix_mics = b.mics;
    g_mix_mutes = b.mutes;
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:b.comp];
    item.audioMix = b.mix;
    item.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
    // A new item: camera frames stashed for the old one no longer apply.
    atomic_fetch_add(&g_cam_gen, 1);
    cam_ring_clear();
    g_cam_fd = 0;
    if (b.camera && b.video) {
        // Without a camera the item stays exactly as before: no video composition at all.
        AVAssetTrack *sv = [g_asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        double fps = sv.nominalFrameRate > 61 ? 120 : 60;
        RedframeFaceInstruction *ins = [[RedframeFaceInstruction alloc] init];
        ins.timeRange = CMTimeRangeMake(kCMTimeZero, b.comp.duration);
        ins.containsTweening = YES;
        ins.passthroughTrackID = kCMPersistentTrackID_Invalid;
        ins.requiredSourceTrackIDs = @[@(b.video.trackID), @(b.camera.trackID)];
        ins.screenID = b.video.trackID;
        ins.cameraID = b.camera.trackID;
        ins.cameraSpans = b.cameraSpans;
        ins.gen = atomic_load(&g_cam_gen);
        AVMutableVideoComposition *vc = [AVMutableVideoComposition videoComposition];
        vc.customVideoCompositorClass = [RedframeFaceCompositor class];
        vc.frameDuration = CMTimeMake(1, (int32_t)fps);
        vc.renderSize = sv.naturalSize;
        vc.instructions = @[ins];
        item.videoComposition = vc;
        g_cam_fd = 1.0 / fps;
    }
    g_output = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:redframe_metal_bgra_attrs()];
    g_output.suppressesPlayerRendering = YES;
    [item addOutput:g_output];
    BOOL wasPlaying = g_player && g_player.rate != 0;
    if (!g_player) {
        g_player = [AVPlayer playerWithPlayerItem:item];
        g_player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    } else {
        [g_player pause];
        [g_player replaceCurrentItemWithPlayerItem:item];
    }
    if (g_end_observer) [[NSNotificationCenter defaultCenter] removeObserver:g_end_observer];
    g_end_observer = [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
        object:item queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) { redframe_post(@"ended"); }];
    g_seek_pending = -1;
    seek_now(at);
    g_tl_awaiting = YES;
    g_tl_built = CACurrentMediaTime();
    if (wasPlaying) [g_player play];
    if (g_pending_rate > 0) { g_player.rate = g_pending_rate; g_pending_rate = 0; }
    return 1;
    }
}

void redframe_player_play(double rate) {
    if (!g_player) { g_pending_rate = rate > 0 ? rate : 1.0; return; }
    g_player.rate = rate > 0 ? rate : 1.0;
}

void redframe_player_pause(void) { g_pending_rate = 0; [g_player pause]; }

uint64_t redframe_player_playing(void) { return g_player && g_player.rate != 0 ? 1 : 0; }

// Seeks the preview to `t` output seconds. Seeks requested while one runs collapse into the
// latest, so scrubbing stays responsive.
void redframe_player_seek(double t) {
    @autoreleasepool {
    if (!g_player) return;
    // The waiting edit's times are not the current item's: it seeks there when it goes in.
    if (g_tl_pending) { g_tl_at = t; return; }
    if (g_seeking) {
        g_seek_pending = t;
        g_seek_target = t;
        return;
    }
    seek_now(t);
    }
}

// The output time on screen now.
double redframe_player_time(void) {
    @autoreleasepool {
    if (!g_player || !g_player.currentItem) return 0;
    if (g_tl_pending) return g_tl_at;
    if (g_seeking) return g_seek_target;
    if (g_player.rate == 0) return CMTimeGetSeconds(g_player.currentTime);
    CMTime t = [g_output itemTimeForHostTime:CACurrentMediaTime()];
    return CMTIME_IS_NUMERIC(t) ? CMTimeGetSeconds(t) : CMTimeGetSeconds(g_player.currentTime);
    }
}

// Sets the preview look (Blood's RenderStyle JSON at the preview's pixel size).
uint64_t redframe_preview_style(const uint8_t *p, size_t n) {
    @autoreleasepool {
    RedframeStyle *s = parse_style(redframe_str(p, n));
    if (!s) return 0;
    g_preview_style = s;
    atomic_store(&g_preview_face_bg, s.faceOn ? s.faceBg : 0);
    return 1;
    }
}

// Sets the preview's marks (a JSON array, as in the style's "marks"), without rebuilding the
// rest of the look, so dragging a mark stays smooth. Returns 1 on success.
uint64_t redframe_preview_marks(const uint8_t *p, size_t n) {
    @autoreleasepool {
    if (!g_preview_style) return 0;
    NSData *d = [redframe_str(p, n) dataUsingEncoding:NSUTF8StringEncoding];
    id marks = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    g_preview_style.marks = [marks isKindOfClass:[NSArray class]] ? marks : @[];
    g_preview_style.markOver = nil;
    g_preview_style.markHi = nil;
    g_preview_style.markDim = nil;
    g_preview_style.markSize = CGSizeZero;
    return 1;
    }
}

static CVPixelBufferRef pool_buffer(size_t w, size_t h) {
    if (!g_pool || g_pool_w != w || g_pool_h != h) {
        if (g_pool) CVPixelBufferPoolRelease(g_pool);
        g_pool = NULL;
        NSMutableDictionary *attrs = [redframe_metal_bgra_attrs() mutableCopy];
        attrs[(id)kCVPixelBufferWidthKey] = @(w);
        attrs[(id)kCVPixelBufferHeightKey] = @(h);
        CVPixelBufferPoolCreate(NULL, (__bridge CFDictionaryRef)@{(id)kCVPixelBufferPoolMinimumBufferCountKey: @4},
            (__bridge CFDictionaryRef)attrs, &g_pool);
        g_pool_w = w;
        g_pool_h = h;
    }
    CVPixelBufferRef pb = NULL;
    if (g_pool) CVPixelBufferPoolCreatePixelBuffer(NULL, g_pool, &pb);
    return pb;
}

// ---------------------------------------------------------------------------------------------
// Stills: the preview source and full-size output
// ---------------------------------------------------------------------------------------------

static CIImage *g_still;

static CIImage *load_image(NSString *path) {
    CIImage *img = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:path]];
    if (!img) return nil;
    // Decode once; every preview frame then reuses the pixels.
    CGImageRef cg = [ctx() createCGImage:img fromRect:img.extent format:kCIFormatRGBA8 colorSpace:srgb()];
    if (!cg) return img;
    CIImage *out = [CIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return out;
}

// Shows the still at `path` in the preview instead of a movie. Returns 1 on success.
uint64_t redframe_still_open(const uint8_t *p, size_t n) {
    @autoreleasepool {
    [g_player pause];
    cam_close();
    g_still = load_image(redframe_str(p, n));
    return g_still ? 1 : 0;
    }
}

void redframe_still_close(void) { g_still = nil; }

// Frees everything the preview holds once the editor closes: the player item, the decoded
// frames, the still, the cached background layer, the frame pool and Core Image's GPU caches.
// Full-size frames are large (about 20 MB each on a wide display), and without this they stay
// alive while Redframe waits in the menu bar. The next document rebuilds them on demand; the UI
// keeps its own reference to any frame it still shows.
void redframe_preview_release(void) {
    @autoreleasepool {
    [g_player pause];
    [g_player replaceCurrentItemWithPlayerItem:nil];
    timeline_forget();
    g_output = nil;
    if (g_last_src) { CVPixelBufferRelease(g_last_src); g_last_src = NULL; }
    cam_preview_clear();
    g_still = nil;
    g_preview_style = nil;
    g_view = CGRectMake(0, 0, 1, 1);
    for (int i = 0; i < 3; i++) {
        if (g_shown[i]) { CVPixelBufferRelease(g_shown[i]); g_shown[i] = NULL; }
    }
    if (g_pool) {
        CVPixelBufferPoolFlush(g_pool, kCVPixelBufferPoolFlushExcessBuffers);
        CVPixelBufferPoolRelease(g_pool);
        g_pool = NULL;
        g_pool_w = g_pool_h = 0;
    }
    [ctx() clearCaches];
    ctx_reset();
    }
}

static BOOL is_jpeg_path(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return [ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"];
}

// Writes `cg` as JPEG at `quality`. JPEG has no alpha: see-through parts go white.
static BOOL write_jpeg(CGImageRef cg, NSString *path, double quality, double dpi) {
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, 0, srgb(), (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    if (!c) return NO;
    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, w, h));
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), cg);
    CGImageRef flat = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    if (!flat) return NO;
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef d = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
    BOOL ok = NO;
    if (d) {
        CGImageDestinationAddImage(d, flat, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @(quality),
            (id)kCGImagePropertyDPIWidth: @(dpi), (id)kCGImagePropertyDPIHeight: @(dpi)});
        ok = CGImageDestinationFinalize(d);
        CFRelease(d);
    }
    CGImageRelease(flat);
    return ok && [data writeToFile:path atomically:YES];
}

// Writes `img` to `path` (PNG, or JPEG at `jpegQ` for a .jpg path) and/or puts it on the
// clipboard as PNG. `scale` is the source's points to pixels, recorded as DPI so the image
// pastes at its point size.
static uint64_t deliver(CIImage *img, CGRect canvas, NSString *path, uint64_t clipboard, double scale, double jpegQ) {
    CGImageRef cg = [ctx() createCGImage:img fromRect:canvas format:kCIFormatRGBA8 colorSpace:srgb()];
    if (!cg) return 0;
    if (path.length && is_jpeg_path(path) && !clipboard) {
        BOOL ok = write_jpeg(cg, path, jpegQ, 72.0 * MAX(scale, 1.0));
        CGImageRelease(cg);
        return ok ? 1 : 0;
    }
    NSMutableData *png = [NSMutableData data];
    CGImageDestinationRef d = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    BOOL ok = NO;
    if (d) {
        double dpi = 72.0 * MAX(scale, 1.0);
        CGImageDestinationAddImage(d, cg, (__bridge CFDictionaryRef)@{(id)kCGImagePropertyDPIWidth: @(dpi), (id)kCGImagePropertyDPIHeight: @(dpi)});
        ok = CGImageDestinationFinalize(d);
        CFRelease(d);
    }
    if (ok && path.length) ok = [png writeToFile:path atomically:YES];
    if (ok && clipboard) {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:cg];
        rep.size = NSMakeSize(CGImageGetWidth(cg) / MAX(scale, 1.0), CGImageGetHeight(cg) / MAX(scale, 1.0));
        [pb setData:png forType:NSPasteboardTypePNG];
        NSData *tiff = [rep TIFFRepresentation];
        if (tiff) [pb setData:tiff forType:NSPasteboardTypeTIFF];
    }
    CGImageRelease(cg);
    return ok ? 1 : 0;
}

/// A frame spec for a still: no camera move, no cursor, no ripples.
static void still_spec(double *spec) {
    for (int i = 0; i < SPEC_LEN; i++) spec[i] = 0;
    spec[F_ZOOM] = 1;
    for (int i = 0; i < MAX_RIPPLES; i++) spec[F_RIPPLES + i * 3 + 2] = -1;
    spec[F_CAP_CUE] = -1;
    spec[F_CAP_WORD] = -1;
    spec[F_KEY_CUE] = -1;
}

// Renders the still at `src` with the look in `style` (RenderStyle JSON at full size). Writes a
// PNG to `out` (when not empty) and/or copies it to the clipboard. Returns 1 on success.
uint64_t redframe_still_export(const uint8_t *sp, size_t sn, const uint8_t *jp, size_t jn, const uint8_t *op, size_t on, uint64_t clipboard, double scale) {
    @autoreleasepool {
    RedframeStyle *st = parse_style(redframe_str(jp, jn));
    CIImage *src = st ? [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:redframe_str(sp, sn)]] : nil;
    if (!src) return 0;
    double spec[SPEC_LEN];
    still_spec(spec);
    return deliver(compose(st, src, spec, nil, nil), CGRectMake(0, 0, st.W, st.H), redframe_str(op, on), clipboard, scale, st.jpegQ);
    }
}

// Renders one movie frame (source time `src_t`) with the look in `style` and the frame `spec`,
// all at full size. Writes a PNG to `out` and/or copies it. Returns 1 on success.
uint64_t redframe_frame_export(double src_t, const uint8_t *jp, size_t jn, const double *spec, size_t n, const uint8_t *op, size_t on, uint64_t clipboard, double scale) {
    @autoreleasepool {
    RedframeStyle *st = parse_style(redframe_str(jp, jn));
    if (!st || !g_asset || n < SPEC_LEN) return 0;
    AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:g_asset];
    gen.requestedTimeToleranceBefore = kCMTimeZero;
    gen.requestedTimeToleranceAfter = kCMTimeZero;
    CGImageRef frame = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(src_t, 600000) actualTime:NULL error:nil];
    if (!frame) return 0;
    CIImage *src = [CIImage imageWithCGImage:frame];
    // The facecam frame at the same moment, when the camera was running then.
    CGImageRef camFrame = NULL;
    CMTime at = CMTimeMakeWithSeconds(src_t, 600000);
    if (st.faceOn && g_cam && spec[F_FACE_SHOW] >= 0.002 && cam_has(at)) {
        AVAssetImageGenerator *cgen = [AVAssetImageGenerator assetImageGeneratorWithAsset:g_cam_asset];
        cgen.requestedTimeToleranceBefore = kCMTimeZero;
        cgen.requestedTimeToleranceAfter = kCMTimeZero;
        // Stored orientation: face_input turns the frame (and its mask) upright itself.
        cgen.appliesPreferredTrackTransform = NO;
        // Before the camera's first frame (the moment it took to turn on): that frame.
        CMTime ct = CMTimeCompare(at, cam_lead()) < 0 ? cam_lead() : at;
        camFrame = [cgen copyCGImageAtTime:ct actualTime:NULL error:nil];
    }
    CIImage *mask = nil;
    CIImage *cam = face_input(st, spec, NULL, camFrame, src_t, g_cam_orient, st.faceBg ? seg_new(YES) : nil, nil, &mask);
    uint64_t ok = deliver(compose(st, src, spec, cam, mask), CGRectMake(0, 0, st.W, st.H), redframe_str(op, on), clipboard, scale, st.jpegQ);
    CGImageRelease(frame);
    if (camFrame) CGImageRelease(camFrame);
    return ok;
    }
}

// Draws the preview frame for output time `t` with `spec`. Returns a CVPixelBufferRef for
// Blood to show (Redframe keeps it alive until a later call), or 0 when there is nothing yet.

void redframe_preview_view(double x, double y, double w, double h, uint64_t out_w, uint64_t out_h) {
    g_view = CGRectMake(x, y, w, h);
    g_view_w = (size_t)out_w;
    g_view_h = (size_t)out_h;
}

static BOOL view_zoomed(void) { return g_view.size.width < 0.9999 && g_view_w >= 2 && g_view_h >= 2; }

uint64_t redframe_preview_render(double t, const double *spec, size_t n) {
    @autoreleasepool {
    CVPixelBufferRef *shown = g_shown;
    RedframeStyle *st = g_preview_style;
    if (!st || n < SPEC_LEN) return 0;
    if (g_output) {
        CMTime it = CMTimeMakeWithSeconds(t, 600000);
        if ([g_output hasNewPixelBufferForItemTime:it]) {
            CMTime shownAt = kCMTimeInvalid;
            CVPixelBufferRef pb = [g_output copyPixelBufferForItemTime:it itemTimeForDisplay:g_cam_fd > 0 ? &shownAt : NULL];
            if (pb) {
                if (g_last_src) CVPixelBufferRelease(g_last_src);
                g_last_src = pb;
                g_tl_awaiting = NO;
                if (g_cam_fd > 0) {
                    // The camera frame the compositor saw with this very screen frame.
                    if (g_last_cam) CVPixelBufferRelease(g_last_cam);
                    CIImage *m = nil;
                    g_last_cam = CMTIME_IS_NUMERIC(shownAt) ? cam_ring_get(shownAt, g_cam_fd, &m) : NULL;
                    g_last_cam_mask = m;
                    g_last_cam_t = CMTIME_IS_NUMERIC(shownAt) ? CMTimeGetSeconds(shownAt) : t;
                }
            }
        }
    }
    // This frame stays on screen while the waiting edit's item gets ready.
    if (!g_tl_awaiting) timeline_flush();
    CIImage *src = g_still ?: (g_last_src ? [CIImage imageWithCVPixelBuffer:g_last_src] : nil);
    CIImage *cam = nil, *camMask = nil;
    if (!g_still && g_cam_fd > 0 && g_last_cam && st.faceOn) {
        if (st.faceBg && !g_preview_seg) g_preview_seg = seg_new(NO);
        // The compositor's mask when it made one; else (the look changed while paused) here.
        cam = face_input(st, spec, g_last_cam, NULL, g_last_cam_t, g_cam_orient, st.faceBg ? g_preview_seg : nil, g_last_cam_mask, &camMask);
    }
    CIImage *frame = compose(st, src, spec, cam, camMask);
    size_t ow = (size_t)st.W, oh = (size_t)st.H;
    if (view_zoomed()) {
        // Cut the view out of the canvas (Core Image's origin is the bottom left) and scale it
        // to the output. Past 2x, nearest sampling keeps pixels crisp for close inspection.
        CGRect r = CGRectMake(g_view.origin.x * st.W, (1 - g_view.origin.y - g_view.size.height) * st.H,
            g_view.size.width * st.W, g_view.size.height * st.H);
        double kx = g_view_w / MAX(r.size.width, 1), ky = g_view_h / MAX(r.size.height, 1);
        if (kx >= 2) frame = [frame imageBySamplingNearest];
        frame = [frame imageByApplyingTransform:CGAffineTransformConcat(
            CGAffineTransformMakeTranslation(-r.origin.x, -r.origin.y), CGAffineTransformMakeScale(kx, ky))];
        ow = g_view_w;
        oh = g_view_h;
    }
    CVPixelBufferRef out = pool_buffer(ow, oh);
    if (!out) return 0;
    [ctx() render:frame toCVPixelBuffer:out bounds:CGRectMake(0, 0, ow, oh) colorSpace:srgb()];
    // Keep the last few buffers alive; the UI retains the one it shows.
    if (shown[g_shown_next]) CVPixelBufferRelease(shown[g_shown_next]);
    shown[g_shown_next] = out;
    g_shown_next = (g_shown_next + 1) % 3;
    return (uint64_t)(uintptr_t)out;
    }
}

// ---------------------------------------------------------------------------------------------
// Hover preview: a library card plays its recording, muted, while the pointer rests on it
// ---------------------------------------------------------------------------------------------

static AVPlayer *g_hover_player;
static AVPlayerItemVideoOutput *g_hover_out;
static id g_hover_end;
static uint64_t g_hover_w, g_hover_h;
// The last frames handed to the UI. They stay alive until replaced, after the preview stops too:
// the card may still show one for a moment.
static CVPixelBufferRef g_hover_pb[3];
static int g_hover_next;

void redframe_hover_close(void) {
    if (g_hover_end) [[NSNotificationCenter defaultCenter] removeObserver:g_hover_end];
    g_hover_end = nil;
    [g_hover_player pause];
    g_hover_player = nil;
    g_hover_out = nil;
}

// Starts playing `path` muted and looping, for frames `w` x `h` pixels (filled and cropped like
// the card's thumbnail). Returns 1 when it opened.
uint64_t redframe_hover_open(const uint8_t *p, size_t n, uint64_t w, uint64_t h) {
    @autoreleasepool {
    redframe_hover_close();
    NSString *path = redframe_str(p, n);
    if (!path.length || w < 2 || h < 2 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return 0;
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:path]];
    AVPlayerItemVideoOutput *out = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:bgra_attrs()];
    [item addOutput:out];
    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.muted = YES;
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    __weak AVPlayer *weak = player;
    g_hover_end = [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
        object:item queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        [weak seekToTime:kCMTimeZero];
        [weak play];
    }];
    g_hover_player = player;
    g_hover_out = out;
    g_hover_w = w;
    g_hover_h = h;
    [player play];
    return 1;
    }
}

// The newest preview frame, or 0 when there is no new one.
uint64_t redframe_hover_frame(void) {
    @autoreleasepool {
    if (!g_hover_out) return 0;
    CMTime t = [g_hover_out itemTimeForHostTime:CACurrentMediaTime()];
    if (![g_hover_out hasNewPixelBufferForItemTime:t]) return 0;
    CVPixelBufferRef src = [g_hover_out copyPixelBufferForItemTime:t itemTimeForDisplay:NULL];
    if (!src) return 0;
    CIImage *img = aspect_fill([CIImage imageWithCVPixelBuffer:src], g_hover_w, g_hover_h);
    CVPixelBufferRef dst = NULL;
    if (CVPixelBufferCreate(NULL, g_hover_w, g_hover_h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)bgra_attrs(), &dst) != kCVReturnSuccess || !dst) {
        CVPixelBufferRelease(src);
        return 0;
    }
    [ctx() render:img toCVPixelBuffer:dst bounds:CGRectMake(0, 0, g_hover_w, g_hover_h) colorSpace:srgb()];
    CVPixelBufferRelease(src);
    if (g_hover_pb[g_hover_next]) CVPixelBufferRelease(g_hover_pb[g_hover_next]);
    g_hover_pb[g_hover_next] = dst;
    g_hover_next = (g_hover_next + 1) % 3;
    return (uint64_t)(uintptr_t)dst;
    }
}

// The main colors of a picture (a still, a wallpaper or one movie frame at `t`), for
// backgrounds that match it: k-means over a small copy. Writes up to `n / 2` pairs (0xRRGGBB,
// share of the picture from 0 to 1) to `out`, biggest share first, and returns how many.
uint64_t redframe_image_palette(const uint8_t *p, size_t pn, double t, double *out, size_t n) {
    @autoreleasepool {
    CIImage *img = bg_source(redframe_str(p, pn), t, 1024);
    if (!img || n < 2) return 0;
    enum { S = 48, K = 6 };
    CGRect e = img.extent;
    double k = S / MAX(MAX(e.size.width, e.size.height), 1);
    size_t w = (size_t)MAX(round(e.size.width * k), 1), h = (size_t)MAX(round(e.size.height * k), 1);
    CIImage *small = [[img imageByApplyingTransform:CGAffineTransformMakeTranslation(-e.origin.x, -e.origin.y)]
        imageByApplyingTransform:CGAffineTransformMakeScale(k, k)];
    uint8_t px[S * S * 4];
    memset(px, 0, sizeof px);
    [ctx() render:small toBitmap:px rowBytes:w * 4 bounds:CGRectMake(0, 0, w, h) format:kCIFormatRGBA8 colorSpace:srgb()];
    // Keep only solid pixels (a window shot has clear corners), packed to the front.
    size_t m = 0;
    for (size_t i = 0; i < w * h; i++) {
        if (px[i * 4 + 3] < 128) continue;
        memmove(&px[m * 4], &px[i * 4], 4);
        m++;
    }
    if (m == 0) return 0;
    double c[K][3], sum[K][4];
    // Seeds: the average, then each next seed as far as possible from the ones so far.
    double avg[3] = {0, 0, 0};
    for (size_t i = 0; i < m; i++) for (int ch = 0; ch < 3; ch++) avg[ch] += px[i * 4 + ch];
    for (int ch = 0; ch < 3; ch++) c[0][ch] = avg[ch] / m;
    int kk = 1;
    for (; kk < K; kk++) {
        double best = -1; size_t bi = 0;
        for (size_t i = 0; i < m; i++) {
            double dmin = 1e18;
            for (int q = 0; q < kk; q++) {
                double d = 0;
                for (int ch = 0; ch < 3; ch++) { double x = px[i * 4 + ch] - c[q][ch]; d += x * x; }
                dmin = MIN(dmin, d);
            }
            if (dmin > best) { best = dmin; bi = i; }
        }
        if (best < 400) break; // Every pixel is already close to a seed.
        for (int ch = 0; ch < 3; ch++) c[kk][ch] = px[bi * 4 + ch];
    }
    for (int it = 0; it < 10; it++) {
        memset(sum, 0, sizeof sum);
        for (size_t i = 0; i < m; i++) {
            double dmin = 1e18; int bq = 0;
            for (int q = 0; q < kk; q++) {
                double d = 0;
                for (int ch = 0; ch < 3; ch++) { double x = px[i * 4 + ch] - c[q][ch]; d += x * x; }
                if (d < dmin) { dmin = d; bq = q; }
            }
            for (int ch = 0; ch < 3; ch++) sum[bq][ch] += px[i * 4 + ch];
            sum[bq][3] += 1;
        }
        for (int q = 0; q < kk; q++) if (sum[q][3] > 0) for (int ch = 0; ch < 3; ch++) c[q][ch] = sum[q][ch] / sum[q][3];
    }
    // Biggest share first.
    int order[K];
    for (int q = 0; q < kk; q++) order[q] = q;
    for (int a = 0; a < kk; a++) for (int b = a + 1; b < kk; b++) if (sum[order[b]][3] > sum[order[a]][3]) { int x = order[a]; order[a] = order[b]; order[b] = x; }
    size_t got = 0;
    for (int a = 0; a < kk && got * 2 + 1 < n; a++) {
        int q = order[a];
        if (sum[q][3] <= 0) continue;
        uint32_t rgbv = ((uint32_t)lround(c[q][0]) << 16) | ((uint32_t)lround(c[q][1]) << 8) | (uint32_t)lround(c[q][2]);
        out[got * 2] = rgbv;
        out[got * 2 + 1] = sum[q][3] / m;
        got++;
    }
    return got;
    }
}

// ---------------------------------------------------------------------------------------------
// Export
// ---------------------------------------------------------------------------------------------

static _Atomic(double) g_export_progress;
static _Atomic(bool) g_export_cancel;
static _Atomic(bool) g_exporting;

double redframe_export_progress(void) { return atomic_load(&g_export_progress); }

void redframe_export_cancel(void) { atomic_store(&g_export_cancel, true); }

static void export_fail(NSString *path, NSString *msg) {
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    atomic_store(&g_exporting, false);
    redframe_post([NSString stringWithFormat:@"export-error %@", msg]);
}

// Exports the edited video. `frames` holds one spec per output frame at `fps`; `pieces`, the
// click sounds and the volumes describe the edit as for the preview. `format` 0 writes MP4 (H.264 + AAC), 1 writes
// an animated GIF, 2 writes MP4 (HEVC + AAC). `bitrate` is the video bits per second (0 for a
// generous default). Posts `export-done PATH` or `export-error MESSAGE`.
uint64_t redframe_export_start(const uint8_t *path_p, size_t path_n, const uint8_t *style_p, size_t style_n,
    const double *frames, size_t frames_n, uint64_t fps, uint64_t format, double bitrate,
    const double *pieces, size_t pieces_n, const double *clicks, size_t clicks_n, double sys_vol, double mic_vol, double click_vol) {
    if (atomic_load(&g_exporting) || !g_asset || fps == 0) return 0;
    NSString *path = redframe_str(path_p, path_n);
    RedframeStyle *st = parse_style(redframe_str(style_p, style_n));
    if (!st) return 0;
    NSData *specs = [NSData dataWithBytes:frames length:frames_n * sizeof(double)];
    NSData *pcs = [NSData dataWithBytes:pieces length:pieces_n * sizeof(double)];
    NSData *cls = [NSData dataWithBytes:clicks length:clicks_n * sizeof(double)];
    size_t count = frames_n / SPEC_LEN;
    AVAsset *asset = g_asset;
    // Decode the camera only when some frame shows the bubble.
    BOOL faceShown = NO;
    for (size_t i = 0; st.faceOn && g_cam && i < count && !faceShown; i++) faceShown = frames[i * SPEC_LEN + F_FACE_SHOW] >= 0.002;
    CGImagePropertyOrientation camOrient = g_cam_orient;
    atomic_store(&g_exporting, true);
    atomic_store(&g_export_cancel, false);
    atomic_store(&g_export_progress, 0.0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            Built b = build_composition(asset, pcs.bytes, pcs.length / sizeof(double), cls.bytes, cls.length / sizeof(double), sys_vol, mic_vol, click_vol);
            NSError *err = nil;
            // Video and audio use separate readers, so neither waits for the other.
            AVAssetReader *vreader = [AVAssetReader assetReaderWithAsset:b.comp error:&err];
            if (!vreader || !b.video) { export_fail(path, err.localizedDescription ?: @"cannot read the recording"); return; }
            AVAssetReaderTrackOutput *vout = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:b.video
                outputSettings:bgra_attrs()];
            vout.alwaysCopiesSampleData = NO;
            [vreader addOutput:vout];
            if (![vreader startReading]) { export_fail(path, vreader.error.localizedDescription ?: @"cannot read the recording"); return; }
            // The facecam has its own reader too: the screen can go seconds without a new frame
            // while the camera runs at a steady rate, and one reader would make them wait.
            AVAssetReader *creader = nil;
            AVAssetReaderTrackOutput *cout = nil;
            if (faceShown && b.camera) {
                creader = [AVAssetReader assetReaderWithAsset:b.comp error:nil];
                cout = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:b.camera outputSettings:bgra_attrs()];
                cout.alwaysCopiesSampleData = NO;
                if (creader && [creader canAddOutput:cout]) [creader addOutput:cout]; else { creader = nil; cout = nil; }
                if (creader && ![creader startReading]) { creader = nil; cout = nil; }
            }
            RedframeSeg *seg = cout && st.faceBg ? seg_new(SEG_EXPORT_ACCURATE) : nil;
            AVAssetReader *areader = nil;
            AVAssetReaderAudioMixOutput *aout = nil;
            if (format != 1 && b.audio.count) {
                areader = [AVAssetReader assetReaderWithAsset:b.comp error:nil];
                aout = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:b.audio audioSettings:@{
                    AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2,
                    AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsNonInterleaved: @NO, AVLinearPCMIsBigEndianKey: @NO}];
                aout.audioMix = b.mix;
                aout.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
                if (areader && [areader canAddOutput:aout]) [areader addOutput:aout]; else { areader = nil; aout = nil; }
                if (areader && ![areader startReading]) { areader = nil; aout = nil; }
            }
            const double *spec = specs.bytes;
            size_t W = (size_t)st.W, H = (size_t)st.H;
            double end = (double)count / fps;
            __block CVPixelBufferRef cur = NULL;
            __block CMSampleBufferRef next = [vout copyNextSampleBuffer];
            __block CVPixelBufferRef camCur = NULL;
            __block double camCurT = 0;
            __block CMSampleBufferRef camNext = [cout copyNextSampleBuffer];
            __block _Atomic(bool) aborted = false;
            // Advances the source to the newest frame at or before output time `t`.
            void (^advance)(double) = ^(double t) {
                if (atomic_load(&aborted)) return;
                while (next && CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(next)) <= t + 1e-4) {
                    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(next);
                    if (pb) { if (cur) CVPixelBufferRelease(cur); cur = CVPixelBufferRetain(pb); }
                    CFRelease(next);
                    next = [vout copyNextSampleBuffer];
                }
                while (camNext && CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(camNext)) <= t + 1e-4) {
                    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(camNext);
                    if (pb) {
                        if (camCur) CVPixelBufferRelease(camCur);
                        camCur = CVPixelBufferRetain(pb);
                        camCurT = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(camNext));
                    }
                    CFRelease(camNext);
                    camNext = [cout copyNextSampleBuffer];
                }
            };
            // The camera frame for output time `t` and its person mask, or nil. A frame far
            // behind `t` with the next one far ahead (or none) means the camera was not running.
            CIImage *(^faceAt)(double, const double *, CIImage **) = ^CIImage *(double t, const double *sp, CIImage **mask) {
                *mask = nil;
                if (!camCur || !spans_have(b.cameraSpans, CMTimeMakeWithSeconds(t, 600000))) return nil;
                double nextT = camNext ? CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(camNext)) : INFINITY;
                if (t - camCurT > 0.1 && nextT - camCurT > 0.5) return nil;
                return face_input(st, sp, camCur, NULL, camCurT, camOrient, seg, nil, mask);
            };
            void (^releaseAll)(void) = ^{
                if (next) { CFRelease(next); next = NULL; }
                if (cur) { CVPixelBufferRelease(cur); cur = NULL; }
                if (camNext) { CFRelease(camNext); camNext = NULL; }
                if (camCur) { CVPixelBufferRelease(camCur); camCur = NULL; }
                [vreader cancelReading];
                [creader cancelReading];
            };
            __block BOOL ok = YES;
            if (format == 1) {
                // Cap the GIF at 600 frames by keeping every `step`-th frame; each frame then
                // lasts `step` output frames, so the total duration stays the same.
                size_t step = count > 600 ? (count + 599) / 600 : 1;
                size_t gifCount = (count + step - 1) / step;
                CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                    (__bridge CFStringRef)UTTypeGIF.identifier, gifCount, NULL);
                if (!dest) { releaseAll(); export_fail(path, @"cannot create the GIF file"); return; }
                CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)@{(id)kCGImagePropertyGIFDictionary: @{(id)kCGImagePropertyGIFLoopCount: @0}});
                double exactT = 0, delayErr = 0;
                for (size_t i = 0; i < gifCount && ok; i++) {
                    if (atomic_load(&g_export_cancel)) { ok = NO; break; }
                    size_t fi = i * step;
                    double frameEnd = (double)MIN(fi + step, count) / fps;
                    double exact = frameEnd - exactT;
                    exactT = frameEnd;
                    // Round delays to centiseconds, carrying the error into the next frame.
                    double cs = exact * 100.0 + delayErr;
                    double used = floor(cs + 0.5);
                    if (used < 1) used = 1;
                    delayErr = cs - used;
                    double delay = used / 100.0;
                    NSDictionary *frameProps = @{(id)kCGImagePropertyGIFDictionary: @{(id)kCGImagePropertyGIFDelayTime: @(delay),
                        (id)kCGImagePropertyGIFUnclampedDelayTime: @(delay)}};
                    advance((double)fi / fps);
                    @autoreleasepool {
                        CIImage *mask = nil;
                        CIImage *cam = faceAt((double)fi / fps, spec + fi * SPEC_LEN, &mask);
                        CIImage *img = compose(st, cur ? [CIImage imageWithCVPixelBuffer:cur] : nil, spec + fi * SPEC_LEN, cam, mask);
                        CGImageRef cg = [ctx() createCGImage:img fromRect:CGRectMake(0, 0, W, H) format:kCIFormatRGBA8 colorSpace:srgb()];
                        if (cg) { CGImageDestinationAddImage(dest, cg, (__bridge CFDictionaryRef)frameProps); CGImageRelease(cg); }
                    }
                    atomic_store(&g_export_progress, (double)(i + 1) / MAX(gifCount, 1));
                }
                if (ok && !CGImageDestinationFinalize(dest)) ok = NO;
                CFRelease(dest);
            } else {
                AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeMPEG4 error:&err];
                if (!writer) { releaseAll(); export_fail(path, err.localizedDescription ?: @"cannot create the video file"); return; }
                // The bitrate comes from the quality choice; a missing one falls back to a generous one.
                BOOL hevc = format == 2;
                double bits = bitrate > 0 ? bitrate : MAX((double)W * H * fps * 0.12, 4e6);
                NSMutableDictionary *comp = [@{AVVideoAverageBitRateKey: @(bits), AVVideoExpectedSourceFrameRateKey: @(fps),
                    AVVideoMaxKeyFrameIntervalKey: @(fps * 2)} mutableCopy];
                if (!hevc) comp[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel;
                // HEVC goes in the MP4 tagged `hvc1` (AVAssetWriter's default), which QuickTime,
                // Safari and iOS need.
                NSDictionary *vset = @{AVVideoCodecKey: hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264, AVVideoWidthKey: @(W), AVVideoHeightKey: @(H),
                    AVVideoColorPropertiesKey: @{AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2},
                    AVVideoCompressionPropertiesKey: comp};
                AVAssetWriterInput *vin = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vset];
                AVAssetWriterInputPixelBufferAdaptor *ad = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:vin
                    sourcePixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey: @(W),
                        (id)kCVPixelBufferHeightKey: @(H), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}}];
                [writer addInput:vin];
                AVAssetWriterInput *ain = nil;
                if (aout) {
                    AudioChannelLayout stereo = {0};
                    stereo.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
                    ain = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                        AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @192000,
                        AVChannelLayoutKey: [NSData dataWithBytes:&stereo length:sizeof stereo]}];
                    [writer addInput:ain];
                }
                if (![writer startWriting]) { releaseAll(); export_fail(path, writer.error.localizedDescription ?: @"cannot write the video"); return; }
                [writer startSessionAtSourceTime:kCMTimeZero];
                // Each input pulls data when the writer wants it, on its own queue.
                dispatch_group_t group = dispatch_group_create();
                dispatch_group_enter(group);
                __block size_t i = 0;
                __block BOOL vdone = NO;
                [vin requestMediaDataWhenReadyOnQueue:dispatch_queue_create("redframe.export.video", DISPATCH_QUEUE_SERIAL) usingBlock:^{
                    while (!vdone && vin.readyForMoreMediaData) {
                        BOOL stop = i >= count || atomic_load(&g_export_cancel) || atomic_load(&aborted) || writer.status == AVAssetWriterStatusFailed;
                        if (!stop) {
                            @autoreleasepool {
                                advance((double)i / fps);
                                CVPixelBufferRef pb = NULL;
                                CVPixelBufferPoolCreatePixelBuffer(NULL, ad.pixelBufferPool, &pb);
                                if (pb) {
                                    CIImage *mask = nil;
                                    CIImage *cam = faceAt((double)i / fps, spec + i * SPEC_LEN, &mask);
                                    CIImage *img = compose(st, cur ? [CIImage imageWithCVPixelBuffer:cur] : nil, spec + i * SPEC_LEN, cam, mask);
                                    [ctx() render:img toCVPixelBuffer:pb bounds:CGRectMake(0, 0, W, H) colorSpace:srgb()];
                                    if (![ad appendPixelBuffer:pb withPresentationTime:CMTimeMake((int64_t)i, (int32_t)fps)]) ok = NO;
                                    CVPixelBufferRelease(pb);
                                } else {
                                    ok = NO;
                                }
                            }
                            i++;
                            atomic_store(&g_export_progress, (double)i / MAX(count, 1) * 0.98);
                            if (!ok) stop = YES;
                        }
                        if (stop) {
                            if (i < count) ok = NO;
                            vdone = YES;
                            [vin markAsFinished];
                            dispatch_group_leave(group);
                        }
                    }
                }];
                if (ain) {
                    dispatch_group_enter(group);
                    __block BOOL adone = NO;
                    [ain requestMediaDataWhenReadyOnQueue:dispatch_queue_create("redframe.export.audio", DISPATCH_QUEUE_SERIAL) usingBlock:^{
                        while (!adone && ain.readyForMoreMediaData) {
                            if (atomic_load(&aborted)) {
                                adone = YES;
                                [ain markAsFinished];
                                dispatch_group_leave(group);
                                break;
                            }
                            CMSampleBufferRef buf = atomic_load(&g_export_cancel) ? NULL : [aout copyNextSampleBuffer];
                            BOOL past = buf && CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buf)) >= end;
                            if (buf && !past) {
                                if (![ain appendSampleBuffer:buf]) past = YES;
                            }
                            if (buf) CFRelease(buf);
                            if (!buf || past) {
                                adone = YES;
                                [ain markAsFinished];
                                dispatch_group_leave(group);
                            }
                        }
                    }];
                }
                // Wait in short slices so a failed writer/reader or a cancel is noticed promptly
                // instead of waiting forever for the input blocks.
                BOOL groupAborted = NO;
                for (;;) {
                    BOOL stop = atomic_load(&g_export_cancel) || writer.status == AVAssetWriterStatusFailed ||
                        vreader.status == AVAssetReaderStatusFailed || (areader && areader.status == AVAssetReaderStatusFailed);
                    if (stop) { groupAborted = YES; break; }
                    if (dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC))) == 0) break;
                }
                if (groupAborted) {
                    ok = NO;
                    atomic_store(&aborted, true);
                    [writer cancelWriting];
                    [vreader cancelReading];
                    [areader cancelReading];
                    for (int n = 0; n < 20 && dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC))) != 0; n++) {}
                }
                RLOG("inputs done ok=%d frames=%zu/%zu status=%ld", ok, i, count, (long)writer.status);
                if (!groupAborted && ok && !atomic_load(&g_export_cancel) && writer.status != AVAssetWriterStatusFailed) {
                    [writer endSessionAtSourceTime:CMTimeMakeWithSeconds(end, 600000)];
                    dispatch_semaphore_t done = dispatch_semaphore_create(0);
                    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
                    for (;;) {
                        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC))) == 0) break;
                        if (atomic_load(&g_export_cancel) || writer.status == AVAssetWriterStatusFailed) {
                            [writer cancelWriting];
                            break;
                        }
                    }
                    if (writer.status != AVAssetWriterStatusCompleted) ok = NO;
                } else {
                    ok = NO;
                    if (!groupAborted) [writer cancelWriting];
                }
                if (!ok && !atomic_load(&g_export_cancel)) {
                    releaseAll();
                    [areader cancelReading];
                    NSString *why = writer.error.localizedDescription ?: vreader.error.localizedDescription
                        ?: areader.error.localizedDescription ?: @"the video could not be saved";
                    export_fail(path, why);
                    return;
                }
            }
            releaseAll();
            [areader cancelReading];
            if (!ok) {
                BOOL cancelled = atomic_load(&g_export_cancel);
                [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
                atomic_store(&g_exporting, false);
                redframe_post(cancelled ? @"export-cancelled" : @"export-error The export stopped unexpectedly.");
                return;
            }
            atomic_store(&g_export_progress, 1.0);
            atomic_store(&g_exporting, false);
            redframe_post([NSString stringWithFormat:@"export-done %@", path]);
        }
    });
    return 1;
}

// ---------------------------------------------------------------------------------------------
// Library thumbnails as pixel buffers the UI can show directly
// ---------------------------------------------------------------------------------------------

static NSMutableDictionary<NSString *, id> *g_thumbs;
static NSMutableArray<NSString *> *g_thumb_order;
static const NSUInteger REDFRAME_THUMB_MAX = 200;

// Drops cached thumbnails for `prefix` (a trashed file or folder path).
void redframe_thumbs_forget_prefix(NSString *prefix) {
    if (!prefix.length || !g_thumbs) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ redframe_thumbs_forget_prefix(prefix); });
        return;
    }
    NSString *dirPrefix = [prefix hasSuffix:@"/"] ? prefix : [prefix stringByAppendingString:@"/"];
    NSString *filePrefix = [prefix stringByAppendingString:@"|"];
    NSMutableArray<NSString *> *drop = [NSMutableArray array];
    for (NSString *key in g_thumbs) {
        if ([key hasPrefix:dirPrefix] || [key hasPrefix:filePrefix] || [key isEqualToString:prefix]) [drop addObject:key];
    }
    for (NSString *key in drop) {
        [g_thumbs removeObjectForKey:key];
        [g_thumb_order removeObject:key];
    }
}

// Decodes the image at `path` into a BGRA pixel buffer filled to `w` x `h` (cropped to keep its
// shape). Plain Core Graphics, so it is safe on any thread. NULL when the file cannot be read.
static CVPixelBufferRef thumb_decode(NSString *path, size_t w, size_t h) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return NULL;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!img) return NULL;
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)redframe_metal_bgra_attrs(), &pb);
    if (pb) {
        CVPixelBufferLockBaseAddress(pb, 0);
        CGContextRef c = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), w, h, 8, CVPixelBufferGetBytesPerRow(pb), srgb(),
            (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        if (c) {
            double iw = CGImageGetWidth(img), ih = CGImageGetHeight(img);
            double k = MAX(w / MAX(iw, 1), h / MAX(ih, 1));
            CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
            CGContextDrawImage(c, CGRectMake((w - iw * k) / 2, (h - ih * k) / 2, iw * k, ih * k), img);
            CGContextRelease(c);
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
    }
    CGImageRelease(img);
    return pb;
}

static NSMutableSet<NSString *> *g_thumb_pending;

// The thumbnail of the image at `path` at `w` x `h` pixels, as a BGRA CVPixelBufferRef, if it is
// ready. Never blocks: when it is not ready it is decoded in the background, and "thumb-ready"
// is posted when it is. Cached per path and size; Redframe keeps it alive. 0 when not ready.
uint64_t redframe_thumb(const uint8_t *p, size_t n, uint64_t w, uint64_t h) {
    @autoreleasepool {
    NSString *path = redframe_str(p, n);
    if (!path.length || w == 0 || h == 0) return 0;
    NSString *key = [NSString stringWithFormat:@"%@|%llux%llu", path, w, h];
    if (!g_thumbs) {
        g_thumbs = [NSMutableDictionary dictionary];
        g_thumb_order = [NSMutableArray array];
        g_thumb_pending = [NSMutableSet set];
    }
    id known = g_thumbs[key];
    if (known) {
        // Most recently used goes to the end of the eviction order.
        [g_thumb_order removeObject:key];
        [g_thumb_order addObject:key];
        return (uint64_t)(uintptr_t)(__bridge void *)known;
    }
    if ([g_thumb_pending containsObject:key]) return 0;
    [g_thumb_pending addObject:key];
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("redframe.thumbs", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(q, ^{
        CVPixelBufferRef pb = thumb_decode(path, (size_t)w, (size_t)h);
        dispatch_async(dispatch_get_main_queue(), ^{
            [g_thumb_pending removeObject:key];
            if (!pb) return;
            g_thumbs[key] = (__bridge_transfer id)pb;
            [g_thumb_order addObject:key];
            while (g_thumb_order.count > REDFRAME_THUMB_MAX) {
                NSString *old = g_thumb_order.firstObject;
                [g_thumb_order removeObjectAtIndex:0];
                [g_thumbs removeObjectForKey:old];
            }
            redframe_post(@"thumb-ready");
        });
    });
    return 0;
    }
}
