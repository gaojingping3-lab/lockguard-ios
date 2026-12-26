#import "LockGuardAppAudit.h"
#import "LockGuardIncidentStore.h"
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

@interface LockGuardAppAudit ()
@property (nonatomic, assign, readwrite) BOOL isAuditing;
@property (nonatomic, copy) NSString *activeIncidentID;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *trailEntries;
@property (nonatomic, copy) NSString *currentBundleID;
@property (nonatomic, assign) CFTimeInterval currentEntryStartMediaTime;
@property (nonatomic, strong) id layoutMonitor;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) NSTimer *stopTimer;
@end

@implementation LockGuardAppAudit

+ (instancetype)sharedAudit {
    static LockGuardAppAudit *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (NSString *)formattedCurrentTime {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"HH:mm:ss";
    });
    return [fmt stringFromDate:[NSDate date]];
}

- (NSString *)displayNameForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) {
        return @"桌面";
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

- (NSString *)queryFrontmostBundleIDFromSpringBoard {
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

- (void)handleForegroundBundleID:(NSString *)bundleID {
    if (!self.isAuditing) {
        return;
    }
    NSString *normalized = (bundleID.length > 0 && ![bundleID isEqualToString:@"com.apple.springboard"])
        ? bundleID
        : @"";

    if ([normalized isEqualToString:(self.currentBundleID ?: @"")]) {
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    if (self.trailEntries.count > 0 && self.currentEntryStartMediaTime > 0) {
        NSInteger sec = (NSInteger)llround(MAX(1.0, now - self.currentEntryStartMediaTime));
        self.trailEntries.lastObject[@"durationSec"] = @(sec);
    }

    self.currentBundleID = normalized;
    self.currentEntryStartMediaTime = now;

    if (normalized.length > 0) {
        NSString *appName = [self displayNameForBundleID:normalized];
        NSMutableDictionary *entry = [@{
            @"bundleID": normalized,
            @"name": appName ?: normalized,
            @"time": [self formattedCurrentTime],
            @"durationSec": @(1),
        } mutableCopy];
        [self.trailEntries addObject:entry];
        [self persistCurrentTrailWithReason:@"追踪中"];
    }
}

- (void)persistCurrentTrailWithReason:(NSString *)endedReason {
    if (self.activeIncidentID.length == 0) {
        return;
    }
    NSMutableArray<NSDictionary *> *snapshot = [NSMutableArray arrayWithCapacity:self.trailEntries.count];
    for (NSMutableDictionary *item in self.trailEntries) {
        [snapshot addObject:[item copy]];
    }
    [[LockGuardIncidentStore sharedStore] updateIncidentID:self.activeIncidentID
                                                  appTrail:snapshot
                                               endedReason:endedReason];
}

- (void)startDisplayLayoutMonitor {
    @try {
        Class cfgCls = objc_getClass("FBSDisplayLayoutMonitorConfiguration");
        Class monCls = objc_getClass("FBSDisplayLayoutMonitor");
        if (!cfgCls || !monCls) {
            return;
        }
        SEL defCfgSel = NSSelectorFromString(@"configurationForDefaultMainDisplayMonitor");
        SEL monWithCfgSel = NSSelectorFromString(@"monitorWithConfiguration:");
        SEL setHandlerSel = NSSelectorFromString(@"setTransitionHandler:");
        if (![cfgCls respondsToSelector:defCfgSel] || ![monCls respondsToSelector:monWithCfgSel]) {
            return;
        }
        id cfg = ((id (*)(id, SEL))objc_msgSend)(cfgCls, defCfgSel);
        if (!cfg || ![cfg respondsToSelector:setHandlerSel]) {
            return;
        }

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
                [weakSelf handleForegroundBundleID:foundBundleID];
            });
        };

        ((void (*)(id, SEL, id))objc_msgSend)(cfg, setHandlerSel, handler);
        self.layoutMonitor = ((id (*)(id, SEL, id))objc_msgSend)(monCls, monWithCfgSel, cfg);
    } @catch (NSException *exception) {
        self.layoutMonitor = nil;
    }
}

- (void)startAuditForIncidentID:(NSString *)incidentID durationSec:(NSInteger)durationSec {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isAuditing) {
            [self stopAuditOnMainWithReason:@"新会话接管"];
        }
        if (incidentID.length == 0 || durationSec <= 0) {
            if (incidentID.length > 0) {
                [[LockGuardIncidentStore sharedStore] updateIncidentID:incidentID
                                                              appTrail:@[]
                                                           endedReason:@"已关闭软件追踪"];
            }
            return;
        }

        NSInteger clamped = MAX(15, MIN(300, durationSec));
        self.isAuditing = YES;
        self.activeIncidentID = incidentID;
        self.trailEntries = [NSMutableArray array];
        self.currentBundleID = @"";
        self.currentEntryStartMediaTime = CACurrentMediaTime();

        [self startDisplayLayoutMonitor];

        // Lightweight 1.0s fallback poller (active only during audit window)
        __weak typeof(self) weakSelf = self;
        self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                         repeats:YES
                                                           block:^(NSTimer * _Nonnull timer) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isAuditing) {
                return;
            }
            NSString *bid = [strongSelf queryFrontmostBundleIDFromSpringBoard];
            if (bid.length > 0) {
                [strongSelf handleForegroundBundleID:bid];
            }
        }];

        self.stopTimer = [NSTimer scheduledTimerWithTimeInterval:(NSTimeInterval)clamped
                                                         repeats:NO
                                                           block:^(NSTimer * _Nonnull timer) {
            [weakSelf stopAuditOnMainWithReason:[NSString stringWithFormat:@"已追踪满 %ld 秒", (long)clamped]];
        }];

        // Sample immediately
        NSString *initialBid = [self queryFrontmostBundleIDFromSpringBoard];
        if (initialBid.length > 0) {
            [self handleForegroundBundleID:initialBid];
        }
    });
}

- (void)stopAuditOnMainWithReason:(NSString *)endedReason {
    if (!self.isAuditing) {
        return;
    }
    self.isAuditing = NO;

    [self.pollTimer invalidate];
    self.pollTimer = nil;
    [self.stopTimer invalidate];
    self.stopTimer = nil;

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

    CFTimeInterval now = CACurrentMediaTime();
    if (self.trailEntries.count > 0 && self.currentEntryStartMediaTime > 0) {
        NSInteger sec = (NSInteger)llround(MAX(1.0, now - self.currentEntryStartMediaTime));
        self.trailEntries.lastObject[@"durationSec"] = @(sec);
    }

    [self persistCurrentTrailWithReason:(endedReason.length > 0 ? endedReason : @"追踪结束")];

    self.activeIncidentID = nil;
    self.currentBundleID = nil;
    self.currentEntryStartMediaTime = 0;
}

- (void)stopAuditWithReason:(NSString *)endedReason {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self stopAuditOnMainWithReason:endedReason];
    });
}

@end
