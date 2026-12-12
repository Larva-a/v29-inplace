//
//  Tweak.xm
//  v34 unified - ONE RTSP stream, ONE clock, audio+video+mode switching.
//  v34 FIX: startup crash. v33's HookAllForSEL used a single global "outFirst"
//  original IMP but replaced the method on EVERY class owning the selector;
//  the 2nd+ class then called the 1st class's IMP with a wrong self -> crash
//  at launch. Now each (class,selector) records its OWN original IMP and the
//  lookup walks up the superclass chain. All install steps are @try-guarded
//  and STEP-logged so any remaining failure is visible in aweme_v29.txt.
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
#include <stdint.h>

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import "VideoPipeline.h"
#import "AudioPipeline.h"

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

// ---------------- Mode state ----------------
static int g_forceMode = -1;
static volatile int g_useOBS = 1;

static int ReadForceMode(void) {
    const char *home = getenv("HOME");
    if (!home || !home[0]) return -1;
    char p[V28_LOG_PATH_MAX];
    snprintf(p, sizeof(p), "%s/Documents/force_obs.txt", home);
    FILE *fp = fopen(p, "r");
    if (!fp) return -1;
    char line[64] = {0};
    int ret = -1;
    if (fgets(line, sizeof(line), fp)) {
        if (line[0] == '1') ret = 1;
        else if (line[0] == '0') ret = 0;
    }
    fclose(fp);
    return ret;
}

static BOOL ShouldInjectOBS(void) {
    if (g_forceMode == 1) return YES;
    if (g_forceMode == 0) return NO;
    return g_useOBS ? YES : NO;
}

// ---------------- Original IMP map (per class+selector) ----------------
typedef struct { Class cls; SEL sel; IMP imp; } HookEntry;
#define MAX_HOOK 96
static HookEntry g_hooks[MAX_HOOK];
static int g_hookCount = 0;

// Walk up the superclass chain: a subclass inheriting a hooked method still
// receives our replacement IMP, but the original was recorded on its owner.
static IMP FindOriginal(Class cls, SEL sel) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        for (int i = 0; i < g_hookCount; i++) {
            if (g_hooks[i].cls == c && g_hooks[i].sel == sel && g_hooks[i].imp) {
                return g_hooks[i].imp;
            }
        }
    }
    return NULL;
}

// ---------------- Video hook ----------------
typedef void (*CaptureOutputIMP)(id self, SEL _cmd, id output, CMSampleBufferRef sb, id connection);
static IMP g_origVideoIMP = NULL;
static int g_hookCalls = 0;
static int g_videoReplaced = 0;

static BOOL IsVideoOutput(id output) {
    if (output == nil) return NO;
    Class videoCls = [AVCaptureVideoDataOutput class];
    if (videoCls && [output isKindOfClass:videoCls]) return YES;
    const char *name = object_getClassName(output);
    if (name && strstr(name, "AVCaptureVideoDataOutput") != NULL) return YES;
    return NO;
}

static void V28CaptureOutput(id self, SEL _cmd, id output, CMSampleBufferRef sampleBuffer, id connection) {
    g_hookCalls++;
    if (IsVideoOutput(output) && sampleBuffer && ShouldInjectOBS()) {
        VideoPipeline *pipe = [VideoPipeline sharedPipeline];
        CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (pb && [pipe copyLatestFrameIntoPixelBuffer:pb]) g_videoReplaced++;
        if (g_videoReplaced <= 5 || g_videoReplaced % 150 == 0) {
            V28HookLog("HOOK call=%d inplaced=%d decoded=%d state=%d useOBS=%d\n",
                       g_hookCalls, g_videoReplaced, [pipe decodedFrameCount],
                       [pipe rtspState], ShouldInjectOBS());
        }
    }
    if (g_origVideoIMP) {
        ((CaptureOutputIMP)g_origVideoIMP)(self, _cmd, output, sampleBuffer, connection);
    }
}

// ---------------- Audio hook ----------------
// v24 type encoding: v64@0:8^v16I24i28q32I40I44^v48^v56
typedef void (*PullMicIMP)(id self, SEL _cmd, void *buf, uint32_t size,
                           int rate, int64_t ts, uint32_t ch, uint32_t frames,
                           void *p7, void *p8);

static void V33PullMic(id self, SEL _cmd, void *buf, uint32_t size,
                       int rate, int64_t ts, uint32_t ch, uint32_t frames,
                       void *p7, void *p8) {
    static int callN = 0;
    IMP orig = FindOriginal(object_getClass(self), _cmd);
    if (orig) ((PullMicIMP)orig)(self, _cmd, buf, size, rate, ts, ch, frames, p7, p8);

    if (ShouldInjectOBS() && buf && size > 0) {
        AudioPipeline *ap = [AudioPipeline sharedPipeline];
        int got = [ap pullPCMInto:buf maxBytes:(int)size];
        if (got < (int)size) memset((uint8_t *)buf + got, 0, (size_t)size - (size_t)got);
        if (++callN <= 5 || callN % 300 == 0) {
            V28HookLog("PULLMIC call=%d INJECT size=%u rate=%d ch=%u frames=%u got=%d aF=%d aP=%d ts=%llu\n",
                       callN, size, rate, ch, frames, got,
                       [ap decodedAudioFrames], [ap audioRTSPackets],
                       (unsigned long long)[ap lastAudioRTPTS]);
        }
    } else if (++callN <= 5 || callN % 500 == 0) {
        V28HookLog("PULLMIC call=%d PASS(real mic) size=%u rate=%d ch=%u useOBS=%d\n",
                   callN, size, rate, ch, ShouldInjectOBS());
    }
}

// ---------------- Mode setter hooks (per-class original IMP) ----------------
typedef void (*BoolSetterIMP)(id self, SEL _cmd, BOOL v);

static void HookedNet(id self, SEL _cmd, BOOL v) {
    if (v) g_useOBS = 1; else g_useOBS = 0;
    V28HookLog("MODE network=%d -> useOBS=%d force=%d\n", v, g_useOBS, g_forceMode);
    IMP orig = FindOriginal(object_getClass(self), _cmd);
    if (orig) ((BoolSetterIMP)orig)(self, _cmd, v);
}
static void HookedAlbum(id self, SEL _cmd, BOOL v) {
    if (v) g_useOBS = 1;
    V28HookLog("MODE album=%d -> useOBS=%d\n", v, g_useOBS);
    IMP orig = FindOriginal(object_getClass(self), _cmd);
    if (orig) ((BoolSetterIMP)orig)(self, _cmd, v);
}
static void HookedRealCam(id self, SEL _cmd, BOOL v) {
    if (v) g_useOBS = 0;
    V28HookLog("MODE realcam=%d -> useOBS=%d\n", v, g_useOBS);
    IMP orig = FindOriginal(object_getClass(self), _cmd);
    if (orig) ((BoolSetterIMP)orig)(self, _cmd, v);
}

// ---------------- Install helpers ----------------
static int ImageLoaded(const char *needle) {
    if (!needle) return 0;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, needle)) return 1;
    }
    return 0;
}

// Hook every class that OWNS an implementation of `sel`, recording each
// original IMP together with (class, selector). No shared single original.
static int HookAllForSEL(SEL sel, IMP newImp) {
    int hooked = 0;
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return 0;
    Class *list = (Class *)calloc((size_t)n, sizeof(Class));
    objc_getClassList(list, n);
    for (int i = 0; i < n; i++) {
        Class cls = list[i];
        const char *nm = class_getName(cls);
        if (nm && strncmp(nm, "NSKVONotifying_", 15) == 0) continue;
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) continue;
        IMP orig = method_getImplementation(m);
        if (!orig || orig == newImp) continue;
        // Skip classes that merely inherit the method (not owners).
        Class sup = class_getSuperclass(cls);
        if (sup) {
            Method sm = class_getInstanceMethod(sup, sel);
            if (sm && method_getImplementation(sm) == orig) continue;
        }
        if (g_hookCount < MAX_HOOK) {
            g_hooks[g_hookCount].cls = cls;
            g_hooks[g_hookCount].sel = sel;
            g_hooks[g_hookCount].imp = orig;
            g_hookCount++;
        }
        const char *type = method_getTypeEncoding(m);
        IMP replaced = class_replaceMethod(cls, sel, newImp, type ? type : "v@:");
        if (replaced == orig) hooked++;
    }
    free(list);
    return hooked;
}

static void InstallHooks(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    g_forceMode = ReadForceMode();
    V28HookLog("=== v34 install begin forceMode=%d ===\n", g_forceMode);

    @try {
        // STEP 1: video hook
        Class vcls = objc_getClass("IESMMCaptureKit");
        if (vcls) {
            SEL sel = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
            Method m = class_getInstanceMethod(vcls, sel);
            if (m) {
                const char *type = method_getTypeEncoding(m);
                IMP orig = method_getImplementation(m);
                IMP rep = class_replaceMethod(vcls, sel, (IMP)V28CaptureOutput, type);
                if (rep && rep != (IMP)V28CaptureOutput) orig = rep;
                g_origVideoIMP = orig;
                V28HookLog("STEP1 VIDEO swizzle cls=%s orig=%p\n", class_getName(vcls), orig);
            } else V28HookLog("STEP1 VIDEO method missing\n");
        } else V28HookLog("STEP1 VIDEO IESMMCaptureKit not found\n");

        // STEP 2: audio hook on all pullMicAudio hosts
        SEL pullSel = sel_registerName("pullMicAudio:size:sampleRate:timeStamp:mNumberChannels:numberOfFrames:processedData:earMonitorData:");
        int ac = HookAllForSEL(pullSel, (IMP)V33PullMic);
        V28HookLog("STEP2 AUDIO hooks=%d map=%d\n", ac, g_hookCount);

        // STEP 3: mode setter hooks DISABLED in v34.
        // Global-swizzling generic names like setRealCameraEnabled: can match
        // UIKit/system classes with a different signature -> SIGSEGV at launch.
        // Mode is controlled by Documents/force_obs.txt instead:
        //   1 = OBS (default), 0 = real camera + real mic.
        V28HookLog("STEP3 MODE setters DISABLED (use force_obs.txt)\n");

        // STEP 4: shared RTSP pipeline (video+audio on one connection)
        NSString *url = @"rtsp://192.168.0.107:8555/live/obs";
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
                    if (s.length > 8 && [s hasPrefix:@"rtsp://"]) url = s;
                }
                fclose(fp);
            }
        }
        V28HookLog("STEP4 RTSP url=%s\n", url.UTF8String);
        [[VideoPipeline sharedPipeline] startWithURL:url];
        V28HookLog("STEP4 pipeline started OK\n");
    }
    @catch (NSException *e) {
        V28HookLog("EXCEPTION in InstallHooks: %s\n", [[e reason] UTF8String] ?: "?");
    }
}

static void *V28Thread(void *arg) {
    (void)arg;
    V28HookLog("=== v34 wait AwemeCore ===\n");
    int loaded = 0;
    for (int i = 0; i < 120; i++) {
        if (ImageLoaded("AwemeCore")) { loaded = 1; break; }
        usleep(250000);
    }
    V28HookLog("AwemeCoreLoaded=%d\n", loaded);
    usleep(800000);
    InstallHooks();
    return NULL;
}

%ctor {
    pthread_t t;
    if (pthread_create(&t, NULL, V28Thread, NULL) == 0) pthread_detach(t);
    else V28HookLog("THREAD_CREATE_FAILED\n");
}
