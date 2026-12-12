//
//  AudioBus.m
//  v40-complete
//

#import "AudioBus.h"
#import <objc/runtime.h>
#import <string.h>

typedef struct {
    __unsafe_unretained id delegate;
    __unsafe_unretained id output;
} BusEntry;

@implementation AudioBus {
    NSMutableArray *_entries;   // NSValue-wrapped BusEntry tokens
    V40AudioPolicy _policy;
    float _echoGain;
}

+ (instancetype)shared {
    static AudioBus *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[AudioBus alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _entries = [NSMutableArray array];
        _policy = V40AudioPolicyOBS;
        _echoGain = 0.15f;
    }
    return self;
}

- (V40AudioPolicy)policy { return _policy; }
- (void)setPolicy:(V40AudioPolicy)policy { _policy = policy; }

- (float)echoGuardGain { return _echoGain; }
- (void)setEchoGuardGain:(float)g {
    if (g < 0) g = 0; if (g > 1) g = 1;
    _echoGain = g;
}

- (id)registerDelegate:(id)delegate output:(id)output {
    if (!delegate) return nil;
    // Idempotent: same delegate+output pair returns existing token.
    for (NSValue *v in _entries) {
        BusEntry e;
        [v getValue:&e];
        if (e.delegate == delegate && e.output == output) return v;
    }
    BusEntry e = { delegate, output };
    NSValue *tok = [NSValue valueWithBytes:&e objCType:@encode(BusEntry)];
    [_entries addObject:tok];
    return tok;
}

- (void)unregister:(id)token {
    if (!token) return;
    [_entries removeObjectIdenticalTo:token];
}

- (int)activeDelegateCount { return (int)_entries.count; }

- (BOOL)isLiveStreamDelegate:(id)delegate {
    if (!delegate) return NO;
    const char *n = object_getClassName(delegate);
    if (!n) return NO;
    // Douyin live audio handlers seen in trace. Kept as a heuristic only;
    // wrong guess is harmless because policy is global, not per-delegate.
    return strstr(n, "LiveStreamAudio") != NULL ||
           strstr(n, "MicrophoneHandler") != NULL ||
           strstr(n, "ATSAudio") != NULL;
}

@end
