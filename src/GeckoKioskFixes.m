#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sqlite3.h>
#import <math.h>
#import <stdlib.h>

// Reynard 0.23.3 kiosk hardening. All hooks are scoped to Gecko-Webpage's
// injected dylib, not the original Reynard or other applications.

static IMP CGOriginalUIViewHiddenSetter = NULL;
static IMP CGOriginalToolbarBoundsGetter = NULL;
static IMP CGOriginalTopToolbarBoundsGetter = NULL;
static IMP CGOriginalWindowSafeAreaInsets = NULL;
static IMP CGOriginalChildViewUpdateSafeAreaInsets = NULL;
static BOOL CGChildViewSafeAreaFixInstalled = NO;
static BOOL CGSafeAreaTopZeroGuard = NO;
static char CGOwnedLayoutConstraintsKey;
static char CGStatusBarThemeSyncKey;

static CGFloat CGTopSafeAreaTuckOffset(UIView *root);

static UIEdgeInsets CGWindowSafeAreaInsets(id self, SEL _cmd) {
    UIEdgeInsets insets = ((UIEdgeInsets (*)(id, SEL))CGOriginalWindowSafeAreaInsets)(self, _cmd);
    if (CGSafeAreaTopZeroGuard) {
        insets.top = 0.0;
    }
    return insets;
}

static void CGChildViewUpdateSafeAreaInsets(id self, SEL _cmd) {
    if (!CGOriginalChildViewUpdateSafeAreaInsets) return;
    UIView *view = (UIView *)self;
    UIWindow *window = view.window;
    BOOL shouldZeroTop = (window != nil && CGTopSafeAreaTuckOffset(window) < -0.5);
    if (shouldZeroTop) {
        CGSafeAreaTopZeroGuard = YES;
    }
    ((void (*)(id, SEL))CGOriginalChildViewUpdateSafeAreaInsets)(self, _cmd);
    if (shouldZeroTop) {
        CGSafeAreaTopZeroGuard = NO;
    }
}

static void CGInstallChildViewSafeAreaFix(void) {
    if (CGChildViewSafeAreaFixInstalled) return;
    Class childCls = NSClassFromString(@"ChildView");
    if (!childCls) return;

    SEL updateSel = NSSelectorFromString(@"updateSafeAreaInsets");
    Method mUpdate = class_getInstanceMethod(childCls, updateSel);
    Method mWinInsets = class_getInstanceMethod(UIWindow.class, @selector(safeAreaInsets));
    if (!mUpdate || !mWinInsets) return;

    CGOriginalWindowSafeAreaInsets = method_getImplementation(mWinInsets);
    class_replaceMethod(UIWindow.class, @selector(safeAreaInsets),
                        (IMP)CGWindowSafeAreaInsets,
                        method_getTypeEncoding(mWinInsets));

    CGOriginalChildViewUpdateSafeAreaInsets = method_getImplementation(mUpdate);
    class_replaceMethod(childCls, updateSel,
                        (IMP)CGChildViewUpdateSafeAreaInsets,
                        method_getTypeEncoding(mUpdate));

    CGChildViewSafeAreaFixInstalled = YES;
}

static void CGRefreshChildViewSafeArea(UIView *webView) {
    UIView *engineView = webView.subviews.firstObject;
    if (!engineView) return;
    SEL updateSel = NSSelectorFromString(@"updateSafeAreaInsets");
    if ([engineView respondsToSelector:updateSel]) {
        ((void (*)(id, SEL))objc_msgSend)(engineView, updateSel);
    }
}

@class CGStatusBarThemeSync;

static UIView *CGFindSubviewMatching(UIView *root, NSString *suffix, NSString *exactName) {
    if (!root) return nil;
    for (UIView *subview in root.subviews) {
        NSString *name = NSStringFromClass(subview.class);
        if ((suffix && [name hasSuffix:suffix]) || (exactName && [name isEqualToString:exactName])) {
            return subview;
        }
    }
    return nil;
}

static BOOL CGlayerSubtreeHasRenderedContent(CALayer *layer, int depth) {
    if (!layer || layer.hidden || layer.opacity <= 0.01f || depth > 8) return NO;
    if (layer.contents != nil && layer.bounds.size.width >= 20.0 && layer.bounds.size.height >= 20.0) {
        return YES;
    }
    for (CALayer *sublayer in layer.sublayers) {
        if (CGlayerSubtreeHasRenderedContent(sublayer, depth + 1)) {
            return YES;
        }
    }
    return NO;
}

static BOOL CGWebViewHasRenderedLayers(UIView *webView) {
    UIView *engineView = webView.subviews.firstObject;
    if (!engineView) return NO;
    for (CALayer *sublayer in engineView.layer.sublayers) {
        if (sublayer.sublayers.count > 0 || sublayer.contents != nil) {
            return YES;
        }
        if (CGlayerSubtreeHasRenderedContent(sublayer, 0)) {
            return YES;
        }
    }
    return CGlayerSubtreeHasRenderedContent(engineView.layer, 0);
}

static BOOL CGColorMatches(UIColor *a, UIColor *b) {
    if (a == b) return YES;
    if (!a || !b) return NO;
    return [a isEqual:b];
}

@interface CGStatusBarThemeSync : NSObject
@property (nonatomic, weak) UIViewController *controller;
@property (nonatomic, weak) UIView *contentView;
@property (nonatomic, weak) UIView *webContentView;
@property (nonatomic, weak) UIView *contentContainerView;
@property (nonatomic, weak) UIView *webView;
@property (nonatomic, weak) UIView *lastRefreshedEngineView;
@property (nonatomic, weak) UIView *errorView;
@property (nonatomic, weak) UIView *pageBackgroundView;
@property (nonatomic, strong) UIView *backingView;
@property (nonatomic, strong) UIColor *lastObservedPageBgColor;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) id activeObserver;
@property (nonatomic, assign) BOOL isSampling;
@property (nonatomic, assign) BOOL hasSampledColor;
@property (nonatomic, assign) uint8_t lastR;
@property (nonatomic, assign) uint8_t lastG;
@property (nonatomic, assign) uint8_t lastB;
@property (nonatomic, assign) NSUInteger burstGeneration;
@property (nonatomic, assign) CFAbsoluteTime lastSampleTime;

- (instancetype)initWithController:(UIViewController *)controller contentView:(UIView *)contentView;
- (void)syncStateFromLayout:(UIView *)contentView;
- (void)scheduleBurst;
- (NSInteger)preferredStatusBarStyleOverride;
@end

@implementation CGStatusBarThemeSync

- (instancetype)initWithController:(UIViewController *)controller contentView:(UIView *)contentView {
    self = [super init];
    if (self) {
        _controller = controller;
        [self ensureAttachedToContentView:contentView];

        __weak typeof(self) weakSelf = self;
        _pollTimer = [NSTimer timerWithTimeInterval:2.0
                                            repeats:YES
                                              block:^(NSTimer * _Nonnull timer) {
            CGStatusBarThemeSync *strongSelf = weakSelf;
            if (!strongSelf) {
                [timer invalidate];
                return;
            }
            [strongSelf sampleTopEdgeForced:NO];
        }];
        [[NSRunLoop mainRunLoop] addTimer:_pollTimer forMode:NSDefaultRunLoopMode];

        _activeObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
            CGStatusBarThemeSync *strongSelf = weakSelf;
            [strongSelf scheduleBurst];
        }];
    }
    return self;
}

- (void)dealloc {
    [_pollTimer invalidate];
    _pollTimer = nil;
    if (_activeObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_activeObserver];
        _activeObserver = nil;
    }
}

- (void)ensureAttachedToContentView:(UIView *)contentView {
    if (!contentView) return;
    self.contentView = contentView;

    UIView *webContentView = CGFindSubviewMatching(contentView, @".WebContentView", @"WebContentView");
    if (!webContentView) return;
    self.webContentView = webContentView;

    UIView *container = nil;
    UIView *webView = nil;
    for (UIView *subview in webContentView.subviews) {
        UIView *foundGecko = CGFindSubviewMatching(subview, @".GeckoView", @"GeckoView");
        if (foundGecko) {
            container = subview;
            webView = foundGecko;
            break;
        }
    }
    if (!container || !webView) return;

    self.contentContainerView = container;
    self.webView = webView;
    self.errorView = CGFindSubviewMatching(container, @".WebContentErrorView", @"WebContentErrorView");

    UIView *pageBackgroundView = nil;
    for (UIView *subview in container.subviews) {
        if (subview == self.backingView) continue;
        if ([subview isMemberOfClass:UIView.class] && subview.subviews.count == 0) {
            pageBackgroundView = subview;
            break;
        }
    }
    if (!pageBackgroundView) return;
    self.pageBackgroundView = pageBackgroundView;

    if (!self.backingView || self.backingView.superview != container) {
        if (self.backingView && self.backingView.superview) {
            [self.backingView removeFromSuperview];
        }
        UIView *backingView = [[UIView alloc] initWithFrame:CGRectZero];
        backingView.translatesAutoresizingMaskIntoConstraints = NO;
        backingView.userInteractionEnabled = NO;
        backingView.backgroundColor = [UIColor clearColor];
        [container insertSubview:backingView aboveSubview:pageBackgroundView];
        [NSLayoutConstraint activateConstraints:@[
            [backingView.topAnchor constraintEqualToAnchor:pageBackgroundView.topAnchor],
            [backingView.bottomAnchor constraintEqualToAnchor:webView.topAnchor constant:1.0],
            [backingView.leadingAnchor constraintEqualToAnchor:pageBackgroundView.leadingAnchor],
            [backingView.trailingAnchor constraintEqualToAnchor:pageBackgroundView.trailingAnchor]
        ]];
        self.backingView = backingView;
    }
}

- (void)syncStateFromLayout:(UIView *)contentView {
    [self ensureAttachedToContentView:contentView];
    UIView *engineView = self.webView.subviews.firstObject;
    if (engineView && engineView != self.lastRefreshedEngineView) {
        CGInstallChildViewSafeAreaFix();
        if (CGChildViewSafeAreaFixInstalled) {
            self.lastRefreshedEngineView = engineView;
            CGRefreshChildViewSafeArea(self.webView);
        }
    }
    if (!self.pageBackgroundView || !self.backingView) return;

    self.backingView.hidden = self.pageBackgroundView.hidden;

    UIColor *currentBg = self.pageBackgroundView.backgroundColor;
    if (!CGColorMatches(currentBg, self.lastObservedPageBgColor)) {
        self.lastObservedPageBgColor = currentBg;
        [self scheduleBurst];
    }
}

- (void)scheduleBurst {
    self.burstGeneration += 1;
    NSUInteger gen = self.burstGeneration;
    __weak typeof(self) weakSelf = self;
    const double delays[] = {0.15, 0.55, 1.4, 3.2};
    for (size_t i = 0; i < sizeof(delays) / sizeof(delays[0]); i++) {
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)),
            dispatch_get_main_queue(),
            ^{
                CGStatusBarThemeSync *strongSelf = weakSelf;
                if (!strongSelf || strongSelf.burstGeneration != gen) return;
                [strongSelf sampleTopEdgeForced:YES];
            });
    }
}

- (void)sampleTopEdgeForced:(BOOL)forced {
    if (self.isSampling) return;

    UIViewController *controller = self.controller;
    UIView *contentView = self.contentView;
    UIView *webView = self.webView;
    UIView *pageBackgroundView = self.pageBackgroundView;
    UIView *backingView = self.backingView;
    UIView *errorView = self.errorView;
    if (!controller || !webView || !pageBackgroundView || !backingView || !webView.window) return;

    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    if (controller.presentedViewController != nil) return;

    backingView.hidden = pageBackgroundView.hidden;
    if (backingView.hidden) return;

    if (errorView && !errorView.hidden) {
        if (self.hasSampledColor) {
            self.hasSampledColor = NO;
            backingView.backgroundColor = [UIColor clearColor];
            [controller setNeedsStatusBarAppearanceUpdate];
        }
        return;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if ((now - self.lastSampleTime) < 0.12) return;

    if (fabs(webView.transform.ty) > 0.5 || fabs(contentView.transform.ty) > 0.5) return;
    if (webView.bounds.size.width < 20.0 || webView.bounds.size.height < 20.0) return;
    if (!CGWebViewHasRenderedLayers(webView)) return;

    self.isSampling = YES;
    self.lastSampleTime = now;

    CGSize stripSize = CGSizeMake(ceil(webView.bounds.size.width), 8.0);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = NO;
    fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;

    __block BOOL drew = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:stripSize format:fmt];
    UIImage *strip = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull context) {
        drew = [webView drawViewHierarchyInRect:webView.bounds afterScreenUpdates:NO];
    }];

    self.isSampling = NO;

    CGImageRef cgStrip = strip.CGImage;
    if (!drew || !cgStrip) return;

    uint8_t pixels[64 * 8 * 4];
    memset(pixels, 0, sizeof(pixels));
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!cs) cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return;

    CGContextRef ctx = CGBitmapContextCreate(
        pixels,
        64,
        8,
        8,
        64 * 4,
        cs,
        (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
    );
    CGColorSpaceRelease(cs);
    if (!ctx) return;

    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
    CGContextDrawImage(ctx, CGRectMake(0, 0, 64, 8), cgStrip);
    CGContextRelease(ctx);

    uint8_t opaqueR[56], opaqueG[56], opaqueB[56];
    int opaqueCount = 0;
    for (int y = 1; y <= 2; y++) {
        for (int x = 4; x < 60 && opaqueCount < 56; x += 2) {
            size_t off = (size_t)((y * 64 + x) * 4);
            uint8_t a = pixels[off + 3];
            if (a < 245) continue;
            uint8_t r = pixels[off + 0];
            uint8_t g = pixels[off + 1];
            uint8_t b = pixels[off + 2];
            if (a < 255) {
                int ur = ((int)r * 255 + a / 2) / a;
                int ug = ((int)g * 255 + a / 2) / a;
                int ub = ((int)b * 255 + a / 2) / a;
                r = (uint8_t)(ur > 255 ? 255 : ur);
                g = (uint8_t)(ug > 255 ? 255 : ug);
                b = (uint8_t)(ub > 255 ? 255 : ub);
            }
            opaqueR[opaqueCount] = r;
            opaqueG[opaqueCount] = g;
            opaqueB[opaqueCount] = b;
            opaqueCount++;
        }
    }

    if (opaqueCount < 28) return;

    int bestIndex = 0;
    int bestCount = 0;
    for (int i = 0; i < opaqueCount; i++) {
        int count = 0;
        for (int j = 0; j < opaqueCount; j++) {
            int diff = abs((int)opaqueR[i] - (int)opaqueR[j])
                     + abs((int)opaqueG[i] - (int)opaqueG[j])
                     + abs((int)opaqueB[i] - (int)opaqueB[j]);
            if (diff <= 12) count++;
        }
        if (count > bestCount) {
            bestCount = count;
            bestIndex = i;
        }
    }

    if (bestCount * 10 < opaqueCount * 4) return;

    long sumR = 0, sumG = 0, sumB = 0;
    int memberCount = 0;
    for (int j = 0; j < opaqueCount; j++) {
        int diff = abs((int)opaqueR[bestIndex] - (int)opaqueR[j])
                 + abs((int)opaqueG[bestIndex] - (int)opaqueG[j])
                 + abs((int)opaqueB[bestIndex] - (int)opaqueB[j]);
        if (diff <= 12) {
            sumR += opaqueR[j];
            sumG += opaqueG[j];
            sumB += opaqueB[j];
            memberCount++;
        }
    }
    if (memberCount <= 0) return;

    uint8_t avgR = (uint8_t)((sumR + memberCount / 2) / memberCount);
    uint8_t avgG = (uint8_t)((sumG + memberCount / 2) / memberCount);
    uint8_t avgB = (uint8_t)((sumB + memberCount / 2) / memberCount);

    int delta = abs((int)avgR - (int)self.lastR)
              + abs((int)avgG - (int)self.lastG)
              + abs((int)avgB - (int)self.lastB);
    if (!self.hasSampledColor || delta >= 2) {
        UIColor *color = [UIColor colorWithRed:avgR / 255.0
                                         green:avgG / 255.0
                                          blue:avgB / 255.0
                                         alpha:1.0];
        BOOL hadColor = self.hasSampledColor;
        self.hasSampledColor = YES;
        self.lastR = avgR;
        self.lastG = avgG;
        self.lastB = avgB;
        if (hadColor) {
            [UIView animateWithDuration:0.16
                                  delay:0.0
                                options:(UIViewAnimationOptionAllowUserInteraction |
                                         UIViewAnimationOptionBeginFromCurrentState)
                             animations:^{
                backingView.backgroundColor = color;
            } completion:nil];
        } else {
            backingView.backgroundColor = color;
        }
        [controller setNeedsStatusBarAppearanceUpdate];
    }
}

- (NSInteger)preferredStatusBarStyleOverride {
    if (!self.hasSampledColor || !self.backingView || self.backingView.hidden) return -1;
    if (self.errorView && !self.errorView.hidden) return -1;
    double luminance = (0.299 * self.lastR + 0.587 * self.lastG + 0.114 * self.lastB) / 255.0;
    return (luminance > 0.5) ? UIStatusBarStyleDarkContent : UIStatusBarStyleLightContent;
}

@end

static void CGAttachStatusBarThemeSync(UIViewController *controller, UIView *content) {
    if (!controller || !content) return;
    CGStatusBarThemeSync *sync = objc_getAssociatedObject(controller, &CGStatusBarThemeSyncKey);
    if (!sync) {
        sync = [[CGStatusBarThemeSync alloc] initWithController:controller contentView:content];
        objc_setAssociatedObject(controller, &CGStatusBarThemeSyncKey, sync,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [sync syncStateFromLayout:content];
}

NSInteger CGStatusBarStyleOverride(UIViewController *controller) {
    if (!controller) return -1;
    CGStatusBarThemeSync *sync = objc_getAssociatedObject(controller, &CGStatusBarThemeSyncKey);
    if (!sync) return -1;
    return [sync preferredStatusBarStyleOverride];
}

void CGScheduleStatusBarColorBurst(UIViewController *controller) {
    if (!controller) return;
    CGStatusBarThemeSync *sync = objc_getAssociatedObject(controller, &CGStatusBarThemeSyncKey);
    [sync scheduleBurst];
}

static void CGChromeStayHidden(id self, SEL _cmd, BOOL hidden) {
    if (CGOriginalUIViewHiddenSetter) {
        ((void (*)(id, SEL, BOOL))CGOriginalUIViewHiddenSetter)(self, _cmd, YES);
    }
}
static id CGChromeNoHitTesting(id self, SEL _cmd, CGPoint point, UIEvent *event) {
    // BrowserChrome overrides hitTest and can intercept touches even when
    // its address bar is visually absent.
    return nil;
}
static CGRect CGBottomToolbarZeroHeight(id self, SEL _cmd) {
    CGRect bounds = CGRectZero;
    if (CGOriginalToolbarBoundsGetter) {
        bounds = ((CGRect (*)(id, SEL))CGOriginalToolbarBoundsGetter)(self, _cmd);
    }
    bounds.size.height = 0;
    return bounds;
}
static CGRect CGTopToolbarZeroHeight(id self, SEL _cmd) {
    CGRect bounds = CGRectZero;
    if (CGOriginalTopToolbarBoundsGetter) {
        bounds = ((CGRect (*)(id, SEL))CGOriginalTopToolbarBoundsGetter)(self, _cmd);
    }
    bounds.size.height = 0;
    return bounds;
}
static void CGDisableChromeInteraction(UIView *view) {
    if (!view) return;
    view.hidden = YES;
    view.userInteractionEnabled = NO;
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers)
        recognizer.enabled = NO;
    for (UIView *subview in view.subviews)
        CGDisableChromeInteraction(subview);
}

void CGInstallImprovements(void) {
    Method hidden = class_getInstanceMethod(UIView.class, @selector(setHidden:));
    if (hidden) {
        CGOriginalUIViewHiddenSetter = method_getImplementation(hidden);
        for (NSString *name in @[@"Reynard.BrowserChrome",
                                  @"Reynard.TabOverview"]) {
            Class klass = NSClassFromString(name);
            if (klass) class_replaceMethod(klass, @selector(setHidden:),
                (IMP)CGChromeStayHidden, method_getTypeEncoding(hidden));
        }
    }
    Class chrome = NSClassFromString(@"Reynard.BrowserChrome");
    if (chrome) {
        Method hit = class_getInstanceMethod(chrome, @selector(hitTest:withEvent:));
        if (hit) class_replaceMethod(chrome, @selector(hitTest:withEvent:),
            (IMP)CGChromeNoHitTesting, method_getTypeEncoding(hit));
    }
    Class toolbar = NSClassFromString(@"Reynard.BottomToolbar");
    if (toolbar) {
        Method bounds = class_getInstanceMethod(toolbar, @selector(bounds));
        if (bounds) {
            CGOriginalToolbarBoundsGetter = method_getImplementation(bounds);
            class_replaceMethod(toolbar, @selector(bounds),
                (IMP)CGBottomToolbarZeroHeight, method_getTypeEncoding(bounds));
        }
    }
    Class topToolbar = NSClassFromString(@"Reynard.TopToolbar");
    if (topToolbar) {
        Method bounds = class_getInstanceMethod(topToolbar, @selector(bounds));
        if (bounds) {
            CGOriginalTopToolbarBoundsGetter = method_getImplementation(bounds);
            class_replaceMethod(topToolbar, @selector(bounds),
                (IMP)CGTopToolbarZeroHeight, method_getTypeEncoding(bounds));
        }
    }
    CGInstallChildViewSafeAreaFix();
}

static CGFloat CGTopSafeAreaTuckOffset(UIView *root) {
    CGFloat safeTop = root.safeAreaInsets.top;
    if (safeTop <= 0.0 && root.window) {
        safeTop = root.window.safeAreaInsets.top;
    }
    if (safeTop >= 54.0) {
        // Dynamic Island (~59pt): island bottom sits around ~48pt.
        return -11.0;
    }
    if (safeTop >= 40.0) {
        // Notched iPhone (44pt or 47pt): status bar and notch end near ~31pt.
        // Tuck webView top to ~30pt so page header sits snugly beneath the status bar.
        return -(safeTop - 30.0);
    }
    return 0.0;
}

void CGApplyFullscreen(UIViewController *controller) {
    UIView *root = controller.view;
    if (!root) return;
    UIView *chrome = nil, *overview = nil, *content = nil;
    for (UIView *view in root.subviews) {
        NSString *className = NSStringFromClass(view.class);
        if ([className hasSuffix:@".BrowserChrome"] ||
            [className isEqualToString:@"BrowserChrome"]) {
            chrome = view;
        } else if ([className hasSuffix:@".TabOverview"] ||
                   [className isEqualToString:@"TabOverview"]) {
            overview = view;
        } else if ([className hasSuffix:@".ContentView"] ||
                   [className isEqualToString:@"ContentView"]) {
            content = view;
        }
    }
    CGDisableChromeInteraction(chrome);
    CGDisableChromeInteraction(overview);
    if (!content) return;

    NSArray<NSLayoutConstraint *> *ours =
        objc_getAssociatedObject(content, &CGOwnedLayoutConstraintsKey);
    // Reynard refreshes its content anchors on rotation/toolbar transitions.
    // Remove those offsets without deactivating our own fullscreen anchors.
    for (NSLayoutConstraint *constraint in [root.constraints copy]) {
        if (!constraint.active || [ours containsObject:constraint]) continue;
        if (constraint.firstItem != content && constraint.secondItem != content) continue;
        BOOL vertical = constraint.firstAttribute == NSLayoutAttributeTop ||
                        constraint.firstAttribute == NSLayoutAttributeBottom ||
                        constraint.secondAttribute == NSLayoutAttributeTop ||
                        constraint.secondAttribute == NSLayoutAttributeBottom;
        if (vertical) constraint.active = NO;
    }
    CGFloat topOffset = CGTopSafeAreaTuckOffset(root);
    if (!ours) {
        content.translatesAutoresizingMaskIntoConstraints = NO;
        ours = @[
            [content.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:topOffset],
            [content.bottomAnchor constraintEqualToAnchor:root.bottomAnchor]
        ];
        objc_setAssociatedObject(content, &CGOwnedLayoutConstraintsKey, ours,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [NSLayoutConstraint activateConstraints:ours];
    } else {
        NSLayoutConstraint *topConstraint = ours.firstObject;
        if (fabs(topConstraint.constant - topOffset) > 0.5) {
            topConstraint.constant = topOffset;
        }
        for (NSLayoutConstraint *constraint in ours)
            if (!constraint.active) constraint.active = YES;
    }
    // Prevent hidden overlays from taking priority over actual web touches.
    [root bringSubviewToFront:content];
    CGInstallChildViewSafeAreaFix();
    CGAttachStatusBarThemeSync(controller, content);
}

static BOOL CGKnownAdRedirect(NSString *value) {
    if (!value.length) return NO;
    NSURLComponents *parts = [NSURLComponents componentsWithString:value];
    NSString *host = parts.host.lowercaseString;
    NSString *query = parts.percentEncodedQuery.lowercaseString ?: @"";
    // Target only the exact ad-redirect pattern reported in issue #491.
    return [host isEqualToString:@"dhan.go.link"] &&
           [query containsString:@"rdt_cid="];
}
static BOOL CGInvalidRestoredScheme(NSString *value) {
    if (!value.length) return NO;
    NSURLComponents *parts = [NSURLComponents componentsWithString:value];
    NSString *scheme = parts.scheme.lowercaseString;
    if (!scheme.length) return NO;
    // Internal Gecko pages are legitimate, as are local files.
    if ([@[@"http", @"https", @"about", @"file", @"resource",
           @"moz-extension"] containsObject:scheme]) return NO;
    return YES;
}
static NSString *CGStatementText(sqlite3_stmt *statement, int column) {
    const unsigned char *raw = sqlite3_column_text(statement, column);
    return raw ? [NSString stringWithUTF8String:(const char *)raw] : nil;
}
static void CGCollectTabsFromQuery(sqlite3 *db, const char *sql,
                                   NSMutableSet<NSString *> *protectedIDs,
                                   NSMutableSet<NSString *> *repairIDs) {
    sqlite3_stmt *query = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &query, NULL) != SQLITE_OK) return;
    while (sqlite3_step(query) == SQLITE_ROW) {
        NSString *identifier = CGStatementText(query, 0);
        NSString *url = CGStatementText(query, 1);
        if (!identifier.length) continue;
        [protectedIDs addObject:identifier];
        if (CGKnownAdRedirect(url) || CGInvalidRestoredScheme(url)) {
            [repairIDs addObject:identifier];
        }
    }
    sqlite3_finalize(query);
}
static void CGDeleteKnownAdTabs(sqlite3 *db, NSSet<NSString *> *protectedIDs) {
    sqlite3_stmt *lookup = NULL;
    NSMutableArray<NSString *> *junkIDs = [NSMutableArray array];
    if (sqlite3_prepare_v2(db,
        "SELECT id, url FROM tabs WHERE is_private = 0;", -1, &lookup, NULL) == SQLITE_OK) {
        while (sqlite3_step(lookup) == SQLITE_ROW) {
            NSString *identifier = CGStatementText(lookup, 0);
            NSString *url = CGStatementText(lookup, 1);
            if (identifier.length && ![protectedIDs containsObject:identifier] &&
                CGKnownAdRedirect(url)) [junkIDs addObject:identifier];
        }
    }
    if (lookup) sqlite3_finalize(lookup);
    if (!junkIDs.count) return;
    sqlite3_stmt *remove = NULL;
    if (sqlite3_prepare_v2(db, "DELETE FROM tabs WHERE id = ?;", -1,
                           &remove, NULL) == SQLITE_OK) {
        for (NSString *identifier in junkIDs) {
            sqlite3_reset(remove);
            sqlite3_clear_bindings(remove);
            sqlite3_bind_text(remove, 1, identifier.UTF8String, -1, SQLITE_TRANSIENT);
            sqlite3_step(remove);
        }
    }
    if (remove) sqlite3_finalize(remove);
}

void CGRepairRestoredTabIfNecessary(NSString *homepage) {
    NSURLComponents *home = [NSURLComponents componentsWithString:homepage];
    if (!home.host.length ||
        ![@[@"http", @"https"] containsObject:home.scheme.lowercaseString]) return;

    NSURL *support = [[NSFileManager defaultManager]
        URLsForDirectory:NSApplicationSupportDirectory
               inDomains:NSUserDomainMask].firstObject;
    NSString *path = [[support URLByAppendingPathComponent:
                      @"AppData/TabManagement/TabManagement"] path];
    if (!path || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return;

    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(path.UTF8String, &db,
              SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, NULL);
    if (rc != SQLITE_OK) { if (db) sqlite3_close(db); return; }
    sqlite3_busy_timeout(db, 800);

    NSMutableSet<NSString *> *protectedIDs = [NSMutableSet set];
    NSMutableSet<NSString *> *repairIDs = [NSMutableSet set];
    CGCollectTabsFromQuery(
        db,
        "SELECT t.id, t.url FROM tab_state s "
        "JOIN tabs t ON t.id = s.selected_regular_tab_id "
        "WHERE s.id = 1 AND s.selected_tab_mode = 'regular' LIMIT 1;",
        protectedIDs, repairIDs);
    // Reynard 0.23.1+ also tracks selected tabs per window in `windows`.
    CGCollectTabsFromQuery(
        db,
        "SELECT t.id, t.url FROM windows w "
        "JOIN tabs t ON t.id = w.selected_regular_tab_id "
        "WHERE w.selected_tab_mode = 'regular';",
        protectedIDs, repairIDs);

    if (sqlite3_exec(db, "BEGIN IMMEDIATE;", NULL, NULL, NULL) == SQLITE_OK) {
        // A bad last tab must not replace all healthy tabs or erase a login.
        if (repairIDs.count) {
            sqlite3_stmt *update = NULL;
            if (sqlite3_prepare_v2(db,
                "UPDATE tabs SET url = ?, title = ?, tab_session_state = NULL "
                "WHERE id = ? AND is_private = 0;", -1, &update, NULL) == SQLITE_OK) {
                for (NSString *identifier in repairIDs) {
                    sqlite3_reset(update);
                    sqlite3_clear_bindings(update);
                    sqlite3_bind_text(update, 1, homepage.UTF8String, -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(update, 2, home.host.UTF8String, -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(update, 3, identifier.UTF8String, -1, SQLITE_TRANSIENT);
                    sqlite3_step(update);
                }
            }
            if (update) sqlite3_finalize(update);
        }
        CGDeleteKnownAdTabs(db, protectedIDs);
        sqlite3_exec(db, "COMMIT;", NULL, NULL, NULL);
    }
    sqlite3_close(db);
}
