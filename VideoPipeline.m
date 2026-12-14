//
//  VideoPipeline.m
//  v28video
//
//  RTSP-over-TCP client + RTP/H264 depacketizer + VideoToolbox decoder.
//  Produces replacement CMSampleBuffers from the latest decoded frame.
//

#import "VideoPipeline.h"
#import "AudioPipeline.h"
#import "AVSync.h"   // v42af: video-side A/V alignment (frame hold decision)
#import "PlatformAdapter.h"   // v42am: platform-specific default lag

#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#import <Accelerate/Accelerate.h>

#include <errno.h>
#include <math.h>
#include <netdb.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/select.h>
#include <time.h>
#include <unistd.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define V28_LOG_PATH_MAX 1024

// v42ag video frame queue capacity. Holds up to 16 decoded+scaled frames
// (~0.5s @30fps), enough to lag the picture behind the delayed audio.
#define V42Q_CAP 16

static void V28Log(const char *fmt, ...) {
    const char *home = getenv("HOME");
    char path[V28_LOG_PATH_MAX];
    if (home != NULL && home[0] != '\0') {
        snprintf(path, sizeof(path), "%s/Documents/aweme_v29.txt", home);
    } else {
        snprintf(path, sizeof(path), "/tmp/aweme_v29.txt");
    }
    FILE *fp = fopen(path, "a");
    if (fp == NULL) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fflush(fp);
    fclose(fp);
}

// ---------- little helpers ----------

static int readExact(int fd, void *buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, (char *)buf + got, len - got, 0);
        if (n == 0) return -1;              // peer closed
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        got += (size_t)n;
    }
    return 0;
}

// Read bytes until the double CRLF that terminates an RTSP response header.
// Returns malloc'd buffer (caller frees), sets *usedLen.
static char *readRTSPHeader(int fd, int *usedLen, int maxBytes) {
    size_t cap = 4096;
    if (cap > (size_t)maxBytes) cap = (size_t)maxBytes;
    char *buf = (char *)malloc(cap);
    size_t len = 0;
    while (len + 1 < cap) {
        ssize_t n = recv(fd, buf + len, 1, 0);
        if (n == 0) { free(buf); return NULL; }
        if (n < 0) { if (errno == EINTR) continue; free(buf); return NULL; }
        len += 1;
        buf[len] = '\0';
        if (len >= 4 &&
            buf[len-4] == '\r' && buf[len-3] == '\n' &&
            buf[len-2] == '\r' && buf[len-1] == '\n') {
            break;
        }
    }
    *usedLen = (int)len;
    return buf;
}

static int headerContentLength(const char *hdr) {
    const char *p = strcasestr(hdr, "Content-Length:");
    if (!p) return 0;
    p += strlen("Content-Length:");
    while (*p == ' ' || *p == '\t') p++;
    return atoi(p);
}

static NSString *headerSession(const char *hdr) {
    const char *p = strcasestr(hdr, "Session:");
    if (!p) return nil;
    p += strlen("Session:");
    while (*p == ' ' || *p == '\t') p++;
    const char *end = p;
    while (*end && *end != '\r' && *end != '\n' && *end != ';') end++;
    if (end == p) return nil;
    return [[NSString alloc] initWithBytes:p length:(end - p) encoding:NSUTF8StringEncoding];
}

// ---------- SDP parsing ----------

@interface SDPInfo : NSObject
@property (nonatomic, copy) NSString *videoControl;
@property (nonatomic, copy) NSString *audioControl;
@property (nonatomic, strong) NSData *sps;
@property (nonatomic, strong) NSData *pps;
@end
@implementation SDPInfo
@end

static SDPInfo *parseSDP(NSString *sdp) {
    SDPInfo *info = [SDPInfo new];
    NSArray *lines = [sdp componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    BOOL inVideo = NO;
    BOOL inAudio = NO;
    for (NSString *raw in lines) {
        NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([line hasPrefix:@"m="]) {
            // New media section. Track video and audio separately.
            NSArray *parts = [[line substringFromIndex:2] componentsSeparatedByString:@" "];
            inVideo = (parts.count > 0 && [parts[0] isEqualToString:@"video"]);
            inAudio = (parts.count > 0 && [parts[0] isEqualToString:@"audio"]);
            continue;
        }
        if (inVideo) {
            if ([line hasPrefix:@"a=control:"]) {
                NSString *c = [line substringFromIndex:strlen("a=control:")];
                if (c.length > 0) info.videoControl = c;
            } else if ([line hasPrefix:@"a=fmtp:"]) {
                NSRange r = [line rangeOfString:@"sprop-parameter-sets="];
                if (r.location != NSNotFound) {
                    NSString *tail = [line substringFromIndex:r.location + r.length];
                    NSArray *setParts = [tail componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@", \t\r\n"]];
                    NSMutableArray *decoded = [NSMutableArray array];
                    for (NSString *b64 in setParts) {
                        if (b64.length == 0) continue;
                        NSData *d = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
                        if (d && d.length > 1) [decoded addObject:d];
                        if (decoded.count >= 2) break;
                    }
                    if (decoded.count >= 1) info.sps = decoded[0];
                    if (decoded.count >= 2) info.pps = decoded[1];
                }
            }
        } else if (inAudio) {
            if ([line hasPrefix:@"a=control:"]) {
                NSString *c = [line substringFromIndex:strlen("a=control:")];
                if (c.length > 0) info.audioControl = c;
            }
        }
    }
    return info;
}

// ---------- VideoPipeline ----------

@interface VideoPipeline () {
@public
    int _sock;
    pthread_t _thread;
    int _threadStarted;
    int _state;
    int _decodedFrames;
    int _badFrameStreak;       // consecutive -12909 decode failures
    BOOL _awaitingIDR;         // after decoder rebuild: drop P/B until an IDR arrives
    BOOL _auHasIDR;            // current access unit contains an IDR slice
    int _droppedBFrames;       // B slices skipped (incompatible with iOS VT)
    NSString *_lastError;

    CMVideoFormatDescriptionRef _fmtDesc;
    VTDecompressionSessionRef _vtSession;

    NSMutableData *_frameData;     // length-prefixed NALUs for current access unit
    NSMutableData *_nalBuf;        // current NAL unit reassembly (raw bytes, no prefix)
    uint32_t _curRTPTS;            // RTP timestamp of the access unit being built
    BOOL _haveRTPTS;

    CVImageBufferRef _latestImage; // retained
    uint64_t _latestFrameTS;        // 90kHz RTP TS of the latest decoded frame
    uint64_t _imageGeneration;      // bumped on every NEW decoded frame
    uint64_t _lastScaledGeneration; // generation last scaled into our cache
    // v42af: RTP TS of the frame ACTUALLY written into the camera buffer this
    // callback. Differs from _latestFrameTS when AVSync asks us to repeat
    // (hold) a frame. AVSync must read THIS so its video clock freezes during
    // a hold — otherwise the A/V feedback loop breaks and never converges.
    uint64_t _presentedFrameTS;
    uint64_t _presentedGeneration;
    // Cache of the last OBS frame scaled to camera size. We memcpy this into
    // EVERY camera frame (each callback is a fresh pixel buffer!) so the real
    // camera never leaks through, while only doing vImage scale on new frames.
    uint8_t *_scaledY;  size_t _scaledRowY;
    uint8_t *_scaledC;  size_t _scaledRowC;
    size_t _scaledW, _scaledH;
    // v42ag VIDEO FRAME QUEUE: to compensate the unmeasurable in-app audio
    // processing delay (mic bus -> AEC/AGC -> encode, ~tens of ms), we present
    // a frame that is D decoded frames OLD instead of the newest one. The
    // sequence stays continuous (no repeat/hold jitter): each camera callback
    // advances one queue slot, so the whole picture is simply shifted later in
    // time. This is the only way to align without cutting the audio waveform.
    // Ring of pre-scaled Y/C planes, one per decoded frame slot.
    uint8_t **_qY; uint8_t **_qC;      // [V42Q_CAP] scaled planes
    uint64_t *_qTS;                    // [V42Q_CAP] RTP TS of each slot
    int  _qHead;                       // next slot to write on new decoded frame
    int  _qCount;                      // slots filled so far (<= CAP)
    int  _qDelayFrames;                // how many frames to lag (effective value)
    char _qCfgPath[V28_LOG_PATH_MAX];  // v42ai: cached config path (real sandbox)
    int  _qCfgTick;                    // v42ai: throttle live config re-reads
    // v42ak AUTO alignment: YES = lag auto-computed from audio ring latency +
    // AVSync integral trim; NO = fixed _qDelayFrames from the config file.
    BOOL _qAutoMode;
    int  _qBaseFrames;                 // feed-forward base (audio ms / frame ms)
    int  _qAutoAudioMs;                // cached audio target latency for logging
    // v42aq FROZEN FRAME: last successfully presented OBS frame, preserved
    // across RTSP reconnect / decoder reset. When the queue is empty (no new
    // decoded frame yet), re-present this instead of returning NO — returning
    // NO passes the REAL camera through to the viewer. A brief frozen picture
    // is far better than a camera flash.
    uint8_t *_frozenY; size_t _frozenRowY;
    uint8_t *_frozenC; size_t _frozenRowC;
    size_t  _frozenW, _frozenH;
    uint64_t _frozenTS;
    BOOL    _haveFrozen;
    NSLock *_imageLock;
    NSLock *_stateLock;
    NSString *_rtspURL;

    // v42 source switching / USB direct
    int   _stopFlag;
    int   _sourceKind;     // 1 = RTSP network, 2 = USB TCP listen
    int   _listenSock;
    NSData *_spsData;
    NSData *_ppsData;
}
- (void)decodeAccessUnit;
- (void)setLatestImage:(CVImageBufferRef)img;
- (void)handleRTPPacket:(unsigned char *)pkt length:(int)len;
- (void)appendLengthPrefixed:(const unsigned char *)data length:(size_t)len;
- (void)rtspMain;
- (void)usbMain;
- (void)tsLoop:(int)fd;
- (void)ensureFormatFromSPS:(NSData *)sps pps:(NSData *)pps;
- (void)sendRequest:(int)fd method:(NSString *)method url:(NSString *)url
            headers:(NSString *)extraHeaders cseq:(int)cseq;
@end

static void *RTSPThreadEntry(void *arg);

static void VTOutputCallback(void *refCon,
                             void *frameRefCon,
                             OSStatus status,
                             VTDecodeInfoFlags infoFlags,
                             CVImageBufferRef imageBuffer,
                             CMTime presentationTimeStamp,
                             CMTime presentationDuration) {
    (void)frameRefCon; (void)infoFlags; (void)presentationTimeStamp; (void)presentationDuration;
    VideoPipeline *self = (__bridge VideoPipeline *)refCon;
    if (status == noErr && imageBuffer != NULL) {
        [self setLatestImage:imageBuffer];
        [self noteDecodeResultOK:YES];
    } else {
        V28Log("VT decode callback status=%d img=%p\n", (int)status, imageBuffer);
        [self noteDecodeResultOK:NO];
    }
}

@implementation VideoPipeline

+ (instancetype)sharedPipeline {
    static VideoPipeline *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[VideoPipeline alloc] init]; });
    return inst;
}

// v42ai: live-reload the delay config so editing the file takes effect within
// ~1s WITHOUT restarting WeChat. Uses NSHomeDirectory() (the verified sandbox
// path used by PanelUI/dump code), with getenv("HOME") as fallback. Logs the
// exact path + parsed value so a wrong file location is immediately visible.
// v42ak config semantics (Documents/v42_video_delay_frames.txt):
//   absent / "auto" / "-1"  -> AUTO: lag = (audio buffer ms / 41.7) + trim
//   integer 0..15           -> MANUAL: fixed lag, auto controller disabled
// Either way the file is re-read ~every second, no restart needed.
- (void)reloadDelayConfig {
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *cfg  = [docs stringByAppendingPathComponent:@"v42_video_delay_frames.txt"];
    snprintf(_qCfgPath, sizeof(_qCfgPath), "%s", [cfg fileSystemRepresentation]);

    // v42am: WeChat ignores any stale v42_video_delay_frames.txt (leftover
    // trial values like 10/22 kept overriding the tuned default). Force the
    // built-in fixed 13 frames; other platforms keep the legacy file logic.
    BOOL configLocked = (V41DetectPlatform() == V41PlatformWeChat);
    FILE *fp = configLocked ? NULL : fopen(_qCfgPath, "r");
    char tok[32] = {0};
    int have = 0;
    if (fp) {
        if (fscanf(fp, "%31s", tok) == 1) have = 1;
        fclose(fp);
    }
    NSString *t = [NSString stringWithUTF8String:tok];
    NSString *low = [t lowercaseString];

    // v42am: fully automatic, ZERO user action on WeChat. The measured truth
    // is: WeChat's video path runs ~1s behind its audio path. Its audio buffer
    // default is pre-delayed 1500ms (see AudioPipeline), so the picture must
    // sit at a FIXED 13 frames (~542ms) to meet it. Feeding 1500ms through the
    // old audio->base formula would demand 36 frames — beyond the 15-frame
    // queue — and the controller's +/-4 trim cannot reach that gap either.
    // So on WeChat the built-in default is a fixed 13-frame lag (no file
    // needed). Stale config files are deliberately ignored on WeChat above
    // so leftover trial values cannot undo the tuned default.
    BOOL isWeChat = (V41DetectPlatform() == V41PlatformWeChat);
    BOOL wantAuto;
    if (!have) {
        wantAuto = !isWeChat;   // WeChat: built-in fixed 13; others: auto
    } else {
        wantAuto = [low hasPrefix:@"auto"];
    }
    int manualVal = -1;
    if (isWeChat && !have) {
        manualVal = 13;         // tuned default: 13 frames ~= 542ms @24fps
        static int loggedDefault = 0;
        if (!loggedDefault) {
            V28Log("INPLACE delay WeChat DEFAULT=13 (built-in, no config file needed)\n");
            loggedDefault = 1;
        }
    } else if (!wantAuto) {
        int v = [t intValue];
        if (v == -1) wantAuto = YES;
        else if ([low hasPrefix:@"off"]) manualVal = 0;   // off = no lag, no auto
        else if (v >= 0) {
            // v42al: clamp instead of reject. A value >= V42Q_CAP (e.g. 20)
            // used to leave manualVal=-1 -> lag clamped to 0 -> NO delay at
            // all, the exact opposite of "more lag" the user intended.
            manualVal = (v < V42Q_CAP) ? v : (V42Q_CAP - 1);
        }
    }

    static int lastMode = -1;
    static int lastManual = -999;
    if (wantAuto) {
        if (!_qAutoMode || lastMode != 1) {
            [[AVSync shared] resetAutoAlign];   // fresh integral on mode switch
            V28Log("INPLACE delay AUTO path=%s (audio-lag feed-forward + AVSync trim)\n", _qCfgPath);
        }
        _qAutoMode = YES;
        lastMode = 1;
    } else {
        if (_qAutoMode || manualVal != lastManual) {
            V28Log("INPLACE delay MANUAL=%d path=%s\n", manualVal, _qCfgPath);
        }
        _qAutoMode = NO;
        _qDelayFrames = manualVal;
        lastManual = manualVal;
        lastMode = 0;
    }
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _sock = -1;
        _listenSock = -1;   // v42b: 防止首次 stopSource 误关 fd 0(stdin)
        _state = 0;
        _decodedFrames = 0;
        _imageLock = [NSLock new];
        _stateLock = [NSLock new];
        _frameData = [NSMutableData data];
        _nalBuf = [NSMutableData data];
        _auHasIDR = NO;
        _awaitingIDR = NO;
        _badFrameStreak = 0;
        // v42ah CRASH FIX: allocate the pointer arrays BEFORE indexing them.
        // _qY/_qC are uint8_t** and _qTS is uint64_t*. v42ag wrote _qY[i]
        // here while _qY was still NULL -> EXC_BAD_ACCESS on WeChat launch
        // (user reported immediate 闪退). calloc gives zeroed slots.
        _qY  = (uint8_t **)calloc(V42Q_CAP, sizeof(uint8_t *));
        _qC  = (uint8_t **)calloc(V42Q_CAP, sizeof(uint8_t *));
        _qTS = (uint64_t *)calloc(V42Q_CAP, sizeof(uint64_t));
        for (int i = 0; i < V42Q_CAP; i++) { _qY[i] = NULL; _qC[i] = NULL; _qTS[i] = 0; }
        _qHead = 0; _qCount = 0;
        _qDelayFrames = 12;  // v42ak: default auto base for 500ms audio @24fps
        _qAutoMode = YES;
        _qBaseFrames = 12;
        _qAutoAudioMs = 500;
        _qCfgTick = 0;
        _qCfgPath[0] = '\0';
        [self reloadDelayConfig];
    }
    return self;
}

- (int)decodedFrameCount { return _decodedFrames; }
- (int)rtspState { return _state; }
- (NSString *)lastError { return _lastError; }

- (void)startWithURL:(NSString *)url {
    [self startSource:url];
}

// v42: stop the old source (if any), then launch a new one. Both network and
// USB share this single background thread slot so only one stream is ever
// feeding the decoder/mic at a time.
- (void)startSource:(NSString *)url {
    NSString *captured = [url copy] ?: @"";
    [self stopSource];

    [_stateLock lock];
    _rtspURL = captured;
    _sourceKind = ([captured containsString:@"listen=1"] ||
                   [captured hasPrefix:@"tcp-listen://"]) ? 2 : 1;
    _stopFlag = 0;
    _threadStarted = 1;
    [_stateLock unlock];

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&_thread, &attr, RTSPThreadEntry, (__bridge void *)self);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        V28Log("pthread_create failed rc=%d\n", rc);
        [_stateLock lock]; _threadStarted = 0; [_stateLock unlock];
    } else {
        V28Log("v42 pipeline start kind=%d url=%s\n", _sourceKind, captured.UTF8String);
    }
}

- (void)stopSource {
    [_stateLock lock];
    int wasStarted = _threadStarted;
    _stopFlag = 1;
    if (_sock >= 0) { shutdown(_sock, SHUT_RDWR); close(_sock); _sock = -1; }
    if (_listenSock >= 0) { shutdown(_listenSock, SHUT_RDWR); close(_listenSock); _listenSock = -1; }
    [_stateLock unlock];
    if (!wasStarted) return;
    for (int i = 0; i < 40 && _threadStarted; i++) usleep(50000); // up to 2s
    [self resetDecoderSession];
    _state = 0;
}

static void *RTSPThreadEntry(void *arg) {
    VideoPipeline *self = (__bridge VideoPipeline *)arg;
    int attempt = 0;
    while (!self->_stopFlag) {
        @autoreleasepool {
            V28Log("source session attempt=%d kind=%d\n", ++attempt, self->_sourceKind);
            if (self->_sourceKind == 2) [self usbMain];
            else [self rtspMain];
        }
        if (self->_stopFlag) break;
        // Socket closed / timeout / stream end. Rebuilding on every reconnect
        // guarantees a clean decoder state; keep _latestImage so the camera
        // shows the last frame (no black) during the gap.
        [self resetDecoderSession];
        usleep(500000); // 0.5s backoff
    }
    [self->_stateLock lock];
    self->_threadStarted = 0;
    [self->_stateLock unlock];
    V28Log("source thread exited\n");
    return NULL;
}

- (void)sendRequest:(int)fd method:(NSString *)method url:(NSString *)url
            headers:(NSString *)extraHeaders cseq:(int)cseq {
    NSString *req = [NSString stringWithFormat:
        @"%@ %@ RTSP/1.0\r\nCSeq: %d\r\n%@\r\n",
        method, url, cseq, (extraHeaders ? extraHeaders : @"")];
    const char *s = req.UTF8String;
    ssize_t n = send(fd, s, strlen(s), 0);
    V28Log("RTSP send %s cseq=%d bytes=%zd\n", method.UTF8String, cseq, n);
}

- (void)rtspMain {
    NSString *url = _rtspURL;
    NSURLComponents *comp = [NSURLComponents componentsWithString:url];
    NSString *host = comp.host;
    int port = comp.port.intValue ?: 8555;
    NSString *path = comp.path ?: @"/live/obs";
    if (path.length == 0) path = @"/";

    V28Log("RTSP resolve host=%s port=%d path=%s\n", host.UTF8String, port, path.UTF8String);

    struct hostent *he = gethostbyname(host.UTF8String);
    if (!he) {
        _lastError = @"dns_fail";
        V28Log("RTSP DNS fail\n");
        return;
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { _lastError = @"socket_fail"; return; }
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    memcpy(&addr.sin_addr, he->h_addr_list[0], he->h_length);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        _lastError = @"connect_fail";
        V28Log("RTSP connect fail errno=%d\n", errno);
        close(fd);
        return;
    }
    _sock = fd;
    // v42: let a blocked recv return once per second so source switching can
    // tear this thread down promptly (shutdown() alone is not reliable on iOS).
    struct timeval rcvto = { 1, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvto, sizeof(rcvto));
    V28Log("RTSP connected\n");

    int cseq = 1;

    // OPTIONS
    [self sendRequest:fd method:@"OPTIONS" url:@"*" headers:nil cseq:cseq++];
    int used = 0;
    char *hdr = readRTSPHeader(fd, &used, 65536);
    if (!hdr) { V28Log("RTSP no OPTIONS response\n"); close(fd); return; }
    V28Log("RTSP OPTIONS resp len=%d\n", used);
    free(hdr);

    // DESCRIBE
    [self sendRequest:fd method:@"DESCRIBE" url:url
              headers:@"Accept: application/sdp\r\n" cseq:cseq++];
    int clen = 0;
    hdr = readRTSPHeader(fd, &used, 65536);
    if (!hdr) { V28Log("RTSP no DESCRIBE response\n"); close(fd); return; }
    clen = headerContentLength(hdr);
    V28Log("RTSP DESCRIBE resp len=%d contentLength=%d\n", used, clen);
    char *body = NULL;
    if (clen > 0) {
        body = (char *)malloc(clen + 1);
        if (readExact(fd, body, clen) != 0) {
            V28Log("RTSP SDP body short\n");
            free(body); free(hdr); close(fd); return;
        }
        body[clen] = '\0';
    }
    free(hdr);

    NSString *sdpStr = body ? [NSString stringWithUTF8String:body] : nil;
    SDPInfo *sdp = parseSDP(sdpStr);
    free(body);

    V28Log("RTSP SDP videoControl=%s sps=%lu pps=%lu\n",
           sdp.videoControl.UTF8String ?: "(nil)",
           (unsigned long)sdp.sps.length, (unsigned long)sdp.pps.length);

    if (!sdp.videoControl || !sdp.sps || !sdp.pps) {
        _lastError = @"sdp_missing_params";
        V28Log("RTSP SDP missing control/SPS/PPS\n");
        close(fd);
        return;
    }

    // v42: shared format/session setup (also used by the USB MPEG-TS path).
    [self ensureFormatFromSPS:sdp.sps pps:sdp.pps];
    if (!_fmtDesc || !_vtSession) {
        _lastError = @"fmt_desc_fail";
        close(fd);
        return;
    }

    // SETUP (video track, interleaved 0-1)
    NSString *controlURL = sdp.videoControl;
    if ([controlURL hasPrefix:@"rtsp://"]) {
        // absolute
    } else {
        if ([controlURL hasPrefix:@"/"]) {
            controlURL = [NSString stringWithFormat:@"rtsp://%@:%d%@", host, port, controlURL];
        } else {
            controlURL = [NSString stringWithFormat:@"%@/%@", url, controlURL];
        }
    }
    [self sendRequest:fd method:@"SETUP" url:controlURL
              headers:@"Transport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n" cseq:cseq++];
    hdr = readRTSPHeader(fd, &used, 65536);
    if (!hdr) { V28Log("RTSP no SETUP response\n"); close(fd); return; }
    NSString *session = headerSession(hdr);
    V28Log("RTSP SETUP resp len=%d session=%s\n", used, session.UTF8String ?: "(nil)");
    free(hdr);
    if (!session) { _lastError = @"no_session"; close(fd); return; }

    // SETUP (audio track, interleaved 2-3) - same RTSP session, TCP channel.
    // Audio decode feeds the microphone hook so A/V share one stream+clock.
    if (sdp.audioControl) {
        NSString *aURL = sdp.audioControl;
        if ([aURL hasPrefix:@"rtsp://"]) {
            // absolute
        } else {
            if ([aURL hasPrefix:@"/"]) {
                aURL = [NSString stringWithFormat:@"rtsp://%@:%d%@", host, port, aURL];
            } else {
                aURL = [NSString stringWithFormat:@"%@/%@", url, aURL];
            }
        }
        NSString *aHdr = [NSString stringWithFormat:
            @"Transport: RTP/AVP/TCP;unicast;interleaved=2-3\r\nSession: %@\r\n", session];
        [self sendRequest:fd method:@"SETUP" url:aURL headers:aHdr cseq:cseq++];
        hdr = readRTSPHeader(fd, &used, 65536);
        if (hdr) {
            V28Log("RTSP AUDIO SETUP resp len=%d (ok)\n", used);
            free(hdr);
        } else {
            V28Log("RTSP AUDIO SETUP no response - continuing video-only\n");
        }
        [[AudioPipeline sharedPipeline] resetAudio];
    } else {
        V28Log("RTSP SDP has no audio track\n");
    }

    // PLAY
    NSString *playHdr = [NSString stringWithFormat:@"Session: %@\r\n", session];
    [self sendRequest:fd method:@"PLAY" url:url headers:playHdr cseq:cseq++];
    hdr = readRTSPHeader(fd, &used, 65536);
    if (!hdr) { V28Log("RTSP no PLAY response\n"); close(fd); return; }
    V28Log("RTSP PLAY resp len=%d\n", used);
    free(hdr);

    _state = 2; // playing
    V28Log("RTSP PLAYING, entering RTP loop\n");

    // RTP over TCP interleaved loop
    // v36: MediaMTX closes an RTSP session that sees no RTSP request for
    // ~30-60s even while RTP keeps flowing. Send GET_PARAMETER every 10s from
    // THIS thread (single-threaded: no read/write race) using select timeout.
    unsigned char hdr4[4];
    size_t rtpCount = 0, badHdr = 0;
    uint64_t lastGen = _imageGeneration;
    size_t lastGenRtpCount = 0;
    time_t lastKA = time(NULL);
    int kaCseq = cseq;
    while (1) {
        // v36: send GET_PARAMETER every 10s regardless of data flow (RTP data
        // alone does not count as an RTSP request for MediaMTX's session
        // timeout). Checked on every iteration; cheap time() call.
        time_t now = time(NULL);
        if (now - lastKA >= 10) {
            lastKA = now;
            NSString *ka = [NSString stringWithFormat:
                @"GET_PARAMETER %@ RTSP/1.0\r\nCSeq: %d\r\nSession: %@\r\n\r\n",
                url, ++kaCseq, session];
            const char *ks = ka.UTF8String;
            ssize_t kn = send(fd, ks, strlen(ks), 0);
            V28Log("RTSP keepalive sent cseq=%d bytes=%zd\n", kaCseq, kn);
        }
        if (readExact(fd, hdr4, 4) != 0) { V28Log("RTP loop: socket closed\n"); break; }
        if (hdr4[0] != '$') {
            // v36: this is an RTSP reply (e.g. our keepalive response).
            // Consume the whole header so it doesn't desync the RTP stream.
            char *rh = readRTSPHeader(fd, &used, 65536);
            if (rh) { free(rh); badHdr = 0; continue; }
            badHdr++;
            if (badHdr > 16) { V28Log("RTP loop: too many bad headers, quit\n"); break; }
            continue;
        }
        int channel = hdr4[1];
        int pktLen = (hdr4[2] << 8) | hdr4[3];
        if (pktLen <= 0 || pktLen > 65535) continue;
        unsigned char *pkt = (unsigned char *)malloc(pktLen);
        if (readExact(fd, pkt, pktLen) != 0) { free(pkt); break; }
        rtpCount++;

        if (channel == 0) {
            [self handleRTPPacket:pkt length:pktLen];
        } else if (channel == 2) {
            // Audio track (AAC-HBR) -> PCM ring for the mic hook.
            [[AudioPipeline sharedPipeline] handleRTPPacket:pkt length:pktLen];
        }
        free(pkt);

        if (rtpCount % 500 == 0) {
            V28Log("RTP packets=%lu decoded=%d droppedB=%d\n",
                   (unsigned long)rtpCount, _decodedFrames, _droppedBFrames);
        }
        // Watchdog: if RTP keeps flowing but no new decoded frame has been
        // produced for >3000 packets (~6s), the VT session is wedged. Break out
        // so the thread rebuilds the decoder and reconnects. Otherwise the
        // camera would show a frozen frame forever even though the socket is up.
        if (_imageGeneration != lastGen) {
            lastGen = _imageGeneration;
            lastGenRtpCount = rtpCount;
        } else if (rtpCount - lastGenRtpCount > 12000) {
            // With synchronous decode the session cannot wedge; a long gap just
            // means a run of bad source frames. Reconnect to resync the stream,
            // but require a much longer gap (was 3000) to avoid needless resets.
            V28Log("RTP watchdog: no decoded frame for %lu packets, reconnect\n",
                   (unsigned long)(rtpCount - lastGenRtpCount));
            break;
        }
    }

    _state = 3;
    _lastError = @"rtp_loop_end";
    V28Log("RTSP loop ended, packets=%lu decoded=%d\n",
           (unsigned long)rtpCount, _decodedFrames);
    close(fd);
    _sock = -1;
}

// Decode one unsigned Exp-Golomb code from an RBSP bitstream.
// Returns the code value and advances *bitPos. Returns -1 on overflow.
static int readUE(const unsigned char *buf, size_t len, int *bitPos) {
    int zeros = 0;
    while (*bitPos < (int)(len * 8)) {
        int bit = (buf[*bitPos >> 3] >> (7 - (*bitPos & 7))) & 1;
        (*bitPos)++;
        if (bit) break;
        if (++zeros > 32) return -1;
    }
    if (*bitPos > (int)(len * 8)) return -1;
    unsigned int suffix = 0;
    for (int i = 0; i < zeros; i++) {
        if (*bitPos >= (int)(len * 8)) return -1;
        int bit = (buf[*bitPos >> 3] >> (7 - (*bitPos & 7))) & 1;
        suffix = (suffix << 1) | bit;
        (*bitPos)++;
    }
    return (int)((1u << zeros) - 1 + suffix);
}

// Determine whether a VCL NALU (nal_type 1 or 5) is a B slice by parsing
// slice_type from the slice header. B slices are non-reference (verified:
// 810/810 B frames had nal_ref_idc=0) and are the sole cause of iOS
// VideoToolbox -12909 on this High-profile stream (64.6% of frames are B).
// Dropping them is safe: P/I frames never reference B frames.
// arg nal points at the nal header byte; nalLen includes it.
static BOOL isBSlice(const unsigned char *nal, size_t nalLen) {
    if (nalLen < 3) return NO;
    int nalType = nal[0] & 0x1f;
    if (nalType != 1 && nalType != 5) return NO; // only VCL slices
    // Build RBSP by removing emulation-prevention bytes (0x00 0x00 0x03).
    unsigned char rbsp[64];
    size_t rlen = 0, zeros = 0;
    for (size_t i = 1; i < nalLen && rlen < sizeof(rbsp); i++) {
        unsigned char b = nal[i];
        if (zeros >= 2 && b == 0x03) { zeros = 0; continue; }
        rbsp[rlen++] = b;
        zeros = (b == 0) ? zeros + 1 : 0;
    }
    if (rlen < 2) return NO;
    int bitPos = 0;
    if (readUE(rbsp, rlen, &bitPos) < 0) return NO; // first_mb_in_slice
    int st = readUE(rbsp, rlen, &bitPos);           // slice_type
    if (st < 0) return NO;
    int base = (st <= 4) ? st : st - 5;   // 0..4 and 5..9 repeat P/B/I/SP/SI
    return (base == 1);                   // slice_type B (1 or 6)
}

- (void)appendLengthPrefixed:(const unsigned char *)data length:(size_t)len {
    if (len == 0) return;
    unsigned char prefix[4];
    prefix[0] = (len >> 24) & 0xff;
    prefix[1] = (len >> 16) & 0xff;
    prefix[2] = (len >> 8) & 0xff;
    prefix[3] = len & 0xff;
    [_frameData appendBytes:prefix length:4];
    [_frameData appendBytes:data length:len];
}

- (void)handleRTPPacket:(unsigned char *)pkt length:(int)len {
    if (len < 12) return;
    int marker = (pkt[1] >> 7) & 0x01;
    uint32_t ts = ((uint32_t)pkt[4] << 24) | ((uint32_t)pkt[5] << 16) |
                  ((uint32_t)pkt[6] << 8) | (uint32_t)pkt[7];

    // Frame boundary is the RTP marker bit ONLY. Verified by packet capture:
    // MediaMTX emits exactly one marker per access unit (1440 markers = 1440
    // frames). RTP timestamps are NOT monotonic here because OBS encodes B
    // frames: 479 of 1440 AUs had the timestamp go BACKWARD inside the frame.
    // The old "ts != _curRTPTS" rule split those AUs in half -> malformed
    // samples -> VT -12909 on ~1/3 of frames. Marker is the correct boundary.
    (void)ts;

    // RTP header length + CSRC + extension
    int csrcCount = pkt[0] & 0x0f;
    int offset = 12 + csrcCount * 4;
    if ((pkt[0] >> 4) & 0x01) { // extension bit
        if (offset + 4 > len) return;
        int extWords = (pkt[offset+2] << 8) | pkt[offset+3];
        offset += 4 + extWords * 4;
    }
    if (offset >= len) return;

    unsigned char *payload = pkt + offset;
    int payloadLen = len - offset;
    if (payloadLen < 1) return;

    uint8_t nalType = payload[0] & 0x1f;

    // IDR (nal_type=5) sets _auHasIDR so the decoder can resync on a clean
    // keyframe after a bad-data streak (see decodeAccessUnit).

    if (nalType == 28) {
        // FU-A: fragments of ONE NALU. Accumulate raw bytes with NO length
        // prefix, then emit ONE 4-byte prefix when the NALU completes.
        // (Emitting a prefix per fragment produces malformed data -> VT -12909.)
        if (payloadLen < 2) return;
        uint8_t fuHeader = payload[1];
        uint8_t realType = fuHeader & 0x1f;
        if (realType == 5) _auHasIDR = YES;
        BOOL start = (fuHeader & 0x80) != 0;
        BOOL end   = (fuHeader & 0x40) != 0;
        uint8_t reconstructed = (payload[0] & 0xe0) | realType;
        if (start) {
            [_nalBuf setLength:0];
            [_nalBuf appendBytes:&reconstructed length:1];
        }
        if (_nalBuf.length > 0 && payloadLen > 2) {
            [_nalBuf appendBytes:(payload + 2) length:(payloadLen - 2)];
        }
        if (end && _nalBuf.length > 1) {
            if (isBSlice(_nalBuf.bytes, _nalBuf.length)) {
                _droppedBFrames++;
            } else {
                [self appendLengthPrefixed:_nalBuf.bytes length:_nalBuf.length];
            }
            [_nalBuf setLength:0];
        }
        if (marker) { _curRTPTS = ts; _haveRTPTS = YES; }
        if (marker && _frameData.length > 0) [self decodeAccessUnit];
    } else if (nalType == 24) {
        // STAP-A aggregation: each contained NAL is a complete NALU -> own prefix.
        int pos = 1;
        while (pos + 2 <= payloadLen) {
            int nalLen = (payload[pos] << 8) | payload[pos+1];
            pos += 2;
            if (nalLen <= 0 || pos + nalLen > payloadLen) break;
            uint8_t innerType = payload[pos] & 0x1f;
            if (innerType == 5) _auHasIDR = YES;
            if (innerType == 7 || innerType == 8) { // skip in-band SPS/PPS
                // no-op
            } else if (isBSlice(payload + pos, nalLen)) {
                _droppedBFrames++;
            } else {
                [self appendLengthPrefixed:(payload + pos) length:nalLen];
            }
            pos += nalLen;
        }
        if (marker) { _curRTPTS = ts; _haveRTPTS = YES; }
        if (marker && _frameData.length > 0) [self decodeAccessUnit];
    } else {
        // Single complete NALU (IDR/slice). v42: in-band parameter sets can
        // also arrive on RTP; keep the decoder if they change.
        if (nalType == 7 || nalType == 8) {
            NSData *set = [NSData dataWithBytes:payload length:payloadLen];
            if (nalType == 7) _spsData = set; else _ppsData = set;
            if (_spsData && _ppsData) [self ensureFormatFromSPS:_spsData pps:_ppsData];
            return;
        }
        if (isBSlice(payload, payloadLen)) return; // drop non-reference B slice
        if (nalType == 5) _auHasIDR = YES;
        [self appendLengthPrefixed:payload length:payloadLen];
        if (marker) { _curRTPTS = ts; _haveRTPTS = YES; }
        if (marker && _frameData.length > 0) [self decodeAccessUnit];
    }
}

- (void)decodeAccessUnit {
    if (_frameData.length == 0) { _auHasIDR = NO; return; }
    // After B slices are dropped, an AU may contain only SEI/AUD/filler NALUs.
    // Feeding a sample with no VCL slice to VideoToolbox yields -12909. Scan
    // the length-prefixed NALUs: require at least one VCL slice (nal 1 or 5).
    {
        BOOL hasVCL = NO;
        const unsigned char *p = _frameData.bytes;
        NSUInteger off = 0, total = _frameData.length;
        while (off + 4 <= total) {
            unsigned int nl = ((unsigned int)p[off] << 24) | ((unsigned int)p[off+1] << 16) |
                               ((unsigned int)p[off+2] << 8) | p[off+3];
            off += 4;
            if (nl == 0 || off + nl > total) break;
            int t = p[off] & 0x1f;
            if (t == 1 || t == 5) { hasVCL = YES; break; }
            off += nl;
        }
        if (!hasVCL) {
            _droppedBFrames++;
            [_frameData setLength:0];
            _auHasIDR = NO;
            return;
        }
    }
    if (!_vtSession) { [_frameData setLength:0]; _auHasIDR = NO; return; }

    // v30 "rebuild + wait IDR" recovery was REMOVED. Packet capture proved the
    // -12909 errors were NOT a poisoned reference chain: they were split access
    // units caused by the old timestamp-based frame boundary breaking on OBS's
    // non-monotonic B-frame timestamps. Rebuilding on every bad streak only
    // discarded ~2/3 of otherwise-good frames and invalidated the decoder over
    // and over. With marker-based framing the samples are well-formed, so just
    // decode every AU straight through.
    _auHasIDR = NO;

    CMBlockBufferRef blockBuf = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault,
        (void *)_frameData.bytes,
        _frameData.length,
        kCFAllocatorNull,
        NULL, 0, _frameData.length,
        kCMBlockBufferAssureMemoryNowFlag | kCMBlockBufferAlwaysCopyDataFlag,
        &blockBuf);
    if (st != noErr || !blockBuf) {
        V28Log("CMBlockBufferCreate failed status=%d\n", (int)st);
        [_frameData setLength:0];
        return;
    }

    CMSampleBufferRef sampleBuf = NULL;
    CMTime ts = CMTimeMake(_decodedFrames, 90000);
    CMSampleTimingInfo timing = { kCMTimeInvalid, ts, kCMTimeInvalid };
    size_t sampleSize = _frameData.length;
    st = CMSampleBufferCreateReady(
        kCFAllocatorDefault, blockBuf, _fmtDesc,
        1, 1, &timing, 1, &sampleSize, &sampleBuf);
    CFRelease(blockBuf);
    if (st != noErr || !sampleBuf) {
        V28Log("CMSampleBufferCreate failed status=%d\n", (int)st);
        [_frameData setLength:0];
        return;
    }

    // Synchronous decode: with async decode, a run of -12909 bad frames piles
    // up in VT's internal queue and wedges the session (it stops emitting
    // callbacks forever). Decoding synchronously makes bad frames return
    // immediately instead of poisoning the queue, so the session stays alive.
    // 720x1280 @24fps hardware decode is fast enough to do inline.
    VTDecodeFrameFlags flags = 0;
    st = VTDecompressionSessionDecodeFrame(_vtSession, sampleBuf, flags, NULL, NULL);
    CFRelease(sampleBuf);
    [_frameData setLength:0];

    if (st != noErr) {
        V28Log("VT decode frame status=%d\n", (int)st);
        // -12903 = session invalid. Rebuild in place so subsequent frames
        // keep decoding instead of the picture freezing forever.
        // (Throttle: at most one rebuild per bad submit burst.)
        if (st == -12903 || st == -12906 || st == -12911) {
            static uint64_t lastRebuildGen = 0;
            if (_decodedFrames == 0 || _decodedFrames > lastRebuildGen) {
                lastRebuildGen = _decodedFrames;
                [self rebuildSessionInPlace];
            }
        }
    } else {
        _decodedFrames++;
        if (_decodedFrames <= 3 || _decodedFrames % 150 == 0) {
            V28Log("VT submitted frame=%d auBytes=%lu\n",
                   _decodedFrames, (unsigned long)sampleSize);
        }
    }
}

// ---------------- v42 shared format setup / USB MPEG-TS -------------------
- (void)ensureFormatFromSPS:(NSData *)sps pps:(NSData *)pps {
    if (!sps || !pps || sps.length == 0 || pps.length == 0) return;
    NSData *newSPS = [sps copy], *newPPS = [pps copy];
    if (_fmtDesc && _vtSession && [_spsData isEqualToData:newSPS] && [_ppsData isEqualToData:newPPS]) return;

    const uint8_t *ps[2] = { newSPS.bytes, newPPS.bytes };
    size_t sizes[2] = { newSPS.length, newPPS.length };
    CMVideoFormatDescriptionRef newDesc = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
        NULL, 2, ps, sizes, 4, &newDesc);
    if (st != noErr || !newDesc) {
        V28Log("VT format desc ERR=%d\n", (int)st);
        return;
    }
    if (_vtSession) {
        // v42b: 异步帧未 drain 就 Invalidate 会 EXC_BAD_ACCESS
        VTDecompressionSessionWaitForAsynchronousFrames(_vtSession);
        VTDecompressionSessionInvalidate(_vtSession);
        CFRelease(_vtSession);
        _vtSession = NULL;
    }
    if (_fmtDesc) CFRelease(_fmtDesc);
    _fmtDesc = newDesc;
    _spsData = newSPS;
    _ppsData = newPPS;

    NSDictionary *dst = @{
        (__bridge id)kCVPixelBufferPixelFormatTypeKey:
            @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    };
    VTDecompressionOutputCallbackRecord cb;
    cb.decompressionOutputCallback = VTOutputCallback;
    cb.decompressionOutputRefCon = (__bridge void *)self;
    st = VTDecompressionSessionCreate(NULL, _fmtDesc, NULL,
                                      (__bridge CFDictionaryRef)dst, &cb, &_vtSession);
    V28Log("VT session create status=%d session=%p\n", (int)st, _vtSession);
}

- (void)ingestAnnexBNalu:(const uint8_t *)nal length:(size_t)len {
    if (!nal || len < 2) return;
    int type = nal[0] & 0x1f;
    if (type == 7 || type == 8) {
        NSData *set = [NSData dataWithBytes:nal length:len];
        if (type == 7) _spsData = set; else _ppsData = set;
        if (_spsData && _ppsData) [self ensureFormatFromSPS:_spsData pps:_ppsData];
        return;
    }
    if (type == 9 || type == 6) return;    // AUD / SEI carry no picture data
    if (isBSlice(nal, len)) { _droppedBFrames++; return; }
    if (type == 5) _auHasIDR = YES;
    [self appendLengthPrefixed:nal length:len];
}

- (void)finishVideoAccessUnit {
    if (!_haveRTPTS) { _curRTPTS = 0; _haveRTPTS = YES; }
    if (_frameData.length > 0) [self decodeAccessUnit];
}

typedef struct {
    int pmtPID;
    int videoPID;
    int audioPID;
    NSMutableData *videoPES;
    NSMutableData *audioPES;
    uint64_t videoPTS;
    uint64_t audioPTS;
} TSDemux;

static inline uint64_t TSPESPTS(const uint8_t *p) {
    if (!p || (p[6] & 0x30) == 0) return 0;
    return (((uint64_t)(p[9]  >> 1) & 0x07) << 30) |
           ((uint64_t)p[10] << 22) |
           (((uint64_t)(p[11] >> 1) & 0x7f) << 15) |
           ((uint64_t)p[12] << 7) |
           ((uint64_t)(p[13] >> 1) & 0x7f);
}

static void TSProcessPES(VideoPipeline *vp, TSDemux *ts, int pid) {
    NSMutableData *pes = (pid == ts->videoPID) ? ts->videoPES : ts->audioPES;
    if (!pes || pes.length < 9) { [pes setLength:0]; return; }
    const uint8_t *p = pes.bytes;
    if (!(p[0] == 0 && p[1] == 0 && p[2] == 1)) { [pes setLength:0]; return; }
    int hlen = p[8];
    NSUInteger start = 9 + (NSUInteger)hlen;
    if (start >= pes.length) { [pes setLength:0]; return; }
    const uint8_t *payload = p + start;
    NSUInteger n = pes.length - start;
    uint64_t pts90 = (pes.length >= 14) ? TSPESPTS(p) : 0;

    if (pid == ts->videoPID) {
        // Annex-B NAL units. SPS/PPS are repeated on every keyframe by the
        // PC helper (-bsf:v dump_extra=freq=keyframe), so this is self-starting.
        NSUInteger i = 0, nalStart = NSNotFound;
        for (i = 0; i + 2 < n; i++) {
            BOOL sc3 = (payload[i] == 0 && payload[i+1] == 0 && payload[i+2] == 1);
            BOOL sc4 = (i + 3 < n && payload[i] == 0 && payload[i+1] == 0 &&
                        payload[i+2] == 0 && payload[i+3] == 1);
            if (sc3 || sc4) {
                if (nalStart != NSNotFound) {
                    NSUInteger end = i;
                    while (end > nalStart && payload[end-1] == 0) end--;
                    if (end > nalStart) [vp ingestAnnexBNalu:payload+nalStart length:end-nalStart];
                }
                nalStart = i + (sc4 ? 4 : 3);
                i += (sc4 ? 3 : 2);
            }
        }
        if (nalStart != NSNotFound && nalStart < n) {
            [vp ingestAnnexBNalu:payload+nalStart length:n-nalStart];
        }
        if (pts90) { vp->_curRTPTS = pts90; vp->_haveRTPTS = YES; }
        [vp finishVideoAccessUnit];
    } else {
        // ADTS AAC frames inside the audio PES.
        uint64_t ts48 = (uint64_t)(pts90 * 16 / 3);
        NSUInteger i = 0;
        while (i + 7 <= n) {
            if (payload[i] != 0xff || (payload[i+1] & 0xf0) != 0xf0) { i++; continue; }
            int flen = ((payload[i+3] & 0x03) << 11) | (payload[i+4] << 3) |
                       ((payload[i+5] >> 5) & 0x07);
            if (flen < 8 || i + (NSUInteger)flen > n) { i++; continue; }
            [[AudioPipeline sharedPipeline] feedAACAccessUnit:payload+i+7
                                                       length:(size_t)(flen-7) rtpTS:ts48];
            ts48 += 1024;
            i += (NSUInteger)flen;
        }
    }
    [pes setLength:0];
}

static void TSParsePAT(const uint8_t *p, NSUInteger n, TSDemux *ts) {
    if (n < 12 || p[0] != 0x00) return;
    int end = 3 + (((p[1] & 0x0f) << 8) | p[2]) - 4;
    for (int off = 8; off + 4 <= end && off + 4 <= (int)n; off += 4) {
        int prog = (p[off] << 8) | p[off+1];
        int pid = ((p[off+2] & 0x1f) << 8) | p[off+3];
        if (prog != 0) { ts->pmtPID = pid; break; }
    }
}

static void TSParsePMT(const uint8_t *p, NSUInteger n, TSDemux *ts) {
    if (n < 16 || p[0] != 0x02) return;
    int pil = ((p[10] & 0x0f) << 8) | p[11];
    int end = 3 + (((p[1] & 0x0f) << 8) | p[2]) - 4;
    int off = 12 + pil;
    while (off + 5 <= end && off + 5 <= (int)n) {
        int type = p[off];
        int pid = ((p[off+1] & 0x1f) << 8) | p[off+2];
        int esil = ((p[off+3] & 0x0f) << 8) | p[off+4];
        if (type == 0x1b || type == 0x24) ts->videoPID = pid;
        else if (type == 0x0f || type == 0x11) ts->audioPID = pid;
        off += 5 + esil;
    }
}

- (void)usbMain {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { _lastError = @"usb_socket_fail"; return; }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(8556);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 ||
        listen(fd, 2) != 0) {
        _lastError = @"usb_bind_fail";
        V28Log("USB listen bind ERR errno=%d\n", errno);
        close(fd);
        return;
    }
    [_stateLock lock]; _listenSock = fd; [_stateLock unlock];
    _state = 1;
    V28Log("USB listening on 0.0.0.0:8556\n");

    while (!_stopFlag) {
        fd_set rset;
        FD_ZERO(&rset); FD_SET(fd, &rset);
        struct timeval tv = { 1, 0 };
        int rr = select(fd + 1, &rset, NULL, NULL, &tv);
        if (rr <= 0) continue;
        if (_stopFlag) break;
        int cli = accept(fd, NULL, NULL);
        if (cli < 0) continue;
        struct timeval rcvto = { 1, 0 };
        setsockopt(cli, SOL_SOCKET, SO_RCVTIMEO, &rcvto, sizeof(rcvto));
        V28Log("USB client connected\n");
        [self tsLoop:cli];
        close(cli);
        if (_stopFlag) break;
    }
    close(fd);
    [_stateLock lock]; _listenSock = -1; [_stateLock unlock];
}

- (void)tsLoop:(int)fd {
    TSDemux ts;
    memset((void *)&ts, 0, sizeof(ts));
    ts.videoPES = [NSMutableData data];
    ts.audioPES = [NSMutableData data];

    unsigned char pkt[188];
    size_t filled = 0;
    int aligned = 0;
    NSUInteger packetNo = 0;
    while (!_stopFlag) {
        ssize_t got = recv(fd, pkt + filled, 188 - filled, 0);
        if (got == 0) break;
        if (got < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            break;
        }
        filled += (size_t)got;
        if (filled < 188) continue;

        if (!aligned) {
            if (pkt[0] == 0x47) aligned = 1;
            else {
                memmove(pkt, pkt + 1, 187);
                filled = 187;
                continue;
            }
        }
        if (pkt[0] != 0x47) { filled = 0; aligned = 0; continue; }
        filled = 0;
        packetNo++;

        int pusi = (pkt[1] >> 6) & 0x01;
        int pid = ((pkt[1] & 0x1f) << 8) | pkt[2];
        int afc = (pkt[3] >> 4) & 0x03;
        const uint8_t *payload = pkt + 4;
        NSUInteger plen = 184;
        if (afc & 2) {
            NSUInteger alen = pkt[4];
            payload += 1 + alen;
            plen = (alen <= 183) ? (184 - 1 - alen) : 0;
        }
        if (!(afc & 1) || plen == 0) continue;

        if (pid == 0) { TSParsePAT(payload, plen, &ts); continue; }
        if (pid == ts.pmtPID) { TSParsePMT(payload, plen, &ts); continue; }
        if (pid != ts.videoPID && pid != ts.audioPID) continue;

        NSMutableData *pes = (pid == ts.videoPID) ? ts.videoPES : ts.audioPES;
        if (pusi) {
            TSProcessPES(self, &ts, pid);
            [pes appendBytes:payload length:plen];
        } else if (pes.length > 0 && pes.length < (1 << 20)) {
            [pes appendBytes:payload length:plen];
        }
        if (packetNo % 2000 == 0)
            V28Log("USB packets=%lu vpid=%d apid=%d frames=%d\n",
                   (unsigned long)packetNo, ts.videoPID, ts.audioPID, _decodedFrames);
    }
    [ts.videoPES setLength:0];
    [ts.audioPES setLength:0];
    _state = 3;
}

- (BOOL)rebuildSessionInPlace {
    // Called from inside the RTP thread when DecodeFrame returns -12903
    // (session became invalid, e.g. iOS reclaimed the decoder under memory
    // pressure or contention with the other library's decoder). Rebuild a
    // fresh session from the SPS/PPS format description we already parsed —
    // no need to drop the RTSP stream.
    if (_vtSession) {
        VTDecompressionSessionInvalidate(_vtSession);
        CFRelease(_vtSession);
        _vtSession = NULL;
    }
    if (!_fmtDesc) return NO;
    NSDictionary *dst = @{
        (__bridge id)kCVPixelBufferPixelFormatTypeKey:
            @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    };
    VTDecompressionOutputCallbackRecord cb;
    cb.decompressionOutputCallback = VTOutputCallback;
    cb.decompressionOutputRefCon = (__bridge void *)self;
    OSStatus st = VTDecompressionSessionCreate(NULL, _fmtDesc, NULL,
                                               (__bridge CFDictionaryRef)dst,
                                               &cb, &_vtSession);
    V28Log("VT session REBUILD status=%d session=%p\n", (int)st, _vtSession);
    _badFrameStreak = 0;
    // No "wait for IDR" gating: the decoder is fed complete, well-formed AUs
    // (marker-based framing), so it can resume decoding immediately.
    return (st == noErr && _vtSession != NULL);
}

// Callback thread only counts; all session mutation happens on the RTP thread
// in decodeAccessUnit to avoid racing VTDecompressionSessionInvalidate.
- (void)noteDecodeResultOK:(BOOL)ok {
    if (ok) {
        if (_badFrameStreak > 0) {
            V28Log("decode recovered after %d bad frames\n", _badFrameStreak);
            _badFrameStreak = 0;
        }
    } else {
        if (_badFrameStreak < 1000) _badFrameStreak++;
    }
}

- (void)resetDecoderSession {
    if (_vtSession) {
        // Drain any pending async frames before invalidating.
        VTDecompressionSessionWaitForAsynchronousFrames(_vtSession);
        VTDecompressionSessionInvalidate(_vtSession);
        CFRelease(_vtSession);
        _vtSession = NULL;
    }
    if (_fmtDesc) {
        CFRelease(_fmtDesc);
        _fmtDesc = NULL;
    }
    [_frameData setLength:0];
    [_nalBuf setLength:0];
    // v42ag: drop stale queued frames on reconnect so the lag starts fresh.
    [_imageLock lock];
    _qHead = 0; _qCount = 0;
    _presentedFrameTS = 0;
    [_imageLock unlock];
    V28Log("VT session reset (decoder rebuilt on next connect)\n");
}

- (void)setLatestImage:(CVImageBufferRef)img {
    if (!img) return;
    CFRetain(img);
    [_imageLock lock];
    if (_latestImage) CFRelease(_latestImage);
    _latestImage = img;
    _latestFrameTS = _haveRTPTS ? _curRTPTS : 0;
    _imageGeneration++;
    [_imageLock unlock];
}

- (BOOL)copyLatestFrameIntoPixelBuffer:(CVPixelBufferRef)dst {
    if (!dst) return NO;
    // v42ah CRASH FIX: defensive lazy allocation. Guards EVERY _qY[0]/_qY[i]/
    // _qTS[i] access below even if this instance was created outside -init.
    if (!_qY || !_qC || !_qTS) {
        _qY  = (uint8_t **)calloc(V42Q_CAP, sizeof(uint8_t *));
        _qC  = (uint8_t **)calloc(V42Q_CAP, sizeof(uint8_t *));
        _qTS = (uint64_t *)calloc(V42Q_CAP, sizeof(uint64_t));
    }
    // v42ai: live-reload delay config ~once per second so editing the file
    // takes effect without restarting WeChat.
    if (++_qCfgTick >= 30) { _qCfgTick = 0; [self reloadDelayConfig]; }
    OSType df = CVPixelBufferGetPixelFormatType(dst);
    size_t dw = CVPixelBufferGetWidth(dst), dh = CVPixelBufferGetHeight(dst);
    BOOL d420 = (df == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                 df == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    if (!d420 || CVPixelBufferGetPlaneCount(dst) < 2) return NO;

    [_imageLock lock];
    CVImageBufferRef src = _latestImage;
    uint64_t gen = _imageGeneration;
    uint64_t srcTS = _latestFrameTS;
    if (src) CFRetain(src);
    [_imageLock unlock];

    // v42ag VIDEO FRAME QUEUE — real fix for "picture fast / sound slow".
    // The audio injected at the mic bus still travels through WeChat's
    // unmeasurable capture/AEC/encode chain (~tens of ms) before viewers hear
    // it, while the video is written in-place with no such delay. We cannot
    // touch the audio waveform (that caused the ci-la noise), so instead we
    // present a frame D decoded frames OLD. The queue keeps every frame in
    // order — each camera callback advances one slot — so the picture just
    // shifts later in time: continuous, no hold/repeat jitter, no real-camera
    // leak (Step 2 still writes every callback).

    // Step 1: a NEW decoded frame arrived -> scale it into the next queue slot.
    if (src && gen != _lastScaledGeneration) {
        OSType sf = CVPixelBufferGetPixelFormatType(src);
        size_t sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src);
        BOOL s420 = (sf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                     sf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
        if (s420 && CVPixelBufferGetPlaneCount(src) >= 2 && sw > 0 && sh > 0) {
            // (Re)allocate the whole ring if camera size changed.
            if (_scaledW != dw || _scaledH != dh || _qY[0] == NULL) {
                for (int i = 0; i < V42Q_CAP; i++) {
                    free(_qY[i]); free(_qC[i]);
                    _qY[i] = _qC[i] = NULL;
                }
                _scaledRowY = dw;
                _scaledRowC = (dw/2) * 2; // CbCr interleaved: 2 bytes per 2x2 block column
                for (int i = 0; i < V42Q_CAP; i++) {
                    _qY[i] = (uint8_t *)malloc(_scaledRowY * dh);
                    _qC[i] = (uint8_t *)malloc(_scaledRowC * (dh/2));
                    _qTS[i] = 0;
                }
                _scaledW = dw; _scaledH = dh;
                _qHead = 0; _qCount = 0;
                V28Log("INPLACE queue alloc %zux%zu cap=%d\n", dw, dh, V42Q_CAP);
            }
            int slot = _qHead;
            CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
            vImage_Buffer sy = { CVPixelBufferGetBaseAddressOfPlane(src, 0),
                sh, sw, CVPixelBufferGetBytesPerRowOfPlane(src, 0) };
            vImage_Buffer dy = { _qY[slot], dh, dw, _scaledRowY };
            vImage_Error e1 = vImageScale_Planar8(&sy, &dy, NULL, kvImageNoFlags);
            vImage_Buffer sc = { CVPixelBufferGetBaseAddressOfPlane(src, 1),
                sh/2, sw/2, CVPixelBufferGetBytesPerRowOfPlane(src, 1) };
            vImage_Buffer dc = { _qC[slot], dh/2, dw/2, _scaledRowC };
            vImage_Error e2 = vImageScale_CbCr8(&sc, &dc, NULL, kvImageNoFlags);
            CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
            if (e1 == kvImageNoError && e2 == kvImageNoError) {
                _qTS[slot] = srcTS;
                _qHead = (slot + 1) % V42Q_CAP;
                if (_qCount < V42Q_CAP) _qCount++;
                _lastScaledGeneration = gen;
            } else {
                V28Log("INPLACE scale err luma=%d chroma=%d\n", (int)e1, (int)e2);
            }
        }
    }
    if (src) CFRelease(src);

    // Step 2: pick the presented slot = newest written minus lag frames.
    // v42ak AUTO: base lag is derived from the ACTUAL physical audio ring
    // latency (so changing v42_audio_buffer_ms.txt re-aligns the picture by
    // itself), and AVSync adds a slow +/-4 frame integral trim from measured
    // drift. Manual 0..15 from the config file still overrides everything.
    if (_qCount <= 0 || _qY[0] == NULL || _scaledW != dw || _scaledH != dh) {
        // v42aq: queue empty during RTSP reconnect / decoder warm-up. Instead
        // of returning NO (which leaks the real camera to the viewer), present
        // the last good OBS frame frozen. New frames refill the queue and we
        // resume live automatically — no camera flash, no viewer-visible gap.
        [_imageLock lock];
        BOOL hf = _haveFrozen;
        uint64_t fts = _frozenTS;
        [_imageLock unlock];
        if (hf) {
            CVPixelBufferLockBaseAddress(dst, 0);
            uint8_t *dyB = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 0);
            size_t dyR = CVPixelBufferGetBytesPerRowOfPlane(dst, 0);
            uint8_t *dcB = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 1);
            size_t dcR = CVPixelBufferGetBytesPerRowOfPlane(dst, 1);
            for (size_t r = 0; r < _frozenH; r++)
                memcpy(dyB + r*dyR, _frozenY + r*_frozenRowY, _frozenW);
            size_t cBytes = (_frozenW/2) * 2;
            for (size_t r = 0; r < _frozenH/2; r++)
                memcpy(dcB + r*dcR, _frozenC + r*_frozenRowC, cBytes);
            CVPixelBufferUnlockBaseAddress(dst, 0);
            _presentedFrameTS = fts;   // freeze the video clock too
            static int fzLog = 0;
            if (++fzLog <= 3 || fzLog % 150 == 0)
                V28Log("INPLACE FREEZE (queue empty, no camera leak) size=%zux%zu fTS=%llu\n",
                       _frozenW, _frozenH, (unsigned long long)fts);
            return YES;
        }
        return NO;  // never had a frame yet (startup) — nothing to freeze
    }
    int trim = 0;
    if (_qAutoMode) {
        int aMs = [[AudioPipeline sharedPipeline] targetLatencyMs];
        if (aMs < 50) aMs = 50;
        if (aMs > 4000) aMs = 4000;
        _qAutoAudioMs = aMs;
        // OBS is 24fps => one frame = 41.67ms (90000/24 = 3750 RTP ticks).
        int base = (int)floor((double)aMs / (1000.0/24.0) + 0.5);
        // v42al: the queue can only hold V42Q_CAP-1 lag frames (~625ms @24fps).
        // Audio buffer can be set up to 4000ms; beyond the queue's reach the
        // picture physically cannot follow and the log would otherwise still
        // read "base=15" as if aligned. Warn once per value so the user knows
        // the real limit instead of chasing a ghost "picture fast" symptom.
        int capFrames = V42Q_CAP - 1;
        if (base > capFrames) {
            static int lastWarnMs = -1;
            if (aMs != lastWarnMs) {
                V28Log("INPLACE WARN audio buffer %dms exceeds video queue max ~%dms; "
                       "picture cannot fully follow, lower v42_audio_buffer_ms.txt\n",
                       aMs, (int)(capFrames * (1000.0/24.0)));
                lastWarnMs = aMs;
            }
            base = capFrames;
        }
        _qBaseFrames = base;
        trim = [[AVSync shared] autoTrimFrames];
        _qDelayFrames = base + trim;
    }
    int lag = _qDelayFrames;
    if (lag < 0) lag = 0;
    if (lag > V42Q_CAP - 1) lag = V42Q_CAP - 1;
    if (lag > _qCount - 1) lag = _qCount - 1;   // during warm-up, clamp
    int present = (_qHead - 1 - lag + V42Q_CAP) % V42Q_CAP;
    uint8_t *py = _qY[present], *pc = _qC[present];
    _presentedFrameTS = _qTS[present];
    _presentedGeneration = present;

    // CRITICAL: every camera callback is a fresh pixel buffer, so write EVERY
    // frame — skipping leaks the real camera through and causes flicker.
    CVPixelBufferLockBaseAddress(dst, 0);
    uint8_t *dyBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 0);
    size_t dyRow = CVPixelBufferGetBytesPerRowOfPlane(dst, 0);
    for (size_t r = 0; r < dh; r++) {
        memcpy(dyBase + r*dyRow, py + r*_scaledRowY, dw);
    }
    uint8_t *dcBase = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 1);
    size_t dcRow = CVPixelBufferGetBytesPerRowOfPlane(dst, 1);
    size_t cBytes = (dw/2) * 2;
    for (size_t r = 0; r < dh/2; r++) {
        memcpy(dcBase + r*dcRow, pc + r*_scaledRowC, cBytes);
    }
    CVPixelBufferUnlockBaseAddress(dst, 0);

    // v42aq: refresh the freeze snapshot from what we just presented, so a
    // later disconnect always has the latest live frame ready to hold.
    [_imageLock lock];
    if (!_frozenY || _frozenW != dw || _frozenH != dh) {
        free(_frozenY); free(_frozenC);
        _frozenRowY = dw;
        _frozenRowC = (dw/2) * 2;
        _frozenY = (uint8_t *)malloc(_frozenRowY * dh);
        _frozenC = (uint8_t *)malloc(_frozenRowC * (dh/2));
        _frozenW = dw; _frozenH = dh;
    }
    if (_frozenY && _frozenC) {
        for (size_t r = 0; r < dh; r++)
            memcpy(_frozenY + r*_frozenRowY, py + r*_scaledRowY, dw);
        for (size_t r = 0; r < dh/2; r++)
            memcpy(_frozenC + r*_frozenRowC, pc + r*_scaledRowC, (dw/2)*2);
        _frozenTS = _presentedFrameTS;
        _haveFrozen = YES;
    }
    [_imageLock unlock];

    static int logN = 0;
    if (++logN <= 3 || logN % 300 == 0) {
        V28Log("INPLACE write dst=%zux%zu gen=%llu qcount=%d lag=%d(auto=%d base=%d trim=%d audioms=%d ad=%.1f) present=%d pTS=%llu\n",
               dw, dh, gen, _qCount, lag, _qAutoMode ? 1 : 0, _qBaseFrames, trim,
               _qAutoAudioMs, [[AVSync shared] alignDriftMilliseconds], present,
               (unsigned long long)_presentedFrameTS);
    }
    return YES;
}

- (uint64_t)latestFrameRTPTS {
    // v42af: report the frame ACTUALLY presented (held frame keeps its old TS),
    // NOT the newest decoded frame. During a hold the video clock must freeze
    // so AVSync's drift converges; reporting the newest TS would make the loop
    // think the picture advanced and it would hold forever / never converge.
    uint64_t ts = 0;
    [_imageLock lock];
    ts = _presentedFrameTS ? _presentedFrameTS : _latestFrameTS;
    [_imageLock unlock];
    return ts;
}

@end
