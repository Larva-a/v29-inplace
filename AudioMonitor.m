//
//  AudioMonitor.m
//  v42-complete
//

#import "AudioMonitor.h"
#import "AudioPipeline.h"
#import <AVFoundation/AVAudioSession.h>
#import <AudioToolbox/AudioToolbox.h>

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

    // Original behaviour: 内录关 routes the monitored audio to the loudspeaker.
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [sess overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&err];
    if (err) AMLog("MONITOR speaker route ERR=%s\n", err.localizedDescription.UTF8String ?: "?");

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
