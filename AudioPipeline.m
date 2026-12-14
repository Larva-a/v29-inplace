//
//  AudioPipeline.m
//  v37 unified
//
//  RTSP audio track: mpeg4-generic / AAC-hbr, config=1190 (AAC-LC 48kHz 2ch),
//  sizelength=13, indexlength=3, indexdeltalength=3 (from SDP fmtp).
//
//  v37 FIX: v33-v36 manually set a 2-byte AudioSpecificConfig as
//  kAudioConverterDecompressionMagicCookie; iOS rejected it with '!dat' so NO
//  audio was ever decoded. v37 wraps each raw AAC access unit in a 7-byte ADTS
//  frame (self-describing) and feeds it to AudioFileStreamParseBytes, the
//  Apple-supported way to decode raw AAC. AudioFileStream derives the ASC
//  itself from ADTS -> no manual magic cookie, no '!dat'.
//

#import "AudioPipeline.h"
#import "AVSync.h"
#import "VisualFX.h"
#import "PlatformAdapter.h"   // v42am: platform-specific default latency

#import <AudioToolbox/AudioToolbox.h>

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define AP_LOG_PATH_MAX 1024

static void AOLog(const char *fmt, ...) {
    const char *home = getenv("HOME");
    char path[AP_LOG_PATH_MAX];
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

typedef struct {
    AudioFileStreamID stream;
    AudioConverterRef conv;
    AudioStreamBasicDescription inASBD;
    AudioStreamBasicDescription outASBD;
    int convReady;

    int16_t *ring;
    size_t   ringBytes;
    size_t   ringW;
    size_t   ringR;
    size_t   ringFill;
    pthread_mutex_t ringLock;
    // v42aj: target ring fill = injection latency cap. The decoder writes as
    // fast as RTP packets arrive (no pacing) while this consumer reads at
    // realtime, so the ring self-fills to its 4s capacity and the viewer hears
    // audio 4s behind the picture (log proof: RING pull fill=768000=4000ms).
    // Keep only the most recent targetFillBytes so audio plays near-live.
    size_t   targetFillBytes;
    char     bufCfgPath[AP_LOG_PATH_MAX];
    int      bufCfgTick;

    // v42: second ring for the local speaker monitor (inner-record OFF).
    int16_t *monRing;
    size_t   monBytes;
    size_t   monW;
    size_t   monR;
    size_t   monFill;
    BOOL     monEnabled;

    uint64_t lastTS;
    // v42y: RTP duplicate-packet guard. MediaMTX/RTSP-over-TCP can deliver the
    // same RTP packet twice on jitter/reconnect. Each duplicate carries an AU
    // that gets decoded again => an EXACTLY repeated 1024-frame AAC frame in
    // the PCM (data proof: dump(7) frames 1-15 corr=1.0000, RMS 193-291, plus
    // 30 frames shifted +1024 and 6 shifted -1024). Those repeats/splices are
    // the audible "ci-la". Drop duplicates by RTP seq, with a monotonic-TS
    // fallback for seq wrap/reorder.
    uint16_t lastRTPSeq;
    BOOL     lastRTPSeqSet;
    uint64_t lastRTPTS;
    int      dupRTPPackets;
    // v41 sync: PLAY cursor on the 48kHz audio axis. baseTS is the RTP ts of
    // the first PCM sample ever written; consumedBytes counts bytes actually
    // handed to the mic hook. playTS = baseTS + consumedBytes/4 (s16 stereo,
    // 4 bytes = 1 sample = 1 tick @48kHz). This is what must be compared to
    // the video presentation ts — NOT lastTS (the newest decoded frame).
    uint64_t baseTS;
    BOOL     baseTSSet;
    uint64_t consumedBytes;
    int decodedFrames;
    int rtpPackets;
    int convErrors;
    int streamErrors;
    NSString *lastError;
} AudioCtx;

static AudioCtx *gCtx = NULL;

static void RingAppend(AudioCtx *c, const void *src, size_t n) {
    if (!c->ring || n == 0) return;
    pthread_mutex_lock(&c->ringLock);
    if (c->ringFill + n > c->ringBytes) {
        size_t drop = c->ringFill + n - c->ringBytes;
        c->ringR = (c->ringR + drop) % c->ringBytes;
        c->ringFill -= drop;
    }
    size_t w = c->ringW;
    size_t first = c->ringBytes - w;
    if (n <= first) {
        memcpy((uint8_t *)c->ring + w, src, n);
    } else {
        memcpy((uint8_t *)c->ring + w, src, first);
        memcpy((uint8_t *)c->ring, (const uint8_t *)src + first, n - first);
    }
    c->ringW = (w + n) % c->ringBytes;
    c->ringFill += n;
    pthread_mutex_unlock(&c->ringLock);
}

// v42: mirror decoded PCM into the speaker-monitor ring. Dropping the oldest
// bytes here is safe: this ring is only for local monitoring, never for the
// live-stream mic injection.
static void MonitorAppend(AudioCtx *c, const void *src, size_t n) {
    if (!c || !c->monEnabled || !c->monRing || n == 0) return;

    // v42f: noise gate on the monitor path only. AAC decoding of a near-silent
    // OBS track yields low-level quantization hiss that the speaker amplifies
    // into audible "沙沙" noise. The injected path is untouched (it goes
    // through the platform encoder which masks this). Gate frames whose peak
    // amplitude is below a small threshold to true silence, with a short ramp
    // so gating on/off does not click.
    static int16_t silenceBlock[8192];
    const int16_t *samples = (const int16_t *)src;
    size_t count = n / 2;
    int32_t peak = 0;
    for (size_t i = 0; i < count; i++) {
        int32_t a = samples[i]; if (a < 0) a = -a;
        if (a > peak) peak = a;
    }
    // ~ -50 dBFS threshold: 200/32768. Normal speech/music is far above.
    const int32_t GATE_THRESH = 180;
    const void *out = src;
    if (peak < GATE_THRESH && count <= (sizeof(silenceBlock) / sizeof(int16_t))) {
        memset(silenceBlock, 0, n);
        out = silenceBlock;
    }

    pthread_mutex_lock(&c->ringLock);
    if (c->monFill + n > c->monBytes) {
        size_t drop = c->monFill + n - c->monBytes;
        c->monR = (c->monR + drop) % c->monBytes;
        c->monFill -= drop;
    }
    size_t w = c->monW;
    size_t first = c->monBytes - w;
    if (n <= first) {
        memcpy((uint8_t *)c->monRing + w, out, n);
    } else {
        memcpy((uint8_t *)c->monRing + w, out, first);
        memcpy((uint8_t *)c->monRing, (const uint8_t *)out + first, n - first);
    }
    c->monW = (w + n) % c->monBytes;
    c->monFill += n;
    pthread_mutex_unlock(&c->ringLock);
}

typedef struct {
    const uint8_t *data;
    UInt32 size;
    UInt32 inCh;
    AudioStreamPacketDescription pktDesc;
} ConvInput;

static OSStatus AACInputProc(AudioConverterRef inAudioConverter,
                             UInt32 *ioNumberDataPackets,
                             AudioBufferList *ioData,
                             AudioStreamPacketDescription **outASPD,
                             void *inUserData) {
    ConvInput *ci = (ConvInput *)inUserData;
    if (!ci || !ci->data || ci->size == 0) {
        *ioNumberDataPackets = 0;
        ioData->mBuffers[0].mDataByteSize = 0;
        return noErr;
    }
    UInt32 want = *ioNumberDataPackets;
    if (want > 1) want = 1;
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = ci->inCh;
    ioData->mBuffers[0].mData = (void *)ci->data;
    ioData->mBuffers[0].mDataByteSize = ci->size;
    *ioNumberDataPackets = 1;
    if (outASPD) {
        ci->pktDesc.mStartOffset = 0;
        ci->pktDesc.mVariableFramesInPacket = 0;
        ci->pktDesc.mDataByteSize = ci->size;
        *outASPD = &ci->pktDesc;
    }
    return noErr;
}

static void EnsureConverter(AudioCtx *c) {
    if (c->convReady || !c->stream) return;
    UInt32 sz = sizeof(c->inASBD);
    OSStatus st = AudioFileStreamGetProperty(c->stream,
                                             kAudioFileStreamProperty_DataFormat,
                                             &sz, &c->inASBD);
    if (st != noErr) {
        c->streamErrors++;
        if (c->streamErrors <= 3) AOLog("AUDIO get DataFormat ERR=%d\n", (int)st);
        return;
    }
    memset(&c->outASBD, 0, sizeof(c->outASBD));
    c->outASBD.mSampleRate = c->inASBD.mSampleRate;
    c->outASBD.mFormatID = kAudioFormatLinearPCM;
    c->outASBD.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    c->outASBD.mChannelsPerFrame = c->inASBD.mChannelsPerFrame;
    c->outASBD.mBitsPerChannel = 16;
    c->outASBD.mFramesPerPacket = 1;
    c->outASBD.mBytesPerFrame = c->outASBD.mChannelsPerFrame * 2;
    c->outASBD.mBytesPerPacket = c->outASBD.mBytesPerFrame;

    st = AudioConverterNew(&c->inASBD, &c->outASBD, &c->conv);
    if (st != noErr || !c->conv) {
        c->convErrors++;
        if (c->convErrors <= 3) AOLog("AUDIO conv new ERR=%d\n", (int)st);
        return;
    }
    UInt32 cookieSize = 0;
    if (AudioFileStreamGetPropertyInfo(c->stream,
                                       kAudioFileStreamProperty_MagicCookieData,
                                       &cookieSize, NULL) == noErr && cookieSize > 0) {
        void *cookie = malloc(cookieSize);
        if (cookie && AudioFileStreamGetProperty(c->stream,
                                                 kAudioFileStreamProperty_MagicCookieData,
                                                 &cookieSize, cookie) == noErr) {
            AudioConverterSetProperty(c->conv, kAudioConverterDecompressionMagicCookie,
                                      cookieSize, cookie);
        }
        free(cookie);
    }
    c->convReady = 1;
    AOLog("AUDIO conv ready rate=%.0f ch=%u fmt=%u\n",
          c->inASBD.mSampleRate, (unsigned)c->inASBD.mChannelsPerFrame,
          (unsigned)c->inASBD.mFormatFlags);
}

static void AFSPropertyListener(void *inClientData,
                                AudioFileStreamID inAudioFileStream,
                                AudioFileStreamPropertyID inPropertyID,
                                UInt32 *ioFlags) {
    AudioCtx *c = (AudioCtx *)inClientData;
    if (inPropertyID == kAudioFileStreamProperty_DataFormat) EnsureConverter(c);
}

static void AFSPacketListener(void *inClientData,
                              UInt32 inNumberBytes,
                              UInt32 inNumberPackets,
                              const void *inInputData,
                              AudioStreamPacketDescription *inPacketDescriptions) {
    AudioCtx *c = (AudioCtx *)inClientData;
    EnsureConverter(c);
    if (!c->convReady) return;

    AudioStreamPacketDescription *desc = inPacketDescriptions;
    const uint8_t *base = (const uint8_t *)inInputData;
    UInt32 totalSamples = 0;

    for (UInt32 p = 0; p < inNumberPackets; p++) {
        UInt32 off = desc ? desc[p].mStartOffset : 0;
        UInt32 sz = desc ? desc[p].mDataByteSize : inNumberBytes;
        if (sz == 0 || off + sz > inNumberBytes) continue;

        ConvInput ci;
        memset(&ci, 0, sizeof(ci));
        ci.data = base + off;
        ci.size = sz;
        ci.inCh = c->inASBD.mChannelsPerFrame;

        // v42aa: request exactly ONE AAC packet's frames. Requesting 4096
        // (4 AUs) forces the converter to call AACInputProc up to 4x; our
        // input proc only has one packet, so earlier versions re-handed the
        // SAME packet -> duplicate PCM. Asking for one packet's frames lets
        // a single input-proc call satisfy the request: no duplicate decode,
        // and NO early-EOF guard (which caused v42z total silence).
        UInt32 ppf = c->inASBD.mFramesPerPacket;  // AAC-LC = 1024
        if (ppf == 0 || ppf > 4096) ppf = 1024;
        const int maxFrames = (int)ppf;
        size_t outBytes = (size_t)maxFrames * c->outASBD.mBytesPerFrame;
        int16_t *pcm = (int16_t *)malloc(outBytes);

        AudioBufferList outBuf;
        outBuf.mNumberBuffers = 1;
        outBuf.mBuffers[0].mNumberChannels = c->outASBD.mChannelsPerFrame;
        outBuf.mBuffers[0].mData = pcm;
        outBuf.mBuffers[0].mDataByteSize = (UInt32)outBytes;

        UInt32 frames = maxFrames;
        OSStatus st = AudioConverterFillComplexBuffer(c->conv, AACInputProc, &ci,
                                                       &frames, &outBuf, NULL);
        if ((st == noErr || st == 1) && outBuf.mBuffers[0].mDataByteSize > 0) {
            RingAppend(c, pcm, outBuf.mBuffers[0].mDataByteSize);
            MonitorAppend(c, pcm, outBuf.mBuffers[0].mDataByteSize);
            totalSamples += frames;
            c->decodedFrames++;
            // v42aa: one AAC packet must yield exactly `ppf` output frames
            // (1024 for AAC-LC). If frames >> ppf, converter still wants more
            // input packets than we supply -> investigate.
            if (c->decodedFrames <= 8 || c->decodedFrames % 500 == 0) {
                AOLog("AUDIO dec#%d frames=%u bytes=%u pktsIn=%u\n",
                      c->decodedFrames, (unsigned)frames,
                      (unsigned)outBuf.mBuffers[0].mDataByteSize,
                      (unsigned)inNumberPackets);
            }
        } else {
            c->convErrors++;
        }
        free(pcm);
    }
    if (c->decodedFrames <= 3 || c->decodedFrames % 300 == 0) {
        AOLog("AUDIO decoded frames=%d pkts=%u samples=%u fill=%zu\n",
              c->decodedFrames, inNumberPackets, totalSamples, c->ringFill);
    }
}

// 7-byte ADTS header for one AAC-LC 48000 2ch frame (config 0x1190).
static void BuildADTS(uint8_t h[7], int payloadLen) {
    int frameLen = 7 + payloadLen;  // ADTS frame_length includes its 7-byte header
    int profile = 1;  // AAC-LC = AOT-1
    int sf = 3;       // 48000
    int ch = 2;
    h[0] = 0xFF;
    h[1] = 0xF1;
    h[2] = (uint8_t)((profile << 6) | (sf << 2) | (0 << 1) | ((ch >> 2) & 1));
    h[3] = (uint8_t)(((ch & 3) << 6) | ((frameLen >> 11) & 3));
    h[4] = (uint8_t)((frameLen >> 3) & 0xFF);
    h[5] = (uint8_t)(((frameLen & 7) << 5) | 0x1F);
    h[6] = 0xFC;
}

static void DecodeAU(AudioCtx *c, const uint8_t *au, size_t auLen, uint64_t rtpTS) {
    if (!c || !c->stream || !au || auLen == 0 || auLen > 8192) return;
    c->lastTS = rtpTS;
    // First AU's RTP ts anchors the PLAY axis. Decoded PCM is appended to the
    // ring in AU order, so the first bytes played correspond to this ts.
    if (!c->baseTSSet) { c->baseTS = rtpTS; c->baseTSSet = YES; }
    uint8_t frame[7 + 8192];
    BuildADTS(frame, (int)auLen);
    memcpy(frame + 7, au, auLen);
    OSStatus st = AudioFileStreamParseBytes(c->stream, (UInt32)(7 + auLen), frame, 0);
    if (st != noErr) {
        c->streamErrors++;
        if (c->streamErrors <= 5 || c->streamErrors % 500 == 0) {
            AOLog("AUDIO AFS parse ERR=%d auLen=%zu errs=%d\n",
                  (int)st, auLen, c->streamErrors);
        }
    }
}

static void HandleAudioPayload(const uint8_t *payload, int payloadLen, uint64_t rtpTS) {
    AudioCtx *c = gCtx;
    if (!c || payloadLen < 2) return;
    c->rtpPackets++;

    int auHeaderBits = (payload[0] << 8) | payload[1];
    int pos = 2;
    if (auHeaderBits <= 0 || auHeaderBits > payloadLen * 8) {
        if (payloadLen > 2) DecodeAU(c, payload, (size_t)payloadLen, rtpTS);
        return;
    }

    // Observed AU-headers-length = 16 bits => one AU header = 13-bit size + 3-bit index.
    const int AU_BITS = 16;
    int auCount = (auHeaderBits + AU_BITS - 1) / AU_BITS;
    if (auCount < 1) auCount = 1;
    size_t headerBytes = (auHeaderBits + 7) / 8;
    if (pos + (int)headerBytes > payloadLen) return;

    int *sizes = (int *)calloc((size_t)auCount, sizeof(int));
    int bitPos = 0;
    for (int i = 0; i < auCount; i++) {
        uint32_t v = 0;
        for (int b = 0; b < 13; b++) {
            int byte = pos + (bitPos >> 3);
            int bit = (bitPos & 7);
            if (byte >= payloadLen) { free(sizes); return; }
            v = (v << 1) | ((payload[byte] >> (7 - bit)) & 1);
            bitPos++;
        }
        sizes[i] = (int)v;
        bitPos += 3;  // skip index
    }
    pos += (int)headerBytes;

    int dataStart = pos;
    for (int i = 0; i < auCount; i++) {
        int sz = sizes[i];
        if (sz <= 0 || sz > 8192) continue;
        if (dataStart + sz > payloadLen) break;
        DecodeAU(c, payload + dataStart, (size_t)sz, rtpTS);
        dataStart += sz;
    }
    free(sizes);
}

@implementation AudioPipeline

+ (instancetype)sharedPipeline {
    static AudioPipeline *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[AudioPipeline alloc] init]; });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        AudioCtx *c = (AudioCtx *)calloc(1, sizeof(AudioCtx));
        gCtx = c;
        c->ringBytes = 48000 * 2 * 2 * 4;
        c->ring = (int16_t *)malloc(c->ringBytes);
        c->monBytes = 48000 * 2 * 2 * 3;   // v42d: 3s monitor buffer absorbs network jitter
        c->monRing = (int16_t *)malloc(c->monBytes);
        pthread_mutex_init(&c->ringLock, NULL);
        // v42am: platform-aware DEFAULT injection latency. WeChat's video
        // path runs ~1s behind its audio path (measured: viewer heard sound
        // ~1s early even though injection-point ad was +/-40ms). Pre-delay
        // the injected audio on WeChat so no config file is ever needed.
        // Douyin keeps 500ms (its A/V was already aligned).
        // A config file, if present, still overrides this default.
        int defMs = (V41DetectPlatform() == V41PlatformWeChat) ? 1500 : 500;
        AOLog("AUDIO default latency platform=%d ms=%d\n",
              (int)V41DetectPlatform(), defMs);
        c->targetFillBytes = (size_t)defMs * 192;   // 192 B/ms @48k s16 stereo
        [self reloadAudioBufConfig];

        OSStatus st = AudioFileStreamOpen(c, AFSPropertyListener, AFSPacketListener,
                                          kAudioFileAAC_ADTSType, &c->stream);
        if (st != noErr) {
            c->streamErrors++;
            AOLog("AUDIO AFS open ERR=%d\n", (int)st);
        } else {
            AOLog("AUDIO AFS opened (ADTS)\n");
        }
    }
    return self;
}

// v42aj: injection latency cap. Read Documents/v42_audio_buffer_ms.txt (ms).
// 50..4000 accepted; default 500ms. Logged on change + first load.
- (void)reloadAudioBufConfig {
    AudioCtx *c = gCtx;
    if (!c) return;
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *cfg  = [docs stringByAppendingPathComponent:@"v42_audio_buffer_ms.txt"];
    snprintf(c->bufCfgPath, sizeof(c->bufCfgPath), "%s", [cfg UTF8String]);
    // v42am: WeChat is ZERO-CONFIG — ignore any stale v42_audio_buffer_ms.txt
    // left behind by earlier experiments (a leftover 500 would cancel the
    // built-in 1500 and reintroduce the ~1s error). Force the tuned default.
    // Other platforms keep the legacy file override behaviour.
    BOOL isWeChat = (V41DetectPlatform() == V41PlatformWeChat);
    NSInteger ms = isWeChat ? 1500 : 500;
    if (!isWeChat) {
        NSString *s = [NSString stringWithContentsOfFile:cfg encoding:NSUTF8StringEncoding error:nil];
        s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length > 0) {
            NSInteger v = [s integerValue];
            if (v >= 50 && v <= 4000) ms = v;
            else AOLog("AUDIO buf cfg INVALID %ld (using 500) path=%s\n",
                       (long)v, c->bufCfgPath);
        }
    }
    size_t target = (size_t)ms * 192;   // 48000Hz * 2ch * 2B / 1000 = 192 B/ms
    if (target > c->ringBytes - 8192) target = c->ringBytes - 8192;  // safety margin
    if (target != c->targetFillBytes) {
        AOLog("AUDIO buf cfg=%ldms target=%zu (was %zu) path=%s\n",
              (long)ms, target, c->targetFillBytes, c->bufCfgPath);
        c->targetFillBytes = target;
    } else if (c->bufCfgTick <= 50) {
        AOLog("AUDIO buf cfg=%ldms target=%zu path=%s\n",
              (long)ms, target, c->bufCfgPath);
    }
}

- (void)handleRTPPacket:(const unsigned char *)pkt length:(int)len {
    if (len < 12) return;
    AudioCtx *c = gCtx;

    // v42y: RTP sequence-number dedup. RTSP-over-TCP retransmits / reconnects
    // can deliver the same RTP packet twice. Decoding it twice yields an
    // exactly repeated 1024-frame AAC frame -> audible splice/"ci-la".
    // Data proof: v42_monitor_dump (7) frames 1-15 corr=1.0000 (RMS 193-291),
    // plus 30 frames shifted +1024 and 6 shifted -1024. Drop non-new packets.
    uint16_t seq = ((uint16_t)pkt[2] << 8) | (uint16_t)pkt[3];
    uint64_t ts = ((uint64_t)pkt[4] << 24) | ((uint64_t)pkt[5] << 16) |
                  ((uint64_t)pkt[6] << 8) | (uint64_t)pkt[7];
    if (c) {
        if (c->lastRTPSeqSet) {
            int16_t delta = (int16_t)(seq - c->lastRTPSeq);
            if (delta <= 0) {                 // duplicate or old out-of-order
                c->dupRTPPackets++;
                if (c->dupRTPPackets <= 5 || c->dupRTPPackets % 500 == 0)
                    AOLog("AUDIO DUP rtp seq=%u last=%u delta=%d ts=%llu dups=%d\n",
                          (unsigned)seq, (unsigned)c->lastRTPSeq, (int)delta,
                          (unsigned long long)ts, c->dupRTPPackets);
                return;
            }
        }
        c->lastRTPSeq = seq;
        c->lastRTPSeqSet = YES;
        c->lastRTPTS = ts;
    }

    int csrcCount = pkt[0] & 0x0f;
    int offset = 12 + csrcCount * 4;
    if ((pkt[0] >> 4) & 0x01) {
        if (offset + 4 > len) return;
        int extWords = (pkt[offset+2] << 8) | pkt[offset+3];
        offset += 4 + extWords * 4;
    }
    if (offset >= len) return;
    HandleAudioPayload(pkt + offset, len - offset, ts);
}

// v41 CORRECTED sync pull.
//  * The ts reported to AVSync is the PLAY cursor (baseTS + consumedBytes/4),
//    i.e. the media time of the audio we are about to hand to the mic — not
//    the newest decoded frame (lastTS).
//  * adj>0 (audio behind) -> DROP a frame: skip ring bytes AND advance the
//    consumed counter, so the play cursor jumps forward to catch the video.
//  * adj<0 (audio ahead)  -> REPEAT a frame: output extra bytes copied from
//    the previous frame but do NOT advance the consumed counter, so the play
//    cursor stalls and video catches up.
//  * Whole AAC frames only (4096B = 21.33ms), at most one per callback.
- (int)pullPCMInto:(void *)outBuf maxBytes:(int)maxBytes
           abnoise:(int)abnoise echoGuardGain:(float)echoGuardGain {
    AudioCtx *c = gCtx;
    if (!c || !c->ring || !outBuf || maxBytes <= 0) return 0;

    // v42aj: reload target-latency config (~1s) and cap the ring fill.
    // Root cause of "picture fast / sound slow": decoder writes at line rate
    // with no pacing -> ring sits at full 4s -> injected audio is 4s behind
    // the zero-buffered in-place picture. Video lag (max ~0.6s) can never
    // compensate. Fast-forward the stale head so latency = targetFillBytes.
    if ((++c->bufCfgTick % 50) == 0) [self reloadAudioBufConfig];
    if (c->targetFillBytes > 0) {
        pthread_mutex_lock(&c->ringLock);
        size_t over = (c->ringFill > c->targetFillBytes)
                    ? (c->ringFill - c->targetFillBytes) : 0;
        if (over >= 4) {
            over -= over % 4;                       // whole stereo frames only
            c->ringR = (c->ringR + over) % c->ringBytes;
            c->ringFill -= over;
            c->consumedBytes += (uint64_t)over;     // keep media time consistent
        }
        pthread_mutex_unlock(&c->ringLock);
    }

    // v42q SYNC UNIT FIX + SMOOTHED CORRECTION
    // AVSync's "frame" is an AAC access unit = 1024 samples = 4096 bytes
    // (s16 stereo) = 21.33ms. v41 applied it in one 4096B jump -> 21ms
    // waveform break = audible "da-da". v42p wrongly treated the unit as a
    // 4-byte sample frame -> 1024x too little correction -> drift never
    // converged ("still a bit out of sync").
    // FIX: keep the correct AAC-frame magnitude, but spread each correction
    // across many small 512B (2.67ms) steps via an accumulator. Total
    // correction is unchanged (sync converges) while each join is <3ms.

    // --- PLAY cursor BEFORE this pull = media time of the audio we're about
    // to emit. Anchor on baseTS (first decoded AU). 4 bytes = 1 sample = 1 tick.
    uint64_t playTS = 0;
    if (c->baseTSSet) playTS = c->baseTS + (uint64_t)(c->consumedBytes / 4);
    int adj = [[AVSync shared] noteAudioConsumedAndTakeAdjustment:playTS];

    // v42ae: RING DIAGNOSTIC — find the structural cause of "picture fast /
    // sound slow". This is the injection consumer (guaranteed to be called).
    // fillMs = queued audio not yet played; if large, audio plays far behind
    // the newest video frame (which is displayed with zero buffering) => a
    // FIXED picture-ahead gap that drop/repeat can never converge (it just
    // oscillates, as v42(10) proved). Log every ~2000 pulls (~42s... actually
    // ~21ms/pull => every 2000 = ~42s), plus the first few.
    {
        static int s_ringLog = 0;
        if (s_ringLog <= 5 || (s_ringLog % 2000) == 0) {
            size_t fill = c->ringFill;
            uint64_t latums = (uint64_t)fill / 4;                 // stereo sample frames
            double fillMs = (double)latums / 48.0;                // @48kHz
            AOLog("RING pull#%d fill=%zu (%.1fms) consumed=%llu baseTS=%llu playTS=%llu adj=%d\n",
                  s_ringLog, fill, fillMs,
                  (unsigned long long)c->consumedBytes,
                  (unsigned long long)c->baseTS,
                  (unsigned long long)playTS, adj);
        }
        s_ringLog++;
    }

    // pending signed correction in bytes (+ drop, - repeat), shared across pulls
    static int s_corrRemain = 0;
    s_corrRemain += adj * 4096;
    if (s_corrRemain >  8192) s_corrRemain =  8192;   // cap runaway (max 2 AAC frames)
    if (s_corrRemain < -8192) s_corrRemain = -8192;
    int stepBytes = 0;
    if (s_corrRemain > 0)      { stepBytes =  s_corrRemain > 512 ?  512 :  s_corrRemain; }
    else if (s_corrRemain < 0) { stepBytes =  s_corrRemain < -512 ? -512 :  s_corrRemain; }
    s_corrRemain -= stepBytes;
    int adjBytes = stepBytes;                          // always a multiple of 4

    pthread_mutex_lock(&c->ringLock);
    // DROP: skip exactly adjBytes, advance play cursor (media time jumps).
    if (adjBytes > 0) {
        if ((size_t)adjBytes <= c->ringFill) {
            c->ringR = (c->ringR + (size_t)adjBytes) % c->ringBytes;
            c->ringFill -= (size_t)adjBytes;
            c->consumedBytes += (uint64_t)adjBytes;
        } else {
            adjBytes = 0;
        }
    }
    // REPEAT: reserve tail capacity so n + repeat never exceeds maxBytes.
    int room = maxBytes;
    if (adjBytes < 0) {
        room += adjBytes;                 // adjBytes is negative
        if (room < 4) room = 4;
    }
    int n = (int)(c->ringFill < (size_t)room ? c->ringFill : (size_t)room);
    n -= (n % 4);                         // whole stereo frames only
    if (n > 0) {
        size_t r = c->ringR;
        size_t first = c->ringBytes - r;
        if ((size_t)n <= first) {
            memcpy(outBuf, (uint8_t *)c->ring + r, (size_t)n);
        } else {
            memcpy(outBuf, (uint8_t *)c->ring + r, first);
            memcpy((uint8_t *)outBuf + first, c->ring, (size_t)n - first);
        }
        c->ringR = (r + (size_t)n) % c->ringBytes;
        c->ringFill -= (size_t)n;
        c->consumedBytes += (uint64_t)n;        // normal play advances cursor
    }
    // REPEAT: copy the tail we just emitted; play cursor must NOT advance.
    if (adjBytes < 0 && n > 0) {
        int rep = -adjBytes;
        int tailRoom = maxBytes - n;
        if (rep > tailRoom) rep = tailRoom;
        rep -= (rep % 4);
        if (rep > 0) {
            memcpy((uint8_t *)outBuf + n, (uint8_t *)outBuf + n - rep, (size_t)rep);
            n += rep;
        }
    }
    pthread_mutex_unlock(&c->ringLock);

    // v42u: abnoise dither is DISABLED on the injection path. The "音频底噪
    // 浮动" panel slider was originally an anti-detection VISUAL gimmick, but
    // v41 accidentally wired it as ±N white-noise dither on the PCM that
    // VIEWERS hear. That is a broadband "ci-la / hiss" added to every sample —
    // and it explains why the local speaker dump (a different path) was clean
    // while viewers heard grit. v24 (the known-good build) adds NO dither.
    // Echo-guard ducking (policy 2) is kept; dither is forced OFF regardless
    // of the saved panel state so a stale abnoise=3 cannot reintroduce it.
    if (n > 0) V41FXApplyPCM((int16_t *)outBuf, n, 0, echoGuardGain);

    // v42w: FULL-BUFFER DE-CLICK. Data proof from v42v inject dump (the exact
    // PCM viewers receive): 86 isolated click steps in 12s, jump up to 41801
    // (near full-scale sign flip), spaced exactly 1024/2048 samples = AAC frame
    // boundaries. orig/monitor/rec dumps have ZERO isolated clicks. They are
    // the drop/repeat splice points: v42r's smoother only looked at d[0] (block
    // head), but splices land INSIDE the block (outBuf+n for repeat, or after
    // a mid-block drop) — all 86 leaked through as audible "ci-la/da-da".
    //
    // Fix: scan EVERY frame in the block. A genuine splice is an ISOLATED step
    // (big jump, but both neighbours smooth); music transients are clusters and
    // are left untouched. Repair each isolated step with a 1ms decaying ramp,
    // and carry the previous block's tail across the block boundary.
    if (n >= 4) {
        static int16_t s_lastFrame[2] = {0, 0};
        static int     s_seamReady = 0;
        int16_t *d = (int16_t *)outBuf;
        int frames = n / 4;
        const int TH   = 2500;   // min step to consider a click
        const int NEAR = 1000;   // neighbours must be smoother than this
        const int RAMP = 48;     // 1ms repair window
        for (int i = 0; i < frames; i++) {
            int16_t pL, pR;
            if (i == 0) { pL = s_lastFrame[0]; pR = s_lastFrame[1]; }
            else        { pL = d[(i-1)*2];     pR = d[(i-1)*2+1]; }
            int jumpL = (int)d[i*2]   - (int)pL;
            int jumpR = (int)d[i*2+1] - (int)pR;
            if (!s_seamReady) continue;          // first-ever block: no reference
            int isolated = 1;
            if (i > 0) {
                int ppL = (i >= 2) ? (int)d[(i-2)*2]   : (int)s_lastFrame[0];
                int ppR = (i >= 2) ? (int)d[(i-2)*2+1] : (int)s_lastFrame[1];
                int pjL = (int)d[(i-1)*2]   - ppL;
                int pjR = (int)d[(i-1)*2+1] - ppR;
                int njL = (i+1 < frames) ? (int)d[(i+1)*2]   - (int)d[i*2]   : 0;
                int njR = (i+1 < frames) ? (int)d[(i+1)*2+1] - (int)d[i*2+1] : 0;
                if (abs(pjL) >= NEAR || abs(pjR) >= NEAR ||
                    abs(njL) >= NEAR || abs(njR) >= NEAR) isolated = 0;
            }
            if (isolated && (abs(jumpL) > TH || abs(jumpR) > TH)) {
                int nf = RAMP;
                if (i + nf > frames) nf = frames - i;
                for (int f = 0; f < nf; f++) {
                    float w = 1.0f - (float)f / (float)nf;
                    int ol  = (int)d[(i+f)*2]   - (int)(jumpL * w);
                    int orr = (int)d[(i+f)*2+1] - (int)(jumpR * w);
                    d[(i+f)*2]   = (int16_t)(ol  < -32768 ? -32768 : (ol  > 32767 ? 32767 : ol));
                    d[(i+f)*2+1] = (int16_t)(orr < -32768 ? -32768 : (orr > 32767 ? 32767 : orr));
                }
                i += nf - 1;   // skip the repaired window
            }
        }
        s_seamReady = 1;
        s_lastFrame[0] = d[(frames-1)*2];
        s_lastFrame[1] = d[(frames-1)*2+1];
    }

    if (adj != 0 && n > 0)
        AOLog("AVSYNC apply adj=%d playTS=%llu out=%d drift=%.1fms\n",
              adj, (unsigned long long)playTS, n, [[AVSync shared] driftMilliseconds]);
    return n;
}

- (int)pullPCMInto:(void *)outBuf maxBytes:(int)maxBytes {
    // Legacy wrapper: neutral effects, no dither, no duck.
    return [self pullPCMInto:outBuf maxBytes:maxBytes abnoise:0 echoGuardGain:1.0f];
}

// v42 speaker monitor -------------------------------------------------------
- (void)setMonitorEnabled:(BOOL)on {
    AudioCtx *c = gCtx;
    if (!c) return;
    pthread_mutex_lock(&c->ringLock);
    c->monEnabled = on ? YES : NO;
    if (!on) { c->monR = 0; c->monW = 0; c->monFill = 0; }
    pthread_mutex_unlock(&c->ringLock);
    AOLog("MONITOR ring enabled=%d\n", on);
}

- (int)readMonitorPCM:(void *)outBuf maxBytes:(int)maxBytes {
    AudioCtx *c = gCtx;
    if (!c || !c->monRing || !outBuf || maxBytes <= 0) return 0;
    pthread_mutex_lock(&c->ringLock);
    int n = (int)(c->monFill < (size_t)maxBytes ? c->monFill : (size_t)maxBytes);
    n -= (n % 4);  // whole stereo s16 frames
    if (n > 0) {
        size_t r = c->monR;
        size_t first = c->monBytes - r;
        if ((size_t)n <= first) {
            memcpy(outBuf, (uint8_t *)c->monRing + r, (size_t)n);
        } else {
            memcpy(outBuf, (uint8_t *)c->monRing + r, first);
            memcpy((uint8_t *)outBuf + first, c->monRing, (size_t)n - first);
        }
        c->monR = (r + (size_t)n) % c->monBytes;
        c->monFill -= (size_t)n;
    }
    pthread_mutex_unlock(&c->ringLock);
    return n;
}

// v42e: monitor-ring fill (bytes), for start pre-roll gating.
- (int)monitorFillBytes {
    AudioCtx *c = gCtx;
    if (!c) return 0;
    pthread_mutex_lock(&c->ringLock);
    int f = (int)c->monFill;
    pthread_mutex_unlock(&c->ringLock);
    return f;
}

- (void)feedAACAccessUnit:(const uint8_t *)au length:(size_t)len rtpTS:(uint64_t)ts {
    AudioCtx *c = gCtx;
    if (!c || !c->stream) return;   // v42b: USB 路径下解码器尚未就绪时直接丢弃
    DecodeAU(c, au, len, ts);
}

- (uint64_t)lastAudioRTPTS { return gCtx ? gCtx->lastTS : 0; }

- (void)resetAudio {
    AudioCtx *c = gCtx;
    if (!c) return;
    pthread_mutex_lock(&c->ringLock);
    c->ringR = 0; c->ringW = 0; c->ringFill = 0;
    // v41 sync: re-anchor the play cursor on reconnect.
    c->baseTSSet = NO; c->baseTS = 0; c->consumedBytes = 0;
    // v42y: reset RTP dedup on reconnect (new stream may restart seq/TS).
    c->lastRTPSeqSet = NO; c->lastRTPSeq = 0; c->lastRTPTS = 0; c->dupRTPPackets = 0;
    pthread_mutex_unlock(&c->ringLock);
    [[AVSync shared] reset];
    if (c->conv) AudioConverterReset(c->conv);
    if (c->stream) AudioFileStreamParseBytes(c->stream, 0, NULL, kAudioFileStreamParseFlag_Discontinuity);
}

- (int)targetLatencyMs {
    AudioCtx *c = gCtx;
    if (!c) return 500;
    // 192 bytes = 1ms of s16 stereo @48kHz
    return (int)(c->targetFillBytes / 192);
}

- (int)decodedAudioFrames { return gCtx ? gCtx->decodedFrames : 0; }
- (int)audioRTSPackets { return gCtx ? gCtx->rtpPackets : 0; }
- (NSString *)audioLastError { return gCtx ? gCtx->lastError : nil; }

@end
