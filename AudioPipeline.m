//
//  AudioPipeline.m
//  v33 unified
//
//  RTSP audio track: mpeg4-generic / AAC-hbr, config=1190 (AAC-LC 48kHz 2ch),
//  sizelength=13, indexlength=3, indexdeltalength=3 (from SDP fmtp).
//  RTP payload (RFC 3640 / RFC 6416):
//    [AU-headers-length:2 bytes big-endian, in BITS]
//    [AU headers: ceil(bits/8) bytes]
//    [AU payloads concatenated]
//  Each AU is one AAC access unit (raw AAC, no ADTS). We feed it to
//  AudioConverter with the AudioSpecificConfig derived from config=0x1190.
//

#import "AudioPipeline.h"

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

// ---------- ADTS helper: build an ADTS header for one raw AAC frame ----------
// We decode via AudioConverter fed with a magic-cookie ASBD. An alternative
// (more robust across iOS versions) is to wrap each raw AU in ADTS and let
// AudioFileStream/AudioConverter parse it. We use the ASBD cookie path since
// the config is fixed and known.

typedef struct {
    AudioConverterRef conv;
    AudioStreamBasicDescription inASBD;
    AudioStreamBasicDescription outASBD;

    // PCM ring buffer (interleaved s16)
    int16_t *ring;
    size_t   ringBytes;     // capacity in bytes
    size_t   ringW;         // write pos (bytes)
    size_t   ringR;         // read pos (bytes)
    size_t   ringFill;      // bytes available
    pthread_mutex_t ringLock;

    uint64_t lastTS;        // RTP ts (48k) of last sample handed out
    int decodedFrames;
    int rtpPackets;
    int convErrors;
    NSString *lastError;

    // AU reassembly scratch
    uint8_t *auData;
    size_t   auCap;
} AudioCtx;

static AudioCtx *gCtx = NULL;

// Parse the 2-byte AudioSpecificConfig from config=0x1190.
// 0x1190 = 0001 0001 1001 0000
//   audioObjectType = 5 bits = 00010 = 2  (AAC LC)
//   samplingFreqIdx = 4 bits = 0011  = 3  (48000)
//   channelConfig   = 4 bits = 0010  = 2  (stereo)
// ASC bytes for AudioConverter magic cookie = {0x11, 0x90}.
static void BuildASC(uint8_t out[2]) {
    out[0] = 0x11;
    out[1] = 0x90;
}

static OSStatus AACInputProc(AudioConverterRef inAudioConverter,
                             UInt32 *ioNumberDataPackets,
                             AudioBufferList *ioData,
                             AudioStreamPacketDescription **outASPD,
                             void *inUserData) {
    AudioCtx *ctx = (AudioCtx *)inUserData;
    if (!ctx || !ctx->auData || ctx->auCap == 0) {
        *ioNumberDataPackets = 0;
        ioData->mBuffers[0].mDataByteSize = 0;
        return noErr;
    }
    // One AudioConverter call consumes the whole AU as one packet.
    UInt32 want = *ioNumberDataPackets;
    if (want > 1) want = 1;
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = 2;
    ioData->mBuffers[0].mData = ctx->auData;
    ioData->mBuffers[0].mDataByteSize = (UInt32)ctx->auCap;
    *ioNumberDataPackets = 1;
    if (outASPD) *outASPD = NULL;
    return noErr;
}

static void EnsureAudioCtx(void) {
    if (gCtx) return;
    AudioCtx *c = (AudioCtx *)calloc(1, sizeof(AudioCtx));
    gCtx = c;

    // Output: interleaved s16, 48000Hz, 2ch
    c->outASBD.mSampleRate = 48000;
    c->outASBD.mFormatID = kAudioFormatLinearPCM;
    c->outASBD.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    c->outASBD.mBytesPerPacket = 4;   // 2ch * 2 bytes
    c->outASBD.mFramesPerPacket = 1;
    c->outASBD.mBytesPerFrame = 4;
    c->outASBD.mChannelsPerFrame = 2;
    c->outASBD.mBitsPerChannel = 16;

    // Input: AAC-LC, 48000Hz, 2ch
    c->inASBD.mSampleRate = 48000;
    c->inASBD.mFormatID = kAudioFormatMPEG4AAC;
    c->inASBD.mFormatFlags = 0;
    c->inASBD.mBytesPerPacket = 0;
    c->inASBD.mFramesPerPacket = 1024;
    c->inASBD.mBytesPerFrame = 0;
    c->inASBD.mChannelsPerFrame = 2;
    c->inASBD.mBitsPerChannel = 0;

    OSStatus st = AudioConverterNew(&c->inASBD, &c->outASBD, &c->conv);
    if (st != noErr || !c->conv) {
        c->lastError = [NSString stringWithFormat:@"conv_new=%d", (int)st];
        AOLog("AUDIO conv new FAIL status=%d\n", (int)st);
        return;
    }
    uint8_t asc[2];
    BuildASC(asc);
    st = AudioConverterSetProperty(c->conv, kAudioConverterDecompressionMagicCookie,
                                   sizeof(asc), asc);
    AOLog("AUDIO conv created=%p magiccookie status=%d asc=%02x%02x\n",
          c->conv, (int)st, asc[0], asc[1]);

    c->ringBytes = 48000 * 2 * 2 * 4;  // 4 seconds of stereo s16
    c->ring = (int16_t *)malloc(c->ringBytes);
    c->auCap = 8192;
    c->auData = (uint8_t *)malloc(c->auCap);
    pthread_mutex_init(&c->ringLock, NULL);
}

// Decode one raw AAC access unit into PCM and append to ring.
static void DecodeAU(AudioCtx *c, const uint8_t *au, size_t auLen, uint64_t rtpTS) {
    if (!c->conv || auLen == 0) return;
    if (auLen > c->auCap) {
        free(c->auData);
        c->auData = (uint8_t *)malloc(auLen);
        c->auCap = auLen;
    }
    memcpy(c->auData, au, auLen);

    // Output buffer: one AAC-LC frame = 1024 frames * 2ch * 2 bytes = 4096
    const int outBytes = 1024 * 2 * 2;
    int16_t *pcm = (int16_t *)malloc(outBytes);

    AudioBufferList outBuf;
    outBuf.mNumberBuffers = 1;
    outBuf.mBuffers[0].mNumberChannels = 2;
    outBuf.mBuffers[0].mData = pcm;
    outBuf.mBuffers[0].mDataByteSize = outBytes;

    UInt32 packets = 1;
    OSStatus st = AudioConverterFillComplexBuffer(c->conv, AACInputProc, c,
                                                   &packets, &outBuf, NULL);
    if ((st == noErr || st == 1) && outBuf.mBuffers[0].mDataByteSize > 0) {
        size_t nbytes = outBuf.mBuffers[0].mDataByteSize;
        pthread_mutex_lock(&c->ringLock);
        // If ring would overflow, drop oldest.
        if (c->ringFill + nbytes > c->ringBytes) {
            size_t drop = c->ringFill + nbytes - c->ringBytes;
            c->ringR = (c->ringR + drop) % c->ringBytes;
            c->ringFill -= drop;
        }
        size_t w = c->ringW;
        size_t first = c->ringBytes - w;
        if (nbytes <= first) {
            memcpy((uint8_t *)c->ring + w, pcm, nbytes);
        } else {
            memcpy((uint8_t *)c->ring + w, pcm, first);
            memcpy((uint8_t *)c->ring, pcm + first, nbytes - first);
        }
        c->ringW = (w + nbytes) % c->ringBytes;
        c->ringFill += nbytes;
        c->lastTS = rtpTS;
        c->decodedFrames++;
        pthread_mutex_unlock(&c->ringLock);
        if (c->decodedFrames <= 3 || c->decodedFrames % 300 == 0) {
            AOLog("AUDIO decoded frames=%d auLen=%zu pcmBytes=%zu ts=%llu fill=%zu\n",
                  c->decodedFrames, auLen, nbytes,
                  (unsigned long long)rtpTS, c->ringFill);
        }
    } else {
        c->convErrors++;
        if (c->convErrors <= 8 || c->convErrors % 200 == 0) {
            AOLog("AUDIO decode ERR status=%d auLen=%zu errs=%d\n",
                  (int)st, auLen, c->convErrors);
        }
    }
    free(pcm);
}

// Parse RFC 3640 AU headers for mpeg4-generic.
// fmtp: sizelength=13 indexlength=3 indexdeltalength=3
// AU-header bits = 13 + 3 + 3 = 19, padded to 24 bits (3 bytes) per AU.
// AU-headers-length field gives total header bits (e.g. 19 for one AU).
static void HandleAudioPayload(const uint8_t *payload, int payloadLen, uint64_t rtpTS) {
    AudioCtx *c = gCtx;
    if (!c || payloadLen < 2) return;
    c->rtpPackets++;

    int auHeaderBits = (payload[0] << 8) | payload[1];
    int pos = 2;
    if (auHeaderBits <= 0 || auHeaderBits > payloadLen * 8) {
        // Some senders omit AU headers: treat the whole payload as one AU.
        if (payloadLen > 2) {
            if (c->rtpPackets <= 3) AOLog("AUDIO no-AU-header, raw len=%d\n", payloadLen);
            DecodeAU(c, payload, (size_t)payloadLen, rtpTS);
        }
        return;
    }

    // Number of AU headers. Each AU header is 19 bits in the bitstream but
    // AU-headers-length is the exact bit count, so derive count from it.
    const int AU_BITS = 13 + 3 + 3; // 19
    int auCount = (auHeaderBits + AU_BITS - 1) / AU_BITS;
    if (auCount < 1) auCount = 1;
    size_t headerBytes = (auHeaderBits + 7) / 8;
    if (pos + (int)headerBytes > payloadLen) return;

    // Read AU sizes (13 bits each) from the bitstream. AU-Index(3)/delta(3)
    // follow but we don't need them for sequential AAC.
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
        sizes[i] = (int)v;   // AU-size = actual size (RFC: value is size, some add +1)
        bitPos += 3 + 3;     // skip AU-Index + AU-Index-delta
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
    if (self) EnsureAudioCtx();
    return self;
}

- (void)handleRTPPacket:(const unsigned char *)pkt length:(int)len {
    if (len < 12) return;
    // RTP header length + CSRC + extension
    int csrcCount = pkt[0] & 0x0f;
    int offset = 12 + csrcCount * 4;
    if ((pkt[0] >> 4) & 0x01) {
        if (offset + 4 > len) return;
        int extWords = (pkt[offset+2] << 8) | pkt[offset+3];
        offset += 4 + extWords * 4;
    }
    if (offset >= len) return;
    uint64_t ts = ((uint64_t)pkt[4] << 24) | ((uint64_t)pkt[5] << 16) |
                  ((uint64_t)pkt[6] << 8) | (uint64_t)pkt[7];
    HandleAudioPayload(pkt + offset, len - offset, ts);
}

- (int)pullPCMInto:(void *)outBuf maxBytes:(int)maxBytes {
    AudioCtx *c = gCtx;
    if (!c || !c->ring || !outBuf || maxBytes <= 0) return 0;
    pthread_mutex_lock(&c->ringLock);
    int n = (int)(c->ringFill < (size_t)maxBytes ? c->ringFill : (size_t)maxBytes);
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
    }
    pthread_mutex_unlock(&c->ringLock);
    return n;
}

- (uint64_t)lastAudioRTPTS {
    return gCtx ? gCtx->lastTS : 0;
}

- (void)resetAudio {
    AudioCtx *c = gCtx;
    if (!c) return;
    pthread_mutex_lock(&c->ringLock);
    c->ringR = 0; c->ringW = 0; c->ringFill = 0;
    pthread_mutex_unlock(&c->ringLock);
    if (c->conv) AudioConverterReset(c->conv);
}

- (int)decodedAudioFrames { return gCtx ? gCtx->decodedFrames : 0; }
- (int)audioRTSPackets { return gCtx ? gCtx->rtpPackets : 0; }
- (NSString *)audioLastError { return gCtx ? gCtx->lastError : nil; }

@end
