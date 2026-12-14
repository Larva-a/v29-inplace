//
//  AVSync.m
//  v41-complete  -- CORRECTED alignment engine.
//
//  Why the old version was wrong (all three fixed here):
//   (1) It subtracted raw audioTS/48000 - videoTS/90000. The two RTP axes have
//       INDEPENDENT random origins, so that is a big constant, not drift.
//       -> anchor each axis, calibrate the constant offset over N pairs.
//   (2) Audio used the newest DECODED ts (c->lastTS) while the ring still held
//       unplayed PCM -> audio looked permanently ahead.
//       -> caller now passes the PLAY cursor ts (see AudioPipeline.playTS).
//   (3) Sign was inverted: audio ahead triggered a drop (makes it worse).
//       -> audio ahead => repeat (negative adjustment).
//

#import "AVSync.h"
#import <pthread.h>
#import <math.h>

// Calibration: number of paired samples to average the fixed inter-axis offset.
static const int kCalibSamples = 20;
// Deadband: ignore drift below this (ms) — jitter, not real drift.
// v42r: 12ms was too loose — left a permanent visible A/V lag. Tighten.
static const double kDeadbandMs = 5.0;
// One AAC frame = 1024 samples @48k = 21.33ms.
static const double kFrameMs = 21.3333;
// v42ad: drift beyond this is NOT a real A/V gap — real encoder-buffered skew
// stays within tens of ms. A value of 2000-5000ms (wechat_v42 (9).txt) is a
// FAKE drift produced when the video RTP ts stops arriving but the audio play
// cursor keeps advancing: _videoRel freezes, _audioRel grows => diffMs ramps.
// Acting on it makes the engine issue thousands of one-way repeats -> the
// "ci-la" splice noise viewers hear (local monitor path is unaffected because
// it does not go through AVSync). Freeze correction outside this trust band.
static const double kMaxTrustMs = 150.0;

// v42af VIDEO-SIDE alignment constants. The audio PCM is never cut. Instead
// the picture is slowed by repeating a decoded frame when it runs ahead of
// the sound (drift<0). A single video frame is ~33.3ms (@30fps) — much larger
// than the ~20ms jitter — so we ACCUMULATE sub-frame picture-ahead time and
// only repeat a whole frame when the debt reaches one frame. This avoids the
// per-tick repeat/drop oscillation that made the audio-side engine spin with
// a NET of ~0 (wechat_v42 (10).txt: 6568 corrections, net 48 frames).
// Deadband absorbs the sawtooth jitter; cap bounds the debt after a stall.
static const double kVideoDeadbandMs = 10.0;
static const double kVideoFrameMs = 33.3333;
static const double kVideoDebtCapMs = 200.0;

// v42x "v24 pure audio" mode. Default ON: no drop/repeat, ever. v24 (the
// known-clean build) never cut the waveform — it kept each sample buffer's
// original PTS and let the app's own timeline absorb skew. Our drop/repeat
// correction (applied=872 per 12s on WeChat) was the source of the audible
// splice clicks. When disabled, drift is still measured/logged, but no frames
// are dropped or repeated, so the PCM handed to the mic stays continuous.
// v42ae: DEFAULT OFF again. Data proof (wechat_v42 (10).txt): applied=6568
// with r3308/d3260 — thousands of drop/repeat splices with a NET of only 48
// frames (~0). Pure oscillation: it never converged but created the "ci-la"
// splice noise viewers hear. v24 (the known-clean build) never cut the PCM.
// Correction stays available only by writing "2" to Documents/v24_pure_audio.txt
// for experiments; default is the clean continuous-waveform path.
static BOOL s_correctionEnabled = NO;

// v42af: video-side alignment master switch. Default ON: the picture is slowed
// (frame repeat) to match the untouched audio, instead of cutting the PCM.
// "pure" mode (write "1" to v24_pure_audio.txt) turns BOTH off.
static BOOL s_videoAlignEnabled = YES;

// v42ak: automatic alignment. Default ON. The video queue lag is driven by a
// slow integral controller on the measured A/V drift so the user no longer
// has to hand-edit v42_video_delay_frames.txt. We still never cut audio.
static BOOL s_autoAlignEnabled = YES;
// One video frame at OBS's measured 24fps = 41.7ms (90kHz ts / 3750).
static const double kAutoFrameMs = 41.6667;
// EMA alpha: ~7 video frames to settle; slow enough to reject the 21ms audio
// vs 42ms video sample-rate sawtooth that made the old engine oscillate.
static const double kAutoAlpha = 0.15;
// Deadband: ignore |drift| below this — jitter, not a real gap.
static const double kAutoDeadbandMs = 18.0;
// Wide trust band: a REAL physical gap (500ms ring vs 125ms video lag) can be
// 300-400ms. The legacy 150ms band was tuned for audio splice safety and
// froze exactly the gap we now need to correct. Still reject >1200ms as a
// reconnect glitch / stuck video clock.
static const double kAutoTrustMs = 1200.0;
// Integral state is bounded: at most +/-4 frames of trim on top of the
// feed-forward base lag computed from the audio buffer size.
static const int kAutoTrimMax = 4;
// Cooldown between lag steps (~0.8s at 24fps) prevents hunting.
static const int kAutoCooldownFrames = 20;

// v42ak: internal locked tick — declaration so noteVideoPresented can call it.
@interface AVSync ()
- (void)autoTickLockedWithTS:(uint64_t)videoTS;
@end

@implementation AVSync {
    pthread_mutex_t _lock;

    // anchors (absolute RTP ts of the first sample on each axis)
    uint64_t _videoAnchor;
    uint64_t _audioAnchor;
    BOOL _haveVideo;
    BOOL _haveAudio;

    // relative media time (seconds since anchor)
    double _videoRel;
    double _audioRel;

    // fixed offset between axes, learned during calibration
    double _offsetMs;
    int _calibCount;
    double _calibSum;
    BOOL _calibrated;

    // current signed drift and pending correction
    double _driftMs;
    double _smoothDriftMs; // v42ac: EMA-filtered drift used for the SIGN decision
    BOOL _haveDrift;      // v42ab: have a trusted (non-glitch) drift sample
    int _adjustFrames;
    BOOL _frozen;         // v42ad: video ts stalled or drift untrustworthy -> no drop/repeat
    int  _frozenTicks;    // diagnostics: consecutive frozen recomputes
    int _appliedTotal;   // diagnostics: total frames corrected
    int _repeatTotal;
    int _dropTotal;
    // v42af video-side alignment state
    double _videoDebtMs;  // accumulated picture-ahead time owed as frame repeats
    int _videoRepeats;    // diagnostics: total video frames repeated
    // v42ak automatic-align controller state
    double _autoDriftMs;      // EMA of raw (diff - offset)
    double _autoDebtMs;       // integral of picture-ahead time, in ms
    int    _autoTrimFrames;   // accumulated lag trim, clamped +/-kAutoTrimMax
    int    _autoCooldown;     // frames remaining before another step is allowed
    int    _autoStallTicks;   // consecutive camera frames with no new decoded frame
    int    _autoSteps;        // diagnostics: total lag steps issued
    double _autoBaseMs;       // last fed-forward base lag (audio buffer ms)
    BOOL   _autoHave;         // EMA seeded
    double _autoRefDiffMs;    // diff at controller start; trim corrects CHANGES
    uint64_t _autoLastVideoTS;// presented TS last tick (stall / repeat detector)
}

+ (void)setCorrectionEnabled:(BOOL)on { s_correctionEnabled = on ? YES : NO; }
+ (BOOL)correctionEnabled { return s_correctionEnabled; }
+ (void)setVideoAlignEnabled:(BOOL)on { s_videoAlignEnabled = on ? YES : NO; }
+ (BOOL)videoAlignEnabled { return s_videoAlignEnabled; }
+ (void)setAutoAlignEnabled:(BOOL)on { s_autoAlignEnabled = on ? YES : NO; }
+ (BOOL)autoAlignEnabled { return s_autoAlignEnabled; }

+ (instancetype)shared {
    static AVSync *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[AVSync alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_lock, NULL);
        [self reset];
    }
    return self;
}

- (void)reset {
    pthread_mutex_lock(&_lock);
    _videoAnchor = 0; _audioAnchor = 0;
    _haveVideo = NO; _haveAudio = NO;
    _videoRel = 0; _audioRel = 0;
    _offsetMs = 0; _calibCount = 0; _calibSum = 0; _calibrated = NO;
    _driftMs = 0; _smoothDriftMs = 0; _haveDrift = NO; _adjustFrames = 0;
    _frozen = NO; _frozenTicks = 0;
    _appliedTotal = 0; _repeatTotal = 0; _dropTotal = 0;
    _videoDebtMs = 0; _videoRepeats = 0;
    _autoDriftMs = 0; _autoDebtMs = 0; _autoTrimFrames = 0;
    _autoCooldown = 0; _autoStallTicks = 0; _autoSteps = 0; _autoBaseMs = 0;
    _autoHave = NO; _autoLastVideoTS = 0; _autoRefDiffMs = 0;
    pthread_mutex_unlock(&_lock);
}

// Convert a RTP timestamp on its OWN axis to seconds since its anchor.
// Guard against wrap (32-bit RTP) and non-monotonic jumps by ignoring
// regressions beyond one wrap / large leaps.
static double RelSeconds(uint64_t ts, uint64_t anchor) {
    if (ts >= anchor) {
        uint64_t d = ts - anchor;
        // ignore absurd jumps (> 30s on either axis) — reconnect/discontinuity
        if (d > 30ULL * 90000ULL && d > 30ULL * 48000ULL) return -1.0;
        return (double)d;
    }
    // 32-bit RTP wrap: ts wrapped past 2^32.
    uint64_t wrapped = (0x100000000ULL - anchor) + ts;
    if (wrapped > 0x100000000ULL) return -1.0;
    return (double)wrapped;
}

- (void)noteVideoPresented:(uint64_t)videoRTPTS {
    if (videoRTPTS == 0) return;
    pthread_mutex_lock(&_lock);
    if (!_haveVideo) { _videoAnchor = videoRTPTS; _haveVideo = YES; }
    double sec = RelSeconds(videoRTPTS, _videoAnchor) / 90000.0;
    if (sec >= 0) _videoRel = sec;
    [self recomputeLocked];
    // v42ak: drive the auto-lag controller here, at the video frame cadence,
    // using the RAW drift (recomputeLocked's legacy trust band deliberately
    // freezes big gaps; that guard was for the old audio-splice engine).
    // We must call the internal locked form — do NOT re-lock.
    [self autoTickLockedWithTS:videoRTPTS];
    pthread_mutex_unlock(&_lock);
}

// v42ak — INTERNAL, caller holds _lock. One tick per presented video frame.
- (void)autoTickLockedWithTS:(uint64_t)videoTS {
    if (!s_autoAlignEnabled || !_calibrated || !_haveVideo || !_haveAudio) {
        _autoDebtMs = 0;
        return;
    }
    // A repeated presented TS means the source did not deliver a new frame
    // (stall / hold). Audio keeps advancing while videoRel is frozen, so the
    // drift ramps up as a FAKE gap. Do not integrate during a stall.
    BOOL newFrame = (videoTS != _autoLastVideoTS);
    _autoLastVideoTS = videoTS;
    if (!newFrame) {
        if (++_autoStallTicks > 4) _autoDebtMs = 0;
        return;
    }
    _autoStallTicks = 0;

    double diffMs = (_audioRel - _videoRel) * 1000.0;
    // Do NOT subtract _offsetMs: the legacy calibrator clamps it to +/-40ms
    // and would erase a genuine multi-hundred-ms physical gap. The initial
    // gap is instead absorbed by the feed-forward base lag (audio ring ms).
    // This loop corrects the CHANGE in gap since the controller started, so
    // slow encoder-clock skew / fps mismatch converges while a constant gap
    // never gets "learned away" into doing nothing.
    if (!isfinite(diffMs)) { _autoDebtMs = 0; return; }
    if (!_autoHave) { _autoRefDiffMs = diffMs; _autoDriftMs = 0; _autoHave = YES; }
    double d = diffMs - _autoRefDiffMs;
    if (fabs(d) > kAutoTrustMs) {
        _autoDebtMs = 0;        // reconnect glitch / bogus RTP pair
        return;
    }
    _autoDriftMs = _autoDriftMs * (1.0 - kAutoAlpha) + d * kAutoAlpha;

    // Integral control: picture ahead (drift<0) owes lag; sound ahead owes less.
    double e = _autoDriftMs;
    if (e < -kAutoDeadbandMs)      _autoDebtMs += (-e - kAutoDeadbandMs);
    else if (e > kAutoDeadbandMs)  _autoDebtMs -= (e - kAutoDeadbandMs);
    else                           _autoDebtMs *= 0.8;   // leak inside deadband
    if (_autoDebtMs >  120.0) _autoDebtMs =  120.0;
    if (_autoDebtMs < -120.0) _autoDebtMs = -120.0;

    if (_autoCooldown > 0) _autoCooldown--;
    if (_autoCooldown == 0 && fabs(_autoDebtMs) >= kAutoFrameMs) {
        int step = (_autoDebtMs > 0) ? 1 : -1;
        int nt = _autoTrimFrames + step;
        if (nt >  kAutoTrimMax) nt =  kAutoTrimMax;
        if (nt < -kAutoTrimMax) nt = -kAutoTrimMax;
        if (nt != _autoTrimFrames) {
            _autoTrimFrames = nt;
            _autoDebtMs -= step * kAutoFrameMs;
            _autoSteps++;
            _autoCooldown = kAutoCooldownFrames;
        } else {
            _autoDebtMs = 0;    // saturated: stop accumulating
        }
    }
}

// Public diagnostics / manual override helpers.
- (int)autoVideoLagDeltaForNewFrame:(BOOL)newFrame {
    (void)newFrame;   // ticking happens at noteVideoPresented; kept for API clarity
    pthread_mutex_lock(&_lock);
    int t = _autoTrimFrames;
    pthread_mutex_unlock(&_lock);
    return t;
}
- (double)alignDriftMilliseconds {
    pthread_mutex_lock(&_lock);
    double d = _autoDriftMs;
    pthread_mutex_unlock(&_lock);
    return d;
}
- (int)autoTrimFrames {
    pthread_mutex_lock(&_lock);
    int t = _autoTrimFrames;
    pthread_mutex_unlock(&_lock);
    return t;
}
- (void)resetAutoAlign {
    pthread_mutex_lock(&_lock);
    _autoDriftMs = 0; _autoDebtMs = 0; _autoTrimFrames = 0;
    _autoCooldown = 0; _autoStallTicks = 0; _autoSteps = 0; _autoHave = NO;
    _autoLastVideoTS = 0; _autoRefDiffMs = 0;
    pthread_mutex_unlock(&_lock);
}

- (void)noteAudioConsumed:(uint64_t)audioRTPTS {
    if (audioRTPTS == 0) return;
    pthread_mutex_lock(&_lock);
    if (!_haveAudio) { _audioAnchor = audioRTPTS; _haveAudio = YES; }
    double sec = RelSeconds(audioRTPTS, _audioAnchor) / 48000.0;
    if (sec >= 0) _audioRel = sec;
    [self recomputeLocked];
    pthread_mutex_unlock(&_lock);
}

// Returns +N = drop N stereo frames, -N = repeat N frames, 0 = no change.
// Atomic note+take: correction is handed out once and cleared immediately.
- (int)noteAudioConsumedAndTakeAdjustment:(uint64_t)audioPlayRTPTS {
    if (audioPlayRTPTS == 0) return 0;
    pthread_mutex_lock(&_lock);
    if (!_haveAudio) { _audioAnchor = audioPlayRTPTS; _haveAudio = YES; }
    double sec = RelSeconds(audioPlayRTPTS, _audioAnchor) / 48000.0;
    if (sec >= 0) _audioRel = sec;
    [self recomputeLocked];
    // v42af: AUDIO WAVEFORM IS NEVER CUT. Alignment has moved entirely to the
    // video path (shouldRepeatVideoFrame): we repeat a VIDEO frame to let the
    // picture wait for the sound, so the PCM stays bit-continuous — this is the
    // root cure for the "ci-la" splice noise viewers heard. We still ran
    // recomputeLocked above to keep drift/offset fresh for the video decision
    // and diagnostics, but we hand out NO audio drop/repeat, ever.
    int a = _adjustFrames;
    _adjustFrames = 0;   // never applied twice
    if (!s_correctionEnabled) {
        pthread_mutex_unlock(&_lock);
        return 0;
    }
    // Legacy audio-side correction (opt-in "2" for A/B only). Kept intact so
    // an experiment can still compare the two approaches.
    if (a > 2) a = 2;
    if (a < -2) a = -2;
    if (a != 0) {
        _appliedTotal += abs(a);
        if (a < 0) _repeatTotal += -a; else _dropTotal += a;
    }
    pthread_mutex_unlock(&_lock);
    return a;
}

// v42af: called ONCE per camera video callback, before the pixel buffer is
// written. Returns YES => repeat (hold) the previous decoded frame instead of
// advancing to the newest, so the picture WAITS for the sound. The audio PCM
// is never cut. We accumulate sub-frame picture-ahead time (_videoDebtMs) and
// only hold a whole ~33ms frame when the lead is real and sustained — this is
// what avoids the per-tick repeat/drop oscillation that killed the audio-side
// engine (net ~0 after 6568 corrections). When the sound is ahead we let the
// picture run full speed and burn any accumulated hold debt.
- (BOOL)shouldRepeatVideoFrame {
    pthread_mutex_lock(&_lock);
    BOOL repeat = NO;
    if (s_videoAlignEnabled && _calibrated && _haveVideo && _haveAudio &&
        _haveDrift && !_frozen) {
        double d = _smoothDriftMs;   // <0 = picture ahead of sound
        if (d < -kVideoDeadbandMs) {
            _videoDebtMs += (-d - kVideoDeadbandMs);   // picture ahead -> owe hold
        } else if (d > kVideoDeadbandMs) {
            _videoDebtMs -= (d - kVideoDeadbandMs);    // sound ahead -> burn debt
        }
        if (_videoDebtMs < 0) _videoDebtMs = 0;
        if (_videoDebtMs > kVideoDebtCapMs) _videoDebtMs = kVideoDebtCapMs;
        if (_videoDebtMs >= kVideoFrameMs) {
            _videoDebtMs -= kVideoFrameMs;
            repeat = YES;
            _videoRepeats++;
        }
    } else {
        _videoDebtMs = 0;   // frozen / uncalibrated / pure: no hold, drop debt
    }
    pthread_mutex_unlock(&_lock);
    return repeat;
}

// Called with _lock held. Recompute drift on the COMMON relative timeline.
- (void)recomputeLocked {
    // v42ad: video timestamp stopped arriving (WeChat VIDEO ts gap / stream
    // stall). _videoRel is frozen while _audioRel keeps advancing, so diffMs
    // ramps up 21ms per audio callback and reads as a huge FAKE drift. Any
    // correction here would be a sustained one-way repeat = splice noise for
    // viewers. Freeze: output no adjustment and do not advance the EMA.
    if (!_haveVideo || !_haveAudio) {
        _adjustFrames = 0;
        _haveDrift = NO;            // re-seed EMA when video ts resumes
        if (!_frozen) { _frozen = YES; _frozenTicks = 0; }
        return;
    }

    // raw difference on relative axes (this is now a small, bounded value)
    double diffMs = (_audioRel - _videoRel) * 1000.0;
    if (!isfinite(diffMs) || fabs(diffMs) > 5000.0) {
        // discontinuity: re-anchor both axes on next samples
        _haveVideo = NO; _haveAudio = NO;
        _driftMs = 0; _smoothDriftMs = 0; _haveDrift = NO; _adjustFrames = 0;
        _frozen = YES; _frozenTicks = 0;
        return;
    }

    // Calibration phase: learn the FIXED offset between the two RTP axes.
    // Before this converges we do NOT correct (avoids fighting a constant).
    if (!_calibrated) {
        // v42ab: OBS B-frames make the video RTP ts non-monotonic; a bad pair
        // can read as |diffMs| of 1-3s. Do NOT let such outliers poison the
        // learned offset (previously dragged it to the -40ms clamp).
        if (fabs(diffMs) > 250.0) { _driftMs = 0; _adjustFrames = 0; return; }
        _calibSum += diffMs;
        _calibCount++;
        if (_calibCount >= kCalibSamples) {
            _offsetMs = _calibSum / (double)_calibCount;
            // v42r: cap the learned offset so startup lag (audio ring not yet
            // full while video advances) cannot be absorbed as "clock skew".
            // A large real A/V gap must stay visible as drift and be corrected;
            // otherwise the system "thinks" it is aligned and never catches up
            // -> permanent "picture fast, sound slow".
            if (_offsetMs > 40.0)  _offsetMs = 40.0;
            if (_offsetMs < -40.0) _offsetMs = -40.0;
            _calibrated = YES;
        }
        _driftMs = 0;
        _adjustFrames = 0;
        return;
    }

    // drift relative to the learned constant. Positive = audio ahead.
    double drift = diffMs - _offsetMs;

    // v42ad TRUST BAND: |drift| beyond kMaxTrustMs is physically impossible
    // for a real encoder-buffered A/V gap. It is the signature of a stalled
    // video ts (fake ramp) or a corrupt RTP pair. Freeze all correction and
    // drop the poisoned EMA state; re-anchor once drift returns to normal.
    if (fabs(drift) > kMaxTrustMs) {
        _adjustFrames = 0;
        _frozen = YES; _frozenTicks++;
        _haveDrift = NO;              // next trusted sample re-seeds the EMA
        _smoothDriftMs = 0;
        _driftMs = drift;             // log the (fake) value for diagnostics
        return;
    }
    // Back inside the trust band: clear the diagnostic freeze flag. No anchor
    // reset needed — video RTP ts is continuous across a stall, so once new
    // video frames arrive _videoRel catches up and diffMs is naturally small
    // again. _haveDrift=NO (set on freeze) makes the EMA re-seed on this sample.
    if (_frozen) {
        _frozen = NO; _frozenTicks = 0;
    }

    // v42ab GITCH GUARD: real A/V drift moves smoothly (a few ms per video
    // frame). A jump of >200ms between consecutive reads is a corrupt RTP ts
    // (B-frame reorder / keyframe discontinuity), NOT a real drift. Acting on
    // it makes the engine issue bursts of drop/repeat -> audible clicks AND
    // makes sync worse. Ignore the outlier; keep the last trusted drift.
    if (_haveDrift && fabs(drift - _driftMs) > 200.0) {
        // A corrupt outlier: do NOT update either drift value.
        _adjustFrames = 0;
        return;
    }

    // v42ac DECISION SMOOTHING — the real fix for "picture fast, sound slow".
    //
    // Data proof (wechat_v42 (6).txt): over 12s the engine issued
    // applied=9691 with repeat 6154 / drop 3537 — nearly balanced, so the NET
    // correction was ~zero and drift never converged (stayed 77ms). Root cause:
    // video ts updates at 30fps (33ms steps) but audio play-cursor updates at
    // 47fps (21ms steps). Between video frames _videoRel is frozen while
    // _audioRel keeps advancing, so raw `drift` ramps up then snaps back every
    // video frame (a sawtooth). With a 5ms deadband that sawtooth flips sign
    // constantly -> engine alternates repeat/drop and cancels itself out.
    //
    // Fix: low-pass the drift with an EMA BEFORE the sign decision, so we act
    // on the steady trend, not on the frame-granularity ripple. alpha=0.12:
    // ~8 video frames to settle, still fast enough to track a real A/V gap.
    // Raw _driftMs is kept for the log; _smoothDriftMs drives correction.
    if (!_haveDrift) {
        _smoothDriftMs = drift;                 // first trusted sample: seed EMA
    } else {
        const double alpha = 0.12;
        _smoothDriftMs = _smoothDriftMs * (1.0 - alpha) + drift * alpha;
    }
    _haveDrift = YES;
    _driftMs = drift;

    double decision = _smoothDriftMs;

    if (fabs(decision) <= kDeadbandMs) { _adjustFrames = 0; return; }

    // CORRECT SIGN: audio ahead (decision>0) => repeat frames (negative),
    //               audio behind (decision<0) => drop frames (positive).
    double overMs = fabs(decision) - kDeadbandMs;
    int frames = (int)floor(overMs / kFrameMs);
    if (frames < 1) frames = 1;
    // v42q: AAC-frame units, restored to +/-2 (21-43ms of correction per
    // tick). The caller spreads it over many small steps with an accumulator,
    // so convergence stays fast while each audible join is <1.5ms.
    if (frames > 2) frames = 2;
    _adjustFrames = (decision > 0) ? -frames : frames;
}

- (double)driftMilliseconds {
    pthread_mutex_lock(&_lock);
    double d = _driftMs;
    pthread_mutex_unlock(&_lock);
    return d;
}

- (int)pcmFrameAdjustment {
    pthread_mutex_lock(&_lock);
    int a = _adjustFrames;
    pthread_mutex_unlock(&_lock);
    return a;
}

- (int)consumePCMFrameAdjustment {
    pthread_mutex_lock(&_lock);
    int a = _adjustFrames;
    _adjustFrames = 0;
    pthread_mutex_unlock(&_lock);
    return a;
}

- (NSString *)statusLine {
    pthread_mutex_lock(&_lock);
    double d = _driftMs;
    double sd = _smoothDriftMs;
    double off = _offsetMs;
    int ap = _appliedTotal, rp = _repeatTotal, dp = _dropTotal;
    BOOL cal = _calibrated, hv = _haveVideo, ha = _haveAudio;
    int adj = _adjustFrames;
    BOOL frz = _frozen; int ftk = _frozenTicks;
    double vdebt = _videoDebtMs; int vrep = _videoRepeats;
    BOOL val = s_videoAlignEnabled;
    double ad = _autoDriftMs; int atrim = _autoTrimFrames, asteps = _autoSteps;
    int acool = _autoCooldown, astall = _autoStallTicks;
    BOOL aen = s_autoAlignEnabled;
    pthread_mutex_unlock(&_lock);
    return [NSString stringWithFormat:
            @"sync cal=%d v=%d a=%d drift=%.1fms sm=%.1fms off=%.1fms adj=%d applied=%d(r%d/d%d) corr=%d frz=%d/ft%d val=%d vrep=%d debt=%.1fms auto=%d ad=%.1fms trim=%d steps=%d cool=%d stall=%d",
            cal, hv, ha, d, sd, off, adj, ap, rp, dp, s_correctionEnabled ? 1 : 0, frz ? 1 : 0, ftk,
            val ? 1 : 0, vrep, vdebt, aen ? 1 : 0, ad, atrim, asteps, acool, astall];
}

@end
