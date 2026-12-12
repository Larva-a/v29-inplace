//
//  AudioMonitor.m
//  v42-complete
//

#import "AudioMonitor.h"
#import "AudioPipeline.h"
// v42c: 不静态 import AVAudioSession —— 那会让 dylib 链接出 AVFAudio.framework，
// 在非越狱注入环境下 dyld 之加载失败会导致抖音启动即退。改为运行时动态调用。
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MONITOR_BYTES 4096   // 1024 stereo s16 frames = 21.33ms @48kHz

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

static void AQOutputCallback(void *inUserData, AudioQueueRef aq, AudioQueueBufferRef buf) {
    (void)inUserData;
    UInt32 cap = buf->mAudioDataBytesCapacity;
    UInt32 got = (UInt32)[[AudioPipeline sharedPipeline] readMonitorPCM:buf->mAudioData
                                                               maxBytes:(int)cap];
    if (got < cap) memset((uint8_t *)buf->mAudioData + got, 0, cap - got);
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
    // 内录关 routes the monitored audio to the loudspeaker.
    Class sessCls = NSClassFromString(@"AVAudioSession");
    if (sessCls) {
        id sess = [sessCls performSelector:@selector(sharedInstance)];
        if ([sess respondsToSelector:@selector(overrideOutputAudioPort:error:)]) {
            // AVAudioSessionPortOverrideSpeaker = 0
            NSError *err = nil;
            NSUInteger port = 0;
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
    _running = NO;
    AMLog("MONITOR stop\n");
}

- (void)dealloc {
    [self stop];
}

@end
