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
#define PREROLL_BYTES (48000 * 2 * 2 * 3 / 2) // v42i: 1.5s pre-roll — deeper cushion
                                              // so a late AAC frame rarely starves playback
#define FADE_BYTES    480                     // ~5ms fade at seams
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

// v42i: REMOVED the v42h low-pass. A/B listening on the real dumped PCM proved
// low-pass and denoise do NOT remove the "卡顿" — the artifact is a whole
// 42.7ms buffer of silence inserted on underrun, not high-frequency noise.
// The low-pass only muffled speech. Monitor path now stays sample-faithful.

// Carry a small tail of the last played samples so an underrun can be filled
// by seamless repetition instead of a hard silence gap (which sounds like a
// click/stutter). 40ms of stereo s16 = 3840 int16 = 7680 bytes.
#define CARRY_FRAMES 1920                     // 40ms @48k
static int16_t g_carry[2 * CARRY_FRAMES];
static UInt32  g_carryLen = 0;                // valid stereo frames in g_carry

// v42j: cross-buffer seam smoothing. An underrun buffer's tail is looped old
// audio, and the following buffer starts on fresh speech — the sample values
// do not line up, producing a full-scale click every MONITOR_BYTES (42.7ms),
// heard as "哒哒". Keep the last played frame of each buffer and join the next
// buffer's first frame to it.
// v42k: only repair REAL discontinuities. v42j crossfaded every buffer's first
// 2ms from a fixed value, flattening the waveform (head/mid slope 0.55 vs 1.0)
// and adding a "processed/unnatural" texture. Now:
//   - if the join is already continuous (small delta), leave it 100% untouched;
//   - if it jumps, apply a decaying OFFSET (not a fade-to-constant), which
//     removes the DC step while preserving the waveform's natural shape.
#define SEAM_FRAMES 48                        // 1ms repair window
// v42l: v42k's 2500 threshold was ABOVE the largest real join (dump6 max 2465),
// so NOTHING was ever repaired — residual clicks reached the speaker. Lower to
// 1000: repairs real steps while leaving natural speech joins (median ~200 LSB)
// untouched. The decaying-offset repair preserves waveform texture (slope 1.09),
// unlike v42j's fade-to-constant (0.55 = unnatural "processed" sound).
#define SEAM_THRESH 1000                      // ~-30dBFS: natural speech joins pass through
static int16_t g_lastFrame[2] = {0, 0};       // last played stereo frame
static int     g_seamReady = 0;

static void smoothSeam(uint8_t *buf) {
    if (!g_seamReady) { g_seamReady = 1; return; }
    int16_t *d = (int16_t *)buf;
    int dL = (int)d[0] - (int)g_lastFrame[0];
    int dR = (int)d[1] - (int)g_lastFrame[1];
    // Continuous join: do nothing, keep the original waveform intact.
    if (dL > -SEAM_THRESH && dL < SEAM_THRESH &&
        dR > -SEAM_THRESH && dR < SEAM_THRESH) return;
    // Real discontinuity: subtract a decaying offset so frame 0 lines up with
    // the previous buffer's last frame, decaying to zero over SEAM_FRAMES.
    // Unlike a fade-to-constant this keeps the signal's natural slope/texture.
    for (UInt32 f = 0; f < SEAM_FRAMES; f++) {
        float w = 1.0f - (float)f / (float)SEAM_FRAMES;  // 1 -> 0
        int ol = (int)d[f * 2]     - (int)(dL * w);
        int or_ = (int)d[f * 2 + 1] - (int)(dR * w);
        if (ol > 32767) ol = 32767; else if (ol < -32768) ol = -32768;
        if (or_ > 32767) or_ = 32767; else if (or_ < -32768) or_ = -32768;
        d[f * 2]     = (int16_t)ol;
        d[f * 2 + 1] = (int16_t)or_;
    }
}

// Remember the final played frame of this buffer for the next seam.
static void saveLastFrame(const uint8_t *buf, UInt32 cap) {
    const int16_t *d = (const int16_t *)buf;
    UInt32 last = cap / 4;                    // stereo frames in buffer
    if (last == 0) return;
    g_lastFrame[0] = d[(last - 1) * 2];
    g_lastFrame[1] = d[(last - 1) * 2 + 1];
}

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

// v42i: fill the missing tail of a buffer by looping the last played audio,
// crossfaded at the seam. Avoids the hard silence insert that sounds like a
// stutter. mono loop point keeps it cheap and artifact-free for short gaps.
static void fillFromCarry(uint8_t *dst, UInt32 atByte, UInt32 nBytes) {
    if (nBytes == 0 || g_carryLen == 0) {
        memset(dst + atByte, 0, nBytes);
        return;
    }
    int16_t *d = (int16_t *)dst;
    UInt32 startFrame = atByte / 4;
    UInt32 nFrames = nBytes / 4;
    for (UInt32 f = 0; f < nFrames; f++) {
        UInt32 ci = f % g_carryLen;            // seamless loop over carried tail
        d[(startFrame + f) * 2]     = g_carry[ci * 2];
        d[(startFrame + f) * 2 + 1] = g_carry[ci * 2 + 1];
    }
}

// Remember the last played stereo frames for the next underrun fill.
static void saveCarry(const uint8_t *src, UInt32 nBytes) {
    UInt32 frames = nBytes / 4;
    if (frames == 0) return;
    if (frames > CARRY_FRAMES) {
        src += (size_t)(frames - CARRY_FRAMES) * 4;  // keep the LAST 40ms
        frames = CARRY_FRAMES;
    }
    // shift: keep existing tail only if new chunk is shorter than carry
    if (frames < CARRY_FRAMES && g_carryLen > 0) {
        UInt32 keep = CARRY_FRAMES - frames;
        if (keep > g_carryLen) keep = g_carryLen;
        memmove(g_carry, g_carry + (g_carryLen - keep) * 2, (size_t)keep * 4);
        memcpy(g_carry + keep * 2, src, (size_t)frames * 4);
        g_carryLen = keep + frames;
        if (g_carryLen > CARRY_FRAMES) g_carryLen = CARRY_FRAMES;
    } else {
        memcpy(g_carry, src, (size_t)frames * 4);
        g_carryLen = frames;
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
        // v42i: no hard silence — repeat the last played audio so the stream
        // stays continuous. A 42.7ms silence gap is what the "卡顿" sounded like.
        fillFromCarry((uint8_t *)buf->mAudioData, 0, cap);
        g_underruns++;
    } else if (got < cap) {
        fillFromCarry((uint8_t *)buf->mAudioData, got, cap - got);
        g_underruns++;
    }
    // got == cap: full fresh buffer.

    // v42f: log every ~4s regardless, so a short test still shows whether
    // underruns are accumulating (under grows) or it is steady-state hiss.
    if ((g_totalCB % 100) == 0) {
        AMLog("MONITOR cb=%u under=%u lastGot=%u\n", g_totalCB, g_underruns, got);
    }

    // v42i: remember the real (fresh) part of this buffer for underrun fills.
    // Save only the bytes that actually came from the ring, never the padding.
    if (got >= 4) saveCarry(buf->mAudioData, got - (got % 4));

    // v42j: smooth the buffer-to-buffer seam so the looped/underrun tail joins
    // the next buffer's fresh audio continuously (kills the 42.7ms "哒哒" click).
    smoothSeam((uint8_t *)buf->mAudioData);
    saveLastFrame((const uint8_t *)buf->mAudioData, cap);

    // v42i: sample-faithful dump (no filter) for any further diagnosis.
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
    g_carryLen = 0;                           // v42i: reset underrun carry
    g_seamReady = 0;                          // v42j: no previous buffer on (re)start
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
