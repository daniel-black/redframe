// The event queue from native code to Blood.
//
// Native work finishes on background queues (capture callbacks, export, permission prompts).
// Each result becomes one text line in a locked queue, and one byte goes into a pipe whose read
// end Blood watches with `Shell.fd`. Blood then drains the queue with `redframe_event_next`.
#if !__has_feature(objc_arc)
#error "Redframe's native code requires ARC"
#endif
#import "redframe.h"
#include <fcntl.h>
#include <pthread.h>
#include <unistd.h>

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<NSString *> *g_queue;
static int g_pipe[2] = {-1, -1};

static void ensure_pipe(void) {
    if (g_pipe[0] >= 0) return;
    if (pipe(g_pipe) != 0) return;
    fcntl(g_pipe[0], F_SETFL, O_NONBLOCK);
    fcntl(g_pipe[1], F_SETFL, O_NONBLOCK);
    fcntl(g_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(g_pipe[1], F_SETFD, FD_CLOEXEC);
}

void redframe_post(NSString *line) {
    pthread_mutex_lock(&g_mu);
    if (!g_queue) g_queue = [NSMutableArray array];
    [g_queue addObject:line];
    ensure_pipe();
    pthread_mutex_unlock(&g_mu);
    char c = 1;
    if (g_pipe[1] >= 0) (void)write(g_pipe[1], &c, 1);
}

NSString *redframe_str(const uint8_t *p, size_t n) {
    if (!p || n == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

uint64_t redframe_copy_out(NSString *s, uint8_t *buf, size_t cap) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (buf && d.length <= cap) memcpy(buf, d.bytes, d.length);
    return d.length;
}

int32_t redframe_event_fd(void) {
    pthread_mutex_lock(&g_mu);
    ensure_pipe();
    pthread_mutex_unlock(&g_mu);
    return g_pipe[0];
}

uint64_t redframe_event_next(uint8_t *buf, size_t cap) {
    char junk[256];
    if (g_pipe[0] >= 0) {
        while (read(g_pipe[0], junk, sizeof junk) > 0) {}
    }
    NSString *line = nil;
    pthread_mutex_lock(&g_mu);
    if (g_queue.count > 0) {
        line = g_queue[0];
        [g_queue removeObjectAtIndex:0];
    }
    pthread_mutex_unlock(&g_mu);
    if (!line) return 0;
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    size_t n = d.length < cap ? d.length : cap;
    if (buf && n) memcpy(buf, d.bytes, n);
    return n;
}
