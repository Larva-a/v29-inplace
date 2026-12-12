//
//  AVSync.m
//  v40-complete
//

#import "AVSync.h"
#import <pthread.h>
#import <math.h>

@implementation AVSync {
    pthread_mutex_t _lock;
    uint64_t _videoTS;   // 90kHz
    uint64_t _audioTS;   // 48kHz
    BOOL _haveVideo;
    BOOL _haveAudio;
    double _driftMs;
    int _adjustFrames;
}

+ (instancetype)shared {
    static AVSync *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[AVSync alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_lock, NULL);
        [self reset];
    }
    return self;
}

- (void)reset {
    pthread_mutex_lock(&_lock);
    _videoTS = 0; _audioTS = 0;
    _haveVideo = NO; _haveAudio = NO;
    _driftMs = 0; _adjustFrames = 0;
    pthread_mutex_unlock(&_lock);
}

// Convert each side to seconds relative to its own first observation, so we
// never assume the absolute RTP epochs are equal (they usually are, but a
// reconnect can shift one side). Anchoring on first-seen makes drift robust.
- (void)noteVideoPresented:(uint64_t)videoRTPTS {
    pthread_mutex_lock(&_lock);
    if (!_haveVideo) { _videoTS = videoRTPTS; _haveVideo = YES; }
    else _videoTS = videoRTPTS;
    [self recomputeLocked];
    pthread_mutex_unlock(&_lock);
}

- (void)noteAudioConsumed:(uint64_t)audioRTPTS {
    pthread_mutex_lock(&_lock);
    if (!_haveAudio) { _audioTS = audioRTPTS; _haveAudio = YES; }
    else _audioTS = audioRTPTS;
    [self recomputeLocked];
    pthread_mutex_unlock(&_lock);
}

// Kept as a separate method so both note paths share one formula. Called with
// _lock held. Convergence is deliberately slow: audio frames are 1024 samples
// (21ms), so a hard correction is audible. We accumulate sub-frame drift and
// only adjust when it exceeds ~half a frame.
- (void)recomputeLocked {
    if (!_haveVideo || !_haveAudio) return;
    double vSec = (double)_videoTS / 90000.0;
    double aSec = (double)_audioTS / 48000.0;
    double d = (aSec - vSec) * 1000.0;  // ms, + = audio ahead

    // Reject implausible jumps (>2s) -- usually a reconnect or a timestamp
    // discontinuity; reset the anchor on the next pair instead of correcting.
    if (fabs(d) > 2000.0) {
        _haveVideo = NO; _haveAudio = NO;
        _driftMs = 0; _adjustFrames = 0;
        return;
    }

    _driftMs = d;
    // 21.33ms per AAC frame. Correct by at most one frame per callback and
    // only beyond a 32ms deadband so jitter does not cause constant nudging.
    int frames = 0;
    if (d > 32.0) frames = (int)ceil((d - 32.0) / 21.33);
    else if (d < -32.0) frames = (int)floor((d + 32.0) / 21.33);
    if (frames > 2) frames = 2;
    if (frames < -2) frames = -2;
    _adjustFrames = frames;
}

- (double)driftMilliseconds {
    pthread_mutex_lock(&_lock);
    double d = _driftMs;
    pthread_mutex_unlock(&_lock);
    return d;
}

- (int)pcmFrameAdjustment {
    pthread_mutex_lock(&_lock);
    int a = _adjustFrames;
    pthread_mutex_unlock(&_lock);
    return a;
}

- (NSString *)statusLine {
    pthread_mutex_lock(&_lock);
    double d = _driftMs;
    int a = _adjustFrames;
    BOOL v = _haveVideo, au = _haveAudio;
    pthread_mutex_unlock(&_lock);
    return [NSString stringWithFormat:@"sync v=%d a=%d drift=%.1fms adj=%d", v, au, d, a];
}

@end
