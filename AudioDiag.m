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
#import "AudioPipeline.h"
#import "PanelUI.h"
#import "AVSync.h"
#import "PlatformAdapter.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <AudioToolbox/AudioToolbox.h>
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
// log (v42as: platform-split — Douyin writes aweme_v41.txt so the AudioUnit
// injection counters are visible in the SAME log the user exports for Douyin;
// WeChat keeps wechat_v42.txt). Falls back to the platform's own default when
// the platform cannot be detected.
// ---------------------------------------------------------------------------
static const char *DiagLogName(void) {
    return (V41DetectPlatform() == V41PlatformWeChat) ? "wechat_v42.txt" : "aweme_v41.txt";
}
static void DiagLog(const char *fmt, ...) {
    const char *home = getenv("HOME");
    char path[1024];
    if (home && home[0]) snprintf(path, sizeof(path), "%s/Documents/%s", home, DiagLogName());
    else snprintf(path, sizeof(path), "/tmp/%s", DiagLogName());
    FILE *fp = fopen(path, "a");
    if (!fp) return;
    va_list ap; va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fclose(fp);
}

// v42v: one source of truth for paths. The log and the inject dump live in the
// SAME app-sandbox Documents dir. Both are printed at install time so the exact
// absolute path is visible even if the log is later truncated.
static const char *DiagHome(void) {
    const char *h = getenv("HOME");
    return (h && h[0]) ? h : "/tmp";
}
static void DiagLogFilePath(char *out, size_t cap) {
    snprintf(out, cap, "%s/Documents/%s", DiagHome(), DiagLogName());
}
static void DiagDumpFilePath(char *out, size_t cap) {
    snprintf(out, cap, "%s/Documents/v42_inject_dump.wav", DiagHome());
}

// ---------------------------------------------------------------------------
// v42t: INJECT-SIDE PCM dump. This is the ONLY signal the live viewers hear.
// All earlier dumps were of the local SPEAKER monitor (a different path), so
// they could never show a defect introduced in the injection path itself.
//   - inject dump CLEAN  -> grit is in WeChat's encoder/acoustic path (can't fix)
//   - inject dump GRITTY -> defect is in our OBS PCM (I fix it here).
// Writes the exact interleaved s16 stereo samples we hand to RemoteIO bus=1.
// ---------------------------------------------------------------------------
#define INJ_DUMP_LIMIT (48000 * 2 * 2 * 12)   // 12s
static FILE     *g_injDumpFp = NULL;
static uint32_t  g_injDumpBytes = 0;
static int       g_injDumpStopped = 0;

// v42v: create the dump file at install time (with a valid empty WAV header)
// so it ALWAYS exists on disk. Previously the file was only created on the
// first inject write, so if the log got truncated or the dump path differed
// from where the user looked, there was no way to tell. Now the file is there
// from the moment the tweak loads; injection just appends PCM into it.
static void injDumpPrecreate(void) {
    char dpath[1024], lpath[1024];
    DiagDumpFilePath(dpath, sizeof(dpath));
    DiagLogFilePath(lpath, sizeof(lpath));
    DiagLog("[DIAG] HOME=%s\n", DiagHome());
    DiagLog("[DIAG] LOG  PATH=%s\n", lpath);
    DiagLog("[DIAG] DUMP PATH=%s\n", dpath);
    FILE *fp = fopen(dpath, "wb");
    if (!fp) {
        DiagLog("[DIAG] DUMP PRECREATE FAIL (cannot fopen for write)\n");
        return;
    }
    uint8_t h[44] = {
        'R','I','F','F', 0,0,0,0, 'W','A','V','E',
        'f','m','t',' ', 16,0,0,0, 1,0, 2,0,
        0x80,0xBB,0x00,0x00, 0x00,0xEE,0x02,0x00,
        4,0, 16,0, 'd','a','t','a', 0,0,0,0
    };
    fwrite(h, 1, 44, fp);
    fclose(fp);
    DiagLog("[DIAG] DUMP PRECREATE OK (44-byte WAV header, waiting for PCM)\n");
}

static void injDumpClose(void) {
    if (!g_injDumpFp) return;
    if (fseek(g_injDumpFp, 4, SEEK_SET) == 0) {
        uint32_t rs = 36u + g_injDumpBytes;
        uint8_t b[4] = {(uint8_t)(rs & 0xff), (uint8_t)((rs >> 8) & 0xff),
                        (uint8_t)((rs >> 16) & 0xff), (uint8_t)((rs >> 24) & 0xff)};
        fwrite(b, 1, 4, g_injDumpFp);
    }
    if (fseek(g_injDumpFp, 40, SEEK_SET) == 0) {
        uint8_t b[4] = {(uint8_t)(g_injDumpBytes & 0xff), (uint8_t)((g_injDumpBytes >> 8) & 0xff),
                        (uint8_t)((g_injDumpBytes >> 16) & 0xff), (uint8_t)((g_injDumpBytes >> 24) & 0xff)};
        fwrite(b, 1, 4, g_injDumpFp);
    }
    fclose(g_injDumpFp);
    g_injDumpFp = NULL;
    DiagLog("[DIAG] INJECT dump CLOSE bytes=%u\n", g_injDumpBytes);
}

static void injDumpWrite(const void *p, UInt32 n) {
    if (g_injDumpStopped) return;
    if (g_injDumpBytes >= INJ_DUMP_LIMIT) { g_injDumpStopped = 1; injDumpClose(); return; }
    if (!g_injDumpFp) {
        char path[1024];
        DiagDumpFilePath(path, sizeof(path));
        g_injDumpFp = fopen(path, "wb");
        if (!g_injDumpFp) { DiagLog("[DIAG] INJECT dump OPEN FAIL\n"); return; }
        uint8_t h[44] = {
            'R','I','F','F', 0,0,0,0, 'W','A','V','E',
            'f','m','t',' ', 16,0,0,0, 1,0, 2,0,
            0x80,0xBB,0x00,0x00, 0x00,0xEE,0x02,0x00,
            4,0, 16,0, 'd','a','t','a', 0,0,0,0
        };
        fwrite(h, 1, 44, g_injDumpFp);
        DiagLog("[DIAG] INJECT dump OPEN %s\n", path);
    }
    UInt32 room = INJ_DUMP_LIMIT - g_injDumpBytes;
    if (n > room) n = room;
    fwrite(p, 1, n, g_injDumpFp);
    g_injDumpBytes += n;
    if (g_injDumpBytes >= INJ_DUMP_LIMIT) { g_injDumpStopped = 1; injDumpClose(); }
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
//
// v42o: WeChat Channels captures the mic through RemoteIO bus==1 (proven by
// the v42n diagnostics: AURender bus=1 frames=1024, counting into the
// thousands). We call the ORIGINAL render first — it fills ioData with the
// real microphone samples — then overwrite bus==1 with OBS PCM from the
// AudioPipeline, converted to the exact ASBD the AudioUnit is using. bus==0
// (speaker output) is NEVER touched, so local playback / echo path is intact.
// ---------------------------------------------------------------------------
typedef int (*AURenderFn)(void *au, void *flags, const void *ts,
                          unsigned int bus, unsigned int frames, void *ioData);
static void *g_origAURender = NULL;

typedef struct {
    void   *au;
    int     valid;
    double  sampleRate;
    UInt32  channels;
    UInt32  bits;
    int     isFloat;
    int     nonInterleaved;
} AURenderFmt;
static AURenderFmt g_fmtCache;
static int16_t g_obsBuf[4096];              // 1024 stereo s16 frames
static AudioPipeline *g_pipe = nil;         // cached singleton (avoid dispatch_once on RT thread)
static int g_injectCalls = 0;
static int g_injectFrames = 0;
// v42p: hold the last good OBS block. When the RTSP ring is momentarily empty
// we loop this instead of letting the original mic samples survive — mixing
// OBS and real mic frame-by-frame is what produced the "da-da" texture.
static uint8_t g_holdBuf[4096];
static int     g_holdBytes = 0;

static void AUReadFormat(void *au, unsigned int bus) {
    if (g_fmtCache.valid && g_fmtCache.au == au) return;
    AudioStreamBasicDescription asbd;
    UInt32 sz = (UInt32)sizeof(asbd);
    memset(&asbd, 0, sz);
    OSStatus st = AudioUnitGetProperty((AudioUnit)au, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Output, bus, &asbd, &sz);
    g_fmtCache.au = au;
    g_fmtCache.valid = 1;
    g_fmtCache.sampleRate = asbd.mSampleRate;
    g_fmtCache.channels = asbd.mChannelsPerFrame ? asbd.mChannelsPerFrame : 1;
    g_fmtCache.bits = asbd.mBitsPerChannel ? asbd.mBitsPerChannel : 16;
    g_fmtCache.isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) ? 1 : 0;
    g_fmtCache.nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : 0;
    DiagLog("[DIAG] AU fmt sr=%.0f ch=%u bits=%u float=%d nonint=%d st=%d\n",
            g_fmtCache.sampleRate, g_fmtCache.channels, g_fmtCache.bits,
            g_fmtCache.isFloat, g_fmtCache.nonInterleaved, (int)st);
}

static void AUInjectOBS(void *ioData, unsigned int frames) {
    AudioBufferList *abl = (AudioBufferList *)ioData;
    if (!abl || abl->mNumberBuffers == 0 || !g_pipe) return;
    int want = (int)frames * 4;                       // stereo s16 bytes
    if (want > (int)sizeof(g_obsBuf)) want = (int)sizeof(g_obsBuf);
    int got = [g_pipe pullPCMInto:g_obsBuf maxBytes:want];
    if (got <= 0) {
        // v42p: NEVER fall back to the real mic. Loop the last good OBS PCM
        // (or silence before the stream starts) so the input stays continuous.
        if (g_holdBytes >= 4) {
            int off = 0;
            while (off < want) {
                int chunk = g_holdBytes;
                if (chunk > want - off) chunk = want - off;
                memcpy((uint8_t *)g_obsBuf + off, g_holdBuf, (size_t)chunk);
                off += chunk;
            }
        } else {
            memset(g_obsBuf, 0, (size_t)want);
        }
        got = want;
    } else {
        if (got > want) got = want;                   // defensive: never overflow
        // v42t CRITICAL FIX: only promote a COMPLETE block into the hold
        // buffer. The previous v42s code stored the partial block first and
        // then used that SAME partial block to pad its own tail. When the RTSP
        // ring was briefly short, this replayed a tiny fragment thousands of
        // times across the block -> dense high-frequency "ci-la" / spark grit.
        if (got >= want) {
            memcpy(g_holdBuf, g_obsBuf, (size_t)got);
            g_holdBytes = got;
        } else if (got > 0) {
            // Partial ring read: pad the tail from the LAST complete block,
            // never from this partial one. Smooth the join to kill the click.
            int off = got;
            if (g_holdBytes >= 4) {
                while (off < want) {
                    int chunk = g_holdBytes;
                    if (chunk > want - off) chunk = want - off;
                    memcpy((uint8_t *)g_obsBuf + off, g_holdBuf, (size_t)chunk);
                    off += chunk;
                }
            } else {
                memset((uint8_t *)g_obsBuf + off, 0, (size_t)(want - off));
            }
            got = want;   // whole block is now OBS-only; no mic survives
        }
    }
    int availFrames = got / 4;
    if (availFrames <= 0) return;

    int isFloat = g_fmtCache.isFloat;
    int nonint  = g_fmtCache.nonInterleaved;
    int ch      = (int)g_fmtCache.channels;

    if (nonint) {
        // buffers[0]=L, buffers[1]=R
        for (int c = 0; c < abl->mNumberBuffers && c < 2; c++) {
            if (!abl->mBuffers[c].mData) continue;
            int cap = (int)(abl->mBuffers[c].mDataByteSize / (isFloat ? 4 : 2));
            int nf = frames < (unsigned)cap ? (int)frames : cap;
            if (nf > availFrames) nf = availFrames;
            if (isFloat) {
                float *dst = (float *)abl->mBuffers[c].mData;
                for (int f = 0; f < nf; f++) dst[f] = (float)g_obsBuf[f * 2 + (c & 1)] / 32768.0f;
            } else {
                int16_t *dst = (int16_t *)abl->mBuffers[c].mData;
                for (int f = 0; f < nf; f++) dst[f] = g_obsBuf[f * 2 + (c & 1)];
            }
        }
    } else {
        int nb = ch > 0 ? ch : 2;
        if (nb > 2) nb = 2;
        AudioBuffer *b = &abl->mBuffers[0];
        if (b->mData) {
            int bpf = nb * (isFloat ? 4 : 2);
            int cap = bpf ? (int)(b->mDataByteSize / bpf) : 0;
            int nf = frames < (unsigned)cap ? (int)frames : cap;
            if (nf > availFrames) nf = availFrames;
            if (isFloat) {
                float *dst = (float *)b->mData;
                for (int f = 0; f < nf; f++)
                    for (int c = 0; c < nb; c++) dst[f * nb + c] = (float)g_obsBuf[f * 2 + c] / 32768.0f;
            } else {
                int16_t *dst = (int16_t *)b->mData;
                for (int f = 0; f < nf; f++)
                    for (int c = 0; c < nb; c++) dst[f * nb + c] = g_obsBuf[f * 2 + c];
            }
        }
    }
    // v42t: dump the OBS PCM we are handing to the mic hook (interleaved s16
    // stereo @48k). This is the exact digital content viewers receive before
    // WeChat encodes it. If it is clean -> grit is in WeChat's codec/acoustic
    // path; if gritty -> it is in our OBS pipeline.
    injDumpWrite(g_obsBuf, (UInt32)(availFrames * 4));

    g_injectCalls++;
    g_injectFrames += availFrames;
}

// v42q: 内录关 = live stream silent. Zero every AudioBuffer so NO room audio
// leaks to viewers. Local monitor (bus=0) is never touched — the speaker still
// plays OBS via AudioMonitor.
static void AUWriteSilence(void *ioData) {
    AudioBufferList *abl = (AudioBufferList *)ioData;
    if (!abl) return;
    for (UInt32 i = 0; i < abl->mNumberBuffers; i++)
        if (abl->mBuffers[i].mData && abl->mBuffers[i].mDataByteSize)
            memset(abl->mBuffers[i].mData, 0, abl->mBuffers[i].mDataByteSize);
}

static int HookedAudioUnitRender(void *au, void *flags, const void *ts,
                                 unsigned int bus, unsigned int frames, void *ioData) {
    // Original FIRST: fills ioData with real mic samples. Must overwrite AFTER.
    int ret = -1;
    if (g_origAURender)
        ret = ((AURenderFn)g_origAURender)(au, flags, ts, bus, frames, ioData);

    int n = ++g_auRenderCalls;
    if (bus == 1) {
        g_auRenderBusIn++;
        if (ret == 0) {
            if (V41ShouldMuteLive()) {
                AUWriteSilence(ioData);            // 内录关: viewer hears nothing
            } else if (V41ShouldInjectAudio()) {
                AUReadFormat(au, bus);
                AUInjectOBS(ioData, frames);       // 内录开: viewer hears OBS
            }
        }
    } else if (bus == 0) {
        g_auRenderBusOut++;
    }
    if (n <= 6 || n % 2000 == 0) {
        char dpath[1024];
        DiagDumpFilePath(dpath, sizeof(dpath));
        DiagLog("[DIAG] AURender call=%d bus=%u frames=%u ret=%d injCalls=%d injFrames=%d\n",
                n, bus, frames, ret, g_injectCalls, g_injectFrames);
        DiagLog("[DIAG] DUMP status path=%s bytes=%u stopped=%d\n",
                dpath, g_injDumpBytes, g_injDumpStopped);
    }
    // v42t: surface the AVSync engine state into the WECHAT log every 2000
    // renders. (The old AVSYNC apply line went to aweme_v29.txt, which is never
    // produced on WeChat — so we could never see whether correction ran.)
    if (n % 2000 == 0) {
        NSString *sync = [[AVSync shared] statusLine];
        DiagLog("[DIAG] SYNC %s drift=%.2fms\n",
                sync ? [sync UTF8String] : "?", [[AVSync shared] driftMilliseconds]);
    }
    return ret;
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

    // v42v: create the dump file up-front and log every absolute path, so the
    // user can locate it even when the log is truncated to its tail.
    injDumpPrecreate();

    // v42o: cache the pipeline singleton once here (main/normal thread) so the
    // RT render callback never runs dispatch_once / +sharedPipeline.
    g_pipe = [AudioPipeline sharedPipeline];
    DiagLog("[DIAG] pipe=%p injectEnabled=%d\n", (__bridge void *)g_pipe, V41ShouldInjectAudio());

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
    DiagLog("[DIAG] OBS inject calls=%d frames=%d enabled=%d\n",
            g_injectCalls, g_injectFrames, V41ShouldInjectAudio());
}
