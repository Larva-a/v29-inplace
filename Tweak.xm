//
//  Tweak.xm
//  v28video - hook IESMMCaptureKit video callback and inject RTSP frames.
//
//  Audio is NOT touched. The existing MediaCore v24 dylib keeps handling audio.
//  This tweak only replaces CMSampleBuffer for AVCaptureVideoDataOutput frames.
//

#include <objc/runtime.h>
#include <objc/message.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import "VideoPipeline.h"

#define V28_LOG_PATH_MAX 1024

static void V28HookLog(const char *fmt, ...) {
    const char *home = getenv("HOME");
    char path[V28_LOG_PATH_MAX];
    if (home && home[0]) snprintf(path, sizeof(path), "%s/Documents/aweme_v29.txt", home);
    else snprintf(path, sizeof(path), "/tmp/aweme_v29.txt");
    FILE *fp = fopen(path, "a");
    if (!fp) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fflush(fp);
    fclose(fp);
}

typedef void (*CaptureOutputIMP)(id self, SEL _cmd, id output, CMSampleBufferRef sampleBuffer, id connection);

static IMP g_originalIMP = NULL;
static int g_installed = 0;
static int g_hookCalls = 0;
static int g_videoReplaced = 0;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static NSString *V28RTSPURL(void) {
    // Allow override via Documents/v28_url.txt (single line). Fallback to known LAN address.
    const char *home = getenv("HOME");
    if (home && home[0]) {
        char p[V28_LOG_PATH_MAX];
        snprintf(p, sizeof(p), "%s/Documents/v28_url.txt", home);
        FILE *fp = fopen(p, "r");
        if (fp) {
            char line[512] = {0};
            if (fgets(line, sizeof(line), fp)) {
                NSString *s = [[NSString stringWithUTF8String:line]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                fclose(fp);
                if (s.length > 8 && [s hasPrefix:@"rtsp://"]) return s;
            }
            fclose(fp);
        }
    }
    return @"rtsp://192.168.0.107:8555/live/obs";
}

static BOOL IsVideoOutput(id output) {
    if (output == nil) return NO;
    Class videoCls = [AVCaptureVideoDataOutput class];
    if (videoCls && [output isKindOfClass:videoCls]) return YES;
    // Fallback by class name in case AVFoundation class is not linked as expected
    const char *name = object_getClassName(output);
    if (name && strstr(name, "AVCaptureVideoDataOutput") != NULL) return YES;
    return NO;
}

static void V28CaptureOutput(id self, SEL _cmd, id output, CMSampleBufferRef sampleBuffer, id connection) {
    g_hookCalls++;

    if (IsVideoOutput(output) && sampleBuffer) {
        VideoPipeline *pipe = [VideoPipeline sharedPipeline];
        CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
        BOOL inplaced = NO;
        if (pb) {
            inplaced = [pipe copyLatestFrameIntoPixelBuffer:pb];
            if (inplaced) g_videoReplaced++;
        }
        if (g_videoReplaced <= 5 || g_videoReplaced % 150 == 0) {
            V28HookLog("HOOK call=%d inplaced=%d decoded=%d state=%d pb=%p\n",
                       g_hookCalls, g_videoReplaced, [pipe decodedFrameCount],
                       [pipe rtspState], pb);
        }
    }

    // Pass the ORIGINAL sample buffer unchanged — no pointer replacement.
    // Downstream hooks (MediaCore v24) and AVFoundation keep their own buffer
    // with intact attachments; we only overwrote its pixels in place.
    if (g_originalIMP) {
        ((CaptureOutputIMP)g_originalIMP)(self, _cmd, output, sampleBuffer, connection);
    }
}

static int ImageLoaded(const char *needle) {
    if (!needle) return 0;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, needle)) return 1;
    }
    return 0;
}

static void InstallHook(void) {
    if (g_installed) return;
    g_installed = 1;

    V28HookLog("=== v28 install begin ===\n");

    // Locate the runtime delegate class seen in the probe: IESMMCaptureKit.
    // The runtime object is NSKVONotifying_IESMMCaptureKit but the method
    // implementation lives on IESMMCaptureKit; swizzling the base class works.
    Class cls = objc_getClass("IESMMCaptureKit");
    if (!cls) {
        // Try to find it by scanning class list (in case of naming variance).
        int n = objc_getClassList(NULL, 0);
        Class *list = (Class *)calloc((size_t)n, sizeof(Class));
        objc_getClassList(list, n);
        for (int i = 0; i < n; i++) {
            const char *nm = class_getName(list[i]);
            if (nm && strcmp(nm, "IESMMCaptureKit") == 0) { cls = list[i]; break; }
        }
        free(list);
    }
    if (!cls) {
        V28HookLog("IESMMCaptureKit class not found, abort\n");
        return;
    }

    SEL sel = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        V28HookLog("target method not found on IESMMCaptureKit, abort\n");
        return;
    }

    const char *type = method_getTypeEncoding(m);
    IMP original = method_getImplementation(m);
    IMP replaced = class_replaceMethod(cls, sel, (IMP)V28CaptureOutput, type);
    if (replaced && replaced != (IMP)V28CaptureOutput) original = replaced;
    g_originalIMP = original;

    V28HookLog("SWIZZLE cls=%s orig=%p new=%p type=%s\n",
               class_getName(cls), original, (IMP)V28CaptureOutput, type ? type : "(nil)");

    // Start the RTSP->decode pipeline.
    NSString *url = V28RTSPURL();
    V28HookLog("RTSP url=%s\n", url.UTF8String);
    [[VideoPipeline sharedPipeline] startWithURL:url];
}

static void *V28Thread(void *arg) {
    (void)arg;
    V28HookLog("=== v28 wait AwemeCore ===\n");

    int loaded = 0;
    for (int i = 0; i < 120; i++) {   // up to 30s
        if (ImageLoaded("AwemeCore")) { loaded = 1; break; }
        usleep(250000);
    }
    V28HookLog("AwemeCoreLoaded=%d\n", loaded);
    usleep(600000);  // let classes register
    InstallHook();
    return NULL;
}

%ctor {
    pthread_t t;
    if (pthread_create(&t, NULL, V28Thread, NULL) == 0) {
        pthread_detach(t);
    } else {
        V28HookLog("THREAD_CREATE_FAILED\n");
    }
}
