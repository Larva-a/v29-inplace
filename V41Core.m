//
//  V41Core.m
//  v42-complete
//

#import "V41Core.h"
#import "VideoPipeline.h"
#import "AudioPipeline.h"
#import "AVSync.h"
#import "PanelUI.h"

static NSString * const V42NetworkDefaultsKey = @"UnifiedVideoLicense.NetworkStreamURL";

@implementation V41Core

+ (instancetype)shared {
    static V41Core *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[V41Core alloc] init]; });
    return s;
}

- (NSString *)networkURL {
    NSString *url = @"rtsp://192.168.0.107:8555/live/obs";
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:V42NetworkDefaultsKey];
    if (saved.length > 8 && [saved hasPrefix:@"rtsp://"]) url = saved;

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

- (void)setNetworkURL:(NSString *)url {
    if (!url || url.length < 8 || ![url hasPrefix:@"rtsp://"]) return;
    [[NSUserDefaults standardUserDefaults] setObject:url forKey:V42NetworkDefaultsKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    const char *home = getenv("HOME");
    if (home && home[0]) {
        char p[1024];
        snprintf(p, sizeof(p), "%s/Documents/v41_url.txt", home);
        FILE *fp = fopen(p, "w");
        if (fp) { fputs(url.UTF8String, fp); fputc('\n', fp); fclose(fp); }
    }
}

- (NSString *)resolveURL {
    if (V41Source() == 2) return @"tcp://0.0.0.0:8556?listen=1";
    return [self networkURL];
}

- (void)start {
    int src = V41Source();
    if (src == 3) {
        // Camera-only: keep the decoder alive but do not restart a source that
        // is not being used. Existing frames simply are not injected.
        return;
    }
    NSString *url = [self resolveURL];
    [[AVSync shared] reset];
    [[AudioPipeline sharedPipeline] resetAudio];
    [[VideoPipeline sharedPipeline] startSource:url];
}

- (void)switchToSource:(int)source {
    if (source == 3) return;  // original camera button only hides replacement
    [self start];
}

- (int)state { return [[VideoPipeline sharedPipeline] rtspState]; }

- (NSString *)statusLine {
    return [NSString stringWithFormat:@"%@ | %@",
            [[VideoPipeline sharedPipeline] lastError] ?: @"stream ok",
            [[AVSync shared] statusLine]];
}

@end
