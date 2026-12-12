//
//  PanelUI.h
//  v41-complete - self-drawn floating control panel (no external dependency).
//
//  Shared injection state. Written on the main thread by the panel, read on
//  AVFoundation capture threads by Tweak.xm. Plain ints/BOOLs are fine here.
//

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// picture mode: 1 = OBS replacement, 0 = real camera
int  V41Mode(void);
void V41SetMode(int m);
BOOL V41ShouldInjectVideo(void);

// audio source: 0 = real mic, 1 = OBS, 2 = OBS with echo guard
int  V41AudioPolicyValue(void);
void V41SetAudioPolicy(int p);
BOOL V41AudioEnabled(void);   // nonzero policy (any OBS mode)
BOOL V41ShouldInjectAudio(void);

// v41: visual params are now WIRED into the pipelines (no longer decorative).
// rotate: 0/90/180/270; mirror: 0/1; noise: 0..100; jitter: 0..100;
// abnoise (ambient floor): 0..100.
int  V41Rotate(void);
int  V41Mirror(void);
int  V41Noise(void);
int  V41Jitter(void);
int  V41Abnoise(void);

#ifdef __cplusplus
}
#endif

@interface PanelUI : NSObject
+ (void)install;
@end
