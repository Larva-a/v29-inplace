//
//  AudioDiag.m
//  WeChat audio-path diagnostic (v42n) — LOG ONLY, never alters audio data.
//
//  Problem: on WeChat, AUDIO call=0 (AVCaptureAudioDataOutput never receives a
//  delegate), so our mic injection never fires and viewers hear the real mic.
//  Which API does WeChat Channels actually use for mic capture? Candidates:
//    * AudioUnit / RemoteIO  -> every render goes through AudioUnitRender()
//    * AVAudioEngine tap     -> installTapOnBus:bufferSize:format:block:
//    * AVAudioRecorder       -> initWithURL:settings:error:
//    * WebRTC / TRTC         -> ultimately also drive RemoteIO
//
//  We observe all of them by rebinding the C symbol AudioUnitRender (fishhook
//  style, editing only __la/__nl_symbol_ptr data pages — NO code patching, NO
//  new dylib dependency) plus a few Objective-C method probes. Every hook just
//  records a counter and forwards to the original implementation unchanged.
//
//  Installed ONLY when platform == WeChat. Douyin is behaviourally untouched.
//

#import "AudioDiag.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <sys/mman.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// ---------------------------------------------------------------------------
// log (shares the WeChat log file with Tweak.xm)
// ---------------------------------------------------------------------------
static void DiagLog(const char *fmt, ...) {
    const char *home = getenv("HOME");
    char path[1024];
    if (home && home[0]) snprintf(path, sizeof(path), "%s/Documents/wechat_v42.txt", home);
    else snprintf(path, sizeof(path), "/tmp/wechat_v42.txt");
    FILE *fp = fopen(path, "a");
    if (!fp) return;
    va_list ap; va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fclose(fp);
}

// ---------------------------------------------------------------------------
// counters
// ---------------------------------------------------------------------------
static volatile int g_auRenderCalls   = 0;
static volatile int g_auRenderBusIn   = 0;   // bus==1 (RemoteIO microphone input)
static volatile int g_auRenderBusOut  = 0;   // bus==0 (RemoteIO speaker output)
static volatile int g_engineTapCalls  = 0;
static volatile int g_recorderCalls   = 0;
static volatile int g_setCatCalls     = 0;
static volatile int g_installed       = 0;

// ---------------------------------------------------------------------------
// fishhook-style C symbol rebinding (data-page pointer swap, arm64)
// ---------------------------------------------------------------------------
struct ad_rebinding {
    const char *name;      // without leading underscore
    void *replacement;
    void **replaced;       // receives ORIGINAL function pointer
};

static uintptr_t ADSlideForHeader(const struct mach_header *header) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        if (_dyld_get_image_header(i) == header)
            return (uintptr_t)_dyld_get_image_vmaddr_slide(i);
    }
    return 0;
}

static void ADMakeWritable(void *addr, size_t len) {
    long ps = sysconf(_SC_PAGESIZE);
    if (ps <= 0) ps = 4096;
    uintptr_t start = ((uintptr_t)addr) & ~((uintptr_t)ps - 1);
    uintptr_t end   = (((uintptr_t)addr + len + ps - 1) & ~((uintptr_t)ps - 1));
    mprotect((void *)start, (size_t)(end - start), PROT_READ | PROT_WRITE);
}

static void ADRebindImage(struct ad_rebinding *rbs, size_t rbCount,
                          const struct mach_header *header, uintptr_t slide) {
    if (!header) return;
    struct segment_command_64 *linkedit = NULL;
    struct symtab_command    *symtab    = NULL;
    struct dysymtab_command  *dysymtab  = NULL;

    uintptr_t cur = (uintptr_t)header + sizeof(struct mach_header_64);
    for (int i = 0; i < header->ncmds; i++) {
        struct load_command *lc = (struct load_command *)cur;
        if (lc->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__LINKEDIT") == 0) linkedit = seg;
        } else if (lc->cmd == LC_SYMTAB) {
            symtab = (struct symtab_command *)lc;
        } else if (lc->cmd == LC_DYSYMTAB) {
            dysymtab = (struct dysymtab_command *)lc;
        }
        cur += lc->cmdsize;
    }
    if (!linkedit || !symtab || !dysymtab) return;

    uintptr_t linkeditBase = slide + linkedit->vmaddr - linkedit->fileoff;
    struct nlist_64 *symbols = (struct nlist_64 *)(linkeditBase + symtab->symoff);
    char *strtab = (char *)(linkeditBase + symtab->stroff);
    uint32_t *indirect = (uint32_t *)(linkeditBase + dysymtab->indirectsymoff);

    cur = (uintptr_t)header + sizeof(struct mach_header_64);
    for (int i = 0; i < header->ncmds; i++) {
        struct load_command *lc = (struct load_command *)cur;
        if (lc->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)lc;
            uintptr_t sectCur = (uintptr_t)seg + sizeof(struct segment_command_64);
            for (int j = 0; j < seg->nsects; j++) {
                struct section_64 *sect = (struct section_64 *)sectCur;
                sectCur += sizeof(struct section_64);
                uint32_t type = sect->flags & SECTION_TYPE;
                if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS)
                    continue;
                uint32_t startIndex = sect->reserved1;
                uintptr_t pointers = slide + sect->addr;
                size_t count = sect->size / sizeof(uintptr_t);
                for (size_t k = 0; k < count; k++) {
                    uint32_t symIndex = indirect[startIndex + k];
                    if (symIndex == INDIRECT_SYMBOL_ABS ||
                        symIndex == INDIRECT_SYMBOL_LOCAL ||
                        symIndex == (INDIRECT_SYMBOL_LOCAL | (uint32_t)INDIRECT_SYMBOL_ABS))
                        continue;
                    const char *symName = strtab + symbols[symIndex].n_un.n_strx;
                    if (!symName || !symName[0]) continue;
                    const char *bare = (symName[0] == '_') ? symName + 1 : symName;
                    for (size_t r = 0; r < rbCount; r++) {
                        if (strcmp(bare, rbs[r].name) != 0) continue;
                        void **slot = (void **)(pointers + k * sizeof(uintptr_t));
                        ADMakeWritable(slot, sizeof(uintptr_t));
                        if (rbs[r].replaced && !*rbs[r].replaced) *rbs[r].replaced = *slot;
                        *slot = rbs[r].replacement;
                    }
                }
            }
        }
        cur += lc->cmdsize;
    }
}

// ---------------------------------------------------------------------------
// AudioUnitRender hook (ABI-compatible with OSStatus AudioUnitRender(...))
// ---------------------------------------------------------------------------
typedef int (*AURenderFn)(void *au, void *flags, const void *ts,
                          unsigned int bus, unsigned int frames, void *ioData);
static void *g_origAURender = NULL;

static int HookedAudioUnitRender(void *au, void *flags, const void *ts,
                                 unsigned int bus, unsigned int frames, void *ioData) {
    int n = ++g_auRenderCalls;
    if (bus == 1) g_auRenderBusIn++;
    else if (bus == 0) g_auRenderBusOut++;
    if (n <= 6 || n % 2000 == 0)
        DiagLog("[DIAG] AURender call=%d bus=%u frames=%u\n", n, bus, frames);
    if (g_origAURender)
        return ((AURenderFn)g_origAURender)(au, flags, ts, bus, frames, ioData);
    return -1;
}

// ---------------------------------------------------------------------------
// Objective-C probes
// ---------------------------------------------------------------------------
static IMP g_origInstallTap = NULL;
static void HookedInstallTap(id self, SEL _cmd, unsigned long bus, unsigned int bufSize,
                             id format, id block) {
    int n = ++g_engineTapCalls;
    DiagLog("[DIAG] AVAudioEngine installTap bus=%lu buf=%u cls=%s n=%d\n",
            bus, bufSize, object_getClassName(self), n);
    if (g_origInstallTap)
        ((void (*)(id, SEL, unsigned long, unsigned int, id, id))g_origInstallTap)(
            self, _cmd, bus, bufSize, format, block);
}

static IMP g_origSetCatMode = NULL;
static BOOL HookedSetCategoryMode(id self, SEL _cmd, id cat, id mode,
                                  unsigned long opts, void *err) {
    int n = ++g_setCatCalls;
    const char *cs = (cat && [cat isKindOfClass:[NSString class]]) ? [cat UTF8String] : "?";
    const char *ms = (mode && [mode isKindOfClass:[NSString class]]) ? [mode UTF8String] : "?";
    DiagLog("[DIAG] Session setCategory=%s mode=%s opts=%lu n=%d\n", cs, ms, opts, n);
    if (g_origSetCatMode)
        return ((BOOL (*)(id, SEL, id, id, unsigned long, void *))g_origSetCatMode)(
            self, _cmd, cat, mode, opts, err);
    return YES;
}

static IMP g_origSetCategory = NULL;
static BOOL HookedSetCategory(id self, SEL _cmd, id cat, void *err) {
    int n = ++g_setCatCalls;
    const char *cs = (cat && [cat isKindOfClass:[NSString class]]) ? [cat UTF8String] : "?";
    DiagLog("[DIAG] Session setCategory=%s n=%d\n", cs, n);
    if (g_origSetCategory)
        return ((BOOL (*)(id, SEL, id, void *))g_origSetCategory)(self, _cmd, cat, err);
    return YES;
}

static IMP g_origRecInit = NULL;
static id HookedRecInit(id self, SEL _cmd, id url, id settings, void *err) {
    int n = ++g_recorderCalls;
    DiagLog("[DIAG] AVAudioRecorder init n=%d\n", n);
    if (g_origRecInit)
        return ((id (*)(id, SEL, id, id, void *))g_origRecInit)(self, _cmd, url, settings, err);
    return nil;
}

static void ADHookMethod(Class cls, const char *selName, IMP replacement, IMP *origOut) {
    if (!cls) return;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);   // resolves along the superclass chain
    if (!orig || orig == replacement) return;
    // NOTE: class_replaceMethod returns NULL when the method is INHERITED (it
    // installs a new slot on cls) — that is NOT a failure. Record orig
    // unconditionally from method_getImplementation so forwarding always works.
    class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(m));
    if (origOut) *origOut = orig;
    DiagLog("[DIAG] objc hook %s on %s orig=%p\n", selName, class_getName(cls), orig);
}

// ---------------------------------------------------------------------------
// image audit: which audio frameworks / engines are loaded in WeChat
// ---------------------------------------------------------------------------
static int ADNameInteresting(const char *name) {
    if (!name) return 0;
    const char *keys[] = { "AVFAudio", "WebRTC", "webrtc", "TRTC", "TXLive",
                           "AudioUnit", "AudioToolbox", "libyuv", "ffmpeg",
                           "XCast", "xcast", "MMCommon", " Multimedia" };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++)
        if (strstr(name, keys[i])) return 1;
    return 0;
}

static void ADAuditImages(void) {
    uint32_t n = _dyld_image_count();
    DiagLog("[DIAG] --- loaded images audit (total %u) ---\n", n);
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (ADNameInteresting(name)) {
            const char *base = strrchr(name, '/');
            DiagLog("[DIAG] image: %s\n", base ? base + 1 : name);
        }
    }
}

static void ADAuditClasses(void) {
    const char *names[] = {
        "AVAudioEngine", "AVAudioInputNode", "AVAudioNode", "AVAudioRecorder",
        "AVAudioSession", "AVCaptureAudioDataOutput",
        "RTCAudioSource", "RTCPeerConnection", "RTCMediaStream",
        "TRTCCloud", "TXLivePush", "TXLiveBase",
        "MMAudioSession", "MMAudioRecorder"
    };
    DiagLog("[DIAG] --- candidate class presence ---\n");
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        Class c = objc_getClass(names[i]);
        DiagLog("[DIAG] class %s = %s\n", names[i], c ? "PRESENT" : "-");
    }
}

// ---------------------------------------------------------------------------
// add-image callback: rebind symbols in images loaded after install too
// ---------------------------------------------------------------------------
static struct ad_rebinding g_rbs[1];
static size_t g_rbCount = 0;

static void ADOnImageAdded(const struct mach_header *header, intptr_t slide) {
    ADRebindImage(g_rbs, g_rbCount, header, (uintptr_t)slide);
}

void V41AudioDiagInstall(void) {
    if (g_installed) return;
    g_installed = 1;
    DiagLog("\n[DIAG] ===== audio diag install (WeChat only) =====\n");

    ADAuditImages();
    ADAuditClasses();

    // 1) rebind AudioUnitRender across all current + future images
    g_rbs[0].name        = "AudioUnitRender";
    g_rbs[0].replacement = (void *)HookedAudioUnitRender;
    g_rbs[0].replaced    = &g_origAURender;
    g_rbCount = 1;
    _dyld_register_func_for_add_image(&ADOnImageAdded);  // also covers already-loaded images
    DiagLog("[DIAG] AudioUnitRender orig=%p\n", g_origAURender);

    // 2) AVAudioEngine input tap (runtime lookup, no AVFAudio import → no load dep)
    Class node = objc_getClass("AVAudioNode");
    ADHookMethod(node, "installTapOnBus:bufferSize:format:block:",
                 (IMP)HookedInstallTap, &g_origInstallTap);

    // 3) AVAudioSession category/mode reveals the intended usage
    Class sess = objc_getClass("AVAudioSession");
    ADHookMethod(sess, "setCategory:mode:options:error:",
                 (IMP)HookedSetCategoryMode, &g_origSetCatMode);
    ADHookMethod(sess, "setCategory:error:",
                 (IMP)HookedSetCategory, &g_origSetCategory);

    // 4) AVAudioRecorder
    Class rec = objc_getClass("AVAudioRecorder");
    ADHookMethod(rec, "initWithURL:settings:error:",
                 (IMP)HookedRecInit, &g_origRecInit);

    V41AudioDiagDump("install");
}

void V41AudioDiagDump(const char *tag) {
    DiagLog("[DIAG] ==== counters [%s] ====\n", tag ? tag : "dump");
    DiagLog("[DIAG] AudioUnitRender total=%d busIn(mic)=%d busOut(spk)=%d\n",
            g_auRenderCalls, g_auRenderBusIn, g_auRenderBusOut);
    DiagLog("[DIAG] AVAudioEngine tap=%d | AVAudioRecorder=%d | Session setCategory=%d\n",
            g_engineTapCalls, g_recorderCalls, g_setCatCalls);
}
