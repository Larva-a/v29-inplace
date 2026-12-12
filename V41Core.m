//
//  V41Core.m
//  v41-complete
//

#import "V41Core.h"
#import "VideoPipeline.h"
#import "AudioPipeline.h"
#import "AVSync.h"
#import "PanelUI.h"

@implementation V41Core

+ (instancetype)shared {
    static V41Core *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[V41Core alloc] init]; });
    return s;
}

- (NSString *)resolveURL {
    NSString *url = @"rtsp://192.168.0.107:8555/live/obs";
    const char *home = getenv("HOME");
    if (home && home[0]) {
        char p[1024];
        snprintf(p, sizeof(p), "%s/Documents/v41_url.txt", home);
        FILE *fp = fopen(p, "r");
        if (fp) {
            char line[512] = {0};
            if (fgets(line, sizeof(line), fp)) {
                NSString *s = [[NSString stringWithUTF8String:line]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (s.length > 8 && [s hasPrefix:@"rtsp://"]) url = s;
            }
            fclose(fp);
        }
    }
    return url;
}

- (void)start {
    NSString *url = [self resolveURL];
    [[AVSync shared] reset];
    [[AudioPipeline sharedPipeline] resetAudio];
    [[VideoPipeline sharedPipeline] startWithURL:url];
}

- (int)state { return [[VideoPipeline sharedPipeline] rtspState]; }

- (NSString *)statusLine {
    return [NSString stringWithFormat:@"%@ | %@",
            [[VideoPipeline sharedPipeline] lastError] ?: @"stream ok",
            [[AVSync shared] statusLine]];
}

@end
