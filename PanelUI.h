//
//  PanelUI.h
//  v39 unified - self-drawn floating control panel (no dependency on v24).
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
int  V39Mode(void);
void V39SetMode(int m);

// inner-record: independent of picture mode. ON -> OBS audio injected,
// OFF -> real microphone passes through unchanged.
BOOL V39AudioEnabled(void);
void V39SetAudioEnabled(BOOL on);

BOOL V39ShouldInjectVideo(void);
BOOL V39ShouldInjectAudio(void);

#ifdef __cplusplus
}
#endif

@interface PanelUI : NSObject
// Idempotent. Schedules panel creation on the main queue once the app has a key window.
+ (void)install;
@end
