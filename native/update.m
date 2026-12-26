// The update check: asks GitHub for the newest release of Redframe. It sends nothing but the
// request itself (no id, no usage data), and the app compares the versions.

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include "redframe.h"

// The app's version from its bundle (CFBundleShortVersionString), or "" outside a bundle (a
// development build), where there is nothing to update.
uint64_t redframe_app_version(uint8_t *buf, size_t cap) {
    NSString *v = [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"];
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
