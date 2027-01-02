// GowShell.mm — Phase 2 custom launcher shell for God of War iOS.
// Sits in front of DuoKit (closed framework, credited in README only):
// intercepts SDLUIKitDelegate postFinishLaunch after DuoKit's own hook,
// shows the approved mock UI, writes real DK5.* settings, then hands over
// to DuoKit's startMenu and auto-taps Play so its FX / saves setup
// still runs. In-game controls are the shell's own PS2 overlay. If Play is not found, the stock menu stays
// as a safe fallback. FPS/RAM overlay reads the NFSDUO04 presents counter.
// iOS only: convert.sh also builds a native Mac ps2run from the same
// sources, and UIKit does not exist there (run #4 failure).
#include <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <CoreText/CoreText.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <objc/runtime.h>
#include <cstdint>
#include <cstdlib>
#include <cmath>
#include <cstring>
#include <ctime>
#include <string>
#include <initializer_list> // range-for over {"..."} in lockGameplayToLandscape; UIKit does not pull this in

extern "C" unsigned char DuoKitHookTable[64];
// Engine quick save/load (F5/F8 in the host build): any thread may
// call, emulation does the work at the next frame boundary. This is
// the real save-anytime path, not a memcard fake.
namespace ps2 {
enum class QuickKey { save, load, report, renderer };
void quick_request(QuickKey key);
struct QuickNotice { std::string text; int kind = 0; };
bool quick_notice(QuickNotice &notice);
void flush_memory_card(bool hurry = false);
}
extern const char *kFontB64; // defined at end of file (Noto Serif SemiBold subset, OFL)

static uint32_t *presentsPtr() { return reinterpret_cast<uint32_t *>(DuoKitHookTable + 0x14); }
static uint32_t *buttonsPtr() { return reinterpret_cast<uint32_t *>(DuoKitHookTable + 0x08); }
static uint32_t *leftStickPtr() { return reinterpret_cast<uint32_t *>(DuoKitHookTable + 0x0C); }
static uint32_t *rightStickPtr() { return reinterpret_cast<uint32_t *>(DuoKitHookTable + 0x18); }
static uint32_t *poolBudgetPtr() { return reinterpret_cast<uint32_t *>(DuoKitHookTable + 0x10); }
static uint32_t *anisotropyPtr() { return reinterpret_cast<uint32_t *>(DuoKitHookTable + 0x1C); }
static NSUserDefaults *defs() { return [NSUserDefaults standardUserDefaults]; }
static UIWindow *g_shellWindow = nil;
static BOOL g_shellShown = NO;
// Session log (Documents/GOW.log, fresh every boot) so a device
// report can show whether the overlay installed and which window
// it ended up in.
static NSString *gowLogPath(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"GOW.log"];
}
// Build 17: cached append handle. The old path opened, sought and
// closed the file (plus NSDate formatting) on every line, including
// roll pulses mid-gameplay on the main thread.
static NSFileHandle *g_logHandle = nil;
static void gowLogReset(void) {
    [g_logHandle closeFile]; g_logHandle = nil;
    [[NSFileManager defaultManager] removeItemAtPath:gowLogPath() error:nil];
}
static void gowLog(NSString *msg) {
    @synchronized ([NSString class]) {
        if (!g_logHandle) {
            NSString *path = gowLogPath();
            if (![[NSFileManager defaultManager] fileExistsAtPath:path])
                [[NSFileManager defaultManager] createFileAtPath:path
                    contents:nil attributes:nil];
            g_logHandle = [[NSFileHandle fileHandleForWritingAtPath:path] retain];
            [g_logHandle seekToEndOfFile];
        }
        if (!g_logHandle) return;
        char stamp[32];
        time_t now = time(NULL);
        struct tm tmv; localtime_r(&now, &tmv);
        strftime(stamp, sizeof stamp, "%H:%M:%S", &tmv);
        NSString *line = [NSString stringWithFormat:@"%s %@\n", stamp, msg];
        @try { [g_logHandle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; }
        @catch (id e) { [g_logHandle closeFile]; g_logHandle = nil; }
    }
}

// ---- Performance profiles / thermal / memory (2026-12-30) ----
// DuoKit fixes the inner resolution when the game starts (its own
// settings text says dynamic resolution is not available), so the
// profile picks the start resolution: Cool 1x, Balanced 2x (1x for
// one launch if the last session ran hot or the phone is already
// serious), Quality 2x with the big texture budget. Live levers
// that DO work mid-game are the hook table's texture-pool budget
// (0x10, idle textures evict at once above it) and anisotropy
// (0x1C); both step down with thermal state and memory pressure
// and step back up when cool. Frame generation stays off.
static BOOL g_memoryPressure = NO;
static NSString *gowProfile(void) {
    NSString *m = [defs() stringForKey:@"GOW.perfProfile"];
    return ([m isEqualToString:@"cool"] || [m isEqualToString:@"quality"]) ? m : @"balanced";
}
static NSString *gowThermalName(NSProcessInfoThermalState s) {
    switch (s) {
        case NSProcessInfoThermalStateFair: return @"fair";
        case NSProcessInfoThermalStateSerious: return @"serious";
        case NSProcessInfoThermalStateCritical: return @"critical";
        default: return @"nominal";
    }
}
static BOOL gowMetalFXAvailable(void);
static BOOL gowMetalFXOn(void);
static void gowWriteMetalFXFile(void);
static void gowWritePerfFile(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    [[gowProfile() stringByAppendingString:@"\n"]
        writeToFile:[docs stringByAppendingPathComponent:@"gow-perf.txt"]
         atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
static void gowApplyLiveBudget(void) {
    NSString *profile = gowProfile();
    NSInteger texMB = [profile isEqualToString:@"cool"] ? 128
                    : [profile isEqualToString:@"quality"] ? 512 : 256;
    NSInteger aniso = [profile isEqualToString:@"cool"] ? 2
                    : [profile isEqualToString:@"quality"] ? 8 : 4;
    NSProcessInfoThermalState th = [NSProcessInfo processInfo].thermalState;
    // Fair = slightly warm, normal on A18 Pro under load. Cutting the
    // texture pool/aniso there only evicts textures mid-scene (rain
    // hitching) and ruins graphics for no thermal need. Step down
    // only at Serious/Critical or under real memory pressure, and
    // step back up automatically when cool (this runs on every
    // thermal change). Profile quality is otherwise untouched.
    if (th == NSProcessInfoThermalStateSerious) { texMB = MIN(texMB, 128); aniso = MIN(aniso, 2); }
    if (th == NSProcessInfoThermalStateCritical) { texMB = 64; aniso = 1; }
    if (g_memoryPressure) { texMB = MIN(texMB, 64); aniso = MIN(aniso, 2); }
    __atomic_store_n(poolBudgetPtr(), (uint32_t)(texMB * 1024 * 1024), __ATOMIC_RELAXED);
    __atomic_store_n(anisotropyPtr(), (uint32_t)aniso, __ATOMIC_RELAXED);
    gowLog([NSString stringWithFormat:@"perf %@ thermal %@ pool %ldMB aniso %ld%@",
        profile, gowThermalName(th), (long)texMB, (long)aniso,
        g_memoryPressure ? @" memory-pressure" : @""]);
}
// The engine's real scale switch is PS2_SCALE in Documents/
// switches.txt (and 'scale' in keys.ini); PS2_SCALE wins over both
// DK5.resolution and keys.ini at engine start. A stale switches.txt
// (device log: PS2_SCALE=3 under a 2x profile) silently overrode the
// profile and multiplied rain/particle overdraw. Sync those files
// to the effective scale before handover and log every correction.
// An explicit stored DK5.resolution above the profile (a deliberate
// high choice) is honored, never silently cut; only stale file
// values that disagree with the effective scale are rewritten.
static void gowSyncScaleFiles(NSInteger effective) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSDirectoryEnumerator *walk = [[NSFileManager defaultManager] enumeratorAtPath:docs];
    for (NSString *f in walk) {
        NSString *name = f.lastPathComponent;
        BOOL isSwitches = [name isEqualToString:@"switches.txt"];
        BOOL isKeys = [name isEqualToString:@"keys.ini"];
        if (!isSwitches && !isKeys) continue;
        NSString *path = [docs stringByAppendingPathComponent:f];
        NSMutableString *text = [NSMutableString stringWithContentsOfFile:path
                                                                 encoding:NSUTF8StringEncoding error:nil];
        if (!text) continue;
        NSString *pattern = isSwitches ? @"(?m)^\\s*PS2_SCALE\\s*=\\s*(\\d+)\\s*$"
                                       : @"(?m)^\\s*scale\\s*=\\s*(\\d+)\\s*$";
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                            options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:text options:0
                                                   range:NSMakeRange(0, text.length)];
        if (!m) continue;
        NSInteger found = [[text substringWithRange:[m rangeAtIndex:1]] integerValue];
        if (found == effective) continue;
        NSString *line = isSwitches
            ? [NSString stringWithFormat:@"PS2_SCALE=%ld", (long)effective]
            : [NSString stringWithFormat:@"scale = %ld", (long)effective];
        [re replaceMatchesInString:text options:0 range:NSMakeRange(0, text.length)
                      withTemplate:line];
        if ([text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil])
            gowLog([NSString stringWithFormat:@"scale sync %@: %ld -> %ld (profile %@)",
                    f, (long)found, (long)effective, gowProfile()]);
    }
}
static void gowApplyProfile(BOOL userPicked) {
    NSString *profile = gowProfile();
    NSProcessInfoThermalState th = [NSProcessInfo processInfo].thermalState;
    BOOL hot = th >= NSProcessInfoThermalStateSerious ||
               [defs() boolForKey:@"GOW.lastSessionHot"];
    NSInteger stored = [defs() integerForKey:@"DK5.resolution"];
    NSInteger profileScale = [profile isEqualToString:@"cool"] ? 1 : 2;
    NSInteger texMB = [profile isEqualToString:@"cool"] ? 128
                    : [profile isEqualToString:@"quality"] ? 512 : 256;
    NSInteger aniso = [profile isEqualToString:@"cool"] ? 2
                    : [profile isEqualToString:@"quality"] ? 8 : 4;
    NSInteger effective = profileScale;
    if ([profile isEqualToString:@"balanced"] && hot && !userPicked) {
        // One cooler launch after a genuinely hot session; restored
        // automatically once a session stays cool. Fair/slightly-warm
        // never triggers this (see sampleStats).
        effective = 1;
        [defs() setBool:YES forKey:@"GOW.adaptiveResDowngrade"];
        gowLog(@"perf balanced: last session hot, starting 1x this launch");
    } else if ([defs() boolForKey:@"GOW.adaptiveResDowngrade"]) {
        [defs() setBool:NO forKey:@"GOW.adaptiveResDowngrade"];
        [defs() setBool:NO forKey:@"GOW.lastSessionHot"];
        gowLog(@"perf balanced: cool again, back to profile scale");
    }
    // Explicit high choice stored in DK5.resolution (e.g. 3x picked
    // deliberately) wins over the profile floor; graphics are never
    // silently cut. Invalid values clamp to the profile scale.
    if (stored > profileScale && stored <= 4 &&
        ![profile isEqualToString:@"cool"]) {
        effective = stored;
        gowLog([NSString stringWithFormat:
            @"perf %@: explicit stored resolution %ldx honored over profile %ldx",
            profile, (long)stored, (long)profileScale]);
    }
    [defs() setInteger:effective forKey:@"DK5.resolution"];
    [defs() setInteger:texMB forKey:@"DK5.textureCacheMB"];
    [defs() setInteger:aniso forKey:@"DK5.anisotropy"];
    [defs() setBool:NO forKey:@"DK5.frameGeneration"];
    [defs() synchronize];
    gowSyncScaleFiles(effective);
    gowLog([NSString stringWithFormat:@"perf %@ effective scale %ldx pool %ldMB aniso %ld thermal %@",
        profile, (long)effective, (long)texMB, (long)aniso, gowThermalName(th)]);
    gowWritePerfFile();
    gowWriteMetalFXFile();
    gowApplyLiveBudget();
}
static void gowConfigureAudioSession(void) {
    // Match the engine's SDL device (48kHz, 1024-frame blocks =
    // 21.3ms) so iOS does not resample/rebuffer in bigger chunks:
    // fewer wakeups, steadier pacing, no extra latency.
    AVAudioSession *s = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [s setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:0 error:&err];
    [s setPreferredSampleRate:48000 error:nil];
    [s setPreferredIOBufferDuration:1024.0 / 48000.0 error:nil];
    [s setActive:YES error:&err];
    gowLog([NSString stringWithFormat:@"audio session %.0fHz io %.1fms%@",
        s.sampleRate, s.IOBufferDuration * 1000.0,
        err ? [NSString stringWithFormat:@" err %@", err.localizedDescription] : @""]);
}
static void gowValidateShaderCache(void) {
    // Shaders are compiled at build time into a metallib (no
    // in-game compilation); verify it shipped and warm its pages
    // off the main thread so first use does not stall on I/O.
    if ([defs() boolForKey:@"GOW.noPrewarm"]) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *root = [NSBundle mainBundle].bundlePath;
        NSDirectoryEnumerator *walk = [[NSFileManager defaultManager] enumeratorAtPath:root];
        NSUInteger found = 0; unsigned long long bytes = 0;
        for (NSString *f in walk) {
            if (![f.pathExtension isEqualToString:@"metallib"]) continue;
            NSString *path = [root stringByAppendingPathComponent:f];
            NSData *data = [NSData dataWithContentsOfURL:[NSURL fileURLWithPath:path] options:NSDataReadingMappedIfSafe error:nil];
            if (data.length) { found++; bytes += data.length; (void)((const unsigned char *)data.bytes)[0]; }
        }
        gowLog([NSString stringWithFormat:@"shader cache: %lu metallib, %.1fMB, prewarmed",
            (unsigned long)found, bytes / 1048576.0]);
    });
}
static dispatch_source_t g_memorySource = nil;
static void gowInstallPerfObservers(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                    object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *n) {
        NSProcessInfoThermalState th = [NSProcessInfo processInfo].thermalState;
        if (th >= NSProcessInfoThermalStateSerious)
            [defs() setBool:YES forKey:@"GOW.lastSessionHot"];
        gowApplyLiveBudget();
    }];
    g_memorySource = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
        dispatch_get_main_queue());
    dispatch_source_set_event_handler(g_memorySource, ^{
        unsigned long flags = dispatch_source_get_data(g_memorySource);
        g_memoryPressure = (flags & (DISPATCH_MEMORYPRESSURE_WARN |
                                     DISPATCH_MEMORYPRESSURE_CRITICAL)) != 0;
        gowApplyLiveBudget();
        // Pressure is transient; re-check in 30s and restore budget.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (g_memoryPressure) { g_memoryPressure = NO; gowApplyLiveBudget(); }
        });
    });
    dispatch_resume(g_memorySource);
}
// Touch control appearance (Touch Layout sliders, read live in game).
// Screenshot style (2026-12-21): cross D-pad with white arrows, ring
// sticks, shape circles, L/R pills, Opacity/Size in the top bar.
// Default opacity 70%, size 100%.
static double gowControlOpacity() {
    double v = [defs() objectForKey:@"GOW.controlOpacity"]
        ? [defs() doubleForKey:@"GOW.controlOpacity"] : 0.70;
    return MAX(0.15, MIN(1.0, v));
}
static double gowControlSize() {
    double v = [defs() objectForKey:@"GOW.controlSize"]
        ? [defs() doubleForKey:@"GOW.controlSize"] : 1.0;
    return MAX(0.70, MIN(1.30, v));
}

// Build 16: MetalFX upscale setting. Default ON except Quality.
// The shell checks the real MetalFX spatial scaler class exists on
// this device and writes the choice for the engine, which renders
// at a lower internal scale and upscales with CAS sharpening in
// the GS present (the DuoKit present path does not expose its
// drawable for a direct MTLFX encode; see README). Fallback when
// unavailable: setting forced off, full internal scale, no fake.
static BOOL gowMetalFXAvailable(void) {
    return NSClassFromString(@"MTLFXSpatialScalerDescriptor") != nil;
}
static BOOL gowMetalFXOn(void) {
    if (!gowMetalFXAvailable()) return NO;
    if ([defs() objectForKey:@"GOW.metalFX"])
        return [defs() boolForKey:@"GOW.metalFX"];
    return ![gowProfile() isEqualToString:@"quality"];
}
static void gowWriteMetalFXFile(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    [[NSString stringWithFormat:@"%@\n", gowMetalFXOn() ? @"on" : @"off"]
        writeToFile:[docs stringByAppendingPathComponent:@"gow-metalfx.txt"]
         atomically:YES encoding:NSUTF8StringEncoding error:nil];
    gowLog([NSString stringWithFormat:@"metalfx %@ (scaler class %@)",
        gowMetalFXOn() ? @"on: 1.5x internal + CAS upscale" : @"off: full internal scale",
        gowMetalFXAvailable() ? @"present" : @"absent, fallback full scale"]);
}
static UIFont *serifFont(CGFloat size) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *data = [[NSData alloc] initWithBase64EncodedString:@(kFontB64) options:0];
        if (data) {
            CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, data.bytes, data.length, NULL);
            CGFontRef font = CGFontCreateWithDataProvider(provider);
            if (font) { CTFontManagerRegisterGraphicsFont(font, NULL); CGFontRelease(font); }
            CGDataProviderRelease(provider);
        }
    });
    UIFont *f = [UIFont fontWithName:@"NotoSerif-SemiBold" size:size];
    return f ?: [UIFont fontWithName:@"Noto Serif" size:size] ?: [UIFont boldSystemFontOfSize:size];
}
static UILabel *label(NSString *text, UIFont *font, UIColor *color) {
    UILabel *l = [UILabel new]; l.text = text; l.font = font; l.textColor = color;
    l.translatesAutoresizingMaskIntoConstraints = NO; return l;
}
static UIColor *redAccent() { return [UIColor colorWithRed:0.70 green:0.13 blue:0.17 alpha:1]; }

@interface GowShellVC : UIViewController <UIDocumentPickerDelegate>
@property(nonatomic, copy) void (^onContinue)(void);
@property(nonatomic, strong) UILabel *ramLabel;
@property(nonatomic, strong) UILabel *statusLabel;
@property(nonatomic) BOOL discImporting;
@property(nonatomic, strong) NSTimer *ramTimer;
@property(nonatomic, strong) UIScrollView *scrollView;
@property(nonatomic, strong) UIView *leftPanel;
@property(nonatomic, strong) UIView *rightPanel;
@property(nonatomic, strong) NSMutableArray<NSLayoutConstraint *> *valueConstraints;
@property(nonatomic, strong) UIView *touchEditor;
@property(nonatomic, strong) UIView *touchTopBar;
@property(nonatomic, strong) UIView *touchBottomBar;
@property(nonatomic, strong) UIView *touchContainer;
@property(nonatomic, strong) NSMutableArray<UIView *> *touchControls;
@property(nonatomic, strong) UISwitch *touchShowSwitch;
@property(nonatomic, strong) UILabel *touchShowLabel;
@property(nonatomic, strong) UISlider *opacitySlider;
@property(nonatomic, strong) UISlider *sizeSlider;
@property(nonatomic, strong) UILabel *opacityLabel;
@property(nonatomic, strong) UILabel *sizeLabel;
@property(nonatomic) BOOL touchEditorOpen; // landscape-only while YES
@end

@implementation GowShellVC

- (void)viewDidLoad {
    [super viewDidLoad];
    [self applySettings]; // defaults first, so rows read mock values (FPS On etc.)
    UIView *v = self.view; v.backgroundColor = [UIColor blackColor];
    UIImageView *bg = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"Cover.jpg"]];
    bg.contentMode = UIViewContentModeScaleAspectFill; bg.clipsToBounds = YES;
    bg.translatesAutoresizingMaskIntoConstraints = NO; [v addSubview:bg];
    [NSLayoutConstraint activateConstraints:@[
        [bg.topAnchor constraintEqualToAnchor:v.topAnchor], [bg.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
        [bg.leadingAnchor constraintEqualToAnchor:v.leadingAnchor], [bg.trailingAnchor constraintEqualToAnchor:v.trailingAnchor]]];

    // Landscape: exact approved mock fractions of the full frame
    // (mock 1170x541: left x38 y38 w465 h465, right x545 w588, gap 42).
    // Portrait: the same two panels stacked full-width, nothing
    // truncated; the scroll view only scrolls on screens too short
    // for both panels at full content height.
    self.valueConstraints = [NSMutableArray array];
    self.scrollView = [UIScrollView new];
    self.scrollView.backgroundColor = [UIColor clearColor];
    self.scrollView.showsVerticalScrollIndicator = NO;
    [v addSubview:self.scrollView];
    self.leftPanel = [self panel]; self.rightPanel = [self panel];
    self.leftPanel.translatesAutoresizingMaskIntoConstraints = YES;
    self.rightPanel.translatesAutoresizingMaskIntoConstraints = YES;
    [self.scrollView addSubview:self.leftPanel];
    [self.scrollView addSubview:self.rightPanel];
    [self buildLeft:self.leftPanel]; [self buildRight:self.rightPanel];
    [self buildTouchEditor];
    [self updateRAM];
    self.ramTimer = [NSTimer scheduledTimerWithTimeInterval:5 target:self selector:@selector(updateRAM) userInfo:nil repeats:YES];
}
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    // Start menu: portrait + landscape. Touch Layout: landscape only,
    // there is no portrait control layout. Gameplay locks landscape
    // at CONTINUE (lockGameplayToLandscape) and never unlocks.
    if (self.touchEditorOpen) return UIInterfaceOrientationMaskLandscape;
    return UIInterfaceOrientationMaskAllButUpsideDown;
}
- (void)requestLandscape {
    [self setNeedsUpdateOfSupportedInterfaceOrientations];
    if (@available(iOS 16.0, *)) {
        UIWindowScene *scene = self.view.window.windowScene;
        if (scene) {
            UIWindowSceneGeometryPreferencesIOS *prefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc]
                    initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape];
            [scene requestGeometryUpdateWithPreferences:prefs errorHandler:nil];
        }
    }
}
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    [self layoutPanels];
    // Editor appears only in landscape: opening it from portrait
    // forces rotation first, so a portrait layout is never shown.
    if (self.touchEditorOpen && self.touchEditor.hidden &&
        CGRectGetWidth(self.view.bounds) > CGRectGetHeight(self.view.bounds)) {
        [self syncTouchEditor];
        self.touchEditor.hidden = NO;
        [self.view bringSubviewToFront:self.touchEditor];
    }
    [self layoutTouchEditor];
}
- (void)layoutPanels {
    CGRect b = self.view.bounds;
    CGFloat W = CGRectGetWidth(b), H = CGRectGetHeight(b);
    if (W <= 0 || H <= 0) return;
    self.scrollView.frame = b;
    BOOL landscape = W >= H;
    if (landscape) {
        self.scrollView.scrollEnabled = NO;
        self.scrollView.contentSize = b.size;
        self.scrollView.contentOffset = CGPointZero;
        self.leftPanel.frame = CGRectMake(W * 0.0325, H * 0.0702, W * 0.3974, H * 0.8595);
        self.rightPanel.frame = CGRectMake(W * 0.4658, H * 0.0702, W * 0.5026, H * 0.8595);
        for (NSLayoutConstraint *c in self.valueConstraints) c.constant = 231;
    } else {
        CGFloat margin = 16, gap = 14;
        CGFloat top = self.view.safeAreaInsets.top + 14;
        CGFloat panelW = W - margin * 2;
        // Full content height for both panels: no row, button or label
        // is squeezed or truncated in portrait.
        CGFloat panelH = 352;
        CGFloat total = top + panelH + gap + panelH + 16;
        self.scrollView.contentSize = CGSizeMake(W, total);
        self.scrollView.scrollEnabled = total > H;
        self.leftPanel.frame = CGRectMake(margin, top, panelW, panelH);
        self.rightPanel.frame = CGRectMake(margin, top + panelH + gap, panelW, panelH);
        // Settings value column moves left so values and switches both
        // fit the narrower stacked panel at full size.
        CGFloat valueX = MAX(172.0, panelW * 0.50);
        for (NSLayoutConstraint *c in self.valueConstraints) c.constant = valueX;
    }
}
- (UIView *)panel {
    UIView *p = [UIView new];
    p.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.74];
    p.layer.cornerRadius = 14; p.layer.borderWidth = 0.75; p.clipsToBounds = YES;
    p.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
    p.translatesAutoresizingMaskIntoConstraints = NO; return p;
}
- (void)updateRAM {
    double totalGB = round([NSProcessInfo processInfo].physicalMemory / 1073741824.0);
    double freeGB = os_proc_available_memory() / 1073741824.0;
    if (freeGB > totalGB) freeGB = totalGB;
    self.ramLabel.text = [NSString stringWithFormat:@"%.1f/%.1f GB Free", freeGB, totalGB];
}
- (UIButton *)rowButton:(NSString *)title detail:(NSString *)detail action:(SEL)action primary:(BOOL)primary {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = primary ? redAccent() : [[UIColor whiteColor] colorWithAlphaComponent:0.10];
    b.layer.cornerRadius = 10; b.clipsToBounds = YES;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = serifFont(primary ? 25 : 17);
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.7;
    b.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    // Primary gets a drawn play triangle (no emoji/symbol glyphs anywhere).
    b.titleEdgeInsets = UIEdgeInsetsMake(0, primary ? 52 : 18, 0, primary ? 70 : 145); // reserve detail space
    if (primary) {
        CAShapeLayer *tri = [CAShapeLayer layer];
        UIBezierPath *path = [UIBezierPath bezierPath];
        [path moveToPoint:CGPointMake(24, 12)];
        [path addLineToPoint:CGPointMake(24, 33)];
        [path addLineToPoint:CGPointMake(42, 22.5)];
        [path closePath];
        tri.path = path.CGPath;
        tri.fillColor = [UIColor whiteColor].CGColor;
        [b.layer addSublayer:tri];
    }
    UILabel *d = label(detail, [UIFont systemFontOfSize:12], [[UIColor whiteColor] colorWithAlphaComponent:0.75]);
    d.adjustsFontSizeToFitWidth = YES; d.minimumScaleFactor = 0.7;
    d.lineBreakMode = NSLineBreakByTruncatingTail;
    [b addSubview:d];
    if (primary) {
        [NSLayoutConstraint activateConstraints:@[
            [d.trailingAnchor constraintEqualToAnchor:b.trailingAnchor constant:-18],
            [d.centerYAnchor constraintEqualToAnchor:b.centerYAnchor]]];
    } else {
        // Mock: details form a left-aligned column (x278 vs button x68).
        [NSLayoutConstraint activateConstraints:@[
            [d.leadingAnchor constraintEqualToAnchor:b.leadingAnchor constant:151],
            [d.trailingAnchor constraintLessThanOrEqualToAnchor:b.trailingAnchor constant:-10],
            [d.centerYAnchor constraintEqualToAnchor:b.centerYAnchor]]];
    }
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)buildLeft:(UIView *)p {
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"AppIcon60x60@3x.png"]];
    icon.layer.cornerRadius = 10; icon.clipsToBounds = YES;
    icon.translatesAutoresizingMaskIntoConstraints = NO; [p addSubview:icon];
    UILabel *title = label(@"GOD OF WAR", serifFont(26), [UIColor whiteColor]);
    UILabel *sub = label(@"PS2  •  USA  •  Native recomp", [UIFont systemFontOfSize:13],
                         [[UIColor whiteColor] colorWithAlphaComponent:0.8]);
    self.ramLabel = label(@"3.8/6.0 GB Free", [UIFont systemFontOfSize:13],
                          [[UIColor whiteColor] colorWithAlphaComponent:0.9]);
    UIView *dot = [UIView new]; // drawn green dot, vertically centered with the RAM text
    dot.backgroundColor = [UIColor systemGreenColor];
    dot.layer.cornerRadius = 3.5; dot.translatesAutoresizingMaskIntoConstraints = NO;
    for (UILabel *l in @[title, sub, self.ramLabel]) {
        l.adjustsFontSizeToFitWidth = YES; l.minimumScaleFactor = 0.65;
        l.lineBreakMode = NSLineBreakByTruncatingTail; [p addSubview:l];
    }
    [p addSubview:dot];
    // Approved mock: always CONTINUE / Save 1 (save detection missed the
    // real card location and showed PLAY on device).
    UIButton *cont = [self rowButton:@"CONTINUE" detail:@"Save 1"
                              action:@selector(continueTapped) primary:YES];
    UIButton *disc = [self rowButton:@"Add Disc" detail:@"ISO copied to Inbox" action:@selector(addDisc) primary:NO];
    UIButton *saves = [self rowButton:@"Saves" detail:@"Memory card + states" action:@selector(showSaves) primary:NO];
    UIButton *touch = [self rowButton:@"Touch Layout" detail:@"PS2 buttons  •  edit" action:@selector(touchLayout) primary:NO];
    for (UIButton *b in @[cont, disc, saves, touch]) [p addSubview:b];
    UILabel *ver = label(@"1.0", [UIFont systemFontOfSize:12], [[UIColor whiteColor] colorWithAlphaComponent:0.8]);
    UILabel *ctrl = label(@"Controller supported", [UIFont systemFontOfSize:12],
                          [[UIColor whiteColor] colorWithAlphaComponent:0.8]);
    ctrl.adjustsFontSizeToFitWidth = YES; ctrl.minimumScaleFactor = 0.7;
    self.statusLabel = label(@"", [UIFont systemFontOfSize:11], [UIColor systemGreenColor]);
    self.statusLabel.adjustsFontSizeToFitWidth = YES; self.statusLabel.minimumScaleFactor = 0.7;
    self.statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [p addSubview:ver]; [p addSubview:ctrl]; [p addSubview:self.statusLabel];
    CGFloat m = 22;
    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:m],
        [icon.topAnchor constraintEqualToAnchor:p.topAnchor constant:m],
        [icon.widthAnchor constraintEqualToConstant:65], [icon.heightAnchor constraintEqualToConstant:65],
        [title.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:14],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:p.trailingAnchor constant:-m],
        [title.topAnchor constraintEqualToAnchor:p.topAnchor constant:m + 4],
        [sub.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [sub.trailingAnchor constraintLessThanOrEqualToAnchor:p.trailingAnchor constant:-m],
        [sub.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:2],
        [dot.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [dot.widthAnchor constraintEqualToConstant:7], [dot.heightAnchor constraintEqualToConstant:7],
        [dot.centerYAnchor constraintEqualToAnchor:self.ramLabel.centerYAnchor],
        [self.ramLabel.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:6],
        [self.ramLabel.trailingAnchor constraintLessThanOrEqualToAnchor:p.trailingAnchor constant:-m],
        [self.ramLabel.topAnchor constraintEqualToAnchor:sub.bottomAnchor constant:2],
        [cont.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:m],
        [cont.trailingAnchor constraintEqualToAnchor:p.trailingAnchor constant:-m],
        [cont.topAnchor constraintEqualToAnchor:icon.bottomAnchor constant:16],
        [cont.heightAnchor constraintEqualToConstant:45],
        [disc.leadingAnchor constraintEqualToAnchor:cont.leadingAnchor],
        [disc.trailingAnchor constraintEqualToAnchor:cont.trailingAnchor],
        [disc.topAnchor constraintEqualToAnchor:cont.bottomAnchor constant:9],
        [disc.heightAnchor constraintEqualToConstant:38],
        [saves.leadingAnchor constraintEqualToAnchor:cont.leadingAnchor],
        [saves.trailingAnchor constraintEqualToAnchor:cont.trailingAnchor],
        [saves.topAnchor constraintEqualToAnchor:disc.bottomAnchor constant:9],
        [saves.heightAnchor constraintEqualToConstant:38],
        [touch.leadingAnchor constraintEqualToAnchor:cont.leadingAnchor],
        [touch.trailingAnchor constraintEqualToAnchor:cont.trailingAnchor],
        [touch.topAnchor constraintEqualToAnchor:saves.bottomAnchor constant:9],
        [touch.heightAnchor constraintEqualToConstant:38],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:m],
        [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:p.trailingAnchor constant:-m],
        [self.statusLabel.topAnchor constraintEqualToAnchor:touch.bottomAnchor constant:6],
        [ver.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:m],
        [ver.topAnchor constraintGreaterThanOrEqualToAnchor:self.statusLabel.bottomAnchor constant:4],
        [ver.bottomAnchor constraintEqualToAnchor:p.bottomAnchor constant:-7],
        [ctrl.leadingAnchor constraintGreaterThanOrEqualToAnchor:ver.trailingAnchor constant:12],
        [ctrl.trailingAnchor constraintEqualToAnchor:p.trailingAnchor constant:-m],
        [ctrl.centerYAnchor constraintEqualToAnchor:ver.centerYAnchor]]];
}
- (void)continueTapped { [self.ramTimer invalidate]; self.ramTimer = nil; [self applySettings]; if (self.onContinue) self.onContinue(); }
- (void)touchLayout {
    // Edit mode only: show the PS2 controls in the shell. This must
    // never hand over to DuoKit or start the game. Landscape only:
    // from portrait this forces the phone horizontal first and the
    // editor is revealed by viewWillLayoutSubviews once rotated.
    self.touchEditorOpen = YES;
    [self requestLandscape];
    if (CGRectGetWidth(self.view.bounds) > CGRectGetHeight(self.view.bounds)) {
        [self syncTouchEditor];
        self.touchEditor.hidden = NO;
        [self.view bringSubviewToFront:self.touchEditor];
        [self layoutTouchEditor];
    }
}
- (void)addDisc {
    if (self.discImporting) {
        self.statusLabel.text = @"Disc copy already running\u2026";
        return;
    }
    // asCopy:NO: asCopy:YES already made one full ISO copy in tmp,
    // then the old code copied it twice more (Inbox + Documents)
    // on the main thread after deleting the good disc first.
    // Now: one background copy, straight into Inbox staging.
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:NO];
    picker.delegate = self; picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)picker {
    self.statusLabel.text = @"Add Disc cancelled \u2014 existing disc untouched";
}
- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *src = urls.firstObject; if (!src || self.discImporting) return;
    if (![src.pathExtension.lowercaseString isEqualToString:@"iso"]) {
        self.statusLabel.text = @"Pick an .iso disc \u2014 existing disc untouched";
        return;
    }
    self.discImporting = YES;
    self.statusLabel.text = [NSString stringWithFormat:
        @"Copying disc to Inbox\u2026 %@ (keep app open)", src.lastPathComponent];
    NSString *name = [[src.lastPathComponent copy] autorelease];
    NSURL *srcCopy = src; // block retains it; scope opened below
    BOOL scoped = [srcCopy startAccessingSecurityScopedResource];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *docs = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *inbox = [docs stringByAppendingPathComponent:@"Inbox"];
        [fm createDirectoryAtPath:inbox withIntermediateDirectories:YES
                       attributes:nil error:nil];
        NSString *dst = [inbox stringByAppendingPathComponent:name];
        NSString *staging = [inbox stringByAppendingPathComponent:
            [NSString stringWithFormat:@".gow-import-%@.tmp",
                [[NSUUID UUID] UUIDString]]];
        NSError *err = nil;
        unsigned long long srcSize = [[fm attributesOfItemAtPath:srcCopy.path
            error:&err][NSFileSize] unsignedLongLongValue];
        if (!err && srcSize > 0) {
            NSDictionary *fs = [fm attributesOfFileSystemForPath:inbox error:nil];
            unsigned long long freeBytes =
                [fs[NSFileSystemFreeSize] unsignedLongLongValue];
            // Staging lives beside the old disc until the swap, so
            // the copy needs its full size free; fail before
            // touching anything if it will not fit.
            if (freeBytes > 0 && freeBytes < srcSize + 64ull * 1024 * 1024)
                err = [NSError errorWithDomain:@"GOWDisc" code:1 userInfo:@{
                    NSLocalizedDescriptionKey: [NSString stringWithFormat:
                        @"not enough free space (need %.1f GB)",
                        srcSize / 1073741824.0]}];
        }
        BOOL ok = !err && srcSize > 0 &&
            [fm copyItemAtURL:srcCopy
                        toURL:[NSURL fileURLWithPath:staging] error:&err];
        if (ok) {
            unsigned long long stagedSize =
                [[fm attributesOfItemAtPath:staging error:nil][NSFileSize]
                    unsignedLongLongValue];
            ok = stagedSize == srcSize;
            if (!ok) err = [NSError errorWithDomain:@"GOWDisc" code:2
                userInfo:@{NSLocalizedDescriptionKey:
                    @"copy size mismatch, old disc kept"}];
        }
        if (ok) {
            // Only now, with a verified staging copy on the same
            // volume, swap it in. The good disc is never deleted
            // before its replacement is complete.
            if ([fm fileExistsAtPath:dst])
                ok = [fm replaceItemAtURL:[NSURL fileURLWithPath:dst]
                            withItemAtURL:[NSURL fileURLWithPath:staging]
                           backupItemName:nil options:0
                         resultingItemURL:nil error:&err];
            else
                ok = [fm moveItemAtPath:staging toPath:dst error:&err];
        }
        if (!ok) [fm removeItemAtPath:staging error:nil];
        if (scoped) [srcCopy stopAccessingSecurityScopedResource];
        NSString *msg = ok
            ? [NSString stringWithFormat:@"Disc copied to Inbox: %@", name]
            : [NSString stringWithFormat:@"Disc copy failed (%@) \u2014 old disc kept",
                err.localizedDescription ?: @"unknown error"];
        gowLog([NSString stringWithFormat:@"add disc %@: %@ %.2fGB",
            ok ? @"ok" : @"FAILED", name, srcSize / 1073741824.0]);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.discImporting = NO;
            self.statusLabel.text = msg;
        });
    });
}
- (void)showSaves {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSMutableArray *found = [NSMutableArray array];
    NSDirectoryEnumerator *walk = [[NSFileManager defaultManager] enumeratorAtPath:docs];
    for (NSString *f in walk)
        if ([f.pathExtension.lowercaseString isEqualToString:@"ps2"] || [f.lastPathComponent containsString:@"card"] || [f.lastPathComponent containsString:@"state"])
            [found addObject:f.lastPathComponent];
    NSString *msg = found.count ? [found componentsJoinedByString:@"\n"]
                                : @"No memory card yet — start the game and save once.";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Saves" message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// Settings rows: label, value label, switch. Values drive real DK5.* keys.
// Compact 33pt row pitch so all 8 rows + note fit a landscape phone panel
// with no overlap; name/value are bounded and shrink instead of colliding.
- (void)buildRight:(UIView *)p {
    UILabel *title = label(@"SETTINGS", serifFont(24), [UIColor whiteColor]);
    UILabel *tuned = label(@"iPhone 14 tuned", [UIFont systemFontOfSize:14],
                           [UIColor colorWithRed:1 green:0.55 blue:0.5 alpha:1]);
    tuned.adjustsFontSizeToFitWidth = YES; tuned.minimumScaleFactor = 0.7;
    [p addSubview:title]; [p addSubview:tuned];
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:22],
        [title.topAnchor constraintEqualToAnchor:p.topAnchor constant:22],
        [tuned.leadingAnchor constraintGreaterThanOrEqualToAnchor:title.trailingAnchor constant:12],
        [tuned.trailingAnchor constraintEqualToAnchor:p.trailingAnchor constant:-22],
        [tuned.centerYAnchor constraintEqualToAnchor:title.centerYAnchor]]];
    NSArray *rows = @[
        @[@"Resolution", @"resolution"], @[@"Frame cap", @"framecap"],
        @[@"FPS counter", @"fps"], @[@"Touch controls", @"touch"],
        @[@"Finger look", @"fingerlook"],
        @[@"Texture budget", @"texture"], @[@"Shader pre-warm", @"prewarm"],
        @[@"Performance", @"performance"], @[@"MetalFX upscale", @"metalfx"], @[@"Aspect ratio", @"aspect"]];
    UIView *prev = title;
    for (NSArray *row in rows) {
        UILabel *name = label(row[0], [UIFont systemFontOfSize:14], [UIColor whiteColor]);
        UILabel *value = label([self valueText:row[1]], [UIFont systemFontOfSize:14],
                               [[UIColor whiteColor] colorWithAlphaComponent:0.8]);
        for (UILabel *l in @[name, value]) {
            l.adjustsFontSizeToFitWidth = YES; l.minimumScaleFactor = 0.7;
            l.lineBreakMode = NSLineBreakByTruncatingTail;
        }
        value.tag = 100; value.accessibilityIdentifier = row[1];
        if ([row[1] isEqualToString:@"aspect"] || [row[1] isEqualToString:@"performance"]) {
            // Aspect ratio selector: tap to cycle Native / 16:9 / 4:3 /
            // Stretch. Native = Hor+ FOV expanded to the screen aspect,
            // fill with no stretch (see patches/ + apply_shell.py).
            value.hidden = YES;
            UIButton *sel = [UIButton buttonWithType:UIButtonTypeCustom];
            sel.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
            sel.layer.cornerRadius = 8; sel.clipsToBounds = YES;
            sel.titleLabel.font = [UIFont systemFontOfSize:14];
            sel.titleLabel.adjustsFontSizeToFitWidth = YES;
            sel.titleLabel.minimumScaleFactor = 0.7;
            [sel setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            sel.tag = 101; sel.accessibilityIdentifier = row[1];
            [sel addTarget:self action:([row[1] isEqualToString:@"aspect"] ? @selector(cycleAspect) : @selector(cyclePerformance)) forControlEvents:UIControlEventTouchUpInside];
            UIView *line = [UIView new];
            line.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.25];
            for (UIView *x in @[name, value, sel, line]) { x.translatesAutoresizingMaskIntoConstraints = NO; [p addSubview:x]; }
            NSLayoutConstraint *vc = [sel.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:231];
            [self.valueConstraints addObject:vc];
            [NSLayoutConstraint activateConstraints:@[
                [name.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:22],
                [name.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:4],
                vc,
                [sel.trailingAnchor constraintEqualToAnchor:p.trailingAnchor constant:-22],
                [sel.centerYAnchor constraintEqualToAnchor:name.centerYAnchor],
                [sel.heightAnchor constraintEqualToConstant:28],
                [name.trailingAnchor constraintLessThanOrEqualToAnchor:sel.leadingAnchor constant:-10],
                [line.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:22],
                [line.trailingAnchor constraintEqualToAnchor:p.trailingAnchor constant:-22],
                [line.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:4],
                [line.heightAnchor constraintEqualToConstant:1]]];
            [self refreshAspectButton:sel];
            prev = line;
            continue;
        }
        UISwitch *sw = [UISwitch new];
        sw.onTintColor = redAccent(); sw.accessibilityIdentifier = row[1];
        sw.on = [self switchOn:row[1]];
        sw.transform = CGAffineTransformMakeScale(0.94, 0.76); // mock switch 66x32px = 48x23pt
        [sw addTarget:self action:@selector(settingChanged:) forControlEvents:UIControlEventValueChanged];
        UIView *line = [UIView new];
        line.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.25];
        for (UIView *x in @[name, value, sw, line]) { x.translatesAutoresizingMaskIntoConstraints = NO; [p addSubview:x]; }
        [NSLayoutConstraint activateConstraints:@[
            [name.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:22],
            [name.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:(prev == title ? 8 : 4)],
            [sw.trailingAnchor constraintEqualToAnchor:p.trailingAnchor constant:-22],
            [sw.centerYAnchor constraintEqualToAnchor:name.centerYAnchor],
            [self valueConstraintFor:value panel:p],
            [value.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-8],
            [value.centerYAnchor constraintEqualToAnchor:name.centerYAnchor],
            [name.trailingAnchor constraintLessThanOrEqualToAnchor:value.leadingAnchor constant:-10],
            [line.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:22],
            [line.trailingAnchor constraintEqualToAnchor:p.trailingAnchor constant:-22],
            [line.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:4],
            [line.heightAnchor constraintEqualToConstant:1]]];
        prev = line;
    }
    UILabel *note = label(@"Changes apply next launch where noted", [UIFont systemFontOfSize:12],
                          [[UIColor whiteColor] colorWithAlphaComponent:0.7]);
    note.adjustsFontSizeToFitWidth = YES; note.minimumScaleFactor = 0.7;
    [p addSubview:note];
    [NSLayoutConstraint activateConstraints:@[
        [note.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:22],
        [note.trailingAnchor constraintLessThanOrEqualToAnchor:p.trailingAnchor constant:-22],
        [note.topAnchor constraintGreaterThanOrEqualToAnchor:prev.bottomAnchor constant:6],
        [note.bottomAnchor constraintEqualToAnchor:p.bottomAnchor constant:-9]]];
}
- (NSLayoutConstraint *)valueConstraintFor:(UILabel *)value panel:(UIView *)p {
    NSLayoutConstraint *c = [value.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:231];
    [self.valueConstraints addObject:c];
    return c;
}
- (NSString *)aspectMode {
    NSString *m = [defs() stringForKey:@"GOW.aspectMode"];
    return m.length ? m : @"native";
}
- (void)writeAspectFile {
    // The engine reads this before it starts (apply_shell.py injects
    // the reader): native / 16:9 / 4:3 / stretch.
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    // Native must fill THIS screen: carry its real landscape aspect
    // (max/min, rotation-proof) so Hor+ FOV + present match it
    // exactly on any iPhone -- no tiny window, no black bars, no
    // stretch. The old fixed 852x393 only matched iPhone 14.
    CGRect screen = self.view.window.windowScene.screen.bounds;
    if (CGRectIsEmpty(screen)) screen = [UIScreen mainScreen].bounds;
    CGFloat wide = MAX(CGRectGetWidth(screen), CGRectGetHeight(screen));
    CGFloat tall = MIN(CGRectGetWidth(screen), CGRectGetHeight(screen));
    double aspect = tall > 0 ? wide / tall : 852.0 / 393.0;
    [[NSString stringWithFormat:@"%@ %.4f\n", [self aspectMode], aspect]
        writeToFile:[docs stringByAppendingPathComponent:@"gow-aspect.txt"]
         atomically:YES encoding:NSUTF8StringEncoding error:nil];
    gowLog([NSString stringWithFormat:@"aspect %@ screen %.4f (native Hor+ fill)",
        [self aspectMode], aspect]);
}
- (void)refreshAspectButton:(UIButton *)b {
    [b setTitle:[NSString stringWithFormat:@"%@  \u203a", [self valueText:b.accessibilityIdentifier]]
       forState:UIControlStateNormal];
}
- (void)cyclePerformance {
    NSArray *modes = @[@"cool", @"balanced", @"quality"];
    NSUInteger i = [modes indexOfObject:gowProfile()];
    NSString *next = modes[(i == NSNotFound ? 1 : i + 1) % modes.count];
    [defs() setObject:next forKey:@"GOW.perfProfile"];
    [defs() setBool:NO forKey:@"GOW.adaptiveResDowngrade"];
    [defs() synchronize];
    gowApplyProfile(YES);
    for (UIView *x in self.view.subviews) [self refreshValues:x];
}
- (void)cycleAspect {
    NSArray *modes = @[@"native", @"16:9", @"4:3", @"stretch"];
    NSUInteger i = [modes indexOfObject:[self aspectMode]];
    NSString *next = modes[(i == NSNotFound ? 0 : i + 1) % modes.count];
    [defs() setObject:next forKey:@"GOW.aspectMode"];
    [defs() synchronize];
    [self writeAspectFile];
    for (UIView *x in self.view.subviews) [self refreshValues:x];
}
- (BOOL)switchOn:(NSString *)key {
    if ([key isEqualToString:@"resolution"]) return [defs() integerForKey:@"DK5.resolution"] != 1;
    if ([key isEqualToString:@"framecap"]) return [defs() integerForKey:@"DK5.frameRate"] != 30;
    if ([key isEqualToString:@"fps"]) return [defs() boolForKey:@"GOW.fpsCounter"];
    if ([key isEqualToString:@"touch"]) return ![defs() boolForKey:@"GOW.touchHidden"];
    if ([key isEqualToString:@"fingerlook"]) return [defs() boolForKey:@"GOW.fingerLook"];
    if ([key isEqualToString:@"texture"]) return [defs() integerForKey:@"DK5.textureCacheMB"] > 256;
    if ([key isEqualToString:@"prewarm"]) return ![defs() boolForKey:@"GOW.noPrewarm"];
    if ([key isEqualToString:@"metalfx"]) return gowMetalFXOn();
    if ([key isEqualToString:@"performance"]) return YES;
    return YES;
}
- (NSString *)valueText:(NSString *)key {
    if ([key isEqualToString:@"resolution"]) {
        NSInteger r = [defs() integerForKey:@"DK5.resolution"]; if (!r) r = 2;
        return [NSString stringWithFormat:@"%ld×  Native%@", (long)r, r > 1 ? @"+" : @""];
    }
    if ([key isEqualToString:@"framecap"]) return [defs() integerForKey:@"DK5.frameRate"] == 30 ? @"30 FPS" : @"60 FPS";
    if ([key isEqualToString:@"fps"]) return [defs() boolForKey:@"GOW.fpsCounter"] ? @"On" : @"Off";
    if ([key isEqualToString:@"touch"]) return [defs() boolForKey:@"GOW.touchHidden"] ? @"Hidden"
        : [NSString stringWithFormat:@"Overlay  •  %.0f%%", gowControlOpacity() * 100];
    if ([key isEqualToString:@"fingerlook"]) return [defs() boolForKey:@"GOW.fingerLook"] ? @"Swipe" : @"Off";
    if ([key isEqualToString:@"texture"]) { NSInteger mb = [defs() integerForKey:@"DK5.textureCacheMB"];
        return mb > 256 ? @"High" : (mb > 0 && mb < 256 ? @"Cool" : @"Balanced"); }
    if ([key isEqualToString:@"prewarm"]) return [defs() boolForKey:@"GOW.noPrewarm"] ? @"Off" : @"On launch";
    if ([key isEqualToString:@"performance"]) {
        NSString *m = gowProfile();
        NSInteger r = [defs() integerForKey:@"DK5.resolution"]; if (!r) r = 2;
        NSString *name = [m isEqualToString:@"cool"] ? @"Cool"
                       : [m isEqualToString:@"quality"] ? @"Quality" : @"Balanced";
        return [NSString stringWithFormat:@"%@ %ld×", name, (long)r];
    }
    if ([key isEqualToString:@"metalfx"])
        return gowMetalFXAvailable()
            ? (gowMetalFXOn() ? @"1.5× + CAS" : @"Off")
            : @"Unavailable";
    if ([key isEqualToString:@"aspect"]) {
        NSString *m = [self aspectMode];
        if ([m isEqualToString:@"16:9"]) return @"16:9";
        if ([m isEqualToString:@"4:3"]) return @"4:3";
        if ([m isEqualToString:@"stretch"]) return @"Stretch";
        return @"Native";
    }
    return @"Native";
}
- (void)settingChanged:(UISwitch *)sw {
    NSString *key = sw.accessibilityIdentifier; BOOL on = sw.on;
    if ([key isEqualToString:@"resolution"]) {
        // Resolution is profile-owned; route the pick through the
        // profile so it sticks instead of being overwritten at the
        // next launch. Off = Cool 1x, On = Balanced 2x (Quality
        // keeps its 2x + big budget).
        if (!on) [defs() setObject:@"cool" forKey:@"GOW.perfProfile"];
        else if ([gowProfile() isEqualToString:@"cool"])
            [defs() setObject:@"balanced" forKey:@"GOW.perfProfile"];
        [defs() setBool:NO forKey:@"GOW.adaptiveResDowngrade"];
        gowApplyProfile(YES);
    }
    else if ([key isEqualToString:@"framecap"]) [defs() setInteger:(on ? 60 : 30) forKey:@"DK5.frameRate"];
    else if ([key isEqualToString:@"fps"]) [defs() setBool:on forKey:@"GOW.fpsCounter"];
    else if ([key isEqualToString:@"touch"]) [self setTouchHidden:!on];
    else if ([key isEqualToString:@"fingerlook"]) { [defs() setBool:on forKey:@"GOW.fingerLook"]; [self syncTouchEditor]; }
    else if ([key isEqualToString:@"texture"]) {
        if (on) [defs() setObject:@"quality" forKey:@"GOW.perfProfile"];
        else if ([gowProfile() isEqualToString:@"quality"])
            [defs() setObject:@"balanced" forKey:@"GOW.perfProfile"];
        gowApplyProfile(YES);
    }
    else if ([key isEqualToString:@"prewarm"]) [defs() setBool:!on forKey:@"GOW.noPrewarm"];
    else if ([key isEqualToString:@"metalfx"]) { [defs() setBool:on forKey:@"GOW.metalFX"]; gowWriteMetalFXFile(); }
    else if ([key isEqualToString:@"performance"]) gowApplyProfile(YES);
    [defs() synchronize];
    for (UIView *x in self.view.subviews) [self refreshValues:x];
}
- (void)refreshValues:(UIView *)v {
    if ([v isKindOfClass:[UILabel class]] && v.tag == 100)
        ((UILabel *)v).text = [self valueText:v.accessibilityIdentifier];
    if ([v isKindOfClass:[UIButton class]] && v.tag == 101)
        [self refreshAspectButton:(UIButton *)v];
    for (UIView *s in v.subviews) [self refreshValues:s];
}
- (void)applySettings {
    // Defaults for first launch (iPhone 14 tuned), never overwrite user picks.
    if (![defs() objectForKey:@"DK5.resolution"]) [defs() setInteger:2 forKey:@"DK5.resolution"];
    if (![defs() objectForKey:@"DK5.frameRate"]) [defs() setInteger:60 forKey:@"DK5.frameRate"];
    if (![defs() objectForKey:@"DK5.textureCacheMB"]) [defs() setInteger:256 forKey:@"DK5.textureCacheMB"];
    if (![defs() objectForKey:@"DK5.anisotropy"]) [defs() setInteger:4 forKey:@"DK5.anisotropy"];
    if (![defs() objectForKey:@"GOW.fpsCounter"]) [defs() setBool:YES forKey:@"GOW.fpsCounter"];
    if (![defs() objectForKey:@"GOW.aspectMode"]) [defs() setObject:@"native" forKey:@"GOW.aspectMode"];
    if (![defs() objectForKey:@"GOW.fingerLook"]) [defs() setBool:YES forKey:@"GOW.fingerLook"];
    if (![defs() objectForKey:@"GOW.controlOpacity"]) [defs() setDouble:0.70 forKey:@"GOW.controlOpacity"];
    if (![defs() objectForKey:@"GOW.controlSize"]) [defs() setDouble:1.0 forKey:@"GOW.controlSize"];
    [self writeAspectFile];
    // One-time: controls must pop up in gameplay. A stale hidden
    // state from the DuoKit-pad builds left the title screen with
    // no controls at all, so this build resets visibility once;
    // the Touch controls switch can hide them again after that.
    if (![defs() objectForKey:@"GOW.ownOverlayV1"]) {
        [defs() setBool:NO forKey:@"GOW.touchHidden"];
        [defs() setBool:YES forKey:@"GOW.ownOverlayV1"];
    }
    // One-time: back to the screenshot control style. Clears saved
    // positions from the DualShock-pieces layout, restores Opacity
    // 70% / Size 100%, controls shown, finger look on (no right
    // stick; L3/R3 pills stay). Slider/drag changes persist after.
    if (![defs() objectForKey:@"GOW.crossPadV1"]) {
        for (NSString *n in @[@"L2", @"L1", @"R1", @"R2", @"dpad", @"lstick",
                              @"rstick", @"triangle", @"square", @"circle",
                              @"cross", @"L3", @"R3", @"select", @"start"])
            [defs() removeObjectForKey:[@"GOW.touchLayout." stringByAppendingString:n]];
        [defs() setDouble:0.70 forKey:@"GOW.controlOpacity"];
        [defs() setDouble:1.0 forKey:@"GOW.controlSize"];
        [defs() setBool:NO forKey:@"GOW.touchHidden"];
        [defs() setBool:YES forKey:@"GOW.fingerLook"];
        [defs() setBool:YES forKey:@"GOW.crossPadV1"];
    }
    // The shell draws its own full PS2 overlay in game (DuoKit's pad
    // never showed on device), so DuoKit's pad stays hidden: enum
    // 0 = Auto, 1 = Always On, 2 = Hidden.
    [defs() setInteger:2 forKey:@"DK5.touchMode"];
    [defs() setBool:NO forKey:@"DK5.performanceHUD"]; // our FPS overlay instead
    if (![defs() objectForKey:@"GOW.perfV1"]) {
        [defs() setObject:@"balanced" forKey:@"GOW.perfProfile"];
        [defs() setBool:YES forKey:@"GOW.perfV1"];
    }
    [defs() synchronize];
    gowInstallPerfObservers();
    gowApplyProfile(NO);
    [self forceWidescreenKeys];
}
// keys.ini 'widescreen = off' (quick menu) overrides --widescreen and brings
// back black bars; pin it on wherever the game keeps it under Documents.
- (void)forceWidescreenKeys {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSDirectoryEnumerator *walk = [[NSFileManager defaultManager] enumeratorAtPath:docs];
    for (NSString *f in walk) {
        if (![f.lastPathComponent isEqualToString:@"keys.ini"]) continue;
        NSString *path = [docs stringByAppendingPathComponent:f];
        NSMutableString *text = [NSMutableString stringWithContentsOfFile:path
                                                                 encoding:NSUTF8StringEncoding error:nil];
        if (!text) continue;
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(?m)^\\s*widescreen\\s*=.*$"
                                                                            options:0 error:nil];
        if ([re numberOfMatchesInString:text options:0 range:NSMakeRange(0, text.length)])
            [re replaceMatchesInString:text options:0 range:NSMakeRange(0, text.length)
                          withTemplate:@"widescreen = on"];
        else
            [text appendString:@"\nwidescreen = on\n"];
        [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}
// ---- Touch Layout editor (shell only, never launches the game) ----
- (void)setTouchHidden:(BOOL)hidden {
    [defs() setBool:hidden forKey:@"GOW.touchHidden"];
    // Visibility drives the shell's own in-game overlay. DuoKit's
    // pad stays hidden (2) either way: it never showed on device
    // and the own overlay replaces it. The editor preview below
    // always shows the controls, dimmed while hidden.
    [defs() setInteger:2 forKey:@"DK5.touchMode"];
    [defs() synchronize];
    [self syncTouchEditor];
    for (UIView *x in self.view.subviews) [self refreshValues:x];
}
- (void)syncTouchEditor {
    BOOL hidden = [defs() boolForKey:@"GOW.touchHidden"];
    self.touchShowSwitch.on = !hidden;
    self.touchShowLabel.text = hidden ? @"Controls hidden in game" : @"Show controls in game";
    // Editor preview matches the game: same opacity (dimmed further
    // while hidden) and same size scale on every control.
    double opacity = gowControlOpacity(), scale = gowControlSize();
    self.touchContainer.alpha = hidden ? opacity * 0.45 : opacity;
    for (UIView *c in self.touchControls)
        c.transform = CGAffineTransformMakeScale(scale, scale);
    if (self.opacitySlider) {
        self.opacitySlider.value = (float)opacity;
        self.opacityLabel.text = [NSString stringWithFormat:@"%.0f%%", opacity * 100];
    }
    if (self.sizeSlider) {
        self.sizeSlider.value = (float)scale;
        self.sizeLabel.text = [NSString stringWithFormat:@"%.0f%%", scale * 100];
    }
    // No right stick: finger-look swipe drives the camera, L3/R3
    // pills stay (rage = hold both). PS2 pad button toggles
    // show/hide; it dims while controls are hidden in game.
    UIView *pad = [self.touchTopBar viewWithTag:78];
    if (pad) pad.alpha = hidden ? 0.45 : 1.0;
}
- (UIView *)touchControl:(NSString *)name title:(NSString *)title size:(CGSize)size shape:(NSString *)shape {
    UIView *c = [UIView new];
    c.accessibilityIdentifier = name;
    c.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.80];
    c.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.85].CGColor;
    c.layer.borderWidth = 1;
    c.layer.cornerRadius = MIN(size.width, size.height) / 2;
    c.frame = CGRectMake(0, 0, size.width, size.height);
    if (shape) {
        CAShapeLayer *s = [CAShapeLayer layer];
        UIBezierPath *path = [UIBezierPath bezierPath];
        CGFloat w = size.width, h = size.height, cx = w / 2, cy = h / 2, r = MIN(w, h) * 0.24;
        UIColor *color = [UIColor whiteColor];
        if ([shape isEqualToString:@"triangle"]) {
            color = [UIColor colorWithRed:0.35 green:0.95 blue:0.65 alpha:1];
            [path moveToPoint:CGPointMake(cx, cy - r)];
            [path addLineToPoint:CGPointMake(cx + r, cy + r * 0.85)];
            [path addLineToPoint:CGPointMake(cx - r, cy + r * 0.85)];
            [path closePath];
        } else if ([shape isEqualToString:@"circle"]) {
            color = [UIColor colorWithRed:1 green:0.45 blue:0.45 alpha:1];
            [path addArcWithCenter:CGPointMake(cx, cy) radius:r startAngle:0 endAngle:M_PI * 2 clockwise:YES];
        } else if ([shape isEqualToString:@"square"]) {
            color = [UIColor colorWithRed:1 green:0.62 blue:0.85 alpha:1];
            [path appendPath:[UIBezierPath bezierPathWithRect:CGRectMake(cx - r * 0.85, cy - r * 0.85, r * 1.7, r * 1.7)]];
        } else if ([shape isEqualToString:@"cross"]) {
            color = [UIColor colorWithRed:0.55 green:0.70 blue:1 alpha:1];
            [path moveToPoint:CGPointMake(cx - r * 0.8, cy - r * 0.8)];
            [path addLineToPoint:CGPointMake(cx + r * 0.8, cy + r * 0.8)];
            [path moveToPoint:CGPointMake(cx + r * 0.8, cy - r * 0.8)];
            [path addLineToPoint:CGPointMake(cx - r * 0.8, cy + r * 0.8)];
        } else if ([shape isEqualToString:@"dpad"]) {
            // Screenshot cross D-pad: one plus shape, black fill,
            // thin white outline, white triangle arrows at the ends.
            c.backgroundColor = [UIColor clearColor];
            c.layer.borderWidth = 0;
            CGFloat a = w * 0.17, b = w / 2;
            CGPoint pts[12] = {{-a, -b}, {a, -b}, {a, -a}, {b, -a},
                               {b, a}, {a, a}, {a, b}, {-a, b},
                               {-a, a}, {-b, a}, {-b, -a}, {-a, -a}};
            UIBezierPath *cross = [UIBezierPath bezierPath];
            for (int i = 0; i < 12; i++) {
                CGPoint pt = CGPointMake(cx + pts[i].x, cy + pts[i].y);
                if (i == 0) [cross moveToPoint:pt]; else [cross addLineToPoint:pt];
            }
            [cross closePath];
            CAShapeLayer *cl = [CAShapeLayer layer];
            cl.path = cross.CGPath;
            cl.fillColor = [[UIColor blackColor] colorWithAlphaComponent:0.80].CGColor;
            cl.strokeColor = [[UIColor whiteColor] colorWithAlphaComponent:0.85].CGColor;
            cl.lineWidth = 1;
            [c.layer addSublayer:cl];
            for (int dir = 0; dir < 4; dir++) { // up, right, down, left
                CGFloat dx = (dir == 1) ? 1 : (dir == 3) ? -1 : 0;
                CGFloat dy = (dir == 2) ? 1 : (dir == 0) ? -1 : 0;
                CGFloat px = cx + dx * b * 0.70, py = cy + dy * b * 0.70;
                CGFloat t = w * 0.070;
                UIBezierPath *tri = [UIBezierPath bezierPath];
                [tri moveToPoint:CGPointMake(px + dx * t, py + dy * t)];
                [tri addLineToPoint:CGPointMake(px - dy * t - dx * t * 0.6,
                                                py + dx * t - dy * t * 0.6)];
                [tri addLineToPoint:CGPointMake(px + dy * t - dx * t * 0.6,
                                                py - dx * t - dy * t * 0.6)];
                [tri closePath];
                CAShapeLayer *tl = [CAShapeLayer layer];
                tl.path = tri.CGPath;
                tl.fillColor = [UIColor whiteColor].CGColor;
                [c.layer addSublayer:tl];
            }
            s.path = nil;
        } else if ([shape isEqualToString:@"stick"]) {
            // Screenshot ring stick: outer ring, inner ring, dark
            // center knob ring. No solid knob.
            c.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];
            [path addArcWithCenter:CGPointMake(cx, cy) radius:w * 0.36
                        startAngle:0 endAngle:M_PI * 2 clockwise:YES];
            s.fillColor = [UIColor clearColor].CGColor;
            CAShapeLayer *knob = [CAShapeLayer layer];
            knob.path = [UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(cx - w * 0.26, cy - w * 0.26, w * 0.52, w * 0.52)].CGPath;
            knob.fillColor = [[UIColor blackColor] colorWithAlphaComponent:0.55].CGColor;
            knob.strokeColor = [[UIColor whiteColor] colorWithAlphaComponent:0.85].CGColor;
            knob.lineWidth = 1;
            [c.layer addSublayer:knob];
        }
        if (![shape isEqualToString:@"dpad"]) s.path = path.CGPath;
        s.strokeColor = color.CGColor;
        s.lineWidth = [shape isEqualToString:@"stick"] ? 1 : 2.5;
        if (!s.fillColor) s.fillColor = [UIColor clearColor].CGColor;
        [c.layer addSublayer:s];
    }
    if (title.length) {
        UILabel *l = label(title, [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold], [UIColor whiteColor]);
        l.textAlignment = NSTextAlignmentCenter;
        l.frame = c.bounds;
        l.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [c addSubview:l];
    }
    CAShapeLayer *sel = [CAShapeLayer layer];
    sel.path = [UIBezierPath bezierPathWithOvalInRect:
        CGRectInset(c.bounds, -5, -5)].CGPath;
    sel.fillColor = [UIColor clearColor].CGColor;
    sel.strokeColor = redAccent().CGColor;
    sel.lineWidth = 2;
    sel.hidden = ![name isEqualToString:@"cross"]; // screenshot selection
    sel.name = @"gowSelection";
    [c.layer addSublayer:sel];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragTouchControl:)];
    [c addGestureRecognizer:pan];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(selectTouchControl:)];
    [c addGestureRecognizer:tap];
    [self.touchContainer addSubview:c];
    [self.touchControls addObject:c];
    return c;
}
- (NSDictionary *)touchDefaults {
    // Normalized centers of the full landscape frame (editor and
    // in-game overlay share them), matching the screenshot layout.
    // No right stick (finger-look swipe); L3/R3 pills present.
    return @{
        @"L2": @[@0.070, @0.195], @"L1": @[@0.165, @0.195],
        @"R1": @[@0.845, @0.195], @"R2": @[@0.940, @0.195],
        @"dpad": @[@0.130, @0.465], @"lstick": @[@0.270, @0.745],
        @"L3": @[@0.160, @0.815], @"R3": @[@0.800, @0.815],
        @"triangle": @[@0.885, @0.365], @"square": @[@0.815, @0.490],
        @"circle": @[@0.955, @0.490], @"cross": @[@0.885, @0.615],
        @"save": @[@0.440, @0.075], @"load": @[@0.545, @0.075],
        @"roll": @[@0.705, @0.815],
        @"select": @[@0.440, @0.930], @"start": @[@0.545, @0.930],
    };
}
- (void)buildTouchEditor {
    self.touchControls = [NSMutableArray array];
    UIView *ed = [UIView new];
    ed.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.25];
    ed.hidden = YES;
    [self.view addSubview:ed];
    self.touchEditor = ed;
    self.touchContainer = [UIView new];
    [ed addSubview:self.touchContainer];
    // Screenshot controls: L/R pills, cross D-pad, ring left stick,
    // shape circles, L3/R3 pills, SELECT/START. No right stick.
    [self touchControl:@"L2" title:@"L2" size:CGSizeMake(72, 34) shape:nil];
    [self touchControl:@"L1" title:@"L1" size:CGSizeMake(72, 34) shape:nil];
    [self touchControl:@"R1" title:@"R1" size:CGSizeMake(72, 34) shape:nil];
    [self touchControl:@"R2" title:@"R2" size:CGSizeMake(72, 34) shape:nil];
    [self touchControl:@"dpad" title:@"" size:CGSizeMake(116, 116) shape:@"dpad"];
    [self touchControl:@"lstick" title:@"" size:CGSizeMake(104, 104) shape:@"stick"];
    [self touchControl:@"triangle" title:@"" size:CGSizeMake(64, 64) shape:@"triangle"];
    [self touchControl:@"square" title:@"" size:CGSizeMake(64, 64) shape:@"square"];
    [self touchControl:@"circle" title:@"" size:CGSizeMake(64, 64) shape:@"circle"];
    [self touchControl:@"cross" title:@"" size:CGSizeMake(64, 64) shape:@"cross"];
    [self touchControl:@"L3" title:@"L3" size:CGSizeMake(52, 34) shape:nil];
    [self touchControl:@"R3" title:@"R3" size:CGSizeMake(52, 34) shape:nil];
    [self touchControl:@"save" title:@"SAVE" size:CGSizeMake(76, 34) shape:nil];
    [self touchControl:@"load" title:@"LOAD" size:CGSizeMake(76, 34) shape:nil];
    [self touchControl:@"roll" title:@"ROLL" size:CGSizeMake(84, 40) shape:nil];
    [self touchControl:@"select" title:@"SELECT" size:CGSizeMake(76, 34) shape:nil];
    [self touchControl:@"start" title:@"START" size:CGSizeMake(76, 34) shape:nil];
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
        initWithTarget:self action:@selector(pinchTouchEditor:)];
    [ed addGestureRecognizer:pinch];

    // Single top bar, screenshot style: back + Touch Layout |
    // Opacity value/slider | Size value/slider | Reset | PS2 pad | Done.
    self.touchTopBar = [self panel];
    self.touchTopBar.translatesAutoresizingMaskIntoConstraints = YES;
    [ed addSubview:self.touchTopBar];
    // Hint pill above SELECT/START (touchBottomBar slot, no bar).
    self.touchBottomBar = [UIView new];
    self.touchBottomBar.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
    self.touchBottomBar.layer.cornerRadius = 18;
    self.touchBottomBar.layer.borderColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
    self.touchBottomBar.layer.borderWidth = 1;
    self.touchBottomBar.userInteractionEnabled = NO;
    [ed addSubview:self.touchBottomBar];
    UILabel *hint = label(@"Drag to move  •  pinch to resize",
                          [UIFont systemFontOfSize:13],
                          [[UIColor whiteColor] colorWithAlphaComponent:0.9]);
    hint.textAlignment = NSTextAlignmentCenter;
    [self.touchBottomBar addSubview:hint];
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [hint.centerXAnchor constraintEqualToAnchor:self.touchBottomBar.centerXAnchor],
        [hint.centerYAnchor constraintEqualToAnchor:self.touchBottomBar.centerYAnchor]]];

    UIButton *back = [UIButton buttonWithType:UIButtonTypeCustom];
    [back setTitle:@"<" forState:UIControlStateNormal];
    [back setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    back.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    [back addTarget:self action:@selector(closeTouchEditor) forControlEvents:UIControlEventTouchUpInside];
    UILabel *title = label(@"Touch Layout", serifFont(20), [UIColor whiteColor]);
    UILabel *opName = label(@"Opacity", [UIFont systemFontOfSize:12],
                            [[UIColor whiteColor] colorWithAlphaComponent:0.85]);
    UILabel *szName = label(@"Size", [UIFont systemFontOfSize:12],
                            [[UIColor whiteColor] colorWithAlphaComponent:0.85]);
    self.opacityLabel = label(@"70%", [UIFont systemFontOfSize:12], [UIColor whiteColor]);
    self.opacityLabel.textAlignment = NSTextAlignmentRight;
    self.sizeLabel = label(@"100%", [UIFont systemFontOfSize:12], [UIColor whiteColor]);
    self.sizeLabel.textAlignment = NSTextAlignmentRight;
    self.opacitySlider = [UISlider new];
    self.opacitySlider.minimumValue = 0.15; self.opacitySlider.maximumValue = 1.0;
    self.opacitySlider.minimumTrackTintColor = redAccent();
    self.opacitySlider.maximumTrackTintColor = [UIColor whiteColor];
    self.opacitySlider.thumbTintColor = [UIColor whiteColor];
    [self.opacitySlider addTarget:self action:@selector(opacityChanged:)
                 forControlEvents:UIControlEventValueChanged];
    self.sizeSlider = [UISlider new];
    self.sizeSlider.minimumValue = 0.70; self.sizeSlider.maximumValue = 1.30;
    self.sizeSlider.minimumTrackTintColor = redAccent();
    self.sizeSlider.maximumTrackTintColor = [UIColor whiteColor];
    self.sizeSlider.thumbTintColor = [UIColor whiteColor];
    [self.sizeSlider addTarget:self action:@selector(sizeChanged:)
              forControlEvents:UIControlEventValueChanged];
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeCustom];
    [reset setTitle:@"Reset" forState:UIControlStateNormal];
    [reset setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    reset.titleLabel.font = [UIFont systemFontOfSize:14];
    reset.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16];
    reset.layer.cornerRadius = 9;
    [reset addTarget:self action:@selector(resetTouchLayout) forControlEvents:UIControlEventTouchUpInside];
    UIButton *pad = [UIButton buttonWithType:UIButtonTypeCustom];
    [pad setTitle:@"PS2 pad" forState:UIControlStateNormal];
    [pad setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    pad.titleLabel.font = [UIFont systemFontOfSize:14];
    pad.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16];
    pad.layer.cornerRadius = 9;
    pad.tag = 78; // dims while controls hidden (syncTouchEditor)
    [pad addTarget:self action:@selector(toggleTouchHidden) forControlEvents:UIControlEventTouchUpInside];
    UIButton *done = [UIButton buttonWithType:UIButtonTypeCustom];
    [done setTitle:@"Done" forState:UIControlStateNormal];
    [done setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    done.titleLabel.font = serifFont(17);
    done.backgroundColor = redAccent();
    done.layer.cornerRadius = 9;
    [done addTarget:self action:@selector(closeTouchEditor) forControlEvents:UIControlEventTouchUpInside];
    for (UIView *x in @[back, title, opName, self.opacityLabel, self.opacitySlider,
                        szName, self.sizeLabel, self.sizeSlider, reset, pad, done]) {
        x.translatesAutoresizingMaskIntoConstraints = NO;
        [self.touchTopBar addSubview:x];
    }
    [NSLayoutConstraint activateConstraints:@[
        [back.leadingAnchor constraintEqualToAnchor:self.touchTopBar.leadingAnchor constant:10],
        [back.centerYAnchor constraintEqualToAnchor:self.touchTopBar.centerYAnchor],
        [back.widthAnchor constraintEqualToConstant:24],
        [title.leadingAnchor constraintEqualToAnchor:back.trailingAnchor constant:4],
        [title.centerYAnchor constraintEqualToAnchor:self.touchTopBar.centerYAnchor],
        [title.widthAnchor constraintEqualToConstant:140],
        [opName.leadingAnchor constraintEqualToAnchor:title.trailingAnchor constant:18],
        [opName.topAnchor constraintEqualToAnchor:self.touchTopBar.topAnchor constant:6],
        [self.opacityLabel.trailingAnchor constraintEqualToAnchor:self.opacitySlider.trailingAnchor],
        [self.opacityLabel.topAnchor constraintEqualToAnchor:opName.topAnchor],
        [self.opacitySlider.leadingAnchor constraintEqualToAnchor:opName.leadingAnchor],
        [self.opacitySlider.topAnchor constraintEqualToAnchor:opName.bottomAnchor constant:2],
        [self.opacitySlider.widthAnchor constraintEqualToConstant:152],
        [szName.leadingAnchor constraintEqualToAnchor:self.opacitySlider.trailingAnchor constant:22],
        [szName.topAnchor constraintEqualToAnchor:opName.topAnchor],
        [self.sizeLabel.trailingAnchor constraintEqualToAnchor:self.sizeSlider.trailingAnchor],
        [self.sizeLabel.topAnchor constraintEqualToAnchor:opName.topAnchor],
        [self.sizeSlider.leadingAnchor constraintEqualToAnchor:szName.leadingAnchor],
        [self.sizeSlider.topAnchor constraintEqualToAnchor:self.opacitySlider.topAnchor],
        [self.sizeSlider.widthAnchor constraintEqualToConstant:152],
        [reset.leadingAnchor constraintEqualToAnchor:self.sizeSlider.trailingAnchor constant:22],
        [reset.centerYAnchor constraintEqualToAnchor:self.touchTopBar.centerYAnchor],
        [reset.widthAnchor constraintEqualToConstant:78],
        [reset.heightAnchor constraintEqualToConstant:36],
        [pad.leadingAnchor constraintEqualToAnchor:reset.trailingAnchor constant:10],
        [pad.centerYAnchor constraintEqualToAnchor:self.touchTopBar.centerYAnchor],
        [pad.widthAnchor constraintEqualToConstant:86],
        [pad.heightAnchor constraintEqualToConstant:36],
        [done.leadingAnchor constraintEqualToAnchor:pad.trailingAnchor constant:10],
        [done.trailingAnchor constraintEqualToAnchor:self.touchTopBar.trailingAnchor constant:-12],
        [done.centerYAnchor constraintEqualToAnchor:self.touchTopBar.centerYAnchor],
        [done.widthAnchor constraintEqualToConstant:86],
        [done.heightAnchor constraintEqualToConstant:36]]];
    [self syncTouchEditor];
}
- (void)layoutTouchEditor {
    if (!self.touchEditor) return;
    CGRect b = self.view.bounds;
    self.touchEditor.frame = b;
    CGFloat margin = 16;
    self.touchTopBar.frame = CGRectMake(margin, 8, CGRectGetWidth(b) - margin * 2, 52);
    CGFloat hintW = 340, hintH = 36;
    self.touchBottomBar.frame = CGRectMake((CGRectGetWidth(b) - hintW) / 2,
                                           CGRectGetHeight(b) * 0.790, hintW, hintH);
    // Controls use full-frame normalized centers, same as the
    // in-game overlay, so editor positions match gameplay exactly.
    self.touchContainer.frame = b;
    [self syncTouchEditor];
    NSDictionary *defaults = [self touchDefaults];
    for (UIView *c in self.touchControls) {
        NSString *saved = [defs() stringForKey:[@"GOW.touchLayout." stringByAppendingString:c.accessibilityIdentifier]];
        NSArray *xy = defaults[c.accessibilityIdentifier];
        CGFloat nx = [xy[0] doubleValue], ny = [xy[1] doubleValue];
        if (saved.length) {
            NSArray *parts = [saved componentsSeparatedByString:@","];
            if (parts.count == 2) { nx = [parts[0] doubleValue]; ny = [parts[1] doubleValue]; }
        }
        CGFloat cw = CGRectGetWidth(self.touchContainer.bounds);
        CGFloat chh = CGRectGetHeight(self.touchContainer.bounds);
        CGFloat x = MIN(MAX(nx * cw, CGRectGetWidth(c.frame) / 2), cw - CGRectGetWidth(c.frame) / 2);
        CGFloat y = MIN(MAX(ny * chh, CGRectGetHeight(c.frame) / 2), chh - CGRectGetHeight(c.frame) / 2);
        c.center = CGPointMake(x, y);
    }
}
- (void)dragTouchControl:(UIPanGestureRecognizer *)pan {
    UIView *c = pan.view;
    for (UIView *x in self.touchControls)
        for (CALayer *l in x.layer.sublayers)
            if ([l.name isEqualToString:@"gowSelection"]) l.hidden = (x != c);
    CGPoint move = [pan translationInView:self.touchContainer];
    CGFloat cw = CGRectGetWidth(self.touchContainer.bounds);
    CGFloat ch = CGRectGetHeight(self.touchContainer.bounds);
    CGFloat x = MIN(MAX(c.center.x + move.x, CGRectGetWidth(c.frame) / 2), cw - CGRectGetWidth(c.frame) / 2);
    CGFloat y = MIN(MAX(c.center.y + move.y, CGRectGetHeight(c.frame) / 2), ch - CGRectGetHeight(c.frame) / 2);
    c.center = CGPointMake(x, y);
    [pan setTranslation:CGPointZero inView:self.touchContainer];
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        NSString *key = [@"GOW.touchLayout." stringByAppendingString:c.accessibilityIdentifier];
        [defs() setObject:[NSString stringWithFormat:@"%.4f,%.4f", x / cw, y / ch] forKey:key];
        [defs() synchronize];
    }
}
- (void)touchShowChanged:(UISwitch *)sw { [self setTouchHidden:!sw.on]; }
- (void)toggleTouchHidden { [self setTouchHidden:![defs() boolForKey:@"GOW.touchHidden"]]; }
- (void)selectTouchControl:(UITapGestureRecognizer *)tap {
    for (UIView *c in self.touchControls)
        for (CALayer *l in c.layer.sublayers)
            if ([l.name isEqualToString:@"gowSelection"]) l.hidden = (c != tap.view);
}
- (void)pinchTouchEditor:(UIPinchGestureRecognizer *)pinch {
    if (pinch.state != UIGestureRecognizerStateChanged) return;
    double v = MAX(0.70, MIN(1.30, gowControlSize() * pinch.scale));
    pinch.scale = 1.0;
    [defs() setDouble:v forKey:@"GOW.controlSize"];
    [defs() synchronize];
    [self syncTouchEditor];
}
- (void)opacityChanged:(UISlider *)sl {
    [defs() setDouble:sl.value forKey:@"GOW.controlOpacity"];
    [defs() synchronize];
    [self syncTouchEditor];
    for (UIView *x in self.view.subviews) [self refreshValues:x];
}
- (void)sizeChanged:(UISlider *)sl {
    [defs() setDouble:sl.value forKey:@"GOW.controlSize"];
    [defs() synchronize];
    [self syncTouchEditor];
    [self layoutTouchEditor]; // re-clamp scaled controls inside the area
}
- (void)resetTouchLayout {
    for (NSString *name in [self touchDefaults])
        [defs() removeObjectForKey:[@"GOW.touchLayout." stringByAppendingString:name]];
    [defs() setDouble:0.70 forKey:@"GOW.controlOpacity"];
    [defs() setDouble:1.0 forKey:@"GOW.controlSize"];
    [defs() synchronize];
    [self layoutTouchEditor];
}
- (void)closeTouchEditor {
    self.touchEditor.hidden = YES;
    self.touchEditorOpen = NO;
    // Start menu may rotate again; do not force it back to portrait.
    [self setNeedsUpdateOfSupportedInterfaceOrientations];
}
@end

// ---- FPS/RAM overlay in game ----
@interface GowHUD : UILabel
@property(nonatomic) uint32_t lastPresents;
@property(nonatomic) NSTimeInterval lastTime;
@end
@implementation GowHUD
- (void)tick {
    uint32_t now = __atomic_load_n(presentsPtr(), __ATOMIC_RELAXED);
    NSTimeInterval t = [NSDate timeIntervalSinceReferenceDate];
    double dt = t - self.lastTime;
    if (dt > 0.2) {
        double fps = (now - self.lastPresents) / dt;
        double freeGB = os_proc_available_memory() / 1073741824.0;
        NSString *text = [NSString stringWithFormat:@" %.0f FPS  •  %.1f GB  •  %@ %@ ",
            fps, freeGB, gowProfile(), gowThermalName([NSProcessInfo processInfo].thermalState)];
        if (![text isEqualToString:self.text]) self.text = text;
        self.lastPresents = now; self.lastTime = t;
    }
}
@end
static void installHUD(void) {
    if (![defs() boolForKey:@"GOW.fpsCounter"]) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIWindow *win = nil;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes)
            if ([s isKindOfClass:[UIWindowScene class]])
                for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) win = w;
        if (!win) return;
        GowHUD *hud = [GowHUD new];
        hud.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
        hud.textColor = [UIColor whiteColor];
        hud.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
        hud.layer.cornerRadius = 8; hud.clipsToBounds = YES;
        hud.translatesAutoresizingMaskIntoConstraints = NO;
        [win addSubview:hud];
        [NSLayoutConstraint activateConstraints:@[
            [hud.topAnchor constraintEqualToAnchor:win.safeAreaLayoutGuide.topAnchor constant:8],
            [hud.trailingAnchor constraintEqualToAnchor:win.safeAreaLayoutGuide.trailingAnchor constant:-12]]];
        hud.lastPresents = __atomic_load_n(presentsPtr(), __ATOMIC_RELAXED);
        hud.lastTime = [NSDate timeIntervalSinceReferenceDate];
        [NSTimer scheduledTimerWithTimeInterval:1.0 target:hud selector:@selector(tick) userInfo:nil repeats:YES];
    });
}


// ---- In-game touch overlay: the shell's own full PS2 pad ----
// DuoKit's pad never popped up on device (title screenshot 2026-12-21:
// no DuoKit controls and no L3/R3 extras either, even after pinning
// DK5.touchMode=1 Always On and unhiding DKTouchView every 0.25s), so
// the shell no longer relies on it. This overlay draws and handles
// every control itself as a pass-through subview of the game
// window (installed synchronously at CONTINUE; the separate
// level-500 window version never showed on device), screenshot style: L/R
// pills, cross D-pad with white arrows, ring left stick,
// triangle/square/circle/cross circles, SELECT/START, L3/R3 pills
// (rage = hold both), and finger-look swipe (no right stick).
// Positions come from the Touch Layout editor
// (GOW.touchLayout.*), opacity/size from its sliders, visibility from
// GOW.touchHidden. Input writes the NFSDUO04 hook table directly:
// buttons 0x08 PS2 bit order (select 0, L3 1, R3 2, start 3, up 4,
// right 5, down 6, left 7, L2 8, R2 9, L1 10, R1 11, triangle 12,
// circle 13, cross 14, square 15; bits 8/9 also give L2/R2 full
// pressure), leftStick 0x0C, rightStick 0x18 (x | y << 8 | 0x10000
// while touch owns the stick). DuoKit's own pad is pinned hidden
// (DK5.touchMode = 2) so it cannot double up or block touches.
@interface GowLandscapeVC : UIViewController
@end
@implementation GowLandscapeVC
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscape;
}
@end

@interface GowOverlayView : UIView
@property(nonatomic) uint32_t heldBits;
@property(nonatomic) BOOL leftActive;
@property(nonatomic) CGPoint leftVector;   // -1..1
@property(nonatomic) BOOL rightActive;    // right stick or finger look
@property(nonatomic) CGPoint rightVector;  // -1..1
@property(nonatomic) CGPoint leftOrigin;   // free-floating stick base
@property(nonatomic) BOOL leftFloating;
@property(nonatomic) CGPoint rollVector;
@property(nonatomic) NSTimeInterval rollUntil;
@property(nonatomic, strong) NSString *toast;
@property(nonatomic) NSTimeInterval toastUntil;
@property(nonatomic) BOOL fingerLookEnabled; // cached, watchdog-refreshed
@property(nonatomic) BOOL controlsHidden;    // cached, watchdog-refreshed
- (BOOL)hitAtPoint:(CGPoint)pt; // control or finger-look zone?
- (void)recompute;
- (void)clearAllInputs;        // backgrounding: nothing may stay held
- (void)invalidateControlsCache;
- (void)applyFingerLook:(BOOL)on;
- (void)applyControlsHidden:(BOOL)hidden;
- (CGRect)toastRect;
- (void)showToast:(NSString *)text;
@end

@interface GowExtrasWindow : UIWindow
@property(nonatomic, assign) GowOverlayView *overlay; // owned by root VC view
@end
@implementation GowExtrasWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // Pass-through everywhere except on a control / look zone, so the
    // game and DuoKit menus keep every other touch. Only while the
    // overlay actually lives in this fallback window.
    if (self.overlay && self.overlay.window == self &&
        !self.overlay.hidden &&
        [self.overlay hitAtPoint:point]) return self.overlay;
    return nil;
}
@end

@implementation GowOverlayView {
    NSMutableArray *_touches; // dicts: touch, kind, name, start
    NSArray *_controlsCache;  // build 17: rebuilt only on bounds/size/layout change
    NSString *_controlsKey;
    NSSet *_heldNames;        // build 17: precomputed in recompute
    CGRect _lastStickRect;    // build 17: dirty-rect tracking
    uint32_t _lastBits;
    NSTimeInterval _lastQuickAt; // SAVE/LOAD debounce
    NSTimeInterval _rollStarted;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.contentMode = UIViewContentModeRedraw;
        self.multipleTouchEnabled = YES;
        _touches = [NSMutableArray array];
        _lastStickRect = CGRectNull;
        self.fingerLookEnabled = ![defs() objectForKey:@"GOW.fingerLook"] ||
                                 [defs() boolForKey:@"GOW.fingerLook"];
        self.controlsHidden = [defs() boolForKey:@"GOW.touchHidden"];
    }
    return self;
}
// Control geometry, recomputed from bounds + editor prefs so layout,
// opacity and size changes apply live. name, kind, bit, default
// center (normalized), base size.
- (NSArray *)controls {
    double scale = gowControlSize();
    CGSize size = self.bounds.size;
    // Build 17: this used to allocate 17 dictionaries and read 17
    // NSUserDefaults keys on EVERY call (drawRect, every hitTest,
    // every touch move). Cache keyed by bounds + size; layout edits
    // happen in the editor before gameplay, and the 0.5s watchdog
    // signature still forces a redraw when size/opacity change.
    NSString *key = [NSString stringWithFormat:@"%.0fx%.0f/%.3f",
        size.width, size.height, scale];
    if (_controlsCache && [key isEqualToString:_controlsKey])
        return _controlsCache;
    [_controlsKey release]; _controlsKey = [key retain];
    NSArray *defsList = @[
        @[@"L2", @"button", @(1u << 8), @0.070, @0.195, @72, @34],
        @[@"L1", @"button", @(1u << 10), @0.165, @0.195, @72, @34],
        @[@"R1", @"button", @(1u << 11), @0.845, @0.195, @72, @34],
        @[@"R2", @"button", @(1u << 9), @0.940, @0.195, @72, @34],
        @[@"dpad", @"dpad", @0, @0.130, @0.465, @116, @116],
        @[@"lstick", @"lstick", @0, @0.270, @0.745, @104, @104],
        @[@"triangle", @"button", @(1u << 12), @0.885, @0.365, @64, @64],
        @[@"square", @"button", @(1u << 15), @0.815, @0.490, @64, @64],
        @[@"circle", @"button", @(1u << 13), @0.955, @0.490, @64, @64],
        @[@"cross", @"button", @(1u << 14), @0.885, @0.615, @64, @64],
        @[@"L3", @"button", @(1u << 1), @0.160, @0.815, @52, @34],
        @[@"R3", @"button", @(1u << 2), @0.800, @0.815, @52, @34],
        @[@"save", @"save", @0, @0.440, @0.075, @76, @34],
        @[@"load", @"load", @0, @0.545, @0.075, @76, @34],
        @[@"roll", @"roll", @0, @0.705, @0.815, @84, @40],
        @[@"select", @"button", @(1u << 0), @0.440, @0.930, @76, @34],
        @[@"start", @"button", @(1u << 3), @0.545, @0.930, @76, @34],
    ];
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *d in defsList) {
        CGFloat nx = [d[3] doubleValue], ny = [d[4] doubleValue];
        NSString *saved = [defs() stringForKey:
            [@"GOW.touchLayout." stringByAppendingString:d[0]]];
        if (saved.length) {
            NSArray *parts = [saved componentsSeparatedByString:@","];
            if (parts.count == 2) {
                nx = [parts[0] doubleValue]; ny = [parts[1] doubleValue];
            }
        }
        CGFloat w = [d[5] doubleValue] * scale, h = [d[6] doubleValue] * scale;
        CGFloat cx = MIN(MAX(nx * size.width, w / 2), size.width - w / 2);
        CGFloat cy = MIN(MAX(ny * size.height, h / 2), size.height - h / 2);
        [out addObject:@{@"name": d[0], @"kind": d[1], @"bit": d[2],
                         @"rect": [NSValue valueWithCGRect:
                             CGRectMake(cx - w / 2, cy - h / 2, w, h)]}];
    }
    [_controlsCache release]; _controlsCache = [out retain];
    return out;
}
- (NSDictionary *)controlAtPoint:(CGPoint)pt {
    for (NSDictionary *c in [self controls].reverseObjectEnumerator)
        if (CGRectContainsPoint(CGRectInset([c[@"rect"] CGRectValue], -6, -6), pt))
            return c;
    return nil;
}
- (BOOL)lookZone:(CGPoint)pt {
    // Finger Look Off must mean off (build 17 never read the pref
    // here, so the switch was fake and swipes still drove the
    // camera / evade). On: swipe drives the right stick.
    if (!self.fingerLookEnabled) return NO;
    CGFloat w = CGRectGetWidth(self.bounds), h = CGRectGetHeight(self.bounds);
    if (pt.y <= h * 0.12 || pt.y >= h * 0.92) return NO;
    if (pt.x > w * 0.30 && pt.x < w * 0.72) return YES;
    return pt.x >= w * 0.72 && pt.y > h * 0.70; // removed-stick zone (R3/face win via controlAtPoint)
}
- (BOOL)freeStickZone:(CGPoint)pt {
    // Free-floating left stick: anywhere on the lower-left that is
    // not another control. Origin lands where the thumb lands.
    CGFloat w = CGRectGetWidth(self.bounds), h = CGRectGetHeight(self.bounds);
    return pt.x < w * 0.46 && pt.y > h * 0.54;
}
- (BOOL)hitAtPoint:(CGPoint)pt {
    if (self.controlsHidden) return NO;
    return [self controlAtPoint:pt] != nil || [self freeStickZone:pt] ||
           [self lookZone:pt];
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // The overlay now lives as a subview of the game window itself
    // (the separate level-500 window never showed on device), so it
    // must pass every touch through except on a control / look zone.
    if (self.hidden || self.alpha < 0.01) return nil;
    return [self hitAtPoint:point] ? self : nil;
}
- (void)invalidateControlsCache {
    [_controlsCache release]; _controlsCache = nil;
    [_controlsKey release]; _controlsKey = nil;
    [self setNeedsDisplay];
}
- (CGRect)toastRect {
    // ONE toast geometry, from bounds (never the dirty rect: build
    // 17 sized/placed the box from rect, so a small dirty rect
    // clipped the SAVE/LOAD toast to a sliver).
    NSDictionary *attrs = @{NSFontAttributeName: serifFont(15)};
    CGSize ts = self.toast ? [self.toast sizeWithAttributes:attrs]
                           : CGSizeMake(160, 18);
    CGFloat w = MIN(ts.width + 28, CGRectGetWidth(self.bounds) - 16);
    return CGRectMake((CGRectGetWidth(self.bounds) - w) / 2,
                      CGRectGetHeight(self.bounds) * 0.14, w, 34);
}
- (void)showToast:(NSString *)text {
    [self setNeedsDisplayInRect:CGRectInset([self toastRect], -3, -3)];
    self.toast = text;
    self.toastUntil = [NSDate timeIntervalSinceReferenceDate] + 2.5;
    [self setNeedsDisplayInRect:CGRectInset([self toastRect], -3, -3)];
}
- (void)clearAllInputs {
    // Backgrounding used to clear only the hook table; _touches /
    // heldBits / roll stayed held and the next foreground tick
    // republished them (stuck buttons/stick after app switch).
    [_touches removeAllObjects];
    self.rollUntil = 0;
    self.leftFloating = NO;
    [self recompute];
    [self setNeedsDisplay];
}
- (void)applyFingerLook:(BOOL)on {
    if (self.fingerLookEnabled == on) return;
    self.fingerLookEnabled = on;
    if (!on) { // kill any live look touch so the stick recenters
        NSMutableArray *keep = [NSMutableArray array];
        for (NSDictionary *t in _touches)
            if (![t[@"kind"] isEqualToString:@"look"]) [keep addObject:t];
        [_touches setArray:keep];
        [self recompute];
    }
    gowLog([NSString stringWithFormat:@"finger look %@", on ? @"on" : @"OFF"]);
}
- (void)applyControlsHidden:(BOOL)hidden {
    if (self.controlsHidden == hidden) return;
    self.controlsHidden = hidden;
    if (hidden) [self clearAllInputs];
    [self setNeedsDisplay];
}
- (void)recompute {
    uint32_t bits = 0;
    BOOL la = NO, ra = NO;
    CGPoint lv = CGPointZero, rv = CGPointZero;
    for (NSDictionary *t in _touches) {
        bits |= [t[@"bits"] unsignedIntValue];
        if ([t[@"kind"] isEqualToString:@"lstick"]) {
            la = YES; lv = [t[@"vector"] CGPointValue];
        } else if ([t[@"kind"] isEqualToString:@"rstick"] ||
                   [t[@"kind"] isEqualToString:@"look"]) {
            ra = YES; rv = [t[@"vector"] CGPointValue];
        }
    }
    // Roll pulse: full right-stick deflection for a fixed window,
    // the exact flick God of War's evade listens for.
    if ([NSDate timeIntervalSinceReferenceDate] < self.rollUntil) {
        ra = YES; rv = self.rollVector;
    }
    self.heldBits = bits;
    self.leftActive = la; self.leftVector = lv;
    self.rightActive = ra; self.rightVector = rv;
    NSMutableSet *held = [NSMutableSet set];
    if ([NSDate timeIntervalSinceReferenceDate] < self.rollUntil)
        [held addObject:@"roll"];
    for (NSDictionary *t in _touches)
        if ([t[@"bits"] unsignedIntValue] ||
            [t[@"kind"] isEqualToString:@"lstick"] ||
            [t[@"kind"] isEqualToString:@"rstick"])
            [held addObject:t[@"name"]];
    NSSet *prevHeld = _heldNames;
    _heldNames = [held retain];
    // Build 17: dirty only what changed. Every touch move used to
    // redraw the full-screen transparent overlay (all 17 controls,
    // text included) at touch rate, competing with the game for
    // the main thread and GPU during exactly the busy scenes.
    // Per-control dirty rects, never one union (buttons sit at the
    // screen extremes; their union would be the whole screen).
    if (bits != _lastBits || _touches.count == 0) {
        // Only controls whose held state flipped (plus dpad arms).
        for (NSDictionary *c in [self controls]) {
            NSString *name = c[@"name"], *kind = c[@"kind"];
            BOOL flipped = [prevHeld containsObject:name] !=
                           [held containsObject:name];
            if (flipped || [kind isEqualToString:@"dpad"])
                [self setNeedsDisplayInRect:
                    CGRectInset([c[@"rect"] CGRectValue], -3, -3)];
        }
        _lastBits = bits;
    }
    [prevHeld release];
    for (NSDictionary *c in [self controls]) {
        if (![c[@"kind"] isEqualToString:@"lstick"]) continue;
        CGRect r = [c[@"rect"] CGRectValue];
        if (self.leftFloating)
            r = CGRectMake(self.leftOrigin.x - CGRectGetWidth(r) / 2,
                           self.leftOrigin.y - CGRectGetHeight(r) / 2,
                           CGRectGetWidth(r), CGRectGetHeight(r));
        r = CGRectInset(r, -6, -6);
        if (!CGRectIsNull(_lastStickRect) &&
            !CGRectEqualToRect(_lastStickRect, r))
            [self setNeedsDisplayInRect:_lastStickRect];
        [self setNeedsDisplayInRect:r];
        _lastStickRect = r;
    }
    if (self.toast &&
        [NSDate timeIntervalSinceReferenceDate] < self.toastUntil)
        [self setNeedsDisplayInRect:CGRectInset([self toastRect], -3, -3)];
}
- (void)updateTouch:(NSMutableDictionary *)t atPoint:(CGPoint)pt {
    NSString *kind = t[@"kind"];
    if ([kind isEqualToString:@"button"]) {
        // Slide between buttons: the bit follows the finger.
        NSDictionary *c = [self controlAtPoint:pt];
        t[@"bits"] = (c && [c[@"kind"] isEqualToString:@"button"])
            ? c[@"bit"] : @0;
        t[@"name"] = c ? c[@"name"] : @"";
    } else if ([kind isEqualToString:@"dpad"]) {
        CGRect r = [t[@"rect"] CGRectValue];
        CGFloat dx = (pt.x - CGRectGetMidX(r)) / (CGRectGetWidth(r) / 2);
        CGFloat dy = (pt.y - CGRectGetMidY(r)) / (CGRectGetHeight(r) / 2);
        uint32_t bits = 0;
        if (dy < -0.30) bits |= 1u << 4;
        if (dx > 0.30) bits |= 1u << 5;
        if (dy > 0.30) bits |= 1u << 6;
        if (dx < -0.30) bits |= 1u << 7;
        t[@"bits"] = @(bits);
    } else if ([kind isEqualToString:@"lstick"] ||
               [kind isEqualToString:@"rstick"]) {
        // Free-floating: vector is measured from where the thumb
        // landed (t[@"start"]), not a fixed base. Release recenters.
        CGPoint origin = [t[@"start"] CGPointValue];
        CGFloat rad = 52.0 * gowControlSize();
        CGFloat dx = (pt.x - origin.x) / rad;
        CGFloat dy = (pt.y - origin.y) / rad;
        CGFloat len = hypot(dx, dy);
        if (len > 1) { dx /= len; dy /= len; }
        if (len < 0.10) { dx = 0; dy = 0; } // deadzone
        t[@"vector"] = [NSValue valueWithCGPoint:CGPointMake(dx, dy)];
        if ([kind isEqualToString:@"lstick"]) {
            self.leftOrigin = origin; self.leftFloating = YES;
        }
    } else if ([kind isEqualToString:@"look"]) {
        // Evade flick: a swipe past 28pt snaps to FULL deflection
        // in the swipe direction (proportional /90 rarely reached
        // the game's roll threshold, so rolls failed). Below that
        // it stays a proportional camera look. Returning near the
        // start recenters, ready for the next flick.
        CGPoint start = [t[@"start"] CGPointValue];
        CGFloat dx = pt.x - start.x, dy = pt.y - start.y;
        CGFloat len = hypot(dx, dy);
        CGPoint v;
        if (len > 28.0) v = CGPointMake(dx / len, dy / len);
        else v = CGPointMake(dx / 90.0, dy / 90.0);
        t[@"vector"] = [NSValue valueWithCGPoint:v];
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *touch in touches) {
        CGPoint pt = [touch locationInView:self];
        NSDictionary *c = [self controlAtPoint:pt];
        NSMutableDictionary *t = [NSMutableDictionary dictionary];
        t[@"touch"] = touch;
        t[@"bits"] = @0;
        t[@"vector"] = [NSValue valueWithCGPoint:CGPointZero];
        t[@"start"] = [NSValue valueWithCGPoint:pt];
        if (c && [c[@"kind"] isEqualToString:@"roll"]) {
            // Roll in the left-stick direction, forward if neutral.
            CGPoint lv = self.leftVector;
            CGFloat len = hypot(lv.x, lv.y);
            self.rollVector = len > 0.35
                ? CGPointMake(lv.x / len, lv.y / len)
                : CGPointMake(0, -1);
            _rollStarted = [NSDate timeIntervalSinceReferenceDate];
            self.rollUntil = _rollStarted + 0.16;
            gowLog([NSString stringWithFormat:@"roll pulse %.2f,%.2f",
                    self.rollVector.x, self.rollVector.y]);
            continue;
        }
        if (c && ([c[@"kind"] isEqualToString:@"save"] ||
                  [c[@"kind"] isEqualToString:@"load"])) {
            BOOL saving = [c[@"kind"] isEqualToString:@"save"];
            NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
            if (now - _lastQuickAt < 1.0) { // no save/load spam
                [self showToast:@"Wait\u2026"];
                continue;
            }
            _lastQuickAt = now;
            ps2::quick_request(saving ? ps2::QuickKey::save
                                      : ps2::QuickKey::load);
            [self showToast:saving ? @"Saving state..." : @"Loading state..."];
            gowLog(saving ? @"quick save requested (save anytime)"
                          : @"quick load requested");
            continue;
        }
        if (c) {
            t[@"kind"] = c[@"kind"]; t[@"name"] = c[@"name"];
            t[@"rect"] = c[@"rect"];
            [self updateTouch:t atPoint:pt];
        } else if ([self freeStickZone:pt]) {
            t[@"kind"] = @"lstick"; t[@"name"] = @"lstick";
            self.leftOrigin = pt; self.leftFloating = YES;
            [self updateTouch:t atPoint:pt];
        } else if ([self lookZone:pt]) {
            t[@"kind"] = @"look"; t[@"name"] = @"look";
        } else continue;
        [_touches addObject:t];
    }
    [self recompute];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (NSMutableDictionary *t in _touches)
        if ([touches containsObject:t[@"touch"]])
            [self updateTouch:t atPoint:[t[@"touch"] locationInView:self]];
    [self recompute];
}
- (void)endTouches:(NSSet<UITouch *> *)touches {
    NSMutableArray *keep = [NSMutableArray array];
    for (NSDictionary *t in _touches)
        if (![touches containsObject:t[@"touch"]]) [keep addObject:t];
    [_touches setArray:keep];
    BOOL stillLeft = NO;
    for (NSDictionary *t in _touches)
        if ([t[@"kind"] isEqualToString:@"lstick"]) stillLeft = YES;
    if (!stillLeft) self.leftFloating = NO; // release recenters
    [self recompute];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self endTouches:touches];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self endTouches:touches];
}
- (BOOL)isHeld:(NSString *)name {
    return [_heldNames containsObject:name]; // build 17: O(1), was a scan per control per draw
}
- (void)drawRect:(CGRect)rect {
    if (self.controlsHidden) return;
    double opacity = gowControlOpacity();
    // God of War theme (build 16): dark stone fills, bronze
    // borders, blood-red held state, serif labels. Readable at
    // the same opacity slider; lines floor at 75%.
    CGFloat fillA = (CGFloat)(opacity * 0.80);
    CGFloat lineA = (CGFloat)MAX(opacity, 0.75);
    UIColor *bronze = [UIColor colorWithRed:0.79 green:0.59 blue:0.25 alpha:lineA];
    UIColor *stone = [UIColor colorWithRed:0.10 green:0.08 blue:0.07 alpha:fillA];
    UIColor *blood = [UIColor colorWithRed:0.62 green:0.08 blue:0.08 alpha:MIN(fillA + 0.25, 0.90)];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    for (NSDictionary *c in [self controls]) {
        CGRect r = [c[@"rect"] CGRectValue];
        // Build 17: honor the dirty rect (floating stick draws at
        // the thumb origin, so test that rect for the stick).
        CGRect test = r;
        if ([c[@"kind"] isEqualToString:@"lstick"] && self.leftFloating)
            test = CGRectMake(self.leftOrigin.x - CGRectGetWidth(r) / 2,
                              self.leftOrigin.y - CGRectGetHeight(r) / 2,
                              CGRectGetWidth(r), CGRectGetHeight(r));
        if (!CGRectIntersectsRect(CGRectInset(test, -8, -8), rect)) continue;
        NSString *name = c[@"name"], *kind = c[@"kind"];
        BOOL held = [self isHeld:name];
        UIColor *fill = held ? blood : stone;
        UIColor *line = bronze;
        if ([kind isEqualToString:@"dpad"]) {
            // Screenshot cross D-pad: one plus shape, black fill,
            // thin white outline, white triangle arrows; the held
            // arm lightens. Input bits unchanged (diagonals work).
            CGFloat w = CGRectGetWidth(r), cx = CGRectGetMidX(r), cy = CGRectGetMidY(r);
            CGFloat a = w * 0.17, b = w / 2;
            CGPoint pts[12] = {{-a, -b}, {a, -b}, {a, -a}, {b, -a},
                               {b, a}, {a, a}, {a, b}, {-a, b},
                               {-a, a}, {-b, a}, {-b, -a}, {-a, -a}};
            UIBezierPath *cross = [UIBezierPath bezierPath];
            for (int i = 0; i < 12; i++) {
                CGPoint pt = CGPointMake(cx + pts[i].x, cy + pts[i].y);
                if (i == 0) [cross moveToPoint:pt]; else [cross addLineToPoint:pt];
            }
            [cross closePath];
            [stone setFill];
            [cross fill];
            uint32_t bits = 0;
            for (NSDictionary *t in _touches)
                if ([t[@"kind"] isEqualToString:@"dpad"])
                    bits |= [t[@"bits"] unsignedIntValue];
            uint32_t dirBits[4] = {1u << 4, 1u << 5, 1u << 6, 1u << 7};
            for (int dir = 0; dir < 4; dir++) {
                CGFloat dx = (dir == 1) ? 1 : (dir == 3) ? -1 : 0;
                CGFloat dy = (dir == 2) ? 1 : (dir == 0) ? -1 : 0;
                if (bits & dirBits[dir]) {
                    CGRect arm = (dx == 0)
                        ? CGRectMake(cx - a, dy < 0 ? cy - b : cy, a * 2, b)
                        : CGRectMake(dx < 0 ? cx - b : cx, cy - a, b, a * 2);
                    CGContextSaveGState(ctx);
                    [cross addClip];
                    [blood setFill];
                    UIRectFill(arm);
                    CGContextRestoreGState(ctx);
                }
                CGFloat px = cx + dx * b * 0.70, py = cy + dy * b * 0.70;
                CGFloat t = w * 0.070;
                UIBezierPath *tri = [UIBezierPath bezierPath];
                [tri moveToPoint:CGPointMake(px + dx * t, py + dy * t)];
                [tri addLineToPoint:CGPointMake(px - dy * t - dx * t * 0.6,
                                                py + dx * t - dy * t * 0.6)];
                [tri addLineToPoint:CGPointMake(px + dy * t - dx * t * 0.6,
                                                py - dx * t - dy * t * 0.6)];
                [tri closePath];
                [bronze setFill];
                [tri fill];
            }
            [line setStroke]; cross.lineWidth = 1; [cross stroke];
            continue;
        }
        if ([kind isEqualToString:@"lstick"] || [kind isEqualToString:@"rstick"]) {
            // Free-floating left stick: base ring sits where the
            // thumb landed, knob follows, release recenters to the
            // faint home ring. Bronze double ring, stone knob,
            // blood-red ring while held. Greek key ticks on base.
            CGFloat w = CGRectGetWidth(r);
            CGFloat cx = CGRectGetMidX(r), cy = CGRectGetMidY(r);
            BOOL floating = [kind isEqualToString:@"lstick"] && self.leftFloating;
            if (floating) { cx = self.leftOrigin.x; cy = self.leftOrigin.y; }
            CGRect baseRect = CGRectMake(cx - w / 2, cy - w / 2, w, w);
            UIBezierPath *base = [UIBezierPath bezierPathWithOvalInRect:baseRect];
            [[stone colorWithAlphaComponent:floating ? fillA * 0.65 : fillA * 0.35] setFill];
            [base fill];
            [(floating ? blood : line) setStroke];
            base.lineWidth = floating ? 2 : 1; [base stroke];
            UIBezierPath *mid = [UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(cx - w * 0.36, cy - w * 0.36, w * 0.72, w * 0.72)];
            [[bronze colorWithAlphaComponent:lineA * 0.75] setStroke];
            mid.lineWidth = 1; [mid stroke];
            for (int i = 0; i < 12; i++) { // Greek key ticks
                CGFloat a = i * M_PI / 6.0;
                UIBezierPath *tick = [UIBezierPath bezierPath];
                [tick moveToPoint:CGPointMake(cx + cos(a) * w * 0.44, cy + sin(a) * w * 0.44)];
                [tick addLineToPoint:CGPointMake(cx + cos(a) * w * 0.50, cy + sin(a) * w * 0.50)];
                [bronze setStroke]; tick.lineWidth = 1.5; [tick stroke];
            }
            CGPoint v = [kind isEqualToString:@"lstick"]
                ? self.leftVector : self.rightVector;
            CGFloat travel = w * 0.30, kr = w * 0.26;
            CGRect knob = CGRectMake(cx + v.x * travel - kr,
                                     cy + v.y * travel - kr, kr * 2, kr * 2);
            UIBezierPath *kp = [UIBezierPath bezierPathWithOvalInRect:knob];
            [stone setFill]; [kp fill];
            [(floating ? blood : line) setStroke];
            kp.lineWidth = 2; [kp stroke];
            continue;
        }
        // Buttons: face shapes are circles with PS2 glyphs, the rest pills.
        BOOL face = [@[@"triangle", @"square", @"circle", @"cross"]
            containsObject:name];
        UIBezierPath *path = face
            ? [UIBezierPath bezierPathWithOvalInRect:r]
            : [UIBezierPath bezierPathWithRoundedRect:r
                cornerRadius:CGRectGetHeight(r) / 2];
        [fill setFill]; [path fill];
        [line setStroke]; path.lineWidth = 1; [path stroke];
        if (face) {
            CGFloat cx = CGRectGetMidX(r), cy = CGRectGetMidY(r);
            CGFloat gr = CGRectGetWidth(r) * 0.22;
            UIBezierPath *glyph = [UIBezierPath bezierPath];
            UIColor *color = [UIColor whiteColor];
            if ([name isEqualToString:@"triangle"]) {
                color = [UIColor colorWithRed:0.45 green:0.85 blue:0.55 alpha:lineA];
                [glyph moveToPoint:CGPointMake(cx, cy - gr)];
                [glyph addLineToPoint:CGPointMake(cx + gr, cy + gr * 0.85)];
                [glyph addLineToPoint:CGPointMake(cx - gr, cy + gr * 0.85)];
                [glyph closePath];
            } else if ([name isEqualToString:@"circle"]) {
                color = [UIColor colorWithRed:1 green:0.45 blue:0.45 alpha:lineA];
                [glyph addArcWithCenter:CGPointMake(cx, cy) radius:gr
                    startAngle:0 endAngle:M_PI * 2 clockwise:YES];
            } else if ([name isEqualToString:@"square"]) {
                color = [UIColor colorWithRed:1 green:0.62 blue:0.85 alpha:lineA];
                [glyph appendPath:[UIBezierPath bezierPathWithRect:
                    CGRectMake(cx - gr * 0.85, cy - gr * 0.85, gr * 1.7, gr * 1.7)]];
            } else {
                color = [UIColor colorWithRed:0.55 green:0.70 blue:1 alpha:lineA];
                [glyph moveToPoint:CGPointMake(cx - gr * 0.8, cy - gr * 0.8)];
                [glyph addLineToPoint:CGPointMake(cx + gr * 0.8, cy + gr * 0.8)];
                [glyph moveToPoint:CGPointMake(cx + gr * 0.8, cy - gr * 0.8)];
                [glyph addLineToPoint:CGPointMake(cx - gr * 0.8, cy + gr * 0.8)];
            }
            [color setStroke]; glyph.lineWidth = 2.5; [glyph stroke];
        } else {
            NSString *title = [name uppercaseString];
            UIFont *font = serifFont(([title length] > 2 ? 11 : 13) * gowControlSize());
            NSDictionary *attrs = @{
                NSFontAttributeName: font,
                NSForegroundColorAttributeName:
                    [UIColor colorWithRed:0.92 green:0.80 blue:0.58 alpha:lineA]};
            CGSize ts = [title sizeWithAttributes:attrs];
            [title drawAtPoint:CGPointMake(CGRectGetMidX(r) - ts.width / 2,
                                           CGRectGetMidY(r) - ts.height / 2)
                withAttributes:attrs];
        }
        (void)ctx;
    }
    if (self.toast && CGRectIntersectsRect([self toastRect], rect) &&
        [NSDate timeIntervalSinceReferenceDate] < self.toastUntil) {
        NSDictionary *attrs = @{
            NSFontAttributeName: serifFont(15),
            NSForegroundColorAttributeName:
                [UIColor colorWithRed:0.92 green:0.80 blue:0.58 alpha:0.95]};
        CGSize ts = [self.toast sizeWithAttributes:attrs];
        CGRect box = [self toastRect]; // bounds-based, never dirty-rect-based
        UIBezierPath *bp = [UIBezierPath bezierPathWithRoundedRect:box cornerRadius:8];
        [[UIColor colorWithRed:0.10 green:0.08 blue:0.07 alpha:0.85] setFill];
        [bp fill];
        [[UIColor colorWithRed:0.79 green:0.59 blue:0.25 alpha:0.95] setStroke];
        bp.lineWidth = 1.5; [bp stroke];
        [self.toast drawAtPoint:CGPointMake(
            box.origin.x + (CGRectGetWidth(box) - ts.width) / 2,
                                            box.origin.y + (34 - ts.height) / 2)
                   withAttributes:attrs];
    }
}
@end

@interface GowTouchExtras : NSObject
@property(nonatomic, strong) GowExtrasWindow *window; // fallback only
@property(nonatomic, strong) GowOverlayView *overlay;
@property(nonatomic, strong) CADisplayLink *link;
@property(nonatomic) NSInteger tickCount;
@property(nonatomic) uint32_t statPresents;
@property(nonatomic) NSTimeInterval statTime;
@property(nonatomic) NSInteger slowSamples;
@property(nonatomic) double worstFps; // build 17: rain-drop profiling
@property(nonatomic, strong) NSString *drawSignature;
@property(nonatomic) BOOL leftWasActive;
@property(nonatomic) BOOL rightWasActive;
@property(nonatomic) CGSize lastBounds;
@property(nonatomic) uint32_t lastTouchBits; // touch-owned button bits last published
- (void)tick;
@end
@implementation GowTouchExtras
- (void)hideDuoKitPad {
    // Own overlay replaces DuoKit's pad: keep every DuoKit pad
    // container/control hidden so it cannot double up, sit invisible
    // over the game eating touches, or fight the hook table.
    Class classes[6];
    classes[0] = objc_getClass("DKTouchView");
    classes[1] = objc_getClass("DKPadView");
    classes[2] = objc_getClass("DKDPad");
    classes[3] = objc_getClass("DKFaceButtons");
    classes[4] = objc_getClass("DKStick");
    classes[5] = objc_getClass("DKPadButton");
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (w == self.window) continue;
            NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
            while (stack.count) {
                UIView *x = stack.lastObject; [stack removeLastObject];
                for (int i = 0; i < 6; i++)
                    if (classes[i] && [x isKindOfClass:classes[i]]) {
                        x.hidden = YES;
                        x.userInteractionEnabled = NO;
                    }
                [stack addObjectsFromArray:x.subviews];
            }
        }
    }
}
- (void)writeStick:(uint32_t *)ptr vector:(CGPoint)v active:(BOOL)active
          wasActive:(BOOL *)wasActive {
    if (active) {
        uint32_t x = (uint32_t)lround(128 + v.x * 127);
        uint32_t y = (uint32_t)lround(128 + v.y * 127);
        if (x > 255) x = 255;
        if (y > 255) y = 255;
        __atomic_store_n(ptr, x | (y << 8) | 0x10000u, __ATOMIC_RELAXED);
        *wasActive = YES;
    } else if (*wasActive) {
        *wasActive = NO;
        // Recenter, then release ownership so a controller drives again.
        __atomic_store_n(ptr, 128u | (128u << 8) | 0x10000u, __ATOMIC_RELAXED);
        uint32_t owned = 128u | (128u << 8) | 0x10000u;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            // Release ownership only if the word is still ours; a
            // controller that moved the stick in the last 60ms
            // owns it now and must not be recentered under it.
            if (__atomic_load_n(ptr, __ATOMIC_RELAXED) == owned)
                __atomic_store_n(ptr, 128u | (128u << 8), __ATOMIC_RELAXED);
        });
    }
}
- (UIWindow *)targetWindow {
    // The window the player actually sees: key window first, then
    // any visible non-shell window, then the shell window itself
    // (CONTINUE was just pressed and DuoKit has not built its
    // window yet; the watchdog moves the overlay over when it does).
    UIWindow *visible = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (w == g_shellWindow || w == self.window || w.hidden) continue;
            if (w.isKeyWindow) return w;
            if (w.rootViewController) visible = w;
        }
    }
    if (visible) return visible;
    if (g_shellWindow && !g_shellWindow.hidden) return g_shellWindow;
    return nil;
}
- (void)ensureOverlayVisible {
    UIWindow *target = [self targetWindow];
    if (!target) {
        // No window at all yet: fall back to the extras window in
        // the shell scene so the overlay exists somewhere visible.
        if (!self.window && g_shellWindow.windowScene) {
            self.window = [[GowExtrasWindow alloc]
                initWithWindowScene:g_shellWindow.windowScene];
            self.window.backgroundColor = [UIColor clearColor];
            self.window.opaque = NO;
            self.window.windowLevel = 500;
            self.window.rootViewController = [GowLandscapeVC new];
            self.window.rootViewController.view.backgroundColor =
                [UIColor clearColor];
            self.window.rootViewController.view.opaque = NO;
            self.window.overlay = self.overlay;
        }
        target = self.window;
        if (!target) return;
    }
    if (target.hidden) [target setHidden:NO];
    if (target != self.window && self.window && !self.window.hidden)
        [self.window setHidden:YES]; // fallback no longer needed
    UIView *host = (target == self.window)
        ? target.rootViewController.view : (UIView *)target;
    if (self.overlay.superview != host) {
        [self.overlay removeFromSuperview];
        self.overlay.frame = host.bounds;
        self.overlay.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:self.overlay];
        gowLog([NSString stringWithFormat:
            @"overlay in %@ level %.0f key %d bounds %@",
            NSStringFromClass([target class]), target.windowLevel,
            target.isKeyWindow, NSStringFromCGRect(host.bounds)]);
        [self.overlay setNeedsDisplay];
    }
    // Build 17: bringSubviewToFront twice a second mutated the
    // layer tree and invalidated compositing for nothing.
    if (host.subviews.lastObject != self.overlay)
        [host bringSubviewToFront:self.overlay];
    if (!CGRectEqualToRect(self.overlay.frame, host.bounds))
        self.overlay.frame = host.bounds;
    CGSize b = host.bounds.size;
    if (!CGSizeEqualToSize(b, self.lastBounds)) {
        self.lastBounds = b;
        [self.overlay setNeedsDisplay];
    }
    if (self.overlay.alpha != 1) self.overlay.alpha = 1;
    if (!self.overlay.userInteractionEnabled)
        self.overlay.userInteractionEnabled = YES;
}
- (void)sampleStats {
    uint32_t now = __atomic_load_n(presentsPtr(), __ATOMIC_RELAXED);
    NSTimeInterval t = [NSDate timeIntervalSinceReferenceDate];
    if (self.statTime > 0) {
        double dt = t - self.statTime;
        double fps = dt > 0 ? (now - self.statPresents) / dt : 0;
        NSProcessInfoThermalState th = [NSProcessInfo processInfo].thermalState;
        // Only a genuinely hot session (Serious+) earns the one
        // cooler launch. Rain-scene dips while merely Fair/slightly
        // warm must not mark the session hot and cut next launch
        // to 1x graphics.
        if (fps > 1 && fps < 50 && th >= NSProcessInfoThermalStateSerious) {
            if (++self.slowSamples >= 3)
                [defs() setBool:YES forKey:@"GOW.lastSessionHot"];
        } else if (fps >= 55) {
            self.slowSamples = 0;
        }
        if (fps > 1 && (self.worstFps == 0 || fps < self.worstFps))
            self.worstFps = fps;
        if ((self.tickCount / 60) % 30 == 0) {
            gowLog([NSString stringWithFormat:
                @"stats %.1f fps worst %.1f thermal %@ free %.2fGB profile %@ res %ld",
                fps, self.worstFps, gowThermalName(th),
                os_proc_available_memory() / 1073741824.0, gowProfile(),
                (long)[defs() integerForKey:@"DK5.resolution"]]);
            self.worstFps = 0;
        }
    }
    self.statPresents = now; self.statTime = t;
}
- (void)appResigned {
    // Background pause (build 16 fix): music kept playing because
    // only the display link paused. Now deactivate the audio
    // session so SDL output silences, clear inputs, flush the
    // memory card so a background kill cannot lose a save.
    self.link.paused = YES;
    [self.overlay clearAllInputs]; // touches/roll/stick cannot stick
    self.lastTouchBits = 0;
    _leftWasActive = NO; _rightWasActive = NO;
    __atomic_store_n(buttonsPtr(), 0, __ATOMIC_RELAXED);
    __atomic_store_n(leftStickPtr(), 128u | (128u << 8), __ATOMIC_RELAXED);
    __atomic_store_n(rightStickPtr(), 128u | (128u << 8), __ATOMIC_RELAXED);
    NSError *err = nil;
    [[AVAudioSession sharedInstance]
        setActive:NO
        withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
        error:&err];
    ps2::flush_memory_card(false);
    gowLog([NSString stringWithFormat:
        @"background: audio session deactivated, inputs cleared, card flushed%@",
        err ? [NSString stringWithFormat:@" err %@", err.localizedDescription] : @""]);
}
- (void)appActive {
    [self.overlay clearAllInputs]; // belt + braces: start neutral
    self.lastTouchBits = 0;
    _leftWasActive = NO; _rightWasActive = NO;
    __atomic_store_n(buttonsPtr(), 0, __ATOMIC_RELAXED);
    __atomic_store_n(leftStickPtr(), 128u | (128u << 8), __ATOMIC_RELAXED);
    __atomic_store_n(rightStickPtr(), 128u | (128u << 8), __ATOMIC_RELAXED);
    gowConfigureAudioSession(); // reactivate 48kHz session
    self.link.paused = NO;
    self.statTime = 0; // do not count the background gap as slow
    gowApplyLiveBudget();
    [self ensureOverlayVisible];
    gowLog(@"foreground: resumed");
}
- (void)tick {
    NSInteger tick = self.tickCount++;
    // Build 17: NSUserDefaults read cached, refreshed at watchdog
    // rate instead of every display frame.
    static BOOL hiddenCache = NO;
    if (tick % 30 == 0) hiddenCache = [defs() boolForKey:@"GOW.touchHidden"];
    BOOL hidden = hiddenCache;
    // Watchdog is throttled: walking every window/view and
    // redrawing all controls 4x/sec was itself dropping frames.
    // Input below still publishes every display frame.
    if (tick % 30 == 0 || !self.overlay.superview) [self ensureOverlayVisible];
    if (self.overlay.hidden != hidden) self.overlay.hidden = hidden;
    if (tick % 30 == 0) {
        // Layout positions are part of the signature: build 17's
        // controls cache keyed only on bounds/size, so editor moves
        // never reached gameplay at the same bounds/size.
        NSMutableString *layout = [NSMutableString string];
        for (NSString *n in @[@"L2", @"L1", @"R1", @"R2", @"dpad",
                              @"lstick", @"triangle", @"square",
                              @"circle", @"cross", @"L3", @"R3",
                              @"save", @"load", @"roll",
                              @"select", @"start"])
            [layout appendFormat:@"%@;", [defs() stringForKey:
                [@"GOW.touchLayout." stringByAppendingString:n]] ?: @""];
        NSString *sig = [NSString stringWithFormat:@"%.2f/%.2f/%d/%d/%@/%@",
            gowControlOpacity(), gowControlSize(), hidden,
            [defs() boolForKey:@"GOW.fingerLook"],
            NSStringFromCGSize(self.overlay.bounds.size), layout];
        if (![sig isEqualToString:self.drawSignature]) {
            self.drawSignature = sig;
            [self.overlay invalidateControlsCache];
        }
        [self.overlay applyFingerLook:
            ![defs() objectForKey:@"GOW.fingerLook"] ||
            [defs() boolForKey:@"GOW.fingerLook"]];
        [self.overlay applyControlsHidden:hidden];
    }
    // DuoKit pad hunt: frequent while it may still be building,
    // then rare. Full tree walk is the expensive part.
    if ((tick < 600 && tick % 60 == 0) || tick % 600 == 0)
        [self hideDuoKitPad];
    if (tick % 60 == 0) [self sampleStats];
    {   // Every frame, cheap: roll pulse is 0.16s by design.
        // Build 17 checked expiry only every 20 ticks, so the
        // pulse really lasted 0.33-0.49s and rolls overshot.
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (self.overlay.rollUntil && now >= self.overlay.rollUntil) {
            self.overlay.rollUntil = 0;
            [self.overlay recompute]; // right stick back to neutral
        }
        if (self.overlay.toast && now >= self.overlay.toastUntil) {
            CGRect gone = CGRectInset([self.overlay toastRect], -3, -3);
            self.overlay.toast = nil;
            [self.overlay setNeedsDisplayInRect:gone];
        }
    }
    if (tick % 20 == 0) {
        ps2::QuickNotice notice;
        if (ps2::quick_notice(notice) && !notice.text.empty()) {
            [self.overlay showToast:
                [NSString stringWithUTF8String:notice.text.c_str()]];
            gowLog([NSString stringWithFormat:@"quick notice kind %d: %@",
                    notice.kind, self.overlay.toast]);
        }
    }
    // Publish touch buttons as a DIFF over the current word, only
    // when touch bits change. Build 17 stored touch bits absolute
    // every frame, stomping a real controller's buttons 60x/s
    // (idle touch wrote 0 over them). Controller bits we never
    // owned survive touch press and release.
    uint32_t touchBits = hidden ? 0 : self.overlay.heldBits;
    if (touchBits != self.lastTouchBits) {
        uint32_t cur = __atomic_load_n(buttonsPtr(), __ATOMIC_RELAXED);
        __atomic_store_n(buttonsPtr(),
            (cur & ~self.lastTouchBits) | touchBits, __ATOMIC_RELAXED);
        self.lastTouchBits = touchBits;
    }
    BOOL la = !hidden && self.overlay.leftActive;
    BOOL ra = !hidden && self.overlay.rightActive;
    [self writeStick:leftStickPtr() vector:self.overlay.leftVector
              active:la wasActive:&_leftWasActive];
    [self writeStick:rightStickPtr() vector:self.overlay.rightVector
              active:ra wasActive:&_rightWasActive];
}
@end
static GowTouchExtras *g_extras = nil;
static void installTouchExtras(void) {
    // Synchronous, at CONTINUE: controls must appear the moment
    // CONTINUE is pressed, not after DuoKit's menu/auto-Play dance.
    // The old install waited 0.5s after handover and put the overlay
    // in its own level-500 window, which never showed on device.
    // Now the overlay is a subview of the real game window (same
    // path as the FPS HUD), and the per-frame watchdog re-parents
    // and re-shows it whenever DuoKit swaps windows.
    if (g_extras) { [g_extras tick]; return; }
    GowTouchExtras *extras = [GowTouchExtras new];
    extras.overlay = [[GowOverlayView alloc]
        initWithFrame:[UIScreen mainScreen].bounds];
    extras.overlay.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    extras.overlay.hidden = NO;
    g_extras = extras;
    extras.link = [CADisplayLink displayLinkWithTarget:extras
                                              selector:@selector(tick)];
    if (@available(iOS 15.0, *))
        extras.link.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
    [[NSNotificationCenter defaultCenter] addObserver:extras
        selector:@selector(appResigned)
            name:UIApplicationWillResignActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:extras
        selector:@selector(appResigned)
            name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:extras
        selector:@selector(appActive)
            name:UIApplicationDidBecomeActiveNotification object:nil];
    [extras.link addToRunLoop:[NSRunLoop mainRunLoop]
                      forMode:NSRunLoopCommonModes];
    gowLog(@"overlay installed at CONTINUE");
    [extras tick];
}

// ---- interception ----
typedef void (*PostFinishLaunch)(id, SEL);
static PostFinishLaunch g_next = NULL;       // DuoKit's wrapper
static id g_delegate = nil; static SEL g_cmd = NULL;

// Orientation rule (user-locked): the launcher/start menu may be
// portrait or landscape, but gameplay is landscape only. The plist
// allows every orientation (the shell needs portrait), and DuoKit/SDL
// view controllers are closed, so at CONTINUE we pin every non-shell
// view controller class to landscape and force the scene to rotate.
// The lock is one-way for the session: there is no path back to the
// launcher after CONTINUE, so the replacement IMP never needs the
// original.
static BOOL g_gameplayLandscapeOnly = NO;
static UIInterfaceOrientationMask gow_landscape_orientations(id self, SEL cmd) {
    return UIInterfaceOrientationMaskLandscape;
}
static void lockClassToLandscape(Class cls) {
    if (!cls || cls == [GowShellVC class]) return;
    SEL sel = @selector(supportedInterfaceOrientations);
    Method inherited = class_getInstanceMethod(cls, sel);
    const char *types = inherited ? method_getTypeEncoding(inherited) : "Q@:";
    // Add an override on this exact class; if the class already defines
    // the method itself, replace that IMP instead (never touch a
    // superclass, which other screens may still rely on pre-lock).
    if (class_addMethod(cls, sel, (IMP)gow_landscape_orientations, types)) return;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; i++)
        if (method_getName(methods[i]) == sel)
            method_setImplementation(methods[i], (IMP)gow_landscape_orientations);
    free(methods);
}
static void lockViewControllerTree(UIViewController *vc) {
    if (!vc || [vc isKindOfClass:[GowShellVC class]]) return;
    lockClassToLandscape([vc class]);
    for (UIViewController *child in vc.childViewControllers) lockViewControllerTree(child);
    if (vc.presentedViewController) lockViewControllerTree(vc.presentedViewController);
}
// Menus presented during gameplay (DuoKit quick menu etc.) are created
// after the lock; patch their class on presentation so they cannot
// re-enable portrait either.
typedef void (*PresentVC)(id, SEL, UIViewController *, BOOL, void (^)(void));
static PresentVC g_presentNext = NULL;
static void gow_present(id self, SEL cmd, UIViewController *vc, BOOL animated, void (^done)(void)) {
    if (g_gameplayLandscapeOnly) lockViewControllerTree(vc);
    g_presentNext(self, cmd, vc, animated, done);
    if (g_gameplayLandscapeOnly) [vc setNeedsUpdateOfSupportedInterfaceOrientations];
}
static void lockGameplayToLandscape(void) {
    g_gameplayLandscapeOnly = YES;
    for (const char *name : {"SDLUIKitViewController", "SDLViewController",
                             "SDLUIKitSceneDelegate"})
        lockClassToLandscape(objc_getClass(name));
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *scene = (UIWindowScene *)s;
        for (UIWindow *w in scene.windows) {
            if (w == g_shellWindow) continue;
            lockViewControllerTree(w.rootViewController);
            [w.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
        }
        if (@available(iOS 16.0, *)) {
            UIWindowSceneGeometryPreferencesIOS *prefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc]
                    initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape];
            [scene requestGeometryUpdateWithPreferences:prefs errorHandler:nil];
        }
    }
}

static void doHandOver(BOOL autoPlay) {
    // DuoKit's pad stays hidden; the shell's own overlay (installed
    // below) is the in-game controls.
    [defs() setInteger:2 forKey:@"DK5.touchMode"];
    [defs() synchronize];
    // Overlay first, synchronously, before DuoKit builds anything:
    // it starts in the shell window and the watchdog moves it into
    // the game window the moment that window exists. Keep the
    // shell window reference (hidden) so the watchdog can tell it
    // apart from the game window and reuse its scene.
    installTouchExtras();
    [g_shellWindow setHidden:YES];
    if (g_next) g_next(g_delegate, g_cmd);   // DuoKit startMenu (stock setup)
    installTouchExtras(); // re-assert into the new game window now
    if (autoPlay) {
        // Auto-tap Play in the stock menu; if not found it stays as fallback.
        for (int i = 1; i <= 10; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.4 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                    if (![s isKindOfClass:[UIWindowScene class]]) continue;
                    for (UIWindow *w in ((UIWindowScene *)s).windows) {
                        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
                        while (stack.count) {
                            UIView *x = stack.lastObject; [stack removeLastObject];
                            if ([x isKindOfClass:[UIButton class]]) {
                                UIButton *b = (UIButton *)x;
                                NSString *t = [b titleForState:UIControlStateNormal] ?: @"";
                                if ([t isEqualToString:@"Play"] || [t isEqualToString:@"Continue"]) {
                                    [b sendActionsForControlEvents:UIControlEventTouchUpInside];
                                    // Game VC may only exist now; re-assert
                                    // the landscape lock on it.
                                    lockGameplayToLandscape();
                                    installTouchExtras();
                                    installHUD(); return;
                                }
                            }
                            [stack addObjectsFromArray:x.subviews];
                        }
                    }
                }
            });
        }
    }
}
static void handOver(BOOL autoPlay) {
    // CONTINUE pressed: controls appear now. Force shown (a stale
    // hidden toggle must not leave gameplay with no pad) and
    // install the overlay synchronously, before rotation/handover.
    [defs() setBool:NO forKey:@"GOW.touchHidden"];
    [defs() synchronize];
    gowLog(@"CONTINUE pressed, forcing controls shown");
    gowConfigureAudioSession();
    gowValidateShaderCache();
    gowApplyLiveBudget();
    installTouchExtras();
    BOOL portrait = g_shellWindow &&
        CGRectGetHeight(g_shellWindow.bounds) > CGRectGetWidth(g_shellWindow.bounds);
    lockGameplayToLandscape();
    if (portrait) {
        // Let the scene finish rotating to landscape before DuoKit
        // builds its menu/game surface, so it never sizes for portrait.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ doHandOver(autoPlay); });
    } else {
        doHandOver(autoPlay);
    }
}
static void gow_post_finish_launch(id self, SEL cmd) {
    if (g_shellShown) { if (g_next) g_next(self, cmd); return; }
    g_shellShown = YES; g_delegate = self; g_cmd = cmd;
    gowLogReset(); // fresh GOW.log every boot
    gowLog(@"shell shown");
    GowShellVC *vc = [GowShellVC new];
    vc.onContinue = ^{ handOver(YES); };
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes)
        if ([s isKindOfClass:[UIWindowScene class]]) scene = (UIWindowScene *)s;
    g_shellWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                          : [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    g_shellWindow.rootViewController = vc;
    g_shellWindow.windowLevel = UIWindowLevelNormal + 1;
    [g_shellWindow makeKeyAndVisible];
}
__attribute__((constructor)) static void gow_shell_install(void) {
    // Runs after duokit.cpp's constructor (link order): wrap its wrapper.
    Class delegate = objc_getClass("SDLUIKitDelegate");
    if (!delegate) return;
    Method m = class_getInstanceMethod(delegate, sel_registerName("postFinishLaunch"));
    if (!m) return;
    g_next = (PostFinishLaunch)method_setImplementation(m, (IMP)gow_post_finish_launch);
    Method present = class_getInstanceMethod([UIViewController class],
                                             @selector(presentViewController:animated:completion:));
    if (present)
        g_presentNext = (PresentVC)method_setImplementation(present, (IMP)gow_present);
}

// Noto Serif SemiBold (subset), SIL OFL 1.1
const char *kFontB64 =
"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"
"BmcABAQCYAACAmpNAAcHCWAKAQkJawlOWVlAEgAAAB8AHxMhEREjERElIQsNHyszNTMyNjURNCYjIzUhFyMnJiYjIxEzFSMRMzI2"
"NzczByAfGSYlGh8CFwU/BQQhJKju7sUkIgYHPwcxFSkB5ywXMbUuIyv/ADj+4C0hLrUAAAEAIAAAAjwCygAcAKVLsApQWEAnAAMB"
"BQEDcgAFAAYABQZnBAEBAQJfAAICak0HAQAACF8JAQgIawhOG0uwHlBYQCgAAwEFAQMFgAAFAAYABQZnBAEBAQJfAAICak0HAQAA"
"CF8JAQgIawhOG0AuAAECBAQBcgADBAUEAwWAAAUABgAFBmcABAQCYAACAmpNBwEAAAhfCQEICGsITllZQBEAAAAcABwjEREiEREl"
"IQoNHiszNTMyNjURNCYjIzUhFyMnJiMjETMVIxUUFjMzFSAfGSYmGR8CFwU/BQlIoe7uJRozMRUpAespFjG1L03+6TfPLBcxAAEA"
"OP/2AtQC1AApAEtASBoBBAUnAQAEAkwAAgMGAwIGgAAGBwEFBAYFaQADAwFhAAEBcE0ABAQAYQgBAABxAE4BACQiISAfHRgWEhAO"
"DQkHACkBKQkNFisFIiYmNTQ2NjMyFhUUBiM0JiMiBhUUFjMyNjc1NCYjIzUhFSMiBhUVBgYBn3mgTlKieHd4PTY8Q3ViZ30WLBMp"
"IgoBJgoeITdzClylb2ylXUIwIy04Tp+Tk50EBZgpHTExHiyqGhkAAAEAIAAAAwkCygAzAENAQAAEAAsABAtnBwUDAwEBAl8GAQIC"
"ak0MCggDAAAJXw4NAgkJawlOAAAAMwAzMjAtLCknJiUlIREjEyERJSEPDR8rMzUzMjY1ETQmIyM1IRUjIgYVFSE1NCYjIzUhFSMi"
"BhURFBYzMxUhNTMyNjU1IRUUFjMzFSAfGiUmGR8BRB8aJQEdJRofAUQfGSUlGR/+vB8aJf7jJRofMRcsAeYpFjExFyzFxSwXMTEX"
"LP4ZKRUxMRcs5OQsFzEAAQAgAAABZALKABcAKUAmAwEBAQJfAAICak0EAQAABV8GAQUFawVOAAAAFwAXJSERJSEHDRsrMzUzMjY1"
"ETQmIyM1IRUjIgYVERQWMzMVIB8aJSUaHwFEHxokJBofMRcsAeIsFzExFyz+HiwXMQAB/+//EAFmAsoAFwAnQCQDAQEBAl8AAgJq"
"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"
"ITIuGidgS0BfNQABAA4AAAJwAsoAGwBfS7AKUFhAIAQBAgEAAQJyBQEBAQNfAAMDak0GAQAAB18IAQcHawdOG0AhBAECAQABAgCA"
"BQEBAQNfAAMDak0GAQAAB18IAQcHawdOWUAQAAAAGwAbIyMRERMjIQkNHSszNTMyNjURIyIGBwcjNyEXIycmJiMjERQWMzMVmCMa"
"JVYtIgQGPQUCWAU9BwMjLVYkGyMxFiwCHiohN7u7NyEq/eMsFzEAAQAQ//YC0ALKACUANEAxBwUDAwEBAl8GAQICak0ABAQAYQgB"
"AABxAE4BACAeHRwbGRQSDQsKCQgGACUBJQkNFisFIiY1ETQmIyM1IRUjIgYVERQWMzI2NRE0JiMjNSEVIyIGFREUBgF6fo4mGR8B"
"RB8aJVZGSlAlGh8BAiAZJXoKaXoBgSkWMTEXLP58VURNSQGLKRYxMRcs/ndkcwABAAAAAAKxAsoAJQArQCgSAQYAAUwFAwIDAAAB"
"XwQBAQFqTQAGBmsGTiUkIR8eHRwaIREiBw0ZKxMmJiMjNSEVIyIGFRQWFxMWFhc2NjcTNjY1NCMjNTMVIyIGBwMjVQojFRMBNSUU"
"GwUEaQoUBQUUDGoDBzEp/CUTFxDNWgJnHhQxMREWCRYJ/sUeTh8dSiIBNgsbCCgxMRwv/bIAAAEAAwAABCACygAvAFVACS0ZEQoE"
"BwABTEuwIlBYQBYGBAIDAAABXwUDAgEBak0IAQcHawdOG0AaAAMDak0GBAIDAAABXwUBAQFqTQgBBwdrB05ZQAwSEyERLBshESIJ"
"DR8rEyYmIyM1IRUjIhUUFhcTFhYXNjcTMxMWFhc2Njc3NjY1NCMjNTMVIyIGBwMjAwMjVwkgHg0BOBc8BgNNDBcFDhZ/SIURGAYI"
"FAxCAwdBF/8THSEOoGmmlHACZCAVMTEwCBsM/vcoXiJESgGs/m8wXR0kXTD7DCEIMDExHDL9tQH4/ggAAQAJAAACtwLKAD0AQEA9"
"NCUVBgQAAQFMBgQDAwEBAl8FAQICak0KCQcDAAAIXwwLAggIawhOAAAAPQA9OzovLREmIRIbIREmIQ0NHyszNTMyNjc3AyYmIyM1"
"IRUjIgYVFBcXNzY2NTQmIyM1MxUjIgYHBxMWFjMzFSE1MzI1NCYnJwcGBhUUFjMzFQkGJCsZrKURJx4NATQDIhgZVloKECAXA+QJ"
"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"
"NjY3JiY1NDYzMhYVFAYHFzY2NTUzFSMiBgcGBgcXFhYzMxUjJwYGAzY2NTQmIyIGFRQWEzI2NycGBhUUFgECZXIpQSQhHlZST1FB"
"QH4FBbMQICkICRILTgwkFgqjPB9VIh8fGh8bHBgSKj0TsSAZOQlVTzE/Jg4mPiM6RUQvMD8cfxc1GCcxFB0bMhRKCwoxPB0oAXQT"
"LiQcKCUfGy/+qRwVthQ6KS1DAAMAJv/2AgkC1AAPABgAIQA2QDMfHhMSBAMCAUwAAgIBYQABAStNBQEDAwBhBAEAACwAThoZAQAZ"
"IRohFxUJBwAPAQ8GBxYrBSImJjU0NjYzMhYWFRQGBgMUFzcmJiMiBhMyNjU0JwcWFgEYWGowMGpZU2ozM2q+Ac0ILi0/LGo+KwHM"
"CS4KXKZvb6RaWqVvb6VcAXAlH81RV6D+PKKRIRzMT1UAAQAAAO0AygAYAPwAFQACAJgA/ACNAAABiQ4MAAcABAAAAAAAAAAzAFsA"
"xwE8AfYCtQLQAvADDwNHA3EDlwOyA9UD7wQxBG4E1AU/BYsGEQaRBtEHOAeYB9UIFggsCFcIbAjaCcQKIAqeCwELbwv/DHoM2g0+"
"DXUNrQ4TDmsOxg8TD1UPvhAUEJMRCxFkEbMSAhJ1EukTTBOQE7kT0xP8FCMUQhRtFSEVwRYiFr4XDRd8GLsZFRlmGbEaGRpOGsUb"
"GxtXG/wcoB0OHYId5R5mHrMfFh+JH+YgVyCnIMAhDSFSIlEi1CNbI4EjwSQMJCgkOiRMJHYkkSS4JNMk5CUxJbIl9iZbJpknGCd6"
"J68n3ijPKcMqyCtPK9AsKiyLLOktKi2WLfcubS7QLwcvPC+fL/MwBTBfMKww7jE9MY4x7zJiMrszCjNWM8k0PjSiNP41DjUeNS41"
"PjVONV41bjV+NYY1wzXLNdM12zXjNes18zX7NgM2VTaQNw83HjdyN4E3iTeYN6A3rze3OAY4DjgWOB44JjguODY4PjhGOFU4ZDhz"
"OII4kTigOK84vjjNONw46jj4OQY5FDkiOTA5PjlMOVo5aDl3OYY5lTmkObM5wjnROeA57zn+Og06HDpAOmM6tDsCOy47WjuNO647"
"zjw2PEU8cDx/PKk9TD2eAAEAAAACAQbopOLEXw889QAHA+gAAAAA3AblaAAAAADcC5dn/T7+ewrtBB8AAAAGAAIAAAAAAAACTQBY"
"AQQAAAFrAGoB1gA/Ai8AGwIvADQDhgAmAwsAKwEHAD8BfAA5AXwAIAH1ACUCLwBBARUAJwE2ABkBFQBAASAAAAIvACYCLwAzAi8A"
"LQIvACcCLwAPAi8ALgIvADMCLwAyAi8AJAIvACkBKQBKASkANAIvAEECLwBAAi8AQQIJACMDmQA4At8AAgKZACACiAA4AvAAIAKC"
"ACACYQAgAuwAOAMpACABhAAgAX7/7wLRACACggAgA7MAIAMLACADAgA3AnEAIAMCADcCsAAgAjoAJQJ+AA4C4AAQArEAAAQjAAMC"
"wQAJApv//gJ+ACgBigBkASAAAAGKACUCLwAwAcv/+wE3ACgCSQAvAnwAEQICADICfAAxAi0AMgGJABYCKAAKAo8AEQFUABMBSP/v"
"AmkAEQFQAA8DygAXApMAFwJXADICeQAPAnsAMQH3ABkB2gAkAYEAFAKPABkCVAACA1r//wJsAAkCPgACAgoAGwG1ACYCLwD1AbUA"
"JgIvADEBlgAfAZAAJwGQACIBFQBAAZAALQGmACMCLwBNAoIAIAGvAA8A5QAoAfT/+wENACcAPv9IAawADwGQABABkAAiAZAALAGQ"
"ACEBkAAkAZAAKwGQACgBVAATAUj/+QLmABYEFwAWBBYAFgK6ABYCuQAWAn0AAgI8AB0COwA1AooAHQIwAB0CEwAdAoYANQK7AB0B"
"WAAdAVj/9AJvAB0CJQAdAiUAHQMoABwCnQAcApwANQIgAB0CnAA1AlAAHQHtACACLwASAnsADwJKAAADfQADAlgAAwI/AAACNgAk"
"AaoACwGQAAsA2wAKAncADwGsAA8BmwAKATQAFwD6AA0CRwAyAegAFAIIAB4CDQAXAiwADQIPACgCMQAyAhMAKAI7ACoCMQAsAkcA"
"MgGtABYCBwAdAgoAGQIsAA0CCwAoAjMAMAIWACwCOwAqAjMALwJHADICRwA7AkcAOQJHADICRwAfAkcARwJHAEICRwA2AkcAMAJH"
"ADUBkAAkAZAALQGQACcBkAAiAZAAEAGQACIBkAArAZAALAGQACEBkAAoAZAAJAGQAC0BkAAnAZAAIgGQABABkAAiAZAAKwGQACwB"
"kAAhAZAAKAGQACQBkAAtAZAAJwGQACIBkAAQAZAAIgGQACsBkAAsAZAAIQGQACgA+gA9APr/7AD6AD0A+v/sAY4AJAGOACwBXwBQ"
"AV8AJAFSAF4BVQA1AVUAHgHXACMBjQAeAY0AHgGNAB4BjQAeAp8AKwIvACYAAQAABC3+2wAACxX9Pv2XCu0AAQAAAAAAAAAAAAAA"
"AAAAAO0ABAJpAlgABQAAAooCWAAAAEsCigJYAAABXgAyAUIAAAICBwIGBQUCAgSAAAADAAAAAAAAAAAAAAAAR09PRwFAACAgGQQt"
"/tsAAAQtASUAAAABAAAAAAIYAsoAAAAgAAQAAAACAAAAAwAAABQAAwABAAAAFAAEAEAAAAAMAAgAAgAEAH4AtwDXIBMgGf//AAAA"
"IAC3ANcgEyAZ////4f+s/4/gV+BSAAEAAAAAAAAAAAAAAACwACwgsABVWEVZICBLuAAOUUuwBlNaWLA0G7AoWWBmIIpVWLACJWG5"
"CAAIAGNjI2IbISGwAFmwAEMjRLIAAQBDYEItsAEssCBgZi2wAiwjISMhLbADLCBkswMUFQBCQ7ATQyBgYEKxAhRDQrElA0OwAkNU"
"eCCwDCOwAkNDYWSwBFB4sgICAkNgQrAhZRwhsAJDQ7IOFQFCHCCwAkMjQrITARNDYEIjsABQWGVZshYBAkNgQi2wBCywAyuwFUNY"
"IyEjIbAWQ0MjsABQWGVZGyBkILDAULAEJlqyKAENQ0VjRbAGRVghsAMlWVJbWCEjIRuKWCCwUFBYIbBAWRsgsDhQWCGwOFlZILEB"
"DUNFY0VhZLAoUFghsQENQ0VjRSCwMFBYIbAwWRsgsMBQWCBmIIqKYSCwClBYYBsgsCBQWCGwCmAbILA2UFghsDZgG2BZWVkbsAIl"
"sAxDY7AAUliwAEuwClBYIbAMQxtLsB5QWCGwHkthuBAAY7AMQ2O4BQBiWVlkYVmwAStZWSOwAFBYZVlZIGSwFkMjQlktsAUsIEUg"
"sAQlYWQgsAdDUFiwByNCsAgjQhshIVmwAWAtsAYsIyEjIbADKyBksQdiQiCwCCNCsAZFWBuxAQ1DRWOxAQ1DsAlgRWOwBSohILAI"
"QyCKIIqwASuxMAUlsAQmUVhgUBthUllYI1khWSCwQFNYsAErGyGwQFkjsABQWGVZLbAHLLAJQyuyAAIAQ2BCLbAILLAJI0IjILAA"
"I0JhsAJiZrABY7ABYLAHKi2wCSwgIEUgsA5DY7gEAGIgsABQWLBAYFlmsAFjYESwAWAtsAossgkOAENFQiohsgABAENgQi2wCyyw"
"AEMjRLIAAQBDYEItsAwsICBFILABKyOwAEOwBCVgIEWKI2EgZCCwIFBYIbAAG7AwUFiwIBuwQFlZI7AAUFhlWbADJSNhRESwAWAt"
"sA0sICBFILABKyOwAEOwBCVgIEWKI2EgZLAkUFiwABuwQFkjsABQWGVZsAMlI2FERLABYC2wDiwgsAAjQrMNDAADRVBYIRsjIVkq"
"IS2wDyyxAgJFsGRhRC2wECywAWAgILAPQ0qwAFBYILAPI0JZsBBDSrAAUlggsBAjQlktsBEsILAQYmawAWMguAQAY4ojYbARQ2Ag"
"imAgsBEjQiMtsBIsS1RYsQRkRFkksA1lI3gtsBMsS1FYS1NYsQRkRFkbIVkksBNlI3gtsBQssQASQ1VYsRISQ7ABYUKwEStZsABD"
"sAIlQrEPAiVCsRACJUKwARYjILADJVBYsQEAQ2CwBCVCioogiiNhsBAqISOwAWEgiiNhsBAqIRuxAQBDYLACJUKwAiVhsBAqIVmw"
"D0NHsBBDR2CwAmIgsABQWLBAYFlmsAFjILAOQ2O4BABiILAAUFiwQGBZZrABY2CxAAATI0SwAUOwAD6yAQEBQ2BCLbAVLACxAAJF"
"VFiwEiNCIEWwDiNCsA0jsAlgQiBgtxgYAQARABMAQkJCimAgsBQjQrABYbEUCCuwiysbIlktsBYssQAVKy2wFyyxARUrLbAYLLEC"
"FSstsBkssQMVKy2wGiyxBBUrLbAbLLEFFSstsBwssQYVKy2wHSyxBxUrLbAeLLEIFSstsB8ssQkVKy2wKywjILAQYmawAWOwBmBL"
"VFgjIC6wAV0bISFZLbAsLCMgsBBiZrABY7AWYEtUWCMgLrABcRshIVktsC0sIyCwEGJmsAFjsCZgS1RYIyAusAFyGyEhWS2wICwA"
"sA8rsQACRVRYsBIjQiBFsA4jQrANI7AJYEIgYLABYbUYGAEAEQBCQopgsRQIK7CLKxsiWS2wISyxACArLbAiLLEBICstsCMssQIg"
"Ky2wJCyxAyArLbAlLLEEICstsCYssQUgKy2wJyyxBiArLbAoLLEHICstsCkssQggKy2wKiyxCSArLbAuLCA8sAFgLbAvLCBgsBhg"
"IEMjsAFgQ7ACJWGwAWCwLiohLbAwLLAvK7AvKi2wMSwgIEcgILAOQ2O4BABiILAAUFiwQGBZZrABY2AjYTgjIIpVWCBHICCwDkNj"
"uAQAYiCwAFBYsEBgWWawAWNgI2E4GyFZLbAyLACxAAJFVFixDgZFQrABFrAxKrEFARVFWDBZGyJZLbAzLACwDyuxAAJFVFixDgZF"
"QrABFrAxKrEFARVFWDBZGyJZLbA0LCA1sAFgLbA1LACxDgZFQrABRWO4BABiILAAUFiwQGBZZrABY7ABK7AOQ2O4BABiILAAUFiw"
"QGBZZrABY7ABK7AAFrQAAAAAAEQ+IzixNAEVKiEtsDYsIDwgRyCwDkNjuAQAYiCwAFBYsEBgWWawAWNgsABDYTgtsDcsLhc8LbA4"
"LCA8IEcgsA5DY7gEAGIgsABQWLBAYFlmsAFjYLAAQ2GwAUNjOC2wOSyxAgAWJSAuIEewACNCsAIlSYqKRyNHI2EgWGIbIVmwASNC"
"sjgBARUUKi2wOiywABawFyNCsAQlsAQlRyNHI2GxDABCsAtDK2WKLiMgIDyKOC2wOyywABawFyNCsAQlsAQlIC5HI0cjYSCwBiNC"
"sQwAQrALQysgsGBQWCCwQFFYswQgBSAbswQmBRpZQkIjILAKQyCKI0cjRyNhI0ZgsAZDsAJiILAAUFiwQGBZZrABY2AgsAErIIqK"
"YSCwBENgZCOwBUNhZFBYsARDYRuwBUNgWbADJbACYiCwAFBYsEBgWWawAWNhIyAgsAQmI0ZhOBsjsApDRrACJbAKQ0cjRyNhYCCw"
"BkOwAmIgsABQWLBAYFlmsAFjYCMgsAErI7AGQ2CwASuwBSVhsAUlsAJiILAAUFiwQGBZZrABY7AEJmEgsAQlYGQjsAMlYGRQWCEb"
"IyFZIyAgsAQmI0ZhOFktsDwssAAWsBcjQiAgILAFJiAuRyNHI2EjPDgtsD0ssAAWsBcjQiCwCiNCICAgRiNHsAErI2E4LbA+LLAA"
"FrAXI0KwAyWwAiVHI0cjYbAAVFguIDwjIRuwAiWwAiVHI0cjYSCwBSWwBCVHI0cjYbAGJbAFJUmwAiVhuQgACABjYyMgWGIbIVlj"
"uAQAYiCwAFBYsEBgWWawAWNgIy4jICA8ijgjIVktsD8ssAAWsBcjQiCwCkMgLkcjRyNhIGCwIGBmsAJiILAAUFiwQGBZZrABYyMg"
"IDyKOC2wQCwjIC5GsAIlRrAXQ1hQG1JZWCA8WS6xMAEUKy2wQSwjIC5GsAIlRrAXQ1hSG1BZWCA8WS6xMAEUKy2wQiwjIC5GsAIl"
"RrAXQ1hQG1JZWCA8WSMgLkawAiVGsBdDWFIbUFlYIDxZLrEwARQrLbBDLLA6KyMgLkawAiVGsBdDWFAbUllYIDxZLrEwARQrLbBE"
"LLA7K4ogIDywBiNCijgjIC5GsAIlRrAXQ1hQG1JZWCA8WS6xMAEUK7AGQy6wMCstsEUssAAWsAQlsAQmICAgRiNHYbAMI0IuRyNH"
"I2GwC0MrIyA8IC4jOLEwARQrLbBGLLEKBCVCsAAWsAQlsAQlIC5HI0cjYSCwBiNCsQwAQrALQysgsGBQWCCwQFFYswQgBSAbswQm"
"BRpZQkIjIEewBkOwAmIgsABQWLBAYFlmsAFjYCCwASsgiophILAEQ2BkI7AFQ2FkUFiwBENhG7AFQ2BZsAMlsAJiILAAUFiwQGBZ"
"ZrABY2GwAiVGYTgjIDwjOBshICBGI0ewASsjYTghWbEwARQrLbBHLLEAOisusTABFCstsEgssQA7KyEjICA8sAYjQiM4sTABFCuw"
"BkMusDArLbBJLLAAFSBHsAAjQrIAAQEVFBMusDYqLbBKLLAAFSBHsAAjQrIAAQEVFBMusDYqLbBLLLEAARQTsDcqLbBMLLA5Ki2w"
"TSywABZFIyAuIEaKI2E4sTABFCstsE4ssAojQrBNKy2wTyyyAABGKy2wUCyyAAFGKy2wUSyyAQBGKy2wUiyyAQFGKy2wUyyyAABH"
"Ky2wVCyyAAFHKy2wVSyyAQBHKy2wViyyAQFHKy2wVyyzAAAAQystsFgsswABAEMrLbBZLLMBAABDKy2wWiyzAQEAQystsFssswAA"
"AUMrLbBcLLMAAQFDKy2wXSyzAQABQystsF4sswEBAUMrLbBfLLIAAEUrLbBgLLIAAUUrLbBhLLIBAEUrLbBiLLIBAUUrLbBjLLIA"
"AEgrLbBkLLIAAUgrLbBlLLIBAEgrLbBmLLIBAUgrLbBnLLMAAABEKy2waCyzAAEARCstsGksswEAAEQrLbBqLLMBAQBEKy2wayyz"
"AAABRCstsGwsswABAUQrLbBtLLMBAAFEKy2wbiyzAQEBRCstsG8ssQA8Ky6xMAEUKy2wcCyxADwrsEArLbBxLLEAPCuwQSstsHIs"
"sAAWsQA8K7BCKy2wcyyxATwrsEArLbB0LLEBPCuwQSstsHUssAAWsQE8K7BCKy2wdiyxAD0rLrEwARQrLbB3LLEAPSuwQCstsHgs"
"sQA9K7BBKy2weSyxAD0rsEIrLbB6LLEBPSuwQCstsHsssQE9K7BBKy2wfCyxAT0rsEIrLbB9LLEAPisusTABFCstsH4ssQA+K7BA"
"Ky2wfyyxAD4rsEErLbCALLEAPiuwQistsIEssQE+K7BAKy2wgiyxAT4rsEErLbCDLLEBPiuwQistsIQssQA/Ky6xMAEUKy2whSyx"
"AD8rsEArLbCGLLEAPyuwQSstsIcssQA/K7BCKy2wiCyxAT8rsEArLbCJLLEBPyuwQSstsIossQE/K7BCKy2wiyyyCwADRVBYsAYb"
"sgQCA0VYIyEbIVlZQiuwCGWwAyRQeLEFARVFWDBZLQBLuADIUlixAQGOWbABuQgACABjcLEAB0JAC5ODcwBdUQA9LQkAKrEAB0JA"
"FIgIeAhoCGICVgZKBkIEMggkBwkKKrEAB0JAFJAGgAZwBmUAXARQBEYCOgYrBQkKKrEAEEJBCyJAHkAaQBjAFcASwBDADMAJQAAJ"
"AAsqsQAZQkELAEAAQABAAEAAQABAAEAAQABAAAkACyq5AAMAAESxJAGIUViwQIhYuQADAGREsSgBiFFYuAgAiFi5AAMAAERZG7En"
"AYhRWLoIgAABBECIY1RYuQADAABEWVlZWVlAFIoGegZqBmQBWARMBEQCNAYmBQkOKrgB/4WwBI2xAgBEswVkBgBERAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIUAhQA7ADsCygAA"
"AhgAAP8QAtT/9gIk//b/EACFAIUAOwA7Asr/9gMJAhj/9v8QAtX/9gMJAiP/9v8QAIcAhwA7ADsCOwAAAkX/9gCHAIcAOwA7AjsC"
"OwAAAAACOwJF//b/PABiAGIAKwArAWgA6P+g/xABaADo/5r/EABiAGIAKwArAR8BHwCFAIUAOwA7AsoAAAL4AhgAAP8QAtX/9gL+"
"AiT/9v8QAFYAVgAjACMBSf+eAWgA4v+g/xABU/+XAWwA6f+a/xAAVgBWACMAIwLLAYMC5wJhAR8AjwLrAXwC6wJoARkAjwAAAAcA"
"WgADAAEECQAAAF4AAAADAAEECQABACYAXgADAAEECQACAA4AhAADAAEECQADADoAkgADAAEECQAEACYAXgADAAEECQAFALAAzAAD"
"AAEECQAGACQBfABDAG8AcAB5AHIAaQBnAGgAdAAgADIAMAAxADUAIABHAG8AbwBnAGwAZQAgAEwATABDAC4AIABBAGwAbAAgAFIA"
"aQBnAGgAdABzACAAUgBlAHMAZQByAHYAZQBkAC4ATgBvAHQAbwAgAFMAZQByAGkAZgAgAFMAZQBtAGkAQgBvAGwAZABSAGUAZwB1"
"AGwAYQByADIALgAwADAANAA7AEcATwBPAEcAOwBOAG8AdABvAFMAZQByAGkAZgAtAFMAZQBtAGkAQgBvAGwAZABWAGUAcgBzAGkA"
"bwBuACAAMgAuADAAMAA0ADsAIAB0AHQAZgBhAHUAdABvAGgAaQBuAHQAIAAoAHYAMQAuADgALgAzACkAIAAtAGwAIAA4ACAALQBy"
"ACAANQAwACAALQBHACAAMgAwADAAIAAtAHgAIAAxADQAIAAtAEQAIABsAGEAdABuACAALQBmACAAbgBvAG4AZQAgAC0AYQAgAHEA"
"cwBxACAALQBYACAAIgAiAE4AbwB0AG8AUwBlAHIAaQBmAC0AUwBlAG0AaQBCAG8AbABkAAAAAwAAAAAAAP+cADIAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAABAAH//wAPAAEAAAAMAAAARgAAAAIACQAiADsAAQBCAFsAAQBgAGAAAQBlAGUAAQBnAGgAAQBtAG0AAQB1AHYA"
"AQB3AHsAAgB8AJ4AAQAOAAUAGAAgACoAOABAAAIAAQB3AHsAAAABAAQAAQFWAAIAEAAGAAECnAACAAYACgABAU4AAQKbAAEABAAB"
"AUwAAQAEAAEBUQAAAAEAAAAKADAAPgAEREZMVAAaY3lybAAaZ3JlawAabGF0bgAaAAQAAAAA//8AAQAAAAFrZXJuAAgAAAABAAAA"
"AQAEAAIACAACAAoBzAABAFIABAAAACQAtACeALQA5AC6ALoAwADKANAA2gDkAOoA8AD6AQABCgEQARoBIAEuATQBfAFSAWABfAFm"
"AXwBfAGaAYIBggGIAZoBoAGmAawAAQAkAAMABwAIAAsADQAPACEAIgAnAC0AMQAzADUANgA3ADgAOgBIAFcAfAB9AH8AgQCHAIsA"
"jACNAI8AkACSAJMAlACVANsA3QDrAAUAIP/iADX/4gA3/9gAOP/YADr/4gABAEj/2AABAFf/ugACACL/4gA6//YAAQBX/8QAAgAH"
"/+wAIf/YAAIAV//sAGP/7AABAAf/9gABAFf/9gACAAf/9gAh/+IAAQAh//YAAgAH/+IAIf/OAAEAIf/OAAIAB//2ACH/2AABADj/"
"7AADAA3/zgAP/7oAIv/EAAEA5v/sAAcAA//2AAj/9gB8//YAkP/2AJL/7ACT/+wAlf/sAAMADf/OAA//zgB8/9gAAQBj/+IABQAN"
"/8QAD//EACL/zgA4/+wAfP/iAAEAlP/2AAEA6//sAAQAfv/2AIL/9gCL//YAjf/2AAEA6//2AAEA3AA+AAEA3gA+AAUAkP/sAJH/"
"9gCS/+IAk//iAJX/7AACDmIABAAADugQTgAvACcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/sAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAA/9gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/sAAD/ugAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAP/EAAAAAAAAAAAAAAAAAAAAAAAA/8QAAAAAAAAAAAAA/+wAAAAAAAAAAAAAAAD/7AAA/+z/4gAAAAAAAAAA"
"AAAAAAAAAAAAAAAA/+wAAP/sAAAAAAAAAAAAAAAA/+wAAAAA/+wAAP/sAAD/7AAAAAD/9v/s/+wAAAAA//YAAP/O/8T/ugAAAAD/"
"zgAAAAD/2P/i/+wAAAAAAAAAAP+6AAD/ugAA/7AAAAAAAAAAAAAA/7AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/xAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/EAAAAAAAAAAAAAAAAAAAAAAAA/8QAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/"
"7AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/sAAAAAAAAAAAAAAAAAAAAAAAA/+wAAAAAAAAAAAAA//YAAAAAAAAAAAAAAAD/9gAA"
"/+L/4gAAAAD/9gAAAAD/7AAA//YAAAAA//YAAP/iAAAAAAAA/+wAAAAAAAAAAAAA/+IAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/+IAAAAAAAAAAAAA/+wAAAAAAAAAAAAA"
"AAD/4gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/+wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA//YAAAAAAAAA"
"AAAAAAD/9gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/+wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/7AAAAAD/9gAA"
"/+IAAAAA//YAAAAA/87/xAAAAAD/2AAAAAD/3QAA/+IAAAAAAAAAAP+wAAAAAAAA/7oAAAAAAAAAAAAA/6YAAAAAAAAAAAAA/84A"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/6YAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP+6AAD/4v/E"
"/7r/4gAAAAAAAAAAAAD/xAAAAAAAAP/E/+wAAP/s/+wAAAAAAAAAAAAA/7AAAAAA//YAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/a"
"AAD/7P/i/8T/4gAAAAAAAAAAAAD/zgAAAAAAAP/7AAAAAP/sAAAAAAAAAAAAAAAA/6YAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAA/+wAAAAAAAAAAAAAAAD/9v/s/+z/7AAAAAD/7AAAAAD/7P/2/+wAAAAAAAAAAP/sAAAAAAAAAAAAAAAA/+wAAAAA"
"/+wAAAAAAAAAAAAA/87/9gAAAAAAAAAAAAD/2AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/8QAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/7AAAAAD/9gAAAAD/9gAA//YAAAAAAAAAAP/sAAAAAAAA//YAAAAA"
"AAAAAAAA/+wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/iAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAA/9j/7AAAAAAAAAAAAAD/3QAAAAAAAAAAAAAAAP/2AAAAAAAAAAAAAAAA/84AAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/+IAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/7oAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/+wAAAAAAAAAAAAAAAD/4gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/9gAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/9gAAAAD/9gAA//YAAAAAAAAA"
"AAAAAAAAAAAA//YAAAAAAAAAAAAAAAAAAAAAAAD/7AAAAAD/9gAA/+wAAAAA/+wAAP/O/6b/sAAAAAD/xAAAAAD/zv/E/9gAAAAA"
"AAAAAP+mAAAAAAAAAAD/9gAAAAAAAAAA/5IAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/7AAAAAD/7AAA/+wA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/EAAD/7P+6/7r/4gAAAAAAAAAAAAD/sAAAAAAAAP/OAAAAAP/s/+IAAAAA"
"AAAAAAAA/6YAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/+z/7AAAAAAAAAAA"
"AAD/9gAAAAAAAAAAAAAAAP/sAAAAAAAAAAAAAAAAAAAAAAAA/+wAAAAAAAAAAAAAAAAAAAAAAAAAAAAA//sAAAAAAAAAAAAAAAD/"
"8QAAAAD/8QAA//YAAAAAAAAAAP/YAAAAAAAA/+IAAAAAAAAAAAAAAAAAAAAAAAAAAP/sAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAA/34AAAAAAAAAHgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAD/4gAAAAD/4gAA/90AAAAAAAAAAAAAAAAAAAAA/7AAAAAAAAAAAAAAAAAAAP/sAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA//YAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/7AAAAAD/9gAA//YAAAAA"
"AAAAAP/s/+z/4gAAAAD/7AAAAAD/7P/2//YAAAAAAAAAAP/iAAD/7AAAAAAAAAAAAAAAAAAA/+IAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAP/i/7r/xAAAAAD/4gAAAAD/4v/2/+IAAAAAAAAAAP/OAAD/sAAA/8QAAAAAAAAAAAAA/84AAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFAAAAAAAAAAAAAAAAP/YAAD/7P/i"
"/5wAAAAAAAAAAAAAAAAAAAAAAAAAAP/OAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/sAAAA"
"AAAA/7D/7AAAAAAAAAAAAAD/ugAAAAAAAAAAAAAAAP/2AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAD/9gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAUABaAFAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAA/84AAAAAAAAAAAAAAAD/ugAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/4gAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAD/7AAAAAAAAAAAAAAAAAAAAAAAAP/OAAAAAAAA//YAAAAAAAAAAP/iAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAP/sAAD/7AAAAAAAAP/sAAAAAAAA//YAAP/iAAAAAAAAAAD/4gAAAAD/4v/i/+wAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAAAAAAAAAAAAAA/+wAAAAAAAAAAAAAAAAAAP/s/+z/2AAAAAAAAAAAAAAAAP/2AAAAAAAAAAD/7P/iAAD/7AAA"
"AAAAAAAA/+wAAAAA/9gAAP/EAAD/7P/E/7D/4gAAAAAAAAAAAAD/pgAAAAAAAP/YAAAAAP/sAAAAAAAAAAAAAAAA/5IAAAAA//YA"
"AAAAAAAAAAAAAAAAAAAAAAAAAP/YAAAAAP/Y/7r/7AAAAAAAAAAAAAD/ugAAAAAAAAAAAAAAAP/2AAAAAAAAAAAAAAAA/4gAAAAA"
"//YAAAAAAAAAAAAAAAAAAAAAAAAAAQBBAAMACAAJAAsADQAPACIAIwAlACYAJwAoACwALQAvADAAMQAyADMANAA1ADYANwA4ADkA"
"OgA7ADwAQgBDAEYARwBJAEwATgBPAFAAUQBTAFQAWABaAFwAawB3AHwAfgB/AIAAggCFAIYAhwCLAI0AjgCPAJAAkQCSAJMAlQDf"
"AOEA5AACADsAAwADACYACAAIACYACQAJACMACwALACkADQANABcADwAPABcAIgAiAAMAIwAjACwAJQAlAAIAJgAmAAUAJwAnAC4A"
"KAAoABsALAAsACsALQAtACIALwAvABoAMAAwAAIAMQAxACkAMgAyAAIAMwAzACEANAA0AA8ANQA1AA4ANgA2AAgANwA3AC0AOAA4"
"ABkAOQA5ACoAOgA6AAwAOwA7ABgAPAA8ACMAQwBDAAEARgBGAAQARwBHACgATABMAB8AUABRAAEAUwBTAB0AVABUAA0AWABYABQA"
"WgBaAAsAXABcACMAawBrACUAdwB3ACgAfAB8AAoAfgB+ABIAfwB/AAYAgACAAAcAggCCABYAhQCFACAAhgCGACcAhwCHAB4AiwCL"
"AAYAjQCNAAYAjgCOABwAjwCPABEAkACQABUAkQCRAAkAkgCTABAAlQCVABMA3wDfACQA4QDhACQA5ADkACQAAQADAJQAIAAAAAAA"
"AAAAACAAAAAfAB4AAAAaAAAAGgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIgAiAAAAAAAAAA4AAAAFAAIAAwACAAIAAgADAAIAAgAk"
"AAIAAgACAAIAAwACAAMAAgARAA4ACAAmABwAIwAPABsAAAAAAB8AAAAAAAAABAAKAAEAAQABAAAAAQAKABkAAAAKAAoACQAJAAEA"
"CQABAAkAEAAYAAcAAAAWACUADQAUAAAAAAAfAAAAAAAAAAAAAAAAAAAAAAACAAoAAAAAAB4AAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
"AAAAAAAAAAAAAAAMAAAABgAAAAAAAAAGAAAAAAAhAAAAAAAAAAAAAAAGAAAABgAAABMAFwALABIAEgAAABUAHQAAAAEAAAAKAIAB"
"VAAEREZMVAAaY3lybAAaZ3JlawAabGF0bgAeAA4AAAAKAAFDQVQgADAAAP//ABAAAAABAAIAAwAEAAUABgAIAAkACgALAAwADQAO"
"AA8AEAAA//8AEQAAAAEAAgADAAQABQAGAAcACAAJAAoACwAMAA0ADgAPABAAEWFhbHQAaGMyc2MAcGNhc2UAdmRub20AfGZyYWMA"
"gmxpZ2EAjGxudW0AkmxvY2wAmG51bXIAnm9udW0ApG9yZG4AqnBudW0AsHNtY3AAtnN1YnMAvHN1cHMAwnRudW0AyHplcm8AzgAA"
"AAIAAAABAAAAAQAVAAAAAQAXAAAAAQAJAAAAAwAKAAsADAAAAAEAGAAAAAEAEQAAAAEAAgAAAAEACAAAAAEAFAAAAAEADwAAAAEA"
"EgAAAAEAFgAAAAEABgAAAAEABwAAAAEAEwAAAAEAGQAaADYBCgOGA9QD9AQUBDQEngUOBOwE+gUOBRwFWgVaBXIFugXcBfQGOgZ6"
"BsAHUAfgCDoIfgABAAAAAQAIAAIAegA6AOMA6wBsAOYAfQB+AH8AgACBAIIAgwCEAIUAhgCHAIkAigCMAI0AjgCPAJAAkQCSAJMA"
"lACVAJYA4QDiAH0AfgB/AIAAgQCCAI0AjgCRAJIAkwCUAJUAlgDfAOAAiACIAL0AvgC/AMAAwQDCAMMAxADFAMYAAgANAAIAAgAA"
"AAcABwABABAAEAACACAAIAADACMALwAEADEAPAARAD4APgAdAEMASAAeAFIAUwAkAFYAXAAmAF4AXgAtAGcAaAAuAMcA0AAwAAMA"
"AAABAAgAAQI0ADoAegCCAIoAkACeAKwAugDIANYA5ADyAQABDgEcASIBVAEiASgBLgE0AToBQAFGAUwBVAFaAWABZgFsAXIBeAF+"
"AYQBigGQAZYBnAGiAagBsAG4AcAByAHQAdgB4AHoAfAB+AH+AgQCCgIQAhYCHAIiAigCLgADANsA3QDkAAMA3ADeAOUAAgDpAOoA"
"BgByAJ8AswC9AMcA0QAGAGQAoAC0AL4AyADSAAYAYQChALUAvwDJANMABgBiAKIAtgDAAMoA1AAGAG4AowC3AMEAywDVAAYAbwCk"
"ALgAwgDMANYABgBzAKUAuQDDAM0A1wAGAHAApgC6AMQAzgDYAAYAcQCnALsAxQDPANkABgB0AKgAvADGANAA2gACAOcA6AACAGAA"
"fAACAIMAlwACAHUAhAACAHYAhQACAIYAmAACAIcAmQACAIkAmgADAG0AigCbAAIAZQCLAAIAjACcAAIAjwCdAAIAkACeAAIAEQCp"
"AAIAEgCqAAIAEwCrAAIAFACsAAIAFQCtAAIAFgCuAAIAFwCvAAIAGACwAAIAGQCxAAIAGgCyAAMAEQCfALMAAwASAKAAtAADABMA"
"oQC1AAMAFACiALYAAwAVAKMAtwADABYApAC4AAMAFwClALkAAwAYAKYAugADABkApwC7AAMAGgCoALwAAgCfAKkAAgCgAKoAAgCh"
"AKsAAgCiAKwAAgCjAK0AAgCkAK4AAgClAK8AAgCmALAAAgCnALEAAgCoALIAAgAKAAkACgAAAAwADAACABEAGgADAB4AHgANACIA"
"IgAOADAAMAAPAEIAQgAQAEkAUQARAFQAVQAaAJ8AvAAcAAYAAAADAAwAIAA0AAMAAAACAFIAPAABAFIAAQAAAAMAAwAAAAIAXgAo"
"AAEAXgABAAAABAADAAAAAgBqABQAAQBqAAEAAAAFAAEAAQBjAAQAAAABAAgAAQAIAAEADgABAAEATQABAAQAaAACAGMABAAAAAEA"
"CAABAAgAAQAOAAEAAQAtAAEABABnAAIAYwAEAAAAAQAIAAEACAABAA4AAQABAIcAAQAEAIgAAgBjAAEAAAABAAgAAgAyABYA2wDc"
"AOkA0QDSANMA1ADVANYA1wDYANkA2gDnAJcAmACZAJoAmwCcAJ0AngABABYACQAKAAwAEQASABMAFAAVABYAFwAYABkAGgAeAEkA"
"TABNAE4ATwBRAFQAVQABAAAAAQAIAAIAJAAPAN0A3gDqAHIAZABhAGIAbgBvAHMAcABxAHQA6ABtAAEADwAJAAoADAARABIAEwAU"
"ABUAFgAXABgAGQAaAB4ATwABAAAAAQAIAAEAtACsAAEAAAABAAgAAQAGAFwAAQABABAAAQAAAAEACAABAJIAtgAGAAAAAgAKACIA"
"AwABABIAAQBCAAAAAQAAAA0AAQABAGwAAwABABIAAQAqAAAAAQAAAA4AAgABAL0AxgAAAAEAAAABAAgAAQAG//YAAgABAMcA0AAA"
"AAYAAAACAAoAJAADAAEALAABABIAAAABAAAAEAABAAIAIgBCAAMAAQASAAEAHAAAAAEAAAAQAAIAAQARABoAAAABAAIAMABQAAEA"
"AAABAAgAAgAOAAQAYABlAGAAZQABAAQAIgAwAEIAUAABAAAAAQAIAAEABv9oAAIAAQCpALIAAAABAAAAAQAIAAIALgAUAJ8AoACh"
"AKIAowCkAKUApgCnAKgAqQCqAKsArACtAK4ArwCwALEAsgACAAIAEQAaAAAAswC8AAoAAQAAAAEACAACAC4AFAARABIAEwAUABUA"
"FgAXABgAGQAaALMAtAC1ALYAtwC4ALkAugC7ALwAAgABAJ8AsgAAAAEAAAABAAgAAgAuABQAswC0ALUAtgC3ALgAuQC6ALsAvACp"
"AKoAqwCsAK0ArgCvALAAsQCyAAIAAgARABoAAACfAKgACgABAAAAAQAIAAIATgAkAOMA6wDkAOUA5gB8AH0AfgB/AIAAgQCCAIMA"
"hACFAIYAhwCJAIoAiwCMAI0AjgCPAJAAkQCSAJMAlACVAJYA4QDiAN8A4ACIAAIACQACAAIAAAAHAAcAAQAJAAoAAgAgACAABAAi"
"ADwABQA+AD4AIABcAFwAIQBeAF4AIgBnAGcAIwABAAAAAQAIAAIATgAkAOMA6wDkAOUA5gDhAOIAfAB9AH4AfwCAAIEAggCDAIQA"
"hQCGAIcAiQCKAIsAjACNAI4AjwCQAJEAkgCTAJQAlQCWAN8A4ACIAAIACQACAAIAAAAHAAcAAQAJAAoAAgAgACAABAA8ADwABQA+"
"AD4ABgBCAFwABwBeAF4AIgBoAGgAIwABAAAAAQAIAAIAQgAeAJ8AoAChAKIAowCkAKUApgCnAKgAnwCgAKEAogCjAKQApQCmAKcA"
"qACfAKAAoQCiAKMApAClAKYApwCoAAIAAgARABoAAACpALwACgAEAAAAAQAIAAEANgABAAgABQAMABQAHAAiACgAeAADAEcASgB5"
"AAMARwBNAHcAAgBHAHoAAgBKAHsAAgBNAAEAAQBHAAEAAAABAAgAAQAGANsAAQABABEAAA==";

#endif // TARGET_OS_IOS
