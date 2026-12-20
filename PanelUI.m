//
//  PanelUI.m
//  v41 unified - self-drawn floating control panel.
//
//  This panel is 100% our own UIKit window. It does NOT hook, enumerate or
//  touch any Aweme internal class (that is what crashed v33/v34). It only
//  writes a handful of shared C flags that Tweak.xm reads on the capture
//  threads. Default state matches v37 (OBS video + OBS audio) so behaviour is
//  unchanged until the user presses a button.
//

#import "PanelUI.h"
#import "VideoPipeline.h"
#import "AudioPipeline.h"
#import "AudioBus.h"
#import "AudioMonitor.h"
#import "V41Core.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdarg.h>

// ---- shared state (main thread writes, capture threads read) ----
static volatile int g_mode        = 1;   // 1 = OBS replace, 0 = real camera
static volatile int g_source      = 1;   // 1 network, 2 USB direct, 3 camera
static volatile int g_innerRecord = 1;   // 1 = inject only, 0 = also play on speaker
static volatile int g_audioPolicy = 1;   // 0 real mic, 1 OBS, 2 OBS+echo guard
static volatile int g_rotate  = 0;   // 0/90/180/270 (visual state)
static volatile int g_mirror  = 0;   // 0 off / 1 on (visual state)
static volatile int g_noise   = 0;   // anti-detect sliders (visual state)
static volatile int g_jitter  = 5;
static volatile int g_abnoise = 0;   // v42u: injection dither disabled (was 3 = audible hiss)

// ---- v44: auto-stop timer (really end the live stream) ----
// mode: 0 off, 1 countdown N minutes, 2 fixed wall-clock HH:MM
static volatile int   gAutoStopMode    = 0;   // read/written on main thread only
static volatile int   gAutoStopMinutes = 30;  // countdown minutes (mode 1)
static volatile int   gAutoStopHour    = 0;   // fixed time (mode 2)
static volatile int   gAutoStopMin     = 0;
static NSDate        *gAutoStopDeadline = nil; // absolute fire date, nil = no timer
static BOOL           gAutoStopFired    = NO;  // one-shot guard
// v47: two-phase end-live state machine. 0 = find & tap the entry (icon X),
// 1 = entry tapped, now wait for the confirm dialog and tap 结束直播. This
// prevents re-tapping the entry button over and over (which kept re-opening
// the dialog instead of confirming it).
static int            gEndPhase         = 0;

static void V41SaveState(void);   // forward decl (used by V41SetAudioPolicy)

int  V41Mode(void)                  { return g_mode; }
void V41SetMode(int m)              { g_mode = (m == 0) ? 0 : 1; }
BOOL V41ShouldInjectVideo(void)     { return g_mode == 1; }

int  V41Source(void)                { return g_source; }
void V41SetSource(int s)            { g_source = (s < 0 || s > 3) ? 1 : s;
                                      g_mode = (g_source == 3) ? 0 : 1; }
BOOL V41InnerRecord(void)           { return g_innerRecord ? YES : NO; }
void V41SetInnerRecord(BOOL on) {
    g_innerRecord = on ? 1 : 0;
    if (on) [[AudioMonitor sharedMonitor] stop];
    else [[AudioMonitor sharedMonitor] start];
    V41SaveState();
}
int  V41AudioPolicyValue(void)      { return g_audioPolicy; }
BOOL V41AudioEnabled(void)          { return g_audioPolicy != 0; }
BOOL V41ShouldInjectAudio(void)     { return g_audioPolicy != 0; }
BOOL V41ShouldMuteLive(void) {
    // v42q: original panel semantics — OBS is the selected source BUT
    // 内录关 (inner-record OFF) => the live stream must be SILENT (viewer
    // hears nothing); OBS is instead routed to the local speaker monitor.
    // 内录开 => OBS is injected into the live stream, no local playback.
    // Both injection paths write explicit silence here — they must NOT fall
    // through to the real mic (that would leak the room audio to viewers).
    return (g_audioPolicy != 0) && !g_innerRecord;
}
void V41SetAudioPolicy(int p) {
    if (p < 0) p = 0; if (p > 2) p = 2;
    g_audioPolicy = p;
    [[AudioBus shared] setPolicy:(V41AudioPolicy)p];
    V41SaveState();
}

// v41 getters — read by VisualFX on the capture threads.
int V41Rotate(void)  { return g_rotate; }
int V41Mirror(void)  { return g_mirror; }
int V41Noise(void)   { return g_noise; }
int V41Jitter(void)  { return g_jitter; }
int V41Abnoise(void) { return g_abnoise; }

static NSString *V41StatePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/v41_panel_state.txt"];
}

static void V41LoadState(void) {
    NSString *s = [NSString stringWithContentsOfFile:V41StatePath()
                                            encoding:NSUTF8StringEncoding error:nil];
    NSArray *p = [s componentsSeparatedByString:@" "];
    if (p.count >= 9) {
        g_mode        = [p[0] intValue] ? 1 : 0;
        g_audioPolicy = [p[1] intValue];   // 0 real / 1 OBS / 2 OBS+echo guard
        if (g_audioPolicy < 0 || g_audioPolicy > 2) g_audioPolicy = 1;
        g_rotate  = [p[2] intValue];
        g_mirror  = [p[3] intValue] ? 1 : 0;
        g_noise   = [p[4] intValue];
        g_jitter  = [p[5] intValue];
        g_abnoise = 0;   // v42u: ignore stale dither value (audible hiss)
        g_source  = [p[7] intValue];
        if (g_source < 1 || g_source > 3) g_source = 1;
        g_innerRecord = [p[8] intValue] ? 1 : 0;
    } else if (p.count >= 7) {
        // v41 state: keep old settings, default to the new network source.
        g_mode        = [p[0] intValue] ? 1 : 0;
        g_audioPolicy = [p[1] intValue];
        if (g_audioPolicy < 0 || g_audioPolicy > 2) g_audioPolicy = 1;
        g_rotate  = [p[2] intValue];
        g_mirror  = [p[3] intValue] ? 1 : 0;
        g_noise   = [p[4] intValue];
        g_jitter  = [p[5] intValue];
        g_abnoise = 0;   // v42u: ignore stale dither value (audible hiss)
        g_source = (g_mode == 0) ? 3 : 1;
    } else {
        // Back-compat: v37 forced mode via Documents/force_obs.txt
        NSString *f = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/force_obs.txt"];
        NSString *fs = [NSString stringWithContentsOfFile:f encoding:NSUTF8StringEncoding error:nil];
        fs = [fs stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([fs hasPrefix:@"0"]) g_mode = 0;
    }
}

static void V41SaveState(void) {
    NSString *s = [NSString stringWithFormat:@"%d %d %d %d %d %d %d %d %d",
                   g_mode, g_audioPolicy, g_rotate, g_mirror, g_noise, g_jitter, g_abnoise,
                   g_source, g_innerRecord];
    [s writeToFile:V41StatePath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// ---------------- v43a: UI scanner (diagnostic only) ----------------
// Walks the LIVE view tree of every on-screen window and dumps UIButton /
// UILabel info. It deliberately does NOT call objc_getClassList (that global
// class enumeration crashed v33/v34). Reads only public UIView/UIControl
// properties; no method swizzling, no side effects.
static int gScanViews = 0;
static int gScanLines = 0;

static void V41ScanView(UIView *v, int depth, NSMutableString *out) {
    if (!v || depth > 16 || gScanViews > 2200 || gScanLines > 520) return;
    gScanViews++;
    NSString *cls = NSStringFromClass([v class]) ?: @"?";
    @try {
        NSString *acc = v.accessibilityLabel ?: @"";
        NSString *line = nil;
        if ([v isKindOfClass:[UIButton class]]) {
            UIButton *b = (UIButton *)v;
            NSString *t0 = [b titleForState:UIControlStateNormal] ?: @"";
            NSString *t1 = [b titleForState:UIControlStateHighlighted] ?: @"";
            NSString *at = [b attributedTitleForState:UIControlStateNormal].string ?: @"";
            NSMutableString *acts = [NSMutableString string];
            @try {
                NSSet *tg = [b allTargets];
                for (id t in tg) {
                    // v45: dump actions for ALL control events, not just TouchUpInside
                    // (icon buttons may wire other events).
                    NSArray *as = [b actionsForTarget:t forControlEvent:UIControlEventTouchUpInside];
                    if (as.count)
                        [acts appendFormat:@" [TU:%@.%@]", NSStringFromClass([t class]),
                         [as componentsJoinedByString:@","]];
                    UIControlEvents evs[] = {UIControlEventTouchDown, UIControlEventValueChanged};
                    for (int ei = 0; ei < 2; ei++) {
                        UIControlEvents ev = evs[ei];
                        NSArray *a2 = [b actionsForTarget:t forControlEvent:ev];
                        if (a2.count)
                            [acts appendFormat:@" [EV%lu:%@.%@]", (unsigned long)ev,
                             NSStringFromClass([t class]), [a2 componentsJoinedByString:@","]];
                    }
                }
            } @catch (NSException *e) { [acts appendString:@" (act-exc)"]; }
            // v45: dump EVERY button — including icon-only ones with no title
            // and no accessibilityLabel. The live 结束直播 entry is likely one.
            UIImage *img = [b imageForState:UIControlStateNormal];
            NSString *imgDesc = img ? [NSString stringWithFormat:@" img=%@(%.0fx%.0f)",
                                        img.accessibilityIdentifier ?: @"?", img.size.width, img.size.height] : @"";
            line = [NSString stringWithFormat:@"BTN cls=%@ t='%@' hl='%@' attr='%@' acc='%@' acts=%@ frame=%@ hid=%d alpha=%.2f tag=%ld%@",
                    cls, t0, t1, at, acc, acts, NSStringFromCGRect(v.frame),
                    v.hidden, v.alpha, (long)v.tag, imgDesc];
        } else if ([v isKindOfClass:[UILabel class]]) {
            NSString *txt = ((UILabel *)v).text ?: @"";
            if (txt.length) {
                line = [NSString stringWithFormat:@"LBL cls=%@ text='%@' acc='%@' frame=%@",
                        cls, txt, acc, NSStringFromCGRect(v.frame)];
            }
        }
        if (line) { [out appendFormat:@"%@\n", line]; gScanLines++; }
        NSArray *subs = v.subviews ?: @[];
        for (UIView *sub in subs) V41ScanView(sub, depth + 1, out);
    } @catch (NSException *e) {
        if (gScanLines < 260) {
            [out appendFormat:@"EXC cls=%@ %@\n", cls, e.reason ?: @"?"];
            gScanLines++;
        }
    }
}

// ---------------- v44: auto-stop helpers ----------------
// The end-live confirmation dialog lives in AWEMaskWindow as an AWEUIButton
// titled "结束直播"; its TouchUpInside block performs the real stream end.
// These helpers ONLY read the live view tree and send a normal UIKit touch
// event — no private class enumeration, no swizzling (v33/v34 crashed on that).
static NSString *V44LogPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/autostop_v44.txt"];
}

static void V44Log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
    NSString *old = [NSString stringWithContentsOfFile:V44LogPath()
                                             encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSMutableArray *ls = [[old componentsSeparatedByString:@"\n"] mutableCopy];
    while (ls.count > 160) [ls removeObjectAtIndex:0];
    NSString *out = [[ls componentsJoinedByString:@"\n"] stringByAppendingString:line];
    [out writeToFile:V44LogPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// v45: dump the full live view tree (all buttons incl. icon-only) to
// downlink_scan.txt whenever end-live button lookup fails, so one test tap
// gives us the data to pin the exact entry button.
static void V44DumpViewTree(NSString *reason) {
    NSMutableString *out = [NSMutableString stringWithFormat:
        @"=== V45 AUTO SCAN (reason: %@) ===\n", reason];
    gScanViews = 0; gScanLines = 0;
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        NSMutableArray *wins = [NSMutableArray array];
        if (@available(iOS 13.0, *)) {
            for (UIScene *sc in app.connectedScenes) {
                if ([sc isKindOfClass:[UIWindowScene class]])
                    [wins addObjectsFromArray:((UIWindowScene *)sc).windows];
            }
        }
        if (wins.count == 0) [wins addObjectsFromArray:app.windows];
        [out appendFormat:@"windows=%lu\n", (unsigned long)wins.count];
        for (UIView *w in wins) {
            [out appendFormat:@"--- WINDOW cls=%@ ---\n", NSStringFromClass([w class])];
            V41ScanView(w, 0, out);
        }
    } @catch (NSException *e) {
        [out appendFormat:@"SCAN EXCEPTION: %@\n", e.reason ?: @"?"];
    }
    [out appendFormat:@"=== END views=%d lines=%d ===\n", gScanViews, gScanLines];
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/downlink_scan.txt"];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static NSString *V44StatePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/v44_autostop.txt"];
}

// format: "mode minutes hour min epoch"  (epoch=0 means no active timer)
static void V44SaveState(void) {
    NSTimeInterval epoch = gAutoStopDeadline ? [gAutoStopDeadline timeIntervalSince1970] : 0;
    NSString *s = [NSString stringWithFormat:@"%d %d %d %d %.0f",
                   gAutoStopMode, gAutoStopMinutes, gAutoStopHour, gAutoStopMin, epoch];
    [s writeToFile:V44StatePath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void V44LoadState(void) {
    NSString *s = [NSString stringWithContentsOfFile:V44StatePath()
                                            encoding:NSUTF8StringEncoding error:nil];
    NSArray *p = [s componentsSeparatedByString:@" "];
    if (p.count < 5) return;
    gAutoStopMode    = [p[0] intValue];
    gAutoStopMinutes = [p[1] intValue];
    gAutoStopHour    = [p[2] intValue];
    gAutoStopMin     = [p[3] intValue];
    double epoch = [p[4] doubleValue];
    if (gAutoStopMode < 0 || gAutoStopMode > 2) gAutoStopMode = 0;
    if (gAutoStopMinutes < 1) gAutoStopMinutes = 30;
    if (epoch > 0 && [[NSDate date] timeIntervalSince1970] < epoch) {
        gAutoStopDeadline = [NSDate dateWithTimeIntervalSince1970:epoch];
    } else {
        gAutoStopDeadline = nil;   // expired while app was closed
    }
}

static NSArray *V44Windows(void) {
    NSMutableArray *wins = [NSMutableArray array];
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        if (@available(iOS 13.0, *)) {
            for (UIScene *sc in app.connectedScenes) {
                if ([sc isKindOfClass:[UIWindowScene class]])
                    [wins addObjectsFromArray:((UIWindowScene *)sc).windows];
            }
        }
        if (wins.count == 0) [wins addObjectsFromArray:app.windows];
    } @catch (NSException *e) {}
    return wins;
}

static void V44CollectButtons(UIView *v, NSMutableArray *out, int depth) {
    if (!v || depth > 16 || out.count > 600) return;
    if ([v isKindOfClass:[UIButton class]]) [out addObject:v];
    for (UIView *s in (v.subviews ?: @[])) V44CollectButtons(s, out, depth + 1);
}

typedef NS_ENUM(NSInteger, V44BtnKind) {
    V44BtnKindNone = 0,
    V44BtnKindEntry,     // any button offering "结束直播" (opens the dialog)
    V44BtnKindConfirm,   // AWEUIButton in AWEMaskWindow titled exactly 结束直播
};

// v45: collect a button's "identity text" — title (all states), accessibility
// label/value/hint, and every target-action selector name. Douyin's live-end
// entry is often an icon-only button whose meaning lives in its action name
// (e.g. endLiveButtonTapped:) rather than its title.
static NSString *V45ButtonIdentity(UIButton *b) {
    NSMutableString *s = [NSMutableString string];
    @try {
        UIControlState states[] = {UIControlStateNormal, UIControlStateHighlighted, UIControlStateSelected};
        for (int si = 0; si < 3; si++) {
            UIControlState st = states[si];
            NSString *t = [b titleForState:st];
            if (t.length) [s appendFormat:@" %@", t];
            NSString *at = [b attributedTitleForState:st].string;
            if (at.length) [s appendFormat:@" %@", at];
        }
        if (b.accessibilityLabel.length) [s appendFormat:@" %@", b.accessibilityLabel];
        if (b.accessibilityValue.length) [s appendFormat:@" %@", b.accessibilityValue];
        if (b.accessibilityHint.length) [s appendFormat:@" %@", b.accessibilityHint];
        for (id t in [b allTargets]) {
            UIControlEvents evs[] = {UIControlEventTouchUpInside, UIControlEventTouchDown,
                                     UIControlEventPrimaryActionTriggered};
            for (int ei = 0; ei < 3; ei++) {
                NSArray *as = [b actionsForTarget:t forControlEvent:evs[ei]];
                // v46: include target CLASS name so the V41Panel self-exclusion
                // actually works. v45 only wrote the selector, so "V41Panel"
                // never appeared in identity and our own buttons got tapped.
                for (NSString *a in as) if (a.length)
                    [s appendFormat:@" %@.%@", NSStringFromClass([t class]), a];
            }
        }
    } @catch (NSException *e) {}
    return s;
}

// v46: true if the identity text looks like a "end the live stream" control.
// v45 pitfall: the bare keyword "下播" matched our OWN panel button
// "定时下播:关 (点此设置)" -> tapping "测试下播" reopened the timer dialog.
// v46: drop the bare "下播", and add the REAL entry action observed on the
// live screen: IESLiveCloseFragment._clickCloseButton: (icon-only, tag 10001).
static BOOL V45IsEndLive(NSString *identity) {
    if (!identity.length) return NO;
    NSString *low = [identity lowercaseString];
    // Chinese — must be the full phrase; never the bare "下播".
    for (NSString *k in @[@"结束直播", @"关闭直播", @"结束本次直播", @"结束本次直播"]) {
        if ([low rangeOfString:k].location != NSNotFound) return YES;
    }
    // English selector / class names. clickCloseButton is the live-screen X
    // that opens the "结束直播" confirm dialog (from the v45 on-screen scan).
    for (NSString *k in @[@"clickclose", @"iesliveclosefragment", @"endlive",
                          @"close.live", @"finishlive", @"stoplive", @"endstream",
                          @"close.room", @"liveroomend", @"endanchor", @"closelive",
                          @"quitlive", @"liveclose"]) {
        if ([low rangeOfString:k].location != NSNotFound) return YES;
    }
    return NO;
}

// v47: find the ENTRY button — the icon-only "close/end live" X on the live
// screen (e.g. IESLiveCloseFragment._clickCloseButton:). Identified by action
// keywords, NOT by the "结束直播" title (that's the confirm button). Never
// touches our own panel buttons (they all target V41Panel).
static UIButton *V47FindEntryButton(void) {
    NSMutableArray *btns = [NSMutableArray array];
    for (UIWindow *w in V44Windows()) V44CollectButtons(w, btns, 0);
    for (UIButton *b in btns) {
        NSString *identity = V45ButtonIdentity(b);
        if ([identity rangeOfString:@"V41Panel"].location != NSNotFound) continue;
        NSString *t = [b titleForState:UIControlStateNormal] ?: @"";
        NSString *acc = b.accessibilityLabel ?: @"";
        // exclude the confirm button itself (exact "结束直播")
        if ([t isEqualToString:@"结束直播"] || [acc isEqualToString:@"结束直播"]) continue;
        NSString *low = [identity lowercaseString];
        if ([low rangeOfString:@"clickclose"].location != NSNotFound ||
            [low rangeOfString:@"iesliveclosefragment"].location != NSNotFound ||
            [low rangeOfString:@"liveclose"].location != NSNotFound ||
            [low rangeOfString:@"endlive"].location != NSNotFound ||
            [low rangeOfString:@"closelive"].location != NSNotFound ||
            [low rangeOfString:@"stoplive"].location != NSNotFound) {
            return b;
        }
    }
    return nil;
}

// v47: find the CONFIRM button in the "确定结束直播?" dialog. Match by exact
// title "结束直播" regardless of class/window — the dialog may be AWEUIButton
// in AWEMaskWindow OR a system UIAlertController button. Excludes our panel.
static UIButton *V47FindConfirmButton(void) {
    NSMutableArray *btns = [NSMutableArray array];
    for (UIWindow *w in V44Windows()) V44CollectButtons(w, btns, 0);
    for (UIButton *b in btns) {
        NSString *identity = V45ButtonIdentity(b);
        if ([identity rangeOfString:@"V41Panel"].location != NSNotFound) continue;
        NSString *t  = [b titleForState:UIControlStateNormal] ?: @"";
        NSString *hl = [b titleForState:UIControlStateHighlighted] ?: @"";
        NSString *acc = b.accessibilityLabel ?: @"";
        if ([t isEqualToString:@"结束直播"] || [hl isEqualToString:@"结束直播"] ||
            [acc isEqualToString:@"结束直播"]) return b;
        // fallback: identity carries the exact Chinese phrase and it's not an
        // entry (icon) button — covers custom buttons whose title isn't exposed.
        if ([identity rangeOfString:@"结束直播"].location != NSNotFound &&
            [identity rangeOfString:@"clickclose"].location == NSNotFound) return b;
    }
    return nil;
}

// v47: two-phase dispatch based on gEndPhase.
//   phase 0 -> the entry (icon X) that opens the confirm dialog
//   phase 1 -> the confirm button "结束直播" (never re-taps the entry)
static UIButton *V44FindEndButton(V44BtnKind *kindOut) {
    if (gEndPhase == 0) {
        UIButton *entry = V47FindEntryButton();
        if (entry) { if (kindOut) *kindOut = V44BtnKindEntry; return entry; }
        // dialog might already be open (e.g. user opened it manually) — try confirm
        UIButton *c = V47FindConfirmButton();
        if (c) { if (kindOut) *kindOut = V44BtnKindConfirm; return c; }
    } else {
        UIButton *c = V47FindConfirmButton();
        if (c) { if (kindOut) *kindOut = V44BtnKindConfirm; return c; }
    }
    if (kindOut) *kindOut = V44BtnKindNone;
    return nil;
}

// ---------------- panel ----------------
@interface V41Panel : NSObject
+ (instancetype)shared;
- (void)install;
@end

@implementation V41Panel {
    UIWindow   *_win;
    UIView     *_panel;
    UIView     *_bar;
    UILabel    *_status;
    UIButton   *_modeBtns[4];   // album, network, usb, camera
    UIButton   *_innerBtn;
    UIButton   *_audioBtn;
    UIButton   *_replaceBtn;
    UIButton   *_rotateBtn;
    UIButton   *_mirrorBtn;
    UIButton   *_noiseBtn;
    UIButton   *_jitterBtn;
    UISlider   *_shakeSlider;
    UISlider   *_abSlider;
    UISlider   *_avSlider;   // v42ap: A/V alignment (audio pre-delay ms)
    UILabel    *_shakeVal;
    UILabel    *_abVal;
    UILabel    *_avVal;
    NSTimer    *_timer;
    NSTimer    *_autoStopTimer;   // v44: 1s tick for auto-stop countdown
    UIButton   *_autoStopBtn;     // v44: shows timer state, tap to configure
    BOOL        _collapsed;
    CGPoint     _panStart;
}

+ (instancetype)shared {
    static V41Panel *one = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ one = [[V41Panel alloc] init]; });
    return one;
}

- (instancetype)init {
    self = [super init];
    if (self) { V41LoadState(); V44LoadState(); }
    return self;
}

- (void)install {
    // v42b: 音频会话/外放必须在主线程初始化，后台线程调 AVAudioSession 会崩
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_innerRecord) [[AudioMonitor sharedMonitor] start];
        [self tryBuild];
        // v44: auto-stop tick runs independently of the panel UI (works even
        // when the panel is collapsed and the 1s refresh timer is suppressed).
        if (!self->_autoStopTimer) {
            self->_autoStopTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                 target:self
                                               selector:@selector(v44Tick)
                                               userInfo:nil
                                                repeats:YES];
            [[NSRunLoop mainRunLoop] addTimer:self->_autoStopTimer forMode:NSRunLoopCommonModes];
        }
    });
}

- (UIWindowScene *)frontScene {
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (sc.activationState == UISceneActivationStateForegroundActive &&
                [sc isKindOfClass:[UIWindowScene class]]) {
                return (UIWindowScene *)sc;
            }
        }
    }
    return nil;
}

- (void)tryBuild {
    if (_win) return;
    UIWindowScene *sc = [self frontScene];
    if (!sc || ![UIApplication sharedApplication].keyWindow) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self tryBuild]; });
        return;
    }

    CGFloat W = 326.0, H = 438.0;   // v45: +40 for manual scan button row
    CGRect screen = sc.coordinateSpace.bounds;
    _win = [[UIWindow alloc] initWithWindowScene:sc];
    _win.frame = CGRectMake(CGRectGetWidth(screen) - W - 8, 96, W, H);
    _win.windowLevel = UIWindowLevelNormal + 700; // above app, below system alerts; NOT key window
    _win.backgroundColor = [UIColor clearColor];
    _win.hidden = NO;                 // do not makeKeyAndVisible (would steal live input focus)

    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    _win.rootViewController = root;
    _panel = root.view;

    [self buildUI];
    [self refresh];
    _timer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                             target:self
                                           selector:@selector(refresh)
                                           userInfo:nil
                                            repeats:YES];
}

- (UIButton *)button:(NSString *)title frame:(CGRect)f tag:(NSInteger)tag action:(SEL)a {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = f;
    b.tag = tag;
    b.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.backgroundColor = [UIColor colorWithRed:1.0 green:0.42 blue:0.03 alpha:1.0];
    b.layer.cornerRadius = 9;
    b.layer.masksToBounds = YES;
    [b addTarget:self action:a forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:b];
    return b;
}

- (void)buildUI {
    _panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.93];
    _panel.layer.cornerRadius = 14;
    _panel.layer.masksToBounds = YES;

    // draggable title bar
    _bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 326, 34)];
    _bar.backgroundColor = [UIColor colorWithWhite:0.16 alpha:1.0];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, 220, 34)];
    title.text = @"OBS 融合面板 v41";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:14];
    [_bar addSubview:title];
    UIButton *hide = [UIButton buttonWithType:UIButtonTypeCustom];
    hide.frame = CGRectMake(280, 4, 40, 26);
    [hide setTitle:@"收起" forState:UIControlStateNormal];
    hide.titleLabel.font = [UIFont systemFontOfSize:13];
    [hide setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    hide.backgroundColor = [UIColor darkGrayColor];
    hide.layer.cornerRadius = 7;
    [hide addTarget:self action:@selector(onHide:) forControlEvents:UIControlEventTouchUpInside];
    [_bar addSubview:hide];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_bar addGestureRecognizer:pan];
    [_panel addSubview:_bar];

    CGFloat x = 10, y = 42, gw = 73, gh = 40, gap = 6;
    _modeBtns[0] = [self button:@"相册"     frame:CGRectMake(x,               y, gw, gh) tag:0 action:@selector(onMode:)];
    _modeBtns[1] = [self button:@"网络"     frame:CGRectMake(x+(gw+gap),      y, gw, gh) tag:1 action:@selector(onMode:)];
    _modeBtns[2] = [self button:@"USB直连"  frame:CGRectMake(x+(gw+gap)*2,   y, gw, gh) tag:2 action:@selector(onMode:)];
    _modeBtns[3] = [self button:@"摄像头"   frame:CGRectMake(x+(gw+gap)*3,   y, gw, gh) tag:3 action:@selector(onMode:)];

    y += gh + 8;
    _innerBtn   = [self button:@"内录开" frame:CGRectMake(x,             y, gw, gh) tag:0 action:@selector(onInner:)];
    _audioBtn   = [self button:@"声音:OBS" frame:CGRectMake(x+(gw+gap),   y, gw, gh) tag:0 action:@selector(onAudio:)];
    _rotateBtn  = [self button:@"旋转0°" frame:CGRectMake(x+(gw+gap)*2, y, gw, gh) tag:0 action:@selector(onRotate:)];
    _mirrorBtn  = [self button:@"镜像关" frame:CGRectMake(x+(gw+gap)*3, y, gw, gh) tag:0 action:@selector(onMirror:)];

    y += gh + 8;
    _replaceBtn = [self button:@"未替换" frame:CGRectMake(x,           y, 70, 34) tag:0 action:@selector(onStatus:)];
    _noiseBtn   = [self button:@"画面噪点 关" frame:CGRectMake(x+76,     y, 112, 34) tag:0 action:@selector(onNoise:)];
    _jitterBtn  = [self button:@"帧间隔波动 关" frame:CGRectMake(x+194,   y, 112, 34) tag:0 action:@selector(onJitter:)];

    y += 42;
    UILabel *sl = [[UILabel alloc] initWithFrame:CGRectMake(x, y, 110, 24)];
    sl.text = @"画面抖动强度"; sl.textColor = [UIColor lightGrayColor]; sl.font = [UIFont systemFontOfSize:13];
    [_panel addSubview:sl];
    _shakeSlider = [[UISlider alloc] initWithFrame:CGRectMake(x+112, y, 150, 24)];
    _shakeSlider.minimumValue = 0; _shakeSlider.maximumValue = 10; _shakeSlider.value = g_jitter;
    [_shakeSlider addTarget:self action:@selector(onShake:) forControlEvents:UIControlEventValueChanged];
    [_panel addSubview:_shakeSlider];
    _shakeVal = [[UILabel alloc] initWithFrame:CGRectMake(x+268, y, 46, 24)];
    _shakeVal.textColor = [UIColor whiteColor]; _shakeVal.font = [UIFont boldSystemFontOfSize:14];
    [_panel addSubview:_shakeVal];

    y += 30;
    UILabel *al = [[UILabel alloc] initWithFrame:CGRectMake(x, y, 110, 24)];
    al.text = @"音频底噪浮动"; al.textColor = [UIColor lightGrayColor]; al.font = [UIFont systemFontOfSize:13];
    [_panel addSubview:al];
    _abSlider = [[UISlider alloc] initWithFrame:CGRectMake(x+112, y, 150, 24)];
    _abSlider.minimumValue = 0; _abSlider.maximumValue = 10; _abSlider.value = g_abnoise;
    [_abSlider addTarget:self action:@selector(onAb:) forControlEvents:UIControlEventValueChanged];
    [_panel addSubview:_abSlider];
    _abVal = [[UILabel alloc] initWithFrame:CGRectMake(x+268, y, 46, 24)];
    _abVal.textColor = [UIColor whiteColor]; _abVal.font = [UIFont boldSystemFontOfSize:14];
    [_panel addSubview:_abVal];

    // v42ap: A/V alignment slider — audio pre-delay in ms. Dragging writes
    // Documents/v42_audio_buffer_ms.txt and reloads live (~instant). "自动"
    // button deletes the override so the platform default (WeChat 1200) is used.
    y += 30;
    UILabel *vl = [[UILabel alloc] initWithFrame:CGRectMake(x, y, 72, 24)];
    vl.text = @"声音延后"; vl.textColor = [UIColor lightGrayColor]; vl.font = [UIFont systemFontOfSize:12];
    [_panel addSubview:vl];
    _avSlider = [[UISlider alloc] initWithFrame:CGRectMake(x+72, y, 138, 24)];
    _avSlider.minimumValue = 200; _avSlider.maximumValue = 2200;
    _avSlider.value = (float)[[AudioPipeline sharedPipeline] targetLatencyMs];
    [_avSlider addTarget:self action:@selector(onAVDelay:) forControlEvents:UIControlEventValueChanged];
    [_panel addSubview:_avSlider];
    _avVal = [[UILabel alloc] initWithFrame:CGRectMake(x+212, y, 48, 24)];
    _avVal.textColor = [UIColor colorWithRed:1.0 green:0.85 blue:0.35 alpha:1.0];
    _avVal.font = [UIFont boldSystemFontOfSize:12];
    [_panel addSubview:_avVal];
    UIButton *avAuto = [self button:@"自动" frame:CGRectMake(x+264, y, 42, 24) tag:0 action:@selector(onAVAuto:)];
    avAuto.titleLabel.font = [UIFont systemFontOfSize:12];
    avAuto.backgroundColor = [UIColor colorWithRed:0.20 green:0.45 blue:0.75 alpha:1.0];

    y += 32;
    _status = [[UILabel alloc] initWithFrame:CGRectMake(x, y, 306, 40)];
    _status.numberOfLines = 2;
    _status.textColor = [UIColor colorWithRed:0.55 green:1.0 blue:0.65 alpha:1.0];
    _status.font = [UIFont systemFontOfSize:12];
    [_panel addSubview:_status];

    y += 44;
    UIButton *copy = [self button:@"复制日志" frame:CGRectMake(x, y, 150, 32) tag:0 action:@selector(onCopy:)];
    copy.backgroundColor = [UIColor colorWithRed:0.15 green:0.55 blue:0.85 alpha:1.0];
    UIButton *reset = [self button:@"恢复默认" frame:CGRectMake(x+160, y, 156, 32) tag:0 action:@selector(onReset:)];
    reset.backgroundColor = [UIColor darkGrayColor];

    // v44: auto-stop timer button — tap to configure countdown / fixed time.
    y += 40;
    _autoStopBtn = [self button:@"定时下播:关 (点此设置)" frame:CGRectMake(x, y, 200, 32) tag:0 action:@selector(onAutoStop:)];
    _autoStopBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    _autoStopBtn.backgroundColor = [UIColor colorWithRed:0.60 green:0.15 blue:0.15 alpha:1.0];
    // v44: manual test button — verifies the end-live button can be triggered.
    UIButton *test = [self button:@"测试下播" frame:CGRectMake(x+206, y, 100, 32) tag:0 action:@selector(onTestEndLive:)];
    test.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    test.backgroundColor = [UIColor colorWithRed:0.35 green:0.35 blue:0.40 alpha:1.0];

    // v45: manual scan button — dumps ALL on-screen buttons (incl. icon-only)
    // to Documents/downlink_scan.txt so we can pin the exact end-live entry.
    y += 40;
    UIButton *scan = [self button:@"扫描按钮(诊断)" frame:CGRectMake(x, y, 306, 32) tag:0 action:@selector(onScan:)];
    scan.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    scan.backgroundColor = [UIColor colorWithRed:0.55 green:0.20 blue:0.65 alpha:1.0];
}

- (void)refresh {
    if (!_panel || _collapsed) return;
    // v42: only the selected source is highlighted (same as the original panel).
    for (int i = 0; i < 4; i++) {
        BOOL active = (i == g_source);
        if (g_source == 0) active = (i == 0);
        _modeBtns[i].backgroundColor = active
            ? [UIColor colorWithRed:0.10 green:0.68 blue:0.32 alpha:1.0]
            : [UIColor colorWithRed:1.0 green:0.42 blue:0.03 alpha:1.0];
    }
    [_innerBtn setTitle:(g_innerRecord ? @"内录开" : @"内录关") forState:UIControlStateNormal];
    _innerBtn.backgroundColor = g_innerRecord
        ? [UIColor colorWithRed:0.10 green:0.68 blue:0.32 alpha:1.0]
        : [UIColor colorWithRed:1.0 green:0.42 blue:0.03 alpha:1.0];
    NSString *audioTitle = (g_audioPolicy == 0) ? @"声音:真实" :
                           (g_audioPolicy == 1) ? @"声音:OBS" : @"声音:OBS+防啸叫";
    [_audioBtn setTitle:audioTitle forState:UIControlStateNormal];
    _audioBtn.backgroundColor = (g_audioPolicy != 0)
        ? [UIColor colorWithRed:0.10 green:0.68 blue:0.32 alpha:1.0]
        : [UIColor darkGrayColor];
    [_rotateBtn setTitle:[NSString stringWithFormat:@"旋转%d°", g_rotate] forState:UIControlStateNormal];
    [_mirrorBtn setTitle:(g_mirror ? @"镜像开" : @"镜像关") forState:UIControlStateNormal];
    [_noiseBtn setTitle:[NSString stringWithFormat:@"画面噪点 %@", (g_noise ? @"开" : @"关")] forState:UIControlStateNormal];
    [_jitterBtn setTitle:[NSString stringWithFormat:@"帧间隔波动 %@", (g_jitter ? @"开" : @"关")] forState:UIControlStateNormal];
    BOOL injected = V41ShouldInjectVideo();
    [_replaceBtn setTitle:(injected ? @"已替换" : @"未替换") forState:UIControlStateNormal];
    _replaceBtn.backgroundColor = injected
        ? [UIColor colorWithRed:0.10 green:0.68 blue:0.32 alpha:1.0]
        : [UIColor darkGrayColor];
    _shakeVal.text = [NSString stringWithFormat:@"%d", g_jitter];
    _abVal.text = [NSString stringWithFormat:@"%d", g_abnoise];
    // v42ap: reflect live audio latency; don't fight the user while dragging.
    if (_avSlider && !_avSlider.tracking) {
        int avMs = (int)[[AudioPipeline sharedPipeline] targetLatencyMs];
        _avSlider.value = (float)avMs;
        _avVal.text = [NSString stringWithFormat:@"%d", avMs];
    }

    int vf = (int)[[VideoPipeline sharedPipeline] decodedFrameCount];
    int af = (int)[[AudioPipeline sharedPipeline] decodedAudioFrames];
    int st = (int)[[VideoPipeline sharedPipeline] rtspState];
    NSString *conn = (st == 2) ? @"已连接" : (st == 1 ? @"连接中" : @"未连接");
    NSString *srcName = (g_source == 2) ? @"USB" : (g_source == 3 ? @"摄像头" : @"网络");
    _status.text = [NSString stringWithFormat:@"%@:%@  画面:%@  声音:%@  内录:%@\n视频帧:%d  音频帧:%d  (每秒刷新)",
                    srcName, conn, (g_mode ? @"OBS" : @"真实"), (V41ShouldInjectAudio() ? @"OBS" : @"真实"),
                    (g_innerRecord ? @"开(不外放)" : @"关(外放)"), vf, af];
    [self v44RefreshButton];
}

// v44: reflect the auto-stop countdown on the button.
- (void)v44RefreshButton {
    if (!_autoStopBtn) return;
    if (gAutoStopMode == 0 || !gAutoStopDeadline) {
        [_autoStopBtn setTitle:@"定时下播:关 (点此设置)" forState:UIControlStateNormal];
        _autoStopBtn.backgroundColor = [UIColor colorWithRed:0.60 green:0.15 blue:0.15 alpha:1.0];
        return;
    }
    NSTimeInterval left = [gAutoStopDeadline timeIntervalSinceDate:[NSDate date]];
    if (left < 0) left = 0;
    int total = (int)left;
    int hh = total / 3600, mm = (total % 3600) / 60, ss = total % 60;
    NSString *mode = (gAutoStopMode == 1) ? @"倒计时" : @"定点";
    [_autoStopBtn setTitle:[NSString stringWithFormat:@"下播 %@ %02d:%02d:%02d (点此取消)", mode, hh, mm, ss]
                  forState:UIControlStateNormal];
    _autoStopBtn.backgroundColor = [UIColor colorWithRed:0.05 green:0.55 blue:0.30 alpha:1.0];
}

#pragma mark - actions

- (void)onMode:(UIButton *)b {
    // Mirrors the original panel: each source is a distinct, mutually exclusive
    // selection. Album is kept as a visible entry but local-file playback is
    // not part of this self-built pipeline.
    if (b.tag == 0) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"相册"
            message:@"自研库当前版本未接入本地文件源；请选择「网络」或「USB直连」。"
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self->_win.rootViewController presentViewController:ac animated:YES completion:nil];
        return;
    }
    if (b.tag == 3) {
        // 摄像头模式 = 真实画面 + 环境音：停掉 OBS 外放、声音切回真实麦克风。
        // 否则点了摄像头后 OBS 声音仍从扬声器放出（用户反馈的问题）。
        V41SetSource(3);
        V41SetInnerRecord(1);              // 内录开 -> 停外放
        V41SetAudioPolicy(0);              // 声音:真实
        V41SaveState();
        [self refresh];
        return;
    }
    if (b.tag == 2) {
        V41SetSource(2);
        V41SaveState();
        [[V41Core shared] switchToSource:2];
        [self refresh];
        return;
    }
    // tag 1 = network
    if (g_source == 1) {
        [self presentNetworkURLPrompt];
    } else {
        V41SetSource(1);
        V41SaveState();
        [[V41Core shared] switchToSource:1];
        [self refresh];
    }
}

- (void)presentNetworkURLPrompt {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"网络拉流地址"
        message:@"输入 OBS/MediaMTX 的 RTSP 地址，例如 rtsp://192.168.0.107:8555/live/obs"
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"rtsp://host:8555/live/obs";
        tf.text = [[V41Core shared] networkURL];
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.keyboardType = UIKeyboardTypeURL;
    }];
    __weak V41Panel *weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"连接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        V41Panel *strongSelf = weakSelf;
        NSString *u = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![u hasPrefix:@"rtsp://"]) {
            UIAlertController *bad = [UIAlertController alertControllerWithTitle:@"地址无效"
                message:@"必须以 rtsp:// 开头" preferredStyle:UIAlertControllerStyleAlert];
            [bad addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf->_win.rootViewController presentViewController:bad animated:YES completion:nil];
            return;
        }
        [[V41Core shared] setNetworkURL:u];
        V41SetSource(1);
        V41SaveState();
        [[V41Core shared] switchToSource:1];
        [strongSelf refresh];
    }]];
    [self->_win.rootViewController presentViewController:ac animated:YES completion:nil];
}

- (void)onInner:(UIButton *)b {
    V41SetInnerRecord(!g_innerRecord);
    [self refresh];
}

- (void)onAudio:(UIButton *)b {
    // cycle: real mic -> OBS -> OBS+echo guard -> real mic
    V41SetAudioPolicy((g_audioPolicy + 1) % 3);
    [self refresh];
}

- (void)onRotate:(UIButton *)b {
    g_rotate = (g_rotate + 90) % 360;
    V41SaveState();
    [self refresh];
}

- (void)onMirror:(UIButton *)b {
    g_mirror = g_mirror ? 0 : 1;
    V41SaveState();
    [self refresh];
}

- (void)onNoise:(UIButton *)b {
    g_noise = g_noise ? 0 : 1;
    V41SaveState();
    [self refresh];
}

- (void)onJitter:(UIButton *)b {
    g_jitter = g_jitter ? 0 : 5;
    _shakeSlider.value = g_jitter;
    V41SaveState();
    [self refresh];
}

- (void)onShake:(UISlider *)s {
    g_jitter = (int)s.value;
    V41SaveState();
    [self refresh];
}

- (void)onAb:(UISlider *)s {
    g_abnoise = (int)s.value;
    V41SaveState();
    [self refresh];
}

// v42ap: audio pre-delay slider. Writes the config file so the value survives
// the live re-read, AND reloads immediately so dragging takes effect at once.
- (void)onAVDelay:(UISlider *)s {
    int ms = (int)s.value;
    _avVal.text = [NSString stringWithFormat:@"%d", ms];
    NSString *cfg = [NSHomeDirectory() stringByAppendingPathComponent:
                     @"Documents/v42_audio_buffer_ms.txt"];
    [[NSString stringWithFormat:@"%d", ms] writeToFile:cfg
        atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [[AudioPipeline sharedPipeline] reloadAudioBufConfig];
}

// v42ap: remove the override file -> platform built-in default (WeChat 1200).
- (void)onAVAuto:(UIButton *)b {
    NSString *cfg = [NSHomeDirectory() stringByAppendingPathComponent:
                     @"Documents/v42_audio_buffer_ms.txt"];
    [[NSFileManager defaultManager] removeItemAtPath:cfg error:nil];
    [[AudioPipeline sharedPipeline] reloadAudioBufConfig];
    [self refresh];
}

- (void)onStatus:(UIButton *)b {
    [self refresh];
}

#pragma mark - v44 auto-stop

// Tap the end-live button(s). Sequence: find any "结束直播" entry and tap it
// (opens the confirm dialog), then find the AWEUIButton confirm in AWEMaskWindow
// and tap it. Retries a few times because the dialog appears asynchronously.
// Recursive retry implemented as an instance method, NOT a self-capturing
// block: a block that references itself triggers ARC -Warc-retain-cycles,
// which Theos treats as -Werror. Each hop goes through a weak self.
- (void)v44PerformEndLive {
    V44Log(@"performEndLive begin (v47 two-phase)");
    gEndPhase = 0;   // v47: always start from the entry phase
    if ([NSThread isMainThread]) {
        [self v44EndLiveRound:0];
    } else {
        __weak V41Panel *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf v44EndLiveRound:0];
        });
    }
}

- (void)v44EndLiveRound:(int)attempt {
    V44BtnKind kind = V44BtnKindNone;
    UIButton *b = V44FindEndButton(&kind);
    if (!b) {
        V44Log(@"attempt %d: phase=%d no button found", attempt, gEndPhase);
        if (attempt == 0) {
            V44DumpViewTree(@"no end-live button on attempt 0");
            V44Log(@"view tree dumped -> Documents/downlink_scan.txt");
        }
        // phase 1 needs more patience: the confirm dialog animates in.
        int max = (gEndPhase == 1) ? 14 : 6;
        if (attempt < max) [self v44ScheduleRound:attempt + 1 after:0.5];
        else { V44Log(@"FAILED: no button in phase %d after %d attempts", gEndPhase, max); gEndPhase = 0; }
        return;
    }
    NSString *t = [b titleForState:UIControlStateNormal] ?: @"";
    V44Log(@"attempt %d: phase=%d tap %@ (title=%@, cls=%@, window=%@)", attempt,
           gEndPhase, (kind == V44BtnKindConfirm ? @"CONFIRM" : @"ENTRY"), t,
           NSStringFromClass([b class]),
           b.window ? NSStringFromClass([b.window class]) : @"?");
    @try {
        [b sendActionsForControlEvents:UIControlEventTouchUpInside];
        V44Log(@"  tap sent OK");
    } @catch (NSException *e) {
        V44Log(@"  tap EXCEPTION: %@", e.reason ?: @"?");
    }
    if (kind == V44BtnKindEntry) {
        // v47: entry tapped -> switch to confirm phase and RESTART the attempt
        // budget, so the dialog has full time to appear. Never re-tap entry.
        gEndPhase = 1;
        V44Log(@"  entry tapped -> phase 1 (wait for confirm dialog)");
        [self v44ScheduleRound:0 after:0.7];
    } else {
        // confirm tapped -> done.
        gEndPhase = 0;
        V44Log(@"  CONFIRM tapped -> live should end. done.");
    }
}

- (void)v44ScheduleRound:(int)attempt after:(double)sec {
    __weak V41Panel *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf v44EndLiveRound:attempt];
    });
}

// 1s tick — fires the auto-stop exactly once when deadline is reached.
- (void)v44Tick {
    if (gAutoStopMode == 0 || !gAutoStopDeadline || gAutoStopFired) return;
    NSDate *now = [NSDate date];
    if ([now timeIntervalSinceDate:gAutoStopDeadline] >= 0) {
        gAutoStopFired = YES;
        V44Log(@"deadline reached (mode=%d). Ending live now.", gAutoStopMode);
        // one-shot: clear the pending timer state so it won't refire.
        gAutoStopMode = 0;
        gAutoStopDeadline = nil;
        V44SaveState();
        [self v44RefreshButton];
        [self v44PerformEndLive];
    }
}

// Configure dialog for auto-stop.
- (void)onAutoStop:(UIButton *)b {
    // If a timer is active, tapping cancels it (with confirmation).
    if (gAutoStopMode != 0 && gAutoStopDeadline) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"定时下播已开启"
            message:[NSString stringWithFormat:@"当前设置：%@\n剩余时间见按钮。是否关闭定时？",
                     (gAutoStopMode == 1)
                       ? [NSString stringWithFormat:@"%d 分钟后结束", gAutoStopMinutes]
                       : [NSString stringWithFormat:@"每天 %02d:%02d 结束", gAutoStopHour, gAutoStopMin]]
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"保留" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"关闭定时" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            gAutoStopMode = 0; gAutoStopDeadline = nil; gAutoStopFired = NO;
            V44SaveState(); V44Log(@"timer cancelled by user"); [self v44RefreshButton];
        }]];
        [_win.rootViewController presentViewController:ac animated:YES completion:nil];
        return;
    }

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"定时下播（真正结束直播）"
        message:@"选择定时方式。到点后会自动点击抖音的『结束直播』并确认下播。"
        preferredStyle:UIAlertControllerStyleAlert];
    __weak V41Panel *weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"输入分钟数（如 30）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf v44PromptMinutes];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"定点时间（如 23:30）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf v44PromptClock];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [_win.rootViewController presentViewController:ac animated:YES completion:nil];
}

- (void)v44PromptMinutes {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"倒计时下播"
        message:@"输入多少分钟后结束直播（1-720）"
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"30"; tf.keyboardType = UIKeyboardTypeNumberPad; tf.text = @"30";
    }];
    __weak V41Panel *weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"开始" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        int m = [ac.textFields.firstObject.text intValue];
        if (m < 1 || m > 720) {
            [weakSelf v44Alert:@"请输入 1-720 之间的分钟数"];
            return;
        }
        gAutoStopMode = 1; gAutoStopMinutes = m; gAutoStopFired = NO;
        gAutoStopDeadline = [NSDate dateWithTimeIntervalSinceNow:m * 60.0];
        V44SaveState();
        V44Log(@"timer set: %d minutes -> %@", m, gAutoStopDeadline);
        [weakSelf v44RefreshButton];
    }]];
    [_win.rootViewController presentViewController:ac animated:YES completion:nil];
}

- (void)v44PromptClock {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"定点下播"
        message:@"输入 24 小时制时间，如 23:30。到点后自动结束直播。"
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"23:30"; tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    }];
    __weak V41Panel *weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"开始" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *s = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSArray *parts = [s componentsSeparatedByString:@":"];
        if (parts.count != 2 || [parts[0] intValue] < 0 || [parts[0] intValue] > 23 ||
            [parts[1] intValue] < 0 || [parts[1] intValue] > 59 ||
            ![s isEqualToString:[NSString stringWithFormat:@"%02d:%02d", [parts[0] intValue], [parts[1] intValue]]]) {
            [weakSelf v44Alert:@"格式不对，请输入 24 小时制如 23:30"];
            return;
        }
        int hh = [parts[0] intValue], mi = [parts[1] intValue];
        // next occurrence of hh:mi
        NSCalendar *cal = [NSCalendar currentCalendar];
        NSDateComponents *c = [cal components:(NSCalendarUnitYear|NSCalendarUnitMonth|NSCalendarUnitDay|NSCalendarUnitHour|NSCalendarUnitMinute)
                                    fromDate:[NSDate date]];
        c.hour = hh; c.minute = mi; c.second = 0;
        NSDate *target = [cal dateFromComponents:c];
        if ([target timeIntervalSinceDate:[NSDate date]] <= 0) {
            target = [cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:target options:0];
        }
        gAutoStopMode = 2; gAutoStopHour = hh; gAutoStopMin = mi; gAutoStopFired = NO;
        gAutoStopDeadline = target;
        V44SaveState();
        V44Log(@"timer set: clock %02d:%02d -> %@", hh, mi, target);
        [weakSelf v44RefreshButton];
    }]];
    [_win.rootViewController presentViewController:ac animated:YES completion:nil];
}

- (void)v44Alert:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"输入有误"
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [_win.rootViewController presentViewController:ac animated:YES completion:nil];
}

- (void)onTestEndLive:(UIButton *)b {
    V44Log(@"MANUAL TEST tap");
    [self v44PerformEndLive];
}

// v43a: dump on-screen buttons/labels to Documents/downlink_scan.txt AND the
// clipboard, so the user can paste it straight to us. Read-only view-tree walk.
- (void)onScan:(UIButton *)b {
    NSMutableString *out = [NSMutableString stringWithString:
        @"=== V43a UI SCAN (live screen) ===\n"];
    gScanViews = 0; gScanLines = 0;
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        NSMutableArray *wins = [NSMutableArray array];
        if (@available(iOS 13.0, *)) {
            for (UIScene *sc in app.connectedScenes) {
                if ([sc isKindOfClass:[UIWindowScene class]]) {
                    [wins addObjectsFromArray:((UIWindowScene *)sc).windows];
                }
            }
        }
        if (wins.count == 0) [wins addObjectsFromArray:app.windows];
        [out appendFormat:@"windows=%lu\n", (unsigned long)wins.count];
        for (UIView *w in wins) {
            [out appendFormat:@"--- WINDOW cls=%@ ---\n", NSStringFromClass([w class])];
            V41ScanView(w, 0, out);
        }
    } @catch (NSException *e) {
        [out appendFormat:@"SCAN EXCEPTION: %@\n", e.reason ?: @"?"];
    }
    [out appendFormat:@"=== END views=%d lines=%d ===\n", gScanViews, gScanLines];

    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/downlink_scan.txt"];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [UIPasteboard generalPasteboard].string = out;
    [b setTitle:@"已扫描✓" forState:UIControlStateNormal];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [b setTitle:@"扫描按钮(诊断)" forState:UIControlStateNormal];
    });
}

- (void)onCopy:(UIButton *)b {
    // v43a: was aweme_v29.txt (stale) — real log is aweme_v41.txt.
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/aweme_v41.txt"];
    NSString *log = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    [UIPasteboard generalPasteboard].string = (log.length > 0) ? log : @"(empty log)";
    [b setTitle:@"已复制✓" forState:UIControlStateNormal];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [b setTitle:@"复制日志" forState:UIControlStateNormal];
    });
}

- (void)onReset:(UIButton *)b {
    g_mode = 1; g_source = 1; g_innerRecord = 1;
    g_audioPolicy = 1; g_rotate = 0; g_mirror = 0;
    [[AudioBus shared] setPolicy:V41AudioPolicyOBS];
    [[AudioMonitor sharedMonitor] stop];
    g_noise = 0; g_jitter = 5; g_abnoise = 3;
    _shakeSlider.value = g_jitter;
    _abSlider.value = g_abnoise;
    // v42ap: reset A/V alignment to platform default (remove override file).
    NSString *cfg = [NSHomeDirectory() stringByAppendingPathComponent:
                     @"Documents/v42_audio_buffer_ms.txt"];
    [[NSFileManager defaultManager] removeItemAtPath:cfg error:nil];
    [[AudioPipeline sharedPipeline] reloadAudioBufConfig];
    _avSlider.value = (float)[[AudioPipeline sharedPipeline] targetLatencyMs];
    V41SaveState();
    [self refresh];
}

- (void)onHide:(UIButton *)b {
    _collapsed = YES;
    CGRect f = _win.frame;
    _panel.hidden = YES;
    UIButton *bubble = [UIButton buttonWithType:UIButtonTypeCustom];
    bubble.tag = 9988;
    bubble.frame = CGRectMake(0, 0, 64, 64);
    bubble.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [bubble setTitle:@"面板" forState:UIControlStateNormal];
    bubble.backgroundColor = [UIColor colorWithRed:1.0 green:0.42 blue:0.03 alpha:0.95];
    bubble.layer.cornerRadius = 32;
    [bubble addTarget:self action:@selector(onExpand:) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *p = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [bubble addGestureRecognizer:p];
    [_win addSubview:bubble];
    f.size = CGSizeMake(64, 64);
    _win.frame = f;
}

- (void)onExpand:(UIButton *)b {
    [b removeFromSuperview];
    _collapsed = NO;
    CGRect f = _win.frame;
    f.size = CGSizeMake(326, 438);   // v45: taller for manual scan button row
    if (f.origin.x + 326 > CGRectGetWidth(_win.windowScene.coordinateSpace.bounds)) {
        f.origin.x = CGRectGetWidth(_win.windowScene.coordinateSpace.bounds) - 326 - 8;
    }
    _win.frame = f;
    _panel.hidden = NO;
    [self refresh];
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        _panStart = _win.frame.origin;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint d = [g translationInView:_win.superview ?: _win];
        CGRect f = _win.frame;
        f.origin.x = _panStart.x + d.x;
        f.origin.y = _panStart.y + d.y;
        _win.frame = f;
    }
}

@end

@implementation PanelUI
+ (void)install {
    [[V41Panel shared] install];
}
@end
