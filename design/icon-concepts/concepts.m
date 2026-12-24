// Draws icon concepts: a red blood cell, seen from the front, that reads as a lens and a record
// button. Writes one PNG per concept and a contact sheet. Run: concepts OUT_DIR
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

// The dimple: lit from above, its upper inner wall is in shadow and its lower wall catches the
// light. That reversed shading is what makes the middle read as a dip, not a bulge.
// `edge` is the cell's color where the dimple meets the rim, so the dip blends in.
static void dimple(NSPoint c, CGFloat r, CGFloat dark, CGFloat light, NSColor *edge) {
    [NSGraphicsContext saveGraphicsState];
    [[NSBezierPath bezierPathWithOvalInRect:circ(c, r)] addClip];
    NSGradient *g = [[NSGradient alloc] initWithColors:@[[NSColor colorWithWhite:0 alpha:dark], [NSColor colorWithWhite:0 alpha:dark * 0.25], [NSColor colorWithWhite:1 alpha:0], [NSColor colorWithWhite:1 alpha:light]]
        atLocations:(CGFloat[]){0, 0.35, 0.6, 1} colorSpace:[NSColorSpace sRGBColorSpace]];
    [g drawInRect:circ(c, r) angle:-90];
    // Soften the outer edge into the rim.
    radial(c, r, @[[edge colorWithAlphaComponent:0], [edge colorWithAlphaComponent:0], [edge colorWithAlphaComponent:0.9]], (CGFloat[]){0, 0.6, 1});
    [NSGraphicsContext restoreGraphicsState];
}

// 1. Glossy lens: a dark tile, a crimson cell, a dark glassy center with a reflection.
static void concept_lens(void) {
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

// 2. Flat: a red ring around a darker dot, like the record button.
static void concept_flat(void) {
    tile(0x18181C, 0x0E0E11);
    NSPoint c = NSMakePoint(512, 512);
    CGFloat R = 290;
    [[[NSGradient alloc] initWithStartingColor:hex(0xFF5468, 1) endingColor:hex(0xD0102C, 1)] drawInBezierPath:[NSBezierPath bezierPathWithOvalInRect:circ(c, R)] angle:-90];
    // The dimple: a soft inner shadow ring, then the darker center.
    radial(c, R * 0.70, @[hex(0x7A0418, 1), hex(0x8C0A1E, 1), hex(0x8C0A1E, 0)], (CGFloat[]){0, 0.72, 1});
    [[[NSGradient alloc] initWithStartingColor:hex(0x6A0314, 1) endingColor:hex(0xB0122A, 1)] drawInBezierPath:[NSBezierPath bezierPathWithOvalInRect:circ(c, R * 0.44)] angle:-90];
}

// 3. Biological: a true red cell, pale where it is thin in the middle.
static void concept_bio(void) {
    tile(0x24141A, 0x0E080A);
    NSPoint c = NSMakePoint(512, 512);
    CGFloat R = 300;
    cell_shadow(c, R, 0.6);
    radial(c, R, @[hex(0xF2717E, 1), hex(0xE4505E, 1), hex(0xC81E34, 1), hex(0xB0122A, 1), hex(0x7E0818, 1)],
        (CGFloat[]){0, 0.30, 0.62, 0.80, 1});
    dimple(c, R * 0.62, 0.55, 0.30, hex(0xD02A3E, 1));
    rim_highlight(c, R, R * 0.66, 0.45);
    glint(NSMakePoint(c.x - R * 0.42, c.y + R * 0.58), R * 0.09, 0.7);
}

// 4. Translucent: a light tile, a glowing see-through cell.
static void concept_glow(void) {
    tile(0xFAF6F2, 0xEDE4DC);
    NSPoint c = NSMakePoint(512, 512);
    CGFloat R = 300;
    cell_shadow(c, R, 0.28);
    radial(c, R, @[hex(0xFF8C8C, 1), hex(0xFF6470, 1), hex(0xF0283E, 1), hex(0xD41430, 1), hex(0xA80A22, 1)],
        (CGFloat[]){0, 0.34, 0.64, 0.84, 1});
    radial(c, R * 0.5, @[hex(0xFFD6D0, 0.6), hex(0xFFB0B0, 0.2), hex(0xFFB0B0, 0)], (CGFloat[]){0, 0.5, 1});
    dimple(c, R * 0.62, 0.40, 0.45, hex(0xF0384C, 1));
    rim_highlight(c, R, R * 0.66, 0.6);
    glint(NSMakePoint(c.x - R * 0.30, c.y + R * 0.66), R * 0.10, 0.9);
}

typedef void (*Draw)(void);

static NSBitmapImageRep *render(Draw d, NSInteger px) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:px pixelsHigh:px
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    rep = [rep bitmapImageRepByRetaggingWithColorSpace:[NSColorSpace sRGBColorSpace]];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext setCurrentContext:ctx];
    ctx.imageInterpolation = NSImageInterpolationHigh;
    NSAffineTransform *t = [NSAffineTransform transform];
    [t scaleBy:px / 1024.0];
    [t concat];
    d();
    [NSGraphicsContext restoreGraphicsState];
    return rep;
}

int main(int argc, char **argv) { @autoreleasepool {
    NSString *dir = @(argv[1]);
    Draw draws[4] = {concept_lens, concept_flat, concept_bio, concept_glow};
    const char *names[4] = {"1-lens", "2-flat", "3-cell", "4-glow"};
    // Contact sheet: each concept at 512, then 128, 64 and 32 px beside it.
    NSInteger W = 4 * 560 + 40, H = 560 + 260;
    NSBitmapImageRep *sheet = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:W pixelsHigh:H
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSMutableArray *reps = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        NSBitmapImageRep *big = render(draws[i], 1024);
        [[big representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[dir stringByAppendingFormat:@"/%s.png", names[i]] atomically:YES];
        [reps addObject:@[render(draws[i], 512), render(draws[i], 128), render(draws[i], 64), render(draws[i], 32)]];
    }
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:sheet]];
    [hex(0x2A2A30, 1) setFill];
    NSRectFill(NSMakeRect(0, 0, W, H / 2.0));
    [hex(0xE9E9EE, 1) setFill];
    NSRectFill(NSMakeRect(0, H / 2.0, W, H / 2.0));
    [hex(0x2A2A30, 1) setFill];
    NSRectFill(NSMakeRect(0, 0, W, 260));
    for (int i = 0; i < 4; i++) {
        NSArray *r = reps[i];
        CGFloat x = 40 + i * 560;
        [(NSBitmapImageRep *)r[0] drawInRect:NSMakeRect(x, 280, 512, 512) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil];
        [(NSBitmapImageRep *)r[1] drawInRect:NSMakeRect(x, 100, 128, 128) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil];
        [(NSBitmapImageRep *)r[2] drawInRect:NSMakeRect(x + 150, 132, 64, 64) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil];
        [(NSBitmapImageRep *)r[3] drawInRect:NSMakeRect(x + 236, 148, 32, 32) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil];
        NSDictionary *a = @{NSFontAttributeName: [NSFont systemFontOfSize:22 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: [NSColor whiteColor]};
        [@(names[i]) drawAtPoint:NSMakePoint(x + 300, 150) withAttributes:a];
    }
    [NSGraphicsContext restoreGraphicsState];
    [[sheet representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[dir stringByAppendingString:@"/sheet.png"] atomically:YES];
} return 0; }
