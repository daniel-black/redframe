// Captions: on-device speech to text with Apple's Speech framework.
//
// `redframe_transcribe` reads one audio track of a file (voice.m4a, or the microphone track of a
// recording's screen.mov) as 16 kHz mono floats and feeds it to SFSpeechRecognizer in chunks of
// at most 55 s. Each chunk ends at the quietest 100 ms between 40 s and 55 s, so no word is cut
// in two. Chunks with no sound are skipped. Each chunk's word times are moved by the chunk's
// start, so the words are in the file's timeline. The result is a JSON file:
//
//   {"version":1,"lang":"en-US","words":[{"t":1.234,"d":0.31,"w":"Hello,"}, ...]}
//
// Recognition stays on this Mac (requiresOnDeviceRecognition). The audio streams through a
// buffer of about one chunk, so memory stays flat for any length.
//
// Permission: macOS kills a process that touches speech recognition without
// NSSpeechRecognitionUsageDescription in its Info.plist. Every entry point checks the key
// before it uses SFSpeechRecognizer, so the dev binary (no Info.plist) never touches it.
#if !__has_feature(objc_arc)
#error "Redframe's native code requires ARC"
#endif
#import "redframe.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <Speech/Speech.h>
#include <math.h>
#include <stdlib.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

// ---------------------------------------------------------------------------------------------
// Permission and the language list
// ---------------------------------------------------------------------------------------------

// YES when the main bundle has the usage text. Without it, SFSpeechRecognizer must not be used.
static BOOL speech_plist_ok(void) {
    id v = NSBundle.mainBundle.infoDictionary[@"NSSpeechRecognitionUsageDescription"];
    return [v isKindOfClass:NSString.class] && [(NSString *)v length] > 0;
}

// Speech permission: 0 not asked yet, 1 denied or restricted, 2 allowed, 3 this build cannot
// ask (no usage text). With `request` and not asked yet, shows the prompt and posts
// `speech-access 1|0` on the main thread when the user answers.
uint64_t redframe_speech_access(uint64_t request) {
    if (!speech_plist_ok()) return 3;
    SFSpeechRecognizerAuthorizationStatus st = [SFSpeechRecognizer authorizationStatus];
    if (st == SFSpeechRecognizerAuthorizationStatusAuthorized) return 2;
    if (st == SFSpeechRecognizerAuthorizationStatusDenied || st == SFSpeechRecognizerAuthorizationStatusRestricted) return 1;
    if (request) {
        [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus s) {
            BOOL ok = s == SFSpeechRecognizerAuthorizationStatusAuthorized;
            dispatch_async(dispatch_get_main_queue(), ^{
                redframe_post([NSString stringWithFormat:@"speech-access %d", ok ? 1 : 0]);
            });
        }];
    }
    return 0;
}

// "en_US" and "en-US" name the same locale. The list and the JSON use "en-US".
static NSString *speech_norm_id(NSString *s) {
    return [s stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
}

// The best on-device language for the user's preferred languages, then the current locale,
// then en-US. "" when none of them is on the list.
static NSString *speech_pick_default(NSArray<NSString *> *ids) {
    NSSet<NSString *> *have = [NSSet setWithArray:ids];
    NSString *region = NSLocale.currentLocale.countryCode;
    NSMutableArray<NSString *> *wants = [NSMutableArray arrayWithArray:NSLocale.preferredLanguages];
    [wants addObject:NSLocale.currentLocale.localeIdentifier];
    for (NSString *want in wants) {
        NSLocale *loc = [NSLocale localeWithLocaleIdentifier:want];
        NSString *lang = loc.languageCode;
        if (!lang.length) continue;
        NSString *exact = loc.countryCode.length ? [NSString stringWithFormat:@"%@-%@", lang, loc.countryCode] : nil;
        if (exact && [have containsObject:exact]) return exact;
        // A language without a region ("en") takes the region of the current locale.
        if (!exact && region.length) {
            NSString *guess = [NSString stringWithFormat:@"%@-%@", lang, region];
            if ([have containsObject:guess]) return guess;
        }
        if ([have containsObject:lang]) return lang;
        NSString *prefix = [lang stringByAppendingString:@"-"];
        for (NSString *i in ids) {
            if ([i hasPrefix:prefix]) return i;
        }
    }
    return [have containsObject:@"en-US"] ? @"en-US" : @"";
}

// The cached language list: @{@"default": id, @"langs": @[@{@"id", @"name"}]}, sorted by name.
// Without the usage text, the list is empty and SFSpeechRecognizer is not touched.
static NSDictionary *speech_langs(void) {
    static NSDictionary *cache;
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    @synchronized (lock) {
        if (cache) return cache;
        if (!speech_plist_ok()) return @{ @"default": @"", @"langs": @[] };
        NSLocale *here = NSLocale.currentLocale;
        NSMutableArray<NSDictionary *> *langs = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (NSLocale *loc in [SFSpeechRecognizer supportedLocales]) {
            @autoreleasepool {
                NSString *ident = speech_norm_id(loc.localeIdentifier);
                if (!ident.length || [seen containsObject:ident]) continue;
                SFSpeechRecognizer *r = [[SFSpeechRecognizer alloc] initWithLocale:loc];
                if (!r.supportsOnDeviceRecognition) continue;
                [seen addObject:ident];
                NSString *name = [here localizedStringForLocaleIdentifier:loc.localeIdentifier] ?: ident;
                [langs addObject:@{ @"id": ident, @"name": name }];
            }
        }
        [langs sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedStandardCompare:b[@"name"]];
        }];
        NSArray<NSString *> *ids = [langs valueForKey:@"id"];
        cache = @{ @"default": speech_pick_default(ids), @"langs": langs };
        return cache;
    }
}

// The on-device languages as JSON: {"default":"en-US","langs":[{"id":"en-US","name":"..."}]}.
// The first call builds the list (slow: one recognizer for each language), later calls use the
// cache. Does not ask for permission.
uint64_t redframe_speech_langs_json(uint8_t *buf, size_t cap) {
    @autoreleasepool {
        NSData *d = [NSJSONSerialization dataWithJSONObject:speech_langs() options:0 error:nil];
        NSString *s = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
        return redframe_copy_out(s ?: @"{\"default\":\"\",\"langs\":[]}", buf, cap);
    }
}

// YES when `lang` is on the on-device list.
static BOOL speech_lang_ok(NSString *lang) {
    for (NSDictionary *l in speech_langs()[@"langs"]) {
        if ([l[@"id"] isEqualToString:lang]) return YES;
    }
    return NO;
}

// ---------------------------------------------------------------------------------------------
// Transcription
// ---------------------------------------------------------------------------------------------

static const double SPEECH_RATE = 16000;
// Chunk lengths in seconds: a chunk ends at the quietest window between MIN and MAX.
static const double CHUNK_MIN = 40, CHUNK_MAX = 55;
// The window for the quiet search and the silence test, in seconds, and its step.
static const double QUIET_WIN = 0.1, QUIET_STEP = 0.01;
// A chunk whose loudest window is below this RMS (about -50 dBFS) has no words to find.
static const double SILENT_RMS = 0.003;
// How long one chunk can take to recognize, in seconds.
static const double CHUNK_TIMEOUT = 120;

// One transcription. `cancelled` is set (under g_job_lock) by a newer job or by cancel.
@interface RedframeSpeechJob : NSObject
@property(atomic) BOOL cancelled;
@property(nonatomic, copy) NSString *src, *out, *lang;
// The source time of the chunk being recognized, in seconds (for logs and tests).
@property(nonatomic) double chunkStart;
@property(nonatomic, strong) SFSpeechRecognizer *recognizer;
@property(nonatomic, strong) NSOperationQueue *queue;
@end

@implementation RedframeSpeechJob
@end

static NSObject *g_job_lock;
static RedframeSpeechJob *g_job;

// Posts `line` unless the job was cancelled. Under the lock, so nothing is posted after cancel.
static BOOL job_post(RedframeSpeechJob *job, NSString *line) {
    @synchronized (g_job_lock) {
        if (job.cancelled) return NO;
        redframe_post(line);
        return YES;
    }
}

static BOOL speech_no_speech_error(NSError *e) {
    // kAFAssistantErrorDomain 1110: "No speech detected".
    if ([e.domain isEqualToString:@"kAFAssistantErrorDomain"] && e.code == 1110) return YES;
    return [e.localizedDescription rangeOfString:@"No speech" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

// Recognizes one chunk: `n` mono float samples at `rate`. Returns the words (@{t, d, w}, times
// from the chunk's start), or nil with `*err` set to a message for the user. A cancelled job
// returns an empty list.
static NSArray<NSDictionary *> *recognize_chunk_sf(RedframeSpeechJob *job, const float *samples, int64_t n, double rate, NSString **err) {
    if (!job.recognizer) {
        SFSpeechRecognizer *r = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:job.lang]];
        if (!r || !r.supportsOnDeviceRecognition) { *err = @"This Mac cannot make captions in this language."; return nil; }
        job.queue = [[NSOperationQueue alloc] init];
        job.queue.maxConcurrentOperationCount = 1;
        job.queue.name = @"redframe.speech.results";
        r.queue = job.queue;
        r.defaultTaskHint = SFSpeechRecognitionTaskHintDictation;
        job.recognizer = r;
    }
    SFSpeechRecognizer *rec = job.recognizer;
    if (!rec.isAvailable) { *err = @"Speech recognition is not available right now. Try again later."; return nil; }

    SFSpeechAudioBufferRecognitionRequest *req = [[SFSpeechAudioBufferRecognitionRequest alloc] init];
    req.requiresOnDeviceRecognition = YES;
    req.shouldReportPartialResults = NO;
    req.taskHint = SFSpeechRecognitionTaskHintDictation;
    if (@available(macOS 13.0, *)) req.addsPunctuation = YES;

    NSObject *box = [NSObject new];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL finished = NO;
    __block NSArray<NSDictionary *> *words = nil;
    __block NSError *error = nil;
    SFSpeechRecognitionTask *task = [rec recognitionTaskWithRequest:req resultHandler:^(SFSpeechRecognitionResult *result, NSError *e) {
        @synchronized (box) {
            if (finished) return;
            if (result.isFinal) {
                NSMutableArray<NSDictionary *> *ws = [NSMutableArray array];
                for (SFTranscriptionSegment *seg in result.bestTranscription.segments) {
                    NSString *w = [seg.substring stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                    if (!w.length) continue;
                    [ws addObject:@{ @"t": @(seg.timestamp), @"d": @(seg.duration), @"w": w }];
                }
                words = ws;
            } else if (e) {
                error = e;
            } else {
                return;
            }
            finished = YES;
            dispatch_semaphore_signal(sem);
        }
    }];

    AVAudioFormat *fmt = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:rate channels:1 interleaved:NO];
    const int64_t step = (int64_t)rate;
    for (int64_t at = 0; at < n && !job.cancelled; at += step) {
        @autoreleasepool {
            AVAudioFrameCount k = (AVAudioFrameCount)MIN(step, n - at);
            AVAudioPCMBuffer *b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:k];
            memcpy(b.floatChannelData[0], samples + at, (size_t)k * sizeof(float));
            b.frameLength = k;
            [req appendAudioPCMBuffer:b];
        }
    }
    [req endAudio];

    double waited = 0;
    while (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC))) != 0) {
        waited += 0.25;
        if (job.cancelled) { [task cancel]; return @[]; }
        if (waited >= CHUNK_TIMEOUT) {
            [task cancel];
            *err = @"Speech recognition took too long and stopped.";
            return nil;
        }
    }
    if (job.cancelled) return @[];
    if (words) return words;
    if (speech_no_speech_error(error)) return @[];
    *err = [@"Speech recognition stopped: " stringByAppendingString:error.localizedDescription ?: @"unknown error."];
    return nil;
}

// The recognizer, replaceable by tests (the test binaries cannot use speech recognition).
static NSArray<NSDictionary *> *(*g_recognize_chunk)(RedframeSpeechJob *, const float *, int64_t, double, NSString **) = recognize_chunk_sf;

// YES when transcription can run in `lang` now: permission given and the language on-device.
static BOOL speech_can_default(NSString *lang) {
    return redframe_speech_access(0) == 2 && speech_lang_ok(lang);
}

// The start check, replaceable by tests.
static BOOL (*g_speech_can)(NSString *) = speech_can_default;

// The track to transcribe: the mono microphone track if there is one, else the first audio track.
static AVAssetTrack *speech_track(AVAsset *asset) {
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    for (AVAssetTrack *t in tracks) {
        if (!t.formatDescriptions.count) continue;
        const AudioStreamBasicDescription *d = CMAudioFormatDescriptionGetStreamBasicDescription((__bridge CMAudioFormatDescriptionRef)t.formatDescriptions[0]);
        if (d && d->mChannelsPerFrame == 1) return t;
    }
    return tracks.firstObject;
}

// The RMS of the loudest QUIET_WIN window in `s`.
static double speech_peak_rms(const float *s, int64_t n) {
    const int64_t w = (int64_t)(QUIET_WIN * SPEECH_RATE);
    double best = 0;
    for (int64_t at = 0; at < n; at += w) {
        int64_t k = MIN(w, n - at);
        double e = 0;
        for (int64_t i = 0; i < k; i++) e += (double)s[at + i] * s[at + i];
        best = MAX(best, sqrt(e / (double)k));
    }
    return best;
}

// Where to end the chunk that starts at s[0]: the center of the quietest QUIET_WIN window whose
// center is between CHUNK_MIN and CHUNK_MAX (and inside `n`). The earliest wins a tie.
static int64_t speech_cut(const float *s, int64_t n) {
    const int64_t w = (int64_t)(QUIET_WIN * SPEECH_RATE), half = w / 2, hop = (int64_t)(QUIET_STEP * SPEECH_RATE);
    int64_t lo = (int64_t)(CHUNK_MIN * SPEECH_RATE) - half;
    int64_t hi = MIN((int64_t)(CHUNK_MAX * SPEECH_RATE), n - half) - half; // last window start
    if (lo < 0 || hi < lo) return MIN(n, (int64_t)(CHUNK_MAX * SPEECH_RATE));
    double e = 0;
    for (int64_t i = lo; i < lo + w; i++) e += (double)s[i] * s[i];
    double best = e;
    int64_t bestAt = lo;
    for (int64_t at = lo; at + hop <= hi; at += hop) {
        // Slide the window by one hop.
        for (int64_t i = at; i < at + hop; i++) e -= (double)s[i] * s[i];
        for (int64_t i = at + w; i < at + w + hop; i++) e += (double)s[i] * s[i];
        if (e < best - 1e-12) { best = e; bestAt = at + hop; }
    }
    return bestAt + half;
}

// A JSON string literal for `s`.
static NSString *speech_json_str(NSString *s) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:s options:NSJSONWritingFragmentsAllowed error:nil];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"\"\"";
}

// The pending samples: a growable float buffer whose first sample is at source time `t`.
typedef struct {
    float *s;
    int64_t n, cap;
} SpeechBuf;

static BOOL speech_buf_push(SpeechBuf *b, const float *src, int64_t n) {
    if (b->n + n > b->cap) {
        int64_t cap = MAX(b->cap * 2, b->n + n);
        float *s = realloc(b->s, (size_t)cap * sizeof(float));
        if (!s) return NO;
        b->s = s;
        b->cap = cap;
    }
    if (src) memcpy(b->s + b->n, src, (size_t)n * sizeof(float));
    else memset(b->s + b->n, 0, (size_t)n * sizeof(float));
    b->n += n;
    return YES;
}

// Transcribes job.src into job.out. Returns nil when done (or cancelled), else a message.
static NSString *transcribe_now(RedframeSpeechJob *job) {
    NSString *const unreadable = @"Redframe cannot read the sound in this recording.";
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:job.src] options:nil];
    AVAssetTrack *track = speech_track(asset);
    if (!track) return @"The recording has no sound to make captions from.";
    NSError *err = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
    if (!reader) return unreadable;
    AVAssetReaderTrackOutput *ro = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:@{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(SPEECH_RATE), AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsNonInterleaved: @NO,
        AVLinearPCMIsBigEndianKey: @NO,
    }];
    ro.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:ro]) return unreadable;
    [reader addOutput:ro];
    if (![reader startReading]) return unreadable;

    CMTimeRange range = track.timeRange;
    double first = CMTIME_IS_NUMERIC(range.start) ? CMTimeGetSeconds(range.start) : 0;
    double total = CMTIME_IS_NUMERIC(range.duration) ? CMTimeGetSeconds(range.duration) : 0;
    const int64_t maxN = (int64_t)(CHUNK_MAX * SPEECH_RATE);

    SpeechBuf buf = {0};
    double bufT = first;   // Source time of buf.s[0].
    BOOL started = NO, eof = NO;
    NSMutableArray<NSDictionary *> *words = [NSMutableArray array];
    NSString *fail = nil;
    double lastPost = CFAbsoluteTimeGetCurrent();
    job_post(job, @"captions-progress 0");

    while (!fail && !job.cancelled) {
        @autoreleasepool {
            // Fill the buffer to one full chunk (or to the end).
            while (!eof && buf.n < maxN && !job.cancelled) {
                CMSampleBufferRef sb = [ro copyNextSampleBuffer];
                if (!sb) { eof = YES; break; }
                CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
                if (CMTIME_IS_NUMERIC(pts)) {
                    double t = CMTimeGetSeconds(pts);
                    if (!started) {
                        bufT = t;
                    } else {
                        // A gap in the track becomes silence, so later words stay in place.
                        int64_t want = (int64_t)llround((t - bufT) * SPEECH_RATE);
                        if (want > buf.n + 4 && want - buf.n < (int64_t)(SPEECH_RATE * 600)) speech_buf_push(&buf, NULL, want - buf.n);
                    }
                }
                started = YES;
                CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
                size_t len = bb ? CMBlockBufferGetDataLength(bb) : 0;
                int64_t k = (int64_t)(len / sizeof(float));
                if (k > 0) {
                    if (!speech_buf_push(&buf, NULL, k) ||
                        CMBlockBufferCopyDataBytes(bb, 0, (size_t)k * sizeof(float), buf.s + buf.n - k) != kCMBlockBufferNoErr) {
                        fail = unreadable;
                    }
                }
                CFRelease(sb);
                if (fail) break;
            }
            if (fail || job.cancelled) break;
            if (reader.status == AVAssetReaderStatusFailed) { fail = unreadable; break; }
            if (buf.n == 0) break;

            int64_t cut = (buf.n > maxN || (!eof && buf.n >= maxN)) ? speech_cut(buf.s, buf.n) : buf.n;
            job.chunkStart = bufT;
            if (speech_peak_rms(buf.s, cut) >= SILENT_RMS) {
                NSString *e = nil;
                NSArray<NSDictionary *> *ws = g_recognize_chunk(job, buf.s, cut, SPEECH_RATE, &e);
                if (!ws) { fail = e ?: @"Speech recognition stopped."; break; }
                for (NSDictionary *w in ws) {
                    [words addObject:@{ @"t": @([w[@"t"] doubleValue] + bufT), @"d": w[@"d"], @"w": w[@"w"] }];
                }
            }
            memmove(buf.s, buf.s + cut, (size_t)(buf.n - cut) * sizeof(float));
            buf.n -= cut;
            bufT += (double)cut / SPEECH_RATE;

            double now = CFAbsoluteTimeGetCurrent();
            if (total > 0 && (lastPost < 0 || now - lastPost >= 0.25)) {
                lastPost = now;
                double p = fmin(1, fmax(0, (bufT - first) / total));
                job_post(job, [NSString stringWithFormat:@"captions-progress %.2f", p]);
            }
        }
    }
    free(buf.s);
    [reader cancelReading];
    if (fail || job.cancelled) return fail;

    [words sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double x = [a[@"t"] doubleValue], y = [b[@"t"] doubleValue];
        return x < y ? NSOrderedAscending : x > y ? NSOrderedDescending : NSOrderedSame;
    }];
    NSMutableString *json = [NSMutableString stringWithFormat:@"{\"version\":1,\"lang\":%@,\"words\":[", speech_json_str(job.lang)];
    for (NSUInteger i = 0; i < words.count; i++) {
        NSDictionary *w = words[i];
        [json appendFormat:@"%@{\"t\":%.3f,\"d\":%.3f,\"w\":%@}", i ? @"," : @"", fmax(0, [w[@"t"] doubleValue]),
            fmax(0, [w[@"d"] doubleValue]), speech_json_str(w[@"w"])];
    }
    [json appendString:@"]}\n"];

    NSString *tmp = [job.out stringByAppendingString:@".tmp"];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![json writeToFile:tmp atomically:NO encoding:NSUTF8StringEncoding error:&err]) {
        [fm removeItemAtPath:tmp error:nil];
        return @"Redframe cannot save the captions.";
    }
    // Rename and post under the lock: a cancel before this point leaves no file and no event.
    @synchronized (g_job_lock) {
        if (job.cancelled) { [fm removeItemAtPath:tmp error:nil]; return nil; }
        if (rename(tmp.fileSystemRepresentation, job.out.fileSystemRepresentation) != 0) {
            [fm removeItemAtPath:tmp error:nil];
            return @"Redframe cannot save the captions.";
        }
        redframe_post([@"captions-done " stringByAppendingString:job.out]);
    }
    return nil;
}

static void speech_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g_job_lock = [NSObject new]; });
}

// Starts transcribing `src` into the JSON file `out` in language `lang` ("" for the default),
// in the background. Cancels the running job. Posts `captions-progress P`, then
// `captions-done OUT` or `captions-failed OUT\tMESSAGE`. Returns 1 when started, 0 when it
// cannot start (no permission, language not on-device, file missing, no audio track).
uint64_t redframe_transcribe(const uint8_t *sp, size_t sn, const uint8_t *op, size_t on, const uint8_t *lp, size_t ln) {
    @autoreleasepool {
        speech_init();
        NSString *src = redframe_str(sp, sn), *out = redframe_str(op, on), *lang = redframe_str(lp, ln);
        if (!src.length || !out.length) return 0;
        if (![NSFileManager.defaultManager fileExistsAtPath:src]) return 0;
        if (!lang.length) {
            if (redframe_speech_access(0) == 3) return 0;
            lang = speech_langs()[@"default"];
            if (!lang.length) return 0;
        }
        if (!g_speech_can(lang)) return 0;
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:src] options:nil];
        if (!speech_track(asset)) return 0;

        static dispatch_queue_t q;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            q = dispatch_queue_create("redframe.speech", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        });
        RedframeSpeechJob *job = [RedframeSpeechJob new];
        job.src = src;
        job.out = out;
        job.lang = lang;
        @synchronized (g_job_lock) {
            g_job.cancelled = YES;
            g_job = job;
        }
        dispatch_async(q, ^{
            NSString *fail = transcribe_now(job);
            if (fail) {
                NSLog(@"Redframe: captions failed for %@: %@", job.src, fail);
                job_post(job, [NSString stringWithFormat:@"captions-failed %@\t%@", job.out, fail]);
            }
            @synchronized (g_job_lock) {
                if (g_job == job) g_job = nil;
            }
        });
        return 1;
    }
}

// Stops the running job. It posts nothing more and writes nothing.
void redframe_transcribe_cancel(void) {
    speech_init();
    @synchronized (g_job_lock) {
        g_job.cancelled = YES;
        g_job = nil;
    }
}

#pragma clang diagnostic pop
