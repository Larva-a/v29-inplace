//
//  PlatformAdapter.m
//  v41-complete
//
//  Multi-platform adaptation. Strategy (from MediaCore reverse engineering):
//    * every platform's video capture ultimately flows through the SYSTEM
//      AVCaptureVideoDataOutput delegate callback, so hooking that one selector
//      covers Kuaishou / WeChat / Xiaohongshu with a single implementation.
//    * Douyin additionally has a private IESMMCaptureKit class that receives
//      the same callback directly; we hook it precisely (never enumerate classes).
//    * Hook installation is delayed until the host app's main binary image is
//      loaded, then guarded by @try — the v33/v34 crash recipe was global class
//      enumeration, which we never do.
//

#import "PlatformAdapter.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <string.h>

static V41Platform s_platform = V41PlatformUnknown;
static int s_detected = 0;

V41Platform V41DetectPlatform(void) {
    if (s_detected) return s_platform;
    s_detected = 1;
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if ([bid isEqualToString:@"com.ss.iphone.ugc.aweme"] ||
        [bid containsString:@"aweme"]) {
        s_platform = V41PlatformDouyin;
    } else if ([bid isEqualToString:@"com.smile.gifmaker"] ||
               [bid isEqualToString:@"com.kuaishou.nebula"] ||
               [bid containsString:@"kuaishou"] || [bid containsString:@"gifmaker"]) {
        s_platform = V41PlatformKuaishou;
    } else if ([bid isEqualToString:@"com.tencent.xin"] ||
               [bid containsString:@"wechat"] || [bid containsString:@"tencent.xin"]) {
        s_platform = V41PlatformWeChat;
    } else if ([bid containsString:@"xingin"] || [bid containsString:@"xiaohongshu"] ||
               [bid containsString:@"xhs"]) {
        s_platform = V41PlatformXHS;
    } else {
        // Unknown app: behave like the system-AVFoundation path (safe default).
        s_platform = V41PlatformUnknown;
    }
    return s_platform;
}

const char *V41PlatformName(V41Platform p) {
    switch (p) {
        case V41PlatformDouyin:   return "Douyin";
        case V41PlatformKuaishou: return "Kuaishou";
        case V41PlatformWeChat:   return "WeChat";
        case V41PlatformXHS:      return "Xiaohongshu";
        default:                  return "Unknown/system-AVFoundation";
    }
}

const char *V41VideoHookClassName(V41Platform p) {
    if (p == V41PlatformDouyin) return "IESMMCaptureKit";
    // All non-Douyin platforms: hook the system output delegate callback.
    return "AVCaptureVideoDataOutput";
}

const char *V41WaitImageNeedle(V41Platform p) {
    switch (p) {
        case V41PlatformDouyin:   return "AwemeCore";
        case V41PlatformKuaishou: return "Kuaishou";
        case V41PlatformWeChat:   return "WeChat";
        case V41PlatformXHS:      return "XHS";
        default:                  return "";
    }
}
