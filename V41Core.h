//
//  V41Core.h
//  v41-complete - single entry point / session owner.
//

#import <Foundation/Foundation.h>

@interface V41Core : NSObject

+ (instancetype)shared;

// Resolve RTSP URL: "./Documents/v41_url.txt" override, else the LAN default.
- (NSString *)resolveURL;

// Start (or restart) the shared RTSP session. Safe to call repeatedly.
- (void)start;

// Current session state: 0 idle, 1 connecting, 2 playing, 3 error.
- (int)state;
- (NSString *)statusLine;

@end
