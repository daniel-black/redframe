// Draws Bloodshot's app icon at every size macOS needs, into an .iconset folder.
//
// The design: a red blood cell that doubles as a camera lens, on a dark rounded tile. It follows
// Apple's macOS icon grid: an 824 pt rounded tile centered on a 1024 pt canvas, with a soft
// shadow in the margin. The concepts it came from are in design/icon-concepts.
//
// Build and run with scripts/make-icon.sh.
#import <Cocoa/Cocoa.h>

static NSColor *hex(uint32_t c, CGFloat a) {
    return [NSColor colorWithSRGBRed:((c >> 16) & 255) / 255.0 green:((c >> 8) & 255) / 255.0 blue:(c & 255) / 255.0 alpha:a];
}
static NSRect circ(NSPoint c, CGFloat r) { return NSMakeRect(c.x - r, c.y - r, r * 2, r * 2); }

// Concentric shading: colors at fractions of the radius, from the center out.
static void radial(NSPoint c, CGFloat r, NSArray<NSColor *> *cols, const CGFloat *locs) {
    NSGradient *g = [[NSGradient alloc] initWithColors:cols atLocations:locs colorSpace:[NSColorSpace sRGBColorSpace]];
    [g drawFromCenter:c radius:0 toCenter:c radius:r options:0];
}

static void tile(uint32_t top, uint32_t bottom) {
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(100, 100, 824, 824) xRadius:185.4 yRadius:185.4];
    [NSGraphicsContext saveGraphicsState];
    NSShadow *sh = [NSShadow new];
    sh.shadowColor = [NSColor colorWithWhite:0 alpha:0.32];
    sh.shadowOffset = NSMakeSize(0, -10);
    sh.shadowBlurRadius = 24;
    [sh set];
    [hex(bottom, 1) setFill];
    [shape fill];
    [NSGraphicsContext restoreGraphicsState];
    [[[NSGradient alloc] initWithStartingColor:hex(top, 1) endingColor:hex(bottom, 1)] drawInBezierPath:shape angle:-90];
    [shape addClip];
}

// A soft shadow under the cell.
static void cell_shadow(NSPoint c, CGFloat R, CGFloat alpha) {
    [NSGraphicsContext saveGraphicsState];
    NSShadow *sh = [NSShadow new];
    sh.shadowColor = [NSColor colorWithWhite:0 alpha:alpha];
    sh.shadowOffset = NSMakeSize(0, -18);
    sh.shadowBlurRadius = 40;
    [sh set];
    [[NSColor blackColor] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:circ(c, R - 2)] fill];
    [NSGraphicsContext restoreGraphicsState];
}

// A highlight on the top of the rim: a crescent inside the ring band.
static void rim_highlight(NSPoint c, CGFloat R, CGFloat inner, CGFloat alpha) {
    [NSGraphicsContext saveGraphicsState];
    NSBezierPath *band = [NSBezierPath bezierPathWithOvalInRect:circ(c, R * 0.97)];
    [band appendBezierPathWithOvalInRect:circ(c, inner)];
    band.windingRule = NSWindingRuleEvenOdd;
    [band addClip];
    NSBezierPath *cut = [NSBezierPath bezierPathWithOvalInRect:circ(NSMakePoint(c.x, c.y + R * 0.10), R * 0.92)];
    [cut appendBezierPathWithOvalInRect:circ(NSMakePoint(c.x, c.y - R * 0.02), R * 0.92)];
    cut.windingRule = NSWindingRuleEvenOdd;
    [cut addClip];
    NSGradient *g = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithWhite:1 alpha:alpha] endingColor:[NSColor colorWithWhite:1 alpha:0]];
    [g drawInRect:NSMakeRect(c.x - R, c.y, R * 2, R) angle:-90];
    [NSGraphicsContext restoreGraphicsState];
}

static void glint(NSPoint p, CGFloat r, CGFloat alpha) {
    radial(p, r, @[[NSColor colorWithWhite:1 alpha:alpha], [NSColor colorWithWhite:1 alpha:alpha * 0.5], [NSColor colorWithWhite:1 alpha:0]], (CGFloat[]){0, 0.35, 1});
}

// The icon: a red blood cell seen from the front, on a dark tile. Its bright rim falls into a
// dark, glassy center with a reflection, so it reads as a cell, a camera lens and a record button.
// Drawn in a 1024 x 1024 space.
static void draw_icon(void) {
    tile(0x1E1E24, 0x0B0B0E);
    NSPoint c = NSMakePoint(512, 512);
    CGFloat R = 300;
    radial(c, R * 1.45, @[hex(0xFF2A44, 0.38), hex(0xFF2A44, 0.10), hex(0xFF2A44, 0)], (CGFloat[]){0, 0.55, 1});
    cell_shadow(c, R, 0.55);
    radial(c, R, @[hex(0x1A0006, 1), hex(0x3D000C, 1), hex(0x8E0A1F, 1), hex(0xE8253A, 1), hex(0xC8142C, 1), hex(0x6E0614, 1)],
        (CGFloat[]){0, 0.30, 0.52, 0.74, 0.88, 1});
    rim_highlight(c, R, R * 0.62, 0.55);
    glint(NSMakePoint(c.x - R * 0.17, c.y + R * 0.17), R * 0.16, 0.85);
    glint(NSMakePoint(c.x + R * 0.12, c.y - R * 0.14), R * 0.05, 0.5);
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
