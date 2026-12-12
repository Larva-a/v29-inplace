//
//  PanelUI.h
//  v38 unified - self-drawn floating control panel (no dependency on v24).
//
//  Shared injection state. Written on the main thread by the panel, read on
//  AVFoundation capture threads by Tweak.xm. Plain ints/BOOLs are fine here.
//

#import <Foundation/Foundation.h>

// These are plain C functions. PanelUI.m is compiled as Objective-C (C linkage)
// while Tweak.xm is Objective-C++ (would C++-mangle them), so force C linkage.
#ifdef __cplusplus
extern "C" {
#endif

// mode: 0 = real camera + real mic, 1 = OBS video (+ OBS audio when enabled)
int  V38Mode(void);
void V38SetMode(int m);

// inner-record: when on (and mode==1) OBS audio is injected into the stream.
BOOL V38AudioEnabled(void);
void V38SetAudioEnabled(BOOL on);

BOOL V38ShouldInjectVideo(void);
BOOL V38ShouldInjectAudio(void);

#ifdef __cplusplus
}
#endif

@interface PanelUI : NSObject
// Idempotent. Schedules panel creation on the main queue once the app has a key window.
+ (void)install;
@end
