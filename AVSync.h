//
//  AVSync.h
//  v41-complete - audio/video presentation alignment (CORRECTED).
//
//  The RTSP stream carries TWO independent RTP timestamp axes:
//    video: 90kHz, AAC audio: 48kHz -- and their absolute origins are
//    independent random values. You CANNOT subtract raw audioTS/48000 and
//    videoTS/90000: that difference is a large constant, not a drift.
//
//  Correct method:
//    1. Anchor each axis on its first observation -> relative seconds.
//    2. Calibrate the fixed inter-axis offset over the first N pairs.
//    3. drift = (aRel - vRel) - calibratedOffset.
//    4. audio time must be the PLAY cursor (what is being fed to the app),
//       not the newest DECODED timestamp sitting at the tail of the ring.
//    5. audio ahead (drift>0) -> repeat a frame (slow content down);
//       audio behind (drift<0) -> drop a frame (speed content up).
//

#import <Foundation/Foundation.h>

@interface AVSync : NSObject

+ (instancetype)shared;

// v42x "v24 pure audio" mode: when OFF, noteAudioConsumedAndTakeAdjustment
// still tracks drift for diagnostics but returns 0 (NO drop/repeat), so the
// PCM stream stays continuous like v24 (which never cut the waveform and
// relied on preserved sample-buffer PTS for A/V alignment). Default ON.
+ (void)setCorrectionEnabled:(BOOL)on;
+ (BOOL)correctionEnabled;

// video: 90kHz RTP TS of the frame actually written in-place this callback.
- (void)noteVideoPresented:(uint64_t)videoRTPTS;

// audio: 48kHz RTP TS of the PCM block actually handed to the mic hook
// (the PLAY cursor), not the newest decoded frame. Returns the pending
// correction and clears it so it is applied exactly once.
//   +N = drop N stereo frames (audio behind -> speed up)
//   -N = repeat N stereo frames (audio ahead  -> slow down)
- (int)noteAudioConsumedAndTakeAdjustment:(uint64_t)audioPlayRTPTS;

// v42af: VIDEO-SIDE alignment. The audio waveform is NEVER cut (no drop /
// repeat). Instead the picture is slowed by repeating a decoded frame when it
// runs ahead of the sound. Caller (video callback) asks this once per camera
// frame; returns YES => repeat the last frame this tick (hold), NO => present
// the newest frame. Internally accumulates sub-frame drift so we only hold a
// whole ~33ms frame when drift is real, avoiding per-tick oscillation.
- (BOOL)shouldRepeatVideoFrame;

// v42af: enable/disable video-side alignment (default ON; "pure" mode OFF).
+ (void)setVideoAlignEnabled:(BOOL)on;
+ (BOOL)videoAlignEnabled;

// v42ak AUTOMATIC alignment. Call ONCE per camera frame with newFrame=YES
// only when a genuinely new decoded source frame arrived. Returns -1 / 0 / +1:
// how many frames the video queue lag should change this tick.
//   drift < 0 (picture ahead of sound) -> +1 (lag more)
//   drift > 0 (sound ahead of picture) -> -1 (lag less)
// This uses a RAW, trust-gated-by-itself drift, independent of the legacy
// audio-side correction engine (which freezes >150ms and cannot see a real
// 300-400ms physical ring gap). No audio sample is ever cut.
- (int)autoVideoLagDeltaForNewFrame:(BOOL)newFrame;
+ (void)setAutoAlignEnabled:(BOOL)on;
+ (BOOL)autoAlignEnabled;
- (double)alignDriftMilliseconds;
- (int)autoTrimFrames;
// Clear the integral/trim when the user switches alignment mode.
- (void)resetAutoAlign;

// Legacy display-only probes (kept for source compatibility).
- (double)driftMilliseconds;
- (int)pcmFrameAdjustment;
- (int)consumePCMFrameAdjustment;
- (void)noteAudioConsumed:(uint64_t)audioRTPTS;

// Reset on RTSP reconnect.
- (void)reset;

- (NSString *)statusLine;

@end
