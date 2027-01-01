// IOS26CCStyle 0.4.58
// iOS 26 "Liquid Glass" look for the iOS 18 Control Center.
// Target: iOS 18.x · rootless (Dopamine / ElleKit) · arm64e · SpringBoard only.
//
// No CydiaSubstrate dependency: hooks are installed with the ObjC runtime
// (class_addMethod / method_setImplementation). The header pocket (top oval) is
// intentionally left untouched.

#import <dlfcn.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <notify.h>
#import <objc/message.h>
#include "common/XCMorphState.h"
#include <unistd.h>
#include <string.h>
#include <stdlib.h>
#include <os/lock.h>
#include <sys/sysctl.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/time.h>

static NSString *const kPrefsDomain = @"com.xenon.ios26ccstyle";
static NSString *const kReloadNotification = @"com.xenon.ios26ccstyle/reload";
#define XC_VERSION "0.4.58"

// The parts of the decision making that need neither UIKit nor Foundation live in common/LGLogic.h,
// so CI proves them on the build machine (tests/test_logic.c) instead of only on the phone.
#include "common/LGLogic.h"
#include "common/XCMorph.h"

// MARK: - Preferences ---------------------------------------------------------

static BOOL    gEnabled, gSliderCapsule, gContinuous, gExtraBlur, gMotion, gPressGrow, gPageSpring, gShimmer;
static double  gPageSpeed = 1.8, gPageFx = 60.0;     // open / close speed (x stock), page effect %
static double  gSpringK = 380.0, gSpringD = 26.0;   // iOS 27 animation spring (stiffness, damping)
static BOOL    gStyleModules, gStyleButtons, gStyleSliders, gStyleMenus;
static CGFloat gMaxRadius;     // corner radius cap for modules (pt)
static CGFloat gMaxRadiusBig;  // the same for the big square tiles (2 x 2)
static CGFloat gRim, gRimWidth;// rim light intensity 0…1, stroke width pt
static NSInteger gSpecStyle;   // 0 = iOS 26 (lit corners), 1 = iOS 27 (hairline along the top and bottom, hot corners)
static CGFloat gSpecLen;       // how far the specular highlight runs around the outline 0…1
static CGFloat gSheen, gTint;  // top sheen alpha, extra fill tint alpha
// iOS 27-style master slider: 0 = ultra clear … 1 = fully tinted (default 0.5)
static CGFloat gGlass;         // raw slider value
static CGFloat gMatAlpha;      // alpha of the system material views (blur) behind modules
static CGFloat gEffTint;       // resulting fill tint alpha
static CGFloat gInner, gHot;   // inner edge glow 0…1, corner highlight 0…0.3
static CGFloat gReflect;       // reflectivity of the glass (specular rim, sheen, streak, highlights) 0…1
static CGFloat gEdgeDark;      // iOS 27-style darkened edge 0…1
static CGFloat gBgDim;         // extra darkening of the page behind Control Center (reference: white screen -> 88/255)
static CGFloat gBgBlur;        // full-screen backdrop blur: 1 = stock, lower = clearer
static BOOL    gRefract;       // real refraction glass via the backboardd renderer
static BOOL    gDebugDump;     // write a view-tree dump (for class-name diagnostics)
// Diagnostics: isolate one layer of the look. With everything off you get the plain stock Control
// Center, so a wrong-looking tile can be bisected on the phone instead of in a rebuild.
static BOOL    gIsoDecor = YES, gIsoGlass = YES, gIsoBlur = YES, gIsoMotion = YES;
static BOOL    gSampleGrid;    // renderer: draw the sampling grid instead of glass (needs backboardd)
static BOOL    gPerfLog = YES;  // frame-time counters for the style pass
static UIColor *gRimColor, *gFillColor;
static NSUInteger gGeneration; // bumped on every prefs reload

static CFPropertyListRef CopyPref(NSString *key) {
    return CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kPrefsDomain);
}

static double PrefDouble(NSString *key, double def, double lo, double hi) {
    double out = def;
    CFPropertyListRef v = CopyPref(key);
    if (v) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) {
            CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &out);
        }
        CFRelease(v);
    }
    return lgRound2(lgClamp(out, lo, hi));   // sliders store long fractions; keep two decimals
}

static BOOL PrefBool(NSString *key, BOOL def) {
    BOOL out = def;
    CFPropertyListRef v = CopyPref(key);
    if (v) {
        if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
            out = CFBooleanGetValue((CFBooleanRef)v);
        } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
            int n = 0;
            CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &n);
            out = (n != 0);
        }
        CFRelease(v);
    }
    return out;
}

static NSString *PrefString(NSString *key, NSString *def) {
    NSString *out = def;
    CFPropertyListRef v = CopyPref(key);
    if (v) {
        if (CFGetTypeID(v) == CFStringGetTypeID()) out = [(__bridge NSString *)v copy];
        CFRelease(v);
    }
    return out;
}

static UIColor *ColorNamed(NSString *name) {
    static NSDictionary<NSString *, UIColor *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"white":  [UIColor colorWithWhite:1.0 alpha:1.0],
            @"black":  [UIColor colorWithWhite:0.0 alpha:1.0],
            @"blue":   [UIColor colorWithRed:10/255.0  green:132/255.0 blue:255/255.0 alpha:1.0],
            @"teal":   [UIColor colorWithRed:64/255.0  green:200/255.0 blue:224/255.0 alpha:1.0],
            @"green":  [UIColor colorWithRed:48/255.0  green:209/255.0 blue:88/255.0  alpha:1.0],
            @"orange": [UIColor colorWithRed:255/255.0 green:159/255.0 blue:10/255.0  alpha:1.0],
            @"pink":   [UIColor colorWithRed:255/255.0 green:55/255.0  blue:95/255.0  alpha:1.0],
            @"purple": [UIColor colorWithRed:191/255.0 green:90/255.0  blue:242/255.0 alpha:1.0],
        };
    });
    return map[name] ?: map[@"white"];
}

// Set by the crash-loop ladder: the second boot in a loop runs without the renderer, so a look that
// kills SpringBoard still leaves a styled (if unglazed) Control Center to inspect.
static BOOL gBisectGlassOff;
// Calibration: sample the rendered tile against the page behind it (Settings ▸ Diagnostics).
static BOOL gCalibrate;

static void LGMigratePrefs(void);   // defined with the diagnostics, called before the first read

static void LoadPrefs(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
    LGMigratePrefs();
    gEnabled       = PrefBool(@"enabled", YES);
    gStyleModules  = PrefBool(@"styleModules", YES);
    gStyleButtons  = PrefBool(@"styleButtons", YES);
    gStyleSliders  = PrefBool(@"styleSliders", YES);
    gStyleMenus    = PrefBool(@"styleMenus", YES);
    gSliderCapsule = PrefBool(@"sliderCapsule", YES);
    gContinuous    = PrefBool(@"continuousCorners", YES);
    gExtraBlur     = PrefBool(@"extraBlur", NO);
    gMotion        = PrefBool(@"motion", YES);
    gPressGrow     = PrefBool(@"pressGrow", YES);
    gPageSpring    = PrefBool(@"pageSpring", YES);
    gShimmer       = PrefBool(@"shimmer", NO);
    gSpringK       = PrefDouble(@"motionStiffness", 380.0, 50.0, 1000.0);
    gSpringD       = PrefDouble(@"motionDamping", 26.0, 2.0, 80.0);
    gPageSpeed     = PrefDouble(@"pageSpeed", 1.8, 0.5, 3.0);
    gPageFx        = PrefDouble(@"pageEffect", 60.0, 0.0, 100.0);
    gMaxRadius     = (CGFloat)PrefDouble(@"maxRadius", 46.0, 16.0, 70.0);
    gMaxRadiusBig  = (CGFloat)PrefDouble(@"maxRadiusBig", 46.0, 16.0, 70.0);
    // iOS 27 reference: the rim is a soft, low-contrast trace, not a bright outline; the glow is a hint
    // in the corner and the top sheen is barely there. The transparencies below keep the tile close to
    // the wallpaper so the colour behind it comes through.
    gRim           = (CGFloat)PrefDouble(@"rimIntensity", 0.45, 0.0, 1.0);
    gRimWidth      = (CGFloat)PrefDouble(@"rimWidth", 0.7, 0.3, 2.5);
    gSpecLen       = (CGFloat)PrefDouble(@"specularLength", 0.2, 0.0, 1.0);
    gSpecStyle     = (NSInteger)PrefDouble(@"specularStyle", 1, 0, 1);
    gSheen         = (CGFloat)PrefDouble(@"sheen", 0.0, 0.0, 0.2);
    gTint          = (CGFloat)PrefDouble(@"fillTint", 0.0, 0.0, 0.3);
    gInner         = (CGFloat)PrefDouble(@"innerRim", 0.0, 0.0, 1.0);
    gHot           = (CGFloat)PrefDouble(@"glow", 0.0, 0.0, 0.3);
    gGlass         = (CGFloat)PrefDouble(@"glassTint", 0.55, 0.0, 1.0);
    gMatAlpha      = 0.28 + 0.58 * gGlass;
    gEffTint       = MIN(0.5, 0.02 + 0.12 * gGlass + gTint);
    gReflect       = (CGFloat)PrefDouble(@"reflect", 0.6, 0.0, 1.0);
    gEdgeDark      = (CGFloat)PrefDouble(@"edgeDark", 0.30, 0.0, 1.0);
    gBgBlur        = (CGFloat)PrefDouble(@"bgBlur", 1.0, 0.0, 1.0);
    gBgDim         = (CGFloat)PrefDouble(@"bgDim", 0.65, 0.0, 0.9);
    // one chromatic dispersion control: the colour fringe on the rim here, the fringing at the refracting
    // edge in the glass renderer (backboardd reads the same key). The old rim-only key still seeds it.
    gDebugDump     = PrefBool(@"debugDump", NO);    // the same default the Settings switch shows
    gIsoDecor      = PrefBool(@"isoDecor", YES);
    gIsoGlass      = PrefBool(@"isoGlass", YES);
    gIsoBlur       = PrefBool(@"isoBlur", YES);
    gIsoMotion     = PrefBool(@"isoMotion", YES);
    gSampleGrid    = PrefBool(@"debugSampleGrid", NO);
    gPerfLog       = PrefBool(@"debugPerf", YES);
    gCalibrate     = PrefBool(@"debugCalibrate", NO);
    gRefract       = PrefBool(@"refraction", YES) && PrefBool(@"Renderer.Enabled", YES) && !gBisectGlassOff;
    gRimColor      = ColorNamed(PrefString(@"rimColor", @"white"));
    gFillColor     = ColorNamed(PrefString(@"fillColor", @"white"));
    gGeneration++;
}

// MARK: - Diagnostics ---------------------------------------------------------

// 0.4.x wrote its dumps into Apple's Preferences directory and its renderer files into Apple's
// Accessibility directory, straight from the layout and touch paths. They go into one directory of
// ours now, and the writing happens on a serial background queue: those dumps are built from live
// view trees during layout, and a synchronous file write there cost frames.
static NSString *LGDiagnosticsDirectory(void) {
    static NSString *directory;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *preferred = @"/var/mobile/Library/Logs/IOS26CCStyle";
        [NSFileManager.defaultManager createDirectoryAtPath:preferred
                                withIntermediateDirectories:YES attributes:nil error:NULL];
        directory = [NSFileManager.defaultManager isWritableFileAtPath:preferred]
            ? preferred : @"/var/mobile/Library/Accessibility";   // 0.4.x location, for older sandboxes
    });
    return directory;
}

// Marker files are written by backboardd, which may have had to fall back to the old directory.
static BOOL LGDiagnosticsMarkerExists(NSString *name) {
    for (NSString *directory in @[LGDiagnosticsDirectory(), @"/var/mobile/Library/Accessibility"])
        if ([NSFileManager.defaultManager fileExistsAtPath:
                [directory stringByAppendingPathComponent:name]]) return YES;
    return NO;
}

static void LGWriteDiagnostic(NSString *name, NSString *text) {
    if (text.length == 0) return;
    text = [text copy];   // most dumps reuse one mutable buffer; snapshot it before leaving this thread
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.xenon.ios26ccstyle.diagnostics", DISPATCH_QUEUE_SERIAL);
    });
    NSString *path = [LGDiagnosticsDirectory() stringByAppendingPathComponent:name];
    dispatch_async(queue, ^{
        // An unbounded dump is worse than no dump: unreadable on the phone, pruned only once per version,
        // and the viewer trims it anyway. One rotation keeps the previous file for a before/after.
        NSFileManager *fm = NSFileManager.defaultManager;
        NSDictionary *attributes = [fm attributesOfItemAtPath:path error:nil];
        if ([attributes[NSFileSize] unsignedLongLongValue] > 512ULL * 1024ULL) {
            NSString *rotated = [path stringByAppendingString:@".1"];
            [fm removeItemAtPath:rotated error:nil];
            [fm moveItemAtPath:path toPath:rotated error:nil];
        }
        [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    });
}

// MARK: - Preference schema ---------------------------------------------------
// The look is a set of tuned numbers, and a phone that stored them once keeps them forever: a build that
// retunes the reference (0.4.18 … 0.4.22 did, several times) would only reach fresh installs. A stored
// schema makes the upgrade explicit — the look keys are rewritten once per schema, while every switch
// and behaviour setting stays exactly as the user had it.
static const int kPrefsSchema = 1;

// A migration may move a value the tweak itself put there. It must never touch a value a user chose, and
// "the stored number happens to equal a new default" is not evidence that it is untuned. So nothing is
// rewritten here: every look key of this build defaults to the same number as the previous build's
// (0.4.18 … 0.4.22 retuned the shader and the layout, not the preference defaults), which leaves no
// stale default to move and no reason to write at all.
//
// A future build that does change a default migrates that single key the only safe way: read it, compare
// it with the default it used to have, and rewrite it only when it still holds exactly that old default.
// Anything else is the user's look and is kept verbatim.
static void LGMigratePrefs(void) {
    CFStringRef domain = CFSTR("com.xenon.ios26ccstyle");
    int stored = 0;
    CFPropertyListRef v = CopyPref(@"prefsSchema");
    if (v) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &stored);
        CFRelease(v);
    }
    if (stored == kPrefsSchema) return;
    CFPreferencesSetAppValue(CFSTR("prefsSchema"), (__bridge CFPropertyListRef)@(kPrefsSchema), domain);
    CFPreferencesAppSynchronize(domain);
    LGWriteDiagnostic(@"ios26ccstyle-migrated.txt",
        [NSString stringWithFormat:@"look schema %d -> %d: stored look values were left exactly as they are\n"
                                   @"(no default changed between the two schemas), switches and behaviour\n"
                                   @"settings were never touched by a migration.\n", stored, kPrefsSchema]);
}

// MARK: - Calibration ----------------------------------------------------------
// "Does this match the reference?" used to mean a screenshot and a guess. With the calibration switch on,
// the Control Center window is drawn once into a small bitmap per page open, and the mean colour of a tile
// and of the page around it are written side by side: a build is then compared as numbers ("the tile is
// 6/255 darker than the page") instead of by feel.
static BOOL LGMeanOfRect(const unsigned char *pixels, size_t width, size_t height,
                         CGSize windowSize, CGRect rect, double out[3]) {
    if (!pixels || width == 0 || height == 0 || windowSize.width < 1.0 || windowSize.height < 1.0) return NO;
    double sx = (double)width / windowSize.width, sy = (double)height / windowSize.height;
    long x0 = (long)floor(rect.origin.x * sx), x1 = (long)ceil(CGRectGetMaxX(rect) * sx) - 1;
    long y0 = (long)floor(rect.origin.y * sy), y1 = (long)ceil(CGRectGetMaxY(rect) * sy) - 1;
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > (long)width - 1) x1 = (long)width - 1;
    if (y1 > (long)height - 1) y1 = (long)height - 1;
    if (x1 < x0 || y1 < y0) return NO;
    double sum[3] = { 0, 0, 0 };
    long count = 0;
    for (long y = y0; y <= y1; y++) {
        for (long x = x0; x <= x1; x++) {
            const unsigned char *p = pixels + ((size_t)y * width + (size_t)x) * 4;
            for (int c = 0; c < 3; c++) sum[c] += p[c];
            count++;
        }
    }
    if (!count) return NO;
    for (int c = 0; c < 3; c++) out[c] = sum[c] / (double)count;
    return YES;
}

static void LGCalibrate(UIView *v, CGFloat radius) {
    if (!gCalibrate || !v.window) return;
    static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last < 1.5) return;   // one sample per page open, not one per layout pass
    last = now;
    __weak UIView *weak = v;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *tile = weak;
        UIView *window = tile.window;
        if (!tile || !window) return;
        CGSize ws = window.bounds.size;
        if (ws.width < 10.0 || ws.height < 10.0) return;
        size_t width = 64;
        size_t height = (size_t)MAX(8.0, llround(64.0 * ws.height / ws.width));
        unsigned char *pixels = calloc(width * height * 4, 1);
        if (!pixels) return;
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, width * 4, space,
                                                    kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(space);
        if (!context) { free(pixels); return; }
        UIGraphicsPushContext(context);
        CGContextScaleCTM(context, (CGFloat)width / ws.width, (CGFloat)height / ws.height);
        [window drawViewHierarchyInRect:window.bounds afterScreenUpdates:NO];
        UIGraphicsPopContext();
        CGContextRelease(context);

        CGRect r = [tile convertRect:tile.bounds toView:window];
        r.origin.y = ws.height - CGRectGetMaxY(r);   // the bitmap context is bottom-up
        double tileMean[3] = { 0, 0, 0 }, pageMean[3] = { 0, 0, 0 };
        BOOL haveTile = LGMeanOfRect(pixels, width, height, ws, r, tileMean);
        BOOL havePage = LGMeanOfRect(pixels, width, height, ws, window.bounds, pageMean);
        free(pixels);
        if (!haveTile || !havePage) return;
        static NSMutableString *report;   // touched on the main queue only
        if (!report) report = [NSMutableString string];
        [report appendFormat:@"%s %.0fx%.0f r=%.1f tile=%d,%d,%d page=%d,%d,%d delta=%+d,%+d,%+d\n",
            class_getName(tile.class), r.size.width, r.size.height, radius,
            (int)lround(tileMean[0]), (int)lround(tileMean[1]), (int)lround(tileMean[2]),
            (int)lround(pageMean[0]), (int)lround(pageMean[1]), (int)lround(pageMean[2]),
            (int)lround(tileMean[0] - pageMean[0]), (int)lround(tileMean[1] - pageMean[1]),
            (int)lround(tileMean[2] - pageMean[2])];
        if (report.length > 60000) [report deleteCharactersInRange:NSMakeRange(0, 30000)];
        LGWriteDiagnostic(@"ios26ccstyle-calibrate.txt", report);
    });
}

// MARK: - Launch breadcrumb ----------------------------------------------------
// A constructor runs during dyld initialisation, before SpringBoard owns a UIApplication: one wrong
// call there kills the boot, leaves no stack behind and drops the device into safe mode, so there is
// nothing to read back afterwards unless the launch itself writes as it goes. Every constructor step
// appends one line here through POSIX open/write — no NSString formatting, no UIKit, nothing that can
// fail on its own — and the file is truncated at the start of each launch. The last line is therefore
// the step that boot died in; a boot that reaches "alive: 30 s" finished the whole launch path.
static NSString *const kLaunchLogName = @"ios26ccstyle-launch.txt";
static NSString *const kLaunchPreviousName = @"ios26ccstyle-launch-previous.txt";
static int gLaunchLogFD = -1;

static void LGLaunchStep(const char *step) {
    if (gLaunchLogFD < 0) return;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    char line[256];
    int n = snprintf(line, sizeof(line), "%ld.%03ld %d %s\n",
                     (long)tv.tv_sec, (long)(tv.tv_usec / 1000), (int)getpid(), step);
    if (n <= 0) return;
    size_t len = MIN((size_t)n, sizeof(line) - 1);   // snprintf may have truncated the line
    ssize_t ignored = write(gLaunchLogFD, line, len);
    (void)ignored;   // a breadcrumb that cannot be written must never take the launch down with it
}

// Called first in the constructor. The last launch is moved aside, not deleted: SpringBoard restarts
// after a crash and would otherwise truncate the only record of the launch that killed it. After a
// crash the current file holds the launch that is running now and the previous one holds the crashed.
static void LGLaunchBegin(void) {
    if (gLaunchLogFD >= 0) return;
    NSString *directory = LGDiagnosticsDirectory();
    NSString *path = [directory stringByAppendingPathComponent:kLaunchLogName];
    NSString *previous = [directory stringByAppendingPathComponent:kLaunchPreviousName];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:previous error:nil];
    [fm moveItemAtPath:path toPath:previous error:nil];   // nothing to rotate on the first launch
    gLaunchLogFD = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    LGLaunchStep("begin");
}

static void LGLaunchEnd(void) {
    if (gLaunchLogFD < 0) return;
    close(gLaunchLogFD);
    gLaunchLogFD = -1;
}

// MARK: - Frame-time counters -------------------------------------------------
// Every visible layer of this tweak runs inside SpringBoard's layout and scroll paths, so a change can
// cost frames without looking wrong. These counters are cheap (a clock read around the hot paths)
// and land in ios26ccstyle-perf.txt, so a slowdown is a number, not a feeling.

typedef struct { const char *name; uint64_t calls; double total, worst; } LGPerfSlot;
static LGPerfSlot gPerf[8];
static int gPerfUsed;

static double PerfNowMS(void) { return CACurrentMediaTime() * 1000.0; }

static void PerfAdd(const char *name, double ms) {
    if (!gPerfLog || ms < 0) return;
    for (int i = 0; i < gPerfUsed; i++) {
        if (strcmp(gPerf[i].name, name) != 0) continue;
        gPerf[i].calls++;
        gPerf[i].total += ms;
        if (ms > gPerf[i].worst) gPerf[i].worst = ms;
        return;
    }
    if (gPerfUsed >= 8) return;
    gPerf[gPerfUsed].name = name;
    gPerf[gPerfUsed].calls = 1;
    gPerf[gPerfUsed].total = ms;
    gPerf[gPerfUsed].worst = ms;
    gPerfUsed++;
}

static void PerfFlush(void) {
    static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    if (!gPerfLog || !gPerfUsed || now - last < 2.0) return;
    last = now;
    NSMutableString *o = [NSMutableString stringWithFormat:@"ios26ccstyle %s perf (ms)\n", XC_VERSION];
    for (int i = 0; i < gPerfUsed; i++) {
        [o appendFormat:@"%-16s calls=%llu avg=%.2f worst=%.2f\n", gPerf[i].name,
            (unsigned long long)gPerf[i].calls, gPerf[i].calls ? gPerf[i].total / (double)gPerf[i].calls : 0.0,
            gPerf[i].worst];
    }
    LGWriteDiagnostic(@"ios26ccstyle-perf.txt", o);
}

// MARK: - Accessibility -------------------------------------------------------
// The system settings that decide how much of this look a user can actually take: Reduce Motion
// (no springs), Reduce Transparency (opaque material, no glass), Increase Contrast (stronger edge).

// Reduce Motion lives in another process: asking costs an accessibility round trip. The layer, scroll
// and touch hooks ask on every animation and every event, so the answer is kept for half a second and
// thrown away when the setting changes (see the status-change observers below).
static BOOL gReduceMotion;
static CFTimeInterval gReduceMotionAt = -1.0;

static BOOL ReduceMotionOn(void) {
    CFTimeInterval now = CACurrentMediaTime();
    if (gReduceMotionAt < 0 || now - gReduceMotionAt > 0.5) {
        gReduceMotionAt = now;
        gReduceMotion = UIAccessibilityIsReduceMotionEnabled();
    }
    return gReduceMotion;
}

static BOOL ReduceTransparencyOn(void) { return UIAccessibilityIsReduceTransparencyEnabled(); }
static BOOL IncreaseContrastOn(void) { return UIAccessibilityDarkerSystemColorsEnabled(); }
static BOOL LowPowerOn(void) { return NSProcessInfo.processInfo.isLowPowerModeEnabled; }

// Motion: the preference, the isolation switch and Reduce Motion all have to agree.
static BOOL MotionAllowed(void) { return gEnabled && gMotion && gIsoMotion && !ReduceMotionOn(); }

// MARK: - Backdrop luminance --------------------------------------------------
// The reference keeps tiles translucent, so how much white a tile needs under its dark label depends
// on what is behind it. The window under Control Center is rendered once into an 8x8 grid (cheap and
// capped), then read per tile. 0.5 when it cannot be read, which is what we used before.

static CGFloat gBackLum[8][8];
static BOOL gBackLumValid;
static CFTimeInterval gBackLumAt = -100.0;

static UIWindow *WindowBelow(UIWindow *top) {
    UIWindow *best = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w == top || w.hidden || w.alpha < 0.01) continue;
        if (w.windowLevel >= top.windowLevel) continue;
        if (!best || w.windowLevel > best.windowLevel) best = w;
    }
    return best;
}

static void CaptureBackdropLuminance(UIWindow *cc) {
    if (!cc) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - gBackLumAt < 1.0) return;   // once per open is enough, and it is not free
    gBackLumAt = now;
    gBackLumValid = NO;
    @try {
        UIWindow *below = WindowBelow(cc);
        if (!below || below.bounds.size.width < 1) return;
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
        fmt.scale = 1.0;
        fmt.opaque = YES;
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(8, 8) format:fmt];
        UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *c) {
            [below drawViewHierarchyInRect:CGRectMake(0, 0, 8, 8) afterScreenUpdates:NO];
        }];
        CGImageRef cg = img.CGImage;
        if (!cg) return;
        uint8_t px[8 * 8 * 4] = { 0 };
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(px, 8, 8, 8, 8 * 4, space, kCGImageAlphaNoneSkipLast);
        CGColorSpaceRelease(space);
        if (!ctx) return;
        CGContextDrawImage(ctx, CGRectMake(0, 0, 8, 8), cg);
        CGContextRelease(ctx);
        for (int y = 0; y < 8; y++) {
            for (int x = 0; x < 8; x++) {
                const uint8_t *p = px + (y * 8 + x) * 4;
                gBackLum[y][x] = (0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2]) / 255.0;
            }
        }
        // A snapshot of a backdrop / blur layer comes back black: those layers do not draw into a
        // bitmap context. An all-zero grid is therefore "could not measure", not "the wallpaper is
        // black" - trusting it picked the dark tint and the heavy edge on every tile, which is what
        // makes the panel look like plastic. Mark it unmeasured and let the neutral value stand.
        CGFloat maxLum = 0.0;
        for (int y = 0; y < 8; y++) for (int x = 0; x < 8; x++) maxLum = MAX(maxLum, gBackLum[y][x]);
        gBackLumValid = maxLum > 0.02;
    } @catch (__unused NSException *e) { gBackLumValid = NO; }
}

static CGFloat BackdropLuminanceFor(UIView *v) {
    if (!gBackLumValid || !v.window) return 0.5;
    CGSize ws = v.window.bounds.size;
    if (ws.width < 1 || ws.height < 1) return 0.5;
    CGRect r = [v convertRect:v.bounds toView:v.window];
    int x0 = (int)MAX(0.0, MIN(7.0, (r.origin.x / ws.width) * 8.0));
    int y0 = (int)MAX(0.0, MIN(7.0, (r.origin.y / ws.height) * 8.0));
    int x1 = (int)MAX(0.0, MIN(7.0, (CGRectGetMaxX(r) / ws.width) * 8.0));
    int y1 = (int)MAX(0.0, MIN(7.0, (CGRectGetMaxY(r) / ws.height) * 8.0));
    CGFloat sum = 0;
    int n = 0;
    for (int y = y0; y <= y1; y++) for (int x = x0; x <= x1; x++) { sum += gBackLum[y][x]; n++; }
    return n ? sum / (CGFloat)n : 0.5;
}

// MARK: - Styling -------------------------------------------------------------

typedef NS_ENUM(NSInteger, CCKind) {
    CCKindModuleFill,   // CCUIContentModuleBackgroundView – owns the glass fill
    CCKindModule,       // module cards / control templates (pills, tiles)
    CCKindContainer,    // module content container; also decorates expanded-menu views inside it
    CCKindRound,        // circular buttons (+, power, accessories)
    CCKindSlider,       // brightness / volume sliders
};

static const void *kSheenKey  = &kSheenKey;   // top sheen
static const void *kHotTLKey  = &kHotTLKey;   // corner highlight, top-left
static const void *kHotBRKey  = &kHotBRKey;   // corner highlight, bottom-right
static const void *kBlurKey   = &kBlurKey;    // optional extra blur view
static const void *kSigKey    = &kSigKey;
static const void *kStreakKey  = &kStreakKey;  // diagonal reflection band
static const void *kShadeKey   = &kShadeKey;   // top-lit sphere shading (circles)
static const void *kStyledKey = &kStyledKey; // set on views styled through a class hook
static const void *kMenuKey   = &kMenuKey;   // set on views decorated by the menu walk
static const void *kLastRKey  = &kLastRKey;  // corner radius we applied last
static const void *kSysRKey   = &kSysRKey;   // corner radius the system had set
static const void *kSysMasksKey = &kSysMasksKey;   // masksToBounds the system had
static const void *kSysCurveKey = &kSysCurveKey;   // cornerCurve the system had
static const void *kSysBgKey    = &kSysBgKey;      // backgroundColor the system had
static const void *kHookBusyKey = &kHookBusyKey;   // this view is already inside a style hook
static const void *kKindKey     = &kKindKey;       // the CCKind this view was styled as
static const void *kOnFillKey   = &kOnFillKey;     // on a system on-fill: its stock backgroundColor
static const void *kSynthFillKey = &kSynthFillKey; // on a tile: our own fill view
static NSHashTable<UIView *> *gTracked;       // weak; used to restyle after a prefs change

static BOOL KindEnabled(CCKind kind) {
    switch (kind) {
        case CCKindModuleFill:
        case CCKindModule:
        case CCKindContainer: return gStyleModules;
        case CCKindRound:  return gStyleButtons;
        case CCKindSlider: return gStyleSliders;
    }
    return YES;
}

// A 2 x 2 tile. The iOS 27 reference rounds it about 22 pt, and 5/32 of the side is exactly a corner step of
// the glass shader, so the mask, the rim and the glass all trace one shape.
static BOOL IsBigSquare(CGSize s) {
    return s.width >= 100.0 && s.height >= 100.0 && s.width < 200.0 && fabs(s.width - s.height) < 12.0;
}
static CGFloat BigTileRadius(CGSize s) { return MIN(MIN(s.width, s.height) * 5.0 / 32.0, gMaxRadiusBig); }

static CGFloat TargetRadius(CCKind kind, CGSize size) {
    CGFloat half = MIN(size.width, size.height) / 2.0;
    switch (kind) {
        case CCKindRound:  return half;
        case CCKindSlider: return gSliderCapsule ? half : MIN(half, gMaxRadius);
        default: {
            return IsBigSquare(size) ? BigTileRadius(size) : MIN(half, gMaxRadius);
        }
    }
}

// Full circles and capsules take a true circular curve, everything else follows the setting.
static CALayerCornerCurve GlassCurve(CGSize size, CGFloat radius) {
    BOOL fullRound = radius >= MIN(size.width, size.height) / 2.0 - 1.5;
    return gContinuous && !fullRound ? kCACornerCurveContinuous : kCACornerCurveCircular;
}

static const void *kEdgesKey = &kEdgesKey;   // one 9-slice image: rim, bevel, dark outline, inner glow

static void HideDecor(UIView *v) {
    const void *keys[] = { kEdgesKey, kSheenKey, kHotTLKey, kHotBRKey, kStreakKey, kShadeKey };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        CALayer *l = objc_getAssociatedObject(v, keys[i]);
        if (l && !l.hidden) l.hidden = YES;
    }
    UIView *blur = objc_getAssociatedObject(v, kBlurKey);
    blur.hidden = YES;
}

static CAGradientLayer *EnsureGradient(UIView *v, const void *key, NSString *name,
                                       CGFloat z, BOOL radial, BOOL want) {
    CAGradientLayer *l = objc_getAssociatedObject(v, key);
    if (want && !l) {
        l = [CAGradientLayer layer];
        l.name = name;
        l.zPosition = z;
        if (radial) l.type = kCAGradientLayerRadial;
        objc_setAssociatedObject(v, key, l, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (l && l.hidden == want) l.hidden = !want;
    if (want && l.superlayer != v.layer) [v.layer addSublayer:l];
    return l;
}

// System appearance of the view (Control Center follows light/dark mode).
// Control Center is dark glass in both appearances, as on stock iOS. Following the system turned the
// tiles and list cards solid white, with white icons on them, whenever Dark Mode was off.
static BOOL IsDarkUI(UIView *v) {
    (void)v;
    return YES;
}

// --- Rim ----------------------------------------------------------------------
// Every ring of the edge is a gradient masked by a plain layer border that carries the tile's own corner
// radius and curve, so the rim can never trace a different corner than the tile. Measured on full-size iOS 27
// screenshots, on a black and on a grey page:
//  - a 0.7 pt highlight at the very top and bottom, about +85 of 255 over the tile, with a faint 2 pt glow
//    inside it (drawn with normal blending: plusL had no effect on the phone),
//  - it falls off round the corner as about sin^3.5 of the angle, and the straight sides have none,
//  - the sides have a thin dark edge instead, falling off the same way towards the top and bottom.
// The masked-border technique follows dylv's Liquid (Gl)ass (CC BY-NC 4.0), written anew here.
enum { RimInner, RimDark, RimSpec, RimCount };

// Gradient stops for a falloff that follows the corner: full at the ends, 0.6 at 60 degrees, 0.1 at 30,
// nothing from where the straight run starts. `f` is the corner's share of the gradient's length.
static NSArray *RimStops(CGFloat f) {
    f = MAX(0.02, MIN(0.499, f));
    return @[@0.0, @(f * 0.134), @(f * 0.5), @(f), @(1.0 - f), @(1.0 - f * 0.5), @(1.0 - f * 0.134), @1.0];
}

static NSArray *RimColors(CGFloat first, CGFloat last, UIColor *color) {
    static const CGFloat fall[] = { 1.0, 0.6, 0.1, 0.0, 0.0, 0.1, 0.6, 1.0 };
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:8];
    for (int i = 0; i < 8; i++)
        [out addObject:(id)[color colorWithAlphaComponent:MAX(0.0, MIN(1.0, fall[i] * (i < 4 ? first : last)))].CGColor];
    return out;
}

static void LayoutRim(CALayer *edges, CALayer *host, CGSize size, CGFloat radius) {
    CGFloat shortSide = MIN(size.width, size.height);
    if (edges.sublayers.count != RimCount || shortSide <= 0) return;
    radius = MIN(radius, shortSide / 2.0);
    CALayerCornerCurve curve = radius >= shortSide / 2.0 - 1.5 ? kCACornerCurveCircular : host.cornerCurve;
    // "Specular length": at its default the highlight ends exactly where the corner does
    CGFloat run = radius * (0.5 + 2.5 * gSpecLen);
    for (int i = 0; i < RimCount; i++) {
        CAGradientLayer *ring = (CAGradientLayer *)edges.sublayers[i];
        ring.frame = CGRectMake(0, 0, size.width, size.height);
        CALayer *mask = ring.mask;
        mask.frame = ring.bounds;
        mask.cornerRadius = radius;
        mask.cornerCurve = curve;
        mask.maskedCorners = host.maskedCorners;
        mask.borderWidth = i == RimInner ? 2.0 : i == RimDark ? 0.5 : gRimWidth;
        ring.locations = RimStops(i == RimDark ? radius / size.width : run / size.height);
    }
}

static void StyleRim(CALayer *edges, BOOL contrast) {
    if (edges.sublayers.count != RimCount) {
        for (int i = 0; i < RimCount; i++) {
            CAGradientLayer *ring = [CAGradientLayer layer];
            CALayer *mask = [CALayer layer];
            mask.borderColor = UIColor.whiteColor.CGColor;
            ring.mask = mask;
            [edges addSublayer:ring];
        }
    }
    CAGradientLayer *inner = (CAGradientLayer *)edges.sublayers[RimInner];
    CAGradientLayer *dark  = (CAGradientLayer *)edges.sublayers[RimDark];
    CAGradientLayer *spec  = (CAGradientLayer *)edges.sublayers[RimSpec];

    CGFloat k = gRim / 0.45 * (contrast ? 1.35 : 1.0);   // 1 = the reference
    BOOL diagonal = gSpecStyle == 0;                     // iOS 26: lit from the top left

    CGPoint top = diagonal ? CGPointMake(0.0, 0.0) : CGPointMake(0.5, 0.0);
    CGPoint bottom = diagonal ? CGPointMake(1.0, 1.0) : CGPointMake(0.5, 1.0);
    for (CAGradientLayer *light in @[ inner, spec ]) {
        light.startPoint = top;
        light.endPoint = bottom;
    }
    spec.colors = RimColors(0.75 * k, 0.65 * k, gRimColor);
    spec.hidden = gRim <= 0.001;
    CGFloat glow = 0.11 * k + 0.05 * gInner / 0.15;
    inner.colors = RimColors(glow, glow, gRimColor);
    inner.hidden = glow <= 0.001;

    dark.startPoint = CGPointMake(0.0, 0.5);
    dark.endPoint = CGPointMake(1.0, 0.5);
    CGFloat side = 0.4 * gEdgeDark / 0.30 * (contrast ? 1.4 : 1.0);
    dark.colors = RimColors(side, side, UIColor.blackColor);
    dark.hidden = gEdgeDark <= 0.001;
}

// Liquid-glass decoration, modelled on the iOS 26 reference and the iOS 27 refinements
// ("darkened edge" + "brighter specular highlights"). Cheap by construction: one image
// layer for all edge work plus a few unmasked gradient layers (the view itself already
// clips to its rounded shape).
// Nested views of one shape (container, button module, menu wrapper) must not each draw a rim:
// that is the double edge. Only the outermost one keeps its decoration.
static BOOL SameShapeAncestorDecorated(UIView *v, CGRect b) {
    UIView *a = v.superview;
    for (int i = 0; a && i < 5; i++, a = a.superview) {
        CALayer *e = objc_getAssociatedObject(a, kEdgesKey);
        if (!e || e.hidden || e.superlayer != a.layer) continue;
        CGRect r = [v convertRect:b toView:a];
        CGSize as = a.bounds.size;
        if (fabs(r.size.width - as.width) <= 16.0 && fabs(r.size.height - as.height) <= 16.0 &&
            fabs(r.origin.x) <= 16.0 && fabs(r.origin.y) <= 16.0) return YES;
    }
    return NO;
}

// A slider, or a tile that carries a glass of its own, draws its own rim whatever sits above it.
static BOOL OwnsItsLook(UIView *v);
static BOOL MenuCardActiveIn(UIView *v);

// While a list card is up, the stock panel it sits in (the module's wrapper, its tile glass, its rim and shadow,
// and the container one level above) draws nothing of its own: the card is the only shape. The panel is
// written down when the card opens and forgotten when it closes.
static NSHashTable<UIView *> *gMenuPanels;   // weak
static BOOL MenuPanelClaims(UIView *v) {
    for (UIView *p in gMenuPanels.allObjects) {
        if (!p.window) continue;
        if (v == p) return YES;
        if ([v isDescendantOfView:p]) {
            for (UIView *a = v; a && a != p; a = a.superview) {
                NSString *n = NSStringFromClass(object_getClass(a));
                if ([n isEqualToString:@"XCMenuCardView"]) return NO;
            }
            return YES;
        }
        UIView *up = p.superview;
        if (up && (v == up || v == up.superview)) return YES;
    }
    return NO;
}

static void ApplyDecor(UIView *v, CGRect b, CGFloat radius) {
    if (![NSStringFromClass(v.class) isEqualToString:@"XCMenuCardView"] && (MenuCardActiveIn(v) || MenuPanelClaims(v))) { HideDecor(v); return; }   // the stock card's outline: the list card has its own
    if (!OwnsItsLook(v) && SameShapeAncestorDecorated(v, b)) { HideDecor(v); return; }
    if (IsBigSquare(b.size) && ![NSStringFromClass(v.class) isEqualToString:@"XCMenuCardView"]) radius = BigTileRadius(b.size);
    BOOL dark = IsDarkUI(v);
    CGFloat shortSide = MIN(b.size.width, b.size.height);
    BOOL circle = fabs(b.size.width - b.size.height) < 2.0 && radius >= shortSide / 2.0 - 0.5;
    CGFloat rs = gReflect * 2.0;                 // 0…2, 1 = neutral

    // Low Power: the sheen, the corner glints and the diagonal streak are each a layer for decoration
    // only, so they are the first thing to drop.
    BOOL lowPower = LowPowerOn();
    BOOL wantEdges  = gRim > 0.001 || gEdgeDark > 0.001 || gInner > 0.02;
    BOOL wantSheen  = !lowPower && gSheen > 0.001 && gReflect > 0.001;
    BOOL wantHot    = !lowPower && gHot > 0.001 && gReflect > 0.001;
    BOOL wantStreak = !lowPower && gHot > 0.001 && gReflect > 0.001;
    BOOL wantShade  = circle && !lowPower && gSheen > 0.001;

    // Increase Contrast: the rim, the sheen and the darkened edge are low-contrast by design, so on this
    // setting the same look is redrawn with its edges pushed up, which keeps the tile boundary visible.
    BOOL contrast = IncreaseContrastOn();
    if (contrast) wantEdges = YES;

    CALayer *edges = objc_getAssociatedObject(v, kEdgesKey);
    if (wantEdges && !edges) {
        edges = [CALayer layer];
        edges.name = @"IOS26CCEdges";
        edges.zPosition = 1000;
        objc_setAssociatedObject(v, kEdgesKey, edges, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (edges && edges.hidden == wantEdges) edges.hidden = !wantEdges;
    if (wantEdges && edges.superlayer != v.layer) [v.layer addSublayer:edges];

    CAGradientLayer *hotTL  = EnsureGradient(v, kHotTLKey,  @"IOS26CCHotTL",  910, YES, wantHot);
    CAGradientLayer *hotBR  = EnsureGradient(v, kHotBRKey,  @"IOS26CCHotBR",  910, YES, wantHot);
    CAGradientLayer *streak = EnsureGradient(v, kStreakKey, @"IOS26CCStreak", 905, NO,  wantStreak);
    CAGradientLayer *sheen  = EnsureGradient(v, kSheenKey,  @"IOS26CCSheen",  900, NO,  wantSheen);
    CAGradientLayer *shade  = EnsureGradient(v, kShadeKey,  @"IOS26CCShade",  880, NO,  wantShade);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    // geometry: frames only (cheap, runs every layout)
    CALayer *all[] = { edges, hotTL, hotBR, streak, sheen, shade };
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); i++) {
        CALayer *l = all[i];
        if (l && !l.hidden && !CGRectEqualToRect(l.frame, b)) l.frame = b;
    }

    // style: only when a setting, the appearance or the corner shape changed
    NSString *sig = [NSString stringWithFormat:@"%lu|%d|%d|%.1f|%d|%d|%d",
                     (unsigned long)gGeneration, dark, circle, radius, contrast,
                     b.size.width > b.size.height * 1.5 || b.size.height > b.size.width * 1.5, lowPower];
    if (![objc_getAssociatedObject(v, kSigKey) isEqualToString:sig]) {
        objc_setAssociatedObject(v, kSigKey, sig, OBJC_ASSOCIATION_COPY_NONATOMIC);

        if (wantEdges)
            StyleRim(edges, contrast);

        if (wantShade) {
            shade.startPoint = CGPointMake(0.5, 0.0);
            shade.endPoint = CGPointMake(0.5, 1.0);
            shade.locations = @[@0.0, @0.45, @1.0];
            shade.colors = @[
                (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
                (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
                (__bridge id)[UIColor colorWithWhite:0.0 alpha:(dark ? 0.20 : 0.09) * (contrast ? 1.5 : 1.0)].CGColor,
            ];
        }
        if (wantSheen) {
            CGFloat a = MIN(0.3, gSheen * rs * (dark ? 0.8 : 1.3) * (contrast ? 1.6 : 1.0));
            sheen.startPoint = CGPointMake(0.5, 0.0);
            sheen.endPoint = CGPointMake(0.5, 1.0);
            sheen.locations = @[@0.0, @0.45, @1.0];
            sheen.colors = @[
                (__bridge id)[UIColor colorWithWhite:1.0 alpha:a].CGColor,
                (__bridge id)[UIColor colorWithWhite:1.0 alpha:a * 0.25].CGColor,
                (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            ];
        }
        if (wantStreak) {
            CGFloat a = MIN(0.30, (dark ? 0.05 : 0.14) * rs * (contrast ? 1.4 : 1.0));
            CGColorRef clear = [UIColor colorWithWhite:1.0 alpha:0.0].CGColor;
            streak.startPoint = CGPointMake(0.0, 0.0);
            streak.endPoint = CGPointMake(1.0, 1.0);
            streak.locations = @[@0.0, @0.06, @0.16, @0.30, @1.0];
            streak.colors = @[(__bridge id)clear, (__bridge id)clear,
                              (__bridge id)[UIColor colorWithWhite:1.0 alpha:a].CGColor,
                              (__bridge id)clear, (__bridge id)clear];
        }
        if (wantHot) {
            CGFloat a = MIN(0.7, gHot * (dark ? 1.8 : 2.5) * rs * (circle ? 1.7 : 1.0) * (contrast ? 1.3 : 1.0));
            NSArray *cols = @[(__bridge id)[UIColor colorWithWhite:1.0 alpha:a].CGColor,
                              (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
            hotTL.locations = @[@0.0, @1.0];
            hotTL.colors = cols;
            hotTL.startPoint = CGPointMake(0.06, 0.04);
            hotTL.endPoint = CGPointMake(0.62, 0.70);
            hotBR.locations = @[@0.0, @1.0];
            hotBR.colors = cols;
            hotBR.startPoint = CGPointMake(0.94, 0.96);
            hotBR.endPoint = CGPointMake(0.38, 0.30);
        }
    }

    if (wantEdges) LayoutRim(edges, v.layer, b.size, radius);
    [CATransaction commit];
}

// Optional extra backdrop blur behind the module fill (experimental, off by default).
static void ApplyExtraBlur(UIView *v, CGRect b) {
    UIVisualEffectView *blur = objc_getAssociatedObject(v, kBlurKey);
    if (!gExtraBlur || !gIsoBlur || ReduceTransparencyOn()) {
        blur.hidden = YES;
        return;
    }
    if (!blur) {
        blur = [[UIVisualEffectView alloc] initWithEffect:
                [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
        blur.userInteractionEnabled = NO;
        objc_setAssociatedObject(v, kBlurKey, blur, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    blur.hidden = NO;
    if (blur.superview != v) [v insertSubview:blur atIndex:0];
    if (!CGRectEqualToRect(blur.frame, b)) blur.frame = b;
}

// MARK: - Material clarity (iOS 27-style Clear ↔ Tinted) ----------------------

// Dims the system blur material behind a view so the wallpaper shows through.
static const void *kGlassKey = &kGlassKey;   // on the MTMaterialView: its XCGlassView
static const void *kPageHidKey = &kPageHidKey;     // on a page-sized material we hid (no glass for it)
static const void *kOwnGlassKey = &kOwnGlassKey;   // on a tile / slider with no material of its own: our glass
static const void *kTrackClearKey = &kTrackClearKey; // on a slider's dark track view: the colour we cleared
static void SetMaterialAlpha(UIView *root, int depth, CGFloat alpha) {
    if (depth > 3) return;
    for (UIView *s in root.subviews) {
        if ([NSStringFromClass(s.class) containsString:@"MaterialView"]) {
            if (fabs(s.alpha - alpha) > 0.001) s.alpha = alpha;
            continue;
        }
        SetMaterialAlpha(s, depth + 1, alpha);
    }
}

// MARK: - Expanded menus ------------------------------------------------------

// The expanded volume slider is just the pill; the wide MRUVolumeView around it must stay bare.
static BOOL IsVolumeHost(UIView *v) {
    NSString *n = NSStringFromClass(v.class);
    return [n hasPrefix:@"MRU"] && [n containsString:@"Volume"];
}

static void ApplyMenuDecor(UIView *v) {
    if (!v.window) return;
    if (IsVolumeHost(v)) { if (objc_getAssociatedObject(v, kMenuKey)) HideDecor(v); return; }
    if ([NSStringFromClass(v.class) hasPrefix:@"XC"]) return;   // our own glass / fill views never get a rim
    CALayer *layer = v.layer;
    CGRect b = v.bounds;
    // Only views the system already rounds AND clips: the glass layers stay inside the shape.
    BOOL candidate = layer.masksToBounds && layer.cornerRadius >= 10.0 &&
                     b.size.width >= 36.0 && b.size.height >= 36.0 && !v.hidden && v.alpha > 0.01;
    BOOL flagged = objc_getAssociatedObject(v, kMenuKey) != nil;

    if (!gEnabled || !gStyleMenus || !candidate) {
        if (flagged) HideDecor(v);
        return;
    }
    objc_setAssociatedObject(v, kMenuKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ApplyDecor(v, b, MIN(layer.cornerRadius, MIN(b.size.width, b.size.height) / 2.0));

    if (!gTracked) gTracked = [NSHashTable weakObjectsHashTable];
    [gTracked addObject:v];
}

static void WalkMenus(UIView *root, int depth, int *budget) {
    if (depth > 10) return;
    for (UIView *s in root.subviews) {
        if (*budget <= 0) return;
        (*budget)--;
        if (IsVolumeHost(s)) { ApplyMenuDecor(s); continue; }
        if (!objc_getAssociatedObject(s, kStyledKey)) ApplyMenuDecor(s);
        WalkMenus(s, depth + 1, budget);
    }
}

static void DecorateMenus(UIView *container) {
    int budget = 250;
    WalkMenus(container, 0, &budget);
}

// MARK: - Control Center background blur -------------------------------------

// The full-screen blur/dim behind the whole Control Center is a separate view from
// the module materials. Find large material/backdrop-like views in the window and
// scale their alpha with the "bgBlur" slider (1 = stock).
// The wallpaper blur is a CAFilter (gaussianBlur) inside the full-screen MTMaterialView's
// layer tree. Scale its radius with the slider (1 = stock, 0 = sharp wallpaper).
// The wallpaper blur of the Control Center is the full-screen MTMaterialView. Editing the
// radius of its own filters has no effect (the material re-applies its recipe), so with the
// slider below "stock" that view is hidden and a plain CABackdropLayer with a stock
// gaussianBlur filter takes its place. Its alpha follows the hidden material, so the
// open/close fade stays as the system drives it.
static const void *kBlurViewKey = &kBlurViewKey;   // on the MTMaterialView: its XCBlurView

@interface XCBlurView : UIView
- (void)updateRadius:(CGFloat)radius dark:(BOOL)dark;
@end

@implementation XCBlurView {
    CGFloat _radius;
    BOOL _set;
}
+ (Class)layerClass { return NSClassFromString(@"CABackdropLayer") ?: [CALayer class]; }
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    if (self) { self.userInteractionEnabled = NO; self.opaque = NO; }
    return self;
}
- (void)updateRadius:(CGFloat)radius dark:(BOOL)dark {
    CALayer *layer = self.layer;
    Class backdrop = NSClassFromString(@"CABackdropLayer");
    Class filterCls = NSClassFromString(@"CAFilter");
    if (!backdrop || !filterCls || ![layer isKindOfClass:backdrop]) return;
    if (_set && fabs(radius - _radius) < 0.3) return;
    _set = YES; _radius = radius;
    @try {
        [layer setValue:@NO forKey:@"layerUsesCoreImageFilters"];
        [layer setValue:@0.25 forKey:@"scale"];
        [layer setValue:@YES forKey:@"ignoresScreenClip"];
        [layer setValue:[NSString stringWithFormat:@"xenon.bgblur.%p", self] forKey:@"groupName"];
        id f = ((id (*)(Class, SEL, NSString *))objc_msgSend)(filterCls, NSSelectorFromString(@"filterWithType:"), @"gaussianBlur");
        [f setValue:@(radius) forKey:@"inputRadius"];
        [f setValue:@YES forKey:@"inputNormalizeEdges"];
        layer.filters = @[f];
    } @catch (__unused NSException *e) {}
    // stock material also dims slightly
    CGFloat dim = 0.22 * MIN(1.0, radius / 30.0);
    self.backgroundColor = dark ? [UIColor colorWithWhite:0.0 alpha:dim] : [UIColor colorWithWhite:1.0 alpha:dim * 0.6];
}
@end

static void RemoveBgBlur(UIView *mat) {
    XCBlurView *b = objc_getAssociatedObject(mat, kBlurViewKey);
    if (!b) return;
    [b removeFromSuperview];
    objc_setAssociatedObject(mat, kBlurViewKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    mat.hidden = NO;
}

// The page behind Control Center is dimmed hard on the reference: a white screen comes out at 88/255 and a
// black one at 12/255 (about 0.29 x the screen + 12), which is also what keeps bright widgets from
// washing the tiles out. A black layer and a faint white one on top of the backdrop make that.
// The Control Center fades its backdrop with the material's `weighting`, not only its alpha. Our dim followed
// the alpha alone: it stayed, dark and still, after everything else was gone, until the window was hidden.
static const void *kWeightKey = &kWeightKey;
static CGFloat BackdropShown(UIView *mat) {
    NSNumber *w = objc_getAssociatedObject(mat, kWeightKey);
    return mat.alpha * (w ? MAX(0.0, MIN(1.0, w.doubleValue)) : 1.0);
}

static const void *kDimKey = &kDimKey;   // on the MTMaterialView: our dim view

// On a fast swipe away the backdrop is gone before the tiles are, and glass over the sharp, bright home
// screen blows out. The glass therefore fades with the backdrop.
static double gBackdropLevel = 1.0;
static void FadeGlassWithBackdrop(UIView *mat);

static void RemoveBgDim(UIView *mat) {
    UIView *d = objc_getAssociatedObject(mat, kDimKey);
    if (!d) return;
    [d removeFromSuperview];
    objc_setAssociatedObject(mat, kDimKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void ApplyBgDim(UIView *s) {
    UIView *parent = s.superview;
    if (!gEnabled || gBgDim < 0.01 || !parent || !IsDarkUI(s)) { RemoveBgDim(s); return; }
    UIView *d = objc_getAssociatedObject(s, kDimKey);
    if (!d) {
        d = [[UIView alloc] initWithFrame:s.frame];
        d.userInteractionEnabled = NO;
        UIView *w = [[UIView alloc] initWithFrame:d.bounds];
        w.userInteractionEnabled = NO;
        w.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        w.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
        [d addSubview:w];
        objc_setAssociatedObject(s, kDimKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    d.backgroundColor = [UIColor colorWithWhite:0.0 alpha:gBgDim];
    UIView *anchor = objc_getAssociatedObject(s, kBlurViewKey) ?: s;
    NSArray *sib = parent.subviews;
    NSUInteger ai = [sib indexOfObject:anchor], di = [sib indexOfObject:d];
    if (d.superview != parent || di == NSNotFound || ai == NSNotFound || di != ai + 1) [parent insertSubview:d aboveSubview:anchor];
    if (!CGRectEqualToRect(d.frame, s.frame)) d.frame = s.frame;
    if (fabs(d.alpha - BackdropShown(s)) > 0.001) d.alpha = BackdropShown(s);
}

static void ScaleBackdrop(UIView *s) {
    ApplyBgDim(s);
    XCBlurView *b = objc_getAssociatedObject(s, kBlurViewKey);
    UIView *parent = s.superview;
    if (!gEnabled || gBgBlur >= 0.999 || !parent) { RemoveBgBlur(s); return; }
    if (!b) {
        b = [[XCBlurView alloc] initWithFrame:s.frame];
        objc_setAssociatedObject(s, kBlurViewKey, b, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (b.superview != parent) [parent insertSubview:b aboveSubview:s];
    if (!CGRectEqualToRect(b.frame, s.frame)) b.frame = s.frame;
    if (fabs(b.alpha - BackdropShown(s)) > 0.001) b.alpha = BackdropShown(s);
    [b updateRadius:30.0 * gBgBlur dark:IsDarkUI(s)];
    if (!s.hidden) s.hidden = YES;
}

static void (*orig_setAlpha)(UIView *, SEL, CGFloat);
static void hook_setAlpha(UIView *self, SEL _cmd, CGFloat a) {
    orig_setAlpha(self, _cmd, a);
    XCBlurView *b = objc_getAssociatedObject(self, kBlurViewKey);
    if (b) b.alpha = BackdropShown(self);
    UIView *d = objc_getAssociatedObject(self, kDimKey);
    if (d) d.alpha = BackdropShown(self);
    if (b || d) FadeGlassWithBackdrop(self);
}

static void (*orig_setWeighting)(UIView *, SEL, CGFloat);
static void hook_setWeighting(UIView *self, SEL _cmd, CGFloat w) {
    orig_setWeighting(self, _cmd, w);
    objc_setAssociatedObject(self, kWeightKey, @(w), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    XCBlurView *b = objc_getAssociatedObject(self, kBlurViewKey);
    if (b) b.alpha = BackdropShown(self);
    UIView *d = objc_getAssociatedObject(self, kDimKey);
    if (d) d.alpha = BackdropShown(self);
    if (b || d) FadeGlassWithBackdrop(self);
}


static BOOL IsBgCandidate(UIView *s, UIWindow *w) {
    CGSize ws = w.bounds.size;
    if (s.bounds.size.width < ws.width * 0.9 || s.bounds.size.height < ws.height * 0.9) return NO;
    NSString *n = NSStringFromClass(s.class);
    if ([n hasPrefix:@"CCUI"] || [n containsString:@"IconList"] || [n containsString:@"ScrollView"]) return NO;
    if ([n containsString:@"Material"] || [n containsString:@"Backdrop"] || [n containsString:@"Blur"] ||
        [n containsString:@"Background"] || [n isEqualToString:@"UIVisualEffectView"]) return YES;
    return [NSStringFromClass(s.layer.class) containsString:@"Backdrop"];
}

// Only near-full-screen views can be (or contain) the backdrop, so small subtrees
// (modules, icons) are never entered and the walk stays cheap.
static void WalkBg(UIView *root, UIWindow *w, int depth, int *budget, NSMutableString *dump) {
    if (depth > 10 || *budget <= 0) return;
    CGSize ws = w.bounds.size;
    for (UIView *s in root.subviews) {
        if ((*budget)-- <= 0) return;
        BOOL big = s.bounds.size.width >= ws.width * 0.9 && s.bounds.size.height >= ws.height * 0.9;
        if (dump) {
            [dump appendFormat:@"%*s%@ [layer %@] %@ a=%.2f hidden=%d subviews=%lu%@\n", depth * 2, "",
             NSStringFromClass(s.class), NSStringFromClass(s.layer.class), NSStringFromCGRect(s.frame),
             s.alpha, s.hidden, (unsigned long)s.subviews.count, big ? @"" : @" (not entered)"];
        }
        if (!big) continue;
        if (IsBgCandidate(s, w)) {
            static Class mt; static dispatch_once_t o; dispatch_once(&o, ^{ mt = NSClassFromString(@"MTMaterialView"); });
            if (mt && s.class == mt) ScaleBackdrop(s);
            continue;
        }
        WalkBg(s, w, depth + 1, budget, dump);
    }
}

static void ApplyBackground(UIView *v) {
    UIWindow *w = v.window;
    if (!w || w.hidden || w.alpha < 0.01) return;   // nothing visible, nothing to blur
    static CFTimeInterval last = 0;
    static NSUInteger lastGen = (NSUInteger)-1, dumpGen = (NSUInteger)-1;
    CFTimeInterval now = CACurrentMediaTime();
    if (lastGen == gGeneration && now - last < 0.25) return;
    last = now; lastGen = gGeneration;

    NSMutableString *dump = nil;
    if (gDebugDump && dumpGen != gGeneration) {
        dumpGen = gGeneration;
        dump = [NSMutableString stringWithFormat:@"window %@ %@\n", NSStringFromClass(w.class),
                NSStringFromCGRect(w.bounds)];
    }
    int budget = 1500;
    double t0 = PerfNowMS();
    WalkBg(w, w, 0, &budget, dump);
    PerfAdd("background", PerfNowMS() - t0);
    if (dump) LGWriteDiagnostic(@"ios26ccstyle-dump.txt", dump);
}

// MARK: - Refraction glass (rendered by the backboardd component) --------------

// A CABackdropLayer whose filter type is routed, inside the render server, to a Metal
// shader that refracts what is behind it (see backboardd/). The system MTMaterialView
// it replaces is hidden. The renderer announces itself with a marker file; without it
// the plain CALayer look is used.

static CFTimeInterval gReadyLast = -100.0;
static BOOL gReadyCached = NO;
static void RestyleTrackedGeom(void);

static BOOL GlassRendererReady(void) {
    CFTimeInterval *lastp = &gReadyLast;
    BOOL *readyp = &gReadyCached;
    CFTimeInterval last = *lastp;
    BOOL ready = *readyp;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last > 2.0) {
        *lastp = now;
        ready = LGDiagnosticsMarkerExists(@"xenonglass-ready");
        *readyp = ready;
    }
    return ready;
}

static NSHashTable<UIView *> *gGlassViews;
static BOOL gGlassObserverSet;

@interface XCGlassView : UIView
@property (nonatomic) CGFloat glassRadius;
@property (nonatomic) BOOL morphing;   // the shader draws the liquid list card shape
@property (nonatomic) BOOL glassDark;
- (void)attachFilter;
- (void)reloadFilter;
@property (nonatomic) BOOL holdScale;   // a morphing card: the backdrop is not reallocated every frame
@end

@implementation XCGlassView {
    BOOL _configured;
    BOOL _variant;
    CGFloat _appliedScale;
    NSInteger _lastStep;
    NSString *_attachedType;
    NSString *_group;
    BOOL _syncingGeometry;    // re-entrancy guard: this view must never lay itself out twice in one pass
    CGFloat _followedRadius;  // the host radius this glass last adopted (0 = never followed one)
}

+ (Class)layerClass { return NSClassFromString(@"CABackdropLayer") ?: [CALayer class]; }

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    static unsigned counter = 0;
    static uint32_t salt = 0;
    if (!salt) salt = arc4random();
    _lastStep = -1;
    _group = [NSString stringWithFormat:@"xenon.liquidglass.p%d.%08x.g%u", getpid(), salt, ++counter];
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    return self;
}

- (void)attachFilter {
    CALayer *layer = self.layer;
    Class backdrop = NSClassFromString(@"CABackdropLayer");
    CGSize sz = self.bounds.size;
    if (!backdrop || ![layer isKindOfClass:backdrop] || sz.width < 1.0 || sz.height < 1.0) return;
    @try {
        if (!_configured) {
            [layer setValue:@NO forKey:@"layerUsesCoreImageFilters"];
            [layer setValue:@NO forKey:@"windowServerAware"];
            [layer setValue:_group forKey:@"groupName"];
            [layer setValue:@"xenon.liquidglass" forKey:@"groupNamespace"];
            [layer setValue:@YES forKey:@"ignoresScreenClip"];
            _configured = YES;
        }
        CGFloat scale = sqrt(8000.0 / MAX(1.0, sz.width * sz.height));
        scale = MIN(0.75, MAX(0.25, scale));
        if (self.morphing) scale = 0.5;   // the outline is drawn by the shader: a quarter size would show
        if (fabs(scale - _appliedScale) > 0.02 && !(self.holdScale && _appliedScale > 0.0)) {
            [layer setValue:@(scale) forKey:@"scale"];
            _appliedScale = scale;
        }

        CGFloat shortest = MIN(sz.width, sz.height);
        CGFloat ratio = shortest > 0.0 ? self.glassRadius / shortest : 0.0;
        CGFloat exact = MAX(0.0, MIN(0.5, ratio)) * 32.0;
        NSInteger step = (NSInteger)llround(exact);
        if (_lastStep >= 0 && fabs(exact - (CGFloat)_lastStep) < 0.75) step = _lastStep;
        _lastStep = step;

        NSMutableString *type = self.morphing ? [NSMutableString stringWithString:@"xenon.liquidglass.cc.morph"]
                              : [NSMutableString stringWithFormat:@"xenon.liquidglass.cc.r%ld", (long)step];
        if (self.glassDark) [type appendString:@".dark"];
        if (_variant && !self.morphing) [type appendString:@".refresh"];
        if ([_attachedType isEqualToString:type] && layer.filters.count == 1) return;

        Class filterCls = NSClassFromString(@"CAFilter");
        if (!filterCls) return;
        id filter = ((id (*)(Class, SEL, NSString *))objc_msgSend)(
            filterCls, NSSelectorFromString(@"filterWithType:"), type);
        if (!filter) return;
        layer.filters = @[filter];   // no radius here: the shader blurs the backdrop itself
        _attachedType = [type copy];
    } @catch (__unused NSException *e) {}
}

// Render parameters changed in backboardd: flip to the ".refresh" twin atom so the
// render server rebuilds the pass with the new numbers.
- (void)reloadFilter {
    _variant = !_variant;
    _attachedType = nil;
    [self attachFilter];
}

// The glass is built for the size and corner radius its host had on the pass that created it, and both
// are snapshots after that: a tile that expands, rotates or re-rounds kept the old frame and the old
// radius (the r=33.2 glass on a 38.0 container). This keeps them current without taking the host over:
//
//   * bounds + center, not frame, so a transform on either view is left alone;
//   * implicit animations off, so a correction is never seen as an animation;
//   * a real difference only (> 0.5 pt), so subpixel layout churn is not "fixed" every pass;
//   * a radius only from a host that actually rounds, and only while the glass is still at the radius it
//     last followed — the moment the caller sets its own radius, this stops following it;
//   * never recursively, and the backdrop filter is rebuilt after the transaction, not inside it.
- (void)layoutSubviews {
    [super layoutSubviews];
    if (_syncingGeometry) return;
    UIView *host = self.superview;
    if (!host || host == self) return;
    CGRect target = host.bounds;
    if (target.size.width < 1.0 || target.size.height < 1.0) return;

    BOOL resized = fabs(self.bounds.size.width - target.size.width) > 0.5 ||
                   fabs(self.bounds.size.height - target.size.height) > 0.5 ||
                   fabs(self.center.x - CGRectGetMidX(target)) > 0.5 ||
                   fabs(self.center.y - CGRectGetMidY(target)) > 0.5;

    CGFloat hostRadius = host.layer.cornerRadius;
    CGFloat radius = MIN(hostRadius, MIN(target.size.width, target.size.height) / 2.0);
    BOOL follows = hostRadius > 0.5 &&
                   (_followedRadius < 0.5 || fabs(self.glassRadius - _followedRadius) < 0.5) &&
                   fabs(radius - self.glassRadius) > 0.5;
    // the filter carries the radius as a share of the size, so a resize alone makes it stale (cheap when unchanged)
    if (!resized && !follows) { [self attachFilter]; return; }

    _syncingGeometry = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (resized) {
        self.bounds = CGRectMake(0.0, 0.0, target.size.width, target.size.height);
        self.center = CGPointMake(CGRectGetMidX(target), CGRectGetMidY(target));
    }
    if (follows) {
        _followedRadius = radius;
        self.glassRadius = radius;
        self.layer.cornerCurve = host.layer.cornerCurve;
        self.layer.cornerRadius = radius;
        self.layer.masksToBounds = YES;
    }
    [CATransaction commit];
    _syncingGeometry = NO;
    [self attachFilter];
}

@end

static const void *kFadeBaseKey = &kFadeBaseKey;   // on an XCGlassView: its alpha before the fade
static void FadeGlassWithBackdrop(UIView *mat) {
    gBackdropLevel = MIN(1.0, BackdropShown(mat) * 1.5);
    BOOL full = gBackdropLevel > 0.99;
    for (UIView *g in gGlassViews.allObjects) {
        if (g.window != mat.window) continue;
        NSNumber *base = objc_getAssociatedObject(g, kFadeBaseKey);
        if (full && !base) continue;
        if (!base) { base = @(g.alpha); objc_setAssociatedObject(g, kFadeBaseKey, base, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        g.alpha = base.doubleValue * gBackdropLevel;
        if (full) objc_setAssociatedObject(g, kFadeBaseKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void GlassParametersReloaded(CFNotificationCenterRef c, void *o, CFStringRef n,
                                    const void *obj, CFDictionaryRef info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        // the renderer just came up: forget a cached "not ready" and restyle what is on screen, so a
        // Control Center opened before registration finished gets its glass without a touch
        gReadyLast = -100.0;
        RestyleTrackedGeom();
        for (XCGlassView *g in gGlassViews.allObjects) [g reloadFilter];
        [CATransaction commit];
    });
}

static BOOL IsExactMaterial(UIView *s) {
    static Class mt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mt = NSClassFromString(@"MTMaterialView"); });
    return mt && s.class == mt;
}

static void RemoveGlass(UIView *mat) {
    XCGlassView *g = objc_getAssociatedObject(mat, kGlassKey);
    if (!g) return;
    [g removeFromSuperview];
    objc_setAssociatedObject(mat, kGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    mat.hidden = NO;
}

// The feather blur strip of the header pocket is chrome, never a tile or card (the + and power buttons next
// to it keep their own glass).
static BOOL InHeaderChrome(UIView *v) {
    for (int i = 0; v && i < 6; i++, v = v.superview) {
        NSString *n = NSStringFromClass(v.class);
        if ([n isEqualToString:@"SBFFeatherBlurView"] || [n isEqualToString:@"CCUIHeaderPocketView"]) return YES;
        if ([n hasPrefix:@"CCUIRoundButton"] || [n isEqualToString:@"CCUIAccessoryButton"] || [n isEqualToString:@"CCUIPowerButton"]) return NO;
    }
    return NO;
}

static void MenuLog(NSString *line);
static BOOL MenuCardActiveIn(UIView *v);

static void SyncGlassIn(UIView *root, BOOL want, CGFloat radius, BOOL dark, int depth) {
    if (depth > 2) return;
    if (InHeaderChrome(root)) return;
    NSString *rn = NSStringFromClass(root.class);
    if ([rn hasPrefix:@"MRU"] && ([rn containsString:@"Volume"] || [rn containsString:@"Artwork"])) want = NO;   // the empty-artwork placeholder keeps its stock look
    for (UIView *s in [root.subviews copy]) {
        if ([s isKindOfClass:XCGlassView.class]) continue;
        if (IsExactMaterial(s)) {
            if (!want && objc_getAssociatedObject(s, kPageHidKey)) { s.hidden = NO; objc_setAssociatedObject(s, kPageHidKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            // A page-high material is the backdrop the tiles of a page sit on, not a tile: glass on it is the
            // extra pane behind the connectivity tiles. The tiles carry their own glass.
            CGFloat wh = root.window ? root.window.bounds.size.height : 0.0;
            if (want && lgIsPageHigh(s.bounds.size.height, wh)) {
                RemoveGlass(s);
                if (!s.hidden) s.hidden = YES;
                objc_setAssociatedObject(s, kPageHidKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                continue;
            }
            if (!want || s.bounds.size.width < 30.0 || s.bounds.size.height < 30.0) { RemoveGlass(s); continue; }
            XCGlassView *g = objc_getAssociatedObject(s, kGlassKey);
            if (!g) {
                g = [[XCGlassView alloc] initWithFrame:s.frame];
                objc_setAssociatedObject(s, kGlassKey, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (!gGlassViews) gGlassViews = [NSHashTable weakObjectsHashTable];
                [gGlassViews addObject:g];
                if (!gGlassObserverSet) {
                    gGlassObserverSet = YES;
                    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                        GlassParametersReloaded, CFSTR("xenon.liquidglass/ParametersReloaded"),
                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
                }
            }
            // keep the glass directly above its material: CCUI re-inserts views while modules
            // expand and collapse, and a glass left above the on-fill hides the toggle's fill
            NSArray *sib = root.subviews;
            NSUInteger si = [sib indexOfObject:s], gi = [sib indexOfObject:g];
            if (g.superview != root || gi == NSNotFound || gi != si + 1) [root insertSubview:g aboveSubview:s];
            if (!CGRectEqualToRect(g.frame, s.frame)) g.frame = s.frame;
            g.autoresizingMask = s.autoresizingMask;   // follow the material while the HUD animates its size
            // (a radius above half the short side draws a pointed lens: the pills of the connectivity page)
            CGFloat gr = IsBigSquare(s.bounds.size) ? BigTileRadius(s.bounds.size)
                       : MIN(radius, MIN(s.bounds.size.width, s.bounds.size.height) / 2.0);
            g.layer.cornerCurve = GlassCurve(s.bounds.size, gr);
            g.layer.cornerRadius = gr;
            g.layer.masksToBounds = YES;
            g.glassRadius = gr;
            g.glassDark = dark;
            // base tint on the glass itself (the stock background view is alpha 0): a light veil, as on the
            // reference, where an off tile is clearly lighter and more vivid than the page around it.
            g.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.01 + 0.05 * gGlass];
            [g attachFilter];
            // A collapsed tile's glass is fully visible. The tile chain from a phone showed the Wi-Fi tile's
            // glass at alpha 0 (the Flashlight tile's at 1), so those tiles had no blur at all once their
            // card had been up. Nothing but a list card or an expanded panel may take it away.
            if (want && gBackdropLevel > 0.99 && root.bounds.size.height < 240.0 && !MenuCardActiveIn(root) &&
                (g.alpha < 0.99 || g.layer.opacity < 0.99) && ![g.layer animationForKey:@"opacity"]) {
                static int healLogs = 0;
                if (healLogs++ < 12)
                    MenuLog([NSString stringWithFormat:@"glass alpha healed in %@ %@ alpha=%.2f opacity=%.2f\n",
                             NSStringFromClass(root.class), NSStringFromCGSize(root.bounds.size), g.alpha, g.layer.opacity]);
                g.alpha = 1.0;
                g.layer.opacity = 1.0;
            }
            if (!s.hidden) s.hidden = YES;
            continue;
        }
        if ([NSStringFromClass(s.class) containsString:@"Slider"]) continue;
        SyncGlassIn(s, want, radius, dark, depth + 1);
    }
}

// An expanded module (Now Playing, volume, menus) is one big panel. Its glass is made for the collapsed
// tile (the Now Playing background is 612 x 299 and ends half way down the expanded 321 x 534 card), so
// the panel gets a glass of its own over its full size, behind the content, and the tile glass inside
// it steps aside: one look with the tiles.
static const void *kPanelGlassKey = &kPanelGlassKey;
static const void *kPanelHidKey   = &kPanelHidKey;

// The card of a Wi-Fi / Bluetooth list: its own glass, narrower than the stock card and on the side of the
// tile it opens from. The stock card (material, tile fill) is hidden while it is up.
@interface XCMenuCardView : UIView
@end
@implementation XCMenuCardView
@end
static NSHashTable<UIView *> *gMenuCards;   // weak
static BOOL MenuCardActiveIn(UIView *v) {
    for (UIView *c in gMenuCards.allObjects) if (!c.hidden && c.window && [c isDescendantOfView:v]) return YES;
    return NO;
}

static void HideInnerGlass(UIView *root, UIView *keep, BOOL hide, int depth) {
    if (depth > 5) return;
    for (UIView *s in root.subviews) {
        if (s == keep || [s isKindOfClass:XCMenuCardView.class]) continue;
        if ([s isKindOfClass:XCGlassView.class]) {
            if (hide && !s.hidden) { s.hidden = YES; objc_setAssociatedObject(s, kPanelHidKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            else if (!hide && objc_getAssociatedObject(s, kPanelHidKey)) { s.hidden = NO; objc_setAssociatedObject(s, kPanelHidKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            continue;
        }
        if (s.subviews.count && s.bounds.size.width * s.bounds.size.height > 400) HideInnerGlass(s, keep, hide, depth + 1);
    }
}

// The card of an expanded module: the shallowest view the system rounds and clips that is big enough to be a
// panel (Now Playing's 299 x 534 card). The container around it can be page-high and holds other things
// (the connectivity page's tiles have glass of their own), so it is not the card.
static UIView *FindPanelCard(UIView *root, int depth) {
    for (UIView *s in root.subviews) {
        if ([s isKindOfClass:XCGlassView.class] || [s isKindOfClass:XCMenuCardView.class] || s.hidden || s.alpha < 0.9) continue;   // (the faded artwork blur is no card)
        CGSize z = s.bounds.size;
        if (s.layer.masksToBounds && s.layer.cornerRadius >= 14.0 && z.width >= 200.0 && z.height >= 240.0 && z.width < 400.0) return s;
        if (depth < 5) { UIView *r = FindPanelCard(s, depth + 1); if (r) return r; }
    }
    return nil;
}

static void SyncPanelGlass(UIView *v, CGFloat radius, BOOL dark, BOOL want) {
    XCGlassView *pg = objc_getAssociatedObject(v, kPanelGlassKey);
    if (want && MenuCardActiveIn(v)) {   // a list card has its own glass: no panel glass, and the tile glass steps aside
        if (pg) { [pg removeFromSuperview]; objc_setAssociatedObject(v, kPanelGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        HideInnerGlass(v, nil, YES, 0);
        return;
    }
    UIView *card = nil;
    BOOL fullGlass = NO;   // a glass that already covers the whole panel (the volume panel's)
    CGSize sz = v.bounds.size;
    if (want && sz.height > 240.0 && MIN(sz.width, sz.height) > 200.0) {
        for (UIView *s in v.subviews) {
            if (s != pg && [s isKindOfClass:XCGlassView.class] && CGRectEqualToRect(s.frame, v.bounds)) fullGlass = YES;
        }
        if (!fullGlass) card = FindPanelCard(v, 0);
    }
    if (card && InHeaderChrome(card)) card = nil;
    if (!card) {
        if (pg) { [pg removeFromSuperview]; objc_setAssociatedObject(v, kPanelGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        if (!(want && sz.height > 240.0 && MIN(sz.width, sz.height) > 200.0)) HideInnerGlass(v, nil, NO, 0);
        return;
    }
    if (!pg) {
        pg = [[XCGlassView alloc] initWithFrame:card.bounds];
        objc_setAssociatedObject(v, kPanelGlassKey, pg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!gGlassViews) gGlassViews = [NSHashTable weakObjectsHashTable];
        [gGlassViews addObject:pg];
    }
    CGFloat r = MIN(card.layer.cornerRadius, MIN(card.bounds.size.width, card.bounds.size.height) / 2.0);
    if (pg.superview != card || [card.subviews indexOfObject:pg] != 0) [card insertSubview:pg atIndex:0];
    if (!CGRectEqualToRect(pg.frame, card.bounds)) pg.frame = card.bounds;
    pg.layer.cornerCurve = kCACornerCurveContinuous;
    pg.layer.cornerRadius = r;
    pg.layer.masksToBounds = YES;
    pg.glassRadius = r;
    pg.glassDark = dark;
    pg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.01 + 0.05 * gGlass];
    [pg attachFilter];
    HideInnerGlass(v, pg, YES, 0);
}

// A glass is for a tile or a card. One as wide as the screen (the header pocket's strip showed up as a
// glass box over the top while the pages scrolled) or as high as a page is not either: hide it and write
// down what it hangs on, so the report says where it came from.
static void MenuLog(NSString *line);
static void PruneStrayGlass(UIWindow *w) {
    if (!w) return;
    static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last < 0.1) return;
    last = now;
    CGSize ws = w.bounds.size;
    for (UIView *g in gGlassViews.allObjects) {
        if (!g.window || g.hidden || ![g isKindOfClass:XCGlassView.class]) continue;
        CGRect r = [g convertRect:g.bounds toView:nil];
        BOOL strip = r.size.width >= ws.width * 0.9 && r.size.height < ws.height * 0.5 && InHeaderChrome(g);
        BOOL page  = r.size.height >= ws.height * 0.75;
        if (!strip && !page) continue;
        g.hidden = YES;
        static int logged;
        if (logged++ < 6) {
            NSMutableString *chain = [NSMutableString string];
            for (UIView *a = g; a && chain.length < 400; a = a.superview) [chain appendFormat:@"%@ < ", NSStringFromClass(a.class)];
            MenuLog([NSString stringWithFormat:@"stray glass hidden %@ in %@ chain: %@\n", NSStringFromCGRect(r), strip ? @"strip" : @"page", chain]);
        }
    }
}

// Class names are asked for on every pass of every tile and the answer for a class never changes, so the
// answer is computed once per class instead of building an NSString for every view, every layout pass.
static BOOL LGIsSliderClass(Class cls) {
    static NSMutableDictionary<NSString *, NSNumber *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *name = NSStringFromClass(cls);
    if (!name) return NO;
    NSNumber *hit = cache[name];
    if (hit) return hit.boolValue;
    BOOL slider = [name containsString:@"SliderView"];
    cache[name] = @(slider);
    return slider;
}

// Some tiles have no material of their own (Flashlight and the other controls on a shared page), and the
// slider track is a plain dark view: both stayed black with no tint. They get a glass of their own at the
// bottom of the view, with the same veil as every other tile.
// Flashlight: the module holds a stepped slider (for the long-press level) under the tile itself, both with
// the module's shape. The tile is what you see; the slider under it gets no glass and no rim.
static BOOL HasTemplateSibling(UIView *v) {
    CGSize vs = v.bounds.size;
    if (vs.height > 200.0) return NO;   // expanded: the slider is what you see
    for (UIView *s in v.superview.subviews) {
        if (s == v || ![NSStringFromClass(s.class) containsString:@"ControlTemplateView"]) continue;
        if (s.hidden || s.alpha < 0.05) continue;
        if (fabs(s.bounds.size.width - vs.width) <= 8.0 && fabs(s.bounds.size.height - vs.height) <= 8.0) return YES;
    }
    return NO;
}

// A slider draws its own rim. A tile with a glass of its own does not: its rim is the module container's.
static BOOL OwnsItsLook(UIView *v) {
    return LGIsSliderClass(v.class) && !HasTemplateSibling(v);
}

// The module around a slider has the slider's shape; its rim would be a second one.
static BOOL HoldsSliderOfSameShape(UIView *v, int depth) {
    if (depth > 2) return NO;
    for (UIView *s in v.subviews) {
        if (LGIsSliderClass(s.class) && !HasTemplateSibling(s)) {
            CGRect r = [v convertRect:s.bounds fromView:s];
            if (fabs(r.size.width - v.bounds.size.width) <= 16.0 && fabs(r.size.height - v.bounds.size.height) <= 16.0) return YES;
        }
        if (HoldsSliderOfSameShape(s, depth + 1)) return YES;
    }
    return NO;
}

static BOOL SubtreeHasGlass(UIView *root, UIView *skip, int depth) {
    if (depth > 2) return NO;
    for (UIView *s in root.subviews) {
        if (s == skip) continue;
        if ([s isKindOfClass:XCGlassView.class]) { if (!s.hidden) return YES; continue; }
        if (SubtreeHasGlass(s, skip, depth + 1)) return YES;
    }
    return NO;
}

// A glass of the tile's own size behind it, on the same level or higher up (the single-tile modules keep
// theirs on the container).
static BOOL AncestorGlassCovers(UIView *v) {
    UIView *a = v.superview;
    CGSize vs = v.bounds.size;
    for (int i = 0; a && i < 4; i++, a = a.superview) {
        for (UIView *s in a.subviews) {
            if (![s isKindOfClass:XCGlassView.class] || s.hidden) continue;
            CGRect r = [v convertRect:s.bounds fromView:s];
            if (fabs(r.size.width - vs.width) <= 10.0 && fabs(r.size.height - vs.height) <= 10.0 &&
                fabs(r.origin.x) <= 10.0 && fabs(r.origin.y) <= 10.0) return YES;
        }
    }
    return NO;
}

static void ClearSliderTrack(UIView *v, BOOL clear) {
    for (UIView *s in v.subviews) {
        if ([s isKindOfClass:XCGlassView.class]) continue;
        UIColor *saved = objc_getAssociatedObject(s, kTrackClearKey);
        if (!clear) {
            if (saved) { s.backgroundColor = saved; objc_setAssociatedObject(s, kTrackClearKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            continue;
        }
        if (saved) { if (s.backgroundColor) s.backgroundColor = nil; continue; }
        CGFloat w = 0, a = 0;
        UIColor *c = s.backgroundColor;
        if (c && [c getWhite:&w alpha:&a] && w < 0.25 && a > 0.4 &&
            s.bounds.size.width >= v.bounds.size.width * 0.9 && s.bounds.size.height >= v.bounds.size.height * 0.9) {
            objc_setAssociatedObject(s, kTrackClearKey, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            s.backgroundColor = nil;
        }
    }
}

static void SyncOwnGlass(UIView *v, CGFloat radius, BOOL dark, BOOL want, BOOL slider) {
    XCGlassView *g = objc_getAssociatedObject(v, kOwnGlassKey);
    BOOL need = want && v.bounds.size.width >= 30.0 && v.bounds.size.height >= 30.0;
    if (need && !slider && v.bounds.size.height > 240.0) need = NO;   // expanded content is the panel's business
    if (need && SubtreeHasGlass(v, g, 0)) need = NO;
    if (need && !slider && AncestorGlassCovers(v)) need = NO;
    if (!need) {
        if (g) { [g removeFromSuperview]; objc_setAssociatedObject(v, kOwnGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        if (slider) ClearSliderTrack(v, NO);
        return;
    }
    if (!g) {
        g = [[XCGlassView alloc] initWithFrame:v.bounds];
        objc_setAssociatedObject(v, kOwnGlassKey, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!gGlassViews) gGlassViews = [NSHashTable weakObjectsHashTable];
        [gGlassViews addObject:g];
    }
    radius = MIN(radius, MIN(v.bounds.size.width, v.bounds.size.height) / 2.0);
    g.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    if (slider) ClearSliderTrack(v, YES);
    if (g.superview != v || [v.subviews indexOfObject:g] != 0) [v insertSubview:g atIndex:0];
    if (!CGRectEqualToRect(g.frame, v.bounds)) g.frame = v.bounds;
    g.layer.cornerCurve = GlassCurve(v.bounds.size, radius);
    g.layer.cornerRadius = radius;
    g.layer.masksToBounds = YES;
    g.glassRadius = radius;
    g.glassDark = dark;
    g.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.01 + 0.05 * gGlass];
    [g attachFilter];
}

// The track of a slider is a full-size material three levels down (slider > content > content > material),
// inside views whose names contain "Slider", which the walk over tiles skips. The fill has a material too,
// later in the tree; the first one that matches the slider's bounds is the track. Returns its parent.
static UIView *SliderTrackParent(UIView *root, UIView *slider, int depth) {
    for (UIView *s in root.subviews) {
        if ([s isKindOfClass:XCGlassView.class]) continue;
        if (IsExactMaterial(s)) {
            if (fabs(s.bounds.size.width - slider.bounds.size.width) <= 4.0 &&
                fabs(s.bounds.size.height - slider.bounds.size.height) <= 4.0) return root;
            continue;
        }
        if (depth < 4) {
            UIView *r = SliderTrackParent(s, slider, depth + 1);
            if (r) return r;
        }
    }
    return nil;
}

// Another liquid glass tweak draws its own views in the volume HUD; ours on top of it showed as a ghost.
static BOOL HasForeignGlass(UIView *root, int depth) {
    if (depth > 3) return NO;
    for (UIView *s in root.subviews)
        if ([NSStringFromClass(s.class) hasPrefix:@"LGLiveBackdrop"] || HasForeignGlass(s, depth + 1)) return YES;
    return NO;
}

static void SyncGlass(UIView *v, CCKind kind, CGFloat radius, BOOL dark, BOOL enabled) {
    if (IsBigSquare(v.bounds.size)) radius = BigTileRadius(v.bounds.size);
    BOOL want = enabled && gRefract && GlassRendererReady();
    if (kind == CCKindSlider) {
        if (HasForeignGlass(v, 0)) want = NO;
        BOOL under = HasTemplateSibling(v);
        UIView *tp = under ? nil : SliderTrackParent(v, v, 0);
        // the track material gets a glass above it, below the fill; with no track material a glass of its own
        if (tp) SyncGlassIn(tp, want, radius, dark, 2);
        SyncOwnGlass(v, radius, dark, want && !under && !tp, YES);
        return;
    }
    if (kind == CCKindModule) {
        SyncOwnGlass(v, radius, dark, want, NO);
        return;
    }
    if (kind != CCKindModuleFill && kind != CCKindContainer) return;
    SyncGlassIn(v, want, radius, dark, 0);
    if (kind == CCKindContainer) SyncPanelGlass(v, radius, dark, want);
}

// Take a view back to what the system had before we styled it. Switching the tweak off used to
// hide our decoration and leave the radius, the clip and the fill we had written on the view, so
// a module stayed a glass capsule with no glass in it. Every value is restored from the copy
// taken the first time the view was styled.
// Everything of ours below a view: decoration layers, the synthetic fill of a tile and the background
// colour we wrote on a system on-fill. Restoring only the outermost view used to leave the inner
// pieces in place, which is how "tweak off, some glass still there" happens.
static void RestoreDecorTree(UIView *v, int depth) {
    if (depth > 5) return;
    HideDecor(v);
    UIView *synth = objc_getAssociatedObject(v, kSynthFillKey);
    if ([synth isKindOfClass:UIView.class]) {
        [synth removeFromSuperview];
        objc_setAssociatedObject(v, kSynthFillKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    id fill = objc_getAssociatedObject(v, kOnFillKey);
    if (fill) {
        v.backgroundColor = [fill isKindOfClass:UIColor.class] ? (UIColor *)fill : nil;
        objc_setAssociatedObject(v, kOnFillKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(v, kMenuKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    for (UIView *s in v.subviews) RestoreDecorTree(s, depth + 1);
}

static void RestoreStock(UIView *v) {
    // Our own animations: a press that never ended keeps fillMode forwards and would hold the view
    // scaled forever; the page stretch/relax animations can outlive a style change.
    for (NSString *k in [v.layer animationKeys]) {
        if ([k hasPrefix:@"xc."]) [v.layer removeAnimationForKey:k];
    }
    RestoreDecorTree(v, 0);
    // Never styled by us (the tweak is off from the start): the view still has its stock values,
    // so leave them alone instead of clearing the system's own clip and background.
    if (!objc_getAssociatedObject(v, kSysMasksKey)) return;
    UIView *blur = objc_getAssociatedObject(v, kBlurKey);
    if ([blur isKindOfClass:UIView.class]) {
        [blur removeFromSuperview];
        objc_setAssociatedObject(v, kBlurKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CALayer *layer = v.layer;
    NSNumber *sysR = objc_getAssociatedObject(v, kSysRKey);
    if (sysR) layer.cornerRadius = sysR.doubleValue;
    NSNumber *sysMasks = objc_getAssociatedObject(v, kSysMasksKey);
    layer.masksToBounds = sysMasks ? sysMasks.boolValue : NO;
    // Stored as a BOOL, so neither the SDK's enum name nor its type has to be spelled out here.
    layer.cornerCurve = [objc_getAssociatedObject(v, kSysCurveKey) boolValue]
        ? kCACornerCurveContinuous : kCACornerCurveCircular;
    id sysBg = objc_getAssociatedObject(v, kSysBgKey);
    v.backgroundColor = [sysBg isKindOfClass:UIColor.class] ? (UIColor *)sysBg : nil;
    layer.borderWidth = 0.0;
    objc_setAssociatedObject(v, kLastRKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(v, kStyledKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // forget the saved stock values: once put back they must not overwrite what the system sets later
    const void *saved[] = { kSysMasksKey, kSysRKey, kSysCurveKey, kSysBgKey };
    for (size_t i = 0; i < 4; i++) objc_setAssociatedObject(v, saved[i], nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SyncGlassIn(v, NO, 0.0, IsDarkUI(v), 0);
    SyncPanelGlass(v, 0.0, NO, NO);
    SyncOwnGlass(v, 0.0, NO, NO, YES);
    if (LGIsSliderClass(v.class)) {
        UIView *tp = SliderTrackParent(v, v, 0);
        if (tp) SyncGlassIn(tp, NO, 0.0, NO, 2);
    }
    SetMaterialAlpha(v, 0, 1.0);
}


// Enabled (selected) toggles: iOS 18 shows them as a nearly opaque white fill drawn by a
// child of the button module, which hides the glass behind it. Round it like the shell and
// let the backdrop show through (iOS 26 "on" tiles are frosted, not solid).
@interface XCOnFillView : UIView
@end
@implementation XCOnFillView
@end

static BOOL LooksLikeOnFill(UIView *s, CGSize parent) {
    NSString *n = NSStringFromClass(s.class);
    if ([n hasPrefix:@"XC"] || [n containsString:@"Material"] || [n containsString:@"Slider"] ||
        [n containsString:@"Label"] || [n containsString:@"Image"] || [n containsString:@"Glyph"] ||
        [n containsString:@"ContentModuleBackground"]) return NO;
    if (s.bounds.size.width < parent.width * 0.9 || s.bounds.size.height < parent.height * 0.9) return NO;
    if ([n containsString:@"Highlight"] || [n containsString:@"Selected"] || [n containsString:@"Background"]) return YES;
    CGFloat w = 0, a = 0;
    UIColor *c = s.backgroundColor;
    return c && [c getWhite:&w alpha:&a] && w > 0.7 && a > 0.3;
}

static void DumpTree(UIView *v, int depth, NSMutableString *dump) {
    if (depth > 5) return;
    for (UIView *s in v.subviews) {
        NSString *extra = @"";
        if ([s isKindOfClass:UILabel.class]) {
            UILabel *l = (UILabel *)s; CGFloat w = -1, a = 0;
            [l.textColor getWhite:&w alpha:&a];
            extra = [NSString stringWithFormat:@" text=\"%@\" textWhite=%.2f", l.text, w];
        }
        [dump appendFormat:@"%*s%@ %@ a=%.2f hidden=%d bg=%@ comp=%@%@\n", depth * 2, "", NSStringFromClass(s.class),
         NSStringFromCGRect(s.frame), s.alpha, s.hidden, s.backgroundColor, s.layer.compositingFilter, extra];
        DumpTree(s, depth + 1, dump);
    }
}

static UILabel *FirstLabel(UIView *v, int depth) {
    if (depth > 4) return nil;
    for (UIView *s in v.subviews) {
        if ([s isKindOfClass:UILabel.class] && ((UILabel *)s).text.length) return (UILabel *)s;
        UILabel *l = FirstLabel(s, depth + 1);
        if (l) return l;
    }
    return nil;
}

// Only a tile is filled. An expanded module is a panel and has its glass of its own; filling it turned
// the media card into a white sheet (the artwork area and the labels sat on top of one).
static BOOL IsTileSized(UIView *v) {
    CGSize z = v.bounds.size;
    return z.height >= 20.0 && z.height <= 160.0 && z.width <= 400.0;
}

// Returns the number of system on-fills that were restyled.
// How white the fill has to be is not a constant: a dark label needs a light tile, and the darker the
// wallpaper behind the tile the more white it takes to keep that label readable. Bright wallpapers
// therefore get a thinner fill, which is also what the reference looks like.
//
// It stays translucent on purpose. The reference reads an enabled tile as *glass with white in it*: the
// rim, the sheen and the wallpaper still show through. A near-opaque fill (0.92 … 0.97) covered all of
// that and left the tile looking like a white card laid over a second, darker capsule.
static CGFloat OnFillAlpha(UIView *tile, BOOL dark) {
    CGFloat lum = BackdropLuminanceFor(tile);
    CGFloat base = (dark ? 0.78 : 0.82) - 0.05 * gGlass;
    return MIN(0.86, MAX(0.50, base - 0.18 * (lum - 0.35)));
}

static int StyleOnFills(UIView *v, CGFloat radius, BOOL dark, int depth) {
    if (depth > 4 || !IsTileSized(v)) return 0;
    int n = 0;
    for (UIView *s in v.subviews) {
        NSString *sn = NSStringFromClass(s.class);
        // Round buttons inside a tile (Cellular, Hotspot, ...) draw their own circle and tint;
        // restyling their white base view changed its shape and colour.
        if ([sn containsString:@"RoundButton"] || [sn containsString:@"GlyphWrapper"] || [sn containsString:@"IconView"]) continue;
        if (LooksLikeOnFill(s, v.bounds.size)) {
            // Never touch the view's alpha: CCUI animates it 0 <-> 1 as the toggle turns on/off,
            // so any cached or scaled alpha leaves enabled tiles empty or grey. Only soften the
            // fill colour instead; the system keeps full control of visibility.
            if (!objc_getAssociatedObject(s, kOnFillKey)) {
                objc_setAssociatedObject(s, kOnFillKey, s.backgroundColor ?: (id)[NSNull null], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            s.layer.cornerCurve = gContinuous ? kCACornerCurveContinuous : kCACornerCurveCircular;
            s.layer.cornerRadius = radius;
            s.layer.masksToBounds = YES;
            // iOS 26+ "on" tiles are bright, slightly translucent white glass.
            CGFloat fa = OnFillAlpha(v, dark);
            CGFloat w = 0, ca = 0;
            if (!(s.backgroundColor && [s.backgroundColor getWhite:&w alpha:&ca] && fabs(ca - fa) < 0.005 && w > 0.99)) {
                s.backgroundColor = [UIColor colorWithWhite:1.0 alpha:fa];
            }
            // The stock fill carries a layer filter that depends on the stock material behind it; with
            // that material replaced by glass the fill is sometimes not drawn at all (clear tiles with
            // dark text). A plain translucent white fill needs no filter, so drop it.
            if (s.layer.filters.count) s.layer.filters = nil;
            if (s.layer.compositingFilter) s.layer.compositingFilter = nil;
            n++;
            continue;
        }
        if (s.subviews.count && s.bounds.size.width * s.bounds.size.height > 400) n += StyleOnFills(s, radius, dark, depth + 1);
    }
    return n;
}

// Some tiles (Orientation Lock) turn their label dark when enabled but get no system fill view,
// which leaves dark text on a dark tile. Give those tiles a fill of our own, matching the look of
// the other enabled tiles, and remove it again when the label turns light.
static void SyncSynthFill(UIView *v, CGFloat radius, BOOL dark, BOOL systemFillVisible) {
    UIView *fill = objc_getAssociatedObject(v, kSynthFillKey);
    if (!IsTileSized(v)) { if (fill && !fill.hidden) fill.hidden = YES; return; }   // panels are never filled
    UILabel *label = systemFillVisible ? nil : FirstLabel(v, 0);
    CGFloat w = 1.0, a = 0;
    BOOL enabledLook = label && [label.textColor getWhite:&w alpha:&a] && w < 0.4 && a > 0.3;
    if (!enabledLook) { if (fill && !fill.hidden) fill.hidden = YES; return; }
    if (!fill) {
        fill = [[XCOnFillView alloc] init];
        fill.userInteractionEnabled = NO;
        objc_setAssociatedObject(v, kSynthFillKey, fill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Must sit above the module's material and its glass, or the glass covers it.
    UIView *anchorView = nil;
    for (UIView *s in v.subviews) {
        if (s != fill && ([s isKindOfClass:XCGlassView.class] || [NSStringFromClass(s.class) containsString:@"MaterialView"])) anchorView = s;
    }
    NSArray *sib = v.subviews;
    if (anchorView) {
        if (fill.superview != v || [sib indexOfObject:fill] != [sib indexOfObject:anchorView] + 1) [v insertSubview:fill aboveSubview:anchorView];
    } else if (fill.superview != v) {
        [v insertSubview:fill atIndex:0];
    }
    if (fill.hidden) fill.hidden = NO;
    if (!CGRectEqualToRect(fill.frame, v.bounds)) fill.frame = v.bounds;
    fill.layer.cornerCurve = gContinuous ? kCACornerCurveContinuous : kCACornerCurveCircular;
    fill.layer.cornerRadius = radius;
    fill.layer.masksToBounds = YES;
    fill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:OnFillAlpha(v, dark)];
}

// Debug dump of the view hierarchy of each module / round button, once per object.
static BOOL OnFillVisible(UIView *v, int depth);
static void DumpViewOnce(UIView *v, CGFloat radius, const char *tag) {
    static NSUInteger dumpGen = (NSUInteger)-1;
    static NSMutableString *acc; static int dumped;
    static NSMapTable *seen;   // view -> last dumped on/off state, so both states of a tile are captured
    if (!gDebugDump || (v.bounds.size.height > 200 && strcmp(tag, "slider") != 0)) return;
    if (dumpGen != gGeneration) { dumpGen = gGeneration; acc = [NSMutableString string]; dumped = 0; seen = [NSMapTable weakToStrongObjectsMapTable]; }
    NSNumber *st = @(OnFillVisible(v, 0));
    NSNumber *prev = [seen objectForKey:v];
    if (dumped >= 70 || (prev && [prev isEqual:st])) return;
    [seen setObject:st forKey:v]; dumped++;
    [acc appendFormat:@"%s [%@] %@ %@ r=%.1f curve=%@ own-bg=%@ layer-bg=%@\n", tag, st.boolValue ? @"ON" : @"off", NSStringFromClass(v.class), NSStringFromCGRect(v.bounds), radius,
     v.layer.cornerCurve, v.backgroundColor, (__bridge id)v.layer.backgroundColor];
    DumpTree(v, 1, acc);
    LGWriteDiagnostic(@"ios26ccstyle-module-dump.txt", acc);
}

static void MotionToggle(UIView *v, BOOL on);
// The status line under a tile's title ("Off", "On") sampled at about 3.5:1 on the glass; text up to 17 pt
// needs 4.5:1. Light labels that the system draws faint are brought up to 0.8 white and put back when the
// tile turns on (its dark labels are left alone).
static const void *kLabelSavedKey = &kLabelSavedKey;
static BOOL OnFillVisible(UIView *v, int depth);
static void LiftSecondaryLabels(UIView *v, BOOL lift, int depth) {
    if (depth > 4) return;
    for (UIView *s in v.subviews) {
        if ([s isKindOfClass:UILabel.class]) {
            UILabel *l = (UILabel *)s;
            NSArray *saved = objc_getAssociatedObject(l, kLabelSavedKey);
            if (!lift) {
                if (saved) {
                    l.textColor = saved[0]; l.alpha = [saved[1] doubleValue];
                    objc_setAssociatedObject(l, kLabelSavedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                continue;
            }
            if (saved || !l.text.length) continue;
            CGFloat w = 0, a = 0;
            UIColor *c = l.textColor;
            if (c && [c getWhite:&w alpha:&a] && w > 0.7 && a * l.alpha < 0.78 && a * l.alpha > 0.2) {
                objc_setAssociatedObject(l, kLabelSavedKey, @[c, @(l.alpha)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                l.textColor = [UIColor colorWithWhite:w alpha:0.8];
                l.alpha = 1.0;
            }
        } else {
            LiftSecondaryLabels(s, lift, depth + 1);
        }
    }
}

static void StyleOnFillsTop(UIView *v, CGFloat radius, BOOL dark) {
    DumpViewOnce(v, radius, "module");
    int n = StyleOnFills(v, radius, dark, 1);
    SyncSynthFill(v, radius, dark, n > 0 && OnFillVisible(v, 0));
    if (n > 0) MotionToggle(v, OnFillVisible(v, 0));
}

// Debug: the whole subtree of an expanded module (Now Playing, volume, ...), to see which view
// owns a leftover rim or glass layer. Written at most once per second, last write wins.
static void DumpExpandedTree(UIView *v, int depth, NSMutableString *out) {
    if (depth > 6) return;
    for (UIView *s in v.subviews) {
        CALayer *l = s.layer;
        [out appendFormat:@"%*s%@ %@ a=%.2f hidden=%d clip=%d r=%.1f%@%@%@\n", depth * 2, "", NSStringFromClass(s.class),
         NSStringFromCGRect(s.frame), s.alpha, s.hidden, l.masksToBounds, l.cornerRadius,
         objc_getAssociatedObject(s, kMenuKey) ? @" [menu-decor]" : @"",
         objc_getAssociatedObject(s, kGlassKey) ? @" [has-glass]" : @"",
         objc_getAssociatedObject(s, kStyledKey) ? @" [styled]" : @""];
        DumpExpandedTree(s, depth + 1, out);
    }
}

static void DumpExpanded(UIView *v) {
    static CFAbsoluteTime last;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!gDebugDump || now - last < 1.0 || v.bounds.size.height < 200) return;
    last = now;
    NSMutableString *out = [NSMutableString stringWithFormat:@"%@ %@\n", NSStringFromClass(v.class), NSStringFromCGRect(v.bounds)];
    DumpExpandedTree(v, 1, out);
    NSString *name = [out containsString:@"NowPlaying"] ? @"ios26ccstyle-expanded-np.txt"
                                                       : @"ios26ccstyle-expanded-dump.txt";
    LGWriteDiagnostic(name, out);
}

// Debug: the Wi-Fi / Bluetooth lists (the network and device pop-ups) are drawn by UIKit in a window of
// their own, outside the Control Center page, so no tile hook ever sees them. While the page is up a
// 0.4 s timer looks through every window of the app for a menu-like view and writes its whole tree with
// the properties a copy needs: geometry, corner, material filters, shadow, label fonts and colours.
static __weak UIView *gMenuWatchRoot;
static NSString *gMenuWatchLast;

static BOOL LooksLikeMenu(UIView *v) {
    NSString *n = NSStringFromClass(v.class);
    return [n containsString:@"ContextMenu"] || [n containsString:@"MenuList"] || [n containsString:@"MenuView"] ||
           [n containsString:@"ActionsList"] || [n containsString:@"ActionsView"] || [n containsString:@"MorphingPlatter"] ||
           [n containsString:@"Popover"] || [n containsString:@"CCUIMenu"] || [n containsString:@"ConnectivityMenu"];
}

static NSString *MenuColor(UIColor *c) {
    if (!c) return @"-";
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if ([c getRed:&r green:&g blue:&b alpha:&a]) return [NSString stringWithFormat:@"%.2f,%.2f,%.2f,%.2f", r, g, b, a];
    return @"?";
}

// One line per view, and only what differs from a plain view: a log nobody can scroll is no log.
static void MenuProps(NSMutableString *out, UIView *v, int depth, int *budget) {
    if (depth > 12 || (*budget)-- <= 0) return;
    CALayer *l = v.layer;
    NSMutableString *x = [NSMutableString string];
    [x appendFormat:@"%@ %@", NSStringFromClass(v.class), NSStringFromCGRect(v.frame)];
    if (v.alpha < 0.999) [x appendFormat:@" a=%.2f", v.alpha];
    if (v.hidden) [x appendString:@" HIDDEN"];
    if (l.masksToBounds) [x appendString:@" clip"];
    if (l.cornerRadius > 0.01) [x appendFormat:@" r=%.1f%@", l.cornerRadius, [l.cornerCurve isEqual:kCACornerCurveContinuous] ? @"c" : @""];
    if (v.backgroundColor) [x appendFormat:@" bg=%@", MenuColor(v.backgroundColor)];
    if (l.borderWidth > 0.01) [x appendFormat:@" border=%.1f/%@", l.borderWidth, MenuColor([UIColor colorWithCGColor:l.borderColor])];
    if (l.shadowOpacity > 0.01) [x appendFormat:@" shadow=%.2f/%.0f/%@/%@", l.shadowOpacity, l.shadowRadius,
                                 NSStringFromCGSize(l.shadowOffset), MenuColor([UIColor colorWithCGColor:l.shadowColor])];
    if (l.filters.count) {
        NSMutableArray *names = [NSMutableArray array];
        for (id f in l.filters) [names addObject:[[NSString stringWithFormat:@"%@", f] stringByReplacingOccurrencesOfString:@"\n" withString:@""]];
        [x appendFormat:@" filters=%@", [names componentsJoinedByString:@","]];
    }
    if (l.compositingFilter) [x appendFormat:@" comp=%@", l.compositingFilter];
    for (CALayer *sl in l.sublayers) {
        NSString *cn = NSStringFromClass(sl.class);
        if (![cn hasPrefix:@"_UI"] && ![cn isEqualToString:@"CALayer"]) [x appendFormat:@" +%@", cn];
    }
    if ([v isKindOfClass:UILabel.class]) {
        UILabel *lab = (UILabel *)v;
        UIFontDescriptor *d = lab.font.fontDescriptor;
        [x appendFormat:@" \"%@\" %.1fpt %@ %@", lab.text.length > 40 ? [lab.text substringToIndex:40] : lab.text, lab.font.pointSize,
         d.fontAttributes[UIFontDescriptorFaceAttribute] ?: @"", MenuColor(lab.textColor)];
    } else if ([v isKindOfClass:UIImageView.class]) {
        UIImageView *iv = (UIImageView *)v;
        [x appendFormat:@" img=%@ tint=%@", NSStringFromCGSize(iv.image.size), MenuColor(iv.tintColor)];
    } else if ([v isKindOfClass:UIScrollView.class]) {
        [x appendFormat:@" content=%@", NSStringFromCGSize(((UIScrollView *)v).contentSize)];
    }
    [out appendFormat:@"%*s%@\n", depth * 2, "", x];
    for (UIView *s in v.subviews) MenuProps(out, s, depth + 1, budget);
}

static void MenuWatchTick(void) {
    UIView *root = gMenuWatchRoot;
    if (!gDebugDump || !root.window) return;           // only while the page is up
    NSMutableString *out = [NSMutableString string];
    int budget = 260;
    NSMutableArray<UIWindow *> *wins = [NSMutableArray array];
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
        if ([sc isKindOfClass:UIWindowScene.class]) [wins addObjectsFromArray:((UIWindowScene *)sc).windows];
    NSMutableSet<NSValue *> *dumped = [NSMutableSet set];
    for (UIWindow *w in wins) {
        if (w.hidden) continue;
        NSMutableArray *queue = [NSMutableArray arrayWithObject:w];
        int seen = 0;
        while (queue.count && seen++ < 400 && budget > 0) {
            UIView *q = queue.firstObject; [queue removeObjectAtIndex:0];
            if (q != w && LooksLikeMenu(q)) {
                UIView *top = q;
                for (int i = 0; i < 2 && top.superview && top.superview != w; i++) top = top.superview;   // keep the wrapper
                NSValue *key = [NSValue valueWithNonretainedObject:top];
                BOOL covered = NO;                               // already inside a tree written above
                for (UIView *u = top; u && !covered; u = u.superview) covered = [dumped containsObject:[NSValue valueWithNonretainedObject:u]];
                if (!covered) {
                    [dumped addObject:key];
                    [out appendFormat:@"== %@ level=%.0f via %@\n", NSStringFromClass(w.class), w.windowLevel, NSStringFromClass(q.class)];
                    MenuProps(out, top, 0, &budget);
                }
                continue;
            }
            [queue addObjectsFromArray:q.subviews];
        }
    }
    if (!out.length || [out isEqualToString:gMenuWatchLast]) return;
    gMenuWatchLast = [out copy];
    LGWriteDiagnostic(@"ios26ccstyle-menu-dump.txt", out);
}

static void StartMenuWatch(UIView *root) {
    gMenuWatchRoot = root;
    static dispatch_source_t timer;
    if (timer || !gDebugDump) return;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), 400 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{ MenuWatchTick(); });
    dispatch_resume(timer);
}

// Debug: where a Wi-Fi / Bluetooth tile sits in the page and in what order its siblings are drawn,
// written every time such a tile lands in a window. Shows whether glass, fill or material ends up
// in the wrong place after the page is reopened.
static void ChainLine(NSMutableString *out, UIView *v, int indent, UIView *mark) {
    CALayer *l = v.layer;
    NSString *fl = l.filters.count ? [NSString stringWithFormat:@"%@", l.filters] : @"0";
    fl = [fl stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    [out appendFormat:@"%*s%@%@ %@ a=%.2f hid=%d z=%.0f op=%.2f filters=%@ clip=%d%@%@\n", indent * 2, "", v == mark ? @"* " : @"",
     NSStringFromClass(v.class), NSStringFromCGRect(v.frame), v.alpha, v.hidden, l.zPosition, l.opacity,
     fl, l.masksToBounds, objc_getAssociatedObject(v, kGlassKey) ? @" [has-glass]" : @"",
     [v isKindOfClass:XCGlassView.class] ? @" [GLASS]" : @""];
    CALayer *e = objc_getAssociatedObject(v, kEdgesKey);
    CGFloat bw = 0, ba = 0;
    UIColor *bc = v.backgroundColor;
    BOOL hasBg = bc && [bc getWhite:&bw alpha:&ba];
    [out appendFormat:@"%*s  r=%.1f rim=%@ bg=%@ own-glass=%d\n", indent * 2, "", l.cornerRadius,
     e ? (e.hidden ? @"hidden" : @"on") : @"none", hasBg ? [NSString stringWithFormat:@"w%.2f a%.2f", bw, ba] : @"-",
     objc_getAssociatedObject(v, kOwnGlassKey) ? 1 : 0];
}

// Every layer under a tile with its own shape: a corner that no view in the dump explains is a layer's.
static void DumpLayerShapes(NSMutableString *acc, CALayer *l, int depth, int maxDepth) {
    BOOL shaped = l.cornerRadius > 0.01 || l.shadowOpacity > 0.01 || l.borderWidth > 0.01 || l.mask;
    if (shaped || depth == 0)
        [acc appendFormat:@"%*s[L] %@ '%@' {{%.1f,%.1f},{%.1f,%.1f}} r=%.1f clip=%d op=%.2f hid=%d shadow=%.2f/%.1f border=%.1f mask=%d\n",
         depth * 2, "", NSStringFromClass(l.class), l.name ?: @"", l.frame.origin.x, l.frame.origin.y,
         l.frame.size.width, l.frame.size.height, l.cornerRadius, l.masksToBounds, l.opacity, l.hidden,
         l.shadowOpacity, l.shadowRadius, l.borderWidth, l.mask != nil];
    if (depth >= maxDepth) return;
    for (CALayer *s in l.sublayers) DumpLayerShapes(acc, s, depth + 1, maxDepth);
}

static void DumpTileChain(UIView *tile) {
    if (!gDebugDump) return;
    NSString *tag = nil;
    if (LGIsSliderClass(tile.class)) tag = @"slider";
    else if ([NSStringFromClass(tile.class) isEqualToString:@"CCUIContentModuleContentContainerView"]) tag = @"2x2";   // Now Playing and the other big tiles
    else {
        UILabel *lab = FirstLabel(tile, 0);
        if (lab && ([lab.text isEqualToString:@"Wi-Fi"] || [lab.text isEqualToString:@"Flashlight"])) tag = lab.text;
    }
    if (!tag) return;
    // one buffer per subject, all written to the same file
    static NSMutableDictionary<NSString *, NSMutableString *> *bufs;
    static NSMutableDictionary<NSString *, NSNumber *> *counts, *lasts;
    if (!bufs) { bufs = [NSMutableDictionary dictionary]; counts = [NSMutableDictionary dictionary]; lasts = [NSMutableDictionary dictionary]; }
    CFTimeInterval now = CACurrentMediaTime();
    if (now - lasts[tag].doubleValue < 1.5) return;   // one snapshot per page open, not one per animation frame
    lasts[tag] = @(now);
    NSMutableString *acc = bufs[tag];
    if (!acc) { acc = [NSMutableString string]; bufs[tag] = acc; }
    int n = counts[tag].intValue;
    if (n >= 4) { n = 0; [acc setString:@""]; }
    counts[tag] = @(++n);
    [acc appendFormat:@"--- %@ snapshot %d %.1f\n", tag, n, now];
    UIView *top = tile;
    for (int i = 0; i < 4 && top.superview; i++) top = top.superview;
    // ancestors with their children, one level down
    UIView *a = tile; NSMutableArray *chain = [NSMutableArray array];
    for (int i = 0; i < 5 && a; i++) { [chain addObject:a]; a = a.superview; }
    for (NSInteger i = chain.count - 1; i >= 0; i--) {
        UIView *c = chain[i];
        ChainLine(acc, c, (int)(chain.count - 1 - i), tile);
        if (i == 0) { for (UIView *s in c.subviews) ChainLine(acc, s, (int)chain.count, tile); }
        else { for (UIView *s in c.subviews) if (s != chain[i - 1]) ChainLine(acc, s, (int)(chain.count - i), tile); }
    }
    if ([tag isEqualToString:@"2x2"]) {   // two levels down: the media module's own background and card
        for (UIView *s in tile.subviews) for (UIView *g in s.subviews) {
            ChainLine(acc, g, 8, tile);
            for (UIView *h in g.subviews) ChainLine(acc, h, 10, tile);
        }
        UIView *up = tile.superview.superview ?: tile.superview;   // the stock shapes around the tile
        [acc appendString:@"layers from the tile's grandparent:\n"];
        DumpLayerShapes(acc, up.layer, 0, 7);
    }
    NSMutableString *all = [NSMutableString string];
    for (NSString *k in [bufs.allKeys sortedArrayUsingSelector:@selector(compare:)]) [all appendString:bufs[k]];
    LGWriteDiagnostic(@"ios26ccstyle-tile-chain.txt", all);
}

// MARK: Edit mode ------------------------------------------------------------

// In edit mode the module background view turns visible (alpha 0 in normal use) and is larger than the module
// content that shrinks inside it; the stock outline lives there with the stock corner radius, which no longer
// matches the tweak's rounder tiles. The geometry tells the two cases apart: an expanded module has a
// background exactly as large as its content.
static BOOL EditOutlineGeometry(UIView *bg, CGFloat *gap, CGFloat *innerRadius) {
    if (bg.alpha < 0.05 || !bg.superview) return NO;
    for (UIView *s in bg.superview.subviews) {
        if (![NSStringFromClass(s.class) isEqualToString:@"CCUIContentModuleContentContainerView"]) continue;
        CGSize bs = bg.frame.size, cs = s.frame.size;
        if (cs.height < 8.0 || bs.height - cs.height < 2.0 || bs.height - cs.height > 40.0) return NO;
        CGFloat k = cs.height / MAX(1.0, s.bounds.size.height);   // the content's own scale in edit mode
        *gap = (bs.height - cs.height) / 2.0;
        *innerRadius = MIN(s.layer.cornerRadius * k, cs.height / 2.0);
        return YES;
    }
    return NO;
}

static NSString *SublayerSummary(UIView *v) {
    NSMutableArray *a = [NSMutableArray array];
    for (CALayer *sl in v.layer.sublayers) {
        id d = sl.delegate;
        if ([d isKindOfClass:UIView.class] && ((UIView *)d).superview == v) continue;   // a subview's own layer
        NSString *c = NSStringFromClass(sl.class);
        if ([sl isKindOfClass:CAShapeLayer.class]) {
            CAShapeLayer *sh = (CAShapeLayer *)sl;
            c = [NSString stringWithFormat:@"%@(lw=%.1f stroke=%d fill=%d)", c, sh.lineWidth, sh.strokeColor != NULL, sh.fillColor != NULL];
        }
        [a addObject:[NSString stringWithFormat:@"%@ %@ bw=%.1f r=%.1f", c, NSStringFromCGRect(sl.frame), sl.borderWidth, sl.cornerRadius]];
    }
    return a.count ? [a componentsJoinedByString:@"; "] : @"-";
}

static void EditLine(NSMutableString *o, UIView *v, int depth, int maxDepth, int *budget) {
    if ((*budget)-- <= 0) return;
    CALayer *l = v.layer;
    [o appendFormat:@"%*s%@ f=%@ a=%.2f hid=%d clip=%d r=%.1f bw=%.1f ts=%.3f/%.3f mask=%@ cf=%d filters=%lu layers=%@\n", depth * 2, "",
     NSStringFromClass(v.class), NSStringFromCGRect(v.frame), v.alpha, v.hidden, l.masksToBounds, l.cornerRadius, l.borderWidth,
     l.transform.m11, l.transform.m22, l.mask ? NSStringFromClass(l.mask.class) : @"-", l.compositingFilter != nil,
     (unsigned long)l.filters.count, SublayerSummary(v)];
    if (depth >= maxDepth) return;
    for (UIView *s in v.subviews) EditLine(o, s, depth + 1, maxDepth, budget);
}

// The edit-mode module: its whole subtree, and the views around it (remove button, resize handle, outline).
static void DumpEditMode(UIView *bg) {
    if (!gDebugDump) return;
    static NSMutableString *acc; static int n; static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last < 2.0 || n >= 3) return;
    last = now; n++;
    if (!acc) acc = [NSMutableString string];
    UIView *root = bg.superview.superview ?: bg.superview;
    [acc appendFormat:@"--- edit snapshot %d, module background %@ alpha=%.2f\n", n, NSStringFromCGRect(bg.frame), bg.alpha];
    int budget = 120;
    EditLine(acc, root, 0, 7, &budget);
    UIView *up = root.superview;
    [acc appendString:@"--- around the module (parent and its other children, depth 1)\n"];
    if (up) {
        budget = 40;
        [acc appendFormat:@"parent %@ f=%@\n", NSStringFromClass(up.class), NSStringFromCGRect(up.frame)];
        for (UIView *s in up.subviews) EditLine(acc, s, 1, s == root ? 1 : 2, &budget);
    }
    LGWriteDiagnostic(@"ios26ccstyle-edit.txt", acc);
}

static void ApplyStyle(UIView *v, CCKind kind);
static void EnsureMenuItemHooks(void);

// The expanded volume / mute panel is a 321x360 container holding a 135 pt wide pill (plus a hidden
// twin). The container itself has no visible shape in stock iOS, so it gets no rim, glass or corner.
static BOOL HoldsSliderOrVolume(UIView *v, int depth) {
    for (UIView *s in v.subviews) {
        if (IsVolumeHost(s) || [NSStringFromClass(s.class) containsString:@"SliderView"]) return YES;
        if (depth < 2 && HoldsSliderOrVolume(s, depth + 1)) return YES;
    }
    return NO;
}
// Only a panel-sized container (the expanded volume panel, the page itself). A 142x64 Flashlight module or a
// 64x142 brightness module holds a slider too, and is a tile like any other.
static BOOL ContainerHoldsVolume(UIView *v) {
    return v.bounds.size.width > 200.0 && v.bounds.size.height > 200.0 && HoldsSliderOrVolume(v, 0);
}

// The page wrapper holds the page's icon list views, so it must stay bare or a rim is drawn around
// the whole page. That is a structural test: on the first open the modules of the first page are
// laid out at page size for a moment, so their bounds cannot tell them apart from the wrapper.
static BOOL HoldsIconList(UIView *v, int depth) {
    for (UIView *s in v.subviews) {
        if ([NSStringFromClass(s.class) hasSuffix:@"IconListView"]) return YES;
        if (depth < 2 && HoldsIconList(s, depth + 1)) return YES;
    }
    return NO;
}

// MARK: - Profiles -------------------------------------------------------------
// What a view is decides how it is drawn: a tile gets glass and a rim, an expanded module's backdrop
// or a page wrapper gets nothing of ours, a menu row is decorated on its own. This used to be
// scattered size tests in the style function, and every one of them could silently match the wrong
// view (the page-1 tiles were page-sized on the first layout pass). The table makes the decision one
// place, records it for the diagnostics report, and leaves the size rules only as a fallback.

typedef NS_ENUM(NSInteger, LGProfile) {
    LGProfileTile,      // pill, square, control template
    LGProfileSlider,    // brightness / volume track
    LGProfileRound,     // +, power, accessory buttons
    LGProfileMenu,      // row inside an expanded menu
    LGProfilePanel,     // expanded module content
    LGProfileBackdrop,  // page wrapper / expanded module background: bare, stock material only
};

static const char *LGProfileName(LGProfile p) {
    switch (p) {
        case LGProfileTile:     return "tile";
        case LGProfileSlider:   return "slider";
        case LGProfileRound:    return "round";
        case LGProfileMenu:     return "menu";
        case LGProfilePanel:    return "panel";
        case LGProfileBackdrop: return "backdrop";
    }
    return "?";
}

static LGProfile LGProfileFor(UIView *v, CCKind kind, CGRect b) {
    static NSDictionary<NSString *, NSNumber *> *classes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        classes = @{
            @"CCUIContinuousSliderView":          @(LGProfileSlider),
            @"CCUISteppedSliderView":             @(LGProfileSlider),
            @"CCUIRoundButton":                   @(LGProfileRound),
            @"CCUIPowerButton":                   @(LGProfileRound),
            @"CCUIAccessoryButton":               @(LGProfileRound),
            @"CCUIModuleCollectionView":          @(LGProfileBackdrop),
            @"CCUIContentModuleBackgroundView":   @(LGProfilePanel),
            @"CCUIContentModuleContentContainerView": @(LGProfilePanel),
            @"CCUIControlTemplateView":           @(LGProfileTile),
            @"CCUIButtonModuleView":              @(LGProfileTile),
        };
    });
    LGProfile p = LGProfileTile;
    NSNumber *mapped = classes[NSStringFromClass(v.class)];
    if (mapped) p = (LGProfile)mapped.integerValue;
    else if (kind == CCKindSlider) p = LGProfileSlider;
    else if (kind == CCKindRound) p = LGProfileRound;

    // Geometry only as the fallback, and only for the module kinds: a page wrapper or the backdrop of
    // an expanded module must stay bare whatever its class.
    if (kind == CCKindModule || kind == CCKindModuleFill || kind == CCKindContainer) {
        CGSize ws = v.window ? v.window.bounds.size : CGSizeZero;
        // a page wrapper is as wide as the screen; the expanded connectivity page is page-high but only 299 pt wide
        if (ws.height > 1 && b.size.height > ws.height * 0.72 && b.size.width > ws.width * 0.9) return LGProfileBackdrop;
        if (ws.height > 1 && b.size.height > ws.height * 0.6 && HoldsIconList(v, 0)) return LGProfileBackdrop;
        if (p == LGProfileTile && objc_getAssociatedObject(v, kMenuKey)) p = LGProfileMenu;
        else if (p == LGProfileTile && b.size.height > 240) p = LGProfilePanel;
    }
    return p;
}

// One compact line per view instead of a whole tree: class, profile, size and what was drawn. Read on
// the phone from Settings > iOS 26 CC Style > Logs, so a screenshot of a wrong tile comes with the
// reason it was drawn that way.
static void ReportStyle(UIView *v, LGProfile p, CGFloat radius, BOOL glass, BOOL decor) {
    if (!gDebugDump) return;
    static NSMutableString *acc;
    static CFTimeInterval last, lastVisit;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - lastVisit < 0.25) return;   // this runs in the layout path: a few lines a second is plenty
    lastVisit = now;
    if (!acc) acc = [NSMutableString string];
    if ([acc length] > 60000) [acc setString:@""];   // a stuck loop must not fill the disk
    CGFloat lum = BackdropLuminanceFor(v);
    BOOL dark = IsDarkUI(v);
    [acc appendFormat:@"%@ %s r=%.1f f=%@ on=%@ lum=%.2f %@%@%@%@\n",
        NSStringFromClass(v.class), LGProfileName(p), radius, NSStringFromCGRect(v.frame),
        NSStringFromCGRect([v convertRect:v.bounds toView:v.window]), lum,
        dark ? @"dark" : @"light", glass ? @" glass" : @"", decor ? @" decor" : @"",
        ReduceTransparencyOn() ? @" reduce-transparency" : @""];
    if (now - last < 1.0) return;
    last = now;
    [acc appendString:@"-----\n"];
    LGWriteDiagnostic(@"ios26ccstyle-style.txt", acc);
    [acc setString:@""];
}

// Inside a big tile the stock views clip with their own corner radius (Now Playing: the media container,
// its blur layer, the material at 28.5) while the tile and its glass use ours (25.3 here). Two different
// corner shapes one on top of the other read as an extra outline at every corner, so every full-size
// clipping view inside the tile takes the tile's radius.
static void MatchInnerRadii(UIView *tile, UIView *root, CGFloat r, int depth) {
    if (depth > 3) return;
    for (UIView *s in root.subviews) {
        if ([s isKindOfClass:XCGlassView.class]) continue;
        CGSize a = s.bounds.size, t = tile.bounds.size;
        BOOL full = a.width >= t.width * 0.9 && a.height >= t.height * 0.9;
        if (full && s.layer.masksToBounds && s.layer.cornerRadius > 0.5) {
            // same radius is not enough: a circular 21 pt corner under a continuous 21 pt one sticks out as an
            // extra corner, so the curve is matched as well
            NSString *curve = gContinuous ? kCACornerCurveContinuous : kCACornerCurveCircular;
            if (![s.layer.cornerCurve isEqual:curve]) s.layer.cornerCurve = curve;
            if (fabs(s.layer.cornerRadius - r) > 0.05) s.layer.cornerRadius = r;
        }
        MatchInnerRadii(tile, s, r, depth + 1);
    }
}

// Edit mode lays a button module over every tile, as a sibling of the module's content, to catch the
// drags. It draws nothing; glass on it blurred every control underneath.
static BOOL IsEditCover(UIView *v) {
    if (![NSStringFromClass(v.class) isEqualToString:@"CCUIButtonModuleView"]) return NO;
    for (UIView *s in v.superview.subviews)
        if ([NSStringFromClass(s.class) isEqualToString:@"CCUIContentModuleContentContainerView"]) return YES;
    return NO;
}

// The stock ring around an edited tile has its own, tighter corner: a second outline around ours.
static void HideEditRing(UIView *cover) {
    for (UIView *s in cover.superview.superview.subviews) {
        if (![s isMemberOfClass:UIView.class] || s == cover.superview) continue;
        CGFloat dw = s.bounds.size.width - cover.bounds.size.width, dh = s.bounds.size.height - cover.bounds.size.height;
        if (dw > 2.0 && dw < 16.0 && dh > 2.0 && dh < 16.0) s.hidden = YES;
    }
}

// The whole window as a text tree, a moment after something happened: class, place, scale and what of ours
// is on it. Names and order of the stock views are what a blur over the wrong thing cannot be found without.
static void TreeLine(NSMutableString *o, UIView *v, int depth, int *budget) {
    if (depth > 16 || (*budget)-- <= 0) return;
    CGAffineTransform t = v.transform;
    [o appendFormat:@"%*s%@ %@", depth, "", NSStringFromClass(v.class), NSStringFromCGRect([v convertRect:v.bounds toView:nil])];
    [o appendFormat:@" own=%.0fx%.0f a=%.2f%@", v.bounds.size.width, v.bounds.size.height, v.alpha, v.hidden ? @" HIDDEN" : @""];
    if (fabs(t.a - 1.0) > 0.01 || fabs(t.d - 1.0) > 0.01) [o appendFormat:@" scale=%.2f,%.2f", t.a, t.d];
    if (v.layer.cornerRadius > 0.01) [o appendFormat:@" r=%.1f", v.layer.cornerRadius];
    for (CALayer *l in v.layer.sublayers)
        if ([l.name hasPrefix:@"IOS26CC"] && !l.hidden) [o appendFormat:@" +%@(%.0fx%.0f)", l.name, l.bounds.size.width, l.bounds.size.height];
    [o appendString:@"\n"];
    for (UIView *s in v.subviews) TreeLine(o, s, depth + 1, budget);
}

static void DumpWindowLater(UIWindow *w, NSString *file, BOOL *pending) {
    if (!gDebugDump || !w || *pending) return;
    *pending = YES;
    __weak UIWindow *weak = w;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        *pending = NO;
        UIWindow *win = weak;
        if (!win || win.hidden) return;   // a closed HUD must not overwrite the dump of the open one
        NSMutableString *o = [NSMutableString stringWithFormat:@"window %@\n", NSStringFromClass(win.class)];
        int budget = 1500;
        TreeLine(o, win, 0, &budget);
        LGWriteDiagnostic(file, o);
    });
}

static void ApplyStyle(UIView *v, CCKind kind) {
    EnsureMenuItemHooks();
    PruneStrayGlass(v.window);
    if (!v.window) return;
    if (gEnabled && IsEditCover(v)) {
        RestoreStock(v);
        SyncOwnGlass(v, 0.0, NO, NO, NO);
        HideDecor(v);
        HideEditRing(v);
        return;
    }
    ApplyBackground(v);
    if (kind == CCKindModuleFill && gEnabled) {
        CGFloat gap = 0, rin = 0;
        if (EditOutlineGeometry(v, &gap, &rin)) {   // edit mode: the stock outline, concentric with the tile, nothing of ours on it
            RestoreStock(v);
            v.layer.cornerCurve = kCACornerCurveContinuous;
            v.layer.cornerRadius = MIN(rin + gap, MIN(v.bounds.size.width, v.bounds.size.height) / 2.0);
            DumpEditMode(v);
            return;
        }
    }
    if (kind == CCKindContainer && ContainerHoldsVolume(v)) {
        RestoreStock(v);
        DecorateMenus(v);   // keeps the volume host bare, still styles the stepper buttons
        DumpExpanded(v);
        return;
    }
    if (!gEnabled || !KindEnabled(kind)) {
        RestoreStock(v);
        if (kind == CCKindContainer && gEnabled) DecorateMenus(v);
        return;
    }

    CGRect b = v.bounds;
    if (b.size.width < 4.0 || b.size.height < 4.0) return;

    double perfStart = PerfNowMS();
    LGProfile profile = LGProfileFor(v, kind, b);

    // The page wrapper and the backdrop of an expanded module stay bare: the system's own material,
    // no rim and no glass of ours. Page 1's tiles are transiently page-sized on the first layout pass
    // and are classified as a backdrop then too; the pager restyles them at their real size once the
    // open animation has run (ScheduleStyleSettle), which is the fix for the first open.
    if (profile == LGProfileBackdrop) {
        RestoreStock(v);
        if (kind == CCKindContainer) DecorateMenus(v);
        ReportStyle(v, profile, 0, NO, NO);
        PerfAdd("style.backdrop", PerfNowMS() - perfStart);
        return;
    }

    // Reduce Transparency: the shape stays, the translucency goes. Apple's own Control Center turns
    // opaque under that setting, and a see-through tile there reads as broken.
    BOOL opaque = ReduceTransparencyOn();

    CALayer *layer = v.layer;

    // First styling of this view: keep what the system had so the tweak can be switched off again.
    if (!objc_getAssociatedObject(v, kSysMasksKey)) {
        objc_setAssociatedObject(v, kSysMasksKey, @(layer.masksToBounds), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(v, kSysCurveKey, @(layer.cornerCurve == kCACornerCurveContinuous), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(v, kSysBgKey, v.backgroundColor ?: (id)[NSNull null], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // Remember the radius the system itself uses (expanded modules are rounder than
    // tiles) and never go below it, so inner and outer shapes keep matching.
    CGFloat cur = layer.cornerRadius;
    NSNumber *last = objc_getAssociatedObject(v, kLastRKey);
    CGFloat sys;
    if (last && fabs(cur - last.doubleValue) < 0.5) {
        sys = [objc_getAssociatedObject(v, kSysRKey) doubleValue];
    } else {
        sys = cur;
        objc_setAssociatedObject(v, kSysRKey, @(cur), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    CGFloat r = TargetRadius(kind, b.size);
    if (kind != CCKindRound && kind != CCKindSlider) {
        // not for 2 x 2 tiles: a stock 28.5 template inside a container at the user's radius is a double corner
        BOOL big = b.size.width >= 100.0 && b.size.width < 200.0 && fabs(b.size.width - b.size.height) < 12.0;
        r = MIN(MIN(b.size.width, b.size.height) / 2.0, big ? r : MAX(r, sys));
    }
    objc_setAssociatedObject(v, kLastRKey, @(r), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(v, kStyledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(v, kKindKey, @(kind), OBJC_ASSOCIATION_RETAIN_NONATOMIC);   // for the late restyle

    layer.cornerCurve   = GlassCurve(b.size, r);
    layer.cornerRadius  = r;
    if ((kind == CCKindModule || kind == CCKindContainer || kind == CCKindModuleFill) &&
        b.size.width >= 100.0 && b.size.width < 200.0 && fabs(b.size.width - b.size.height) < 12.0)
        MatchInnerRadii(v, v, r, 0);
    layer.masksToBounds = YES;
    layer.borderWidth   = 0.0;

    BOOL darkUI = IsDarkUI(v);
    SetMaterialAlpha(v, 0, opaque ? 1.0 : (darkUI ? gMatAlpha : MAX(gMatAlpha, 0.6)));
        BOOL glassWanted = gIsoGlass && !opaque;
    SyncGlass(v, kind, r, darkUI, glassWanted);
    BOOL glassOn = glassWanted && gRefract && GlassRendererReady();

    if (kind == CCKindModuleFill) {
        CGFloat ft = opaque ? 0.55 : (glassOn ? 0.0 : (darkUI ? gEffTint * 0.2 : gEffTint * 0.85));
        v.backgroundColor = ft > 0.001 ? [gFillColor colorWithAlphaComponent:ft] : nil;
        ApplyExtraBlur(v, b);
    }

    if (kind == CCKindModule) {
        StyleOnFillsTop(v, r, darkUI);
        LiftSecondaryLabels(v, !OnFillVisible(v, 0), 0);
        DumpTileChain(v);
    }
    else if (kind == CCKindRound) DumpViewOnce(v, r, "round");

    // Diagnostics isolation: decor off leaves glass only, glass off leaves decor only, both off is
    // stock. That is how a wrong-looking tile gets bisected on the phone.
    BOOL decorOn = gIsoDecor && !opaque;
    // the page-high container behind a page of tiles has no rim: each tile draws its own
    if ((kind == CCKindContainer || kind == CCKindModuleFill) && v.window && lgIsPageHigh(b.size.height, v.window.bounds.size.height)) decorOn = NO;
    if (kind == CCKindSlider) { DumpViewOnce(v, r, "slider"); DumpTileChain(v); }
    if (kind == CCKindContainer && b.size.width > 100.0 && b.size.width < 200.0 && fabs(b.size.width - b.size.height) < 12.0) DumpTileChain(v);
    if ((kind == CCKindContainer || kind == CCKindModuleFill) && HoldsSliderOfSameShape(v, 0)) decorOn = NO;
    // The volume HUD lays its content out bigger than the slider view itself (47x147 in 35x111): a clip or
    // a rim at the view's own size is a second, smaller slider inside the first.
    if (kind == CCKindSlider)
        for (UIView *s in v.subviews)
            if (s.bounds.size.width > b.size.width + 4.0) {
                decorOn = NO;
                layer.masksToBounds = [objc_getAssociatedObject(v, kSysMasksKey) boolValue];
                break;
            }
    if (decorOn) ApplyDecor(v, b, r);
    else HideDecor(v);

    if (!gTracked) gTracked = [NSHashTable weakObjectsHashTable];
    [gTracked addObject:v];

    if (kind == CCKindContainer) { DecorateMenus(v); DumpExpanded(v); StartMenuWatch(v); }
    ReportStyle(v, profile, r, glassOn, decorOn);
    LGCalibrate(v, r);
    PerfAdd("style", PerfNowMS() - perfStart);
}

// Style everything we have styled once more, with the geometry it has now. On the first open of
// Control Center the modules are styled while the page is still being sized (page 1 starts at its
// pre-open bounds), and the open animation only changes transforms afterwards, so the layout hooks
// never run again on those views. The pager calls this once it has settled (ScheduleStyleSettle).
static void RestyleTrackedGeom(void) {
    if (!gEnabled || !gTracked) return;
    for (UIView *v in gTracked.allObjects) {
        if (!v.window) continue;
        NSNumber *k = objc_getAssociatedObject(v, kKindKey);
        if (k) ApplyStyle(v, (CCKind)k.integerValue);
    }
}

// CCUI occasionally resets its own corner radius right after the view lands in a
// window, so re-apply once shortly afterwards.
// A slider's own layout runs before its children's: the glass over the track was left at the size the volume
// HUD had while it was still growing, a second small slider inside the first. One more pass, after them.
static void SettleSlider(UIView *v) {
    static const void *kSettleKey = &kSettleKey;
    if (!v.window || objc_getAssociatedObject(v, kSettleKey)) return;
    objc_setAssociatedObject(v, kSettleKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIView *weak = v;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *strong = weak;
        if (!strong) return;
        ApplyStyle(strong, CCKindSlider);
        static BOOL dumpPending;
        DumpWindowLater(strong.window, [NSString stringWithFormat:@"ios26ccstyle-tree-slider-%@.txt",
                                        NSStringFromClass(strong.window.class)], &dumpPending);   // the volume HUD: no touch
        objc_setAssociatedObject(strong, kSettleKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    });
}

static void ScheduleReapply(UIView *v, CCKind kind) {
    if (!v.window) return;
    __weak UIView *weak = v;
    const double delays[] = { 0.12, 0.45 };   // second pass catches menu content added after expansion
    for (int i = 0; i < 2; i++) {
        if (i == 1 && kind != CCKindContainer && kind != CCKindModule) break;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIView *strong = weak;
            if (strong) ApplyStyle(strong, kind);
        });
    }
}

// MARK: - Hooks ---------------------------------------------------------------

// Which hooks installed and which did not, with the reason. A tile that never changes is very often a
// hook that never landed, and finding that out from a view dump costs hours; the report says it outright
// and lands next to the other diagnostics at launch (ios26ccstyle-hooks.txt).
static NSMutableString *gHookReport;   // written from the constructor, main thread only

static void LGRecordHook(const char *className, const char *selName, const char *state) {
    if (!gHookReport) gHookReport = [NSMutableString string];
    [gHookReport appendFormat:@"%s %s %s\n", className, selName, state];
}

static BOOL InstallHook(const char *className, SEL sel, IMP replacement, IMP *original) {
    Class cls = objc_getClass(className);
    if (!cls) { LGRecordHook(className, sel_getName(sel), "missing class"); return NO; }
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { LGRecordHook(className, sel_getName(sel), "missing selector"); return NO; }

    IMP orig = method_getImplementation(m);
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) {
        // The class implements the method itself: swap it in place.
        orig = method_setImplementation(m, replacement);
    }
    *original = orig;
    LGRecordHook(className, sel_getName(sel), orig ? "ok" : "no original");
    return orig != NULL;
}

// The hooked classes are a hierarchy (CCUIButtonModuleView is a CCUIControlTemplateView,
// CCUISteppedSliderView a CCUIContinuousSliderView, CCUIPowerButton/CCUIAccessoryButton are
// CCUIRoundButtons), so one layout pass runs both the subclass hook and the inherited superclass
// hook and every tile was styled twice per pass. The inner hook now only lets the system lay out;
// the outermost one applies the style, once.
#define DEFINE_HOOKS(TAG, KIND)                                                     \
    static void (*orig_layout_##TAG)(UIView *, SEL);                                \
    static void new_layout_##TAG(UIView *self, SEL _cmd) {                          \
        BOOL outer = objc_getAssociatedObject(self, kHookBusyKey) == nil;           \
        if (outer) objc_setAssociatedObject(self, kHookBusyKey, @YES,               \
                                            OBJC_ASSOCIATION_RETAIN_NONATOMIC);     \
        orig_layout_##TAG(self, _cmd);                                              \
        if (!outer) return;                                                         \
        objc_setAssociatedObject(self, kHookBusyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); \
        ApplyStyle(self, KIND);                                                     \
        if (KIND == CCKindSlider) SettleSlider(self);                               \
    }                                                                               \
    static void (*orig_window_##TAG)(UIView *, SEL);                                \
    static void new_window_##TAG(UIView *self, SEL _cmd) {                          \
        BOOL outer = objc_getAssociatedObject(self, kHookBusyKey) == nil;           \
        if (outer) objc_setAssociatedObject(self, kHookBusyKey, @YES,               \
                                            OBJC_ASSOCIATION_RETAIN_NONATOMIC);     \
        orig_window_##TAG(self, _cmd);                                              \
        if (!outer) return;                                                         \
        objc_setAssociatedObject(self, kHookBusyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); \
        ApplyStyle(self, KIND);                                                     \
        ScheduleReapply(self, KIND);                                                \
    }                                                                               \
    static void Install_##TAG(const char *cls) {                                    \
        IMP o1 = NULL, o2 = NULL;                                                   \
        if (InstallHook(cls, @selector(layoutSubviews),                             \
                        (IMP)new_layout_##TAG, &o1)) {                              \
            orig_layout_##TAG = (void (*)(UIView *, SEL))o1;                        \
        }                                                                           \
        if (InstallHook(cls, @selector(didMoveToWindow),                            \
                        (IMP)new_window_##TAG, &o2)) {                              \
            orig_window_##TAG = (void (*)(UIView *, SEL))o2;                        \
        }                                                                           \
    }

// MARK: - Motion (iOS 27 style springs) ----------------------------------------
// Animations are added to the layer only (never the model transform), so Control Center's own
// transforms and expansion animations keep working and the layer always settles back by itself.

static CASpringAnimation *Spring(NSString *keyPath, double from, double to, double damping, double stiffness) {
    CASpringAnimation *a = [CASpringAnimation animationWithKeyPath:keyPath];
    a.fromValue = @(from); a.toValue = @(to);
    a.mass = 1.0; a.damping = damping; a.stiffness = stiffness; a.initialVelocity = 0;
    a.duration = a.settlingDuration;
    return a;
}

static double CurrentScale(UIView *v) {
    CALayer *p = v.layer.presentationLayer ?: v.layer;
    return [[p valueForKeyPath:@"transform.scale"] doubleValue] ?: 1.0;
}

// The scale spring that is running on a layer: where it started, where it goes, when, and its constants.
// A new spring starts from the on-screen value (CurrentScale) and from the velocity this one has right now,
// so reversing a press half way does not stop dead and start again: that was a visible stall.
static const void *kScaleSpringKey = &kScaleSpringKey;

static double ScaleSpringVelocity(CALayer *layer) {
    NSArray *st = objc_getAssociatedObject(layer, kScaleSpringKey);
    if (st.count < 5) return 0.0;
    double from = [st[0] doubleValue], to = [st[1] doubleValue], t = CACurrentMediaTime() - [st[2] doubleValue];
    double c = [st[3] doubleValue], k = [st[4] doubleValue];
    if (t < 0 || t > 3.0) return 0.0;
    double w = sqrt(k), z = c / (2.0 * w), A = from - to;
    if (z < 1.0) {
        double wd = w * sqrt(1.0 - z * z);
        return -A * exp(-z * w * t) * (w * w / wd) * sin(wd * t);
    }
    return -A * w * w * t * exp(-w * t);   // critically damped; faster than that is close enough
}

// Starts (or re-targets) the scale spring on a layer. fill: hold the end value while a finger is down.
static void ScaleTo(UIView *v, NSString *key, double to, double damping, double stiffness, BOOL fill) {
    double now = CurrentScale(v);
    double vel = ScaleSpringVelocity(v.layer);
    // the initial velocity is in value units per second; keep it to what a finger could cause
    vel = MAX(-4.0, MIN(4.0, vel));
    CASpringAnimation *a = Spring(@"transform.scale", now, to, damping, stiffness);
    a.initialVelocity = vel;
    a.duration = a.settlingDuration;
    if (fill) { a.fillMode = kCAFillModeForwards; a.removedOnCompletion = NO; }
    [v.layer addAnimation:a forKey:key];
    objc_setAssociatedObject(v.layer, kScaleSpringKey, @[@(now), @(to), @(CACurrentMediaTime()), @(damping), @(stiffness)],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Damping ratio = damping / (2 * sqrt(stiffness)): 0.83 under the finger (no overshoot while it is still
// moving the tile), about 0.6 on release (one soft settle, as in the reference).
static void MotionPress(UIView *v, double target, BOOL down) {
    if (!MotionAllowed()) {
        // Motion went off while a finger was down: do not leave the tile held at its pressed scale.
        [v.layer removeAnimationForKey:@"xc.press"];
        return;
    }
    if (down) ScaleTo(v, @"xc.press", target, 34, 420, YES);
    else ScaleTo(v, @"xc.press", 1.0, 19, 260, NO);   // the model value is 1, so the layer ends there
}

// MARK: Whole-tile press -------------------------------------------------------------------
// The view that receives a touch is rarely the whole tile. On most tiles the glass and the rim sit next to
// the touched control view, so scaling that view only squeezed the label, the icon and a toggle's white
// fill while the glass stayed where it was: only the tiles that carry their own glass seemed to bounce.
// The press is driven from the window instead. The tile is the view that holds the tile's glass, and that
// view is scaled, so glass, rim, fill and content move together on every kind of tile.

static const void *kPressTokenKey = &kPressTokenKey;
static NSUInteger gPressToken;

@interface XCPress : NSObject
@property (nonatomic, weak) UIView *root;
@property (nonatomic) CGPoint start;
@property (nonatomic) BOOL slider, done;
@end
@implementation XCPress
@end

static NSMapTable<UITouch *, XCPress *> *gPresses;

// The nearest view at or above `v` that holds a glass as large as itself.
static UIView *GlassOwnerOf(UIView *v, int maxUp) {
    int n = 0;
    for (UIView *a = v; a && n <= maxUp; a = a.superview, n++) {
        CGSize as = a.bounds.size;
        for (UIView *s in a.subviews) {
            if (![s isKindOfClass:XCGlassView.class]) continue;
            CGSize gs = s.bounds.size;
            if (fabs(as.width - gs.width) < 3.0 && fabs(as.height - gs.height) < 3.0) return a;
        }
    }
    return nil;
}

// Tile-sized: pills, small squares, sliders. Expanded panels and the big media page are not tiles.
static BOOL TileFits(CGSize s) {
    return MIN(s.width, s.height) <= 150.0 && s.width * s.height <= 299.0 * 150.0;
}

// In edit mode (and in an expanded module) the stock outline view behind the content is visible.
static BOOL TileInEditMode(UIView *root) {
    UIView *c = root;
    for (int i = 0; c && i < 5; i++, c = c.superview)
        if ([NSStringFromClass(c.class) isEqualToString:@"CCUIContentModuleContentContainerView"]) break;
    if (!c) return NO;
    for (UIView *s in c.superview.subviews)
        if ([NSStringFromClass(s.class) isEqualToString:@"CCUIContentModuleBackgroundView"] && s.alpha > 0.05) return YES;
    return NO;
}

// The whole tile around a view: the module's content container when it is tile-sized (it carries the rim
// and holds the glass or the template that does), else the view that holds the glass (the tiles of the
// connectivity page share one big container and carry their own glass and rim).
static UIView *TileRootFor(UIView *v) {
    static Class cont;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cont = NSClassFromString(@"CCUIContentModuleContentContainerView"); });
    int n = 0;
    for (UIView *a = v; a && n < 10 && cont; a = a.superview, n++) {
        if ([a isKindOfClass:cont]) {
            if (TileFits(a.bounds.size)) return a;
            break;
        }
    }
    UIView *g = GlassOwnerOf(v, 8);
    return (g && TileFits(g.bounds.size)) ? g : nil;
}

static NSString *ChainText(UIView *v, int n) {
    NSMutableArray *a = [NSMutableArray array];
    for (UIView *x = v; x && n-- > 0; x = x.superview) [a addObject:NSStringFromClass(x.class)];
    return [a componentsJoinedByString:@" < "];
}

static void PressLog(NSString *line) {
    if (!gDebugDump) return;
    static NSMutableArray *lines;
    if (!lines) lines = [NSMutableArray array];
    [lines addObject:line];
    if (lines.count > 60) [lines removeObjectAtIndex:0];
    LGWriteDiagnostic(@"ios26ccstyle-press.txt", [lines componentsJoinedByString:@"\n"]);
}

// The view to scale for a touch that landed on `hit`, with the scale it presses to. nil: not a tile.
// A touch inside an open list card is a touch on a row: the card and the panel around it do not squeeze.
static BOOL InOpenMenuCard(UIView *hit) {
    int n = 0;
    for (UIView *a = hit; a && n < 14; a = a.superview, n++)
        for (UIView *s in a.subviews)
            if ([s isKindOfClass:XCMenuCardView.class] && !s.hidden && s.window) return YES;
    return NO;
}

static UIView *PressTarget(UIView *hit, double *scale, BOOL *slider) {
    if (InOpenMenuCard(hit)) return nil;
    static Class sliderCls, roundCls, buttonCls, templateCls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sliderCls = NSClassFromString(@"CCUIContinuousSliderView");
        roundCls = NSClassFromString(@"CCUIRoundButton");
        buttonCls = NSClassFromString(@"CCUIButtonModuleView");
        templateCls = NSClassFromString(@"CCUIControlTemplateView");
    });
    *slider = NO;
    UIView *root = TileRootFor(hit);
    if (root) {
        if (TileInEditMode(root)) return nil;
        CGSize s = root.bounds.size;
        BOOL sl = NO;
        int n = 0;
        for (UIView *a = hit; a && a != root.superview && n < 10 && sliderCls; a = a.superview, n++)
            if ([a isKindOfClass:sliderCls]) { sl = YES; break; }
        *slider = sl;
        double md = MIN(s.width, s.height);
        if (sl) *scale = 1.04;
        else if (gPressGrow) *scale = 1.0 + MIN(0.10, MAX(0.04, 7.0 / md));   // iOS 26: the glass swells under the finger
        else *scale = md > 100.0 ? 0.96 : (fabs(s.width - s.height) < 6.0 ? 0.93 : 0.95);
        return root;
    }
    // No glass to carry along (the top buttons) or not a tile: the stock buttons keep a squeeze of their own.
    int n = 0;
    for (UIView *a = hit; a && n < 4; a = a.superview, n++) {
        if (roundCls && [a isKindOfClass:roundCls]) { *scale = 0.9; return a; }
        if (buttonCls && [a isKindOfClass:buttonCls]) { *scale = 0.93; return a; }
        if (templateCls && [a isKindOfClass:templateCls]) { *scale = 0.95; return a; }
    }
    return nil;
}

static void PressUp(UIView *root);

static void PressDown(UIView *root, double target, BOOL slider) {
    MotionPress(root, target, YES);
    NSNumber *tok = @(++gPressToken);
    objc_setAssociatedObject(root, kPressTokenKey, tok, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // never stay squeezed if the end of the touch is missed (the page closes under the finger, say)
    __weak UIView *guard = root;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((slider ? 20.0 : 2.5) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *r = guard;
        if (r && [objc_getAssociatedObject(r, kPressTokenKey) isEqual:tok]) PressUp(r);
    });
    if (slider) return;
    // iOS lets the squeeze ease off while the finger stays down (and the module's long press then expands it)
    __weak UIView *weak = root;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *r = weak;
        if (!r || ![objc_getAssociatedObject(r, kPressTokenKey) isEqual:tok]) return;
        ScaleTo(r, @"xc.press", 1.0 + (target - 1.0) * 0.65, 22, 180, YES);
    });
}

static void PressUp(UIView *root) {
    objc_setAssociatedObject(root, kPressTokenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    MotionPress(root, 1.0, NO);
}

static void PressEvent(UIWindow *w, UIEvent *e) {
    if (!gPresses) gPresses = [NSMapTable weakToStrongObjectsMapTable];
    for (UITouch *t in [e touchesForWindow:w]) {
        switch (t.phase) {
            case UITouchPhaseBegan: {
                UIView *hit = t.view ?: [w hitTest:[t locationInView:w] withEvent:e];
                if (!hit) break;
                double scale = 1.0; BOOL slider = NO;
                UIView *root = PressTarget(hit, &scale, &slider);
                if (!root) {
                    if (gDebugDump && [ChainText(hit, 12) containsString:@"CCUI"])
                        PressLog([NSString stringWithFormat:@"%.2f no tile: %@", CACurrentMediaTime(), ChainText(hit, 8)]);
                    break;
                }
                XCPress *p = [XCPress new];
                p.root = root; p.start = [t locationInView:w]; p.slider = slider;
                [gPresses setObject:p forKey:t];
                PressDown(root, scale, slider);
                if (gDebugDump)
                    PressLog([NSString stringWithFormat:@"%.2f press %@ %@ -> %.2f%@  (hit %@)", CACurrentMediaTime(),
                              NSStringFromClass(root.class), NSStringFromCGSize(root.bounds.size), scale, slider ? @" slider" : @"", ChainText(hit, 5)]);
                break;
            }
            case UITouchPhaseMoved: {
                XCPress *p = [gPresses objectForKey:t];
                if (!p || p.done || p.slider || !p.root) break;
                CGPoint l = [t locationInView:w];
                if (hypot(l.x - p.start.x, l.y - p.start.y) > 14.0) { p.done = YES; PressUp(p.root); }   // a scroll or a drag took over
                break;
            }
            case UITouchPhaseEnded:
            case UITouchPhaseCancelled: {
                XCPress *p = [gPresses objectForKey:t];
                if (!p) break;
                [gPresses removeObjectForKey:t];
                if (!p.done && p.root) PressUp(p.root);
                break;
            }
            default: break;
        }
    }
}

static void MenuNoteTouch(UIWindow *w, UIEvent *e);
static void MenuRowTouch(UIWindow *w, UIEvent *e);
static void (*orig_win_sendEvent)(UIWindow *, SEL, UIEvent *);
static void new_win_sendEvent(UIWindow *self, SEL _cmd, UIEvent *e) {
    if (e.type == UIEventTypeTouches) { MenuNoteTouch(self, e); MenuRowTouch(self, e); }
    if (e.type == UIEventTypeTouches && gDebugDump && [NSStringFromClass(self.class) containsString:@"ControlCenter"]) {
        static BOOL dumpPending;
        for (UITouch *t in [e touchesForWindow:self])
            if (t.phase == UITouchPhaseEnded) DumpWindowLater(self, @"ios26ccstyle-tree-touch.txt", &dumpPending);
    }
    if (MotionAllowed() && e.type == UIEventTypeTouches) PressEvent(self, e);
    orig_win_sendEvent(self, _cmd, e);
}


// iOS 26 interactive glass: a soft white light blooms under the finger on the brightness and volume
// sliders, below their content, and fades when the finger lifts.
static CALayer *GlowLayer(UIView *v) {
    for (CALayer *l in v.layer.sublayers) if ([l.name isEqualToString:@"xc.touchglow"]) return l;
    return nil;
}

static void GlowShow(UIView *v, CGPoint p) {
    CGSize sz = v.bounds.size;
    CALayer *clip = GlowLayer(v);
    if (!clip) {
        clip = [CALayer layer];
        clip.name = @"xc.touchglow";
        clip.masksToBounds = YES;
        clip.opacity = 0;
        CAGradientLayer *g = [CAGradientLayer layer];
        g.type = kCAGradientLayerRadial;
        g.startPoint = CGPointMake(0.5, 0.5);
        g.endPoint = CGPointMake(1.0, 1.0);
        g.locations = @[@0.0, @0.5, @1.0];
        g.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:0.34].CGColor, (id)[UIColor colorWithWhite:1.0 alpha:0.12].CGColor, (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
        [clip addSublayer:g];
        [v.layer insertSublayer:clip atIndex:0];
    }
    CGFloat rad = v.layer.cornerRadius > 0 ? v.layer.cornerRadius : MIN(MIN(sz.width, sz.height) * 0.5, gMaxRadius);
    clip.frame = v.bounds;
    clip.cornerRadius = MIN(rad, MIN(sz.width, sz.height) * 0.5);
    clip.cornerCurve = kCACornerCurveContinuous;
    CGFloat R = MAX(80.0, MIN(140.0, MAX(sz.width, sz.height) * 0.75));
    CAGradientLayer *g = (CAGradientLayer *)clip.sublayers.firstObject;
    g.bounds = CGRectMake(0, 0, R * 2, R * 2);
    g.position = p;
    [clip removeAnimationForKey:@"xc.glowout"];
    clip.opacity = 1;
    CABasicAnimation *in = [CABasicAnimation animationWithKeyPath:@"opacity"];
    in.fromValue = @0; in.toValue = @1; in.duration = 0.08;
    [clip addAnimation:in forKey:@"xc.glowin"];
    CABasicAnimation *bloom = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    bloom.fromValue = @0.55; bloom.toValue = @1.0; bloom.duration = 0.28;
    bloom.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [g addAnimation:bloom forKey:@"xc.bloom"];
}

static void GlowHide(CALayer *clip) {
    CABasicAnimation *out = [CABasicAnimation animationWithKeyPath:@"opacity"];
    out.fromValue = @(clip.presentationLayer ? clip.presentationLayer.opacity : 1.0f);
    out.toValue = @0; out.duration = 0.55;
    out.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    clip.opacity = 0;
    [clip addAnimation:out forKey:@"xc.glowout"];
}

static void TouchGlow(UIView *v, NSSet *touches, BOOL down) {
    static Class slider;   // brightness is a CCUIContinuousSliderView, volume is a subclass of it (MRUContinuousSliderView)
    if (!slider) slider = objc_getClass("CCUIContinuousSliderView");
    if (!MotionAllowed() || !slider || ![v isKindOfClass:slider]) return;
    if (v.bounds.size.width < 20 || v.bounds.size.height < 20) return;
    CALayer *clip = GlowLayer(v);
    if (down) {
        UITouch *t = touches.anyObject;
        if (t) GlowShow(v, [t locationInView:v]);
    } else if (clip && clip.opacity > 0) {
        GlowHide(clip);
    }
}

static const void *kWasOnKey = &kWasOnKey;

// iOS 26: a soft band of light sweeps across a glass tile as it switches on.
static void Shimmer(UIView *v) {
    CGSize sz = v.bounds.size;
    if (sz.width < 30 || sz.height < 30) return;
    CAGradientLayer *g = [CAGradientLayer layer];
    g.name = @"xc.shimmer";
    g.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor, (id)[UIColor colorWithWhite:1.0 alpha:0.5].CGColor, (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
    g.locations = @[@0.0, @0.5, @1.0];
    g.startPoint = CGPointMake(0.0, 0.35);
    g.endPoint = CGPointMake(1.0, 0.65);
    g.zPosition = 1001;
    CGFloat w = sz.width * 0.55;
    g.bounds = CGRectMake(0, 0, w, sz.height * 1.4);
    g.position = CGPointMake(sz.width + w * 0.5, sz.height * 0.5);
    [v.layer addSublayer:g];
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"position.x"];
    a.fromValue = @(-w * 0.5);
    a.toValue = @(sz.width + w * 0.5);
    a.duration = 0.6;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{ [g removeFromSuperlayer]; }];
    [g addAnimation:a forKey:@"xc.shimmer"];
    [CATransaction commit];
}

// A toggle turning on pops: a quick overshoot spring, like the iOS 27 tiles.
static void MotionToggle(UIView *v, BOOL on) {
    NSNumber *was = objc_getAssociatedObject(v, kWasOnKey);
    objc_setAssociatedObject(v, kWasOnKey, @(on), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!MotionAllowed() || !was || was.boolValue == on) return;
    UIView *tile = TileRootFor(v);   // the whole tile pops, not the fill alone
    if (!tile || TileInEditMode(tile)) tile = v;
    double from = on ? 0.9 : 1.06;
    if (gPressGrow) {   // the tile is swollen under the finger: carry on from there, no jump
        from = CurrentScale(tile);
        if (fabs(from - 1.0) < 0.02) from = on ? 1.07 : 0.96;
    }
    // same key as the press, so the pop replaces a running press instead of fighting it
    CASpringAnimation *pop = Spring(@"transform.scale", from, 1.0, 18, 240);
    [tile.layer addAnimation:pop forKey:@"xc.press"];
    objc_setAssociatedObject(tile.layer, kScaleSpringKey, @[@(from), @1.0, @(CACurrentMediaTime()), @18, @240],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (on && gShimmer) Shimmer(v);
}


static BOOL OnFillVisible(UIView *v, int depth) {
    if (depth > 3) return NO;
    for (UIView *s in v.subviews) {
        if (LooksLikeOnFill(s, v.bounds.size)) return s.alpha > 0.5 && !s.hidden;
        if (s.subviews.count && OnFillVisible(s, depth + 1)) return YES;
    }
    return NO;
}

// A toggle flips its label colour and fill after the touch, with no layout pass of ours in between.
static void TouchRefresh(UIView *v) {
    // a subclass hook that inherits the template's hook would ask twice for one lift of the finger
    static __weak UIView *last;
    static CFTimeInterval lastAt;
    CFTimeInterval now = CACurrentMediaTime();
    if (v == last && now - lastAt < 0.01) return;
    last = v;
    lastAt = now;
    NSString *n = NSStringFromClass(v.class);
    if (![n isEqualToString:@"CCUIControlTemplateView"] && ![n isEqualToString:@"CCUIButtonModuleView"]) return;
    __weak UIView *weak = v;
    const double delays[] = { 0.15, 0.4, 0.9 };
    for (int i = 0; i < 3; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIView *strong = weak;
            if (strong) ApplyStyle(strong, CCKindModule);
        });
    }
}

#define DEFINE_TOUCH_HOOKS(TAG, TARGET)                                                       \
    static void (*orig_tb_##TAG)(UIView *, SEL, NSSet *, UIEvent *);                          \
    static void (*orig_te_##TAG)(UIView *, SEL, NSSet *, UIEvent *);                          \
    static void (*orig_tc_##TAG)(UIView *, SEL, NSSet *, UIEvent *);                          \
    static void new_tb_##TAG(UIView *self, SEL _cmd, NSSet *t, UIEvent *e) { orig_tb_##TAG(self, _cmd, t, e); TouchGlow(self, t, YES); } \
    static void new_te_##TAG(UIView *self, SEL _cmd, NSSet *t, UIEvent *e) { orig_te_##TAG(self, _cmd, t, e); TouchGlow(self, t, NO); TouchRefresh(self); }  \
    static void new_tc_##TAG(UIView *self, SEL _cmd, NSSet *t, UIEvent *e) { orig_tc_##TAG(self, _cmd, t, e); TouchGlow(self, t, NO); }  \
    static void InstallTouch_##TAG(const char *cls) {                                         \
        IMP o = NULL;                                                                         \
        if (InstallHook(cls, @selector(touchesBegan:withEvent:), (IMP)new_tb_##TAG, &o)) orig_tb_##TAG = (void (*)(UIView *, SEL, NSSet *, UIEvent *))o;     \
        if (InstallHook(cls, @selector(touchesEnded:withEvent:), (IMP)new_te_##TAG, &o)) orig_te_##TAG = (void (*)(UIView *, SEL, NSSet *, UIEvent *))o;     \
        if (InstallHook(cls, @selector(touchesCancelled:withEvent:), (IMP)new_tc_##TAG, &o)) orig_tc_##TAG = (void (*)(UIView *, SEL, NSSet *, UIEvent *))o; \
    }


// MARK: - Stock animation finder -------------------------------------------------
// Records which Control Center views get which animations (class, key, key path, duration) so the
// stock expand / menu animations can be located and switched off. Only active with debug dump on.

// The stock module expand / collapse and menu animations are 0.4 s spring animations on position,
// bounds, corner radius and transform of every view involved. They are replaced in place by the
// same animation (same from/to values) with iOS 27 spring parameters, so the whole morph (panel,
// glass, sliders, menu rows) stays consistent and there is only one animation, not two.
static BOOL IsExpandContext(UIView *v) {
    for (UIView *a = v; a; a = a.superview) {
        NSString *n = NSStringFromClass(a.class);
        if ([n isEqualToString:@"CCUIContentModuleContentContainerView"] || [n hasPrefix:@"FCUI"] || [n hasPrefix:@"MRU"] ||
            [n isEqualToString:@"CCUIContentModuleBackgroundView"]) return YES;
    }
    return NO;
}

// Control Center's open / close springs (scale and fade of every tile, the status bar) live on views
// inside the icon list folder and the CC status bar, not in a module container. The page buttons stay stock.
static BOOL IsPageContext(UIView *v) {
    UIWindow *w = v.window;
    if (w && ![NSStringFromClass(w.class) containsString:@"ControlCenter"]) return NO;   // not the home screen
    int n = 0;
    for (UIView *a = v; a && n < 10; a = a.superview, n++) {
        NSString *c = NSStringFromClass(a.class);
        if ([c containsString:@"IconListFolderView"] || [c isEqualToString:@"CCUIStatusBar"]) return YES;
    }
    return NO;
}

// The full-screen dim / blur behind Control Center, and behind an expanded module, fades on a very
// short spring, so it is gone while the tiles are still fading out.
static BOOL IsCCBackdrop(UIView *v) {
    UIWindow *w = v.window;
    if (!w) return NO;
    CGSize ws = w.bounds.size, s = v.bounds.size;
    if (s.width < ws.width * 0.9 || s.height < ws.height * 0.9) return NO;
    NSString *n = NSStringFromClass(v.class);
    if ([n containsString:@"IconList"] || [n containsString:@"ScrollView"]) return NO;
    BOOL bg = [n containsString:@"Material"] || [n containsString:@"Backdrop"] || [n containsString:@"Blur"] ||
              [n containsString:@"Background"] || [n isEqualToString:@"UIVisualEffectView"];
    if (!bg) return NO;
    int d = 0;
    for (UIView *a = v; a && d < 8; a = a.superview, d++) if ([NSStringFromClass(a.class) hasPrefix:@"CCUI"]) return YES;
    return [NSStringFromClass(w.class) containsString:@"ControlCenter"];
}

static CAAnimation *RetuneStockSpring(CALayer *layer, CAAnimation *anim) {
    if (!MotionAllowed()) return anim;
    BOOL spring = [anim isKindOfClass:CASpringAnimation.class];
    if (!spring && ![anim isKindOfClass:CABasicAnimation.class]) return anim;
    NSString *kp = ((CAPropertyAnimation *)anim).keyPath;
    if (([kp isEqualToString:@"opacity"] || [kp hasPrefix:@"filters."]) && anim.duration <= 0.6) {
        id bd = layer.delegate;
        if ([bd isKindOfClass:UIView.class] && IsCCBackdrop(bd)) {
            CAAnimation *c = [anim copy];
            if (spring) {
                CASpringAnimation *sa = (CASpringAnimation *)c;
                sa.mass = 1.0; sa.stiffness = 150.0; sa.damping = 24.5;   // critically damped, ~0.4 s
                sa.duration = sa.settlingDuration;
            } else {
                c.duration = 0.4;
            }
            return c;
        }
    }
    if (!spring) return anim;
    BOOL page = anim.duration > 0.55 && anim.duration <= 1.6;
    if (!page && (anim.duration < 0.3 || anim.duration > 0.55)) return anim;
    id del = layer.delegate;
    if (![del isKindOfClass:UIView.class]) return anim;
    if (page) {
        // open / close: the stock curve, played faster (stock settles over 1-1.5 s)
        if (!([kp isEqualToString:@"transform"] || [kp isEqualToString:@"opacity"] || [kp isEqualToString:@"position"]) || !IsPageContext(del)) return anim;
        CASpringAnimation *c = [anim copy];
        c.speed = anim.speed * gPageSpeed;
        return c;
    }
    static NSSet *ok;
    if (!ok) ok = [NSSet setWithArray:@[@"position", @"bounds.size", @"bounds.origin", @"bounds", @"cornerRadius", @"transform"]];
    if (![ok containsObject:kp] || !IsExpandContext(del)) return anim;
    CASpringAnimation *c = [anim copy];
    c.mass = 1.0;
    c.stiffness = gSpringK;
    c.damping = gSpringD;
    c.duration = c.settlingDuration;
    return c;
}

// The rim / sheen layers we add are plain sublayers whose frame is set at layout time, so they
// jump to the final size while the view itself springs there (the ghost outlines). Give them the
// same spring on size and position as the view.
// The glass that replaces an MTMaterialView must animate exactly like it. Copy every stock property
// animation the material's layer receives onto the glass layer (same keyPath, same values), after
// syncing the glass model layer to the material's final model values.
static void MirrorToGlass(CALayer *layer, CAAnimation *anim) {
    if (![anim isKindOfClass:CAPropertyAnimation.class]) return;
    UIView *dv = (UIView *)layer.delegate;
    if (![dv isKindOfClass:UIView.class] || ![NSStringFromClass(dv.class) containsString:@"MTMaterialView"]) return;
    UIView *glass = objc_getAssociatedObject(dv, kGlassKey);
    if (!glass || [glass isKindOfClass:NSNull.class]) return;
    NSString *kp = ((CAPropertyAnimation *)anim).keyPath;
    static NSSet *ok;
    if (!ok) ok = [NSSet setWithArray:@[@"position", @"bounds.size", @"bounds.origin", @"bounds", @"cornerRadius", @"transform"]];
    if (!kp || ![ok containsObject:kp]) return;
    CALayer *gl = glass.layer;
    if (!CGRectEqualToRect(gl.bounds, layer.bounds)) gl.bounds = layer.bounds;
    if (!CGPointEqualToPoint(gl.position, layer.position)) gl.position = layer.position;
    CAAnimation *cp = [anim copy];
    cp.delegate = nil;                      // UIKit's bookkeeping belongs to the original only
    cp.removedOnCompletion = YES;           // never let a copied animation pin the glass at an old size
    cp.fillMode = kCAFillModeRemoved;
    // iOS 27: the glass shell trails the panel and settles slightly later
    if ([cp isKindOfClass:CASpringAnimation.class]) {
        CASpringAnimation *sp = (CASpringAnimation *)cp;
        sp.stiffness *= 0.6;
        sp.duration = sp.settlingDuration;   // a softer spring settles later: keep the old duration and it is cut off
    }
    if (cp.repeatCount > 0 || cp.autoreverses) return;
    [gl addAnimation:cp forKey:[@"xc.glass." stringByAppendingString:kp]];
}

static void FollowSizeAnimation(CALayer *layer, CAAnimation *anim) {
    MirrorToGlass(layer, anim);
    if (![anim isKindOfClass:CASpringAnimation.class]) return;
    CASpringAnimation *sa = (CASpringAnimation *)anim;
    if (![sa.keyPath isEqualToString:@"bounds.size"]) return;
    id fromV = sa.fromValue, toV = sa.toValue;
    if (![fromV isKindOfClass:NSValue.class] || ![toV isKindOfClass:NSValue.class]) return;
    if (strcmp([(NSValue *)fromV objCType], @encode(CGSize)) != 0) return;
    UIView *dv = (UIView *)layer.delegate;
    const void *k[6] = { kEdgesKey, kHotTLKey, kHotBRKey, kStreakKey, kSheenKey, kShadeKey };
    CGSize f = [fromV CGSizeValue], t = [toV CGSizeValue];
    for (int i = 0; i < 6; i++) {
        CALayer *l = objc_getAssociatedObject(dv, k[i]);
        if (![l isKindOfClass:CALayer.class] || l.hidden) continue;
        CASpringAnimation *c = [sa copy];
        c.delegate = nil;
        [l addAnimation:c forKey:@"xc.decor.size"];
        CASpringAnimation *p = [sa copy];
        p.delegate = nil;
        p.keyPath = @"position";
        p.fromValue = [NSValue valueWithCGPoint:CGPointMake(f.width / 2, f.height / 2)];
        p.toValue = [NSValue valueWithCGPoint:CGPointMake(t.width / 2, t.height / 2)];
        [l addAnimation:p forKey:@"xc.decor.pos"];
    }
}

// The layer hook is process-wide, so this runs for every animation SpringBoard adds, and layers can be
// animated off the main thread: the scratch buffer and the "already seen" set are shared, so the dump is
// serialised. With the view dumps on by default this path is live from the first frame of the home screen.
static os_unfair_lock gAnimLogLock = OS_UNFAIR_LOCK_INIT;

static void LogCCAnimation(UIView *v, CAAnimation *anim, NSString *key) {
    BOOL cc = NO;
    for (UIView *a = v; a && !cc; a = a.superview) {
        NSString *n = NSStringFromClass(a.class);
        cc = [n hasPrefix:@"CCUI"] || [n hasPrefix:@"ControlCenter"] ||
             [n containsString:@"ContextMenu"] || [n containsString:@"CCUIModule"];
    }
    if (!cc) return;

    static NSMutableSet *seen;
    static NSMutableString *acc;
    static int lines;
    os_unfair_lock_lock(&gAnimLogLock);
    if (!seen) { seen = [NSMutableSet set]; acc = [NSMutableString string]; }
    NSString *kp = [anim isKindOfClass:CAPropertyAnimation.class] ? ((CAPropertyAnimation *)anim).keyPath : @"-";
    NSString *sig = [NSString stringWithFormat:@"%@|%@|%@|%@", NSStringFromClass(v.class), key, kp, NSStringFromClass(anim.class)];
    if ([seen containsObject:sig] || lines > 160) { os_unfair_lock_unlock(&gAnimLogLock); return; }
    [seen addObject:sig]; lines++;
    NSString *parent = v.superview ? NSStringFromClass(v.superview.class) : @"-";
    [acc appendFormat:@"%@ (in %@) key=%@ keyPath=%@ %@ dur=%.2f size=%@\n", NSStringFromClass(v.class), parent, key, kp,
     NSStringFromClass(anim.class), anim.duration, NSStringFromCGSize(v.bounds.size)];
    LGWriteDiagnostic(@"ios26ccstyle-anim-log.txt", acc);
    os_unfair_lock_unlock(&gAnimLogLock);
}

static void (*orig_addAnimation)(CALayer *, SEL, CAAnimation *, NSString *);
static void new_addAnimation(CALayer *self, SEL _cmd, CAAnimation *anim, NSString *key) {
    // CALayer is hooked process-wide, so every animation in SpringBoard lands here: get out with
    // two flag tests when there is nothing to retune (motion off, tweak off, or our own keys).
    if (!pthread_main_np() || !gEnabled || (!MotionAllowed() && !gDebugDump) || [key hasPrefix:@"xc."]) {   // UIKit is read below
        orig_addAnimation(self, _cmd, anim, key);
        return;
    }
    CAAnimation *use = [key hasPrefix:@"xc."] ? anim : RetuneStockSpring(self, anim);
    orig_addAnimation(self, _cmd, use, key);
    if (MotionAllowed() && ![key hasPrefix:@"xc."] && [self.delegate isKindOfClass:UIView.class]) FollowSizeAnimation(self, use);
    if (!gDebugDump || [key hasPrefix:@"xc."]) return;
    id d = self.delegate;
    if (![d isKindOfClass:UIView.class]) return;
    LogCCAnimation((UIView *)d, anim, key);
}

// MARK: - Wi-Fi / Bluetooth lists --------------------------------------------
// The list that opens from a connectivity tile (networks, devices, the Focus modes ...) is a stock card:
// a material, a header with the module icon and title, a scrolling list of CCUIMenuModuleItemView rows
// and a settings row under a separator. The reference has the list alone: glass card, rows starting at
// the top, no header, no separators between rows, a pill for the row under the finger, the settings row
// left aligned under one faint line. The card's content view is laid out by its view controller; the
// layout is changed in a subclass of that view made at run time (the controller still does its own work
// first), so nothing depends on a controller class name.
static const void *kMenuRowAnimKey = &kMenuRowAnimKey;
static Class gMenuContentClass;
static CFTimeInterval gMenuTouchAt;   // the latest touch in Control Center: one on the tile after a close is a new open
static CGPoint gMenuTouchPoint;

static void MenuLog(NSString *line) {
    static NSMutableString *acc;
    if (!acc) acc = [NSMutableString string];
    [acc appendString:line];
    LGWriteDiagnostic(@"ios26ccstyle-menu-style.txt", acc);
}

static const void *kMenuStockKey = &kMenuStockKey;   // on the content: stock tiles hidden for its card
static const void *kMenuFadedKey = &kMenuFadedKey;   // on the content: panel view -> its opacity and touch flag before the card
static const void *kMenuCloseSeqKey = &kMenuCloseSeqKey;   // on the content: a restore runs only for the latest close
static const void *kMenuClosedAtKey = &kMenuClosedAtKey;
static const void *kMenuSrcKey  = &kMenuSrcKey;    // on the card's content view: where the tile is (window coordinates)
static const void *kMenuCardKey = &kMenuCardKey;   // on the card's content view: its XCMenuCardView
static const void *kMenuOpenKey = &kMenuOpenKey;   // set while the card is up
static const void *kMenuShownFooterKey = &kMenuShownFooterKey;   // on the content: a settings row the card unhid
static const void *kMenuHiddenKey = &kMenuHiddenKey; // on the content view: the views the card hid (given back when it closes)

static void MenuHide(UIView *content, UIView *v) {
    if (v.hidden) return;
    v.hidden = YES;
    NSHashTable *t = objc_getAssociatedObject(content, kMenuHiddenKey);
    if (!t) { t = [NSHashTable weakObjectsHashTable]; objc_setAssociatedObject(content, kMenuHiddenKey, t, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    [t addObject:v];
}

// Only the Wi-Fi and Bluetooth lists get the card; every other module's long-press menu stays stock.
static BOOL IsListMenu(UIView *v) {
    for (UIResponder *r = v; r; r = r.nextResponder) {
        if (![r isKindOfClass:UIViewController.class]) continue;
        NSString *n = NSStringFromClass(r.class).lowercaseString;
        if ([n containsString:@"bluetooth"] || [n containsString:@"wifi"]) return YES;
    }
    static int missed;
    if (missed < 4) {
        NSMutableString *c = [NSMutableString stringWithString:@"not a Wi-Fi/Bluetooth list:"];
        for (UIResponder *r = v; r; r = r.nextResponder)
            if ([r isKindOfClass:UIViewController.class]) [c appendFormat:@" %@", NSStringFromClass(r.class)];
        missed++;
        MenuLog([c stringByAppendingString:@"\n"]);
    }
    return NO;
}

// The stock card is centred on screen; the list belongs at its tile. The module's panel (or the holder
// around it) is moved there by its centre. Where the content really is gets measured every frame while the
// list is up: the stock open lays the holder out again after us, which put the card back in the middle.
static const void *kMenuPlaceKey = &kMenuPlaceKey;   // on the content view: its XCPlace

@interface XCPlace : NSObject
@property (nonatomic, weak) UIView *content, *shell;
@property (nonatomic) CGPoint want, stock, set;   // wanted content centre (window); the shell's centre as stock left it, and as we did
@property (nonatomic) BOOL moved;
@property (nonatomic, strong) CADisplayLink *link;
- (void)apply;
- (void)tick;
@end

@implementation XCPlace
- (void)apply {
    UIView *content = self.content, *shell = self.shell;
    if (!content.window || !shell.superview) return;
    for (NSString *k in shell.layer.animationKeys.copy)
        if ([k hasPrefix:@"position"] || [k hasPrefix:@"transform"]) [shell.layer removeAnimationForKey:k];
    CGPoint is = [content.superview convertPoint:content.center toView:nil];
    CGPoint a = [shell.superview convertPoint:self.want fromView:nil];
    CGPoint b = [shell.superview convertPoint:is fromView:nil];
    CGPoint cur = shell.center;
    if (!self.moved || fabs(cur.x - self.set.x) > 0.5 || fabs(cur.y - self.set.y) > 0.5) self.stock = cur;
    if (fabs(a.x - b.x) < 0.5 && fabs(a.y - b.y) < 0.5) return;
    shell.center = CGPointMake(cur.x + a.x - b.x, cur.y + a.y - b.y);
    self.set = shell.center;
    self.moved = YES;
}
- (void)tick {
    if (!self.content || !objc_getAssociatedObject(self.content, kMenuOpenKey)) { [self.link invalidate]; self.link = nil; return; }
    [self apply];
}
@end

static void MenuUnshift(UIView *content) {
    XCPlace *p = objc_getAssociatedObject(content, kMenuPlaceKey);
    if (!p) return;
    [p.link invalidate];
    p.link = nil;
    UIView *shell = p.shell;   // only if it is still where we left it: otherwise the stock layout has placed it
    if (p.moved && shell && fabs(shell.center.x - p.set.x) < 0.5 && fabs(shell.center.y - p.set.y) < 0.5) shell.center = p.stock;
    objc_setAssociatedObject(content, kMenuPlaceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// `origin` is where the content view's top left belongs, in window coordinates.
static void MenuPlace(UIView *content, CGSize ws, CGPoint origin) {
    UIView *shell = content.superview;
    if (!shell) return;
    while (shell.superview.superview && shell.superview.bounds.size.width < ws.width - 12.0 &&
           shell.superview.bounds.size.height < ws.height * 0.85) shell = shell.superview;
    XCPlace *p = objc_getAssociatedObject(content, kMenuPlaceKey);
    if (p && p.shell != shell) { MenuUnshift(content); p = nil; }
    if (!p) {
        p = [XCPlace new];
        p.content = content;
        p.shell = shell;
        objc_setAssociatedObject(content, kMenuPlaceKey, p, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        static int told;
        if (told++ < 8) MenuLog([NSString stringWithFormat:@"place: move %@ %@\n", NSStringFromClass(object_getClass(shell)), NSStringFromCGRect(shell.frame)]);
    }
    p.want = CGPointMake(origin.x + content.bounds.size.width / 2.0, origin.y + content.bounds.size.height / 2.0);
    [p apply];
}

static void MenuPlaceHold(UIView *content) {   // once the list is marked open
    XCPlace *p = objc_getAssociatedObject(content, kMenuPlaceKey);
    if (!p || p.link) return;
    p.link = [CADisplayLink displayLinkWithTarget:p selector:@selector(tick)];
    [p.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

// The card is gone (the content is a tile again, or off screen): the tile gets back its glyph, its label and
// whatever else the card hid, and the card's own glass goes.
static void AnimateMenuCardClose(UIView *content, XCMenuCardView *mc);
static NSMapTable<UIView *, NSValue *> *gPageShapes;   // transforms of the page views seen at the touch
static void HoldPageStill(UIView *panel);

// Control Center takes about this long to fly its own tile home after a close. Until then the card stands in for it.
static const CFTimeInterval kMenuHandoff = 0.8;
static const void *kMenuShownKey = &kMenuShownKey;   // on the card: where it is on screen while open
static const void *kMenuSnapKey  = &kMenuSnapKey;    // on the content: a picture of the tile, taken at the touch
static const void *kMenuStandKey = &kMenuStandKey;   // on the card: that picture, while it stands over the tile

static void DropTileStandIn(XCMenuCardView *mc) {
    [(UIView *)objc_getAssociatedObject(mc, kMenuStandKey) removeFromSuperview];
    objc_setAssociatedObject(mc, kMenuStandKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static const void *kMenuClosingUntilKey = &kMenuClosingUntilKey;   // on the content: layouts are left alone until then
static const void *kMenuClosingKey = &kMenuClosingKey;             // on the card: it is on its way back into the tile

static void CloseMenuCard(UIView *content) {
    if (!objc_getAssociatedObject(content, kMenuOpenKey)) return;
    objc_setAssociatedObject(content, kMenuOpenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    XCMenuCardView *mc = objc_getAssociatedObject(content, kMenuCardKey);
    NSInteger seq = [objc_getAssociatedObject(content, kMenuCloseSeqKey) integerValue] + 1;
    objc_setAssociatedObject(content, kMenuCloseSeqKey, @(seq), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(content, kMenuClosedAtKey, @(CACurrentMediaTime()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIView *wc = content;
    void (^restore)(void) = ^{
        UIView *c = wc;
        if (!c || objc_getAssociatedObject(c, kMenuOpenKey)) return;   // gone, or opened again meanwhile
        if ([objc_getAssociatedObject(c, kMenuCloseSeqKey) integerValue] != seq) return;   // closed again since: that close restores
        [c.layer removeAnimationForKey:@"xc.menu.out"];
        MenuUnshift(c);
        NSHashTable *t = objc_getAssociatedObject(c, kMenuHiddenKey);
        for (UIView *v in t.allObjects) v.hidden = NO;
        [t removeAllObjects];
        // the settings row the card showed must not stay on the tile
        ((UIView *)objc_getAssociatedObject(c, kMenuShownFooterKey)).hidden = YES;
        objc_setAssociatedObject(c, kMenuShownFooterKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIView *panel = c.superview;
        for (UIView *v in panel.subviews) {
            if (![NSStringFromClass(v.class) isEqualToString:@"CCUIControlTemplateView"]) continue;
            v.layer.opacity = 1.0;
            v.userInteractionEnabled = YES;
        }
        NSHashTable *stock = objc_getAssociatedObject(c, kMenuStockKey);
        for (UIView *v in stock.allObjects) { v.hidden = NO; v.userInteractionEnabled = YES; }
        [stock removeAllObjects];
        NSMapTable<UIView *, NSArray *> *faded = objc_getAssociatedObject(c, kMenuFadedKey);
        for (UIView *v in faded.keyEnumerator.allObjects) {
            NSArray *was = [faded objectForKey:v];
            [v.layer removeAnimationForKey:@"xc.menu.srcfade"];
            v.layer.opacity = [was[0] floatValue];
            v.userInteractionEnabled = [was[1] boolValue];
        }
        [faded removeAllObjects];
        HideInnerGlass(panel, nil, NO, 0);
        if (panel) [gMenuPanels removeObject:panel];
        [panel setNeedsLayout];
        [panel.superview setNeedsLayout];
        [c setNeedsLayout];
    };
    if (mc && !mc.hidden && MotionAllowed()) {
        // the card goes back into its tile first; the stock card (the page-sized flash of the expanded module) and the
        // tile's glyph stay out of sight until it has arrived
        AnimateMenuCardClose(content, mc);
        MenuUnshift(content);   // the card and the picture of the list are in the window now: the module goes home
        HoldPageStill(content.superview);
        objc_setAssociatedObject(content, kMenuClosingUntilKey, @(CACurrentMediaTime() + kMenuHandoff + 0.1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CABasicAnimation *o = [CABasicAnimation animationWithKeyPath:@"opacity"];
        o.fromValue = @1.0; o.toValue = @0.0; o.duration = 0.02;
        o.fillMode = kCAFillModeForwards; o.removedOnCompletion = NO;
        [content.layer addAnimation:o forKey:@"xc.menu.out"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kMenuHandoff * NSEC_PER_SEC)), dispatch_get_main_queue(), restore);
    } else {
        if (mc) mc.hidden = YES;
        restore();
    }
}

// The stock list hides its settings row again shortly after the card opens, which is why the footer
// used to be re-shown from a 60 ms poll: for the frames in between the footer was simply missing.
// Hold it visible at the source instead - while the card is open, a hide of the lowest row is
// dropped, so the footer is there from the first frame and nothing has to put it back.
static void (*orig_item_setHidden)(UIView *, SEL, BOOL);
static void new_item_setHidden(UIView *self, SEL _cmd, BOOL hidden) {
    if (hidden && gEnabled && gStyleMenus) {
        UIView *content = self.superview;
        for (int i = 0; i < 2 && content && !objc_getAssociatedObject(content, kMenuOpenKey); i++) content = content.superview;
        if (content && !objc_getAssociatedObject(content, kMenuOpenKey)) {
            content = nil;   // no card is up: a hide is the stock one and goes through
        }
        if (content && ![self.superview isKindOfClass:UIStackView.class]) {
            BOOL lowest = YES;
            for (UIView *s in self.superview.subviews) {
                if (![NSStringFromClass(s.class) isEqualToString:@"CCUIMenuModuleItemView"]) continue;
                if (s != self && s.frame.origin.y > self.frame.origin.y) { lowest = NO; break; }
            }
            if (lowest && !self.hidden) {
                objc_setAssociatedObject(content, kMenuShownFooterKey, self, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return;   // the settings row stays up while the list is open
            }
        }
    }
    orig_item_setHidden(self, _cmd, hidden);
}

// A hidden row never lays itself out, so a device or network that turns up in one would stay unseen: the
// open card reads its rows a few times a second and lays out again when they changed.
static const void *kMenuRowsKey = &kMenuRowsKey;
static BOOL MenuRowHasText(UIView *item);
static void RestorePageAlphas(UIView *panel);

static void CheckMenuRows(UIView *content) {
    NSMutableString *sig = [NSMutableString string], *log = [NSMutableString string];
    UIScrollView *sc = nil;
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:content];
    for (NSUInteger i = 0; i < q.count && i < 300; i++) {
        for (UIView *a in q[i].subviews) {
            if (!sc && [a isKindOfClass:UIScrollView.class]) sc = (UIScrollView *)a;
            if (![NSStringFromClass(a.class) isEqualToString:@"CCUIMenuModuleItemView"]) { [q addObject:a]; continue; }
            BOOL has = MenuRowHasText(a);
            // where each row ended up too: the card measures again once the stack has moved them
            [sig appendFormat:@"%d:%.0f:%.0f;", has, a.frame.origin.y, a.frame.size.height];
            [log appendFormat:@" [%d %d %@]", has, a.hidden, NSStringFromCGRect(a.frame)];
        }
    }
    if ([objc_getAssociatedObject(content, kMenuRowsKey) isEqualToString:sig]) return;
    objc_setAssociatedObject(content, kMenuRowsKey, sig, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [content setNeedsLayout];
    static int told;
    if (told++ < 16)
        MenuLog([NSString stringWithFormat:@"rows %@ scroll=%@ content=%@ enabled=%d:%@\n", sig, NSStringFromCGRect(sc.frame),
                 NSStringFromCGSize(sc.contentSize), sc.scrollEnabled, log]);
}

// The stock expansion animates the page away (fade, shrink) and animates it back on close. Undoing that after
// the fact replayed it in front of the user, so while the card opens and closes the page is held still each
// frame: its animations are removed before they can be seen.
@interface XCPageHold : NSObject
@property (nonatomic, weak) UIView *panel;
@property (nonatomic) CFTimeInterval until;
@property (nonatomic, strong) CADisplayLink *link;
- (void)tick;
@end

@implementation XCPageHold
- (void)tick {
    UIView *panel = self.panel;
    if (!panel || CACurrentMediaTime() > self.until || gBackdropLevel < 0.99) { [self.link invalidate]; self.link = nil; return; }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (UIView *v in gPageShapes.keyEnumerator.allObjects) {
        if (!v.window || [v isKindOfClass:XCGlassView.class] || [v isKindOfClass:XCMenuCardView.class]) continue;
        if ([v isDescendantOfView:panel] || [panel isDescendantOfView:v]) continue;
        for (NSString *k in v.layer.animationKeys) if (![k hasPrefix:@"xc."]) [v.layer removeAnimationForKey:k];
        CATransform3D was = [gPageShapes objectForKey:v].CATransform3DValue;
        if (!CATransform3DEqualToTransform(v.layer.transform, was)) v.layer.transform = was;
    }
    RestorePageAlphas(panel);
    [CATransaction commit];
}
@end

static XCPageHold *gPageHold;

static void HoldPageStill(UIView *panel) {
    if (!panel || !gPageShapes.count) return;
    if (!gPageHold) gPageHold = [XCPageHold new];
    gPageHold.panel = panel;
    gPageHold.until = CACurrentMediaTime() + 1.0;
    if (!gPageHold.link) {
        gPageHold.link = [CADisplayLink displayLinkWithTarget:gPageHold selector:@selector(tick)];
        [gPageHold.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    [gPageHold tick];
}

// The stock close does not always lay the content out again: watch for it going away.
static void WatchMenuCard(UIView *content) {
    __weak UIView *wc = content;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *c = wc;
        if (!c || !objc_getAssociatedObject(c, kMenuOpenKey)) return;
        BOOL gone = !c.window || c.hidden || c.alpha < 0.05 || c.bounds.size.width < 250.0 || c.bounds.size.height < 150.0 ||
                    c.superview.hidden || c.superview.alpha < 0.05;
        if (gone) { CloseMenuCard(c); return; }
        // the rows are read after the morph: a layout in the middle of it drops frames
        if (CACurrentMediaTime() - gMenuTouchAt > 0.6) CheckMenuRows(c);
        if (c.superview) RestorePageAlphas(c.superview);
        WatchMenuCard(c);
    });
}

// While a list is up the rest of Control Center stays where it was (the reference keeps the tiles, the header
// and the side buttons behind the card); the stock expansion fades them out. What was fully visible when the
// tile was touched is put back whenever it has been faded since.
static NSMapTable<UIView *, NSNumber *> *gPageAlphas;   // weak keys

static void SnapshotPageAlphas(UIView *root, int depth, int *budget) {
    if (depth > 24 || *budget <= 0) return;
    for (UIView *s in root.subviews) {
        if (s.hidden) continue;
        // only what is on screen: the other pages of Control Center must not use up the budget
        CGRect on = [s convertRect:s.bounds toView:nil];
        if (on.size.width > 0.5 && !CGRectIntersectsRect(on, UIScreen.mainScreen.bounds)) continue;
        if ((*budget)-- <= 0) return;
        if (s.alpha >= 0.99 && s.layer.opacity >= 0.99) {
            [gPageAlphas setObject:@(s.alpha) forKey:s];
            [gPageShapes setObject:[NSValue valueWithCATransform3D:s.layer.transform] forKey:s];
        }
        SnapshotPageAlphas(s, depth + 1, budget);
    }
}

static void RestorePageAlphas(UIView *panel) {
    if (!gPageAlphas || gBackdropLevel < 0.99) return;   // Control Center is leaving: its fade is not undone
    for (UIView *s in gPageAlphas.keyEnumerator.allObjects) {
        if (!s.window) continue;
        CALayer *pl = s.layer.animationKeys.count ? s.layer.presentationLayer : nil;   // without one it equals the model
        BOOL gone = s.hidden && strncmp(class_getName(object_getClass(s)), "CCUI", 4) == 0;   // a tile or page the stock menu hid
        BOOL faded = gone || s.alpha < 0.99 || s.layer.opacity < 0.99 || (pl && pl.opacity < 0.99);
        if (!faded) continue;
        if ([s isKindOfClass:XCGlassView.class] || [s isKindOfClass:XCMenuCardView.class]) continue;
        if ([s isDescendantOfView:panel] || [panel isDescendantOfView:s]) continue;
        NSString *n = NSStringFromClass(s.class);
        if ([n containsString:@"Material"] || [n containsString:@"Backdrop"]) continue;
        for (NSString *k in s.layer.animationKeys) if ([k hasPrefix:@"opacity"]) [s.layer removeAnimationForKey:k];
        if (gone) {
            static int told;
            if (told++ < 12) MenuLog([NSString stringWithFormat:@"page view put back: %@ %@\n", NSStringFromClass(object_getClass(s)), NSStringFromCGRect(s.frame)]);
            s.hidden = NO;
        }
        s.alpha = [gPageAlphas objectForKey:s].doubleValue;
        s.layer.opacity = 1.0;
    }
}

// The card's height follows the list: the stock card is one fixed size, the list inside it scrolls. The
// controller that owns the card is told the height the list needs (rows, the footer, a little air), and it
// hands that on to Control Center, which resizes the card with its own animation, so a device that turns up
// while the card is open makes room for itself.
static const void *kMenuWantHKey = &kMenuWantHKey;

static CGFloat MenuWantHeight(id vc) {
    NSNumber *n = objc_getAssociatedObject(vc, kMenuWantHKey);
    return n ? (CGFloat)n.doubleValue : 0.0;
}

// The controller's class stays what it is: a subclass made at run time has no bundle of its own, and the
// status line ("On", "Not Connected") looks its text up in the bundle of its class, which then came back as the
// raw key. The two methods are replaced on the class itself and the old ones are kept to call.
static UIViewController *MenuController(UIView *content) {
    for (UIResponder *r = content.nextResponder; r; r = r.nextResponder)
        if ([r isKindOfClass:UIViewController.class]) return (UIViewController *)r;
    return nil;
}

static void LogMenuController(UIViewController *vc) {
    static NSMutableSet<NSString *> *seen;
    if (!seen) seen = [NSMutableSet set];
    NSString *cn = NSStringFromClass([vc class]);
    if ([seen containsObject:cn] || seen.count > 4) return;
    [seen addObject:cn];
    NSMutableString *x = [NSMutableString stringWithFormat:@"controller %@ view=%@ pcs=%@ v%s\n", cn,
                          NSStringFromClass(vc.view.class), NSStringFromCGSize(vc.preferredContentSize), XC_VERSION];
    for (Class c = object_getClass(vc); c && c != UIViewController.class && c != NSObject.class; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Method *m = class_copyMethodList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            NSString *nm = NSStringFromSelector(method_getName(m[i]));
            if ([nm rangeOfString:@"xpand" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [nm rangeOfString:@"referred" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [nm rangeOfString:@"ontentSize" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [nm rangeOfString:@"eight" options:NSCaseInsensitiveSearch].location != NSNotFound)
                [x appendFormat:@"  %@ %@\n", NSStringFromClass(c), nm];
        }
        free(m);
    }
    LGWriteDiagnostic(@"ios26ccstyle-menu-vc.txt", x);
}

// Each hook is a block that holds the original it replaced. One shared function looking the original up from
// the object's class called itself for ever when a class and its superclass were both adopted.
static void HookMethod(Class c, const char *name, id (^make)(IMP orig)) {
    static NSMutableSet<NSValue *> *ours;
    if (!ours) ours = [NSMutableSet set];
    SEL sel = sel_registerName(name);
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    if ([ours containsObject:[NSValue valueWithPointer:(void *)orig]]) return;   // inherited from an adopted class
    IMP hook = imp_implementationWithBlock(make(orig));
    [ours addObject:[NSValue valueWithPointer:(void *)hook]];
    class_replaceMethod(c, sel, hook, method_getTypeEncoding(m));
}

static void AdoptMenuController(UIViewController *vc) {
    Class c = object_getClass(vc);
    if (c != [vc class]) return;   // observed (KVO) class: leave it alone
    static NSMutableSet *adopted;
    if (!adopted) adopted = [NSMutableSet set];
    if ([adopted containsObject:c]) return;
    [adopted addObject:c];
    HookMethod(c, "setPreferredContentSize:", ^id(IMP orig) {
        return ^(UIViewController *self, CGSize sz) {
            CGFloat want = MenuWantHeight(self);
            if (want > 0.0 && sz.height > 100.0) sz.height = want;
            ((void (*)(id, SEL, CGSize))orig)(self, sel_registerName("setPreferredContentSize:"), sz);
        };
    });
    HookMethod(c, "preferredExpandedContentHeight", ^id(IMP orig) {
        return ^CGFloat(UIViewController *self) {
            CGFloat h = ((CGFloat (*)(id, SEL))orig)(self, sel_registerName("preferredExpandedContentHeight"));
            CGFloat want = MenuWantHeight(self);
            return want > 0.0 ? want : h;
        };
    });
    // the rows of the reference list are about 58 pt, the stock ones 44
    HookMethod(c, "_defaultMenuItemHeight", ^id(IMP orig) {
        return ^CGFloat(UIViewController *self) {
            CGFloat h = ((CGFloat (*)(id, SEL))orig)(self, sel_registerName("_defaultMenuItemHeight"));
            return MenuWantHeight(self) > 0.0 ? 58.0 : h;
        };
    });
    // The stock close begins here: the card starts back into its tile with it, not after the stock card is gone.
    HookMethod(c, "willTransitionToExpandedContentMode:", ^id(IMP orig) {
        return ^(UIViewController *self, BOOL expanded) {
            ((void (*)(id, SEL, BOOL))orig)(self, sel_registerName("willTransitionToExpandedContentMode:"), expanded);
            if (!expanded && self.isViewLoaded) {
                if (objc_getAssociatedObject(self.view, kMenuOpenKey)) HoldPageStill(self.view.superview);   // before this frame is drawn
                __weak UIView *wv = self.view;
                dispatch_async(dispatch_get_main_queue(), ^{ UIView *v = wv; if (v) CloseMenuCard(v); });
            }
        };
    });
}

static const void *kMenuCloseTokenKey = &kMenuCloseTokenKey;   // on the card: bumped by every close and open

// The card's morph is run frame by frame on the real geometry (box, corner, glass radius, rim), so every
// layer of it has the same shape in every frame. Core Animation on the outer layer alone left the glass and
// the rim masks at their final size: a second outline, and a lens when the corner passed half the height.
static void MenuCardShape(XCMenuCardView *mc, CGRect f, CGFloat r, BOOL decor) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mc.frame = f;
    r = MIN(r, MIN(f.size.width, f.size.height) / 2.0);
    mc.layer.cornerCurve = GlassCurve(f.size, r);
    mc.layer.cornerRadius = r;
    for (UIView *s in mc.subviews) {
        if (![s isKindOfClass:XCGlassView.class]) continue;
        XCGlassView *g = (XCGlassView *)s;
        g.frame = mc.bounds;
        g.layer.cornerCurve = mc.layer.cornerCurve;
        g.layer.cornerRadius = r;
        g.glassRadius = r;
        g.holdScale = !decor;
        [g attachFilter];
    }
    if (decor) {
        ApplyDecor(mc, mc.bounds, r);
        CALayer *e = objc_getAssociatedObject(mc, kEdgesKey);
        if (e) e.opacity = 0.35;   // reference: a hairline, not a bevel
    }
    [CATransaction commit];
}

static const void *kMenuBlurKey = &kMenuBlurKey;
static const void *kMenuBlobKey = &kMenuBlobKey;   // on the card: its outline { mask, rim } while it is morphing

// the card's own rounded rims would cut across the morphing outline
static void MenuCardEdges(XCMenuCardView *mc, BOOL on) {
    CALayer *e = objc_getAssociatedObject(mc, kEdgesKey);
    if (e) e.opacity = on ? 0.35 : 0.0;
    const void *soft[] = { kSheenKey, kHotTLKey, kHotBRKey, kStreakKey };
    for (size_t i = 0; i < 4; i++) { CALayer *l = objc_getAssociatedObject(mc, soft[i]); if (l) l.opacity = on ? 0.3 : 0.0; }
}

static void MenuBlobEnd(XCMenuCardView *mc) {
    NSArray<CAShapeLayer *> *g = objc_getAssociatedObject(mc, kMenuBlobKey);
    if (!g) return;
    mc.layer.mask = nil;
    [g[1] removeFromSuperlayer];
    objc_setAssociatedObject(mc, kMenuBlobKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    MenuCardEdges(mc, YES);
}

// The card cut to the morphing outline: a box with elliptical corners, up to a whole ellipse.
// Blur on a layer of our own process; 0 takes it off again.
static void MenuBlur(CALayer *l, CGFloat radius) {
    if (radius < 0.3) { if (objc_getAssociatedObject(l, kMenuBlurKey)) { l.filters = nil; objc_setAssociatedObject(l, kMenuBlurKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); } return; }
    if (!objc_getAssociatedObject(l, kMenuBlurKey)) {
        Class cls = NSClassFromString(@"CAFilter");
        id f = cls ? ((id (*)(Class, SEL, NSString *))objc_msgSend)(cls, NSSelectorFromString(@"filterWithType:"), @"gaussianBlur") : nil;
        if (!f) return;
        [f setValue:@"xcblur" forKey:@"name"];
        l.filters = @[f];
        objc_setAssociatedObject(l, kMenuBlurKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [l setValue:@(radius) forKeyPath:@"filters.xcblur.inputRadius"];
}

// `drop`: the middle of the tile and the radius of the drop left on it; `tail` 0...1 how strong the tie is.
static void MenuBlobShape(XCMenuCardView *mc, XCShape s, CGPoint drop, CGFloat dropR, CGFloat tail) {
    double rx, ry;
    xcCorner(s, &rx, &ry);
    // the smaller radius as the view's own corner: it lies outside the outline, and the glass follows it
    CGRect blob = CGRectMake(s.x - s.w / 2.0, s.y - s.h / 2.0, s.w, s.h);
    CGFloat ar = dropR * sqrt(MAX(0.0, tail));
    BOOL tied = NO;
    if (@available(iOS 16.0, *)) tied = tail > 0.02 && ar > 1.0;
    CGRect frame = tied ? CGRectUnion(blob, CGRectMake(drop.x - ar, drop.y - ar, ar * 2.0, ar * 2.0)) : blob;
    MenuCardShape(mc, frame, tied ? 0.0 : MIN(rx, ry), NO);
    NSArray<CAShapeLayer *> *g = objc_getAssociatedObject(mc, kMenuBlobKey);
    if (!g) {
        CAShapeLayer *mask = [CAShapeLayer layer], *rim = [CAShapeLayer layer];
        rim.fillColor = nil;
        rim.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        rim.lineWidth = 1.6;   // half of it is cut off by the mask
        rim.zPosition = 10.0;
        g = @[mask, rim];
        objc_setAssociatedObject(mc, kMenuBlobKey, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGRect b = mc.bounds;
    CGRect in = CGRectOffset(blob, -frame.origin.x, -frame.origin.y);
    CGPathRef path = CGPathCreateWithRoundedRect(in, MIN((CGFloat)rx, in.size.width / 2.0), MIN((CGFloat)ry, in.size.height / 2.0), NULL);
    if (@available(iOS 16.0, *)) if (tied) {
        CGFloat ax = drop.x - frame.origin.x, ay = drop.y - frame.origin.y;
        CGFloat br = MIN(in.size.width, in.size.height) * 0.4;
        CGFloat dx = ax - CGRectGetMidX(in), dy = ay - CGRectGetMidY(in), d = hypot(dx, dy);
        CGFloat reach = MIN(d, MAX(0.0, MAX(in.size.width, in.size.height) / 2.0 - br));
        CGFloat bx = CGRectGetMidX(in) + (d > 0.5 ? dx / d * reach : 0.0), by = CGRectGetMidY(in) + (d > 0.5 ? dy / d * reach : 0.0);
        CGPathRef dot = CGPathCreateWithEllipseInRect(CGRectMake(ax - ar, ay - ar, ar * 2.0, ar * 2.0), NULL);
        CGPathRef joined = CGPathCreateCopyByUnioningPath(path, dot, false);
        CGPathRelease(dot);
        CGPathRelease(path);
        path = joined;
        double n[12];
        if (xcNeck(ax, ay, ar, bx, by, br, tail, n)) {
            CGMutablePathRef neck = CGPathCreateMutable();
            CGPathMoveToPoint(neck, NULL, n[0], n[1]);
            CGPathAddQuadCurveToPoint(neck, NULL, n[2], n[3], n[4], n[5]);
            CGPathAddLineToPoint(neck, NULL, n[6], n[7]);
            CGPathAddQuadCurveToPoint(neck, NULL, n[8], n[9], n[10], n[11]);
            CGPathCloseSubpath(neck);
            joined = CGPathCreateCopyByUnioningPath(path, neck, false);
            CGPathRelease(neck);
            CGPathRelease(path);
            path = joined;
        }
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CAShapeLayer *l in g) { l.frame = b; l.path = path; }
    mc.layer.mask = g[0];
    if (g[1].superlayer != mc.layer) [mc.layer addSublayer:g[1]];
    MenuCardEdges(mc, NO);
    [CATransaction commit];
    CGPathRelease(path);
}

// The stock expand animates the module out of its tile at the same time as us, and squashed our morph into
// a sliver under the tile. Its geometry animations are dropped while ours runs: the models are already final.
static void MenuDropStockMoves(UIView *v) {
    for (NSString *k in v.layer.animationKeys.copy)
        if ([k hasPrefix:@"position"] || [k hasPrefix:@"bounds"] || [k hasPrefix:@"transform"] || [k hasPrefix:@"cornerRadius"])
            [v.layer removeAnimationForKey:k];
}

static void MenuQuietStock(UIView *v, int depth) {
    if ([v isKindOfClass:UIActivityIndicatorView.class]) return;   // its turning is an animation too
    MenuDropStockMoves(v);
    if (depth < 8) for (UIView *s in v.subviews) MenuQuietStock(s, depth + 1);
}

@interface XCMorph : NSObject
@property (nonatomic, weak) XCMenuCardView *card;
@property (nonatomic) XCShape from, to;
@property (nonatomic) CFTimeInterval began;
@property (nonatomic) BOOL closing;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, weak) UIView *rows;        // opening: the list, scaled inside the shape
@property (nonatomic, strong) UIView *ghost;     // closing: a picture of the list, going with the shape
@property (nonatomic) CGFloat ghostFrom;         // closing: how visible the list was when the close began
@property (nonatomic) XCShape now;               // the shape of the last frame: what an interruption starts from
@property (nonatomic) double progress;
@property (nonatomic) BOOL tied;                  // drawn with the liquid tie to the tile
@property (nonatomic) BOOL liquid;                // the renderer draws the shape
@property (nonatomic) CGRect canvas;              // then the card keeps this frame for the whole morph
@property (nonatomic) BOOL nudge;                 // flips each step, so the glass is drawn again
@property (nonatomic) int ticks;                  // frames stepped, and the longest wait between two
@property (nonatomic) CFTimeInterval lastTick, worstTick;
- (void)apply;
@end

static const void *kMenuMorphKey = &kMenuMorphKey;
static void LiquidEnd(XCMenuCardView *card);
static const void *kLiquidFrostKey = &kLiquidFrostKey;   // on the glass: the frost it had before the morph

// The list's visibility while the renderer draws the shape. Presentation only: WatchMenuCard reads a list
// with no alpha as a card that has gone, and would close it.
static void LiquidRows(UIView *rows, double alpha) {
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"];
    a.fromValue = @(alpha);
    a.toValue = @(alpha);
    a.duration = 10.0;
    a.fillMode = kCAFillModeBoth;
    a.removedOnCompletion = NO;
    [rows.layer addAnimation:a forKey:@"xc.menu.fade"];
}
static void CopyRows(UIView *v, UIView *content, CGPoint origin, UIView *into, UIColor *ink, int depth);

static XCShape ShapeOf(CGRect f, CGFloat r) {
    XCShape s = { CGRectGetMidX(f), CGRectGetMidY(f), f.size.width, f.size.height, r, 0.0 };
    return s;
}

static double gLayoutWorst;   // ms: the slowest card layout since the last morph began
static void MorphStop(XCMenuCardView *card) {
    XCMorph *m = objc_getAssociatedObject(card, kMenuMorphKey);
    [m.link invalidate];
    static int told;
    if (m.liquid && m.ticks > 1 && told++ < 24)
        MenuLog([NSString stringWithFormat:@"morph closing=%d ticks=%d worst=%.0fms layout=%.0fms\n", m.closing, m.ticks, m.worstTick * 1000.0, gLayoutWorst]);
    if (m.liquid) { LiquidEnd(card); [m.rows.layer removeAnimationForKey:@"xc.menu.fade"]; }
    m.rows.layer.sublayerTransform = CATransform3DIdentity;
    if (m.rows) MenuBlur(m.rows.layer, 0.0);
    [m.ghost removeFromSuperview];
    objc_setAssociatedObject(card, kMenuMorphKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@implementation XCMorph
- (void)apply { [self applyAt:CACurrentMediaTime()]; }
- (void)applyAt:(CFTimeInterval)time {
    XCMenuCardView *card = self.card;
    if (!card) return;
    double u = (time - self.began) / (self.closing ? XC_MORPH_CLOSE_TIME : XC_MORPH_OPEN_TIME);
    self.progress = u = fmax(u, self.progress);   // a layout pass between two frames never steps back
    XCShape s = xcMorphAt(self.from, self.to, u, self.closing);
    self.now = s;
    if (self.closing) card.alpha = 1.0 - xcSmooth((u - 0.68) / 0.32);   // solid until the tile takes the drop
    if (self.rows && u < 1.0) {   // opening
        MenuQuietStock(self.rows, 0);
        MenuQuietStock(card, 0);
        for (UIView *v = self.rows.superview; v && v != self.rows.window; v = v.superview) MenuDropStockMoves(v);
    }
    if (self.liquid && (u < 1.0 || !self.closing)) {
        // at rest too: handed back to the ordinary glass the card changed shade and lost the lit rim
        if (u >= 1.0) self.canvas = CGRectInset(CGRectMake(s.x - s.w / 2.0, s.y - s.h / 2.0, s.w, s.h), -24.0, -24.0);
        [self drawLiquid:s at:u];
    } else if (u < 1.0) {
        XCShape tile = self.closing ? self.to : self.from;
        MenuBlobShape(card, s, CGPointMake(tile.x, tile.y), MIN(tile.w, tile.h) * 0.36,
                      self.tied ? xcTail(u, self.closing) : 0.0);
    } else {
        if (self.liquid) { LiquidEnd(card); [self.rows.layer removeAnimationForKey:@"xc.menu.fade"]; self.liquid = NO; }
        MenuBlobEnd(card);
        MenuCardShape(card, CGRectMake(s.x - s.w / 2.0, s.y - s.h / 2.0, s.w, s.h), s.r, YES);
    }
    UIView *rows = self.rows;
    if (rows && self.to.w > 1.0 && self.to.h > 1.0) {
        CGFloat sx = MAX(0.35, MIN(1.04, s.w / self.to.w)), sy = MAX(0.35, MIN(1.04, s.h / self.to.h));
        CGFloat cx = CGRectGetMidX(rows.frame), cy = CGRectGetMidY(rows.frame);
        CGFloat tx = s.x - cx - sx * (self.to.x - cx), ty = s.y - cy - sy * (self.to.y - cy);
        rows.layer.sublayerTransform = CATransform3DConcat(CATransform3DMakeScale(sx, sy, 1.0), CATransform3DMakeTranslation(tx, ty, 0.0));
    }
    if (rows) MenuBlur(rows.layer, 9.0 * (1.0 - xcSmooth((u - 0.30) / 0.55)));   // out of focus until the shape is there
    UIView *ghost = self.ghost;
    if (ghost && (!self.liquid || self.closing)) MenuBlur(ghost.layer, 9.0 * xcSmooth(u / 0.45));   // under the glass the shader blurs
    if (ghost && ghost.bounds.size.width > 1.0 && ghost.bounds.size.height > 1.0) {
        ghost.center = CGPointMake(s.x, s.y);
        ghost.transform = CGAffineTransformMakeScale(s.w / ghost.bounds.size.width, s.h / ghost.bounds.size.height);
        ghost.alpha = self.ghostFrom * (1.0 - xcSmooth(u / 0.7));
        if (self.liquid) {   // under the glass, which bends and blurs it; it stays inside the blob
            double rx, ry;
            xcCorner(s, &rx, &ry);
            ghost.center = CGPointMake(s.x - self.canvas.origin.x, s.y - self.canvas.origin.y);
            ghost.layer.cornerRadius = MIN(rx * ghost.bounds.size.width / s.w, ry * ghost.bounds.size.height / s.h);
            ghost.layer.masksToBounds = YES;
            ghost.alpha = self.closing ? self.ghostFrom * (1.0 - xcSmooth(u / 0.40))
                                       : xcSmooth((u - 0.10) / 0.25) * (1.0 - xcSmooth((u - 0.78) / 0.22));
            // never quite gone: its movement is what makes the glass above it draw the next shape
            ghost.alpha = MAX(0.02, ghost.alpha);
        }
    }
}
- (void)drawLiquid:(XCShape)s at:(double)u {
    XCMenuCardView *card = self.card;
    CGRect c = self.canvas;
    XCShape tile = self.closing ? self.to : self.from, open = self.closing ? self.from : self.to;
    // the drop sits on the side of the tile away from the card, so the neck has somewhere to stretch
    double dx = tile.x - open.x, dy = tile.y - open.y, d = hypot(dx, dy);
    double dropX = tile.x + (d > 1.0 ? dx / d * tile.w * 0.22 : 0.0), dropY = tile.y + (d > 1.0 ? dy / d * tile.h * 0.22 : 0.0);
    double tail = self.tied ? xcTail(u, self.closing) : 0.0, dropR = MIN(tile.w, tile.h) * 0.32 * sqrt(tail);
    double rx, ry;
    xcCorner(s, &rx, &ry);
    // the frost builds with the shape, so nothing changes shade when the renderer hands the card back
    BOOL dark = YES;
    for (UIView *v in card.subviews)
        if ([v isKindOfClass:XCGlassView.class]) dark = ((XCGlassView *)v).glassDark;
    double thin = 0.01 + 0.05 * gGlass;
    double frosted = self.closing ? 1.0 - xcSmooth((u - 0.75) / 0.25) : xcSmooth((u - 0.08) / 0.35);
    // The renderer's picture is in the screen's own portrait space, also when Control Center is sideways.
    UIView *host = card.superview;
    id<UICoordinateSpace> screen = UIScreen.mainScreen.fixedCoordinateSpace;
    CGPoint o = [host convertPoint:c.origin toCoordinateSpace:screen];
    CGPoint ax = [host convertPoint:CGPointMake(c.origin.x + 100.0, c.origin.y) toCoordinateSpace:screen];
    BOOL turned = fabs(ax.y - o.y) > fabs(ax.x - o.x);
    CGRect fc = [host convertRect:c toCoordinateSpace:screen];
    CGPoint mid = [host convertPoint:CGPointMake(s.x, s.y) toCoordinateSpace:screen];
    CGPoint drop = [host convertPoint:CGPointMake(dropX, dropY) toCoordinateSpace:screen];
    double cw = turned ? c.size.height : c.size.width, ch = turned ? c.size.width : c.size.height;
    XCMorphState m = {
        (float)((mid.x - fc.origin.x) / fc.size.width), (float)((mid.y - fc.origin.y) / fc.size.height),
        (float)((turned ? s.h : s.w) / cw), (float)((turned ? s.w : s.h) / ch),
        (float)((turned ? ry : rx) / cw), (float)((turned ? rx : ry) / ch),
        (float)((drop.x - fc.origin.x) / fc.size.width), (float)((drop.y - fc.origin.y) / fc.size.height),
        (float)(dropR / cw), (float)(MAX(1.0, dropR * 2.5) / cw),
        (float)(thin + ((dark ? 0.55 : 0.62) - thin) * frosted), 1.0f };
    xcMorphWrite(&m);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    card.frame = c;
    card.layer.cornerRadius = 0.0;
    for (UIView *v in card.subviews)
        if ([v isKindOfClass:XCGlassView.class]) {
            v.frame = card.bounds;
            v.layer.cornerRadius = 0.0;
            if (v.backgroundColor && CGColorGetAlpha(v.backgroundColor.CGColor) > 0.1)
                objc_setAssociatedObject(v, kLiquidFrostKey, v.backgroundColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            // The frost would fill the whole canvas. What stays is too faint to see, but changing it makes the
            // render server draw the glass again: a new shape alone does not, and the close stood still.
            self.nudge = !self.nudge;
            v.backgroundColor = [UIColor colorWithWhite:1.0 alpha:self.nudge ? 0.004 : 0.002];
            ((XCGlassView *)v).morphing = YES;
            [(XCGlassView *)v attachFilter];
        }
    MenuCardEdges(card, NO);
    [CATransaction commit];
    // the real rows come in over the glass once the shape is nearly there
    if (self.rows) {
        if (u < 1.0) LiquidRows(self.rows, self.closing ? 0.0 : xcSmooth((u - 0.20) / 0.50));
        if (!self.closing) MenuBlur(self.rows.layer, 8.0 * (1.0 - xcSmooth((u - 0.40) / 0.50)));
        else [self.rows.layer removeAnimationForKey:@"xc.menu.fade"];
    }
    HideDecor(card);   // the renderer lights the edge: a second rim would run round the whole canvas
}
- (void)tick:(CADisplayLink *)link {
    XCMenuCardView *card = self.card;
    if (!card) { [link invalidate]; return; }
    if (self.ticks++ > 0) self.worstTick = MAX(self.worstTick, link.timestamp - self.lastTick);
    self.lastTick = link.timestamp;
    [self applyAt:link.targetTimestamp];   // the time this frame is shown, so the steps are even
    if (self.progress < 1.0) return;
    if (self.liquid && !self.closing) {   // open: it stays as it is until the close turns it round
        [link invalidate];
        self.link = nil;
        [self.ghost removeFromSuperview];
    } else {
        MorphStop(card);
    }
}
@end

// Back to an ordinary card: the glass takes its own shape and veil again.
static void LiquidEnd(XCMenuCardView *card) {
    // the last shape stays published: the renderer may still draw a frame before the glass changes over
    for (UIView *v in card.subviews)
        if ([v isKindOfClass:XCGlassView.class]) {
            XCGlassView *g = (XCGlassView *)v;
            g.morphing = NO;
            UIColor *frost = objc_getAssociatedObject(g, kLiquidFrostKey);
            g.backgroundColor = frost ?: [UIColor colorWithWhite:1.0 alpha:0.01 + 0.05 * gGlass];
            [g attachFilter];
        }
    MenuCardEdges(card, YES);
}

static BOOL LiquidAvailable(void) {   // false until backboardd runs a renderer that knows the shape
    uint64_t ready = 0;
    int token = xcMorphToken(3);
    return token >= 0 && notify_get_state(token, &ready) == NOTIFY_STATUS_OK && ready == 1;
}

static void MorphStart(XCMenuCardView *card, XCShape from, CGRect to, CGFloat toR, BOOL closing, BOOL tied) {
    MorphStop(card);
    gLayoutWorst = 0.0;
    XCMorph *m = [XCMorph new];
    m.card = card;
    m.from = from;
    m.now = from;
    m.ghostFrom = 1.0;
    m.to = ShapeOf(to, toR);
    m.closing = closing;
    m.tied = tied;
    m.liquid = LiquidAvailable();
    CGRect a = CGRectMake(from.x - from.w / 2.0, from.y - from.h / 2.0, from.w, from.h);
    m.canvas = CGRectInset(CGRectUnion(a, to), -24.0, -24.0);
    if (m.liquid) MenuBlobEnd(card);
    m.began = CACurrentMediaTime();
    m.link = [CADisplayLink displayLinkWithTarget:m selector:@selector(tick:)];
    if (@available(iOS 15.0, *)) m.link.preferredFrameRateRange = CAFrameRateRangeMake(60.0, 60.0, 60.0);
    [m.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    objc_setAssociatedObject(card, kMenuMorphKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [m apply];
}

static CGFloat MenuTileRadius(CGSize s) {
    return IsBigSquare(s) ? BigTileRadius(s) : MIN(s.height / 2.0, 32.0);
}

// The card grows out of the tile it opened from, and the list fades in once the shape is about there.
// `resume`: the shape a close still under way has reached (on screen), so a reopen carries on from there.
static void AnimateMenuCardOpen(XCMenuCardView *card, UIView *content, CGRect from, CGRect to, CGFloat toR,
                                const XCShape *resume, CGFloat resumeAlpha) {
    objc_setAssociatedObject(card, kMenuCloseTokenKey, @([objc_getAssociatedObject(card, kMenuCloseTokenKey) integerValue] + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(card, kMenuClosingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    DropTileStandIn(card);
    MenuBlobEnd(card);
    if (!MotionAllowed() || from.size.width < 20.0 || from.size.height < 20.0) { MorphStop(card); return; }
    XCShape start = ShapeOf(from, MenuTileRadius(from.size));
    NSValue *shown = objc_getAssociatedObject(card, kMenuShownKey);
    if (resume && shown) {   // from screen to panel coordinates
        start = *resume;
        start.x += CGRectGetMidX(to) - CGRectGetMidX(shown.CGRectValue);
        start.y += CGRectGetMidY(to) - CGRectGetMidY(shown.CGRectValue);
    }
    MorphStart(card, start, to, toR, NO, !(resume && shown));   // a turned-round close is not tied to the tile
    XCMorph *m = objc_getAssociatedObject(card, kMenuMorphKey);
    UIView *snap = objc_getAssociatedObject(content, kMenuSnapKey);
    NSValue *src = objc_getAssociatedObject(content, kMenuSrcKey);
    if (snap && src && content.window && !resume) {
        snap.userInteractionEnabled = NO;
        snap.transform = CGAffineTransformIdentity;
        snap.frame = src.CGRectValue;
        snap.alpha = 0.0;
        [content.window addSubview:snap];
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"];
        a.fromValue = @1.0; a.toValue = @0.0; a.duration = 0.16;
        [snap.layer addAnimation:a forKey:@"xc.menu.lift"];
        NSInteger token = [objc_getAssociatedObject(card, kMenuCloseTokenKey) integerValue];
        __weak XCMenuCardView *wk = card;
        __weak UIView *ws = snap;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (wk && [objc_getAssociatedObject(wk, kMenuCloseTokenKey) integerValue] == token) [ws removeFromSuperview];
        });
    }
    m.rows = content;
    if (m.liquid) {
        BOOL dark = YES;
        for (UIView *s in card.subviews) if ([s isKindOfClass:XCGlassView.class]) dark = ((XCGlassView *)s).glassDark;
        UIView *under = [[UIView alloc] initWithFrame:CGRectMake(0, 0, to.size.width, to.size.height)];
        under.userInteractionEnabled = NO;
        CopyRows(content, content, CGPointMake(to.origin.x - content.frame.origin.x, to.origin.y - content.frame.origin.y),
                 under, dark ? UIColor.whiteColor : UIColor.blackColor, 0);
        [card insertSubview:under atIndex:0];
        m.ghost = under;
    }
    [m apply];
    // the rows swell out of the droplet with it
    CABasicAnimation *f = [CABasicAnimation animationWithKeyPath:@"opacity"];
    f.fromValue = @(resume ? resumeAlpha : 0.0); f.toValue = @1.0;
    f.beginTime = CACurrentMediaTime() + (resume ? 0.0 : 0.12); f.duration = 0.2;
    f.fillMode = kCAFillModeBackwards;
    if (!m.liquid) [content.layer addAnimation:f forKey:@"xc.menu.fade"];
}

// A picture of the list made of its own labels and icons. A snapshot lost the second lines, which are drawn
// through a compositing filter, so they vanished the instant a close began.
static void CopyRows(UIView *v, UIView *content, CGPoint origin, UIView *into, UIColor *ink, int depth) {
    for (UIView *s in v.subviews) {
        if (s.hidden || s.alpha < 0.05 || s.layer.opacity < 0.05) continue;
        CGRect f = CGRectOffset([s convertRect:s.bounds toView:content], -origin.x, -origin.y);
        if ([s isKindOfClass:UILabel.class]) {
            UILabel *was = (UILabel *)s, *l = [[UILabel alloc] initWithFrame:f];
            l.font = was.font;
            l.text = was.text;
            l.textAlignment = was.textAlignment;
            l.textColor = [ink colorWithAlphaComponent:was.font.pointSize < 15.0 ? 0.5 : 1.0];
            [into addSubview:l];
        } else if ([s isKindOfClass:UIImageView.class] && ((UIImageView *)s).image) {
            UIImageView *i = [[UIImageView alloc] initWithFrame:f];
            i.image = ((UIImageView *)s).image;
            i.tintColor = s.tintColor;
            i.contentMode = s.contentMode;
            [into addSubview:i];
        } else if (depth < 8) {
            CopyRows(s, content, origin, into, ink, depth + 1);
        }
    }
}

// The card goes back into the tile it came from, fading as it goes, then it is hidden. It leaves the panel for the window first:
// the panel is itself being scaled and moved by the stock close, and would carry the card along.
static void AnimateMenuCardClose(UIView *content, XCMenuCardView *mc) {
    NSValue *sv = objc_getAssociatedObject(content, kMenuSrcKey);
    UIWindow *win = content.window;
    UIView *host = mc.superview;
    if (!MotionAllowed() || !sv || !win || !host || !mc.window) { MorphStop(mc); mc.hidden = YES; return; }
    CGRect src = sv.CGRectValue;
    // not converted from the panel: the stock close has already moved it, which dropped the card below its tile
    NSValue *shown = objc_getAssociatedObject(mc, kMenuShownKey);
    CGRect cur = shown ? shown.CGRectValue : [host convertRect:mc.frame toView:win];
    if (src.size.width < 20.0 || src.size.height < 20.0 || cur.size.width < 20.0) { MorphStop(mc); mc.hidden = YES; return; }
    NSInteger token = [objc_getAssociatedObject(mc, kMenuCloseTokenKey) integerValue] + 1;
    objc_setAssociatedObject(mc, kMenuCloseTokenKey, @(token), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(mc, kMenuClosingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // an open still under way is turned round from the shape it has reached
    XCShape from = ShapeOf(cur, mc.layer.cornerRadius);
    CGRect full = mc.frame;
    CGFloat rowsAlpha = 1.0;
    XCMorph *was = objc_getAssociatedObject(mc, kMenuMorphKey);
    if (was && !was.closing) {
        from = was.now;
        from.x += CGRectGetMidX(cur) - was.to.x;
        from.y += CGRectGetMidY(cur) - was.to.y;
        full = CGRectMake(was.to.x - was.to.w / 2.0, was.to.y - was.to.h / 2.0, was.to.w, was.to.h);
        CALayer *p = content.layer.presentationLayer;
        if ([content.layer animationForKey:@"xc.menu.fade"] && p) rowsAlpha = p.opacity;
    }
    MorphStop(mc);
    [content.layer removeAnimationForKey:@"xc.menu.fade"];
    UIView *ghost = nil;
    if (host != win) {
        BOOL dark = YES;
        for (UIView *s in mc.subviews) if ([s isKindOfClass:XCGlassView.class]) dark = ((XCGlassView *)s).glassDark;
        ghost = [[UIView alloc] initWithFrame:CGRectMake(0, 0, full.size.width, full.size.height)];
        CopyRows(content, content, CGPointMake(full.origin.x - content.frame.origin.x, full.origin.y - content.frame.origin.y),
                 ghost, dark ? UIColor.whiteColor : UIColor.blackColor, 0);
    }
    if (host != win) { [mc removeFromSuperview]; [win addSubview:mc]; }
    mc.transform = CGAffineTransformIdentity;
    mc.userInteractionEnabled = NO;   // a touch on the tile under it must get through: it reopens the list
    MorphStart(mc, from, src, MenuTileRadius(src.size), YES, YES);
    DropTileStandIn(mc);
    if (ghost) {
        ghost.userInteractionEnabled = NO;
        XCMorph *m = objc_getAssociatedObject(mc, kMenuMorphKey);
        if (m.liquid) [mc addSubview:ghost];   // over the glass: the list is seen to blur and fade, not vanish
        else [win addSubview:ghost];
        m.ghost = ghost;
        m.ghostFrom = rowsAlpha;
        [m apply];
    }
    UIView *snap = objc_getAssociatedObject(content, kMenuSnapKey);
    if (snap) {   // the tile's glyph and label arrive with the shape
        snap.userInteractionEnabled = NO;
        snap.transform = CGAffineTransformIdentity;
        snap.frame = src;
        snap.alpha = 1.0;
        [win addSubview:snap];
        objc_setAssociatedObject(mc, kMenuStandKey, snap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"];
        a.fromValue = @0.0; a.toValue = @1.0;
        a.beginTime = CACurrentMediaTime() + XC_MORPH_CLOSE_TIME * 0.3; a.duration = XC_MORPH_CLOSE_TIME * 0.7;
        a.fillMode = kCAFillModeBackwards;
        [snap.layer addAnimation:a forKey:@"xc.menu.snap"];
    }
    __weak XCMenuCardView *wm = mc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kMenuHandoff + 0.02) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        XCMenuCardView *m = wm;
        if (!m || [objc_getAssociatedObject(m, kMenuCloseTokenKey) integerValue] != token) return;   // opened again meanwhile
        MorphStop(m);
        MenuBlobEnd(m);
        DropTileStandIn(m);
        m.hidden = YES;
        objc_setAssociatedObject(m, kMenuClosingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [m.layer removeAnimationForKey:@"xc.menu.fade"];
    });
}

static void RegisterGlassView(XCGlassView *g) {
    if (!gGlassViews) gGlassViews = [NSHashTable weakObjectsHashTable];
    [gGlassViews addObject:g];
    if (!gGlassObserverSet) {
        gGlassObserverSet = YES;
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            GlassParametersReloaded, CFSTR("xenon.liquidglass/ParametersReloaded"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}

static const void *kRowTextKey = &kRowTextKey;   // on a row: whether it showed a name when last looked at

// A row of the list that has a name. The stock list keeps empty rows around (a card of six rows for two
// devices), and the card is as high as the rows that say something.
static BOOL MenuRowHasText(UIView *item) {
    for (UIView *s in item.subviews) {
        if (![NSStringFromClass(s.class) isEqualToString:@"BSUIEmojiLabelView"]) continue;
        for (UIView *l in s.subviews) {
            if (![l isKindOfClass:UILabel.class]) continue;
            NSString *t = ((UILabel *)l).text;
            if ([t stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0 && ![t isEqualToString:@"(null)"]) return YES;
        }
    }
    return NO;
}

// Reference rows: a name with a status line is taller than a name alone (a network).
static CGFloat MenuRowHeight(UIView *item) {
    int lines = 0;
    for (UIView *s in item.subviews) {
        if (![NSStringFromClass(s.class) isEqualToString:@"BSUIEmojiLabelView"]) continue;
        for (UIView *l in s.subviews) {
            if (![l isKindOfClass:UILabel.class]) continue;
            NSString *t = ((UILabel *)l).text;
            if ([t stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0 && ![t isEqualToString:@"(null)"]) lines++;
        }
    }
    return lines > 1 ? 58.0 : 44.0;
}

// The list is all rows, the rows are controls and the stock card has its own slide-to-pick gesture, so a drag
// never scrolled. The scroll view is let through, and a drag that scrolls takes the touch from everything else.
@interface XCMenuScrollTarget : NSObject
- (void)panned:(UIPanGestureRecognizer *)pan;
@end
@implementation XCMenuScrollTarget
- (void)panned:(UIPanGestureRecognizer *)pan {
    UIScrollView *sc = (UIScrollView *)pan.view;
    if (pan.state != UIGestureRecognizerStateBegan || sc.contentSize.height <= sc.bounds.size.height + 1.0) return;
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    for (UIView *v = sc; v && views.count < 5; v = v.superview) {
        [views addObject:v];
        if (object_getClass(v) == gMenuContentClass) break;
    }
    for (UIView *st in sc.subviews) [views addObjectsFromArray:st.subviews];
    for (UIView *v in views)
        for (UIGestureRecognizer *g in v.gestureRecognizers)
            if (g != pan && g.enabled) { g.enabled = NO; g.enabled = YES; }
}
@end

static BOOL xcsc_cancel(id self, SEL _cmd, UIView *v) { return YES; }
static BOOL xcsc_together(id self, SEL _cmd, UIGestureRecognizer *a, UIGestureRecognizer *b) { return YES; }

static void AdoptMenuScroll(UIScrollView *sc) {
    static const void *kAdopted = &kAdopted;
    if (!sc || objc_getAssociatedObject(sc, kAdopted) || object_getClass(sc) != [sc class]) return;
    NSString *name = [@"XCMenuScroll_" stringByAppendingString:NSStringFromClass([sc class])];
    Class c = NSClassFromString(name);
    if (!c) {
        c = objc_allocateClassPair([sc class], name.UTF8String, 0);
        if (!c) return;
        class_addMethod(c, @selector(touchesShouldCancelInContentView:), (IMP)xcsc_cancel, "B@:@");
        class_addMethod(c, @selector(gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:), (IMP)xcsc_together, "B@:@@");
        objc_registerClassPair(c);
    }
    object_setClass(sc, c);
    static XCMenuScrollTarget *target;
    if (!target) target = [XCMenuScrollTarget new];
    [sc.panGestureRecognizer addTarget:target action:@selector(panned:)];
    sc.canCancelContentTouches = YES;
    objc_setAssociatedObject(sc, kAdopted, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// The stock rows ask for their own height (69 pt), and a stack held to the card's row heights squeezes the
// first rows to make room, some to nothing: the networks that "were missing". A height constraint on each row
// settles it inside Auto Layout; nothing is placed by hand.
static void PinRowHeight(UIView *row, CGFloat h) {
    static const void *kPin = &kPin;
    NSLayoutConstraint *c = objc_getAssociatedObject(row, kPin);
    if (!c) {
        c = [row.heightAnchor constraintEqualToConstant:h];
        c.priority = 999;
        objc_setAssociatedObject(row, kPin, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (fabs(c.constant - h) > 0.5) c.constant = h;
    if (!c.active) c.active = YES;
}

// Top of the first row and bottom of the last one, in the scroll view's content.
static BOOL MenuRowExtent(UIScrollView *sc, CGFloat *first, CGFloat *last) {
    CGFloat lo = CGFLOAT_MAX, hi = -CGFLOAT_MAX;
    NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:sc];
    for (NSUInteger i = 0; i < q.count && i < 120; i++) {
        for (UIView *a in q[i].subviews) {
            if (![NSStringFromClass(a.class) isEqualToString:@"CCUIMenuModuleItemView"]) { [q addObject:a]; continue; }
            if (a.hidden || a.bounds.size.height < 20.0) continue;
            CGRect r = [a.superview convertRect:a.frame toView:sc];
            lo = MIN(lo, CGRectGetMinY(r));
            hi = MAX(hi, CGRectGetMaxY(r));
        }
    }
    if (hi <= lo) return NO;
    *first = lo;
    *last = hi;
    return YES;
}

// The reference menu card is less rounded than a tile, and the module cap (maxRadius, 46 pt)
// must not reach it: a tall card at 46 pt reads as a pill. Wide cards keep a little more
// roundness than tall ones, hence the width term.
static CGFloat LGMenuCardRadius(CGFloat cardW, CGFloat cardH) {
    return MIN(34.0, MIN(cardW, cardH) / 2.0);   // the reference's corners, whatever the card's height
}

// The tallest a list card can be. In landscape the window is 375 high and the card nearly fills it.
static CGFloat CardMaxH(CGSize ws) { return ws.width > ws.height ? ws.height : ws.height * 0.85; }

static void LayoutMenuContentNow(UIView *content);
static void LayoutMenuContent(UIView *content) {
    CFTimeInterval began = CACurrentMediaTime();
    LayoutMenuContentNow(content);
    gLayoutWorst = MAX(gLayoutWorst, (CACurrentMediaTime() - began) * 1000.0);
}
static void LayoutMenuContentNow(UIView *content) {
    if (!gEnabled || !gStyleMenus) return;
    UIView *panel = content.superview;
    CGFloat W0 = content.bounds.size.width, H = content.bounds.size.height;
    UIWindow *win = content.window;
    CGSize ws = win ? win.bounds.size : CGSizeMake(10000.0, 10000.0);
    // a list card is a card: not a tile (142 x 64) and not the page
    BOOL isCard = W0 >= 250.0 && H >= 150.0 && W0 <= ws.width - 12.0 && H <= CardMaxH(ws);
    XCMenuCardView *mc = objc_getAssociatedObject(content, kMenuCardKey);
    static int sideways;
    if (win && ws.width > ws.height && W0 >= 250.0 && sideways < 8) {
        sideways++;
        MenuLog([NSString stringWithFormat:@"landscape content=%@ window=%@ card=%d\n", NSStringFromCGSize(content.bounds.size), NSStringFromCGSize(ws), isCard]);
    }
    if (!isCard) {
        // a tile: remember where it is (the card comes out of it), and give the tile back what the card took
        if (win && W0 > 20.0 && H > 20.0 && W0 < 250.0) {
            CGRect at = [content convertRect:content.bounds toView:nil];
            if (fabs(at.origin.x) > 0.5 || fabs(at.origin.y) > 0.5)
                objc_setAssociatedObject(content, kMenuSrcKey, [NSValue valueWithCGRect:at], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        objc_setAssociatedObject(content, kMenuClosingUntilKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (objc_getAssociatedObject(content, kMenuOpenKey)) CloseMenuCard(content);   // it goes back into its tile
        else {
            MenuUnshift(content);
            if (mc && !mc.hidden && !objc_getAssociatedObject(mc, kMenuClosingKey)) mc.hidden = YES;
        }
        return;
    }
    {   // the card is on its way back into its tile: the stock close shrinking the content is not a new open
        NSNumber *until = objc_getAssociatedObject(content, kMenuClosingUntilKey);
        if (until && CACurrentMediaTime() < until.doubleValue) {
            NSValue *tile = objc_getAssociatedObject(content, kMenuSrcKey);
            BOOL again = tile && gMenuTouchAt > [objc_getAssociatedObject(content, kMenuClosedAtKey) doubleValue] &&
                         CGRectContainsPoint(tile.CGRectValue, gMenuTouchPoint);
            if (!again) return;
        }
    }

    // the card: narrower than the stock one, on the side of the tile it comes out of
    NSValue *sv = objc_getAssociatedObject(content, kMenuSrcKey);
    CGRect src = sv ? sv.CGRectValue : CGRectNull;
    CGFloat cardW = MIN(W0, floor(ws.width * 0.645 + 0.5));
    BOOL right = CGRectIsNull(src) ? YES : CGRectGetMidX(src) > ws.width * 0.5;
    CGFloat pwX = (ws.width - W0) * 0.5, pwY = (ws.height - H) * 0.5;   // the stock card is centred in the window
    CGFloat x0 = CGRectIsNull(src) ? W0 - cardW
                                   : (right ? CGRectGetMaxX(src) + 3.0 - pwX - cardW : CGRectGetMinX(src) - 3.0 - pwX);
    x0 = MAX(0.0, MIN(W0 - cardW, floor(x0)));
    CGFloat W = cardW;

    UIView *list = nil, *footer = nil;
    NSMutableArray<UIView *> *thin = [NSMutableArray array];
    // the list is whatever holds the scroll view, however deep: the scroll view and every holder on the way fill
    // the space, everything else in the stock card (title, status line, glyph in its circle, the dark well) goes
    UIScrollView *sc = nil;
    {
        NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:content];
        for (int d = 0; d < 5 && !sc && q.count; d++) {
            NSMutableArray<UIView *> *nx = [NSMutableArray array];
            for (UIView *n in q) for (UIView *c in n.subviews) {
                if ([c isKindOfClass:UIScrollView.class]) { sc = (UIScrollView *)c; break; }
                [nx addObject:c];
            }
            q = nx;
        }
    }
    // The settings row is the menu row outside the scroll view. Opened from a tile on the main page it sits one
    // level down, in a wrapper beside the tile's own face; from the connectivity page it is in the content itself.
    {
        NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:content];
        for (NSUInteger i = 0; i < q.count && i < 60; i++) {
            for (UIView *c in q[i].subviews) {
                if (c == sc) continue;
                if (![NSStringFromClass(c.class) isEqualToString:@"CCUIMenuModuleItemView"]) { [q addObject:c]; continue; }
                if (!footer || c.frame.origin.y > footer.frame.origin.y) footer = c;
            }
        }
    }
    UIView *host = footer && sc && [sc isDescendantOfView:footer.superview] ? footer.superview : content;
    for (UIView *v = host; v != content; v = v.superview) {   // the wrapper takes the whole card area
        if (v.hidden) v.hidden = NO;
        if (!CGRectEqualToRect(v.frame, v.superview.bounds)) v.frame = v.superview.bounds;
    }
    for (UIView *s in host.subviews)
        if (s.bounds.size.height < 1.5 && !s.subviews.count) [thin addObject:s];   // separators
    NSMutableArray<UIView *> *chain = [NSMutableArray array];   // scroll view up to (not including) its host
    for (UIView *v = sc; v && v != host; v = v.superview) [chain addObject:v];
    list = chain.count ? chain.lastObject : nil;
    // No header: the iOS 27 Wi-Fi, Bluetooth and AirDrop lists (reference recordings) are rows and nothing
    // else, the first row starting a few points under the top edge. The module icon, title and status
    // line of the stock card are hidden with the rest of its chrome.
    const CGFloat top = 10.0, footerH = 48.0, bottomPad = 6.0;
    // the card is as high as its list needs (rows, the footer, a little air) from the first layout on, not the
    // stock card's height, so it does not grow after it has opened; its top sits at the tile it came out of
    CGFloat Hc = H, oy = 0.0, needH = 0.0;
    if (sc) {   // the rows are the menu items under the scroll view, however deep
        NSInteger vis = 0;
        CGFloat sum = 0.0;
        NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:sc];
        for (NSUInteger i = 0; i < q.count && i < 120; i++) {
            for (UIView *a in q[i].subviews) {
                if ([NSStringFromClass(a.class) isEqualToString:@"CCUIMenuModuleItemView"]) {
                    BOOL has = MenuRowHasText(a);
                    if (a.hidden == has) a.hidden = !has;   // the stock list keeps six rows, the unused ones holding a space
                    if (has) { vis++; sum += MenuRowHeight(a); }
                    continue;
                }
                [q addObject:a];
            }
        }
        CGFloat rows = vis >= 2 ? sum : sum + (2 - vis) * 44.0;
        CGFloat first = 0.0, last = 0.0;   // the stock stack can space the rows wider than asked
        if (MenuRowExtent(sc, &first, &last)) rows = MAX(rows, last - first);
        CGFloat need = top + rows + 8.0 + (footer ? footerH + bottomPad : bottomPad);
        needH = MAX(112.0, MIN(MIN(504.0, ws.height * 0.62), ceil(need)));
        Hc = MIN(H, needH);
    }
    CGPoint moved = CGPointZero;   // how far the card is taken from where the stock layout has it
    if (!CGRectIsNull(src)) {
        oy = MAX(0.0, floor((H - Hc) * 0.5));
        CGFloat cardX = right ? CGRectGetMaxX(src) + 3.0 - cardW : CGRectGetMinX(src) - 3.0;
        cardX = MAX(8.0, MIN(ws.width - 8.0 - cardW, floor(cardX)));
        CGFloat cardY = floor(xcMenuTop(CGRectGetMinY(src), CGRectGetMaxY(src), Hc, ws.height));
        CGPoint origin = CGPointMake(cardX - x0, cardY - oy);
        MenuPlace(content, ws, origin);
        moved = CGPointMake(origin.x - pwX, origin.y - pwY);
    }
    CGFloat footerY = footer ? oy + Hc - footerH - bottomPad : oy + Hc - bottomPad;
    for (UIView *t in thin) {
        // a separator above the list belongs to the header: hide it, but leave the header views
        BOOL headerRule = t.frame.origin.y < H * 0.5 && !(t.frame.origin.y >= oy + Hc * 0.5);
        if (headerRule) { MenuHide(content, t); continue; }
        t.hidden = NO;
        t.layer.filters = nil;
        t.layer.compositingFilter = nil;
        t.alpha = 1.0;
        t.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        // the reference draws a hairline inset from both edges, not an edge-to-edge rule
        CGRect tf = CGRectMake(x0 + 18.0, footerY - 0.5,
                               MAX(0.0, W - 36.0), MAX(0.5, 1.0 / MAX(1.0, win.screen.scale)));
        if (!CGRectEqualToRect(t.frame, tf)) t.frame = tf;
    }
    if (footer && !CGRectEqualToRect(footer.frame, CGRectMake(x0, footerY, W, footerH))) footer.frame = CGRectMake(x0, footerY, W, footerH);
    if (footer) { if (footer.hidden) { footer.hidden = NO; objc_setAssociatedObject(content, kMenuShownFooterKey, footer, OBJC_ASSOCIATION_RETAIN_NONATOMIC); } if (footer.alpha < 1.0) footer.alpha = 1.0; }   // the stock card keeps its settings row hidden until it is full size
    if (list) {
        if (list.hidden) list.hidden = NO;
        CGRect lf = CGRectMake(x0, oy + top, W, MAX(0.0, footerY - 0.5 - (oy + top)));
        if (!CGRectEqualToRect(list.frame, lf)) list.frame = lf;
        for (NSInteger i = (NSInteger)chain.count - 2; i >= 0; i--) {   // every holder below the list fills its parent
            UIView *v = chain[(NSUInteger)i];
            if (v.hidden) v.hidden = NO;
            if (!CGRectEqualToRect(v.frame, v.superview.bounds)) v.frame = v.superview.bounds;
        }
        for (UIView *st in sc.subviews) {
            if (![st isKindOfClass:UIStackView.class]) continue;
            if (fabs(st.frame.size.width - W) > 0.5) { CGRect f = st.frame; f.size.width = W; st.frame = f; }
        }
        // The stock rows are 69.3 pt; the reference's are smaller. Resize the rows and the stack that
        // holds them, or the card is taller than its content and the rows stay heavy.
        NSMutableArray<UIView *> *rows = [NSMutableArray array];
        NSMutableArray<UIView *> *q2 = [NSMutableArray arrayWithObject:sc];
        for (NSUInteger i = 0; i < q2.count && i < 120; i++) {
            for (UIView *a in q2[i].subviews) {
                if ([NSStringFromClass(a.class) isEqualToString:@"CCUIMenuModuleItemView"]) { [rows addObject:a]; continue; }
                [q2 addObject:a];
            }
        }
        for (UIView *r in rows) {
            if (r.hidden) continue;
            CGRect f = r.frame;
            CGFloat rowH = MenuRowHeight(r);
            f.size.height = rowH;
            if ([r.superview isKindOfClass:UIStackView.class]) PinRowHeight(r, rowH);
            else if (!CGRectEqualToRect(r.frame, f)) r.frame = f;
            for (UIView *s in r.subviews) {   // keep the two labels where the reference puts them
                if (![s isKindOfClass:UILabel.class] && [s.subviews count] == 0) continue;
                if (s.frame.origin.y > rowH) { CGRect lf = s.frame; lf.origin.y = 15.0; s.frame = lf; }
            }
        }
        for (UIView *st in sc.subviews) {
            if (![st isKindOfClass:UIStackView.class]) continue;
            CGFloat h = 0.0;
            for (UIView *r in rows) if (!r.hidden) h += MenuRowHeight(r);
            if (h > 0.0 && fabs(st.frame.size.height - h) > 0.5) {
                CGRect f = st.frame; f.size.height = h; st.frame = f;
            }
        }
        if (fabs(sc.contentSize.width - W) > 0.5) sc.contentSize = CGSizeMake(W, sc.contentSize.height);
        AdoptMenuScroll(sc);
        CGFloat first = 0.0, last = 0.0;
        if (sc && MenuRowExtent(sc, &first, &last)) {
            // the stock card sizes what can be scrolled for its own rows and height
            CGFloat whole = MAX(last, lf.size.height);
            if (fabs(sc.contentSize.height - whole) > 0.5) sc.contentSize = CGSizeMake(W, whole);
            if (!sc.scrollEnabled) sc.scrollEnabled = YES;
            // a list that fits starts at its first row, never scrolled part way
            if (!sc.isDragging && !sc.isDecelerating && last - first <= lf.size.height + 1.0 && fabs(sc.contentOffset.y - first) > 0.5)
                sc.contentOffset = CGPointMake(0.0, first);
        }
    }
    // everything else on the way down is stock chrome
    {
        NSMutableArray<UIView *> *holders = [NSMutableArray arrayWithObject:content];
        for (UIView *v = host; v != content; v = v.superview) [holders addObject:v];
        for (UIView *v in chain) if (v != sc) [holders addObject:v];
        for (UIView *h in holders) for (UIView *s in h.subviews) {
            if ([host isDescendantOfView:s]) continue;
            if ([s isKindOfClass:UIActivityIndicatorView.class]) {
                // in the middle while the list is empty; once names are there, out of their way at the top right
                BOOL empty = !sc || !MenuRowExtent(sc, &(CGFloat){0.0}, &(CGFloat){0.0});
                CGPoint at = empty ? CGPointMake(x0 + W / 2.0, oy + (Hc - footerH) / 2.0) : CGPointMake(x0 + W - 26.0, oy + top + 22.0);
                CGPoint mid = [content convertPoint:at toView:h];
                if (!CGPointEqualToPoint(s.center, mid)) s.center = mid;
                continue;
            }
            if ([chain containsObject:s] || s == footer || [thin containsObject:s]) continue;
            MenuHide(content, s);
        }
    }
    static int dumped;
    if (dumped < 3 && W0 > 300.0) {
        dumped++;
        NSMutableString *d = [NSMutableString stringWithFormat:@"card content %@ list=%@ sc=%d footer=%@\n", NSStringFromCGSize(content.bounds.size),
                              list ? NSStringFromClass(list.class) : @"-", sc != nil, footer ? @"yes" : @"no"];
        NSMutableArray *stack = [NSMutableArray arrayWithObject:content];
        NSMutableArray *depths = [NSMutableArray arrayWithObject:@0];
        int n = 0;
        while (stack.count && n++ < 40) {
            UIView *v = stack.firstObject; int dp = [depths.firstObject intValue];
            [stack removeObjectAtIndex:0]; [depths removeObjectAtIndex:0];
            [d appendFormat:@"%*s%@ %@ h=%d\n", dp * 2, "", NSStringFromClass(object_getClass(v)), NSStringFromCGRect(v.frame), v.hidden];
            if (dp < 3) for (UIView *c in v.subviews) { [stack addObject:c]; [depths addObject:@(dp + 1)]; }
        }
        MenuLog(d);
    }

    // the height the list needs: the card follows it, up to what fits under the header
    // (never shorter than the stock module: when the module itself shrinks the system moves and re-lays it out
    // while it opens; the card is as high as its list inside the stock height)
    if (needH > 0.0) {
        UIViewController *vc = MenuController(content);
        if (vc) {
            AdoptMenuController(vc);
            LogMenuController(vc);
            CGSize pcs = vc.preferredContentSize;
            CGFloat wantH = MAX(needH, pcs.height);
            NSNumber *cur = objc_getAssociatedObject(vc, kMenuWantHKey);
            if (!cur || fabs(cur.doubleValue - wantH) > 1.0) {
                objc_setAssociatedObject(vc, kMenuWantHKey, @(wantH), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (fabs(pcs.height - wantH) > 1.0) vc.preferredContentSize = CGSizeMake(pcs.width > 1.0 ? pcs.width : W0, wantH);
            }
        }
    }
    {   // what the card did, for the log
        static int laid;
        if (laid < 12) {
            laid++;
            MenuLog([NSString stringWithFormat:@"card layout #%d content=%@ H=%.1f need=%.1f Hc=%.1f oy=%.1f src=%@ mcHidden=%d\n", laid,
                     NSStringFromCGSize(content.bounds.size), H, needH, Hc, oy, NSStringFromCGRect(CGRectIsNull(src) ? CGRectZero : src), mc ? mc.hidden : -1]);
        }
    }

    // the card's own glass, under the content
    const CGFloat r = LGMenuCardRadius(W, Hc);
    CGRect cr = CGRectMake(x0, oy, W, Hc);
    BOOL dark = IsDarkUI(panel);
    if (gGlass > 0.001) {
        if (!mc) {
            mc = [[XCMenuCardView alloc] initWithFrame:cr];
            mc.userInteractionEnabled = NO;
            mc.layer.masksToBounds = YES;
            XCGlassView *g = [[XCGlassView alloc] initWithFrame:mc.bounds];
            [mc addSubview:g];
            RegisterGlassView(g);
            if (!gMenuCards) gMenuCards = [NSHashTable weakObjectsHashTable];
            [gMenuCards addObject:mc];
            objc_setAssociatedObject(content, kMenuCardKey, mc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        for (UIView *o in panel.subviews.copy)    // a card left behind by a content view the system has since replaced
            if ([o isKindOfClass:XCMenuCardView.class] && o != mc) [o removeFromSuperview];
        if (mc.hidden) mc.hidden = NO;
        NSArray *sib = panel.subviews;
        if (mc.superview != panel || [sib indexOfObject:mc] > [sib indexOfObject:content]) [panel insertSubview:mc belowSubview:content];
        if (!CGRectEqualToRect(mc.frame, cr)) mc.frame = cr;
        objc_setAssociatedObject(mc, kMenuShownKey, [NSValue valueWithCGRect:CGRectOffset(cr, pwX + moved.x, pwY + moved.y)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        mc.layer.cornerCurve = (gContinuous ? kCACornerCurveContinuous : kCACornerCurveCircular);
        mc.layer.cornerRadius = r;
        XCGlassView *g = nil;
        for (UIView *s in mc.subviews) if ([s isKindOfClass:XCGlassView.class]) g = (XCGlassView *)s;
        if (g) {
            if (!CGRectEqualToRect(g.frame, mc.bounds)) g.frame = mc.bounds;   // follows the start rect
            g.layer.cornerCurve = GlassCurve(mc.bounds.size, r);
            g.layer.cornerRadius = r;
            g.layer.masksToBounds = YES;
            g.glassRadius = r;
            g.glassDark = dark;
            // a menu is frosted, not clear: what is behind it (the tiles) shows only as a soft tone, never as shapes
            g.backgroundColor = dark ? [UIColor colorWithWhite:0.10 alpha:0.72] : [UIColor colorWithWhite:0.96 alpha:0.74];
            [g attachFilter];
        }
        ApplyDecor(mc, mc.bounds, r);
        {   // a layout pass during the morph: the card ends here now, and keeps the shape of this frame
            XCMorph *m = objc_getAssociatedObject(mc, kMenuMorphKey);
            if (m && !m.closing) { m.to = ShapeOf(cr, r); }
        }
        MenuCardEdges(mc, YES);   // the reference menu has a quiet edge: a soft hairline, no streak or glints
        {   // any other clipping view the size of the card takes the card's corner (radius and curve): two
            // different corners one over the other read as a second outline at the bottom of the card
            UIView *cardRoot = panel.superview.superview ?: panel.superview ?: panel;
            NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:cardRoot];
            for (NSUInteger i = 0; i < q.count && i < 80; i++) {
                for (UIView *s2 in q[i].subviews) {
                    [q addObject:s2];
                    if (s2 == mc || [s2 isKindOfClass:XCGlassView.class] || s2.superview == mc) continue;
                    CGSize z = s2.bounds.size;
                    if (fabs(z.width - cr.size.width) > 3.0 || fabs(z.height - cr.size.height) > 3.0) continue;
                    if (!s2.layer.masksToBounds || s2.layer.cornerRadius < 0.5) continue;
                    NSString *cv = gContinuous ? kCACornerCurveContinuous : kCACornerCurveCircular;
                    if (![s2.layer.cornerCurve isEqual:cv]) s2.layer.cornerCurve = cv;
                    if (fabs(s2.layer.cornerRadius - r) > 0.05) s2.layer.cornerRadius = r;
                }
            }
            static int menuDumps;
            if (menuDumps < 2) {
                menuDumps++;
                NSMutableString *d = [NSMutableString stringWithFormat:@"menu layers (card %@ r=%.1f):\n", NSStringFromCGRect(cr), r];
                DumpLayerShapes(d, cardRoot.layer, 0, 7);
                MenuLog(d);
            }
        }
        if (!gMenuPanels) gMenuPanels = [NSHashTable weakObjectsHashTable];
        [gMenuPanels addObject:panel];
        HideDecor(panel);
        if (panel.superview) HideDecor(panel.superview);
        HideInnerGlass(panel, nil, YES, 0);
        {   // nothing inside the list draws a rim or a glass either: the one rounded shape is the card
            NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:content];
            for (NSUInteger i = 0; i < q.count && i < 160; i++) {
                UIView *v = q[i];
                if (v != content) HideDecor(v);
                [q addObjectsFromArray:v.subviews];
            }
        }
        // the stock card: its material and the tile's fill, glyph and rim stay out of sight while the list is up
        for (UIView *t in panel.subviews) {
            if (t == mc || t == content) continue;
            if (IsExactMaterial(t)) { if (!t.hidden) t.hidden = YES; continue; }
            // The stock expanded tile carries a white fill (alpha 0.82 on an iPhone XS). Fading its
            // opacity still leaves it compositing under the card as a bright surface; hide it, and
            // every one of its descendants, while the card is up.
            if ([NSStringFromClass(t.class) isEqualToString:@"CCUIControlTemplateView"]) {
                if (!t.hidden) {
                    t.hidden = YES;
                    NSHashTable *stock = objc_getAssociatedObject(content, kMenuStockKey);
                    if (!stock) { stock = [NSHashTable weakObjectsHashTable]; objc_setAssociatedObject(content, kMenuStockKey, stock, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
                    [stock addObject:t];
                }
                t.userInteractionEnabled = NO;
                continue;
            }
            // Cut to zero this is a hole in the page for the length of the spring, and the card then
            // reads as a second object laid over it. Fade it out as the card grows instead, so at the
            // midpoint there is one surface, not a card over a gap.
            NSMapTable *faded = objc_getAssociatedObject(content, kMenuFadedKey);
            if (!faded) { faded = [NSMapTable weakToStrongObjectsMapTable]; objc_setAssociatedObject(content, kMenuFadedKey, faded, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            if (![faded objectForKey:t]) [faded setObject:@[@(t.layer.opacity), @(t.userInteractionEnabled)] forKey:t];
            if (MotionAllowed()) {
                CGFloat from = t.layer.opacity;
                CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
                fade.fromValue = @(from);
                fade.toValue = @0.0;
                fade.beginTime = CACurrentMediaTime() + XC_MORPH_OPEN_TIME * 0.2;
                fade.duration = MAX(0.05, XC_MORPH_OPEN_TIME * 0.6);
                fade.fillMode = kCAFillModeBackwards;
                [t.layer addAnimation:fade forKey:@"xc.menu.srcfade"];
            }
            t.layer.opacity = 0.0;
            t.userInteractionEnabled = NO;
        }
        if (!objc_getAssociatedObject(content, kMenuOpenKey)) {
            objc_setAssociatedObject(content, kMenuOpenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            // whatever an unfinished close left: the list held invisible, the card cut to its tile
            [content.layer removeAnimationForKey:@"xc.menu.out"];
            objc_setAssociatedObject(content, kMenuClosingUntilKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            XCShape reached = { 0 };
            BOOL resume = NO;
            CGFloat reachedAlpha = 0.0;
            XCMorph *old = objc_getAssociatedObject(mc, kMenuMorphKey);
            if (old.closing) { reached = old.now; resume = YES; reachedAlpha = old.ghost.alpha; }
            if (mc) {
                MorphStop(mc);
                MenuBlobEnd(mc);
                mc.alpha = 1.0;
                mc.userInteractionEnabled = YES;
                objc_setAssociatedObject(mc, kMenuClosingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            WatchMenuCard(content);
            MenuPlaceHold(content);
            HoldPageStill(panel);
            __weak UIView *wc = content, *wp = panel;
            for (NSNumber *d in @[@0.0, @0.55, @0.9, @1.5]) {   // none while the shape moves: each one drops frames
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    UIView *c = wc, *pn = wp;
                    if (c && pn && objc_getAssociatedObject(c, kMenuOpenKey)) { RestorePageAlphas(pn); HideInnerGlass(pn, nil, YES, 0); }
                });
            }
            // A source rect with its origin at 0,0 is not a tile: it was taken while the content view was
            // still outside the window. Then the card just appears where it belongs.
            BOOL srcUsable = !CGRectIsNull(src) && src.size.width >= 20.0 && src.size.height >= 20.0 &&
                             src.size.width < ws.width - 12.0 && (fabs(src.origin.x) > 0.5 || fabs(src.origin.y) > 0.5);
            if (srcUsable)
                AnimateMenuCardOpen(mc, content, [panel convertRect:src fromView:nil], cr, r, resume ? &reached : NULL, reachedAlpha);
        } else {
            [(XCMorph *)objc_getAssociatedObject(mc, kMenuMorphKey) apply];
        }
    }
}

// The list opens from the tile that is touched: where that tile is, at the moment of the touch, is where
// the card comes out of. (The card's content view sits next to the tile's fill in one panel.)
static void MenuNoteTouch(UIWindow *w, UIEvent *e) {
    if (!gEnabled || !gStyleMenus || !gMenuContentClass) return;
    for (UITouch *t in e.allTouches) {
        if (t.phase != UITouchPhaseBegan) continue;
        gPageHold.until = 0;   // a finger moves the pages again, wherever it lands
        // only touches that land inside Control Center are of interest, not the home screen or lock screen
        BOOL inCC = NO;
        int up = 0;
        for (UIView *a = t.view; a && up < 14; a = a.superview, up++)
            if (strncmp(class_getName(object_getClass(a)), "CCUI", 4) == 0) { inCC = YES; break; }
        if (!inCC) return;
        gMenuTouchAt = CACurrentMediaTime();
        gMenuTouchPoint = [t locationInView:nil];
        int depth = 0;
        for (UIView *a = t.view; a && depth < 10; a = a.superview, depth++) {
            for (UIView *s in a.subviews) {
                if (!gMenuContentClass || object_getClass(s) != gMenuContentClass || s.bounds.size.width >= 250.0 || s.bounds.size.width < 20.0) continue;
                objc_setAssociatedObject(s, kMenuSrcKey, [NSValue valueWithCGRect:[s convertRect:s.bounds toView:nil]], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                UIView *tile = s;   // the whole tile: its fill, glyph and label
                while (tile.superview && fabs(tile.superview.bounds.size.width - s.bounds.size.width) < 2.0 &&
                       fabs(tile.superview.bounds.size.height - s.bounds.size.height) < 2.0) tile = tile.superview;
                // while a list is up or on its way back the tile is blank: the picture taken before it stays
                NSNumber *closed = objc_getAssociatedObject(s, kMenuClosedAtKey);
                if (!objc_getAssociatedObject(s, kMenuOpenKey) && !(closed && CACurrentMediaTime() - closed.doubleValue < kMenuHandoff + 0.1))
                    objc_setAssociatedObject(s, kMenuSnapKey, [tile snapshotViewAfterScreenUpdates:NO], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (!gPageAlphas) gPageAlphas = [NSMapTable weakToStrongObjectsMapTable];
                if (!gPageShapes) gPageShapes = [NSMapTable weakToStrongObjectsMapTable];
                [gPageAlphas removeAllObjects];
                [gPageShapes removeAllObjects];
                int budget = 6000;
                SnapshotPageAlphas(w, 0, &budget);
                return;
            }
        }
        // a button inside the connectivity page opens its list too: the page is noted before that touch
        // fades the other tiles, whatever was touched
        if (!MenuCardActiveIn(w)) {
            if (!gPageAlphas) gPageAlphas = [NSMapTable weakToStrongObjectsMapTable];
            if (!gPageShapes) gPageShapes = [NSMapTable weakToStrongObjectsMapTable];
            [gPageAlphas removeAllObjects];
            [gPageShapes removeAllObjects];
            int budget = 6000;
            SnapshotPageAlphas(w, 0, &budget);
        }
        return;
    }
}


// A row of the list answers the finger: a soft light under it while it is down, and, once it is let go on a
// device that is not connected, the loading circle at its end while the connection is made.
static const void *kRowLitKey = &kRowLitKey;
static const void *kRowSpinKey = &kRowSpinKey;

static UIView *MenuItemFor(UIView *hit) {
    int n = 0;
    for (UIView *a = hit; a && n < 8; a = a.superview, n++)
        if ([NSStringFromClass(a.class) isEqualToString:@"CCUIMenuModuleItemView"]) return a;
    return nil;
}

static void RowLight(UIView *item, BOOL on) {
    UIView *l = objc_getAssociatedObject(item, kRowLitKey);
    if (!l && on) {
        l = [UIView new];
        l.userInteractionEnabled = NO;
        l.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        l.layer.cornerCurve = kCACornerCurveContinuous;
        l.alpha = 0.0;
        [item insertSubview:l atIndex:0];
        objc_setAssociatedObject(item, kRowLitKey, l, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!l) return;
    if (on) {
        l.frame = CGRectInset(item.bounds, 8.0, 2.0);
        l.layer.cornerRadius = l.bounds.size.height / 2.0;
    }
    [UIView animateWithDuration:on ? 0.08 : 0.3 delay:0.0 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ l.alpha = on ? 1.0 : 0.0; } completion:nil];
}

static BOOL RowConnected(UIView *item) {
    for (UIView *s in item.subviews) {
        if (![NSStringFromClass(s.class) isEqualToString:@"BSUIEmojiLabelView"]) continue;
        for (UIView *l in s.subviews) {
            if (![l isKindOfClass:UILabel.class]) continue;
            NSString *t = ((UILabel *)l).text;
            if ([t isEqualToString:@"Connected"] || [t isEqualToString:@"On"]) return YES;
        }
    }
    return NO;
}

static void RowSpinner(UIView *item) {
    UIActivityIndicatorView *old = objc_getAssociatedObject(item, kRowSpinKey);
    if (old) return;
    UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    sp.color = [UIColor whiteColor];
    sp.userInteractionEnabled = NO;
    sp.center = CGPointMake(item.bounds.size.width - 30.0, item.bounds.size.height / 2.0);
    sp.alpha = 0.0;
    [item addSubview:sp];
    [sp startAnimating];
    objc_setAssociatedObject(item, kRowSpinKey, sp, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [UIView animateWithDuration:0.15 animations:^{ sp.alpha = 1.0; }];
    __weak UIView *wi = item;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(7.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *i = wi;
        if (!i) return;
        UIActivityIndicatorView *s2 = objc_getAssociatedObject(i, kRowSpinKey);
        objc_setAssociatedObject(i, kRowSpinKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [UIView animateWithDuration:0.2 animations:^{ s2.alpha = 0.0; } completion:^(BOOL f) { [s2 removeFromSuperview]; }];
    });
}

static NSMapTable<UITouch *, UIView *> *gRowTouches;
static const void *kRowStartKey = &kRowStartKey;

static void MenuRowTouch(UIWindow *w, UIEvent *e) {
    if (!gEnabled || !gStyleMenus) return;
    if (!gRowTouches) gRowTouches = [NSMapTable weakToWeakObjectsMapTable];
    for (UITouch *t in [e touchesForWindow:w]) {
        if (t.phase == UITouchPhaseBegan) {
            UIView *hit = t.view ?: [w hitTest:[t locationInView:w] withEvent:e];
            UIView *item = MenuItemFor(hit);
            if (!item || !InOpenMenuCard(item)) continue;
            [gRowTouches setObject:item forKey:t];
            objc_setAssociatedObject(item, kRowStartKey, [NSValue valueWithCGPoint:[t locationInView:w]], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            RowLight(item, YES);
        } else if (t.phase == UITouchPhaseMoved) {   // a drag scrolls, it does not pick
            UIView *item = [gRowTouches objectForKey:t];
            if (!item) continue;
            CGPoint from = [(NSValue *)objc_getAssociatedObject(item, kRowStartKey) CGPointValue], at = [t locationInView:w];
            if (hypot(at.x - from.x, at.y - from.y) > 10.0) { [gRowTouches removeObjectForKey:t]; RowLight(item, NO); }
        } else if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) {
            UIView *item = [gRowTouches objectForKey:t];
            if (!item) continue;
            [gRowTouches removeObjectForKey:t];
            RowLight(item, NO);
            if (t.phase != UITouchPhaseEnded || item.superview == nil) continue;
            CGPoint p = [t locationInView:item];
            if (!CGRectContainsPoint(item.bounds, p) || RowConnected(item)) continue;
            UIView *holder = item.superview;
            if (![holder isKindOfClass:UIStackView.class]) continue;   // the footer opens settings: no circle
            __weak UIView *wi = item;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIView *i = wi;
                if (!i || !i.window) return;
                for (UIView *s in i.subviews) if ([s isKindOfClass:UIActivityIndicatorView.class] && !s.hidden && ((UIActivityIndicatorView *)s).isAnimating) return;   // the stock circle is there
                RowSpinner(i);
            });
        }
    }
}

static void menuContentLayout(UIView *self, SEL _cmd) {
    ((void (*)(UIView *, SEL))class_getMethodImplementation(UIView.class, _cmd))(self, _cmd);
    LayoutMenuContent(self);
}

static void AdoptMenuContent(UIView *content) {
    if (!content || object_getClass(content) != UIView.class) return;   // a KVO'd or already swapped class is left alone
    if (!gMenuContentClass) {
        Class c = objc_allocateClassPair(UIView.class, "XCMenuContentView", 0);
        if (!c) return;
        class_addMethod(c, @selector(layoutSubviews), (IMP)menuContentLayout, "v@:");
        objc_registerClassPair(c);
        gMenuContentClass = c;
    }
    object_setClass(content, gMenuContentClass);
    [content setNeedsLayout];
}

// Rows fall in one after another, a few points and a short fade, as the card opens.
static void AnimateMenuRow(UIView *item) {
    if (!MotionAllowed() || objc_getAssociatedObject(item, kMenuRowAnimKey)) return;
    objc_setAssociatedObject(item, kMenuRowAnimKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSUInteger i = 7;
    if ([item.superview isKindOfClass:UIStackView.class]) {
        i = [((UIStackView *)item.superview).arrangedSubviews indexOfObject:item];
        if (i == NSNotFound) i = 0;
    }
    i = MIN(i, (NSUInteger)8);
    CFTimeInterval begin = CACurrentMediaTime() + 0.05 + 0.028 * (double)i;
    CASpringAnimation *y = Spring(@"transform.translation.y", 14.0, 0.0, 27.0, 260.0);   // ratio about 0.85: settles, no wobble
    y.beginTime = begin; y.fillMode = kCAFillModeBackwards;
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"];
    a.fromValue = @0.0; a.toValue = @1.0; a.duration = 0.2;
    a.beginTime = begin; a.fillMode = kCAFillModeBackwards;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [item.layer addAnimation:y forKey:@"xc.row.y"];
    [item.layer addAnimation:a forKey:@"xc.row.a"];
}

static void StyleMenuItem(UIView *item, BOOL entering) {
    if (!gEnabled || !gStyleMenus || !item.window || !IsListMenu(item)) return;
    UIView *content = nil;
    for (UIView *c = item; c.superview && !content;) {
        UIView *p = c.superview;
        if (p.superview) for (UIView *s in p.superview.subviews) if (IsExactMaterial(s)) { content = p; break; }
        c = p;
        if (!p.superview || [p isKindOfClass:UIWindow.class]) break;
    }
    if (!content) {   // no material next to it: the nearest ancestor that is the size of a card
        for (UIView *a = item.superview; a && ![a isKindOfClass:UIWindow.class]; a = a.superview) {
            CGSize z = a.bounds.size, wz = item.window.bounds.size;
            if (z.width >= 250.0 && z.height >= 150.0 && z.width <= wz.width - 12.0 && z.height <= CardMaxH(wz) &&
                (a.superview == nil || a.superview.bounds.size.width >= z.width)) { content = a; break; }
        }
        static int missing;
        if (missing++ < 4) {
            NSMutableString *chain = [NSMutableString string];
            int n = 0;
            for (UIView *a = item; a && n < 10; a = a.superview, n++)
                [chain appendFormat:@" < %@ %@", NSStringFromClass(object_getClass(a)), NSStringFromCGRect(a.frame)];
            MenuLog([NSString stringWithFormat:@"no card found for row, fallback=%@ chain:%@\n", content ? @"yes" : @"no", chain]);
        }
    }
    // a tile (142 x 64) keeps its rows hidden and unstyled, the page (the full width of the window, which the
    // audit showed hidden by the list code) is no card at all
    if (content) {
        CGSize cs = content.bounds.size, ws = item.window.bounds.size;
        if (cs.width > ws.width - 12.0 || cs.height > CardMaxH(ws)) return;
        AdoptMenuContent(content);
        if (cs.width < 250.0 || cs.height < 150.0) return;
    }
    static int traced;
    if (gDebugDump && traced < 6) {
        traced++;
        MenuLog([NSString stringWithFormat:@"row #%d content=%@ class=%@ footer=%d panel=%@\n", traced,
                          content ? @"found" : @"MISSING", content ? NSStringFromClass(object_getClass(content)) : @"-",
                          item.superview == content, content.superview.subviews]);
    }

    CGSize b = item.bounds.size;
    BOOL footer = ![item.superview isKindOfClass:UIStackView.class];
    if (footer && content) LayoutMenuContent(content);   // the controller may lay the card out after the card view did: once more after the settings row
    NSMutableArray<UIView *> *labs = [NSMutableArray array];
    NSMutableArray<UIView *> *seps = [NSMutableArray array];
    BOOL icon = NO;
    for (UIView *s in item.subviews) {
        NSString *n = NSStringFromClass(s.class);
        if ([n isEqualToString:@"BSUIEmojiLabelView"]) { [labs addObject:s]; continue; }
        if ([s isKindOfClass:UIImageView.class] && !s.hidden && s.alpha > 0.05) { icon = YES; continue; }
        if (s.bounds.size.height < 1.5) { [seps addObject:s]; continue; }                         // the row separators
        if (s.bounds.size.height > 20.0 && s.bounds.size.width >= b.width - 1.0) {                // the press highlight
            CGRect hf = CGRectInset(item.bounds, 8.0, 2.0);
            if (!CGRectEqualToRect(s.frame, hf)) s.frame = hf;
            s.layer.cornerCurve = kCACornerCurveContinuous;
            s.layer.cornerRadius = hf.size.height / 2.0;
            s.layer.masksToBounds = YES;
        }
    }
    if (labs.count && content) {   // the reference rows are bigger: a 16 pt name over a 13 pt status
        for (NSUInteger i = 0; i < labs.count && i < 2; i++) {
            for (UIView *l in labs[i].subviews) {
                if (![l isKindOfClass:UILabel.class]) continue;
                UILabel *ul = (UILabel *)l;
                CGFloat fs = i == 0 ? 16.0 : 13.0;
                if (fabs(ul.font.pointSize - fs) > 0.1) {
                    ul.font = [UIFont systemFontOfSize:fs weight:UIFontWeightRegular];
                    CGRect f = labs[i].frame; f.size.height = ul.text.length > 0 && ![ul.text isEqualToString:@"(null)"] ? ceil(fs * 1.22) : 0.0;
                    labs[i].frame = f; ul.frame = labs[i].bounds;
                }
            }
        }
    }
    if (labs.count) {
        UIView *title = labs[0], *sub = labs.count > 1 ? labs[1] : nil;
        CGFloat th = title.bounds.size.height, sh = sub ? sub.bounds.size.height : 0.0;
        CGFloat total = th + (sh > 0.5 ? 2.0 + sh : 0.0);
        CGFloat x = (icon && !footer) ? title.frame.origin.x : 28.0;
        CGFloat w = MAX(40.0, b.width - x - 20.0);
        CGFloat y0 = floor((b.height - total) / 2.0);
        title.frame = CGRectMake(x, y0, w, th);
        if (sub) sub.frame = CGRectMake(x, y0 + th + 2.0, w, sh);
        if (footer) for (UIView *l in title.subviews) if ([l isKindOfClass:UILabel.class]) ((UILabel *)l).textAlignment = NSTextAlignmentLeft;
    }
    // after the reference: no line between the rows, only the one above the footer (laid out with the card)
    for (UIView *sp in seps) sp.hidden = YES;
    if (content && !footer) {   // a row that gets its name later changes the height of the card
        NSNumber *prev = objc_getAssociatedObject(item, kRowTextKey);
        CGFloat has = MenuRowHasText(item) ? MenuRowHeight(item) : 0.0;
        if (!prev || prev.doubleValue != has) {
            objc_setAssociatedObject(item, kRowTextKey, @(has), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [content setNeedsLayout];
        }
    }
    if (entering) AnimateMenuRow(item);
}

static void (*orig_mi_layout)(UIView *, SEL);
static void new_mi_layout(UIView *self, SEL _cmd) { orig_mi_layout(self, _cmd); StyleMenuItem(self, NO); }
static void (*orig_mi_window)(UIView *, SEL);
static void new_mi_window(UIView *self, SEL _cmd) { orig_mi_window(self, _cmd); StyleMenuItem(self, YES); }

// The row class lives in a framework that may load after this tweak starts (the list opens from a module
// the page loads on demand), so the hook is tried again every time the page styles something until it lands.
static BOOL gMenuItemHooked;
static void EnsureMenuItemHooks(void) {
    if (gMenuItemHooked || !objc_getClass("CCUIMenuModuleItemView")) return;
    BOOL a = InstallHook("CCUIMenuModuleItemView", @selector(layoutSubviews), (IMP)new_mi_layout, (IMP *)&orig_mi_layout);
    BOOL b = InstallHook("CCUIMenuModuleItemView", @selector(didMoveToWindow), (IMP)new_mi_window, (IMP *)&orig_mi_window);
    gMenuItemHooked = a && b;
    MenuLog([NSString stringWithFormat:@"row hook installed=%d layout=%d window=%d\n", gMenuItemHooked, a, b]);
}

DEFINE_HOOKS(ModuleFill,   CCKindModuleFill)
DEFINE_HOOKS(Container,    CCKindContainer)
DEFINE_HOOKS(Template,     CCKindModule)
DEFINE_HOOKS(ButtonModule, CCKindModule)
DEFINE_HOOKS(Accessory,    CCKindRound)
DEFINE_HOOKS(Power,        CCKindRound)
DEFINE_HOOKS(Round,        CCKindRound)
DEFINE_HOOKS(Slider,       CCKindSlider)
DEFINE_HOOKS(Stepped,      CCKindSlider)

DEFINE_TOUCH_HOOKS(Template, 0.95)
DEFINE_TOUCH_HOOKS(ButtonModule, 0.93)
DEFINE_TOUCH_HOOKS(Round, 0.9)
DEFINE_TOUCH_HOOKS(Slider, 1.04)

// MARK: - Live reload ---------------------------------------------------------

// ---- iOS 27 page scrolling ------------------------------------------------------------------
// The Control Center pages sit in a plain UIScrollView, so there is no spring to retune: the effect
// is driven by the scroll offset. A page scales down and fades as it leaves the centre.
static void (*orig_sv_ls)(UIScrollView *, SEL);
static const void *kPageScrollKey = &kPageScrollKey;
static const void *kPageFxKey = &kPageFxKey;

static void DumpPageScroll(UIScrollView *sv) {
    NSMutableString *o = [NSMutableString stringWithFormat:@"%@ bounds=%@ content=%@ paging=%d\n", NSStringFromClass(sv.class),
        NSStringFromCGRect(sv.bounds), NSStringFromCGSize(sv.contentSize), sv.pagingEnabled];
    for (UIView *p in sv.subviews) {
        [o appendFormat:@"  %@ frame=%@ subviews=%lu\n", NSStringFromClass(p.class), NSStringFromCGRect(p.frame), (unsigned long)p.subviews.count];
        for (UIView *q in p.subviews) [o appendFormat:@"    %@ frame=%@\n", NSStringFromClass(q.class), NSStringFromCGRect(q.frame)];
    }
    LGWriteDiagnostic(@"ios26ccstyle-scroll.txt", o);
}

static void CollectPages(UIView *v, int depth, NSMutableArray *out) {
    for (UIView *s in v.subviews) {
        if ([NSStringFromClass(s.class) hasSuffix:@"IconListView"]) { [out addObject:s]; continue; }
        if (depth < 3) CollectPages(s, depth + 1, out);
    }
}

static const void *kPageGenKey = &kPageGenKey;
static const void *kPageStateKey = &kPageStateKey;

@interface XCPageState : NSObject
@property (nonatomic) CGFloat off, speed, peak, k;
@property (nonatomic) BOOL armed, released, finger, dirty, dumped, styled;
@property (nonatomic) CFTimeInterval time;
// finger flick landing (a spring of our own, see PageSpringBegin)
@property (nonatomic) BOOL wasTracking, spring, pending, vertical;
@property (nonatomic) CGFloat vel, shift, sD0, sV0, sT, sO0, relaxFrom;
@property (nonatomic) CFTimeInterval sT0, sLast, relaxT0;
@property (nonatomic, strong) CADisplayLink *link;
@end
@implementation XCPageState
// The display link is the only thing that keeps a pager state alive; a page that goes away must not
// leave a ticking link behind.
- (void)dealloc { [_link invalidate]; }
@end

// Pages stretch along the scroll direction and squeeze across it, area kept (k = 0.05: 5 % taller, 1/1.05 as wide).
static CATransform3D PageStretch(BOOL vertical, CGFloat k) {
    CGFloat s = 1.0 + k;
    return vertical ? CATransform3DMakeScale(1.0 / s, s, 1.0) : CATransform3DMakeScale(s, 1.0 / s, 1.0);
}

static CATransform3D PageXform(BOOL vertical, CGFloat k, CGFloat shift) {
    CATransform3D t = PageStretch(vertical, k);
    if (fabs(shift) > 0.01) t = CATransform3DConcat(t, CATransform3DMakeTranslation(vertical ? 0 : shift, vertical ? shift : 0, 0));
    return t;
}

// The stretch lets go as the page lands: a straight line back to rest in 140 ms, no swing the other way.
static void ReleasePageStretch(NSArray *pages, BOOL vertical, CGFloat k) {
    if (fabs(k) < 0.004) return;
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform"];
    a.fromValue = [NSValue valueWithCATransform3D:PageStretch(vertical, k)];
    a.toValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
    a.duration = 0.14;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    for (UIView *p in pages) [p.layer addAnimation:a forKey:@"xc.relax"];
}

static void ApplyPageScrollTo(UIScrollView *self, BOOL settle);

// No scroll callback for 55 ms: the scroll has landed. This runs on every scroll frame, so the
// pending check is cancelled and replaced instead of a new dispatch_after being queued each time
// (60 timers a second, all but the last one no-ops, for as long as the finger moves).
static const void *kPageSettleKey = &kPageSettleKey;
static void SchedulePageSettle(UIScrollView *self) {
    dispatch_block_t pending = (dispatch_block_t)objc_getAssociatedObject(self, kPageSettleKey);
    if (pending) dispatch_block_cancel(pending);
    NSUInteger gen = [objc_getAssociatedObject(self, kPageGenKey) unsignedIntegerValue] + 1;
    objc_setAssociatedObject(self, kPageGenKey, @(gen), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIScrollView *wself = self;
    dispatch_block_t block = dispatch_block_create(0, ^{
        UIScrollView *sv = wself;
        if (!sv) return;
        objc_setAssociatedObject(sv, kPageSettleKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ([objc_getAssociatedObject(sv, kPageGenKey) unsignedIntegerValue] == gen) ApplyPageScrollTo(sv, YES);
    });
    objc_setAssociatedObject(self, kPageSettleKey, block, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.055 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), block);
}

// The first layout of the pager is what the first page is styled in, while Control Center is still
// sizing it. Style the tracked views again once the open animation has run (four passes: the spring can
// still be settling at the early ones). Runs once per pager view.
static const void *kStyleSettleKey = &kStyleSettleKey;
static void ScheduleStyleSettle(UIScrollView *sv) {
    if (objc_getAssociatedObject(sv, kStyleSettleKey)) return;
    objc_setAssociatedObject(sv, kStyleSettleKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIScrollView *wsv = sv;
    const double delays[] = { 0.04, 0.16, 0.45, 1.10 };   // the first lands while the open animation still runs
    for (int i = 0; i < 4; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!wsv) return;
            if (i == 3) objc_setAssociatedObject(wsv, kStyleSettleKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            CaptureBackdropLuminance(wsv.window);   // what the tiles are actually over
            RestyleTrackedGeom();
            PerfFlush();
        });
    }
}

// Fade by distance from the centre and the stretch, for the scroll position `off` (the displayed one while a
// landing spring runs) and the landing spring's shift.
static void LayoutPages(UIScrollView *sv, NSArray *pages, BOOL vertical, CGFloat span, CGFloat off, CGFloat k, CGFloat shift) {
    CGFloat fx = gPageFx / 100.0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (UIView *p in pages) {
        CGPoint m = [p.superview convertPoint:p.center toView:sv];
        CGFloat d = (vertical ? m.y : m.x) - off - span * 0.5;
        CGFloat a = MIN(1.0, fabs(d / span));
        CGFloat opacity = 1.0 - 0.83 * fx * a;
        CALayer *l = p.layer;
        if (!objc_getAssociatedObject(p, kPageFxKey)) {
            l.allowsGroupOpacity = NO;   // fade each tile on its own: no offscreen pass over the glass
            objc_setAssociatedObject(p, kPageFxKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (fabs(l.opacity - opacity) > 0.004) l.opacity = opacity;
        l.transform = PageXform(vertical, k, shift);
    }
    [CATransaction commit];
}

// ---- finger flick landing ---------------------------------------------------------------------
// iOS 27, measured on the recording (page top edge, frame by frame): a flicked page does not just slow
// down, it carries on past its place by about 26 pt and eases back over ~0.4 s. That is a spring with
// w = 11.2 rad/s and damping ratio 0.86, started with the speed of the finger (the fit is within 1 pt).
// The stock paging deceleration lands flat and slower, so while it runs the pages are drawn where the
// spring says, by shifting them by the difference with a display link; the page effect follows the
// displayed position.
static const double kSpringW = 11.2, kSpringZ = 0.86;

static void SpringEval(double A, double v0, double t, double *d, double *v) {
    double wd = kSpringW * sqrt(1.0 - kSpringZ * kSpringZ), zw = kSpringZ * kSpringW;
    double B = (v0 + zw * A) / wd, E = exp(-zw * t), C = cos(wd * t), S = sin(wd * t);
    *d = E * (A * C + B * S);
    *v = E * (-zw * (A * C + B * S) + wd * (-A * S + B * C));
}

@interface XCPageLink : NSObject
@property (nonatomic, weak) UIScrollView *sv;
- (void)tick:(CADisplayLink *)l;
@end

static void PageSpringEnd(UIScrollView *sv, XCPageState *st) {
    NSMutableArray *pages = [NSMutableArray array];
    CollectPages(sv, 0, pages);
    st.spring = NO; st.pending = NO; st.shift = 0; st.k = 0; st.finger = NO; st.armed = NO;
    [st.link invalidate]; st.link = nil;
    CGSize b = sv.bounds.size;
    CGFloat span = st.vertical ? b.height : b.width;
    LayoutPages(sv, pages, st.vertical, span, st.vertical ? sv.contentOffset.y : sv.contentOffset.x, 0, 0);
}

@implementation XCPageLink
- (void)tick:(CADisplayLink *)l {
    UIScrollView *sv = self.sv;
    XCPageState *st = sv ? objc_getAssociatedObject(sv, kPageStateKey) : nil;
    if (!st || !st.spring) { [l invalidate]; return; }
    if (sv.tracking) { PageSpringEnd(sv, st); return; }   // a finger took the page again
    CFTimeInterval now = CACurrentMediaTime();
    CGFloat dt = MAX(0.001, now - st.sLast);
    st.sLast = now;
    CGSize b = sv.bounds.size, c = sv.contentSize;
    CGFloat span = st.vertical ? b.height : b.width;
    CGFloat o = st.vertical ? sv.contentOffset.y : sv.contentOffset.x;
    NSMutableArray *pages = [NSMutableArray array];
    CollectPages(sv, 0, pages);

    if (st.pending) {
        // The stock deceleration has just begun; it ends on a page boundary in the direction it moves.
        if (fabs(o - st.sO0) > 1.0) {
            CGFloat q = o / span, maxOff = MAX(0, st.vertical ? c.height - b.height : c.width - b.width);
            CGFloat T = ((o > st.sO0) ? ceil(q - 1e-3) : floor(q + 1e-3)) * span;
            st.sT = MIN(maxOff, MAX(0, T));
            st.sD0 = o - st.sT;
            st.sT0 = now;
            st.pending = NO;
        } else if (now - st.sT0 > 0.15) { PageSpringEnd(sv, st); return; }   // it did not move on
        else { LayoutPages(sv, pages, st.vertical, span, o, st.k, 0); return; }
    }

    CFTimeInterval t = now - st.sT0;
    double d, v;
    SpringEval(st.sD0, st.sV0, t, &d, &v);
    CGFloat sp = fabs(v), disp = st.sT + d;
    st.shift = o - disp;   // the pages are drawn at `disp`, the scroll view is at `o`
    BOOL springDone = (t > 0.15 && fabs(d) < 0.3 && sp < 8) || t > 1.5;
    BOOL landed = fabs(o - st.sT) < 0.3 && !sv.decelerating;
    if (!st.released) {
        st.peak = MAX(st.peak, sp);
        if (sp > 1500) st.armed = YES;
        if ((st.armed && sp < 320) || springDone) { st.released = YES; st.relaxFrom = st.k; st.relaxT0 = now; }
        else {
            CGFloat target = MIN(1.0, st.peak / 1500.0) * 0.07 * (gPageFx / 100.0) / 0.6;
            st.k += (target - st.k) * (1.0 - exp(-dt / 0.08));
        }
    }
    if (st.released) st.k = st.relaxFrom * MAX(0.0, 1.0 - (now - st.relaxT0) / 0.14);
    if (springDone && landed && st.released && now - st.relaxT0 >= 0.14) { PageSpringEnd(sv, st); return; }
    if (t > 2.5) { PageSpringEnd(sv, st); return; }
    LayoutPages(sv, pages, st.vertical, span, disp, st.k, st.shift);
}
@end

// The lift of a finger that leaves the pages moving. The stock deceleration keeps running (Control Center
// keeps its pages loaded and visible by it); the pages are drawn where the spring says, by shifting them
// by the difference. The page the stock deceleration lands on is read from the way it moves.
static void PageSpringBegin(UIScrollView *sv, XCPageState *st, BOOL vertical, CGFloat span, CGFloat vel) {
    NSMutableArray *pages = [NSMutableArray array];
    CollectPages(sv, 0, pages);
    for (UIView *p in pages) [p.layer removeAnimationForKey:@"xc.relax"];
    st.vertical = vertical;
    st.sO0 = vertical ? sv.contentOffset.y : sv.contentOffset.x;
    st.sV0 = vel;
    st.sT0 = st.sLast = CACurrentMediaTime();
    st.spring = YES; st.pending = YES; st.released = NO; st.shift = 0;
    st.peak = MAX(st.peak, fabs(vel)); st.armed = fabs(vel) > 1500;
    XCPageLink *tgt = [XCPageLink new];
    tgt.sv = sv;
    st.link = [CADisplayLink displayLinkWithTarget:tgt selector:@selector(tick:)];
    [st.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

// iOS 27, measured frame by frame on a recording of finger flicks between pages: a page fades with its
// distance from the centre (about half at a full page away) and, while the pages move, is stretched along
// the scroll by up to 7 % (area kept; it builds over about 200 ms and is held while the flick runs, set by
// its speed: full at 1500 pt/s). The stretch is released as the flick slows to a stop, at about 250 pt/s
// (ReleasePageStretch: a straight line home in 140 ms). Only a scroll that a finger started gets any of this;
// the side buttons' scroll stays stock.
// ---- Control Center audit ---------------------------------------------------------------------------
// When the page is up, a second later, one report of what the scroll view and its tiles look like (frame,
// alpha, layer opacity, hidden, speed, offset, glass), and a tile or an ancestor that is invisible while
// nothing animates it is put back. If the page ever comes up empty, this file says why.
static NSString *CCViewLine(UIView *v) {
    CALayer *l = v.layer;
    return [NSString stringWithFormat:@"%@ f=%@ a=%.2f op=%.2f hid=%d spd=%.1f tf=%@ anim=%lu",
            NSStringFromClass(v.class), NSStringFromCGRect(v.frame), v.alpha, l.opacity, v.hidden, l.speed,
            CATransform3DIsIdentity(l.transform) ? @"id" : @"xf", (unsigned long)l.animationKeys.count];
}

static void CCAuditRun(UIScrollView *sv) {
    static NSMutableString *acc;
    static int runs;
    UIWindow *w = sv.window;
    if (!w || runs >= 10) return;
    runs++;
    if (!acc) acc = [NSMutableString string];
    [acc appendFormat:@"--- audit %d %.1f v%s\n", runs, CACurrentMediaTime(), XC_VERSION];
    [acc appendFormat:@"window %@ lvl=%.0f a=%.2f hid=%d\n", NSStringFromClass(w.class), w.windowLevel, w.alpha, w.hidden];
    [acc appendFormat:@"scroll off=%@ bounds=%@ content=%@ tracking=%d\n", NSStringFromCGPoint(sv.contentOffset),
        NSStringFromCGRect(sv.bounds), NSStringFromCGSize(sv.contentSize), sv.tracking];
    int healed = 0;
    for (UIView *a = sv; a && a != w; a = a.superview) {
        [acc appendFormat:@"  ^ %@\n", CCViewLine(a)];
        BOOL still = a.layer.animationKeys.count == 0;
        if (still && a.alpha < 0.02) { a.alpha = 1.0; healed++; }
        if (still && a.layer.opacity < 0.02) { a.layer.opacity = 1.0; healed++; }
        if (a.layer.speed < 0.01) { a.layer.speed = 1.0; healed++; }
    }
    NSMutableArray *pages = [NSMutableArray array];
    CollectPages(sv, 0, pages);
    [acc appendFormat:@"pages=%lu\n", (unsigned long)pages.count];
    NSUInteger n = 0, onScreen = 0;
    for (UIView *p in pages) {
        CGRect r = [p convertRect:p.bounds toView:nil];
        BOOL vis = CGRectIntersectsRect(r, w.bounds);
        if (vis) onScreen++;
        if (n++ < 16) [acc appendFormat:@"  tile %@ subs=%lu screen=%d\n", CCViewLine(p), (unsigned long)p.subviews.count, vis];
        if (vis && p.layer.animationKeys.count == 0) {
            if (p.alpha < 0.02) { p.alpha = 1.0; healed++; }
            if (p.layer.opacity < 0.02) { p.layer.opacity = 1.0; healed++; }
        }
    }
    NSUInteger glass = 0, glassHidden = 0;
    for (UIView *g in gGlassViews.allObjects) if (g.window) { glass++; if (g.hidden) glassHidden++; }
    [acc appendFormat:@"tiles on screen=%lu glass=%lu hidden glass=%lu healed=%d\n", (unsigned long)onScreen,
        (unsigned long)glass, (unsigned long)glassHidden, healed];
    LGWriteDiagnostic(@"ios26ccstyle-audit.txt", acc);
}

static void CCAuditSoon(UIScrollView *sv) {
    static CFTimeInterval last;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last < 3.0) return;
    last = now;
    __weak UIScrollView *wsv = sv;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIScrollView *s = wsv;
        if (s && s.window && !s.window.hidden) CCAuditRun(s);
    });
}


static NSHashTable<UIScrollView *> *gPagers;   // weak: the pagers whose pages we have moved

static void ApplyPageScrollTo(UIScrollView *self, BOOL settle) {
    if (!gEnabled) return;
    // Closed control center / switched page: no scroll frames to decorate, and the display link work
    // would be pure cost (battery).
    if (!self.window || self.window.hidden || self.window.alpha < 0.01) return;
    NSNumber *flag = objc_getAssociatedObject(self, kPageScrollKey);
    if (!flag) {
        flag = @([NSStringFromClass(self.class) isEqualToString:@"CCUIIconScrollView"]);   // not the home screen's SBIconScrollView
        objc_setAssociatedObject(self, kPageScrollKey, flag, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!flag.boolValue) return;
    if (!gPagers) gPagers = [NSHashTable weakObjectsHashTable];
    [gPagers addObject:self];
    CCAuditSoon(self);

    CGSize c = self.contentSize, b = self.bounds.size;
    BOOL vertical = c.height > b.height * 1.2;
    CGFloat span = vertical ? b.height : b.width;
    if (span < 100) return;

    NSMutableArray *pages = [NSMutableArray array];
    CollectPages(self, 0, pages);
    CGFloat fx = gPageFx / 100.0;

    XCPageState *st = objc_getAssociatedObject(self, kPageStateKey);
    if (!st) {
        st = [XCPageState new];
        objc_setAssociatedObject(self, kPageStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!st.dumped) { st.dumped = YES; DumpPageScroll(self); }   // once the view has its real size
    if (!st.styled && self.window) { st.styled = YES; ScheduleStyleSettle(self); }
    // Everything below this line moves the pages. Reduce Motion, or the motion switch, must not take
    // the settle pass above with it (that one is what keeps the look right, not an animation).
    if (!MotionAllowed()) return;
    if (st.spring) return;   // the landing spring (its display link) owns the pages
    if (gPageSpring && !settle) {
        UIPanGestureRecognizer *pan = self.panGestureRecognizer;
        CGFloat pv = pan ? -(vertical ? [pan velocityInView:self].y : [pan velocityInView:self].x) : 0;
        if (self.tracking) { st.wasTracking = YES; if (fabs(pv) > 1) st.vel = pv; }
        else if (st.wasTracking) {
            st.wasTracking = NO;
            if (self.decelerating) PageSpringBegin(self, st, vertical, span, fabs(pv) > 1 ? pv : st.vel);
        }
    }
    if (settle && self.decelerating) { SchedulePageSettle(self); return; }   // a late frame, not a landing

    CGFloat off = vertical ? self.contentOffset.y : self.contentOffset.x;
    if (!settle && (self.tracking || self.dragging)) st.finger = YES;
    if (!st.finger && !settle) {
        if (st.dirty && fabs(off - st.off) > 0.5) {   // a scroll without a finger (side buttons): back to stock
            st.dirty = NO;
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            for (UIView *p in pages) {
                [p.layer removeAnimationForKey:@"xc.relax"];
                p.layer.opacity = 1.0;
                p.layer.transform = CATransform3DIdentity;
            }
            [CATransaction commit];
        }
        return;
    }

    CFTimeInterval now = CACurrentMediaTime(), dt = now - st.time;
    BOOL lands = NO;
    if (settle) {
        lands = !st.released;   // the slowing down did not catch this landing
        st.speed = st.peak = 0;
        st.armed = NO;
    } else if (dt > 0.004) {
        st.speed = 0.5 * st.speed + 0.5 * (dt < 0.25 ? fabs(off - st.off) / dt : 0);
        if (st.released && (self.tracking || st.speed > 1500)) {   // a new touch or flick takes over from the landing
            st.released = NO; st.peak = 0; st.k = 0;
            for (UIView *p in pages) [p.layer removeAnimationForKey:@"xc.relax"];
        }
        st.peak = MAX(st.peak, st.speed);
        if (self.tracking) st.armed = NO;   // a drag that slows down under the finger is not a landing
        else if (st.speed > 1500) st.armed = YES;
        else if (st.armed && st.speed < 320) { st.armed = NO; if (!st.released) { st.released = YES; lands = YES; } }
        if (!st.released) {
            CGFloat target = MIN(1.0, st.peak / 1500.0) * 0.07 * fx / 0.6;
            st.k += (target - st.k) * (1.0 - exp(-dt / 0.08));
        }
    }
    if (settle || dt > 0.004) { st.off = off; st.time = now; }

    CGFloat from = st.k;
    if (lands) { st.k = 0; st.released = YES; }
    st.dirty = YES;

    LayoutPages(self, pages, vertical, span, off, st.k, st.shift);
    if (lands) ReleasePageStretch(pages, vertical, from);

    if (!settle) SchedulePageSettle(self);
    else st.finger = NO;
}

static void ApplyPageScroll(UIScrollView *self) { ApplyPageScrollTo(self, NO); }

static void new_sv_ls(UIScrollView *self, SEL _cmd) {
    orig_sv_ls(self, _cmd);
    ApplyPageScroll(self);
}

// UIScrollView does not always relayout while it scrolls; the private scroll notification does fire.
static void (*orig_sv_nds)(UIScrollView *, SEL);
static void new_sv_nds(UIScrollView *self, SEL _cmd) {
    orig_sv_nds(self, _cmd);
    ApplyPageScroll(self);
}

static void YieldControlCenterFromLiquidAss(void);

// The page effect leaves model values on the pages (opacity, transform, group opacity). With the tweak
// off nothing runs that would put them back, so they are reset here.
static void ResetPages(void) {
    for (UIScrollView *sv in gPagers.allObjects) {
        NSMutableArray *pages = [NSMutableArray array];
        CollectPages(sv, 0, pages);
        for (UIView *p in pages) {
            for (NSString *k in [p.layer animationKeys]) {
                if ([k hasPrefix:@"xc."]) [p.layer removeAnimationForKey:k];
            }
            p.layer.opacity = 1.0f;
            p.layer.transform = CATransform3DIdentity;
            p.layer.allowsGroupOpacity = YES;
        }
    }
}

static void PrefsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        LoadPrefs();
        if (!MotionAllowed()) ResetPages();   // nothing else brings a half-faded page back
        if (!gEnabled) {
            // Off: put every view we styled back the way the system had it, even if it never lays
            // out again (an expanded module that stays on screen, say).
            for (UIView *v in gTracked.allObjects) {
                RestoreStock(v);
                LiftSecondaryLabels(v, NO, 0);
                RemoveBgBlur(v);
                RemoveBgDim(v);
            }
            ResetPages();
            YieldControlCenterFromLiquidAss();
            return;
        }
        for (UIView *v in gTracked.allObjects) {
            if (objc_getAssociatedObject(v, kMenuKey) && !objc_getAssociatedObject(v, kStyledKey)) {
                ApplyMenuDecor(v);
            }
            [v setNeedsLayout];
            [v layoutIfNeeded];
        }
        YieldControlCenterFromLiquidAss();
    });
}

// MARK: - Entry point ---------------------------------------------------------

// Logs older than one change are deleted. The first run of each version is recorded, and whatever was
// written before the previous version first ran is removed (a crash report from an old build once
// outlived six updates). The current backboardd session log (xenonglass.log) and the crash-loop guard
// are never touched.
static void PruneOldLogs(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = LGDiagnosticsDirectory();
    NSString *state = [dir stringByAppendingPathComponent:@"ios26ccstyle-changes.state"];   // "<version> <first run> <previous version's first run>"
    NSArray *s = [[NSString stringWithContentsOfFile:state encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@" "];
    BOOL known = s.count == 3;
    time_t now = time(NULL), cur = known ? (time_t)[s[1] longLongValue] : now, prev = known ? (time_t)[s[2] longLongValue] : now;
    if (!known || ![s[0] isEqualToString:@XC_VERSION]) {
        prev = known ? cur : now;   // the very first run keeps nothing that is older than itself
        cur = now;
        [[NSString stringWithFormat:@"%s %ld %ld", XC_VERSION, (long)cur, (long)prev] writeToFile:state atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    for (NSString *n in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if (![n hasPrefix:@"ios26ccstyle-"] && ![n hasPrefix:@"xenonglass-"]) continue;
        // An active crash-loop lockout and the launch breadcrumb must survive: both are what a boot
        // that never came up leaves behind to be read.
        if ([n containsString:@"guard"] || [n containsString:@"crashloop"] || [n containsString:@"launch"]) continue;
        // the renderer's state markers are as old as backboardd's last start, and still in force
        if ([n containsString:@"ready"] || [n containsString:@"inrender"] || [n containsString:@"renderfail"]) continue;
        NSString *path = [dir stringByAppendingPathComponent:n];
        NSDate *m = [fm attributesOfItemAtPath:path error:nil].fileModificationDate;
        if (m && m.timeIntervalSince1970 < prev) [fm removeItemAtPath:path error:nil];
    }
    // 0.4.x left its files in Apple's own directories. Remove what is older than the previous version:
    // a backboardd that had to fall back to the old location keeps its current session.
    for (NSString *legacy in @[@"/var/mobile/Library/Preferences", @"/var/mobile/Library/Accessibility"]) {
        for (NSString *n in [fm contentsOfDirectoryAtPath:legacy error:nil]) {
            if (![n hasPrefix:@"ios26ccstyle-"] && ![n hasPrefix:@"xenonglass-"]) continue;
            if ([n containsString:@"guard"] || [n containsString:@"crashloop"] || [n containsString:@"launch"]) continue;
        // the renderer's state markers are as old as backboardd's last start, and still in force
        if ([n containsString:@"ready"] || [n containsString:@"inrender"] || [n containsString:@"renderfail"]) continue;
            NSString *path = [legacy stringByAppendingPathComponent:n];
            NSDate *m = [fm attributesOfItemAtPath:path error:nil].fileModificationDate;
            if (m && m.timeIntervalSince1970 < prev) [fm removeItemAtPath:path error:nil];
        }
    }
}

// Liquid (Gl)ass by dylv can be installed next to this tweak. Both style the Control Center, and two styles on
// one tile fight (double rounding, double glass), so this tweak keeps the Control Center and switches that
// surface off in Liquid (Gl)ass. Everything else of Liquid (Gl)ass (dock, tab bars, keyboard ...) keeps working.
//
// Written through CFPreferences, not by rewriting dylv.liquidassprefs.plist: the plist is another tweak's
// data, its process may be writing the same file, and a whole-file rewrite puts back whatever we happened to
// read. The value we replaced is remembered, so turning "Own Control Center" off (or switching this tweak
// off) hands the Control Center back instead of leaving Liquid (Gl)ass disabled for good.
static NSString *const kLiquidAssDomain = @"dylv.liquidassprefs";
static NSString *const kLiquidAssCCKey = @"ControlCenter.Enabled";
static NSString *const kLiquidAssSavedKey = @"liquidass.originalControlCenter";

// Cached for a couple of seconds, not forever: Liquid (Gl)ass can be installed or updated while
// SpringBoard is running, and a dispatch_once answer would keep this tweak from ever handing the
// Control Center over (or back) until the next respring.
static BOOL LiquidAssInstalled(void) {
    static BOOL installed;
    static CFTimeInterval last = -100.0;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last > 2.0) {
        last = now;
        installed = [[NSFileManager defaultManager] fileExistsAtPath:
                        @"/var/jb/Library/MobileSubstrate/DynamicLibraries/liquidass.dylib"]
                 || dlsym(RTLD_DEFAULT, "LGLiquidGlassViewCreate") != NULL;
    }
    return installed;
}

static id LiquidAssControlCenterValue(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kLiquidAssDomain);
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)kLiquidAssCCKey,
                                                       (__bridge CFStringRef)kLiquidAssDomain));
}

static void LiquidAssSetControlCenter(id value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)kLiquidAssCCKey,
                             (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)kLiquidAssDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kLiquidAssDomain);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("dylv.liquidassprefs/Reload"), NULL, NULL, YES);
}

static void YieldControlCenterFromLiquidAss(void) {
    if (!LiquidAssInstalled()) return;
    id saved = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)kLiquidAssSavedKey,
                                                           (__bridge CFStringRef)kPrefsDomain));
    BOOL want = gEnabled && PrefBool(@"takeOverFromLiquidAss", YES);
    if (!want) {
        if (!saved) return;   // this tweak never changed it
        LiquidAssSetControlCenter([saved isKindOfClass:NSNull.class] ? nil : saved);
        CFPreferencesSetAppValue((__bridge CFStringRef)kLiquidAssSavedKey, NULL,
                                 (__bridge CFStringRef)kPrefsDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
        LGWriteDiagnostic(@"ios26ccstyle-liquidass.txt",
                          @"own Control Center off: handed the surface back to Liquid (Gl)ass\n");
        return;
    }
    id cur = LiquidAssControlCenterValue();
    if ([cur isKindOfClass:NSNumber.class] && ![cur boolValue]) return;   // already off
    if (!saved) {   // remember what was there before the first takeover
        CFPreferencesSetAppValue((__bridge CFStringRef)kLiquidAssSavedKey,
                                 (__bridge CFPropertyListRef)(cur ?: (id)[NSNull null]),
                                 (__bridge CFStringRef)kPrefsDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
    }
    LiquidAssSetControlCenter(@NO);
    LGWriteDiagnostic(@"ios26ccstyle-liquidass.txt",
                      @"Liquid (Gl)ass found: its Control Center surface is switched off\n");
}

// The first thing a bug report needs: the device, the build, which classes were found, whether the
// renderer announced itself, the accessibility state and the switches. Settings > Logs shows this file,
// so a screenshot of the report is enough to tell which build and which path produced a wrong tile.
static NSString *LGHardwareModel(void) {
    size_t size = 0;
    if (sysctlbyname("hw.machine", NULL, &size, NULL, 0) != 0 || size == 0) return @"?";
    char *buf = calloc(1, size + 1);   // sysctl does not promise a terminator
    if (!buf) return @"?";
    NSString *out = @"?";
    size_t got = size;
    if (sysctlbyname("hw.machine", buf, &got, NULL, 0) == 0) {
        buf[size] = '\0';
        out = [NSString stringWithUTF8String:buf] ?: @"?";
    }
    free(buf);
    return out;
}

static void WriteCompatibilityReport(void) {
    NSMutableString *o = [NSMutableString string];
    [o appendFormat:@"ios26ccstyle %s\n", XC_VERSION];
    [o appendFormat:@"ios %@\n", NSProcessInfo.processInfo.operatingSystemVersionString];
    [o appendFormat:@"model %@\n", LGHardwareModel()];
    UIScreen *s = UIScreen.mainScreen;
    if (s) [o appendFormat:@"screen %.0fx%.0f @%.0fx\n", s.nativeBounds.size.width / MAX(1.0, s.nativeScale),
            s.nativeBounds.size.height / MAX(1.0, s.nativeScale), s.nativeScale];
    else [o appendString:@"screen ?\n"];
    [o appendFormat:@"accessibility reduce-motion=%d reduce-transparency=%d increase-contrast=%d low-power=%d\n",
        ReduceMotionOn(), ReduceTransparencyOn(), IncreaseContrastOn(), LowPowerOn()];
    [o appendFormat:@"renderer-ready=%d liquidass-installed=%d\n",
        LGDiagnosticsMarkerExists(@"xenonglass-ready"), LiquidAssInstalled()];
    [o appendFormat:@"prefs enabled=%d modules=%d buttons=%d sliders=%d menus=%d motion=%d pageSpring=%d refract=%d iso=%d%d%d%d grid=%d\n",
        gEnabled, gStyleModules, gStyleButtons, gStyleSliders, gStyleMenus, gMotion, gPageSpring, gRefract,
        gIsoDecor, gIsoGlass, gIsoBlur, gIsoMotion, gSampleGrid];
    static const char *names[] = {
        "CCUIIconScrollView", "CCUIContentModuleBackgroundView", "CCUIContentModuleContentContainerView",
        "CCUIControlTemplateView", "CCUIButtonModuleView", "CCUIAccessoryButton", "CCUIPowerButton",
        "CCUIRoundButton", "CCUIContinuousSliderView", "CCUISteppedSliderView", "CCUIModuleCollectionView",
        "MTMaterialView", "CABackdropLayer",
    };
    [o appendString:@"classes:"];
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++)
        [o appendFormat:@" %s=%d", names[i], objc_getClass(names[i]) != NULL];
    [o appendString:@"\n"];
    LGWriteDiagnostic(@"ios26ccstyle-compat.txt", o);
}

// MARK: - Crash-loop guard ---------------------------------------------------
// A constructor runs again every time SpringBoard restarts, so a build that kills SpringBoard loops the
// device straight into safe mode. Four starts inside 90 s is not a respring, it is a loop; instead of
// going straight to stock, the ladder (common/LGLogic.h) spends one boot bisecting: the decor stays and
// the Metal renderer — the half a screenshot does not need — is left out. A loop that survives that is
// not this tweak's decoration, so the next level is stock and no hooks. The counter clears itself once a
// boot has stayed up.
static NSString *const kBootStateName = @"ios26ccstyle-crashloop.state";

static int LGBootGuardLevel(void) {
    NSString *path = [LGDiagnosticsDirectory() stringByAppendingPathComponent:kBootStateName];
    NSArray *parts = [[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]
                         componentsSeparatedByString:@" "];
    long count = 0;
    double when = 0;
    if (parts.count >= 2) { count = (long)[parts[0] longLongValue]; when = [parts[1] doubleValue]; }
    time_t now = time(NULL);
    BOOL recent = when > 0 && (double)now - when < 90.0;
    count = recent ? count + 1 : 1;
    int level = lgCrashLoopLevel(count);
    [[NSString stringWithFormat:@"%ld %ld %d", count, (long)now, level] writeToFile:path atomically:YES
                                                                          encoding:NSUTF8StringEncoding error:nil];
    if (level == 2) {
        LGWriteDiagnostic(@"ios26ccstyle-guard.txt",
            [NSString stringWithFormat:@"SpringBoard came back %ld times in under 90 s even with the renderer left out,\n"
                                       @"so the tweak is off for this boot: no hooks, stock Control Center.\n"
                                       @"Nothing is changed on disk. A boot that stays up removes this lockout.\n", count]);
    } else if (level == 1) {
        LGWriteDiagnostic(@"ios26ccstyle-guard.txt",
            [NSString stringWithFormat:@"SpringBoard came back %ld times in under 90 s. This boot keeps the decor\n"
                                       @"and leaves the renderer out, so the glass is not in the way of a diagnosis.\n"
                                       @"If this boot stays up, the renderer was the crash; if it loops again, the\n"
                                       @"next boot is stock.\n", count]);
    }
    return level;
}

__attribute__((constructor))
static void IOS26CCStyleInit(void) {
    @autoreleasepool {
        // Every step below is named in ios26ccstyle-launch.txt before it runs: if SpringBoard safe-modes
        // before Control Center is ever opened, the last line of that file is the step that killed it.
        LGLaunchBegin();
        LGLaunchStep("bundle check");
        if (![[NSBundle mainBundle].bundleIdentifier isEqualToString:@"com.apple.springboard"]) {
            LGLaunchStep("not SpringBoard, nothing to do");
            LGLaunchEnd();
            return;
        }
        LGLaunchStep("boot guard");
        int guardLevel = LGBootGuardLevel();
        if (guardLevel >= 2) {
            LGLaunchStep("crash-loop lockout: no hooks this boot");
            LGLaunchEnd();
            return;
        }
        gBisectGlassOff = (guardLevel == 1);
        if (gBisectGlassOff) LGLaunchStep("crash-loop: decor only, renderer glass off this boot");

        LGLaunchStep("prune logs");
        PruneOldLogs();
        LGLaunchStep("load prefs");
        LoadPrefs();

        // A dylib constructor runs during dyld initialisation, before SpringBoard owns a UIApplication:
        // UIScreen and the accessibility server are not up yet. Reading them here killed SpringBoard at
        // launch (safe mode, Control Center never opened), so the report is built from the main queue
        // once the app is actually running.
        LGLaunchStep("defer compat report");
        dispatch_async(dispatch_get_main_queue(), ^{
            LGLaunchStep("main queue: compat report");
            @autoreleasepool {
                @try { WriteCompatibilityReport(); } @catch (__unused NSException *e) {}
            }
            LGLaunchStep("main queue: compat report done");
        });
        LGLaunchStep("defer 4 s takeover + report");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LGLaunchStep("alive: 4 s");
            @autoreleasepool {
                YieldControlCenterFromLiquidAss();
                @try { WriteCompatibilityReport(); } @catch (__unused NSException *e) {}   // the renderer marker needs a few seconds
            }
        });
        // Thirty seconds up: this boot is not a crash loop, so the next respring starts at one again.
        LGLaunchStep("defer 30 s boot-ok");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LGLaunchStep("alive: 30 s, launch path clean");
            LGLaunchEnd();
            [NSFileManager.defaultManager removeItemAtPath:
                [LGDiagnosticsDirectory() stringByAppendingPathComponent:kBootStateName] error:nil];
        });

        // Accessibility changes take effect at once: they change what "motion" and "transparency"
        // mean for this look, and keeping a style that contradicts them is the wrong answer.
        LGLaunchStep("accessibility observers");
        NSArray<NSString *> *notes = @[
            UIAccessibilityReduceMotionStatusDidChangeNotification,
            UIAccessibilityReduceTransparencyStatusDidChangeNotification,
            UIAccessibilityDarkerSystemColorsStatusDidChangeNotification,
        ];
        for (NSString *note in notes) {
            [[NSNotificationCenter defaultCenter] addObserverForName:note object:nil queue:NSOperationQueue.mainQueue
                                                         usingBlock:^(__unused NSNotification *n) {
                gReduceMotionAt = -1.0;   // the cached answer is stale by definition
                LoadPrefs();
                if (!MotionAllowed()) ResetPages();
                RestyleTrackedGeom();
                PerfFlush();
            }];
        }

        LGLaunchStep("hook CCUIMenuModuleItemView setHidden");
        InstallHook("CCUIMenuModuleItemView", @selector(setHidden:), (IMP)new_item_setHidden, (IMP *)&orig_item_setHidden);

        LGLaunchStep("hook CCUIContentModuleBackgroundView");
        Install_ModuleFill  ("CCUIContentModuleBackgroundView");
        LGLaunchStep("hook CCUIContentModuleContentContainerView");
        Install_Container   ("CCUIContentModuleContentContainerView");
        LGLaunchStep("hook CCUIControlTemplateView");
        Install_Template    ("CCUIControlTemplateView");
        LGLaunchStep("hook CCUIMenuModuleItemView");
        EnsureMenuItemHooks();
        LGLaunchStep("hook CCUIButtonModuleView");
        Install_ButtonModule("CCUIButtonModuleView");
        LGLaunchStep("hook CCUIAccessoryButton");
        Install_Accessory   ("CCUIAccessoryButton");
        LGLaunchStep("hook CCUIPowerButton");
        Install_Power       ("CCUIPowerButton");
        LGLaunchStep("hook CCUIRoundButton");
        Install_Round       ("CCUIRoundButton");
        LGLaunchStep("hook CCUIContinuousSliderView");
        Install_Slider      ("CCUIContinuousSliderView");
        LGLaunchStep("hook CCUISteppedSliderView");
        Install_Stepped     ("CCUISteppedSliderView");
        LGLaunchStep("hook CALayer addAnimation");
        InstallHook("CALayer", @selector(addAnimation:forKey:), (IMP)new_addAnimation, (IMP *)&orig_addAnimation);
        LGLaunchStep("hook CCUIControlTemplateView touch");
        InstallTouch_Template("CCUIControlTemplateView");
        LGLaunchStep("hook CCUIButtonModuleView touch");
        InstallTouch_ButtonModule("CCUIButtonModuleView");
        LGLaunchStep("hook CCUIRoundButton touch");
        InstallTouch_Round("CCUIRoundButton");
        LGLaunchStep("hook CCUIContinuousSliderView touch");
        InstallTouch_Slider("CCUIContinuousSliderView");
        LGLaunchStep("hook UIWindow sendEvent");
        InstallHook("UIWindow", @selector(sendEvent:), (IMP)new_win_sendEvent, (IMP *)&orig_win_sendEvent);
        LGLaunchStep("hook MTMaterialView setAlpha");
        InstallHook("MTMaterialView", @selector(setAlpha:), (IMP)hook_setAlpha, (IMP *)&orig_setAlpha);
        InstallHook("MTMaterialView", NSSelectorFromString(@"setWeighting:"), (IMP)hook_setWeighting, (IMP *)&orig_setWeighting);
        // Only the Control Center pager: it was hooked on UIScrollView, so every scroll view in
        // SpringBoard (home screen, apps, menus) paid for two hooks that then bailed out on the
        // class-name check in ApplyPageScrollTo.
        LGLaunchStep("hook CCUIIconScrollView layout");
        InstallHook("CCUIIconScrollView", @selector(layoutSubviews), (IMP)new_sv_ls, (IMP *)&orig_sv_ls);
        LGLaunchStep("hook CCUIIconScrollView notifyDidScroll");
        InstallHook("CCUIIconScrollView", NSSelectorFromString(@"_notifyDidScroll"), (IMP)new_sv_nds, (IMP *)&orig_sv_nds);

        LGLaunchStep("hook report");
        LGWriteDiagnostic(@"ios26ccstyle-hooks.txt", gHookReport);

        LGLaunchStep("prefs notification");
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                                        PrefsChanged,
                                        (__bridge CFStringRef)kReloadNotification,
                                        NULL, CFNotificationSuspensionBehaviorCoalesce);
        LGLaunchStep("done");
    }
}
 
 // gayporn 67 phonk aura