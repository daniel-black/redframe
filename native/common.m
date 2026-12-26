// Small helpers shared by the native files: screens and the pointer, windows, permissions and
// audio reading. None of them is bound by Blood.
#if !__has_feature(objc_arc)
#error "Redframe's native code requires ARC"
#endif
#import "redframe.h"
#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------------------------------------
// Screens and the pointer
// ---------------------------------------------------------------------------------------------

CGDirectDisplayID redframe_screen_id(NSScreen *s) {
    return (CGDirectDisplayID)[s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

double redframe_primary_height(void) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    return screens.count ? screens[0].frame.size.height : 0;
}

CGPoint redframe_mouse_top_left(void) {
    NSPoint m = [NSEvent mouseLocation];
    return CGPointMake(m.x, redframe_primary_height() - m.y);
}

// ---------------------------------------------------------------------------------------------
// Windows
// ---------------------------------------------------------------------------------------------

NSWindow *redframe_window_titled(NSString *title) {
    NSWindow *found = nil;
    for (NSWindow *w in NSApp.windows) if ([w.title isEqualToString:title]) found = w;
    return found;
}

void redframe_each_other_window(BOOL (^visit)(NSDictionary *info, CGRect bounds)) {
    pid_t me = getpid();
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *w in list) {
        if ([w[(id)kCGWindowLayer] intValue] != 0) continue;
        if ([w[(id)kCGWindowOwnerPID] intValue] == me) continue;
        CGRect b;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &b)) continue;
        if (visit(w, b)) break;
    }
}

// ---------------------------------------------------------------------------------------------
// Permissions
// ---------------------------------------------------------------------------------------------

uint64_t redframe_av_access(NSString *mediaType, uint64_t request, NSString *event) {
    AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:mediaType];
    if (st == AVAuthorizationStatusAuthorized) return 2;
    if (st == AVAuthorizationStatusDenied || st == AVAuthorizationStatusRestricted) return 1;
    if (request) {
        [AVCaptureDevice requestAccessForMediaType:mediaType completionHandler:^(BOOL granted) {
            redframe_post([NSString stringWithFormat:@"%@ %d", event, granted ? 1 : 0]);
        }];
    }
    return 0;
}

// ---------------------------------------------------------------------------------------------
// Pixel buffers
// ---------------------------------------------------------------------------------------------

NSDictionary *redframe_metal_bgra_attrs(void) {
    return @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES};
}

// ---------------------------------------------------------------------------------------------
// Audio reading
// ---------------------------------------------------------------------------------------------

NSDictionary *redframe_pcm_mono_float(double rate) {
    return @{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(rate), AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsNonInterleaved: @NO,
        AVLinearPCMIsBigEndianKey: @NO,
    };
}

// The synchronous track getter is fine on the background queues that call this.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
AVAssetTrack *redframe_mono_audio_track(AVAsset *asset) {
    for (AVAssetTrack *t in [asset tracksWithMediaType:AVMediaTypeAudio]) {
        if (!t.formatDescriptions.count) continue;
        const AudioStreamBasicDescription *d = CMAudioFormatDescriptionGetStreamBasicDescription((__bridge CMAudioFormatDescriptionRef)t.formatDescriptions[0]);
        if (d && d->mChannelsPerFrame == 1) return t;
    }
    return nil;
}
#pragma clang diagnostic pop

BOOL redframe_float_buf_push(RedframeFloatBuf *b, const float *src, int64_t n) {
    if (b->n + n > b->cap) {
        int64_t cap = MAX(b->cap * 2, b->n + n);
        float *s = realloc(b->s, (size_t)cap * sizeof(float));
        if (!s) return NO;
        b->s = s;
        b->cap = cap;
    }
    if (src) memcpy(b->s + b->n, src, (size_t)n * sizeof(float));
    else memset(b->s + b->n, 0, (size_t)n * sizeof(float));
    b->n += n;
    return YES;
}
