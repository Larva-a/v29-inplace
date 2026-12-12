//
//  AudioBus.h
//  v41-complete - multi-delegate PCM distribution + echo-cancellation guard.
//
//  Mirror of the proven MediaCore v24 design (VCamAudioBus / Swizzler):
//  several AVCaptureAudioDataOutput delegates may be live at once (live
//  preview, beauty SDK, analytics). We register each one, and decide centrally
//  whether the mic buffer should be replaced, passed through, or zeroed.
//
//  "Internal recording" (inner-record) means: the app's own recorder must
//  still hear the OBS audio, but the mic must be isolated so the phone speaker
//  playing OBS audio is not re-captured (acoustic echo). We therefore expose
//  three policies and let the panel pick one.
//

#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, V41AudioPolicy) {
    V41AudioPolicyRealMic = 0,   // pass the app's original mic buffer unchanged
    V41AudioPolicyOBS      = 1,  // replace with OBS PCM from AudioPipeline
    V41AudioPolicyOBSNoEcho = 2, // replace with OBS PCM + duck original mic to near-silence
};

@interface AudioBus : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) V41AudioPolicy policy;

// Register/unregister a live audio delegate output. Returns a token used to
// unregister. Registration is idempotent per (delegate, output) pair.
- (id)registerDelegate:(id)delegate output:(id)output;
- (void)unregister:(id)token;
- (int)activeDelegateCount;

// The echo guard: when OBS audio is being injected and the loudspeaker is
// likely active, scale the passthrough mic buffer down by this factor before
// mixing, to prevent the loop. 0.0 = full mute, 1.0 = no change.
@property (nonatomic, assign) float echoGuardGain;   // default 0.15

// Whether an AVCaptureAudioDataOutput delegate on our list is currently the
// same object that Douyin uses for its live-stream audio (detected by class
// name heuristic). Used to avoid double-injection.
- (BOOL)isLiveStreamDelegate:(id)delegate;

@end
