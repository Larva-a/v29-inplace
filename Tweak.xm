//
//  Tweak.xm
//  v40-complete - self-contained virtual camera + mic for Aweme (iOS 14.1).
//
//  Everything in this dylib is our own implementation. No third-party runtime,
//  no license server, no global class enumeration. Design rules inherited from
//  the v33/v34 crash post-mortems:
//    * precise objc_getClass() lookups only (never objc_getClassList)
//    * each (class,selector) records its OWN original IMP; lookup walks super
//    * every install step is @try-guarded and logged
//    * picture source and audio source are INDEPENDENT
//      picture: mode buttons (OBS vs real camera)
//      audio:   inner-record switch (OBS PCM vs real mic)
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
#import "AVSync.h"
#import "AudioBus.h"
#import "V40Core.h"
#import "PanelUI.h"

#define V40_LOG_PATH_MAX 1024

static void V40Log(const char *fmt, ...) {
    const char *home = getenv("HOME");
    char path[V40_LOG_PATH_MAX];
    if (home && home[0]) snprintf(path, sizeof(path), "%s/Documents/aweme_v40.txt", home);
    else snprintf(path, sizeof(path), "/tmp/aweme_v40.txt");
    FILE *fp = fopen(path, "a");
    if (!fp) return;
    va_list ap; va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fclose(fp);
}

// ---------------- Original IMP map (per class+selector) ----------------
typedef struct { Class cls; SEL sel; IMP imp; } HookEntry;
#define MAX_HOOK 96
static HookEntry g_hooks[MAX_HOOK];
static int g_hookCount = 0;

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

static void RecordOriginal(Class cls, SEL sel, IMP imp) {
    if (!imp || g_hookCount >= MAX_HOOK) return;
    g_hooks[g_hookCount].cls = cls;
    g_hooks[g_hookCount].sel = sel;
    g_hooks[g_hookCount].imp = imp;
    g_hookCount++;
}

// ---------------- output classification ----------------
static BOOL IsVideoOutput(id output) {
    if (output == nil) return NO;
    Class vc = [AVCaptureVideoDataOutput class];
    if (vc && [output isKindOfClass:vc]) return YES;
    const char *n = object_getClassName(output);
    return n && strstr(n, "AVCaptureVideoDataOutput") != NULL;
}
static BOOL IsAudioOutput(id output) {
    if (output == nil) return NO;
    Class ac = [AVCaptureAudioDataOutput class];
    if (ac && [output isKindOfClass:ac]) return YES;
    const char *n = object_getClassName(output);
    return n && strstr(n, "AVCaptureAudioDataOutput") != NULL;
}

// ---------------- audio sample buffer builder ----------------
// Own s16 interleaved format; copy the original mic timing so the injected
// buffer rides the app's native capture clock (this is what keeps A/V in sync).
static CMSampleBufferRef MakeAudioSampleBuffer(CMSampleBufferRef orig,
                                               const void *pcm, int bytes,
                                               int channels, double rate) {
    if (!orig || !pcm || bytes <= 0) return NULL;
    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = rate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = (UInt32)(channels * 2);
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = (UInt32)(channels * 2);
    asbd.mChannelsPerFrame = (UInt32)channels;
    asbd.mBitsPerChannel = 16;

    CMFormatDescriptionRef fmt = NULL;
    OSStatus st = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, 0, NULL,
                                                  0, NULL, NULL, &fmt);
    if (st != noErr || !fmt) return NULL;

    size_t ablsz = offsetof(AudioBufferList, mBuffers[1]) + sizeof(AudioBuffer);
    AudioBufferList *abl = (AudioBufferList *)calloc(1, ablsz);
    abl->mNumberBuffers = 1;
    abl->mBuffers[0].mNumberChannels = (UInt32)channels;
    abl->mBuffers[0].mDataByteSize = (UInt32)bytes;
    abl->mBuffers[0].mData = (void *)pcm;

    CMItemCount numSamples = (CMItemCount)(bytes / (channels * 2));
    CMSampleBufferRef sbuf = NULL;
    st = CMSampleBufferCreate(kCFAllocatorDefault, NULL, false, NULL, NULL,
                              fmt, numSamples, 0, NULL, 0, NULL, &sbuf);
    CFRelease(fmt);
    if (st == noErr && sbuf) {
        st = CMSampleBufferSetDataBufferFromAudioBufferList(sbuf, kCFAllocatorDefault,
                                                            kCFAllocatorDefault, 0, abl);
        if (st != noErr) { CFRelease(sbuf); sbuf = NULL; }
    }
    free(abl);

    if (sbuf) {
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(orig);
        CMTime dts = CMSampleBufferGetDecodeTimeStamp(orig);
        CMTime dur = CMSampleBufferGetDuration(orig);
        if (CMTIME_IS_INVALID(dur) && numSamples > 0 && rate > 0)
            dur = CMTimeMakeWithSeconds((double)numSamples / rate, 1000000);
        CMSampleTimingInfo ti = { dur, pts, dts };
        CMSampleBufferRef timed = NULL;
        if (CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, sbuf, 1, &ti, &timed) == noErr) {
            CFRelease(sbuf); sbuf = timed;
        }
    }
    return sbuf;
}

// ---------------- counters ----------------
static int g_hookCalls = 0;
static int g_videoReplaced = 0;
static int g_audioReplaced = 0;

static void V40CaptureOutput(id self, SEL _cmd, id output,
                             CMSampleBufferRef sb, id connection) {
    g_hookCalls++;
    CMSampleBufferRef pass = sb;

    if (sb) {
        if (IsVideoOutput(output)) {
            if (V40ShouldInjectVideo()) {
                VideoPipeline *vp = [VideoPipeline sharedPipeline];
                CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
                if (pb && [vp copyLatestFrameIntoPixelBuffer:pb]) {
                    g_videoReplaced++;
                    // Report the video clock position after a real in-place write.
                    [[AVSync shared] noteVideoPresented:[vp latestFrameRTPTS]];
                }
                if (g_videoReplaced <= 5 || g_videoReplaced % 150 == 0) {
                    V40Log("VIDEO call=%d inplaced=%d decoded=%d state=%d\n",
                           g_hookCalls, g_videoReplaced, [vp decodedFrameCount], [vp rtspState]);
                }
            }
        } else if (IsAudioOutput(output)) {
            // Central policy from AudioBus: real mic / OBS / OBS with echo guard.
            AudioBus *bus = [AudioBus shared];
            V40AudioPolicy policy = [bus policy];
            int got = 0;
            static int16_t pcm[8192];
            if (policy == V40AudioPolicyOBS || policy == V40AudioPolicyOBSNoEcho) {
                got = [[AudioPipeline sharedPipeline] pullPCMInto:pcm maxBytes:(int)sizeof(pcm)];
            }
            if (got > 0) {
                int bytes = got - (got % 4);  // whole stereo s16 frames
                CMSampleBufferRef audioSB = MakeAudioSampleBuffer(sb, pcm, bytes, 2, 48000);
                if (audioSB) { pass = audioSB; g_audioReplaced++; }
            }
            [[AudioBus shared] registerDelegate:self output:output];
            if (g_audioReplaced <= 5 || g_audioReplaced % 300 == 0 || g_hookCalls % 600 == 0) {
                V40Log("AUDIO call=%d replaced=%d got=%d policy=%d delegates=%d drift=%.1fms\n",
                       g_hookCalls, g_audioReplaced, got, (int)policy,
                       [[AudioBus shared] activeDelegateCount], [[AVSync shared] driftMilliseconds]);
            }
        }
    }

    IMP orig = FindOriginal([self class], _cmd);
    if (orig) ((void (*)(id, SEL, id, CMSampleBufferRef, id))orig)(self, _cmd, output, pass, connection);
    if (pass != sb && pass) CFRelease(pass);
}

// ---------------- audio delegate hook ----------------
typedef void (*SetAudioDelegateIMP)(id self, SEL _cmd, id delegate, dispatch_queue_t queue);
static IMP g_origSetAudioDelegate = NULL;
static int g_audioDelegateHooked = 0;

static void InstallCaptureOutputOnDelegate(id delegate) {
    if (!delegate || g_audioDelegateHooked) return;
    Class cls = [delegate class];
    if (!cls) return;
    SEL sel = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { V40Log("AUDIO delegate %s has no captureOutput\n", class_getName(cls)); return; }
    IMP orig = method_getImplementation(m);
    if (!orig || orig == (IMP)V40CaptureOutput) return;
    RecordOriginal(cls, sel, orig);
    method_setImplementation(m, (IMP)V40CaptureOutput);
    g_audioDelegateHooked = 1;
    V40Log("AUDIO delegate hooked class=%s orig=%p\n", class_getName(cls), orig);
}

static void HookedSetAudioDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    InstallCaptureOutputOnDelegate(delegate);
    if (g_origSetAudioDelegate)
        ((SetAudioDelegateIMP)g_origSetAudioDelegate)(self, _cmd, delegate, queue);
}

// ---------------- install ----------------
static int ImageLoaded(const char *needle) {
    if (!needle) return 0;
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, needle)) return 1;
    }
    return 0;
}

static void InstallHooks(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    V40Log("=== v40 install begin ===\n");
    @try {
        // STEP 1: video hook (precise class lookup).
        Class vcls = objc_getClass("IESMMCaptureKit");
        if (vcls) {
            SEL sel = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
            Method m = class_getInstanceMethod(vcls, sel);
            if (m) {
                const char *type = method_getTypeEncoding(m);
                IMP orig = method_getImplementation(m);
                IMP rep = class_replaceMethod(vcls, sel, (IMP)V40CaptureOutput, type);
                if (rep && rep != (IMP)V40CaptureOutput) orig = rep;
                RecordOriginal(vcls, sel, orig);
                V40Log("STEP1 VIDEO swizzle cls=%s orig=%p\n", class_getName(vcls), orig);
            } else V40Log("STEP1 VIDEO method missing\n");
        } else V40Log("STEP1 VIDEO IESMMCaptureKit not found\n");

        // STEP 2: audio delegate hook.
        Class acls = objc_getClass("AVCaptureAudioDataOutput");
        if (acls) {
            SEL asel = sel_registerName("setSampleBufferDelegate:queue:");
            Method am = class_getInstanceMethod(acls, asel);
            if (am) {
                const char *atype = method_getTypeEncoding(am);
                IMP aorig = method_getImplementation(am);
                IMP arep = class_replaceMethod(acls, asel, (IMP)HookedSetAudioDelegate, atype);
                if (arep && arep != (IMP)HookedSetAudioDelegate) aorig = arep;
                g_origSetAudioDelegate = aorig;
                V40Log("STEP2 AUDIO setDelegate hooked cls=%s orig=%p\n", class_getName(acls), aorig);
            } else V40Log("STEP2 AUDIO setDelegate method missing\n");
        } else V40Log("STEP2 AUDIO AVCaptureAudioDataOutput not found\n");

        // STEP 3: shared RTSP session (video ch0 + audio ch2, one connection).
        [[V40Core shared] start];
        V40Log("STEP3 session started url=%s\n", [[[V40Core shared] resolveURL] UTF8String]);

        // STEP 4: self-drawn floating panel (pure UIKit).
        [PanelUI install];
        V40Log("STEP4 panel install dispatched\n");
    } @catch (NSException *e) {
        V40Log("EXCEPTION in InstallHooks: %s\n", [[e reason] UTF8String] ?: "?");
    }
}

static void *V40Thread(void *arg) {
    (void)arg;
    V40Log("=== v40 wait AwemeCore ===\n");
    int loaded = 0;
    for (int i = 0; i < 120; i++) {
        if (ImageLoaded("AwemeCore")) { loaded = 1; break; }
        usleep(250000);
    }
    V40Log("AwemeCoreLoaded=%d\n", loaded);
    usleep(800000);
    InstallHooks();
    return NULL;
}

%ctor {
    pthread_t t;
    if (pthread_create(&t, NULL, V40Thread, NULL) == 0) pthread_detach(t);
    else V40Log("THREAD_CREATE_FAILED\n");
}
