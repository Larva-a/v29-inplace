//
//  VideoPipeline.h
//  v28video - independent video replacement for Aweme 39.9.0
//
//  Self-contained: RTSP over TCP client + RTP/H264 depacketizer +
//  VideoToolbox hardware decoder + CMSampleBuffer builder.
//  Audio is left untouched (handled by the existing MediaCore v24 dylib).
//

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>

@interface VideoPipeline : NSObject

+ (instancetype)sharedPipeline;

// Start RTSP session in background thread. url e.g. rtsp://192.168.0.107:8555/live/obs
- (void)startWithURL:(NSString *)url;

// In-place: copy the latest decoded RTSP frame's pixels into the given
// pixel buffer (from the camera's original sample buffer), scaling as needed.
// The sample buffer itself is NOT replaced, so downstream hooks/AVFoundation
// see their original buffer with all attachments intact. Returns YES on success.
- (BOOL)copyLatestFrameIntoPixelBuffer:(CVPixelBufferRef)dst;

// Tear down the VT decoder so it is rebuilt fresh on the next RTSP connect.
- (void)resetDecoderSession;
// Rebuild the decoder immediately from the existing format description.
- (BOOL)rebuildSessionInPlace;
// Called from the VT output callback: count consecutive bad-data frames and
// invalidate a poisoned decoder so the next IDR starts a clean reference chain.
- (void)noteDecodeResultOK:(BOOL)ok;

// 90kHz RTP timestamp of the most recently decoded frame; AVSync reads this
// to align the audio PCM clock against the video presentation.
- (uint64_t)latestFrameRTPTS;

// Diagnostics
- (int)decodedFrameCount;
- (int)rtspState;   // 0 idle, 1 connecting, 2 playing, 3 error
- (NSString *)lastError;

@end
