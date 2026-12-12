//
//  AudioMonitor.h
//  v42-complete - local speaker monitor (mirror of original VCamAudioMonitor).
//
//  内录开: monitor stopped -> OBS audio is only injected into the live stream.
//  内录关: monitor running  -> the same OBS PCM is played through the speaker.
//

#import <Foundation/Foundation.h>

@interface AudioMonitor : NSObject
+ (instancetype)sharedMonitor;
- (void)start;
- (void)stop;
- (BOOL)isRunning;
@end
