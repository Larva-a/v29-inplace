//
//  AudioMonitor.m
//  v42e-complete
//
//  Local speaker monitor. Mirrors the original VCamAudioMonitor:
//    内录开: stopped  -> OBS audio injected into live only.
//    内录关: running  -> the same OBS PCM played on the speaker.
//
//  v42e fixes (based on aweme_v29-1.txt telemetry):
//    - "under=198" froze after ~200 callbacks => all underruns were at STARTUP
//      while the ring was still empty. Fix: PRE-ROLL gate — enable the ring,
//      wait until >= 0.5s of PCM is buffered, THEN start the AudioQueue.
//    - repeat-last-frame on underrun produced a periodic warble => replaced
//      with silence plus a short fade at the seam (no click, no tone).
//    - "enqueue ERR=-66632" (EnqueueDuringReset) came from enable->disable->
//      stop with a callback in flight => generation token invalidates stale
//      callbacks before the queue is disposed.
//

#import "AudioMonitor.h"
#import "AudioPipeline.h"
// v42c: 不静态 import AVAudioSession —— 会链接出 AVFAudio.framework，
// 非越狱注入时 dyld 加载失败会启动即退。改为运行时动态调用。
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MONITOR_BYTES 8192                    // 2048 stereo s16 frames = 42.7ms @48k
#define PREROLL_BYTES (48000 * 2 * 2 / 2)     // 0.5s pre-roll before playback
#define FADE_BYTES    480                     // ~5ms fade at silence seam
#define PREROLL_MAX_MS 4000                   // give up waiting after 4s

static void AMLog(const char *fmt, ...) {
    const char *home = getenv("HOME");
    char path[1024];
    if (home && home[0]) snprintf(path, sizeof(path), "%s/Documents/aweme_v29.txt", home);
    else snprintf(path, sizeof(path), "/tmp/aweme_v29.txt");
    FILE *fp = fopen(path, "a");
    if (!fp) return;
    va_list ap; va_start(ap, fmt); vfprintf(fp, fmt, ap); va_end(ap);
    fclose(fp);
}

// Shared with the C callback (single monitor singleton).
static volatile int      g_gen = 0;         // bumped on every start/stop; stale cb = no-op
static volatile uint32_t g_underruns = 0;
static volatile uint32_t g_totalCB = 0;

// v42h: one-pole low-pass state for the speaker monitor (per channel).
// Tuned against the real dumped PCM: alpha=0.10 keeps voice 300-1k at -1.6dB
// while cutting the hiss band 2-5kHz by ~8-9dB. (0.25 was too weak, 0.06
// muffled voice by -3.6dB.) The injected live path is untouched.
static float g_lp[2] = {0.f, 0.f};
#define LP_ALPHA 0.10f

// v42g: one-shot PCM dump. Writes the exact DIGITAL samples handed to the
// speaker AudioQueue as a standard 48kHz stereo s16 WAV. This settles the
// "hiss" question definitively:
//   - dumped WAV is clean  -> hiss is in the speaker / acoustic path (code can't fix)
//   - dumped WAV has hiss  -> hiss is in the digital path (I fix the code).
#define DUMP_LIMIT_BYTES (48000 * 2 * 2 * 12)   // 12 seconds max ~2.3MB
static FILE     *g_dumpFp = NULL;
static uint32_t  g_dumpBytes = 0;

static void dumpClose(void) {
    if (!g_dumpFp) return;
    if (fseek(g_dumpFp, 4, SEEK_SET) == 0) {
        uint32_t rs = 36u + g_dumpBytes;
        uint8_t b[4] = {(uint8_t)(rs & 0xff), (uint8_t)((rs >> 8) & 0xff),
                        (uint8_t)((rs >> 16) & 0xff), (uint8_t)((rs >> 24) & 0xff)};
        fwrite(b, 1, 4, g_dumpFp);
    }
    if (fseek(g_dumpFp, 40, SEEK_SET) == 0) {
        uint8_t b[4] = {(uint8_t)(g_dumpBytes & 0xff), (uint8_t)((g_dumpBytes >> 8) & 0xff),
                        (uint8_t)((g_dumpBytes >> 16) & 0xff), (uint8_t)((g_dumpBytes >> 24) & 0xff)};
        fwrite(b, 1, 4, g_dumpFp);
    }
    fclose(g_dumpFp);
    g_dumpFp = NULL;
    AMLog("MONITOR dump CLOSE bytes=%u\n", g_dumpBytes);
}

static void dumpWrite(const void *p, UInt32 n) {
    if (g_dumpBytes >= DUMP_LIMIT_BYTES) { dumpClose(); return; }
    if (!g_dumpFp) {
        const char *home = getenv("HOME");
        char path[1024];
        if (home && home[0]) snprintf(path, sizeof(path), "%s/Documents/v42_monitor_dump.wav", home);
        else snprintf(path, sizeof(path), "/tmp/v42_monitor_dump.wav");
        g_dumpFp = fopen(path, "wb");
        if (!g_dumpFp) { AMLog("MONITOR dump OPEN FAIL\n"); return; }
        uint8_t h[44] = {
            'R','I','F','F', 0,0,0,0, 'W','A','V','E',
            'f','m','t',' ', 16,0,0,0, 1,0, 2,0,
            0x80,0xBB,0x00,0x00, 0x00,0xEE,0x02,0x00,
            4,0, 16,0, 'd','a','t','a', 0,0,0,0
        };
        fwrite(h, 1, 44, g_dumpFp);
        AMLog("MONITOR dump OPEN %s\n", path);
    }
    UInt32 room = DUMP_LIMIT_BYTES - g_dumpBytes;
    if (n > room) n = room;
    fwrite(p, 1, n, g_dumpFp);
    g_dumpBytes += n;
    if (g_dumpBytes >= DUMP_LIMIT_BYTES) dumpClose();
}

// Fade a block from/to silence. dir=+1 fade-in, dir=-1 fade-out.
static void fadePCM(uint8_t *dst, UInt32 nBytes, int dir) {
    int16_t *s = (int16_t *)dst;
    UInt32 frames = nBytes / 2;
    for (UInt32 i = 0; i < frames; i++) {
        float w = (float)i / (float)(frames > 1 ? frames - 1 : 1);
        if (dir < 0) w = 1.0f - w;
        s[i] = (int16_t)(s[i] * w);
    }
}

static void AQOutputCallback(void *inUserData, AudioQueueRef aq, AudioQueueBufferRef buf) {
    int gen = (int)(intptr_t)inUserData;
    if (gen != g_gen) return;                 // stale generation: never enqueue

    UInt32 cap = buf->mAudioDataBytesCapacity;
    UInt32 got = (UInt32)[[AudioPipeline sharedPipeline] readMonitorPCM:buf->mAudioData
                                                               maxBytes:(int)cap];
    g_totalCB++;

    if (got == 0) {
        memset(buf->mAudioData, 0, cap);      // silence, no repeated-frame tone
        g_underruns++;
    } else if (got < cap) {
        memset((uint8_t *)buf->mAudioData + got, 0, cap - got);
        UInt32 fb = (cap - got < FADE_BYTES) ? (cap - got) : FADE_BYTES;
        fb -= (fb % 4);
        if (fb > 0) fadePCM((uint8_t *)buf->mAudioData + (got - fb), fb, -1);
        g_underruns++;
    }
    // got == cap: full fresh buffer.

    // v42f: log every ~4s regardless, so a short test still shows whether
    // underruns are accumulating (under grows) or it is steady-state hiss.
    if ((g_totalCB % 100) == 0) {
        AMLog("MONITOR cb=%u under=%u lastGot=%u\n", g_totalCB, g_underruns, got);
    }

    // v42h: one-pole low-pass on the MONITOR path only. The dumped digital
    // signal showed speech-time 5-8kHz energy +11dB with flatness ~0.96
    // (near-white hiss), while 0-1kHz stayed tonal (0.49). Rolling off the
    // top end kills the "沙沙/嘶嘶" on the speaker. Speech intelligibility
    // lives in 300-3400Hz, so this is inaudible for voice content. The
    // injected (live-stream) path is NOT touched -- that PCM is separate.
    if (got >= 4) {
        int16_t *ps = (int16_t *)buf->mAudioData;
        UInt32 frames = got / 4;              // stereo s16 frames
        for (UInt32 i = 0; i < frames; i++) {
            float l = (float)ps[i * 2];
            float r = (float)ps[i * 2 + 1];
            g_lp[0] += LP_ALPHA * (l - g_lp[0]);
            g_lp[1] += LP_ALPHA * (r - g_lp[1]);
            ps[i * 2]     = (int16_t)g_lp[0];
            ps[i * 2 + 1] = (int16_t)g_lp[1];
        }
    }

    // v42g: dump exactly what is about to be played (post-filter), so a next
    // export can verify the filter removed the hiss.
    dumpWrite(buf->mAudioData, cap);

    if (gen != g_gen) return;                 // stop may have happened mid-read
    OSStatus st = AudioQueueEnqueueBuffer(aq, buf, 0, NULL);
    if (st != noErr && st != kAudioQueueErr_EnqueueDuringReset) {
        AMLog("MONITOR enqueue ERR=%d\n", (int)st);
    }
}

@implementation AudioMonitor {
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[8];
    BOOL _running;
    BOOL _starting;
}

+ (instancetype)sharedMonitor {
    static AudioMonitor *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[AudioMonitor alloc] init]; });
    return s;
}

- (BOOL)isRunning { return _running || _starting; }

// Configure AVAudioSession route on the MAIN thread (v42b rule).
- (void)configureSpeakerRoute {
    Class sessCls = NSClassFromString(@"AVAudioSession");
    if (!sessCls) return;
    id sess = [sessCls performSelector:@selector(sharedInstance)];
    if (![sess respondsToSelector:@selector(overrideOutputAudioPort:error:)]) return;
    NSMethodSignature *sig = [sess methodSignatureForSelector:@selector(overrideOutputAudioPort:error:)];
    if (!sig) return;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setSelector:@selector(overrideOutputAudioPort:error:)];
    [inv setTarget:sess];
    NSUInteger port = 0;                      // AVAudioSessionPortOverrideSpeaker
    NSError *err = nil;
    [inv setArgument:&port atIndex:2];
    [inv setArgument:&err atIndex:3];
    [inv invoke];
    if (err) AMLog("MONITOR speaker route ERR=%s\n", err.localizedDescription.UTF8String ?: "?");
}

- (void)start {
    if (_running || _starting) return;
    _starting = YES;
    int gen = ++g_gen;

    [self configureSpeakerRoute];

    // Fill the monitor ring but DO NOT start playback yet (pre-roll).
    [[AudioPipeline sharedPipeline] setMonitorEnabled:YES];

    __weak AudioMonitor *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            int waited = 0;
            while (gen == g_gen && waited < PREROLL_MAX_MS) {
                if ([[AudioPipeline sharedPipeline] monitorFillBytes] >= PREROLL_BYTES) break;
                usleep(10000);                 // 10ms
                waited += 10;
            }
            if (gen != g_gen) return;          // stopped/changed while waiting
            dispatch_async(dispatch_get_main_queue(), ^{
                AudioMonitor *s = weakSelf;
                if (!s || gen != g_gen) return;
                [s beginPlaybackWithGen:gen waitedMs:waited];
            });
        }
    });
}

// Called on main thread once the ring has enough data.
- (void)beginPlaybackWithGen:(int)gen waitedMs:(int)waited {
    if (gen != g_gen) return;

    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = 48000;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = 4;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = 4;
    asbd.mChannelsPerFrame = 2;
    asbd.mBitsPerChannel = 16;

    OSStatus st = AudioQueueNewOutput(&asbd, AQOutputCallback, (void *)(intptr_t)gen,
                                      NULL, NULL, 0, &_queue);
    if (st != noErr || !_queue) {
        AMLog("MONITOR queue create ERR=%d\n", (int)st);
        _starting = NO;
        return;
    }
    for (int i = 0; i < 8; i++) {
        st = AudioQueueAllocateBuffer(_queue, MONITOR_BYTES, &_buffers[i]);
        if (st != noErr) {
            AMLog("MONITOR alloc buffer ERR=%d\n", (int)st);
            AudioQueueDispose(_queue, true);
            _queue = NULL;
            _starting = NO;
            return;
        }
        memset(_buffers[i]->mAudioData, 0, MONITOR_BYTES);
        _buffers[i]->mAudioDataByteSize = MONITOR_BYTES;
        AudioQueueEnqueueBuffer(_queue, _buffers[i], 0, NULL);
    }

    g_underruns = 0;
    g_totalCB = 0;
    g_lp[0] = g_lp[1] = 0.f;                  // v42h: reset filter state
    st = AudioQueueStart(_queue, NULL);
    _running = (st == noErr);
    _starting = NO;
    AMLog("MONITOR start st=%d running=%d preroll=%dms fill=%d\n",
          (int)st, _running, waited,
          [[AudioPipeline sharedPipeline] monitorFillBytes]);
    if (!_running) [self stop];
}

- (void)stop {
    // Invalidate callbacks before disposing the queue (fixes -66632).
    g_gen++;
    _starting = NO;
    dumpClose();                              // v42g: finalize WAV header even if <12s
    [[AudioPipeline sharedPipeline] setMonitorEnabled:NO];
    if (_queue) {
        AudioQueueStop(_queue, true);
        AudioQueueDispose(_queue, true);
        _queue = NULL;
        memset(_buffers, 0, sizeof(_buffers));
    }
    _running = NO;
    AMLog("MONITOR stop gen=%d\n", g_gen);
}

- (void)dealloc {
    [self stop];
}

@end
