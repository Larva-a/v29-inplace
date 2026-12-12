//
//  PanelUI.h
//  v40-complete - self-drawn floating control panel (no external dependency).
//
//  Shared injection state. Written on the main thread by the panel, read on
//  AVFoundation capture threads by Tweak.xm. Plain ints/BOOLs are fine here.
//

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// picture mode: 1 = OBS replacement, 0 = real camera
int  V40Mode(void);
void V40SetMode(int m);
BOOL V40ShouldInjectVideo(void);

// audio source: 0 = real mic, 1 = OBS, 2 = OBS with echo guard
int  V40AudioPolicyValue(void);
void V40SetAudioPolicy(int p);
BOOL V40AudioEnabled(void);   // nonzero policy (any OBS mode)
BOOL V40ShouldInjectAudio(void);

#ifdef __cplusplus
}
#endif

@interface PanelUI : NSObject
+ (void)install;
@end
