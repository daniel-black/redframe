// The update check: asks GitHub for the newest release of Redframe. It sends nothing but the
// request itself (no id, no usage data), and the app compares the versions.

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include "redframe.h"
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdlib.h>

// The app's version from its bundle (CFBundleShortVersionString), or "" outside a bundle (a
// development build), where there is nothing to update.
// The app bundle: the main bundle, or for the command-line helper (Contents/Helpers/redframe,
// see scripts/bundle.sh) the app it sits in. The helper's own main bundle has no Info.plist.
static NSBundle *app_bundle(void) {
    NSBundle *main = [NSBundle mainBundle];
    if (main.infoDictionary[@"CFBundleShortVersionString"]) return main;
    char raw[PATH_MAX], real[PATH_MAX];
    uint32_t n = sizeof raw;
    if (_NSGetExecutablePath(raw, &n) != 0 || !realpath(raw, real)) return main;
    NSString *dir = [NSString stringWithUTF8String:real].stringByDeletingLastPathComponent;
    if (![dir.lastPathComponent isEqualToString:@"Helpers"]) return main;
    NSString *contents = dir.stringByDeletingLastPathComponent;
    if (![contents.lastPathComponent isEqualToString:@"Contents"]) return main;
    return [NSBundle bundleWithPath:contents.stringByDeletingLastPathComponent] ?: main;
}

uint64_t redframe_app_version(uint8_t *buf, size_t cap) {
    NSString *v = app_bundle().infoDictionary[@"CFBundleShortVersionString"];
    return redframe_copy_out([v isKindOfClass:[NSString class]] ? v : @"", buf, cap);
}

// Fetches the latest release of `owner/repo` in the background and posts `update TAG URL` (the
// release's tag and its web page). A failure (offline, no release yet, GitHub busy) posts nothing.
void redframe_check_update(const uint8_t *p, size_t n) {
    @autoreleasepool {
    NSString *repo = redframe_str(p, n);
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.github.com/repos/%@/releases/latest", repo]];
    if (!repo.length || !url) return;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"Redframe" forHTTPHeaderField:@"User-Agent"];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        if (err || code != 200 || !data) return;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) return;
        id tag = obj[@"tag_name"], page = obj[@"html_url"];
        if (![tag isKindOfClass:[NSString class]] || ![page isKindOfClass:[NSString class]]) return;
        // One line, two words: the event format has no room for spaces.
        NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
        if ([tag rangeOfCharacterFromSet:ws].location != NSNotFound || [page rangeOfCharacterFromSet:ws].location != NSNotFound) return;
        redframe_post([NSString stringWithFormat:@"update %@ %@", tag, page]);
    }];
    [task resume];
    [session finishTasksAndInvalidate];
    }
}

// Opens a web page in the default browser. Only https links open.
void redframe_open_url(const uint8_t *p, size_t n) {
    NSURL *u = [NSURL URLWithString:redframe_str(p, n)];
    if (u && [u.scheme isEqualToString:@"https"]) [[NSWorkspace sharedWorkspace] openURL:u];
}

// ---------------------------------------------------------------------------------------------
// Sparkle: the update window (release notes, Install Update) for an app built by bundle.sh
// ---------------------------------------------------------------------------------------------

// Sparkle's classes, declared here: the framework loads at run time from the app's Frameworks
// folder, so development builds and tests run without it.
@protocol RedframeSparkleController
- (instancetype)initWithStartingUpdater:(BOOL)start updaterDelegate:(id)updaterDelegate userDriverDelegate:(id)userDriverDelegate;
- (id)updater;
- (void)checkForUpdates:(id)sender;
@end

@protocol RedframeSparkleUpdater
- (void)setAutomaticallyChecksForUpdates:(BOOL)on;
- (void)checkForUpdatesInBackground;
@end

static id g_sparkle;

// Sparkle's "Check for Updates…": its window shows the result, "up to date" included.
void redframe_sparkle_check(void) {
    if (g_sparkle) [g_sparkle checkForUpdates:nil];
}

// Starts Sparkle the first time (when the app has it and a feed), and turns its scheduled checks
// on or off. Returns 1 when Sparkle runs: the app's own update check then stays quiet.
uint64_t redframe_sparkle(uint64_t automatic) {
    static BOOL tried;
    if (!g_sparkle) {
        if (tried) return 0;
        tried = YES;
        NSBundle *app = [NSBundle mainBundle];
        if (![app.infoDictionary[@"SUFeedURL"] isKindOfClass:[NSString class]]) return 0;
        NSBundle *fw = [NSBundle bundleWithPath:[app.privateFrameworksPath stringByAppendingPathComponent:@"Sparkle.framework"]];
        NSError *err = nil;
        if (!fw || ![fw loadAndReturnError:&err]) {
            NSLog(@"Redframe: Sparkle did not load: %@", err);
            return 0;
        }
        Class c = NSClassFromString(@"SPUStandardUpdaterController");
        if (!c) return 0;
        g_sparkle = [[c alloc] initWithStartingUpdater:YES updaterDelegate:nil userDriverDelegate:nil];
        if (!g_sparkle) return 0;
        redframe_menubar_updates(g_sparkle);
    }
    [[g_sparkle updater] setAutomaticallyChecksForUpdates:automatic != 0];
    return 1;
}
