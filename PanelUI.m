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
    if (!v || depth > 14 || gScanViews > 1500 || gScanLines > 260) return;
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
                    NSArray *as = [b actionsForTarget:t forControlEvent:UIControlEventTouchUpInside];
                    if (as.count) {
                        [acts appendFormat:@" [%@.%@]", NSStringFromClass([t class]),
                         [as componentsJoinedByString:@","]];
                    }
                }
            } @catch (NSException *e) { [acts appendString:@" (act-exc)"]; }
            if (t0.length || t1.length || at.length || acc.length) {
                line = [NSString stringWithFormat:@"BTN cls=%@ t='%@' hl='%@' attr='%@' acc='%@' acts=%@ frame=%@",
                        cls, t0, t1, at, acc, acts, NSStringFromCGRect(v.frame)];
            }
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
    if (self) V41LoadState();
    return self;
}

- (void)install {
    // v42b: 音频会话/外放必须在主线程初始化，后台线程调 AVAudioSession 会崩
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_innerRecord) [[AudioMonitor sharedMonitor] start];
        [self tryBuild];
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

    CGFloat W = 326.0, H = 398.0;   // v43a: +40 for UI scanner button row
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

    // v43a: diagnostic button — dumps on-screen buttons to the scan log.
    y += 40;
    UIButton *scan = [self button:@"扫描下播按钮" frame:CGRectMake(x, y, 306, 32) tag:0 action:@selector(onScan:)];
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
        [b setTitle:@"扫描下播按钮" forState:UIControlStateNormal];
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
    f.size = CGSizeMake(326, 398);   // v43a: taller for UI scanner button row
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
