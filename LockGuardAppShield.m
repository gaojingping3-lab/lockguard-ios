#import "LockGuardAppShield.h"
#import "LockGuardConfig.h"
#import <LocalAuthentication/LocalAuthentication.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

@interface LockGuardShieldWindow : UIWindow
@end

@implementation LockGuardShieldWindow
- (BOOL)_canShowWhileLocked {
    return NO;
}
@end

@interface LockGuardAppShield ()
@property (nonatomic, assign, readwrite) BOOL isGuardActive;
@property (nonatomic, assign) BOOL isShieldVisible;
@property (nonatomic, assign) BOOL isTestPreview;
@property (nonatomic, assign) BOOL isAuthenticating;
@property (nonatomic, copy) NSString *blockedBundleID;
@property (nonatomic, copy) NSString *blockedAppName;
@property (nonatomic, copy) NSString *lastDismissedBundleID;
@property (nonatomic, assign) CFTimeInterval lastDismissedTime;

@property (nonatomic, strong) id layoutMonitor;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) LockGuardShieldWindow *shieldWindow;
@property (nonatomic, strong) UILabel *statusLabel;
@end

@implementation LockGuardAppShield

+ (instancetype)sharedShield {
    static LockGuardAppShield *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

#pragma mark - App Lookup & Home Navigation (Hook-Free, SpringBoard-Safe)

- (NSString *)displayNameForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) {
        return @"该应用";
    }
    @try {
        Class proxyCls = objc_getClass("LSApplicationProxy");
        SEL proxySel = NSSelectorFromString(@"applicationProxyForIdentifier:");
        if (proxyCls && [proxyCls respondsToSelector:proxySel]) {
            id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyCls, proxySel, bundleID);
            SEL nameSel = NSSelectorFromString(@"localizedName");
            if (proxy && [proxy respondsToSelector:nameSel]) {
                NSString *name = ((id (*)(id, SEL))objc_msgSend)(proxy, nameSel);
                if ([name isKindOfClass:[NSString class]] && name.length > 0) {
                    return name;
                }
            }
        }
    } @catch (NSException *exception) {
    }

    @try {
        Class ctrlCls = objc_getClass("SBApplicationController");
        SEL sharedSel = NSSelectorFromString(@"sharedInstanceIfExists");
        if (ctrlCls && [ctrlCls respondsToSelector:sharedSel]) {
            id ctrl = ((id (*)(id, SEL))objc_msgSend)(ctrlCls, sharedSel);
            SEL appSel = NSSelectorFromString(@"applicationWithBundleIdentifier:");
            if (ctrl && [ctrl respondsToSelector:appSel]) {
                id app = ((id (*)(id, SEL, id))objc_msgSend)(ctrl, appSel, bundleID);
                SEL dispSel = NSSelectorFromString(@"displayName");
                if (app && [app respondsToSelector:dispSel]) {
                    NSString *name = ((id (*)(id, SEL))objc_msgSend)(app, dispSel);
                    if ([name isKindOfClass:[NSString class]] && name.length > 0) {
                        return name;
                    }
                }
            }
        }
    } @catch (NSException *exception) {
    }

    return bundleID;
}

- (NSString *)queryFrontmostBundleID {
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        SEL frontSel = NSSelectorFromString(@"_accessibilityFrontMostApplication");
        if (app && [app respondsToSelector:frontSel]) {
            id sbApp = ((id (*)(id, SEL))objc_msgSend)(app, frontSel);
            if (sbApp) {
                SEL bidSel = NSSelectorFromString(@"bundleIdentifier");
                if ([sbApp respondsToSelector:bidSel]) {
                    NSString *bid = ((id (*)(id, SEL))objc_msgSend)(sbApp, bidSel);
                    if ([bid isKindOfClass:[NSString class]] && bid.length > 0) {
                        return bid;
                    }
                }
            }
        }
    } @catch (NSException *exception) {
    }
    return nil;
}

- (void)returnToHomeScreenSafely {
    @try {
        Class uiCtrlCls = objc_getClass("SBUIController");
        SEL sharedSel = NSSelectorFromString(@"sharedInstanceIfExists");
        if (uiCtrlCls && [uiCtrlCls respondsToSelector:sharedSel]) {
            id ctrl = ((id (*)(id, SEL))objc_msgSend)(uiCtrlCls, sharedSel);
            if (ctrl) {
                SEL homePressSel = NSSelectorFromString(@"handleHomeButtonSinglePressUp");
                SEL clickedMenuSel = NSSelectorFromString(@"clickedMenuButton");
                if ([ctrl respondsToSelector:homePressSel]) {
                    ((void (*)(id, SEL))objc_msgSend)(ctrl, homePressSel);
                    return;
                }
                if ([ctrl respondsToSelector:clickedMenuSel]) {
                    ((void (*)(id, SEL))objc_msgSend)(ctrl, clickedMenuSel);
                    return;
                }
            }
        }
    } @catch (NSException *exception) {
    }
}

#pragma mark - Lifecycle

- (void)activateSuspiciousSessionGuard {
    dispatch_async(dispatch_get_main_queue(), ^{
        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        if (!cfg.enabled || !cfg.appShieldEnabled || cfg.protectedAppBundleIDs.count == 0) {
            return;
        }
        if (self.isGuardActive) {
            return;
        }
        self.isGuardActive = YES;
        [self startForegroundMonitoring];
        NSString *currentBid = [self queryFrontmostBundleID];
        if (currentBid.length > 0) {
            [self evaluateForegroundBundleID:currentBid];
        }
    });
}

- (void)deactivateGuard {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isGuardActive = NO;
        [self stopForegroundMonitoring];
        if (!self.isTestPreview) {
            [self dismissShieldWindow];
        }
    });
}

- (void)handleDeviceLocked {
    dispatch_async(dispatch_get_main_queue(), ^{
        // Dismiss overlay on lock; keep isGuardActive armed until genuine Face ID unlock!
        [self dismissShieldWindow];
    });
}

- (void)startForegroundMonitoring {
    [self stopForegroundMonitoring];

    @try {
        Class cfgCls = objc_getClass("FBSDisplayLayoutMonitorConfiguration");
        Class monCls = objc_getClass("FBSDisplayLayoutMonitor");
        if (cfgCls && monCls) {
            SEL defCfgSel = NSSelectorFromString(@"configurationForDefaultMainDisplayMonitor");
            SEL monWithCfgSel = NSSelectorFromString(@"monitorWithConfiguration:");
            SEL setHandlerSel = NSSelectorFromString(@"setTransitionHandler:");
            if ([cfgCls respondsToSelector:defCfgSel] && [monCls respondsToSelector:monWithCfgSel]) {
                id cfg = ((id (*)(id, SEL))objc_msgSend)(cfgCls, defCfgSel);
                if (cfg && [cfg respondsToSelector:setHandlerSel]) {
                    __weak typeof(self) weakSelf = self;
                    void (^handler)(id, id, id) = ^(id monitor, id layout, id context) {
                        if (!layout) return;
                        NSString *foundBundleID = nil;
                        @try {
                            SEL elementsSel = NSSelectorFromString(@"elements");
                            if ([layout respondsToSelector:elementsSel]) {
                                NSArray *elements = ((id (*)(id, SEL))objc_msgSend)(layout, elementsSel);
                                if ([elements isKindOfClass:[NSArray class]]) {
                                    SEL isAppSel = NSSelectorFromString(@"isUIApplicationElement");
                                    SEL bidSel = NSSelectorFromString(@"bundleIdentifier");
                                    for (id el in elements) {
                                        BOOL isUIApp = NO;
                                        if ([el respondsToSelector:isAppSel]) {
                                            isUIApp = ((BOOL (*)(id, SEL))objc_msgSend)(el, isAppSel);
                                        }
                                        if (isUIApp && [el respondsToSelector:bidSel]) {
                                            NSString *bid = ((id (*)(id, SEL))objc_msgSend)(el, bidSel);
                                            if ([bid isKindOfClass:[NSString class]] && bid.length > 0 &&
                                                ![bid isEqualToString:@"com.apple.springboard"]) {
                                                foundBundleID = bid;
                                            }
                                        }
                                    }
                                }
                            }
                        } @catch (NSException *exception) {
                        }
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [weakSelf evaluateForegroundBundleID:foundBundleID];
                        });
                    };
                    ((void (*)(id, SEL, id))objc_msgSend)(cfg, setHandlerSel, handler);
                    self.layoutMonitor = ((id (*)(id, SEL, id))objc_msgSend)(monCls, monWithCfgSel, cfg);
                }
            }
        }
    } @catch (NSException *exception) {
        self.layoutMonitor = nil;
    }

    // Fast 0.25s fallback poll active ONLY while suspicious guard is armed
    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                     repeats:YES
                                                       block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.isGuardActive) {
            [timer invalidate];
            return;
        }
        NSString *bid = [strongSelf queryFrontmostBundleID];
        [strongSelf evaluateForegroundBundleID:bid];
    }];
}

- (void)stopForegroundMonitoring {
    [self.pollTimer invalidate];
    self.pollTimer = nil;

    if (self.layoutMonitor) {
        @try {
            SEL invSel = NSSelectorFromString(@"invalidate");
            if ([self.layoutMonitor respondsToSelector:invSel]) {
                ((void (*)(id, SEL))objc_msgSend)(self.layoutMonitor, invSel);
            }
        } @catch (NSException *exception) {
        }
        self.layoutMonitor = nil;
    }
}

- (void)evaluateForegroundBundleID:(NSString *)bundleID {
    if (!self.isGuardActive) {
        return;
    }
    if (bundleID.length == 0 || [bundleID isEqualToString:@"com.apple.springboard"]) {
        if (self.isShieldVisible && !self.isTestPreview) {
            [self dismissShieldWindow];
        }
        return;
    }

    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    if (!cfg.enabled || !cfg.appShieldEnabled) {
        return;
    }
    if (![cfg.protectedAppBundleIDs containsObject:bundleID]) {
        if (self.isShieldVisible && !self.isTestPreview) {
            [self dismissShieldWindow];
        }
        return;
    }

    // Brief cooldown right after user tapped "返回桌面" / "好" so Home animation completes cleanly
    if (self.lastDismissedBundleID && [self.lastDismissedBundleID isEqualToString:bundleID] &&
        (CACurrentMediaTime() - self.lastDismissedTime) < 0.9) {
        return;
    }

    if (self.isShieldVisible && [self.blockedBundleID isEqualToString:bundleID]) {
        return;
    }

    NSString *appName = [self displayNameForBundleID:bundleID];
    LockGuardAppendEventLog(@"高危应用拦截",
                            0,
                            [NSString stringWithFormat:@"已拦截「%@」(%@)",
                             appName,
                             cfg.appShieldMode == LockGuardAppShieldModeFakeCrash ? @"伪装报错" : @"纯面容锁"]);

    [self presentShieldForBundleID:bundleID
                           appName:appName
                              mode:cfg.appShieldMode
                     isTestPreview:NO];
}

#pragma mark - Test Preview

- (void)triggerTestShieldPreview {
    dispatch_async(dispatch_get_main_queue(), ^{
        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        [cfg reload];
        [self presentShieldForBundleID:@"com.example.preview"
                               appName:@"微信（测试预览）"
                                  mode:cfg.appShieldMode
                         isTestPreview:YES];
    });
}

#pragma mark - Full-Screen Overlay Presentation

- (UIWindowScene *)activeWindowScene {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (!fallback) fallback = ws;
            if (ws.activationState == UISceneActivationStateForegroundActive) {
                return ws;
            }
        }
    }
    return fallback;
}

- (void)presentShieldForBundleID:(NSString *)bundleID
                         appName:(NSString *)appName
                            mode:(LockGuardAppShieldMode)mode
                   isTestPreview:(BOOL)isTestPreview {
    [self dismissShieldWindow];

    self.isShieldVisible = YES;
    self.isTestPreview = isTestPreview;
    self.blockedBundleID = bundleID;
    self.blockedAppName = appName ?: @"该应用";

    UIWindowScene *scene = [self activeWindowScene];
    CGRect bounds = [UIScreen mainScreen].bounds;
    LockGuardShieldWindow *win = scene
        ? [[LockGuardShieldWindow alloc] initWithWindowScene:scene]
        : [[LockGuardShieldWindow alloc] initWithFrame:bounds];
    win.frame = bounds;
    win.windowLevel = UIWindowLevelAlert + 80.0;
    win.userInteractionEnabled = YES;

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.frame = bounds;
    win.rootViewController = vc;

    if (mode == LockGuardAppShieldModeFakeCrash) {
        [self buildFakeCrashUIInView:vc.view appName:self.blockedAppName];
    } else {
        [self buildFaceIDLockUIInView:vc.view appName:self.blockedAppName];
    }

    win.hidden = NO;
    self.shieldWindow = win;

    if (mode == LockGuardAppShieldModeFaceID) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self.isShieldVisible) {
                [self retryFaceIDTapped];
            }
        });
    }
}

- (void)buildFaceIDLockUIInView:(UIView *)root appName:(NSString *)appName {
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    blur.frame = root.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root addSubview:blur];

    CGFloat cardW = MIN(root.bounds.size.width - 48.0, 320.0);
    CGFloat cardH = 240.0;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((root.bounds.size.width - cardW) / 2.0,
                                                            (root.bounds.size.height - cardH) / 2.0,
                                                            cardW,
                                                            cardH)];
    card.backgroundColor = [UIColor colorWithWhite:0.14 alpha:0.94];
    card.layer.cornerRadius = 22.0;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    [blur.contentView addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 24, cardW - 40, 28)];
    title.text = @"隐私保护已触发";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    title.textAlignment = NSTextAlignmentCenter;
    [card addSubview:title];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(20, 58, cardW - 40, 48)];
    sub.text = [NSString stringWithFormat:@"打开「%@」需要验证本人面容 ID\n（禁止使用锁屏密码替代）", appName];
    sub.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
    sub.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular];
    sub.textAlignment = NSTextAlignmentCenter;
    sub.numberOfLines = 2;
    [card addSubview:sub];
    self.statusLabel = sub;

    UIButton *retryBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    retryBtn.frame = CGRectMake(24, 124, cardW - 48, 44);
    retryBtn.backgroundColor = [UIColor systemBlueColor];
    retryBtn.layer.cornerRadius = 12.0;
    [retryBtn setTitle:@"验证面容 ID 放行" forState:UIControlStateNormal];
    [retryBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    retryBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [retryBtn addTarget:self action:@selector(retryFaceIDTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:retryBtn];

    UIButton *homeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    homeBtn.frame = CGRectMake(24, 178, cardW - 48, 40);
    [homeBtn setTitle:(self.isTestPreview ? @"关闭测试预览" : @"返回桌面") forState:UIControlStateNormal];
    [homeBtn setTitleColor:[UIColor colorWithWhite:0.78 alpha:1.0] forState:UIControlStateNormal];
    homeBtn.titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    [homeBtn addTarget:self action:@selector(goHomeTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:homeBtn];
}

- (void)buildFakeCrashUIInView:(UIView *)root appName:(NSString *)appName {
    root.backgroundColor = [UIColor systemBackgroundColor];

    UIView *dim = [[UIView alloc] initWithFrame:root.bounds];
    dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root addSubview:dim];

    CGFloat cardW = 274.0;
    CGFloat cardH = 152.0;
    UIView *alertCard = [[UIView alloc] initWithFrame:CGRectMake((root.bounds.size.width - cardW) / 2.0,
                                                                 (root.bounds.size.height - cardH) / 2.0,
                                                                 cardW,
                                                                 cardH)];
    alertCard.backgroundColor = [UIColor secondarySystemBackgroundColor];
    alertCard.layer.cornerRadius = 14.0;
    alertCard.layer.masksToBounds = YES;
    [dim addSubview:alertCard];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 20, cardW - 32, 22)];
    title.text = [NSString stringWithFormat:@"「%@」暂不可用", appName];
    title.textColor = [UIColor labelColor];
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textAlignment = NSTextAlignmentCenter;
    [alertCard addSubview:title];

    UILabel *msg = [[UILabel alloc] initWithFrame:CGRectMake(16, 48, cardW - 32, 44)];
    msg.text = @"应用组件加载异常，请稍后再试或重新打开。";
    msg.textColor = [UIColor secondaryLabelColor];
    msg.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular];
    msg.textAlignment = NSTextAlignmentCenter;
    msg.numberOfLines = 2;
    [alertCard addSubview:msg];

    UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(0, cardH - 45.0, cardW, 0.5)];
    sep.backgroundColor = [UIColor separatorColor];
    [alertCard addSubview:sep];

    UIButton *okBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    okBtn.frame = CGRectMake(0, cardH - 44.5, cardW, 44.5);
    [okBtn setTitle:@"好" forState:UIControlStateNormal];
    okBtn.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    [okBtn addTarget:self action:@selector(goHomeTapped) forControlEvents:UIControlEventTouchUpInside];
    [alertCard addSubview:okBtn];
}

#pragma mark - Actions

- (void)retryFaceIDTapped {
    if (self.isAuthenticating || !self.isShieldVisible) {
        return;
    }
    self.isAuthenticating = YES;

    LAContext *ctx = [[LAContext alloc] init];
    ctx.localizedFallbackTitle = @"";

    NSError *err = nil;
    if (![ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&err]) {
        self.isAuthenticating = NO;
        self.statusLabel.text = @"当前无法调用面容 ID，请点击下方返回桌面";
        return;
    }

    NSString *reason = [NSString stringWithFormat:@"验证面容 ID 以继续使用「%@」", self.blockedAppName ?: @"该应用"];
    [ctx evaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
        localizedReason:reason
                  reply:^(BOOL success, NSError * _Nullable error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.isAuthenticating = NO;
            if (!self.isShieldVisible) {
                return;
            }
            if (success) {
                // Genuine owner verified! Release the guard cleanly.
                if (!self.isTestPreview) {
                    self.isGuardActive = NO;
                    [self stopForegroundMonitoring];
                }
                [self dismissShieldWindow];
            } else {
                self.statusLabel.text = @"面容验证未通过，禁止使用密码替代";
            }
        });
    }];
}

- (void)goHomeTapped {
    BOOL wasPreview = self.isTestPreview;
    self.lastDismissedBundleID = self.blockedBundleID;
    self.lastDismissedTime = CACurrentMediaTime();
    [self dismissShieldWindow];
    if (!wasPreview) {
        [self returnToHomeScreenSafely];
    }
}

- (void)dismissShieldWindow {
    self.isShieldVisible = NO;
    self.isTestPreview = NO;
    self.isAuthenticating = NO;
    self.blockedBundleID = nil;
    self.blockedAppName = nil;
    self.statusLabel = nil;
    if (self.shieldWindow) {
        self.shieldWindow.hidden = YES;
        self.shieldWindow.rootViewController = nil;
        self.shieldWindow = nil;
    }
}

@end
