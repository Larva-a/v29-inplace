//
//  V40Core.h
//  v40-complete - single entry point / session owner.
//

#import <Foundation/Foundation.h>

@interface V40Core : NSObject

+ (instancetype)shared;

// Resolve RTSP URL: "./Documents/v40_url.txt" override, else the LAN default.
- (NSString *)resolveURL;

// Start (or restart) the shared RTSP session. Safe to call repeatedly.
- (void)start;

// Current session state: 0 idle, 1 connecting, 2 playing, 3 error.
- (int)state;
- (NSString *)statusLine;

@end
