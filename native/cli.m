// The command-line mode (`redframe screenshot`, `redframe export`, ...): no windows and no menu
// bar item. Blood drives a plain run loop with `redframe_cli_wait` and prints JSON.
#if !__has_feature(objc_arc)
#error "Redframe's native code requires ARC"
#endif
#import "redframe.h"
#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Vision/Vision.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <sys/file.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <unistd.h>

int32_t redframe_event_fd(void);

// In an app bundle, runs the command as `Contents/Helpers/redframe` instead (scripts/bundle.sh
// puts a copy there). macOS's screen capture hangs, and can stop a recording, when two processes
// of the same executable file capture at once: the open app and this command would be two.
// Returns only when there is no helper (a development build) or it cannot start.
void redframe_cli_handoff(void) {
    char raw[PATH_MAX], real[PATH_MAX];
    uint32_t n = sizeof raw;
    if (_NSGetExecutablePath(raw, &n) != 0 || !realpath(raw, real)) return;
    @autoreleasepool {
    NSString *exe = [NSString stringWithUTF8String:real];
    NSString *dir = exe.stringByDeletingLastPathComponent;
    if (![dir.lastPathComponent isEqualToString:@"MacOS"]) return;
    NSString *helper = [[dir.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Helpers"]
        stringByAppendingPathComponent:exe.lastPathComponent];
    if (access(helper.fileSystemRepresentation, X_OK) != 0) return;
    NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
    char **argv = calloc(args.count + 1, sizeof(char *));
    if (!argv) return;
    argv[0] = strdup(helper.fileSystemRepresentation);
    for (NSUInteger i = 1; i < args.count; i++) argv[i] = strdup(args[i].UTF8String ?: "");
    execv(argv[0], argv);
    }
}

// Connects to the window server with no Dock icon and no menu bar.
void redframe_cli_start(void) {
    @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    }
}

// Runs the main run loop (main-queue blocks, capture and export callbacks) until an event is
// queued or `timeout` seconds pass. Returns 1 when an event is ready, 0 on timeout.
uint64_t redframe_cli_wait(double timeout) {
    int fd = redframe_event_fd();
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + timeout;
    for (;;) {
        struct pollfd p = {.fd = fd, .events = POLLIN};
        if (fd >= 0 && poll(&p, 1, 0) > 0) return 1;
        double left = end - CFAbsoluteTimeGetCurrent();
        if (left <= 0) return 0;
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, MIN(left, 0.05), true);
        }
    }
}

static NSString *temp_root(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"Redframe CLI"];
}

// A new, empty folder for one command's scratch files.
uint64_t redframe_cli_temp_dir(uint8_t *buf, size_t cap) {
    @autoreleasepool {
    NSString *dir = [temp_root() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return redframe_copy_out(dir, buf, cap);
    }
}

// Deletes a folder made by `redframe_cli_temp_dir`. Other paths are refused (returns 0).
uint64_t redframe_cli_remove_temp(const uint8_t *p, size_t n) {
    @autoreleasepool {
    NSString *path = redframe_str(p, n).stringByStandardizingPath;
    NSString *root = [temp_root().stringByStandardizingPath stringByAppendingString:@"/"];
    if (![path hasPrefix:root]) return 0;
    return [[NSFileManager defaultManager] removeItemAtPath:path error:nil] ? 1 : 0;
    }
}

// The absolute, standardized form of `path` (relative paths start at the working folder).
uint64_t redframe_cli_abs(const uint8_t *p, size_t n, uint8_t *buf, size_t cap) {
    @autoreleasepool {
    NSString *path = redframe_str(p, n).stringByExpandingTildeInPath;
    if (!path.absolutePath) path = [[NSFileManager defaultManager].currentDirectoryPath stringByAppendingPathComponent:path];
    return redframe_copy_out(path.stringByStandardizingPath, buf, cap);
    }
}

// Moves the file `src` to `dst`, replacing a file at `dst`, and makes the parent folder.
// Returns 1 on success.
uint64_t redframe_cli_move(const uint8_t *sp, size_t sn, const uint8_t *dp, size_t dn) {
    @autoreleasepool {
    NSString *src = redframe_str(sp, sn), *dst = redframe_str(dp, dn);
    if (!src.length || !dst.length) return 0;
    if ([src isEqualToString:dst]) return 1;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL isdir = NO;
    if ([fm fileExistsAtPath:dst isDirectory:&isdir]) {
        if (isdir) return 0;
        [fm removeItemAtPath:dst error:nil];
    }
    return [fm moveItemAtPath:src toPath:dst error:nil] ? 1 : 0;
    }
}

// Tells a running Redframe app what an agent does, for its menu bar icon (native/menubar.m):
// "capture", "record-start SECONDS" or "record-stop".
void redframe_cli_notify(const uint8_t *p, size_t n) {
    @autoreleasepool {
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"io.github.daniel-black.redframe.agent"
        object:redframe_str(p, n) userInfo:nil deliverImmediately:YES];
    }
}

// Appends one line to the file at `path` (made if missing). Returns 1 on success.
uint64_t redframe_cli_append(const uint8_t *pp, size_t pn, const uint8_t *lp, size_t ln) {
    @autoreleasepool {
    NSString *path = redframe_str(pp, pn);
    NSString *line = [redframe_str(lp, ln) stringByAppendingString:@"\n"];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return 0;
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    ssize_t w = write(fd, d.bytes, d.length);
    close(fd);
    return w == (ssize_t)d.length ? 1 : 0;
    }
}

// The capture lock: one capturing `redframe` command at a time. Two processes of the same
// executable file that capture at once make macOS's screen capture hang (see
// redframe_cli_handoff). Waits up to `wait` seconds. Returns 1 when this process holds the lock
// (until it exits). Otherwise returns 0 and `buf` gets what the holder does ("record 123").
static int g_lock_fd = -1;
uint64_t redframe_cli_lock(const uint8_t *kp, size_t kn, double wait, uint8_t *buf, size_t cap) {
    @autoreleasepool {
    if (g_lock_fd >= 0) return 1;
    [[NSFileManager defaultManager] createDirectoryAtPath:temp_root() withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [temp_root() stringByAppendingPathComponent:@"capture.lock"];
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0) return 1;  // No lock file: go on rather than refuse.
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + wait;
    while (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        char holder[128] = {0};
        ssize_t r = pread(fd, holder, sizeof holder - 1, 0);
        // A recording holds the lock for a long time: do not wait for it.
        BOOL long_hold = r > 0 && strncmp(holder, "record", 6) == 0;
        if (long_hold || CFAbsoluteTimeGetCurrent() >= end) {
            close(fd);
            NSString *h = r > 0 ? [[NSString alloc] initWithBytes:holder length:(NSUInteger)r encoding:NSUTF8StringEncoding] : @"";
            redframe_copy_out(h ?: @"", buf, cap);
            return 0;
        }
        usleep(100 * 1000);
    }
    NSString *me = [NSString stringWithFormat:@"%@ %d", redframe_str(kp, kn), getpid()];
    NSData *d = [me dataUsingEncoding:NSUTF8StringEncoding];
    if (ftruncate(fd, 0) == 0) (void)pwrite(fd, d.bytes, d.length, 0);
    g_lock_fd = fd;
    return 1;
    }
}

// Ctrl-C, `kill` and a closed terminal post "cli-stop" instead of ending the process, so a
// recording can save its movie first.
static dispatch_source_t g_signals[3];
void redframe_cli_trap_signals(void) {
    int sigs[3] = {SIGINT, SIGTERM, SIGHUP};
    for (int i = 0; i < 3; i++) {
        if (g_signals[i]) continue;
        signal(sigs[i], SIG_IGN);
        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sigs[i], 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(src, ^{ redframe_post(@"cli-stop"); });
        dispatch_resume(src);
        g_signals[i] = src;
    }
}

// Scales the PNG or JPEG at `path` down to at most `max_w` pixels wide, in place. `out` gets the
// final width and height. Returns 1 on success (also when it was narrow enough already).
uint64_t redframe_cli_fit(const uint8_t *p, size_t n, uint64_t max_w, double *out, size_t out_n) {
    @autoreleasepool {
    NSURL *url = [NSURL fileURLWithPath:redframe_str(p, n)];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return 0;
    NSDictionary *props = (__bridge_transfer NSDictionary *)CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
    double w = [props[(id)kCGImagePropertyPixelWidth] doubleValue], h = [props[(id)kCGImagePropertyPixelHeight] doubleValue];
    uint64_t ok = 1;
    if (max_w > 0 && w > max_w && h > 0) {
        double k = (double)max_w / w;
        NSDictionary *opts = @{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @(llround(MAX(w, h) * k)),
        };
        CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
        ok = 0;
        if (img) {
            CFStringRef type = CGImageSourceGetType(src);
            CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, type ?: (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
            if (dst) {
                CGImageDestinationAddImage(dst, img, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.9});
                ok = CGImageDestinationFinalize(dst) ? 1 : 0;
                CFRelease(dst);
            }
            w = CGImageGetWidth(img);
            h = CGImageGetHeight(img);
            CGImageRelease(img);
        }
    }
    CFRelease(src);
    if (out && out_n >= 2) { out[0] = w; out[1] = h; }
    return ok;
    }
}

// Recognizes the text in the image at `path` (Vision, on this Mac). Returns the length of
// {"text": "...", "lines": [{"text", "confidence", "rect": [x, y, w, h]}]} with boxes in image
// pixels from the top left, in reading order. A result too big for `buf` stays cached: call
// again with the same path and a bigger buffer.
static NSString *g_ocr_path, *g_ocr_json;
uint64_t redframe_cli_ocr(const uint8_t *p, size_t n, uint8_t *buf, size_t cap) {
    @autoreleasepool {
    NSString *path = redframe_str(p, n);
    if (g_ocr_json && [g_ocr_path isEqualToString:path]) return redframe_copy_out(g_ocr_json, buf, cap);
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
    if (src) CFRelease(src);
    if (!img) return 0;
    double iw = CGImageGetWidth(img), ih = CGImageGetHeight(img);
    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
    req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    req.usesLanguageCorrection = YES;
    req.automaticallyDetectsLanguage = YES;
    VNImageRequestHandler *h = [[VNImageRequestHandler alloc] initWithCGImage:img options:@{}];
    BOOL ok = [h performRequests:@[req] error:nil];
    CGImageRelease(img);
    if (!ok) return 0;
    NSArray<VNRecognizedTextObservation *> *obs = [req.results sortedArrayUsingComparator:^NSComparisonResult(VNRecognizedTextObservation *a, VNRecognizedTextObservation *b) {
        CGFloat ya = CGRectGetMidY(a.boundingBox), yb = CGRectGetMidY(b.boundingBox);
        if (fabs(ya - yb) > 0.01) return ya > yb ? NSOrderedAscending : NSOrderedDescending;
        return a.boundingBox.origin.x < b.boundingBox.origin.x ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSMutableArray *lines = [NSMutableArray array];
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    for (VNRecognizedTextObservation *o in obs) {
        VNRecognizedText *t = [o topCandidates:1].firstObject;
        if (!t.string.length) continue;
        CGRect b = o.boundingBox;  // Fractions, origin at the bottom left.
        [texts addObject:t.string];
        [lines addObject:@{
            @"text": t.string, @"confidence": @(round(t.confidence * 100) / 100),
            @"rect": @[@(llround(b.origin.x * iw)), @(llround((1 - b.origin.y - b.size.height) * ih)), @(llround(b.size.width * iw)), @(llround(b.size.height * ih))],
        }];
    }
    NSData *d = [NSJSONSerialization dataWithJSONObject:@{@"text": [texts componentsJoinedByString:@"\n"], @"lines": lines} options:0 error:nil];
    g_ocr_path = path;
    g_ocr_json = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"{\"text\":\"\",\"lines\":[]}";
    return redframe_copy_out(g_ocr_json, buf, cap);
    }
}
