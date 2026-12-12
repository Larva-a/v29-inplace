//
//  Tweak.xm
//  v35 unified - ONE RTSP stream, ONE clock, audio+video+mode switching.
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

// ---------------- captureOutput hook (video in-place + audio replace) ----------------
typedef void (*CaptureOutputIMP)(id self, SEL _cmd, id output, CMSampleBufferRef sb, id connection);
static IMP g_origVideoIMP = NULL;
static int g_hookCalls = 0;
static int g_videoReplaced = 0;
static int g_audioReplaced = 0;

static BOOL IsVideoOutput(id output) {
    if (output == nil) return NO;
    Class videoCls = [AVCaptureVideoDataOutput class];
    if (videoCls && [output isKindOfClass:videoCls]) return YES;
    const char *name = object_getClassName(output);
    if (name && strstr(name, "AVCaptureVideoDataOutput") != NULL) return YES;
    return NO;
}

static BOOL IsAudioOutput(id output) {
    if (output == nil) return NO;
    Class audioCls = [AVCaptureAudioDataOutput class];
    if (audioCls && [output isKindOfClass:audioCls]) return YES;
    const char *name = object_getClassName(output);
    if (name && strstr(name, "AVCaptureAudioDataOutput") != NULL) return YES;
    return NO;
}

// Build an audio CMSampleBuffer from interleaved s16 PCM, reusing the original
// buffer's format description and timing so A/V clock stays aligned.
static CMSampleBufferRef MakeAudioSampleBuffer(CMSampleBufferRef orig,
                                               const void *pcm, int bytes,
                                               int channels, double rate) {
    if (!orig || !pcm || bytes <= 0) return NULL;

    // Build our OWN s16 interleaved format description (do not trust the mic
    // buffer's format — it may be float32 or mono). This matches the v24
    // approach: s16 interleaved, rate/ch from the source.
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

    // Keep the original mic buffer's timing so audio stays on the same capture
    // clock as video (both follow Douyin's sample-buffer timeline -> in sync).
    if (sbuf) {
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(orig);
        CMTime dts = CMSampleBufferGetDecodeTimeStamp(orig);
        CMTime dur = CMSampleBufferGetDuration(orig);
        if (CMTIME_IS_INVALID(dur) && numSamples > 0 && rate > 0) {
            dur = CMTimeMakeWithSeconds((double)numSamples / rate, 1000000);
        }
        CMSampleTimingInfo ti;
        ti.duration = dur;
        ti.presentationTimeStamp = pts;
        ti.decodeTimeStamp = dts;
        CMSampleBufferRef timed = NULL;
        if (CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, sbuf, 1, &ti, &timed) == noErr) {
            CFRelease(sbuf);
            sbuf = timed;
        }
    }
    return sbuf;
}

static void V28CaptureOutput(id self, SEL _cmd, id output, CMSampleBufferRef sampleBuffer, id connection) {
    g_hookCalls++;
    CMSampleBufferRef pass = sampleBuffer;  // may be replaced with OBS audio

    if (sampleBuffer && ShouldInjectOBS()) {
        if (IsVideoOutput(output)) {
            VideoPipeline *pipe = [VideoPipeline sharedPipeline];
            CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
            if (pb && [pipe copyLatestFrameIntoPixelBuffer:pb]) g_videoReplaced++;
            if (g_videoReplaced <= 5 || g_videoReplaced % 150 == 0) {
                V28HookLog("HOOK call=%d inplaced=%d decoded=%d state=%d useOBS=%d\n",
                           g_hookCalls, g_videoReplaced, [pipe decodedFrameCount],
                           [pipe rtspState], ShouldInjectOBS());
            }
        } else if (IsAudioOutput(output)) {
            // Replace mic sample buffer with OBS PCM decoded from the same RTSP stream.
            AudioPipeline *ap = [AudioPipeline sharedPipeline];
            static int16_t pcm[8192];  // up to 2048 stereo frames per callback
            int got = [ap pullPCMInto:pcm maxBytes:(int)sizeof(pcm)];
            if (got > 0) {
                int bytes = got - (got % 4);  // whole stereo s16 frames
                CMSampleBufferRef sb = MakeAudioSampleBuffer(sampleBuffer, pcm, bytes, 2, 48000);
                if (sb) { pass = sb; g_audioReplaced++; }
            }
            if (g_audioReplaced <= 5 || g_audioReplaced % 300 == 0) {
                V28HookLog("AUDIOHOOK call=%d replaced=%d got=%d aF=%d aP=%d\n",
                           g_hookCalls, g_audioReplaced, got,
                           [ap decodedAudioFrames], [ap audioRTSPackets]);
            }
        }
    }

    // Find the correct original IMP for this receiver's class (video kit or
    // audio delegate). Fall back to the video-kit original.
    IMP orig = FindOriginal([self class], _cmd);
    if (!orig && IsVideoOutput(output)) orig = g_origVideoIMP;
    if (orig) {
        ((CaptureOutputIMP)orig)(self, _cmd, output, pass, connection);
    }
    if (pass != sampleBuffer && pass) CFRelease(pass);
}

// ---------------- Audio delegate hook ----------------
// v37: v24's real audio path is AVCaptureAudioDataOutput + its sampleBuffer
// delegate's captureOutput:didOutputSampleBuffer:fromConnection:. The old
// pullMicAudio hook never fired (0 callbacks). We hook setSampleBufferDelegate
// on AVCaptureAudioDataOutput; when the app sets its audio delegate we install
// V28CaptureOutput on that delegate's class, which replaces mic buffers with
// OBS PCM (see the audio branch in V28CaptureOutput).

typedef void (*SetAudioDelegateIMP)(id self, SEL _cmd, id delegate, dispatch_queue_t queue);
static IMP g_origSetAudioDelegate = NULL;
static int g_audioDelegateHooked = 0;

static void InstallCaptureOutputOnDelegate(id delegate) {
    if (!delegate || g_audioDelegateHooked) return;
    Class cls = [delegate class];
    if (!cls) return;
    SEL sel = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { V28HookLog("AUDIO delegate %s has no captureOutput (may be inherited)\n", class_getName(cls)); return; }
    IMP orig = method_getImplementation(m);
    if (!orig || orig == (IMP)V28CaptureOutput) return;
    if (g_hookCount < MAX_HOOK) {
        g_hooks[g_hookCount].cls = cls;
        g_hooks[g_hookCount].sel = sel;
        g_hooks[g_hookCount].imp = orig;
        g_hookCount++;
    }
    const char *type = method_getTypeEncoding(m);
    method_setImplementation(m, (IMP)V28CaptureOutput);
    g_audioDelegateHooked = 1;
    V28HookLog("AUDIO delegate hooked class=%s orig=%p\n", class_getName(cls), orig);
}

static void HookedSetAudioDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    InstallCaptureOutputOnDelegate(delegate);
    if (g_origSetAudioDelegate) {
        ((SetAudioDelegateIMP)g_origSetAudioDelegate)(self, _cmd, delegate, queue);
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

// NEVER enumerate the whole class list — that crashed at launch (v34).
// All hooks use precise objc_getClass() lookups only.
static void InstallHooks(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    g_forceMode = ReadForceMode();
    V28HookLog("=== v37 install begin forceMode=%d ===\n", g_forceMode);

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

        // STEP 2: audio delegate hook. Hook AVCaptureAudioDataOutput's
        // setSampleBufferDelegate:queue: so when the app installs its audio
        // delegate we can swizzle that delegate's captureOutput. Precise class
        // lookup only (no global traversal -> no launch crash).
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
                V28HookLog("STEP2 AUDIO setDelegate hooked cls=%s orig=%p\n", class_getName(acls), aorig);
            } else V28HookLog("STEP2 AUDIO setDelegate method missing\n");
        } else V28HookLog("STEP2 AUDIO AVCaptureAudioDataOutput not found\n");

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
    V28HookLog("=== v37 wait AwemeCore ===\n");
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
