//
//  AVSync.h
//  v40-complete - audio/video presentation alignment.
//
//  The RTSP stream carries one media clock: video RTP TS (90kHz) and audio
//  RTP TS (48kHz) share the same wall-clock origin. VideoPipeline already
//  writes pixels in-place into the app's own CMSampleBuffer (so the app keeps
//  its native timing), while AudioPipeline hands out PCM on the capture clock.
//  AVSync records both sides' progress so drift can be observed and, when
//  needed, the audio ring can be nudged by dropping/duplicating a small PCM
//  frame instead of shifting the video (which would break the app pipeline).
//

#import <Foundation/Foundation.h>

@interface AVSync : NSObject

+ (instancetype)shared;

// Called by VideoPipeline each time a frame is actually written in-place.
// videoRTPTS is the 90kHz RTP timestamp of that frame.
- (void)noteVideoPresented:(uint64_t)videoRTPTS;

// Called by AudioPipeline each time PCM is pulled by the mic hook.
// audioRTPTS is the 48kHz RTP timestamp of the first sample handed out.
- (void)noteAudioConsumed:(uint64_t)audioRTPTS;

// Signed drift in milliseconds: positive means audio is ahead of video.
// Derived from (audioTS/48000 - videoTS/90000) at the matching anchor.
- (double)driftMilliseconds;

// Corrective action for the PCM pull: +N = drop N stereo frames,
// -N = caller should repeat a frame, 0 = no change. Kept small to avoid
// audible artifacts; clamped to +-8 frames per callback.
- (int)pcmFrameAdjustment;

// Reset on RTSP reconnect.
- (void)reset;

- (NSString *)statusLine;

@end
