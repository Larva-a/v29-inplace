//
//  AudioMonitor.m
//  v42d-complete
//
//  Local speaker monitor. Mirrors the original VCamAudioMonitor:
//    内录开: stopped  -> OBS audio injected into live only.
//    内录关: running  -> the same OBS PCM played on the speaker.
//
//  v42d: underrun handling rewritten to remove the "滋滋" noise.
//    - Larger AudioQueue buffers (85ms) instead of 21ms, so jitter is absorbed.
//    - On underrun, do NOT zero-fill (that click per buffer is the static).
//      Instead repeat the last good buffer with a short cross-fade, so there
//      is no discontinuity at the seam.
//    - Start with all-silence pre-roll is unavoidable at t=0, but after the
//      first real frame every gap is smoothed.
//

#import "AudioMonitor.h"
#import "AudioPipeline.h"
// v42c: 不静态 import AVAudioSession —— 那会让 dylib 链接出 AVFAudio.framework，
// 在非越狱注入环境下 dyld 加载失败会导致抖音启动即退。改为运行时动态调用。
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MONITOR_BYTES 8192   // 2048 stereo s16 frames = 42.7ms @48kHz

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

// Last successfully read block, used to bridge underruns without a click.
static int16_t  g_lastBlock[MONITOR_BYTES / 2];
static int      g_lastLen = 0;      // bytes currently in g_lastBlock
static uint32_t g_underruns = 0;
static uint32_t g_totalCB = 0;

static void AQOutputCallback(void *inUserData, AudioQueueRef aq, AudioQueueBufferRef buf) {
    (void)inUserData;
    UInt32 cap = buf->mAudioDataBytesCapacity;
    UInt32 got = (UInt32)[[AudioPipeline sharedPipeline] readMonitorPCM:buf->mAudioData
                                                               maxBytes:(int)cap];
    g_totalCB++;

    if (got >= cap) {
        // Normal case: whole buffer is fresh PCM. Remember it for underruns.
        if (g_lastLen != (int)cap) g_lastLen = 0;
        memcpy(g_lastBlock, buf->mAudioData, cap);
        g_lastLen = (int)cap;
    } else if (got > 0) {
        // Partial: fade the tail of the fresh data into the head of the last
        // good block, so the seam is continuous instead of a click-to-silence.
        UInt32 fade = (cap - got < 256) ? (cap - got) : 256;  // fade length in bytes
        fade -= (fade % 4);                                   // whole s16 frames
        int16_t *d = (int16_t *)buf->mAudioData;
        if (g_lastLen >= (int)fade && fade > 0) {
            const int16_t *prev = g_lastBlock;
            for (UInt32 i = 0; i < fade / 2; i++) {
                float w = (float)i / (float)(fade / 2);
                d[got / 2 + i] = (int16_t)((1.0f - w) * d[got / 2 + i] + w * prev[i]);
            }
            // Rest after the fade = continuation of last block.
            UInt32 rest = cap - got - fade;
            if (rest > 0) {
                memcpy(d + (got + fade) / 2,
                       prev + fade / 2,
                       rest);
            }
            // Slide the remembered block forward (freshest 42ms).
            memmove(g_lastBlock,
                    (uint8_t *)g_lastBlock + rest,
                    (size_t)(g_lastLen - (int)rest));
            memcpy((uint8_t *)g_lastBlock + (g_lastLen - (int)rest),
                   buf->mAudioData, rest);
        } else {
            // No history: first frames ever -> zero tail (one-time at startup).
            memset((uint8_t *)buf->mAudioData + got, 0, cap - got);
            memcpy(g_lastBlock, buf->mAudioData, cap);
            g_lastLen = (int)cap;
        }
        g_underruns++;
    } else {
        // Full underrun: repeat the last good block (no click). If we have no
        // history yet, only then output true silence.
        if (g_lastLen >= (int)cap) {
            memcpy(buf->mAudioData, g_lastBlock, cap);
        } else {
            memset(buf->mAudioData, 0, cap);
        }
        g_underruns++;
    }

    if (g_underruns && g_totalCB % 200 == 0) {
        AMLog("MONITOR cb=%u under=%u lastLen=%d\n", g_totalCB, g_underruns, g_lastLen);
    }

    buf->mAudioDataByteSize = cap;   // always enqueue whole frames to keep cadence
    OSStatus st = AudioQueueEnqueueBuffer(aq, buf, 0, NULL);
    if (st != noErr) AMLog("MONITOR enqueue ERR=%d\n", (int)st);
}

@implementation AudioMonitor {
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[8];
    BOOL _running;
}

+ (instancetype)sharedMonitor {
    static AudioMonitor *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[AudioMonitor alloc] init]; });
    return s;
}

- (BOOL)isRunning { return _running; }

- (void)start {
    if (_running) return;

    // v42c: 运行时动态调用 AVAudioSession，避免链接期依赖 AVFAudio.framework。
    Class sessCls = NSClassFromString(@"AVAudioSession");
    if (sessCls) {
        id sess = [sessCls performSelector:@selector(sharedInstance)];
        if ([sess respondsToSelector:@selector(overrideOutputAudioPort:error:)]) {
            NSError *err = nil;
            NSUInteger port = 0;   // AVAudioSessionPortOverrideSpeaker = 0
            NSMethodSignature *sig = [sess methodSignatureForSelector:@selector(overrideOutputAudioPort:error:)];
            if (sig) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setSelector:@selector(overrideOutputAudioPort:error:)];
                [inv setTarget:sess];
                [inv setArgument:&port atIndex:2];
                [inv setArgument:&err atIndex:3];
                [inv invoke];
                if (err) AMLog("MONITOR speaker route ERR=%s\n", err.localizedDescription.UTF8String ?: "?");
            }
        }
    }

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

    OSStatus st = AudioQueueNewOutput(&asbd, AQOutputCallback, (__bridge void *)self,
                                      NULL, NULL, 0, &_queue);
    if (st != noErr || !_queue) {
        AMLog("MONITOR queue create ERR=%d\n", (int)st);
        return;
    }
    for (int i = 0; i < 8; i++) {
        st = AudioQueueAllocateBuffer(_queue, MONITOR_BYTES, &_buffers[i]);
        if (st != noErr) {
            AMLog("MONITOR alloc buffer ERR=%d\n", (int)st);
            AudioQueueDispose(_queue, true);
            _queue = NULL;
            return;
        }
        memset(_buffers[i]->mAudioData, 0, MONITOR_BYTES);
        _buffers[i]->mAudioDataByteSize = MONITOR_BYTES;
        AudioQueueEnqueueBuffer(_queue, _buffers[i], 0, NULL);
    }
    g_lastLen = 0; g_underruns = 0; g_totalCB = 0;
    [[AudioPipeline sharedPipeline] setMonitorEnabled:YES];
    st = AudioQueueStart(_queue, NULL);
    _running = (st == noErr);
    AMLog("MONITOR start st=%d running=%d\n", (int)st, _running);
    if (!_running) [self stop];
}

- (void)stop {
    [[AudioPipeline sharedPipeline] setMonitorEnabled:NO];
    if (_queue) {
        AudioQueueStop(_queue, true);
        AudioQueueDispose(_queue, true);
        _queue = NULL;
        memset(_buffers, 0, sizeof(_buffers));
    }
    g_lastLen = 0;
    _running = NO;
    AMLog("MONITOR stop\n");
}

- (void)dealloc {
    [self stop];
}

@end
