// Draws Reel's app icon at every size macOS needs, into an .iconset folder.
//
// The design matches the logo on the Home window: a pink-to-purple gradient tile with a white
// record mark (a ring around a dot). It follows Apple's macOS icon grid: an 824 pt rounded tile
// centered on a 1024 pt canvas, with a soft shadow in the margin.
//
// Build and run with scripts/make-icon.sh.
#import <Cocoa/Cocoa.h>

static NSColor *hex(uint32_t c, CGFloat a) {
    return [NSColor colorWithSRGBRed:((c >> 16) & 255) / 255.0 green:((c >> 8) & 255) / 255.0 blue:(c & 255) / 255.0 alpha:a];
}

// Draws the icon in a 1024 x 1024 coordinate space.
static void draw_icon(void) {
    NSRect tile = NSMakeRect(100, 100, 824, 824);
    CGFloat radius = 185.4;
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:tile xRadius:radius yRadius:radius];

    // The drop shadow, drawn once under the tile.
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [NSColor colorWithWhite:0 alpha:0.32];
    shadow.shadowOffset = NSMakeSize(0, -10);
    shadow.shadowBlurRadius = 24;
    [shadow set];
    [hex(0x7C5CFF, 1) setFill];
    [shape fill];
    [NSGraphicsContext restoreGraphicsState];

    // The tile: the logo's gradient, pink at the top to purple at the bottom.
    NSGradient *g = [[NSGradient alloc] initWithStartingColor:hex(0xFF5A6E, 1) endingColor:hex(0x7C5CFF, 1)];
    [g drawInBezierPath:shape angle:-90];

    // A faint light from the top gives the tile some depth.
    [NSGraphicsContext saveGraphicsState];
    [shape addClip];
    NSGradient *sheen = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithWhite:1 alpha:0.16] endingColor:[NSColor colorWithWhite:1 alpha:0]];
    [sheen drawInRect:NSMakeRect(100, 512, 824, 412) angle:-90];
    [NSGraphicsContext restoreGraphicsState];

    // The record mark: a ring and a dot, with a soft shadow so it lifts off the tile.
    [NSGraphicsContext saveGraphicsState];
    NSShadow *lift = [[NSShadow alloc] init];
    lift.shadowColor = [NSColor colorWithWhite:0 alpha:0.18];
    lift.shadowOffset = NSMakeSize(0, -6);
    lift.shadowBlurRadius = 14;
    [lift set];
    [[NSColor whiteColor] set];
    NSPoint c = NSMakePoint(512, 512);
    CGFloat ring_r = 248, ring_w = 56, dot_r = 128;
    NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(c.x - ring_r, c.y - ring_r, ring_r * 2, ring_r * 2)];
    ring.lineWidth = ring_w;
    [ring stroke];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(c.x - dot_r, c.y - dot_r, dot_r * 2, dot_r * 2)] fill];
    [NSGraphicsContext restoreGraphicsState];
}

static BOOL write_png(NSString *path, NSInteger px) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:px pixelsHigh:px
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    rep = [rep bitmapImageRepByRetaggingWithColorSpace:[NSColorSpace sRGBColorSpace]];
    NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:ctx];
    ctx.imageInterpolation = NSImageInterpolationHigh;
    NSAffineTransform *t = [NSAffineTransform transform];
    [t scaleBy:px / 1024.0];
    [t concat];
    draw_icon();
    [NSGraphicsContext restoreGraphicsState];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return [png writeToFile:path atomically:YES];
}

int main(int argc, char **argv) {
    @autoreleasepool {
    if (argc < 2) { fprintf(stderr, "usage: make-icon OUT.iconset\n"); return 2; }
    NSString *dir = @(argv[1]);
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    int sizes[] = {16, 32, 128, 256, 512};
    for (int i = 0; i < 5; i++) {
        int s = sizes[i];
        NSString *one = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"icon_%dx%d.png", s, s]];
        NSString *two = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"icon_%dx%d@2x.png", s, s]];
        if (!write_png(one, s) || !write_png(two, s * 2)) { fprintf(stderr, "could not write %d px\n", s); return 1; }
    }
    }
    return 0;
}
