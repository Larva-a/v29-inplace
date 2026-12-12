//
//  V41Core.h
//  v41-complete - single entry point / session owner.
//

#import <Foundation/Foundation.h>

@interface V41Core : NSObject

+ (instancetype)shared;

// Resolve the active source URL. Network uses the saved RTSP URL (file or
// NSUserDefaults), USB uses the original tcp://0.0.0.0:8556?listen=1 form.
- (NSString *)resolveURL;
- (NSString *)networkURL;
- (void)setNetworkURL:(NSString *)url;

// Start (or restart) the shared session for the currently selected source.
- (void)start;
// v42: switch source: 1 network, 2 USB direct, 3 real camera.
- (void)switchToSource:(int)source;

// Current session state: 0 idle, 1 connecting, 2 playing, 3 error.
- (int)state;
- (NSString *)statusLine;

@end
