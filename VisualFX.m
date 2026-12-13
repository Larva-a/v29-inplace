//
//  VisualFX.m
//  v41-complete
//
//  Real effects wired to the panel sliders. All work happens on the AVFoundation
//  capture thread on the pixel buffer / PCM block that is about to be handed
//  back to the app. Every function is a no-op at its neutral value so the
//  default state behaves exactly like v40.
//

#import "VisualFX.h"
#import <CoreVideo/CoreVideo.h>
#import <Accelerate/Accelerate.h>
#include <stdlib.h>

// xorshift32 — deterministic, thread-safe (seed is local), no libc locks.
static inline uint32_t V41Rand(uint32_t *seed) {
    uint32_t x = *seed;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *seed = x;
    return x;
}

static inline uint8_t ClampLuma(int v) {
    return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
}

void V41FXApplyPixel(void *pbRef, int rotate, int mirror, int noise, int jitter,
                     uint64_t frameId) {
    CVPixelBufferRef pb = (CVPixelBufferRef)pbRef;
    if (!pb) return;
    // Neutral fast path: don't touch the buffer at all.
    if ((rotate % 360) == 0 && !mirror && noise <= 0 && jitter <= 0) return;

    OSType fmt = CVPixelBufferGetPixelFormatType(pb);
    BOOL is420 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    if (!is420 || CVPixelBufferGetPlaneCount(pb) < 2) return;

    size_t w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb);
    if (w == 0 || h == 0) return;

    rotate %= 360; if (rotate < 0) rotate += 360;

    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *Y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    size_t rowY = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    uint8_t *C = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t rowC = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    if (!Y || !C) { CVPixelBufferUnlockBaseAddress(pb, 0); return; }

    // ---- luma noise + per-frame jitter ----
    if (noise > 0 || jitter > 0) {
        int na = noise;       if (na > 24) na = 24;   // keep subtle
        int jr = jitter;      if (jr > 16) jr = 16;
        uint32_t seed = (uint32_t)(frameId * 2654435761u + 0x9e3779b9u);
        int jshift = 0;
        if (jr > 0) jshift = (int)(V41Rand(&seed) % (2 * jr + 1)) - jr;
        for (size_t r = 0; r < h; r++) {
            uint8_t *row = Y + r * rowY;
            for (size_t c = 0; c < w; c++) {
                int v = row[c];
                if (na > 0) v += (int)(V41Rand(&seed) % (2 * na + 1)) - na;
                v += jshift;
                row[c] = ClampLuma(v);
            }
        }
    }

    // ---- mirror: horizontal flip of Y and CbCr (2-byte pair granularity) ----
    if (mirror) {
        for (size_t r = 0; r < h; r++) {
            uint8_t *row = Y + r * rowY;
            for (size_t l = 0, rr = w - 1; l < rr; l++, rr--) {
                uint8_t t = row[l]; row[l] = row[rr]; row[rr] = t;
            }
        }
        size_t cw = w / 2, ch = h / 2;
        for (size_t r = 0; r < ch; r++) {
            uint8_t *row = C + r * rowC;
            for (size_t l = 0; l < cw / 2; l++) {
                size_t li = l * 2, ri = (cw - 1 - l) * 2;
                uint8_t a = row[li], b = row[li + 1];
                row[li] = row[ri]; row[li + 1] = row[ri + 1];
                row[ri] = a; row[ri + 1] = b;
            }
        }
    }

    // ---- rotate ----
    if (rotate == 180) {
        // Size-preserving: reverse row order and reverse every row in place.
        for (size_t r = 0; r < h / 2; r++) {
            uint8_t *a = Y + r * rowY;
            uint8_t *b = Y + (h - 1 - r) * rowY;
            for (size_t c = 0; c < w; c++) {
                uint8_t t = a[c]; a[c] = b[c]; b[c] = t;
            }
        }
        for (size_t r = 0; r < h; r++) {
            uint8_t *row = Y + r * rowY;
            for (size_t l = 0, rr = w - 1; l < rr; l++, rr--) {
                uint8_t t = row[l]; row[l] = row[rr]; row[rr] = t;
            }
        }
        size_t cw = w / 2, ch = h / 2;
        for (size_t r = 0; r < ch; r++) {
            uint8_t *row = C + r * rowC;
            for (size_t l = 0; l < cw / 2; l++) {
                size_t li = l * 2, ri = (cw - 1 - l) * 2;
                uint8_t a = row[li], b = row[li + 1];
                row[li] = row[ri]; row[li + 1] = row[ri + 1];
                row[ri] = a; row[ri + 1] = b;
            }
        }
    } else if (rotate == 90 || rotate == 270) {
        // 90/270 swap width/height. The destination camera buffer has a FIXED
        // size, so we transpose into a temp buffer then vImageScale back into
        // the destination (content is genuinely rotated, letterbox-free fill).
        int cw90 = rotate == 90;
        uint8_t *ty = (uint8_t *)malloc(w * h);
        if (ty) {
            for (size_t r = 0; r < h; r++) {
                for (size_t c = 0; c < w; c++) {
                    if (cw90) ty[c * h + (h - 1 - r)] = Y[r * rowY + c];
                    else      ty[(w - 1 - c) * h + r] = Y[r * rowY + c];
                }
            }
            vImage_Buffer src = { ty, w, h, h };          // h=w rows, w=h cols
            vImage_Buffer dst = { Y,  h, w, rowY };       // h rows, w cols
            vImageScale_Planar8(&src, &dst, NULL, kvImageNoFlags);
            free(ty);
        }
        size_t cw = w / 2, ch = h / 2;
        uint8_t *tc = (uint8_t *)malloc(cw * (2 * ch));
        if (tc) {
            size_t tcRow = 2 * ch;
            for (size_t r = 0; r < ch; r++) {
                for (size_t c = 0; c < cw; c++) {
                    if (cw90) {
                        size_t di = c * tcRow + 2 * (ch - 1 - r);
                        size_t si = r * rowC + 2 * c;
                        tc[di] = C[si]; tc[di + 1] = C[si + 1];
                    } else {
                        size_t di = (cw - 1 - c) * tcRow + 2 * r;
                        size_t si = r * rowC + 2 * c;
                        tc[di] = C[si]; tc[di + 1] = C[si + 1];
                    }
                }
            }
            vImage_Buffer srcC = { tc, cw, ch, tcRow };
            vImage_Buffer dstC = { C,  ch, cw, rowC };
            vImageScale_CbCr8(&srcC, &dstC, NULL, kvImageNoFlags);
            free(tc);
        }
    }

    CVPixelBufferUnlockBaseAddress(pb, 0);
}

void V41FXApplyPCM(int16_t *pcm, int bytes, int abnoise, float echoGuardGain) {
    if (!pcm || bytes < 2) return;
    if (abnoise <= 0 && echoGuardGain >= 1.0f) return;
    int n = bytes / 2;  // interleaved s16 samples

    // Echo guard: duck the injected level so the speaker->mic loop gain stays
    // below 1 (crude but effective anti-howling for the inner-record case).
    if (echoGuardGain < 1.0f) {
        float g = echoGuardGain;
        if (g < 0.0f) g = 0.0f;
        for (int i = 0; i < n; i++) {
            int v = (int)(pcm[i] * g);
            pcm[i] = (int16_t)(v < -32768 ? -32768 : (v > 32767 ? 32767 : v));
        }
    }

    // Ambient floor dither: deterministic low-level noise at the panel level.
    if (abnoise > 0) {
        int amp = abnoise;
        if (amp > 200) amp = 200;
        static uint32_t seed = 0x13579bdfu;
        for (int i = 0; i < n; i++) {
            int v = (int)pcm[i] + (int)(V41Rand(&seed) % (2 * amp + 1)) - amp;
            pcm[i] = (int16_t)(v < -32768 ? -32768 : (v > 32767 ? 32767 : v));
        }
    }
}

// v42y PCM passthrough switch. Read once from Documents/v42_passthrough.txt;
// "1" (or "on") enables it. -1 forces a re-read, 0/1 forces the value.
static int s_passthrough = -1;
int V41Passthrough(void) {
    if (s_passthrough < 0) {
        int on = 0;
        const char *home = getenv("HOME");
        if (home && home[0]) {
            char path[1024];
            snprintf(path, sizeof(path), "%s/Documents/v42_passthrough.txt", home);
            FILE *f = fopen(path, "r");
            if (f) {
                char buf[64] = {0};
                size_t got = fread(buf, 1, sizeof(buf) - 1, f);
                fclose(f);
                buf[got] = 0;
                // trim leading whitespace
                const char *p = buf;
                while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
                on = (p[0] == '1' || p[0] == 'o' || p[0] == 'O') ? 1 : 0;
            }
        }
        s_passthrough = on;
    }
    return s_passthrough;
}
void V41PassthroughSet(int on) { s_passthrough = on < 0 ? -1 : (on ? 1 : 0); }
