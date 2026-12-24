#import <Cocoa/Cocoa.h>
#import <CoreVideo/CoreVideo.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>

uint64_t blood_mac_set_external_texture(uint64_t host, uint64_t slot, uint64_t kind, uint64_t object, uint64_t flags);

static CVPixelBufferRef g_pb;
static int g_pipe[2] = {-1, -1};

int32_t reel_spike_pipe(void) {
    if (g_pipe[0] < 0) { pipe(g_pipe); fcntl(g_pipe[0], F_SETFL, O_NONBLOCK); }
    return g_pipe[0];
}

void reel_spike_poke(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_global_queue(0, 0), ^{
        char c = 1; write(g_pipe[1], &c, 1);
    });
}

uint64_t reel_spike_drain(void) {
    char buf[64]; uint64_t n = 0; ssize_t r;
    while ((r = read(g_pipe[0], buf, sizeof buf)) > 0) n += (uint64_t)r;
    return n;
}

uint64_t reel_spike_bind(uint64_t host, uint64_t slot, uint64_t frame) {
    size_t w = 640, h = 360;
    if (!g_pb) {
        NSDictionary *a = @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES };
        CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)a, &g_pb);
    }
    CVPixelBufferLockBaseAddress(g_pb, 0);
    uint8_t *p = CVPixelBufferGetBaseAddress(g_pb);
    size_t rb = CVPixelBufferGetBytesPerRow(g_pb);
    for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++) {
        uint8_t *q = p + y * rb + x * 4;
        q[0] = (uint8_t)(x + frame * 3); q[1] = (uint8_t)y; q[2] = 200; q[3] = 255;
    }
    CVPixelBufferUnlockBaseAddress(g_pb, 0);
    (void)host; (void)slot;
    return (uint64_t)(uintptr_t)g_pb;
}
