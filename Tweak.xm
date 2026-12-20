//
//  Tweak.xm
//  v41-complete - self-contained virtual camera + mic for Aweme (iOS 14.1).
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
#import "V41Core.h"
#import "PanelUI.h"
#import "VisualFX.h"
#import "PlatformAdapter.h"
#import "AudioDiag.h"

#define V41_LOG_PATH_MAX 1024

static void V41Log(const char *fmt, ...) {
    const char *home = getenv("HOME");
    char path[V41_LOG_PATH_MAX];
    // v42m: platform-specific log file so WeChat logs can never be confused
    // with Douyin's aweme_v41.txt (same sandbox filename previously hid this).
    const char *fn = (V41DetectPlatform() == V41PlatformWeChat) ? "wechat_v42.txt" : "aweme_v41.txt";
    if (home && home[0]) snprintf(path, sizeof(path), "%s/Documents/%s", home, fn);
    else snprintf(path, sizeof(path), "/tmp/%s", fn);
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

static void V41CaptureOutput(id self, SEL _cmd, id output,
                             CMSampleBufferRef sb, id connection) {
    g_hookCalls++;
    CMSampleBufferRef pass = sb;

    if (sb) {
        if (IsVideoOutput(output)) {
            if (V41ShouldInjectVideo()) {
                VideoPipeline *vp = [VideoPipeline sharedPipeline];
                CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
                if (pb && [vp copyLatestFrameIntoPixelBuffer:pb]) {
                    g_videoReplaced++;
                    // v41: apply panel visual effects IN PLACE on this buffer
                    // (mirror / rotate / luma noise / frame jitter). All are
                    // no-ops at their neutral values.
                    V41FXApplyPixel(pb, V41Rotate(), V41Mirror(),
                                    V41Noise(), V41Jitter(), (uint64_t)g_videoReplaced);
                    // Report the video clock position after a real in-place write.
                    [[AVSync shared] noteVideoPresented:[vp latestFrameRTPTS]];
                }
                if (g_videoReplaced <= 5 || g_videoReplaced % 150 == 0) {
                    V41Log("VIDEO call=%d inplaced=%d decoded=%d state=%d rot=%d mir=%d nz=%d jt=%d\n",
                           g_hookCalls, g_videoReplaced, [vp decodedFrameCount], [vp rtspState],
                           V41Rotate(), V41Mirror(), V41Noise(), V41Jitter());
                }
            }
        } else if (IsAudioOutput(output)) {
            // Central policy from AudioBus: real mic / OBS / OBS with echo guard.
            AudioBus *bus = [AudioBus shared];
            V41AudioPolicy policy = [bus policy];
            int got = 0;
            static int16_t pcm[8192];
            // v42p: keep the last good OBS block. A momentarily empty RTSP ring
            // must never fall through to the real mic (OBS/mic alternation was
            // audible as clicks in Douyin too).
            static uint8_t holdPCM[8192];
            static int holdBytes = 0;
            // v41: AudioBus registers every live delegate (real multi-delegate
            // visibility). Injection stays on for every audio output — gating
            // by isLiveStreamDelegate is only a NAME HEURISTIC and would mute
            // real-stream audio on platforms whose delegate class name differs
            // (Douyin/WeChat/Kuaishou), so we never use it as a hard gate.
            // The live flag is logged for diagnostics only.
            [bus registerDelegate:self output:output];
            BOOL live = [bus isLiveStreamDelegate:self];
            BOOL shouldReplace = (policy == V41AudioPolicyOBS ||
                                  policy == V41AudioPolicyOBSNoEcho);
            // v42q: 内录关 (OBS source but inner-record OFF) => live stream
            // SILENT. Match the original sample count so timing stays intact;
            // never fall through to the real mic (that leaks room audio).
            if (shouldReplace && V41ShouldMuteLive()) {
                CMItemCount nSamples = CMSampleBufferGetNumSamples(sb);
                int bytes = (int)nSamples * 4;                 // s16 stereo
                if (bytes > (int)sizeof(pcm)) bytes = (int)sizeof(pcm);
                if (bytes < 4) bytes = 4096;                   // sane fallback
                memset(pcm, 0, (size_t)bytes);
                CMSampleBufferRef silentSB = MakeAudioSampleBuffer(sb, pcm, bytes, 2, 48000);
                if (silentSB) { pass = silentSB; g_audioReplaced++; }
            } else if (shouldReplace) {
                float guard = (policy == V41AudioPolicyOBSNoEcho) ? [bus echoGuardGain] : 1.0f;
                got = [[AudioPipeline sharedPipeline] pullPCMInto:pcm maxBytes:(int)sizeof(pcm)
                                                          abnoise:V41Abnoise()
                                                   echoGuardGain:guard];
            }
            if (got > 0 && shouldReplace && !V41ShouldMuteLive()) {
                if (got > (int)sizeof(pcm)) got = (int)sizeof(pcm);
                memcpy(holdPCM, pcm, (size_t)got);
                holdBytes = got;
            } else if (got <= 0 && shouldReplace && !V41ShouldMuteLive() && holdBytes >= 4) {
                memcpy(pcm, holdPCM, (size_t)holdBytes);   // loop last good OBS block
                got = holdBytes;
            }
            if (got > 0 && shouldReplace && !V41ShouldMuteLive()) {
                int bytes = got - (got % 4);  // whole stereo s16 frames
                CMSampleBufferRef audioSB = MakeAudioSampleBuffer(sb, pcm, bytes, 2, 48000);
                if (audioSB) { pass = audioSB; g_audioReplaced++; }
            }
            if (g_audioReplaced <= 5 || g_audioReplaced % 300 == 0 || g_hookCalls % 600 == 0) {
                V41Log("AUDIO call=%d replaced=%d got=%d policy=%d live=%d delegates=%d drift=%.1fms abn=%d\n",
                       g_hookCalls, g_audioReplaced, got, (int)policy, live,
                       [bus activeDelegateCount], [[AVSync shared] driftMilliseconds], V41Abnoise());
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
    // v42ar: Douyin rebuilds its audio capture pipeline at live-start and can
    // install a DIFFERENT AVCaptureAudioDataOutput delegate class than the one
    // seen at install time. The old one-shot flag (g_audioDelegateHooked) left
    // that new class unhooked => the live stream kept the REAL mic while video
    // (hooked separately on a private class) still showed OBS. Symptom: picture
    // OK, viewers hear room audio, switching background does not help.
    // Fix: hook EVERY delegate class. The orig==V41CaptureOutput test below is
    // the idempotent guard (a class already hooked, including one inheriting our
    // IMP from a superclass, is skipped — no double hook, no double RecordOriginal).
    if (!delegate) return;
    Class cls = [delegate class];
    if (!cls) return;
    SEL sel = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { V41Log("AUDIO delegate %s has no captureOutput\n", class_getName(cls)); return; }
    IMP orig = method_getImplementation(m);
    if (!orig || orig == (IMP)V41CaptureOutput) return;
    RecordOriginal(cls, sel, orig);
    method_setImplementation(m, (IMP)V41CaptureOutput);
    g_audioDelegateHooked++;   // count of hooked delegate classes (diagnostic only)
    V41Log("AUDIO delegate hooked class=%s orig=%p total=%d\n",
           class_getName(cls), orig, g_audioDelegateHooked);
}

static void HookedSetAudioDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    InstallCaptureOutputOnDelegate(delegate);
    if (g_origSetAudioDelegate)
        ((SetAudioDelegateIMP)g_origSetAudioDelegate)(self, _cmd, delegate, queue);
}

// ---------------- video delegate hook (non-Douyin platforms) ----------------
// Douyin uses the private IESMMCaptureKit class directly, but Kuaishou/WeChat/
// Xiaohongshu route video through the SYSTEM AVCaptureVideoDataOutput delegate.
// We hook setSampleBufferDelegate:queue: and install the same capture callback
// on whatever delegate object the app supplies (precise, no class enumeration).
static IMP g_origSetVideoDelegate = NULL;
static int g_videoDelegateHooked = 0;

static void InstallCaptureOutputOnVideoDelegate(id delegate) {
    if (!delegate || g_videoDelegateHooked) return;
    Class cls = [delegate class];
    if (!cls) return;
    SEL sel = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { V41Log("VIDEO delegate %s has no captureOutput\n", class_getName(cls)); return; }
    IMP orig = method_getImplementation(m);
    if (!orig || orig == (IMP)V41CaptureOutput) return;
    // Avoid clobbering the audio delegate's hook if the object is shared.
    FindOriginal(cls, sel);
    RecordOriginal(cls, sel, orig);
    method_setImplementation(m, (IMP)V41CaptureOutput);
    g_videoDelegateHooked = 1;
    V41Log("VIDEO delegate hooked class=%s orig=%p\n", class_getName(cls), orig);
}

static void HookedSetVideoDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    InstallCaptureOutputOnVideoDelegate(delegate);
    if (g_origSetVideoDelegate)
        ((SetAudioDelegateIMP)g_origSetVideoDelegate)(self, _cmd, delegate, queue);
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
    V41Platform plat = V41DetectPlatform();
    V41Log("=== v41 install begin platform=%s ===\n", V41PlatformName(plat));

    // v42ac: A/V correction is now UNCONDITIONALLY ON.
    // v42ab had a file opt-out (v24_pure_audio.txt="1") which the user's
    // v42ae: DEFAULT OFF (back to the clean v24 waveform). Data proof from
    // wechat_v42 (10).txt: applied=6568 with r3308/d3260 — thousands of
    // drop/repeat splices, NET ~48 frames (=0). The engine oscillates in the
    // +/-30ms jitter band; it never converges but creates the "ci-la" splice
    // noise viewers hear ("one moment on, one moment off"). v24, the known
    // clean build, never cut the PCM. Opt IN to correction only by writing
    // "2" to v24_pure_audio.txt (for A/B experiments), never by default.
    {
        // v42af: A/V alignment moved to the VIDEO side. The audio waveform is
        // NEVER cut (default) — this is the root cure for the "ci-la" splice
        // noise. Instead the picture is slowed by repeating a decoded frame
        // when it runs ahead of the sound. Both default on/pure are controlled
        // by one file: Documents/v24_pure_audio.txt
        //   (absent or anything else) = video-hold alignment ON, audio clean
        //   "1" = PURE: both off (fixed small gap, no hold, no cut)
        //   "2" = legacy audio-side drop/repeat A/B experiment (not for live)
        BOOL pure = NO, audioAB = NO;
        NSString *pf = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/v24_pure_audio.txt"];
        NSString *ps = [NSString stringWithContentsOfFile:pf encoding:NSUTF8StringEncoding error:nil];
        ps = [ps stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([ps hasPrefix:@"1"]) pure = YES;
        if ([ps hasPrefix:@"2"]) audioAB = YES;
        [AVSync setCorrectionEnabled:audioAB];            // audio cut: OFF by default
        [AVSync setVideoAlignEnabled:(!pure && !audioAB)]; // video hold: ON by default
        // v42ak: automatic A/V alignment is ALWAYS available; its mode is
        // controlled solely by v42_video_delay_frames.txt (auto / 0..15 / off).
        // Deliberately NOT tied to the legacy v24_pure_audio.txt: a stale "1"
        // there used to silently disable alignment and confuse testing.
        [AVSync setAutoAlignEnabled:YES];
        // v42al: autoAlign is UNCONDITIONAL, so log the real value (1), not
        // (!pure && !audioAB) — the old line read autoAlign=0 in pure mode
        // while the controller was actually running. That lie misled log
        // diagnosis. The auto/manual switch lives only in
        // v42_video_delay_frames.txt and is logged as "AUTO"/"MANUAL" there.
        // v42aq: freeze-frame fallback — on RTSP reconnect / queue drain,
        // re-present the last good OBS frame instead of leaking the real
        // camera. Panel A/V slider (v42ap) and WeChat 1200ms default retained.
        V41Log("AUDIO MODE v45-autostop uiScan=1 autoStop=1 audioUnitAllPlatform=1 multiAudioDelegate=1 freeze-frame=1 autoAlign=1 videoHold=%d audioCut=%d (WeChat default 1200ms/13f) file=%s\n",
               (!pure && !audioAB) ? 1 : 0,
               audioAB ? 1 : 0, [pf UTF8String]);
    }
    @try {
        // STEP 1: video hook — platform-aware, always a PRECISE class lookup.
        const char *vclsName = V41VideoHookClassName(plat);
        Class vcls = objc_getClass(vclsName);
        if (plat == V41PlatformDouyin) {
            // Douyin private class receives the callback directly: swizzle it.
            if (vcls) {
                SEL sel = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
                Method m = class_getInstanceMethod(vcls, sel);
                if (m) {
                    const char *type = method_getTypeEncoding(m);
                    IMP orig = method_getImplementation(m);
                    IMP rep = class_replaceMethod(vcls, sel, (IMP)V41CaptureOutput, type);
                    if (rep && rep != (IMP)V41CaptureOutput) orig = rep;
                    RecordOriginal(vcls, sel, orig);
                    V41Log("STEP1 VIDEO swizzle cls=%s orig=%p\n", class_getName(vcls), orig);
                } else V41Log("STEP1 VIDEO method missing\n");
            } else V41Log("STEP1 VIDEO IESMMCaptureKit not found\n");
        } else {
            // Kuaishou/WeChat/XHS/unknown: hook the system output's delegate
            // setter so we can install our callback on the app-supplied delegate.
            if (vcls) {
                SEL asel = sel_registerName("setSampleBufferDelegate:queue:");
                Method am = class_getInstanceMethod(vcls, asel);
                if (am) {
                    const char *atype = method_getTypeEncoding(am);
                    IMP aorig = method_getImplementation(am);
                    IMP arep = class_replaceMethod(vcls, asel, (IMP)HookedSetVideoDelegate, atype);
                    if (arep && arep != (IMP)HookedSetVideoDelegate) aorig = arep;
                    g_origSetVideoDelegate = aorig;
                    V41Log("STEP1 VIDEO delegate-setter hooked cls=%s orig=%p\n",
                           class_getName(vcls), aorig);
                } else V41Log("STEP1 VIDEO delegate-setter method missing\n");
            } else V41Log("STEP1 VIDEO class %s not found\n", vclsName);
        }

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
                V41Log("STEP2 AUDIO setDelegate hooked cls=%s orig=%p\n", class_getName(acls), aorig);
            } else V41Log("STEP2 AUDIO setDelegate method missing\n");
        } else V41Log("STEP2 AUDIO AVCaptureAudioDataOutput not found\n");

        // STEP 3: self-drawn floating panel (pure UIKit). Installing first
        // loads the saved source/inner-record state before the session starts.
        [PanelUI install];
        V41Log("STEP3 panel install dispatched source=%d inner=%d\n",
               V41Source(), V41InnerRecord());

        // STEP 4: shared source session (RTSP network or USB MPEG-TS listen).
        [[V41Core shared] start];
        V41Log("STEP4 session started url=%s\n", [[[V41Core shared] resolveURL] UTF8String]);

        // STEP 5 (v42as): AudioUnitRender bus=1 injection. WeChat proved this is
        // the live mic path (RemoteIO), and the AVCaptureAudioDataOutput delegate
        // hook NEVER fires on Douyin either (v42ar log: AUDIO delegate hooked=0,
        // AUDIO call=0 across 3 logs, while VIDEO call=24896). So Douyin live
        // audio also bypasses AVCaptureAudioDataOutput -> route it through the
        // SAME verified AudioUnit path. Gate (V41ShouldInjectAudio/MuteLive) is
        // panel-state based, NOT platform based, so both platforms are safe.
        // Diag log is platform-split (aweme_v41 / wechat_v42) so they stay separate.
        V41AudioDiagInstall();
        V41Log("STEP5 audio diag installed (platform=%s, all-platform AudioUnit injection)\n",
               V41PlatformName(plat));
    } @catch (NSException *e) {
        V41Log("EXCEPTION in InstallHooks: %s\n", [[e reason] UTF8String] ?: "?");
    }
}

static void *V41Thread(void *arg) {
    (void)arg;
    V41Platform plat = V41DetectPlatform();
    const char *needle = V41WaitImageNeedle(plat);
    V41Log("=== v41 detect platform=%s wait='%s' ===\n", V41PlatformName(plat), needle);
    int loaded = 0;
    if (needle && needle[0]) {
        for (int i = 0; i < 120; i++) {
            if (ImageLoaded(needle)) { loaded = 1; break; }
            usleep(250000);
        }
    } else {
        loaded = 1;  // unknown app: install after a fixed delay
    }
    V41Log("HostImageLoaded=%d\n", loaded);
    usleep(800000);
    InstallHooks();
    return NULL;
}

%ctor {
    pthread_t t;
    if (pthread_create(&t, NULL, V41Thread, NULL) == 0) pthread_detach(t);
    else V41Log("THREAD_CREATE_FAILED\n");
}
