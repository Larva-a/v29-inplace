//
//  PlatformAdapter.h
//  v41-complete - multi-platform detection + entry-point whitelist.
//
//  Derived from the reverse-engineered MediaCore symbol list. All hook entry
//  points resolve to SYSTEM AVFoundation classes (AVCaptureVideoDataOutput /
//  AVCaptureAudioDataOutput), never private app classes except Douyin's
//  IESMMCaptureKit which we already validated across v29..v40.
//

#ifndef V41_PLATFORM_ADAPTER_H
#define V41_PLATFORM_ADAPTER_H

#include <stdint.h>
#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef NS_ENUM(int, V41Platform) {
    V41PlatformDouyin = 0,   // com.ss.iphone.ugc.aweme
    V41PlatformKuaishou = 1, // com.smile.gifmaker / com.kuaishou.nebula
    V41PlatformWeChat = 2,   // com.tencent.xin
    V41PlatformXHS = 3,      // com.xingin.xhs (小红书)
    V41PlatformUnknown = 99
};

// Detect current host app from the main bundle identifier. Called once at init.
V41Platform V41DetectPlatform(void);

// Human-readable name for logs.
const char *V41PlatformName(V41Platform p);

// The video capture class to hook for this app.
//  - Douyin : private "IESMMCaptureKit" (validated v32..v40)
//  - Others : system "AVCaptureVideoDataOutput" delegate callbacks, matching
//             how MediaCore itself adapts (refreshWeChatCaptureSession /
//             copyKuaishouPublisherPixelBufferCounterRotated all funnel through
//             AVCaptureVideoDataOutput's sampleBufferDelegate).
// Returns a class name; caller uses objc_getClass (never objc_getClassList).
const char *V41VideoHookClassName(V41Platform p);

// Dyld image needle to wait for before installing hooks.
const char *V41WaitImageNeedle(V41Platform p);

#ifdef __cplusplus
}
#endif

#endif
