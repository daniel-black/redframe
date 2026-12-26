// The menu bar item: Redframe's home while no window is open. Menu choices post events to Blood:
//   "menu record", "menu stop", "menu home", "menu settings", "menu quit",
//   and "shot display|area|window|previous" (the same events the screenshot shortcuts post).
#import <Cocoa/Cocoa.h>
#import "redframe.h"

@interface RedframeMenuTarget : NSObject
@end

@implementation RedframeMenuTarget
- (void)choose:(NSMenuItem *)item { redframe_post(item.representedObject); }
@end

static NSStatusItem *g_status;
static RedframeMenuTarget *g_target;
static NSMenuItem *g_record_item;
static NSMenuItem *g_previous_item;
static BOOL g_previous_on;
static int g_recording = -1;

static NSMenuItem *add_item(NSMenu *menu, NSString *title, NSString *event, NSString *key, NSEventModifierFlags mods) {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:@selector(choose:) keyEquivalent:key ?: @""];
    it.keyEquivalentModifierMask = mods;
    it.target = g_target;
    it.representedObject = event;
    [menu addItem:it];
    return it;
}

static NSImage *status_image(BOOL recording) {
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightMedium];
    NSImage *img = [[NSImage imageWithSystemSymbolName:recording ? @"record.circle.fill" : @"record.circle"
        accessibilityDescription:@"Redframe"] imageWithSymbolConfiguration:cfg];
    if (recording) {
        // A red dot while recording, like the system's own indicator.
        NSImageSymbolConfiguration *red = [NSImageSymbolConfiguration configurationWithPaletteColors:@[[NSColor whiteColor], [NSColor systemRedColor]]];
        img = [img imageWithSymbolConfiguration:red];
        img.template = NO;
    } else {
        img.template = YES;
    }
    return img;
}

// Shows (on = 1) or removes (on = 0) the menu bar item.
void redframe_menubar(uint64_t on) {
    if (!on) {
        if (g_status) [[NSStatusBar systemStatusBar] removeStatusItem:g_status];
        g_status = nil;
        g_previous_item = nil;
        g_recording = -1;
        return;
    }
    if (g_status) return;
    g_target = [RedframeMenuTarget new];
    g_status = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    g_status.button.image = status_image(NO);
    g_status.button.toolTip = @"Redframe";
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Redframe"];
    menu.autoenablesItems = NO;
    g_record_item = add_item(menu, @"Record Screen…", @"menu record", nil, 0);
    add_item(menu, @"Record a Window…", @"menu record-window", @"2", NSEventModifierFlagOption | NSEventModifierFlagShift);
    [menu addItem:[NSMenuItem separatorItem]];
    add_item(menu, @"Capture Screen", @"shot display", @"3", NSEventModifierFlagOption | NSEventModifierFlagShift);
    add_item(menu, @"Capture Area", @"shot area", @"4", NSEventModifierFlagOption | NSEventModifierFlagShift);
    g_previous_item = add_item(menu, @"Capture Previous Area", @"shot previous", @"6", NSEventModifierFlagOption | NSEventModifierFlagShift);
    g_previous_item.enabled = g_previous_on;
    add_item(menu, @"Capture Window", @"shot window", @"5", NSEventModifierFlagOption | NSEventModifierFlagShift);
    [menu addItem:[NSMenuItem separatorItem]];
    add_item(menu, @"Open Redframe", @"menu home", nil, 0);
    add_item(menu, @"Settings…", @"menu settings", @",", NSEventModifierFlagCommand);
    [menu addItem:[NSMenuItem separatorItem]];
    add_item(menu, @"Quit Redframe", @"menu quit", @"q", NSEventModifierFlagCommand);
    g_status.menu = menu;
    g_recording = 0;
}

// The system's quit request (Quit & Reopen after a permission change, Dock > Quit, log out).
// The UI toolkit turns it into window closes, and Redframe keeps running when its windows close,
// so Redframe answers it itself: it posts "menu quit" and Blood ends the app.
@interface RedframeQuitHandler : NSObject
@end

@implementation RedframeQuitHandler
- (void)quit:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    redframe_post(@"menu quit");
}
@end

static RedframeQuitHandler *g_quit_handler;

// Sparkle's updater controller, once it runs: "Check for Updates…" in both menus goes to it.
static id g_update_target;
static BOOL g_app_update_done;
static BOOL g_app_menu_done;

static NSMenuItem *update_item(void) {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:@"Check for Updates…" action:@selector(checkForUpdates:) keyEquivalent:@""];
    it.target = g_update_target;
    return it;
}

// In the app menu: after Settings…, or after About when there is no Settings.
static void add_app_update_item(NSMenu *app) {
    if (g_app_update_done || !g_update_target || !app) return;
    g_app_update_done = YES;
    NSInteger at = app.numberOfItems > 0 ? 1 : 0;
    for (NSInteger i = 0; i < app.numberOfItems; i++) {
        if ([[app itemAtIndex:i].keyEquivalent isEqualToString:@","]) { at = i + 1; break; }
    }
    [app insertItem:update_item() atIndex:at];
}

void redframe_menubar_updates(id target) {
    g_update_target = target;
    if (g_status.menu) {
        NSMenu *m = g_status.menu;
        NSInteger at = [m indexOfItemWithRepresentedObject:@"menu settings"];
        [m insertItem:update_item() atIndex:at >= 0 ? at + 1 : m.numberOfItems];
    }
    if (g_app_menu_done && NSApp.mainMenu.numberOfItems > 0) add_app_update_item([NSApp.mainMenu itemAtIndex:0].submenu);
}

// Adds "Settings…" (⌘,) to the app menu once the UI toolkit has built it, points Quit (⌘Q) at
// Redframe's own quit, and takes over the system's quit request.
static void add_app_menu_settings(void) {
    if (g_app_menu_done) return;
    NSMenu *main = NSApp.mainMenu;
    if (main.numberOfItems == 0) return;
    NSMenu *app = [main itemAtIndex:0].submenu;
    if (!app) return;
    g_app_menu_done = YES;
    if (!g_target) g_target = [RedframeMenuTarget new];
    // AppKit installs its quit handler while launching, before the toolkit builds the menu, so
    // this one replaces it.
    g_quit_handler = [RedframeQuitHandler new];
    [[NSAppleEventManager sharedAppleEventManager] setEventHandler:g_quit_handler andSelector:@selector(quit:reply:)
        forEventClass:kCoreEventClass andEventID:kAEQuitApplication];
    BOOL has_settings = NO;
    for (NSMenuItem *it in app.itemArray) {
        if ([it.keyEquivalent isEqualToString:@","]) has_settings = YES;
        if ([it.keyEquivalent isEqualToString:@"q"] && (it.keyEquivalentModifierMask & NSEventModifierFlagCommand)) {
            it.target = g_target;
            it.action = @selector(choose:);
            it.representedObject = @"menu quit";
        }
    }
    if (!has_settings) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(choose:) keyEquivalent:@","];
        it.target = g_target;
        it.representedObject = @"menu settings";
        NSInteger at = app.numberOfItems > 0 ? 1 : 0;
        [app insertItem:[NSMenuItem separatorItem] atIndex:at];
        [app insertItem:it atIndex:at + 1];
    }
    add_app_update_item(app);
}

// Switches the item between idle and recording (a red icon and a Stop command).
void redframe_menubar_recording(uint64_t on) {
    add_app_menu_settings();
    if (!g_status || g_recording == (int)on) return;
    g_recording = (int)on;
    g_status.button.image = status_image(on != 0);
    g_record_item.title = on ? @"Stop Recording" : @"Record Screen…";
    g_record_item.representedObject = on ? @"menu stop" : @"menu record";
    g_record_item.keyEquivalent = on ? @"2" : @"";
    g_record_item.keyEquivalentModifierMask = on ? (NSEventModifierFlagCommand | NSEventModifierFlagShift) : 0;
}

// Enables (on = 1) or greys out (on = 0) Capture Previous Area: it is off until the first area
// screenshot. Kept for a menu built later.
void redframe_menubar_previous(uint64_t on) {
    g_previous_on = on != 0;
    g_previous_item.enabled = g_previous_on;
}

// ---------------------------------------------------------------------------------------------
// Settings helpers
// ---------------------------------------------------------------------------------------------

#import <ServiceManagement/ServiceManagement.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// Asks for a folder with the standard panel. Posts "folder PATH", or nothing on Cancel.
void redframe_choose_folder(const uint8_t *start, size_t start_len) {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseFiles = NO;
    p.canChooseDirectories = YES;
    p.canCreateDirectories = YES;
    p.allowsMultipleSelection = NO;
    p.prompt = @"Choose";
    p.message = @"Choose where Redframe saves exports.";
    NSString *dir = redframe_str(start, start_len);
    if (dir.length) p.directoryURL = [NSURL fileURLWithPath:dir isDirectory:YES];
    [NSApp activateIgnoringOtherApps:YES];
    [p beginWithCompletionHandler:^(NSModalResponse r) {
        if (r == NSModalResponseOK && p.URL.path) redframe_post([@"folder " stringByAppendingString:p.URL.path]);
    }];
}

// Opens a panel to choose a PNG or JPEG wallpaper. Posts "bg-image PATH" when one is chosen.
void redframe_choose_image(const uint8_t *start, size_t start_len) {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseFiles = YES;
    p.canChooseDirectories = NO;
    p.allowsMultipleSelection = NO;
    p.allowedContentTypes = @[UTTypePNG, UTTypeJPEG];
    p.prompt = @"Use Image";
    p.message = @"Choose a background image. Redframe copies it into the project.";
    NSString *dir = redframe_str(start, start_len);
    if (dir.length) p.directoryURL = [NSURL fileURLWithPath:dir isDirectory:YES];
    [NSApp activateIgnoringOtherApps:YES];
    [p beginWithCompletionHandler:^(NSModalResponse r) {
        if (r == NSModalResponseOK && p.URL.path) redframe_post([@"bg-image " stringByAppendingString:p.URL.path]);
    }];
}

// Launch at login. `set`: 0 turns it off, 1 on, anything else only reads it.
// Returns 1 when on, 2 when it waits for approval in System Settings, else 0.
// A failure posts "login-error MESSAGE".
uint64_t redframe_login_item(uint64_t set) {
    SMAppService *svc = [SMAppService mainAppService];
    if (set == 0 || set == 1) {
        NSError *err = nil;
        BOOL ok = set ? [svc registerAndReturnError:&err] : [svc unregisterAndReturnError:&err];
        if (!ok) redframe_post([@"login-error " stringByAppendingString:err.localizedDescription ?: @"unknown error"]);
    }
    switch (svc.status) {
        case SMAppServiceStatusEnabled: return 1;
        case SMAppServiceStatusRequiresApproval: return 2;
        default: return 0;
    }
}

// The visible frame (x, y, w, h in the coordinates redframe_main_screen uses) of a screen:
// display_id 0 is the screen under the pointer, else the screen of that CGDirectDisplayID.
void redframe_screen_frame(uint64_t display_id, double *out, size_t n) {
    if (n < 4) return;
    NSScreen *pick = nil;
    if (display_id) {
        for (NSScreen *s in [NSScreen screens]) {
            if ([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == (uint32_t)display_id) { pick = s; break; }
        }
    } else {
        NSPoint m = [NSEvent mouseLocation];
        for (NSScreen *s in [NSScreen screens]) {
            if (NSPointInRect(m, s.frame)) { pick = s; break; }
        }
    }
    if (!pick) pick = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    if (!pick) return;
    NSRect v = pick.visibleFrame;
    out[0] = v.origin.x;
    out[1] = v.origin.y;
    out[2] = v.size.width;
    out[3] = v.size.height;
}

// ---------------------------------------------------------------------------------------------
// Trash with undo
// ---------------------------------------------------------------------------------------------

static NSURL *g_trashed_at;
static NSString *g_trashed_from;

// Moves a file or folder to the Trash and remembers where it went, for redframe_untrash.
// Returns 1 on success.
uint64_t redframe_trash_undoable(const uint8_t *p, size_t n) {
    NSString *path = redframe_str(p, n);
    NSURL *at = nil;
    if (![[NSFileManager defaultManager] trashItemAtURL:[NSURL fileURLWithPath:path] resultingItemURL:&at error:nil]) return 0;
    g_trashed_at = at;
    g_trashed_from = path;
    redframe_thumbs_forget_prefix(path);
    return 1;
}

// Puts the last trashed item back where it was. Returns 1 on success.
uint64_t redframe_untrash(void) {
    if (!g_trashed_at || !g_trashed_from) return 0;
    BOOL ok = [[NSFileManager defaultManager] moveItemAtURL:g_trashed_at toURL:[NSURL fileURLWithPath:g_trashed_from] error:nil];
    g_trashed_at = nil;
    g_trashed_from = nil;
    return ok ? 1 : 0;
}

// ---------------------------------------------------------------------------------------------
// Popup menus in Redframe's windows (the library's View menu)
// ---------------------------------------------------------------------------------------------

// Shows a menu at the pointer. `spec` has one line per row: "-" a separator, "#Title" a section
// heading, or "EVENT<TAB>Title<TAB>FLAGS" an item, where FLAGS may hold "c" (checked) and "d"
// (disabled). Choosing an item posts EVENT. The menu opens after the current turn returns, so
// the click that asked for it finishes first.
void redframe_popup_menu(const uint8_t *p, size_t n) {
    NSString *spec = redframe_str(p, n);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_target) g_target = [RedframeMenuTarget new];
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
        menu.autoenablesItems = NO;
        for (NSString *line in [spec componentsSeparatedByString:@"\n"]) {
            if (!line.length) continue;
            if ([line isEqualToString:@"-"]) { [menu addItem:[NSMenuItem separatorItem]]; continue; }
            if ([line hasPrefix:@"#"]) {
                [menu addItem:[NSMenuItem sectionHeaderWithTitle:[line substringFromIndex:1]]];
                continue;
            }
            NSArray<NSString *> *f = [line componentsSeparatedByString:@"\t"];
            if (f.count < 2) continue;
            NSMenuItem *it = add_item(menu, f[1], f[0], nil, 0);
            NSString *flags = f.count > 2 ? f[2] : @"";
            if ([flags containsString:@"c"]) it.state = NSControlStateValueOn;
            if ([flags containsString:@"d"]) it.enabled = NO;
        }
        [menu popUpMenuPositioningItem:nil atLocation:[NSEvent mouseLocation] inView:nil];
    });
}
