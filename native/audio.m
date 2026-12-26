// Audio feedback: the microphone level meter (fed by the recorder's microphone samples or by a
// light monitor that runs while Home shows the Microphone switch on) and the waveform peaks the
// editor's timeline draws.
//
// Level: each audio buffer gives one peak in dBFS, mapped from -60..0 dBFS to 0..1. The meter
// rises at once (fast attack) and falls at a fixed rate (slow release). The release is applied
// when the level is read, so the meter falls to zero when buffers stop coming.
//
// Waveform: `redframe_waveform` reads every audio track of `screen.mov`, mixed to mono at a low
// sample rate, keeps the peak of each 1/50 s, and caches the result in `waveform.bin` next to
// the movie. The file is "BSW1", the peak rate (u16, little endian), then one byte per peak
// (0..255, the peak mapped from -48..0 dBFS).
#if !__has_feature(objc_arc)
#error "Redframe's native code requires ARC"
#endif
#import "redframe.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#include <math.h>
#include <os/lock.h>
#include <stdlib.h>
#include <mach/mach_time.h>

// ---------------------------------------------------------------------------------------------
// Level meter
// ---------------------------------------------------------------------------------------------

// How fast the meter falls, in full scales per second.
static const double LEVEL_RELEASE = 1.4;
// How much of a rise the meter takes from one buffer (1 = all of it).
static const double LEVEL_ATTACK = 0.8;

static os_unfair_lock g_level_lock = OS_UNFAIR_LOCK_INIT;
static double g_level;   // The level at g_level_t, 0..1.
static double g_level_t; // Host seconds.

static double audio_now(void) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

// The level at `now` after the release since the last buffer. Call with the lock held.
static double level_at(double now) {
    double v = g_level - LEVEL_RELEASE * (now - g_level_t);
    return v > 0 ? v : 0;
}

// Maps a linear peak (0..1+) to the meter's 0..1 scale (-60..0 dBFS).
static double peak_to_level(float peak) {
    if (!(peak > 1e-6f)) return 0;
    double db = 20.0 * log10((double)peak);
    double v = (db + 60.0) / 60.0;
    return v < 0 ? 0 : (v > 1 ? 1 : v);
}

void redframe_meter_feed_peak(float peak) {
    double v = peak_to_level(peak);
    double now = audio_now();
    os_unfair_lock_lock(&g_level_lock);
    double cur = level_at(now);
    if (v > cur) cur += (v - cur) * LEVEL_ATTACK;
    g_level = cur;
    g_level_t = now;
    os_unfair_lock_unlock(&g_level_lock);
}

// The microphone level for the meter: 0..1, roughly -60..0 dBFS. Falls to 0 without input.
double redframe_mic_level(void) {
    double now = audio_now();
    os_unfair_lock_lock(&g_level_lock);
    double v = level_at(now);
    os_unfair_lock_unlock(&g_level_lock);
    return v;
}

// The largest absolute sample in an audio buffer of the given format.
static float buffer_peak(const AudioStreamBasicDescription *asbd, const void *data, size_t bytes) {
    float peak = 0;
    if (!data || bytes == 0) return 0;
    BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    if (isFloat && asbd->mBitsPerChannel == 32) {
        const float *s = data;
        size_t n = bytes / sizeof(float);
        for (size_t i = 0; i < n; i++) { float a = fabsf(s[i]); if (a > peak) peak = a; }
    } else if (!isFloat && asbd->mBitsPerChannel == 16) {
        const int16_t *s = data;
        size_t n = bytes / sizeof(int16_t);
        int m = 0;
        for (size_t i = 0; i < n; i++) { int a = abs((int)s[i]); if (a > m) m = a; }
        peak = (float)m / 32768.0f;
    } else if (!isFloat && asbd->mBitsPerChannel == 32) {
        const int32_t *s = data;
        size_t n = bytes / sizeof(int32_t);
        int64_t m = 0;
        for (size_t i = 0; i < n; i++) { int64_t a = llabs((int64_t)s[i]); if (a > m) m = a; }
        peak = (float)((double)m / 2147483648.0);
    }
    return peak;
}

// The peak of a PCM sample buffer, or -1 when it is not PCM Redframe can read.
static float sample_buffer_peak(CMSampleBufferRef sb) {
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    const AudioStreamBasicDescription *asbd = fd ? CMAudioFormatDescriptionGetStreamBasicDescription(fd) : NULL;
    if (!asbd || asbd->mFormatID != kAudioFormatLinearPCM) return -1;
    size_t need = 0;
    if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, &need, NULL, 0, NULL, NULL, 0, NULL) != noErr || need == 0) return -1;
    AudioBufferList *abl = malloc(need);
    if (!abl) return -1;
    CMBlockBufferRef block = NULL;
    float peak = -1;
    if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, NULL, abl, need, NULL, NULL,
            kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &block) == noErr) {
        peak = 0;
        for (UInt32 i = 0; i < abl->mNumberBuffers; i++) {
            float p = buffer_peak(asbd, abl->mBuffers[i].mData, abl->mBuffers[i].mDataByteSize);
            if (p > peak) peak = p;
        }
    }
    if (block) CFRelease(block);
    free(abl);
    return peak;
}

void redframe_meter_feed_sample(CMSampleBufferRef sb) {
    float peak = sample_buffer_peak(sb);
    if (peak >= 0) redframe_meter_feed_peak(peak);
}

// ---------------------------------------------------------------------------------------------
// Microphone monitor (Home)
// ---------------------------------------------------------------------------------------------

static AVAudioEngine *g_monitor;
static id g_monitor_observer;

static BOOL monitor_tap(AVAudioEngine *engine) {
    AVAudioInputNode *input = engine.inputNode;
    AVAudioFormat *fmt = [input outputFormatForBus:0];
    if (fmt.sampleRate <= 0 || fmt.channelCount == 0) return NO;
    // About 20 buffers a second: enough for a smooth meter, little work.
    AVAudioFrameCount frames = (AVAudioFrameCount)(fmt.sampleRate / 20.0);
    [input installTapOnBus:0 bufferSize:frames format:fmt block:^(AVAudioPCMBuffer *buf, AVAudioTime *when) {
        float peak = 0;
        AVAudioFrameCount n = buf.frameLength;
        if (buf.floatChannelData) {
            for (AVAudioChannelCount c = 0; c < buf.format.channelCount; c++) {
                const float *s = buf.floatChannelData[c];
                for (AVAudioFrameCount i = 0; i < n; i++) { float a = fabsf(s[i]); if (a > peak) peak = a; }
            }
        } else if (buf.int16ChannelData) {
            int m = 0;
            for (AVAudioChannelCount c = 0; c < buf.format.channelCount; c++) {
                const int16_t *s = buf.int16ChannelData[c];
                for (AVAudioFrameCount i = 0; i < n; i++) { int a = abs((int)s[i]); if (a > m) m = a; }
            }
            peak = (float)m / 32768.0f;
        }
        redframe_meter_feed_peak(peak);
    }];
    [engine prepare];
    NSError *err = nil;
    if (![engine startAndReturnError:&err]) {
        [input removeTapOnBus:0];
        return NO;
    }
    return YES;
}

static void monitor_stop(void) {
    if (g_monitor_observer) {
        [[NSNotificationCenter defaultCenter] removeObserver:g_monitor_observer];
        g_monitor_observer = nil;
    }
    if (!g_monitor) return;
    [g_monitor.inputNode removeTapOnBus:0];
    [g_monitor stop];
    g_monitor = nil;
}

// Starts (`on` != 0) or stops the microphone monitor that feeds the level meter while no
// recording runs. Does not start without microphone permission. Returns 1 while it runs.
// Call on the main thread.
uint64_t redframe_mic_monitor(uint64_t on) {
    @autoreleasepool {
    if (!on) {
        monitor_stop();
        return 0;
    }
    if (g_monitor) return 1;
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) return 0;
    AVAudioEngine *engine = [[AVAudioEngine alloc] init];
    if (!monitor_tap(engine)) return 0;
    g_monitor = engine;
    // A new input device or format stops the engine: tap again with the new format.
    g_monitor_observer = [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioEngineConfigurationChangeNotification
        object:engine queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (g_monitor != engine) return;
        [engine.inputNode removeTapOnBus:0];
        [engine stop];
        if (!monitor_tap(engine)) monitor_stop();
    }];
    return 1;
    }
}

// ---------------------------------------------------------------------------------------------
// Waveform peaks
// ---------------------------------------------------------------------------------------------

enum { WAVE_RATE = 50, WAVE_SAMPLE_RATE = 8000 };

static uint8_t wave_byte(float peak) {
    if (!(peak > 1e-6f)) return 0;
    double db = 20.0 * log10((double)peak);
    double v = (db + 48.0) / 48.0;
    if (v <= 0) return 0;
    if (v >= 1) return 255;
    return (uint8_t)lround(v * 255.0);
}

// Reads the movie's audio and returns the peak bytes (empty without audio), or nil on failure.
static NSData *wave_peaks(NSString *movie) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:movie] options:nil];
    // Runs on the waveform queue, so waiting for the track list blocks nothing else.
    __block NSArray<AVAssetTrack *> *tracks = nil;
    __block BOOL loaded = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [asset loadTracksWithMediaType:AVMediaTypeAudio completionHandler:^(NSArray<AVAssetTrack *> *list, NSError *error) {
        tracks = list;
        loaded = error == nil;
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (!loaded) return nil;
    if (tracks.count == 0) return [NSData data];
    NSError *err = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
    if (!reader) return nil;
    NSDictionary *pcm = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO,
        AVSampleRateKey: @(WAVE_SAMPLE_RATE), AVNumberOfChannelsKey: @1,
    };
    AVAssetReaderAudioMixOutput *out = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:tracks audioSettings:pcm];
    out.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:out]) return nil;
    [reader addOutput:out];
    if (![reader startReading]) return nil;
    double duration = CMTimeGetSeconds(asset.duration);
    size_t count = duration > 0 ? (size_t)ceil(duration * WAVE_RATE) : 0;
    NSMutableData *peaks = [NSMutableData dataWithLength:count];
    float *bucket = calloc(count ? count : 1, sizeof(float));
    if (!bucket) return nil;
    for (;;) {
        @autoreleasepool {
        CMSampleBufferRef sb = [out copyNextSampleBuffer];
        if (!sb) break;
        double t0 = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb));
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
        size_t len = 0;
        char *ptr = NULL;
        if (block && isfinite(t0) && CMBlockBufferGetDataPointer(block, 0, NULL, &len, &ptr) == kCMBlockBufferNoErr && ptr) {
            const float *s = (const float *)(void *)ptr;
            size_t n = len / sizeof(float);
            for (size_t i = 0; i < n; i++) {
                double t = t0 + (double)i / WAVE_SAMPLE_RATE;
                if (t < 0) continue;
                size_t k = (size_t)(t * WAVE_RATE);
                if (k >= count) break;
                float a = fabsf(s[i]);
                if (a > bucket[k]) bucket[k] = a;
            }
        }
        CFRelease(sb);
        }
    }
    BOOL ok = reader.status == AVAssetReaderStatusCompleted;
    uint8_t *bytes = peaks.mutableBytes;
    for (size_t k = 0; k < count; k++) bytes[k] = wave_byte(bucket[k]);
    free(bucket);
    return ok ? peaks : nil;
}

static dispatch_queue_t wave_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("redframe.waveform", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    return q;
}

// Computes the waveform peaks of the recording in `dir` off the main thread, caches them in
// `waveform.bin`, and posts `waveform DIR` when the file is ready (also when it already was).
// Posts `waveform-error DIR` when the movie's audio cannot be read.
void redframe_waveform(const uint8_t *p, size_t n) {
    NSString *dir = redframe_str(p, n);
    if (dir.length == 0) return;
    dispatch_async(wave_queue(), ^{
        @autoreleasepool {
        NSString *cache = [dir stringByAppendingPathComponent:@"waveform.bin"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:cache]) {
            NSData *peaks = wave_peaks([dir stringByAppendingPathComponent:@"screen.mov"]);
            if (!peaks) {
                redframe_post([@"waveform-error " stringByAppendingString:dir]);
                return;
            }
            NSMutableData *file = [NSMutableData dataWithBytes:"BSW1" length:4];
            uint8_t rate[2] = { WAVE_RATE & 0xFF, (WAVE_RATE >> 8) & 0xFF };
            [file appendBytes:rate length:2];
            [file appendData:peaks];
            if (![file writeToFile:cache atomically:YES]) {
                redframe_post([@"waveform-error " stringByAppendingString:dir]);
                return;
            }
        }
        redframe_post([@"waveform " stringByAppendingString:dir]);
        }
    });
}

// ---------------------------------------------------------------------------------------------
// Voice isolation
// ---------------------------------------------------------------------------------------------

// The synchronous track and duration getters are fine on the background queue this runs on.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
//
// `redframe_voice_isolate` runs the microphone track of a recording through Apple's voice isolation
// model (the AUSoundIsolation audio unit, the same one behind the Voice Isolation mic mode) and
// writes the result as `voice.m4a`: mono AAC at 48 kHz, starting where the microphone track
// starts. The engine renders offline and the track streams through it, so memory stays flat for
// any length. The unit's latency is taken off the front, so the voice stays in sync.

// The microphone track: the recorder writes it as the only mono audio track.
static AVAssetTrack *mic_track(AVAsset *asset) {
    for (AVAssetTrack *t in [asset tracksWithMediaType:AVMediaTypeAudio]) {
        if (!t.formatDescriptions.count) continue;
        const AudioStreamBasicDescription *d = CMAudioFormatDescriptionGetStreamBasicDescription((__bridge CMAudioFormatDescriptionRef)t.formatDescriptions[0]);
        if (d && d->mChannelsPerFrame == 1) return t;
    }
    return nil;
}

// Feeds the engine from the track: the reader's frames, silence for gaps in the track, then
// silence for as long as the engine asks (it pushes the unit's latency out). The engine always
// gets the frames it asks for: it drops a short last block. `real` counts the track's frames.
@interface RedframeVoiceFeed : NSObject
@property(nonatomic, strong) AVAssetReader *reader;
@property(nonatomic, strong) AVAssetReaderTrackOutput *out;
@property(nonatomic) CMTime start;
@property(nonatomic) double rate;
@property(nonatomic) int64_t fed, real;
@property(nonatomic) BOOL done;
@end

@implementation RedframeVoiceFeed {
    float *_pend;
    int64_t _pendN, _pendAt, _pendCap;
    float *_chunk;
    AudioBufferList _abl;
}

- (void)dealloc { free(_pend); free(_chunk); }

- (void)push:(const float *)src count:(int64_t)n {
    if (_pendAt > 0 && _pendAt == _pendN) { _pendN = 0; _pendAt = 0; }
    if (_pendN + n > _pendCap) {
        if (_pendAt > 0) {
            memmove(_pend, _pend + _pendAt, (size_t)(_pendN - _pendAt) * sizeof(float));
            _pendN -= _pendAt;
            _pendAt = 0;
        }
        if (_pendN + n > _pendCap) {
            _pendCap = MAX(_pendCap * 2, _pendN + n);
            _pend = realloc(_pend, (size_t)_pendCap * sizeof(float));
        }
    }
    self.real += n;
    if (src) memcpy(_pend + _pendN, src, (size_t)n * sizeof(float));
    else memset(_pend + _pendN, 0, (size_t)n * sizeof(float));
    _pendN += n;
}

// Reads the next sample buffer into the pending frames. NO at the end of the track.
- (BOOL)readMore {
    if (self.done) return NO;
    CMSampleBufferRef sb = [self.out copyNextSampleBuffer];
    if (!sb) { self.done = YES; return NO; }
    // A gap in the track (none is expected) becomes silence, so later words stay in place.
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    if (CMTIME_IS_NUMERIC(pts)) {
        int64_t want = (int64_t)llround(CMTimeGetSeconds(CMTimeSubtract(pts, self.start)) * self.rate);
        int64_t have = self.fed + (_pendN - _pendAt);
        if (want > have + 4 && want - have < (int64_t)(self.rate * 600)) [self push:NULL count:want - have];
    }
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    size_t len = bb ? CMBlockBufferGetDataLength(bb) : 0;
    if (len >= sizeof(float)) {
        int64_t n = (int64_t)(len / sizeof(float));
        float *tmp = malloc(len);
        if (tmp && CMBlockBufferCopyDataBytes(bb, 0, (size_t)n * sizeof(float), tmp) == kCMBlockBufferNoErr) [self push:tmp count:n];
        free(tmp);
    }
    CFRelease(sb);
    return YES;
}

// `n` frames for the engine (at most 8192): the track's, then silence once it ends.
- (const AudioBufferList *)frames:(AVAudioFrameCount)n {
    int64_t k = MIN((int64_t)n, (int64_t)8192);
    while (_pendN - _pendAt < k && [self readMore]) {}
    int64_t avail = _pendN - _pendAt;
    if (!_chunk) _chunk = malloc(8192 * sizeof(float));
    int64_t have = MIN(k, avail);
    if (have > 0) memcpy(_chunk, _pend + _pendAt, (size_t)have * sizeof(float));
    if (have < k) memset(_chunk + have, 0, (size_t)(k - have) * sizeof(float));
    _pendAt += have;
    self.fed += k;
    _abl.mNumberBuffers = 1;
    _abl.mBuffers[0].mNumberChannels = 1;
    _abl.mBuffers[0].mDataByteSize = (UInt32)(k * sizeof(float));
    _abl.mBuffers[0].mData = _chunk;
    return &_abl;
}
@end

// Writes the isolated voice of `mov`'s microphone track to `out`. Returns nil or an error message.
static NSString *voice_isolate_now(NSString *mov, NSString *out) API_AVAILABLE(macos(13.0)) {
    const double RATE = 48000;
    const AVAudioFrameCount MAXF = 4096;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:mov] options:nil];
    AVAssetTrack *track = mic_track(asset);
    if (!track) return @"no microphone track";
    NSError *err = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
    if (!reader) return err.localizedDescription ?: @"cannot read the movie";
    AVAssetReaderTrackOutput *ro = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:@{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(RATE), AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsNonInterleaved: @NO,
        AVLinearPCMIsBigEndianKey: @NO,
    }];
    ro.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:ro]) return @"cannot read the microphone track";
    [reader addOutput:ro];
    if (![reader startReading]) return reader.error.localizedDescription ?: @"cannot read the microphone track";

    AudioComponentDescription desc = { .componentType = kAudioUnitType_Effect, .componentSubType = kAudioUnitSubType_AUSoundIsolation,
        .componentManufacturer = kAudioUnitManufacturer_Apple };
    __block AVAudioUnitEffect *fx = [[AVAudioUnitEffect alloc] initWithAudioComponentDescription:desc];
    if (!fx) return @"voice isolation is not available";
    AUParameterTree *tree = fx.AUAudioUnit.parameterTree;
    [tree parameterWithAddress:kAUSoundIsolationParam_WetDryMixPercent].value = 100;
    if (@available(macos 15.0, *)) {
        [tree parameterWithAddress:kAUSoundIsolationParam_SoundToIsolate].value = kAUSoundIsolationSoundType_HighQualityVoice;
    }

    AVAudioFormat *fmt = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:RATE channels:1 interleaved:NO];
    AVAudioEngine *engine = [[AVAudioEngine alloc] init];
    if (![engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline format:fmt maximumFrameCount:MAXF error:&err]) {
        return err.localizedDescription ?: @"cannot start the audio engine";
    }
    RedframeVoiceFeed *feed = [[RedframeVoiceFeed alloc] init];
    feed.reader = reader;
    feed.out = ro;
    feed.start = track.timeRange.start;
    feed.rate = RATE;
    [engine attachNode:fx];
    __unsafe_unretained RedframeVoiceFeed *f = feed;
    BOOL ok = [engine.inputNode setManualRenderingInputPCMFormat:fmt inputBlock:^const AudioBufferList *(AVAudioFrameCount n) { return [f frames:n]; }];
    if (!ok) return @"cannot feed the audio engine";
    [engine connect:engine.inputNode to:fx format:fmt];
    [engine connect:fx to:engine.mainMixerNode format:fmt];
    if (![engine startAndReturnError:&err]) return err.localizedDescription ?: @"cannot start the audio engine";
    // The unit's delay, in frames: skipped at the start and pushed out with silence at the end.
    int64_t latency = (int64_t)llround(fx.AUAudioUnit.latency * RATE);

    // The temporary name keeps the extension: AVAudioFile picks the container from it.
    NSString *tmp = [[out stringByDeletingPathExtension] stringByAppendingFormat:@".part.%@", out.pathExtension.length ? out.pathExtension : @"m4a"];
    [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
    AVAudioFile *file = [[AVAudioFile alloc] initForWriting:[NSURL fileURLWithPath:tmp] settings:@{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(RATE), AVNumberOfChannelsKey: @1, AVEncoderBitRateKey: @(128000),
    } commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:&err];
    if (!file) { [engine stop]; return err.localizedDescription ?: @"cannot write the voice file"; }
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:engine.manualRenderingFormat frameCapacity:MAXF];
    int64_t skip = latency, written = 0;
    NSString *fail = nil;
    while (!fail) {
        @autoreleasepool {
            // Done once the output is as long as the track.
            if (feed.done && written >= feed.real) break;
            AVAudioEngineManualRenderingStatus st = [engine renderOffline:MAXF toBuffer:buf error:&err];
            if (st != AVAudioEngineManualRenderingStatusSuccess) { fail = err.localizedDescription ?: @"rendering failed"; break; }
            AVAudioFrameCount n = buf.frameLength;
            if (n == 0) { fail = @"rendering stalled"; break; }
            if (skip > 0) {
                // Drop the unit's delay: move what follows to the front.
                AVAudioFrameCount k = (AVAudioFrameCount)MIN((int64_t)n, skip);
                skip -= k;
                if (k == n) continue;
                float *d = buf.floatChannelData[0];
                memmove(d, d + k, (size_t)(n - k) * sizeof(float));
                buf.frameLength = n - k;
            }
            if (feed.done && written + buf.frameLength > feed.real) buf.frameLength = (AVAudioFrameCount)(feed.real - written);
            if (![file writeFromBuffer:buf error:&err]) { fail = err.localizedDescription ?: @"cannot write the voice file"; break; }
            written += buf.frameLength;
        }
    }
    [engine stop];
    file = nil;
    if (reader.status == AVAssetReaderStatusFailed && !fail) fail = reader.error.localizedDescription ?: @"cannot read the microphone track";
    if (fail) { [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil]; return fail; }
    [[NSFileManager defaultManager] removeItemAtPath:out error:nil];
    if (![[NSFileManager defaultManager] moveItemAtPath:tmp toPath:out error:&err]) return err.localizedDescription ?: @"cannot save the voice file";
    return nil;
}

#pragma clang diagnostic pop

// Starts isolating the voice of `mov`'s microphone track into `out`, in the background. Posts
// `voice-ready OUT` when the file is written, or `voice-failed OUT` (with the reason logged).
// Returns 1 when started or already running for `out`, 0 when voice isolation is unavailable.
uint64_t redframe_voice_isolate(const uint8_t *mp, size_t mn, const uint8_t *op, size_t on) {
    @autoreleasepool {
    if (@available(macos 13.0, *)) {
        NSString *mov = redframe_str(mp, mn), *out = redframe_str(op, on);
        if (!mov.length || !out.length) return 0;
        static NSMutableSet<NSString *> *running;
        static dispatch_queue_t q;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            running = [NSMutableSet set];
            q = dispatch_queue_create("redframe.voice", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        });
        @synchronized (running) {
            if ([running containsObject:out]) return 1;
            [running addObject:out];
        }
        dispatch_async(q, ^{
            NSString *fail = voice_isolate_now(mov, out);
            @synchronized (running) { [running removeObject:out]; }
            if (fail) NSLog(@"Redframe: voice isolation failed for %@: %@", mov, fail);
            redframe_post([NSString stringWithFormat:@"%@ %@", fail ? @"voice-failed" : @"voice-ready", out]);
        });
        return 1;
    }
    return 0;
    }
}
