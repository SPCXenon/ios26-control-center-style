// IOS26CCStyle v0.5.0 — Optimized, Debugged & iOS 27 Connectivity Pop-Up Liquid Glass
// Target: iOS 18.x Rootless (Dopamine / ElleKit) — Substrate-free runtime hooking
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#import <fcntl.h>
#import <unistd.h>
#import <math.h>
#pragma mark - Configuration & State
static NSString * const kPrefsDomain = @"com.ios26cc.style";
static NSString * const kPrefsPath   = @"/var/jb/var/mobile/Library/Preferences/com.ios26cc.style.plist";
static const char *kCrashMarkerPath  = "/var/jb/tmp/ios26cc_boot.flag";
static const char *kBreadcrumbPath   = "/var/jb/tmp/ios26cc_step.log";
static BOOL    gEnabled          = YES;
static BOOL    gDecorOnly        = NO;
static BOOL    gDebugDump        = NO;
static CGFloat gGlassTintAmount  = 0.28; // iOS 27 Clear (0.0) <-> Tinted (1.0) spectrum
static CGFloat gRimIntensity     = 0.85;
static CGFloat gDispersionAlpha  = 0.22;
static CGFloat gPressScale       = 0.945;
static CGFloat gTileCornerRadius = 24.0;
static CGFloat gPopupCornerRadius= 34.0;
static NSHashTable<UIView *> *gTracked    = nil;
static NSHashTable<UIView *> *gGlassViews = nil;
static NSCache<NSString *, UIImage *> *gEdgeCache = nil;
static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static const void *kHookBusyKey      = &kHookBusyKey;
static const void *kGlassAppliedKey  = &kGlassAppliedKey;
static const void *kPopupStyledKey   = &kPopupStyledKey;
static const void *kOrigCornerKey    = &kOrigCornerKey;
#pragma mark - Boot Breadcrumb & Crash-Loop Guard
static inline void LGWriteStep(const char *msg) {
int fd = open(kBreadcrumbPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
if (fd >= 0) {
write(fd, msg, strlen(msg));
write(fd, "\n", 1);
close(fd);
}
}
static NSInteger LGCheckCrashLoopLevel(void) {
int fd = open(kCrashMarkerPath, O_RDONLY);
NSInteger level = 0;
if (fd >= 0) {
char buf[8] = {0};
if (read(fd, buf, sizeof(buf) - 1) > 0) {
level = strtol(buf, NULL, 10);
}
close(fd);
}
level++;
fd = open(kCrashMarkerPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
if (fd >= 0) {
char out[8];
int len = snprintf(out, sizeof(out), "%ld", (long)level);
if (len > 0) write(fd, out, (size_t)len);
close(fd);
}
dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
unlink(kCrashMarkerPath);
});
return level;
}
#pragma mark - Preferences
static void LoadPrefs(void) {
NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
if (!dict) {
dict = [[NSUserDefaults standardUserDefaults] persistentDomainForName:kPrefsDomain];
}
if (!dict) return;
id v = nil;
if ((v = dict[@"enabled"]))           gEnabled           = [v boolValue];
if ((v = dict[@"debugDump"]))         gDebugDump         = [v boolValue];
if ((v = dict[@"tintAmount"]))        gGlassTintAmount   = fmin(1.0, fmax(0.0, [v doubleValue]));
if ((v = dict[@"rimIntensity"]))      gRimIntensity      = fmin(1.5, fmax(0.0, [v doubleValue]));
if ((v = dict[@"dispersionAlpha"]))   gDispersionAlpha   = fmin(1.0, fmax(0.0, [v doubleValue]));
if ((v = dict[@"pressScale"]))        gPressScale        = fmin(1.0, fmax(0.85, [v doubleValue]));
if ((v = dict[@"tileCornerRadius"]))  gTileCornerRadius  = fmin(40.0, fmax(12.0, [v doubleValue]));
if ((v = dict[@"popupCornerRadius"])) gPopupCornerRadius = fmin(48.0, fmax(20.0, [v doubleValue]));
}
#pragma mark - 9-Slice Liquid Glass Edge Renderer (Cached)
static UIImage *CreateLiquidEdgeImage(CGFloat radius, CGFloat scale, BOOL isDark, BOOL isPopup) {
if (scale <= 0.0) scale = 3.0;
CGFloat r = ceil(radius);
CGFloat side = r * 2.0 + 4.0;
NSString *key = [NSString stringWithFormat:@"%.1f_%.1f_%d_%d_%.2f_%.2f",
r, scale, isDark, isPopup, gRimIntensity, gDispersionAlpha];
UIImage *cached = [gEdgeCache objectForKey:key];
if (cached) return cached;
UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
fmt.scale = scale;
fmt.opaque = NO;
UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:fmt];
UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
CGContextRef c = ctx.CGContext;
CGRect bounds = CGRectMake(0, 0, side, side);
// 1. Subtle darkened outer edge definition
UIBezierPath *outerPath = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(bounds, 0.25, 0.25) cornerRadius:r];
CGContextSetLineWidth(c, 0.5);
[[UIColor colorWithWhite:(isDark ? 0.0 : 0.15) alpha:(isDark ? 0.35 : 0.14)] setStroke];
[outerPath stroke];
// 2. Chromatic dispersion fringe
if (gDispersionAlpha > 0.01) {
CGContextSaveGState(c);
UIBezierPath *clipRing = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(bounds, 0.5, 0.5) cornerRadius:r - 0.5];
[clipRing appendPath:[UIBezierPath bezierPathWithRoundedRect:CGRectInset(bounds, 2.0, 2.0) cornerRadius:MAX(1.0, r - 2.0)]];
clipRing.usesEvenOddFillRule = YES;
[clipRing addClip];
CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
NSArray *colors = @[
(__bridge id)[UIColor colorWithRed:0.55 green:0.88 blue:1.0 alpha:gDispersionAlpha].CGColor,
(__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
(__bridge id)[UIColor colorWithRed:0.92 green:0.72 blue:1.0 alpha:gDispersionAlpha * 0.85].CGColor
];
CGFloat locs[] = {0.0, 0.5, 1.0};
CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, locs);
CGContextDrawLinearGradient(c, grad, CGPointMake(0, 0), CGPointMake(side, side), 0);
CGGradientRelease(grad);
CGColorSpaceRelease(cs);
CGContextRestoreGState(c);
}
// 3. Directional Specular Rim Highlight
CGContextSaveGState(c);
UIBezierPath *rimRing = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(bounds, 0.5, 0.5) cornerRadius:r - 0.5];
[rimRing appendPath:[UIBezierPath bezierPathWithRoundedRect:CGRectInset(bounds, 1.6, 1.6) cornerRadius:MAX(1.0, r - 1.6)]];
rimRing.usesEvenOddFillRule = YES;
[rimRing addClip];
CGFloat topAlpha = MIN(1.0, (isPopup ? 0.78 : 0.68) * gRimIntensity);
CGFloat midAlpha = (isDark ? 0.06 : 0.14) * gRimIntensity;
CGFloat botAlpha = MIN(1.0, (isPopup ? 0.42 : 0.34) * gRimIntensity);
CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
NSArray *rimColors = @[
(__bridge id)[UIColor colorWithWhite:1.0 alpha:topAlpha].CGColor,
(__bridge id)[UIColor colorWithWhite:1.0 alpha:midAlpha].CGColor,
(__bridge id)[UIColor colorWithWhite:1.0 alpha:botAlpha].CGColor
];
CGFloat rimLocs[] = {0.0, 0.48, 1.0};
CGGradientRef rimGrad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)rimColors, rimLocs);
CGContextDrawLinearGradient(c, rimGrad, CGPointMake(side * 0.25, 0), CGPointMake(side * 0.75, side), 0);
CGGradientRelease(rimGrad);
CGColorSpaceRelease(cs);
CGContextRestoreGState(c);
}];
UIEdgeInsets capInsets = UIEdgeInsetsMake(r + 1.0, r + 1.0, r + 1.0, r + 1.0);
UIImage *resizable = [img resizableImageWithCapInsets:capInsets resizingMode:UIImageResizingModeStretch];
[gEdgeCache setObject:resizable forKey:key];
return resizable;
}
#pragma mark - Continuous-Velocity Spring Retargeting
static CGFloat CurrentPresentationScale(CALayer *layer) {
CALayer *pres = layer.presentationLayer ?: layer;
CATransform3D t = pres.transform;
CGFloat sx = sqrt(t.m11 * t.m11 + t.m12 * t.m12 + t.m13 * t.m13);
return (sx > 0.01 && isfinite(sx)) ? sx : 1.0;
}
static void AnimateLiquidPress(UIView *view, BOOL pressed) {
if (gDecorOnly || !view || !view.layer) return;
CALayer *layer = view.layer;
CGFloat target = pressed ? gPressScale : 1.0;
CGFloat current = CurrentPresentationScale(layer);
CASpringAnimation *anim = [CASpringAnimation animationWithKeyPath:@"transform.scale"];
anim.fromValue = @(current);
anim.toValue   = @(target);
anim.mass      = 0.85;
anim.stiffness = pressed ? 420.0 : 310.0;
anim.damping   = pressed ? 26.0  : 21.0;
anim.initialVelocity = pressed ? -2.0 : 2.5;
anim.duration  = anim.settlingDuration;
anim.fillMode  = kCAFillModeForwards;
anim.removedOnCompletion = YES;
[layer removeAnimationForKey:@"lg.pressScale"];
layer.transform = CATransform3DMakeScale(target, target, 1.0);
[layer addAnimation:anim forKey:@"lg.pressScale"];
}
#pragma mark - Liquid Glass Overlay & Connectivity Pop-Up Styling
static UIImageView *EnsureGlassOverlay(UIView *targetView, CGFloat cornerRadius, BOOL isPopup) {
if (!targetView) return nil;
UIImageView *overlay = objc_getAssociatedObject(targetView, kGlassAppliedKey);
BOOL isDark = (targetView.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
CGFloat scale = targetView.window.screen.scale ?: [UIScreen mainScreen].scale;
if (!overlay) {
overlay = [[UIImageView alloc] initWithFrame:targetView.bounds];
overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
overlay.userInteractionEnabled = NO;
overlay.layer.zPosition = 999.0;
[targetView addSubview:overlay];
objc_setAssociatedObject(targetView, kGlassAppliedKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
os_unfair_lock_lock(&gLock);
[gGlassViews addObject:overlay];
os_unfair_lock_unlock(&gLock);
}
overlay.frame = targetView.bounds;
overlay.image = CreateLiquidEdgeImage(cornerRadius, scale, isDark, isPopup);
// iOS 27 Clear-to-Tint continuous adaptive backdrop fill
CGFloat baseAlpha = isDark ? (0.08 + gGlassTintAmount * 0.34) : (0.05 + gGlassTintAmount * 0.28);
UIColor *tintColor = isDark
? [UIColor colorWithRed:0.11 green:0.12 blue:0.15 alpha:baseAlpha]
: [UIColor colorWithRed:0.96 green:0.97 blue:1.00 alpha:baseAlpha];
overlay.backgroundColor = tintColor;
overlay.layer.cornerRadius = cornerRadius;
overlay.layer.cornerCurve = kCACornerCurveContinuous;
overlay.layer.masksToBounds = YES;
return overlay;
}
static void StyleConnectivityPopupHierarchy(UIView *rootView) {
if (!rootView || !gEnabled) return;
BOOL isDark = (rootView.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
// 1. Apply outer iOS 27 Liquid Glass shell to the expanded connectivity card
EnsureGlassOverlay(rootView, gPopupCornerRadius, YES);
rootView.layer.shadowColor   = [UIColor blackColor].CGColor;
rootView.layer.shadowOpacity = isDark ? 0.38 : 0.16;
rootView.layer.shadowRadius  = 24.0;
rootView.layer.shadowOffset  = CGSizeMake(0, 10);
// 2. Style inner Wi-Fi / Bluetooth network rows & header pills
NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:rootView];
while (stack.count > 0) {
UIView *v = stack.lastObject;
[stack removeLastObject];
[stack addObjectsFromArray:v.subviews];
NSString *cls = NSStringFromClass([v class]);
if ([cls containsString:@"Connectivity"] ||
[cls containsString:@"MenuModuleItemView"] ||
[cls containsString:@"RoundButton"]) {
if (v.bounds.size.height >= 36.0 && v.bounds.size.height <= 68.0 &&
v.bounds.size.width > 120.0) {
v.layer.cornerRadius = 16.0;
v.layer.cornerCurve  = kCACornerCurveContinuous;
v.backgroundColor    = isDark
? [UIColor colorWithWhite:1.0 alpha:(0.06 + gGlassTintAmount * 0.06)]
: [UIColor colorWithWhite:1.0 alpha:(0.22 + gGlassTintAmount * 0.14)];
v.layer.borderWidth  = 0.5;
v.layer.borderColor  = [UIColor colorWithWhite:1.0 alpha:(isDark ? 0.14 : 0.45)].CGColor;
} else if ([cls containsString:@"RoundButton"] &&
fabs(v.bounds.size.width - v.bounds.size.height) < 2.0 &&
v.bounds.size.width >= 36.0) {
CGFloat r = v.bounds.size.width * 0.5;
EnsureGlassOverlay(v, r, NO);
}
}
}
}
static void AnimateMenuRow(UIView *item) {
if (gDecorOnly || !item || !item.layer) return;
NSUInteger idx = 0;
if ([item.superview isKindOfClass:[UIStackView class]]) {
idx = [((UIStackView *)item.superview).arrangedSubviews indexOfObject:item];
} else if (item.superview) {
idx = [item.superview.subviews indexOfObject:item];
}
if (idx == NSNotFound) idx = 0;
if (idx > 6) idx = 6;
CFTimeInterval delay = idx * 0.028;
CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
fade.fromValue = @(0.0);
fade.toValue   = @(1.0);
fade.duration  = 0.18;
fade.beginTime = CACurrentMediaTime() + delay;
fade.fillMode  = kCAFillModeBackwards;
[item.layer addAnimation:fade forKey:@"lg.rowFade"];
}
static void ApplyStyleToView(UIView *view) {
if (!gEnabled || !view || !view.window) return;
if (objc_getAssociatedObject(view, kHookBusyKey)) return;
objc_setAssociatedObject(view, kHookBusyKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
NSString *clsName = NSStringFromClass([view class]);
CGSize sz = view.bounds.size;
if (sz.width >= 32.0 && sz.height >= 32.0) {
BOOL isPopupContainer =
[clsName containsString:@"ConnectivityModule"] ||
[clsName containsString:@"ContentModuleContainer"] ||
(sz.width > 240.0 && sz.height > 240.0);
if (isPopupContainer) {
StyleConnectivityPopupHierarchy(view);
} else {
CGFloat radius = MIN(gTileCornerRadius, MIN(sz.width, sz.height) * 0.5);
if ([clsName containsString:@"RoundButton"] && fabs(sz.width - sz.height) < 2.0) {
radius = sz.width * 0.5;
}
EnsureGlassOverlay(view, radius, NO);
}
os_unfair_lock_lock(&gLock);
[gTracked addObject:view];
os_unfair_lock_unlock(&gLock);
}
objc_setAssociatedObject(view, kHookBusyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
#pragma mark - Substrate-Free Runtime Hooking Macros
static void InstallMethodHook(Class cls, SEL sel, IMP newIMP, IMP *outOrigIMP) {
if (!cls || !sel || !newIMP) return;
Method m = class_getInstanceMethod(cls, sel);
if (!m) return;
const char *types = method_getTypeEncoding(m);
IMP orig = method_getImplementation(m);
if (!class_addMethod(cls, sel, newIMP, types)) {
orig = method_setImplementation(m, newIMP);
}
if (outOrigIMP) *outOrigIMP = orig;
}
#define DEFINE_VIEW_HOOKS(TAG) 
static void (*orig_layout_##TAG)(id, SEL) = NULL; 
static void (*orig_window_##TAG)(id, SEL) = NULL; 
static void new_layout_##TAG(UIView *self, SEL cmd) { 
if (orig_layout##TAG) orig_layout_##TAG(self, cmd); 
ApplyStyleToView(self); 
} 
static void new_window##TAG(UIView *self, SEL cmd) { 
if (orig_window##TAG) orig_window_##TAG(self, _cmd); 
if (self.window) ApplyStyleToView(self); 
}
#define INSTALL_VIEW_HOOKS(CLASS_STR, TAG) do { 
Class c = objc_getClass(CLASS_STR); 
if (c) { 
InstallMethodHook(c, @selector(layoutSubviews), (IMP)new_layout_##TAG, (IMP *)&orig_layout_##TAG); 
InstallMethodHook(c, @selector(didMoveToWindow), (IMP)new_window_##TAG, (IMP *)&orig_window_##TAG); 
} 
} while (0)
DEFINE_VIEW_HOOKS(CCButton)
DEFINE_VIEW_HOOKS(CCTemplate)
DEFINE_VIEW_HOOKS(CCSlider)
DEFINE_VIEW_HOOKS(CCRound)
DEFINE_VIEW_HOOKS(CCContainer)
DEFINE_VIEW_HOOKS(CCConnectivity)
DEFINE_VIEW_HOOKS(CCMenuItem)
#pragma mark - Touch & Menu Expansion Hooks
static void (*orig_setHighlighted)(id, SEL, BOOL) = NULL;
static void new_setHighlighted(UIControl *self, SEL _cmd, BOOL highlighted) {
if (orig_setHighlighted) orig_setHighlighted(self, _cmd, highlighted);
if (gEnabled) AnimateLiquidPress(self, highlighted);
}
static void (*orig_menuItemDidMove)(id, SEL) = NULL;
static void new_menuItemDidMove(UIView *self, SEL _cmd) {
if (orig_menuItemDidMove) orig_menuItemDidMove(self, _cmd);
if (gEnabled && self.window) {
ApplyStyleToView(self);
AnimateMenuRow(self);
}
}
#pragma mark - Live Preference Refresh
static void RefreshAllTrackedViews(void) {
dispatch_async(dispatch_get_main_queue(), ^{
LoadPrefs();
[gEdgeCache removeAllObjects];
os_unfair_lock_lock(&gLock);
NSArray<UIView *> *views = gTracked.allObjects;
os_unfair_lock_unlock(&gLock);
for (UIView *v in views) {
if (!gEnabled) {
UIImageView *overlay = objc_getAssociatedObject(v, kGlassAppliedKey);
[overlay removeFromSuperview];
objc_setAssociatedObject(v, kGlassAppliedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
} else {
ApplyStyleToView(v);
}
}
});
}
static void PrefsChangedCallback(CFNotificationCenterRef center, void *observer,
CFStringRef name, const void *object, CFDictionaryRef userInfo) {
RefreshAllTrackedViews();
}
#pragma mark - Constructor
attribute((constructor))
static void IOS26CCStyleInit(void) {
LGWriteStep("1:ctor_start");
NSInteger crashLevel = LGCheckCrashLoopLevel();
if (crashLevel >= 3) {
LGWriteStep("1b:lockout_abort");
return;
} else if (crashLevel == 2) {
LGWriteStep("1b:decor_only_fallback");
gDecorOnly = YES;
}
gTracked    = [NSHashTable weakObjectsHashTable];
gGlassViews = [NSHashTable weakObjectsHashTable];
gEdgeCache  = [[NSCache alloc] init];
gEdgeCache.countLimit = 48;
LoadPrefs();
CFNotificationCenterAddObserver(
CFNotificationCenterGetDarwinNotifyCenter(),
NULL,
PrefsChangedCallback,
CFSTR("com.ios26cc.style/ReloadPrefs"),
NULL,
CFNotificationSuspensionBehaviorDeliverImmediately
);
LGWriteStep("2:installing_hooks");
INSTALL_VIEW_HOOKS("CCUIButtonModuleView", CCButton);
INSTALL_VIEW_HOOKS("CCUIControlTemplateView", CCTemplate);
INSTALL_VIEW_HOOKS("CCUIContinuousSliderView", CCSlider);
INSTALL_VIEW_HOOKS("CCUIRoundButton", CCRound);
INSTALL_VIEW_HOOKS("CCUIContentModuleContainerView", CCContainer);
INSTALL_VIEW_HOOKS("CCUIConnectivityModuleView", CCConnectivity);
INSTALL_VIEW_HOOKS("CCUIMenuModuleItemView", CCMenuItem);
Class btnCls = objc_getClass("CCUIButtonModuleView");
if (btnCls) {
InstallMethodHook(btnCls, @selector(setHighlighted:), (IMP)new_setHighlighted, (IMP *)&orig_setHighlighted);
}
Class roundCls = objc_getClass("CCUIRoundButton");
if (roundCls) {
InstallMethodHook(roundCls, @selector(setHighlighted:), (IMP)new_setHighlighted, (IMP *)&orig_setHighlighted);
}
Class menuCls = objc_getClass("CCUIMenuModuleItemView");
if (menuCls) {
InstallMethodHook(menuCls, @selector(didMoveToWindow), (IMP)new_menuItemDidMove, (IMP *)&orig_menuItemDidMove);
}
LGWriteStep("3:ctor_complete");
}