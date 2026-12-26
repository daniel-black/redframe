// Screenshot extras: drag the screenshot out of the quick-actions panel, and pin a screenshot
// as a small floating window.
#import <Cocoa/Cocoa.h>
#import "redframe.h"

// ---------------------------------------------------------------------------------------------
// Dragging out of the panel
// ---------------------------------------------------------------------------------------------

// YES once the pointer has moved far enough from `down` (window points) to start a drag.
static BOOL drag_moved(NSPoint down, NSEvent *e) {
    NSPoint p = e.locationInWindow;
    return hypot(p.x - down.x, p.y - down.y) >= 4;
}

// Starts dragging the file at `path` out of `view`, shown as `img` in `frame` (view points).
static void drag_file(NSView<NSDraggingSource> *view, NSEvent *e, NSString *path, NSRect frame, NSImage *img) {
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:[NSURL fileURLWithPath:path]];
    [item setDraggingFrame:frame contents:img];
    [view beginDraggingSessionWithItems:@[item] event:e source:view];
}

// A transparent view over the panel's thumbnail. A drag carries the PNG file to any app; a plain
// click posts "shot-click" (Blood opens the editor).
@interface RedframeDragView : NSView <NSDraggingSource>
@property(nonatomic, copy) NSString *path;
@end

@implementation RedframeDragView {
    NSPoint _down;
    BOOL _dragging;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:[NSCursor openHandCursor]]; }
- (void)mouseDown:(NSEvent *)e { _down = e.locationInWindow; _dragging = NO; }
- (void)mouseDragged:(NSEvent *)e {
    if (_dragging || !self.path.length) return;
    if (!drag_moved(_down, e)) return;
    _dragging = YES;
    NSImage *img = [[NSImage alloc] initWithContentsOfURL:[NSURL fileURLWithPath:self.path]];
    NSRect frame = self.bounds;
    if (img.size.width > 0 && img.size.height > 0) {
        // Drag a copy the size of the thumbnail, keeping the image's shape.
        CGFloat k = MIN(frame.size.width / img.size.width, frame.size.height / img.size.height);
        NSSize sz = NSMakeSize(img.size.width * k, img.size.height * k);
        frame = NSMakeRect(NSMidX(self.bounds) - sz.width / 2, NSMidY(self.bounds) - sz.height / 2, sz.width, sz.height);
    }
    drag_file(self, e, self.path, frame, img);
}
- (void)mouseUp:(NSEvent *)e {
    if (!_dragging) redframe_post(@"shot-click");
    _dragging = NO;
}
- (NSDragOperation)draggingSession:(NSDraggingSession *)s sourceOperationMaskForDraggingContext:(NSDraggingContext)c {
    return NSDragOperationCopy;
}
- (void)draggingSession:(NSDraggingSession *)s endedAtPoint:(NSPoint)p operation:(NSDragOperation)op {
    if (op != NSDragOperationNone) redframe_post(@"shot-dragged");
}
@end

static RedframeDragView *g_drag_view;

// Puts the drag area over the panel window titled `title`, at (x, y, w, h) in points from the
// window's top left, for the file at `path`. An empty path removes it.
void redframe_shot_drag(const uint8_t *tp, size_t tn, double x, double y, double w, double h, const uint8_t *pp, size_t pn) {
    NSString *title = redframe_str(tp, tn);
    NSString *path = redframe_str(pp, pn);
    if (!path.length || w <= 0 || h <= 0) {
        [g_drag_view removeFromSuperview];
        g_drag_view = nil;
        return;
    }
    NSWindow *win = redframe_window_titled(title);
    NSView *host = win.contentView;
    if (!host) return;
    NSRect r = host.isFlipped ? NSMakeRect(x, y, w, h) : NSMakeRect(x, host.bounds.size.height - y - h, w, h);
    if (!g_drag_view || g_drag_view.superview != host) {
        [g_drag_view removeFromSuperview];
        g_drag_view = [[RedframeDragView alloc] initWithFrame:r];
        [host addSubview:g_drag_view positioned:NSWindowAbove relativeTo:nil];
    }
    g_drag_view.frame = r;
    g_drag_view.path = path;
    g_drag_view.toolTip = @"Drag into any app, or click to edit";
    [win invalidateCursorRectsForView:g_drag_view];
}

// ---------------------------------------------------------------------------------------------
// Pinned screenshots
// ---------------------------------------------------------------------------------------------

// The image in a pinned window. It drags the file out like the panel does; a drag on the
// image with the Option key held moves the window instead (the background moves it too).
@interface RedframePinView : NSImageView <NSDraggingSource>
@property(nonatomic, copy) NSString *path;
@end

@implementation RedframePinView {
    NSPoint _down;
    BOOL _dragged;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)mouseDownCanMoveWindow { return YES; }
- (void)mouseDown:(NSEvent *)e { _down = e.locationInWindow; _dragged = NO; }
- (void)mouseDragged:(NSEvent *)e {
    if (_dragged) return;
    if (!drag_moved(_down, e)) return;
    _dragged = YES;
    if (e.modifierFlags & NSEventModifierFlagOption) {
        [self.window performWindowDragWithEvent:e];
        return;
    }
    drag_file(self, e, self.path, self.bounds, self.image);
}
- (void)mouseUp:(NSEvent *)e {
    if (!_dragged && e.clickCount == 2) [self.window close];
}
- (NSDragOperation)draggingSession:(NSDraggingSession *)s sourceOperationMaskForDraggingContext:(NSDraggingContext)c {
    return NSDragOperationCopy;
}
@end

@interface RedframePinPanel : NSPanel
@end

@implementation RedframePinPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)cancelOperation:(id)sender { [self close]; }
@end

static NSMutableArray<NSWindow *> *g_pins;

// Opens the image at `path` in a small floating window that stays above other windows.
// Esc or a double-click closes it; drag the image into any app; drag the title bar to move it.
uint64_t redframe_pin(const uint8_t *p, size_t n) {
    NSString *path = redframe_str(p, n);
    NSImage *img = [[NSImage alloc] initWithContentsOfFile:path];
    if (!img || img.size.width <= 0 || img.size.height <= 0) return 0;
    // The PNG records its pixel density, so size is in points. Start at most 480 x 360.
    NSSize sz = img.size;
    CGFloat k = MIN(1.0, MIN(480.0 / sz.width, 360.0 / sz.height));
    NSSize show = NSMakeSize(round(sz.width * k), round(sz.height * k));
    NSPoint m = [NSEvent mouseLocation];
    NSRect frame = NSMakeRect(m.x - show.width / 2, m.y - show.height / 2, show.width, show.height);
    RedframePinPanel *w = [[RedframePinPanel alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView | NSWindowStyleMaskUtilityWindow
        backing:NSBackingStoreBuffered defer:NO];
    w.title = @"Pinned Screenshot";
    w.titlebarAppearsTransparent = YES;
    w.titleVisibility = NSWindowTitleHidden;
    w.level = NSFloatingWindowLevel;
    w.floatingPanel = YES;
    w.hidesOnDeactivate = NO;
    w.releasedWhenClosed = NO;
    w.movableByWindowBackground = YES;
    w.contentAspectRatio = sz;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    w.minSize = NSMakeSize(80, 60);
    RedframePinView *v = [[RedframePinView alloc] initWithFrame:NSMakeRect(0, 0, show.width, show.height)];
    v.image = img;
    v.path = path;
    v.imageScaling = NSImageScaleProportionallyUpOrDown;
    v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    v.toolTip = @"Drag into any app. Double-click or press Esc to close.";
    w.contentView = v;
    w.contentView.wantsLayer = YES;
    w.contentView.layer.cornerRadius = 8;
    w.contentView.layer.masksToBounds = YES;
    if (!g_pins) g_pins = [NSMutableArray array];
    // Drop closed pins.
    NSMutableArray *open = [NSMutableArray array];
    for (NSWindow *pw in g_pins) if (pw.isVisible) [open addObject:pw];
    g_pins = open;
    [g_pins addObject:w];
    [w makeKeyAndOrderFront:nil];
    return 1;
}

// Puts a file on the clipboard, so it pastes into Messages, Slack, Mail or Finder.
// Runs only when the user clicks Copy. Returns 1 on success.
uint64_t redframe_copy_file(const uint8_t *p, size_t n) {
    NSURL *url = [NSURL fileURLWithPath:redframe_str(p, n)];
    if (![[NSFileManager defaultManager] fileExistsAtPath:url.path]) return 0;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    return [pb writeObjects:@[url]] ? 1 : 0;
}

// ---------------------------------------------------------------------------------------------
// Share: the macOS share menu (Messages, Mail, AirDrop, Notes, ...) for a file
// ---------------------------------------------------------------------------------------------

// The picker stays alive while its menu is open.
static NSSharingServicePicker *g_share_picker;

// A fresh, empty folder for files made to be shared (a rendered screenshot). The files from the
// last share go: a share service reads its file soon after the pick.
uint64_t redframe_share_dir(uint8_t *buf, size_t cap) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"Redframe Share"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:dir error:nil];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return redframe_copy_out(dir, buf, cap);
}

// Shows the share menu for the file at `path`, at the pointer (the button just clicked), in
// the Redframe window under it. Returns 1 when the menu opened.
uint64_t redframe_share(const uint8_t *p, size_t n) {
    NSString *path = redframe_str(p, n);
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return 0;
    NSPoint m = [NSEvent mouseLocation];
    NSWindow *w = [NSApp windowWithWindowNumber:[NSWindow windowNumberAtPoint:m belowWindowWithWindowNumber:0]];
    if (!w) w = NSApp.keyWindow;
    NSView *v = w.contentView;
    if (!v) return 0;
    NSPoint at = [v convertPoint:[w convertPointFromScreen:m] fromView:nil];
    g_share_picker = [[NSSharingServicePicker alloc] initWithItems:@[[NSURL fileURLWithPath:path]]];
    [g_share_picker showRelativeToRect:NSMakeRect(at.x - 2, at.y - 2, 4, 4) ofView:v preferredEdge:NSRectEdgeMinY];
    return 1;
}

// Puts plain text on the clipboard (the captions' transcript). Returns 1 on success.
uint64_t redframe_copy_string(const uint8_t *p, size_t n) {
    NSString *text = redframe_str(p, n);
    if (text.length == 0) return 0;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    return [pb setString:text forType:NSPasteboardTypeString] ? 1 : 0;
}

// ---------------------------------------------------------------------------------------------
// Copy Text (OCR)
// ---------------------------------------------------------------------------------------------

#import <Vision/Vision.h>

// The text in the image at `url`, in reading order, inside the crop (x, y, w, h: fractions from
// the top left; w = 0 for the whole image). Sets `*err` on failure.
static NSString *ocr_text(NSURL *url, double cx, double cy, double cw, double ch, NSError **err) {
    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
    req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    req.usesLanguageCorrection = YES;
    req.automaticallyDetectsLanguage = YES;
    if (cw > 0 && ch > 0 && (cx > 0.0005 || cy > 0.0005 || cw < 0.9995 || ch < 0.9995)) {
        // Vision's region of interest has its origin at the bottom left.
        req.regionOfInterest = CGRectMake(cx, 1 - cy - ch, cw, ch);
    }
    VNImageRequestHandler *h = [[VNImageRequestHandler alloc] initWithURL:url options:@{}];
    if (![h performRequests:@[req] error:err]) return nil;
    // Lines in reading order: top to bottom (Vision's y grows upward), then left to right.
    NSArray<VNRecognizedTextObservation *> *obs = [req.results sortedArrayUsingComparator:^NSComparisonResult(VNRecognizedTextObservation *a, VNRecognizedTextObservation *b) {
        CGFloat ya = CGRectGetMidY(a.boundingBox), yb = CGRectGetMidY(b.boundingBox);
        if (fabs(ya - yb) > 0.01) return ya > yb ? NSOrderedAscending : NSOrderedDescending;
        return a.boundingBox.origin.x < b.boundingBox.origin.x ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (VNRecognizedTextObservation *o in obs) {
        NSString *t = [o topCandidates:1].firstObject.string;
        if (t.length) [lines addObject:t];
    }
    return [lines componentsJoinedByString:@"\n"];
}

// Recognizes the text in the image at `path` (inside the crop x, y, w, h, fractions from the top
// left) and puts it on the clipboard. Runs when the user clicks Copy Text. Posts
// "ocr-done CHARS" (0 when the image has no text) or "ocr-error MESSAGE".
void redframe_copy_text(const uint8_t *p, size_t n, double cx, double cy, double cw, double ch) {
    NSString *path = redframe_str(p, n);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
        NSError *err = nil;
        NSString *text = ocr_text([NSURL fileURLWithPath:path], cx, cy, cw, ch, &err);
        if (!text) {
            redframe_post([@"ocr-error " stringByAppendingString:err.localizedDescription ?: @"text recognition failed"]);
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (text.length) {
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                [pb clearContents];
                [pb setString:text forType:NSPasteboardTypeString];
            }
            redframe_post([NSString stringWithFormat:@"ocr-done %lu", (unsigned long)text.length]);
        });
        }
    });
}
