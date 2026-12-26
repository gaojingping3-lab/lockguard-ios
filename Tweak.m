#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <notify.h>
#import <objc/message.h>
#import <objc/runtime.h>

#import "LockGuardAlarm.h"
#import "LockGuardCapture.h"
#import "LockGuardConfig.h"
#import "LockGuardDaemonHook.h"
#import "LockGuardMonitor.h"

#pragma mark - Face ID / Biometric Event Hook

static void (*OrigNotifyObserversOfEvent)(id self, SEL _cmd, NSUInteger event);
static void HookedNotifyObserversOfEvent(id self, SEL _cmd, NSUInteger event) {
    if (OrigNotifyObserversOfEvent) {
        OrigNotifyObserversOfEvent(self, _cmd, event);
    }
    // SBUIBiometricEvent: 3 = Match, 9 = MatchFailed, 10 = NoMatch (Face ID), 11 = BioUnlockLockout
    if (event == 9 || event == 10 || event == 11) {
        [[LockGuardMonitor sharedMonitor] handleFaceIDFailure];
    } else if (event == 3) {
        [[LockGuardMonitor sharedMonitor] handleFaceIDSuccess];
    }
}

static void (*OrigCoverSheetBiometricEvent)(id self, SEL _cmd, NSUInteger event);
static void HookedCoverSheetBiometricEvent(id self, SEL _cmd, NSUInteger event) {
    if (OrigCoverSheetBiometricEvent) {
        OrigCoverSheetBiometricEvent(self, _cmd, event);
    }
    if (event == 9 || event == 10 || event == 11) {
        [[LockGuardMonitor sharedMonitor] handleFaceIDFailure];
    } else if (event == 3) {
        [[LockGuardMonitor sharedMonitor] handleFaceIDSuccess];
    }
}

#pragma mark - Passcode Failure & Unlock Method Distinction Hook

static long long (*OrigEvaluateAuthAttempt)(id self, SEL _cmd, id attempt, NSError * __autoreleasing *outError);
static long long HookedEvaluateAuthAttempt(id self, SEL _cmd, id attempt, NSError * __autoreleasing *outError) {
    long long ret = OrigEvaluateAuthAttempt ? OrigEvaluateAuthAttempt(self, _cmd, attempt, outError) : 0;
    // SBFAuthenticationResult: 0 = Invalid, 1 = Failed (wrong passcode), 2 = Authenticated
    BOOL isBiometricAttempt = NO;
    BOOL isPasscodeAttempt = NO;
    SEL typeSel = NSSelectorFromString(@"type");
    if (attempt && [attempt respondsToSelector:typeSel]) {
        NSUInteger reqType = ((NSUInteger (*)(id, SEL))objc_msgSend)(attempt, typeSel);
        // SBFAuthenticationRequestType: 1 = Passcode, 2 = Biometric
        if (reqType == 2) {
            isBiometricAttempt = YES;
        } else if (reqType == 1) {
            isPasscodeAttempt = YES;
        }
    }

    if (ret == 1) {
        if (!isBiometricAttempt) {
            [[LockGuardMonitor sharedMonitor] handlePasscodeFailure];
        }
    } else if (ret == 2) {
        if (isBiometricAttempt) {
            [[LockGuardMonitor sharedMonitor] handleFaceIDSuccess];
        } else if (isPasscodeAttempt) {
            [[LockGuardMonitor sharedMonitor] handlePasscodeUnlockSuccess];
        }
    }
    return ret;
}

static void (*OrigHandleFailedAuth)(id self, SEL _cmd, id request);
static void HookedHandleFailedAuth(id self, SEL _cmd, id request) {
    if (OrigHandleFailedAuth) {
        OrigHandleFailedAuth(self, _cmd, request);
    }
    [[LockGuardMonitor sharedMonitor] handlePasscodeFailure];
}

#pragma mark - Fast-Path Unlock Hook (exact BOOL return type)

static BOOL (*OrigFinishUIUnlock)(id self, SEL _cmd, int source, id options);
static BOOL HookedFinishUIUnlock(id self, SEL _cmd, int source, id options) {
    BOOL result = OrigFinishUIUnlock ? OrigFinishUIUnlock(self, _cmd, source, options) : NO;
    if (result) {
        [[LockGuardMonitor sharedMonitor] handleDeviceUnlocked];
    }
    return result;
}

#pragma mark - Defensive Green Dot Suppression (Active ONLY During LockGuard Capture)

static NSHashTable *sTrackedIndicatorVCs = nil;

static BOOL LockGuardShouldSuppressGreenDot(void) {
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    return (cfg.enabled && cfg.hideGreenDotDuringCapture && [LockGuardCapture sharedCapture].isCapturing);
}

static void LockGuardApplyIndicatorHiddenState(UIViewController *vc, BOOL hidden) {
    if (!vc || ![vc isKindOfClass:[UIViewController class]]) {
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (vc.isViewLoaded) {
                vc.view.hidden = hidden;
                vc.view.alpha = hidden ? 0.0 : 1.0;
            }
        });
        return;
    }
    if (vc.isViewLoaded) {
        vc.view.hidden = hidden;
        vc.view.alpha = hidden ? 0.0 : 1.0;
    }
}

static void LockGuardTrackIndicatorVC(id vc) {
    if (!vc || ![vc isKindOfClass:[UIViewController class]]) {
        return;
    }
    if (!sTrackedIndicatorVCs) {
        sTrackedIndicatorVCs = [NSHashTable weakObjectsHashTable];
    }
    [sTrackedIndicatorVCs addObject:vc];
}

static void LockGuardRefreshAllTrackedIndicators(BOOL suppress) {
    if (!sTrackedIndicatorVCs) {
        return;
    }
    for (id obj in [sTrackedIndicatorVCs allObjects]) {
        LockGuardApplyIndicatorHiddenState((UIViewController *)obj, suppress);
    }
}

static void (*OrigUpdateIndicatorVisibility)(id self, SEL _cmd, BOOL visible);
static void HookedUpdateIndicatorVisibility(id self, SEL _cmd, BOOL visible) {
    LockGuardTrackIndicatorVC(self);
    BOOL suppress = LockGuardShouldSuppressGreenDot();
    if (OrigUpdateIndicatorVisibility) {
        OrigUpdateIndicatorVisibility(self, _cmd, suppress ? NO : visible);
    }
    LockGuardApplyIndicatorHiddenState((UIViewController *)self, suppress);
}

static void (*OrigUpdateIndicatorVisibilitySkipFade)(id self, SEL _cmd, BOOL visible, BOOL skipFade);
static void HookedUpdateIndicatorVisibilitySkipFade(id self, SEL _cmd, BOOL visible, BOOL skipFade) {
    LockGuardTrackIndicatorVC(self);
    BOOL suppress = LockGuardShouldSuppressGreenDot();
    if (OrigUpdateIndicatorVisibilitySkipFade) {
        OrigUpdateIndicatorVisibilitySkipFade(self, _cmd, suppress ? NO : visible, skipFade);
    }
    LockGuardApplyIndicatorHiddenState((UIViewController *)self, suppress);
}

static void (*OrigUpdateIndicatorFastFade)(id self, SEL _cmd, BOOL visible);
static void HookedUpdateIndicatorFastFade(id self, SEL _cmd, BOOL visible) {
    LockGuardTrackIndicatorVC(self);
    BOOL suppress = LockGuardShouldSuppressGreenDot();
    if (OrigUpdateIndicatorFastFade) {
        OrigUpdateIndicatorFastFade(self, _cmd, suppress ? NO : visible);
    }
    LockGuardApplyIndicatorHiddenState((UIViewController *)self, suppress);
}

static void (*OrigManagerSetIndicatorVisible)(id self, SEL _cmd, BOOL visible, NSUInteger location);
static void HookedManagerSetIndicatorVisible(id self, SEL _cmd, BOOL visible, NSUInteger location) {
    BOOL suppress = LockGuardShouldSuppressGreenDot();
    if (OrigManagerSetIndicatorVisible) {
        OrigManagerSetIndicatorVisible(self, _cmd, suppress ? NO : visible, location);
    }
}

static void InstallGreenDotSuppressionHooks(void) {
    Class vcCls = objc_getClass("SBRecordingIndicatorViewController");
    if (vcCls) {
        Method m1 = class_getInstanceMethod(vcCls, NSSelectorFromString(@"updateIndicatorVisibility:"));
        if (m1) {
            OrigUpdateIndicatorVisibility = (void (*)(id, SEL, BOOL))method_setImplementation(
                m1, (IMP)HookedUpdateIndicatorVisibility
            );
        }
        Method m2 = class_getInstanceMethod(vcCls, NSSelectorFromString(@"updateIndicatorVisibility:skipFadeOutAnimation:"));
        if (m2) {
            OrigUpdateIndicatorVisibilitySkipFade = (void (*)(id, SEL, BOOL, BOOL))method_setImplementation(
                m2, (IMP)HookedUpdateIndicatorVisibilitySkipFade
            );
        }
        Method m3 = class_getInstanceMethod(vcCls, NSSelectorFromString(@"updateIndicatorVisibilityWithFastFadeAnimation:"));
        if (m3) {
            OrigUpdateIndicatorFastFade = (void (*)(id, SEL, BOOL))method_setImplementation(
                m3, (IMP)HookedUpdateIndicatorFastFade
            );
        }
    }

    Class mgrCls = objc_getClass("SBRecordingIndicatorManager");
    if (mgrCls) {
        Method mm = class_getInstanceMethod(mgrCls, NSSelectorFromString(@"setIndicatorVisible:atLocation:"));
        if (mm) {
            OrigManagerSetIndicatorVisible = (void (*)(id, SEL, BOOL, NSUInteger))method_setImplementation(
                mm, (IMP)HookedManagerSetIndicatorVisible
            );
        }
    }

    [[NSNotificationCenter defaultCenter] addObserverForName:kLockGuardCaptureActiveChangedNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        BOOL active = [note.userInfo[@"active"] boolValue];
        BOOL suppress = (active && [LockGuardConfig sharedConfig].enabled && [LockGuardConfig sharedConfig].hideGreenDotDuringCapture);
        LockGuardRefreshAllTrackedIndicators(suppress);
    }];
}

#pragma mark - Anti-Theft Control Center & Power-Down Protection While Armed

static void (*OrigCCPresent)(id self, SEL _cmd, BOOL animated, void (^completion)(void));
static void HookedCCPresent(id self, SEL _cmd, BOOL animated, void (^completion)(void)) {
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    LockGuardMonitor *mon = [LockGuardMonitor sharedMonitor];
    if (cfg.enabled && cfg.blockCCWhileArmed && mon.isArmed && mon.isDeviceLocked) {
        if (completion) {
            completion();
        }
        return;
    }
    if (OrigCCPresent) {
        OrigCCPresent(self, _cmd, animated, completion);
    }
}

static void (*OrigPowerDownAppear)(id self, SEL _cmd, BOOL animated);
static void HookedPowerDownAppear(id self, SEL _cmd, BOOL animated) {
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    LockGuardMonitor *mon = [LockGuardMonitor sharedMonitor];
    if (cfg.enabled && cfg.blockPowerDownWhileArmed && mon.isArmed && mon.isDeviceLocked) {
        [mon handlePowerDownAttempt];
    }
    if (OrigPowerDownAppear) {
        OrigPowerDownAppear(self, _cmd, animated);
    }
}

#pragma mark - Volume-Down Lock During Alarm & Optional 3x Arming Shortcut

static void (*OrigVolumeDecreaseDown)(id self, SEL _cmd, id modifiers);
static CFTimeInterval sLastVolDownTimes[3] = {0, 0, 0};
static int sVolDownCursor = 0;

static void HookedVolumeDecreaseDown(id self, SEL _cmd, id modifiers) {
    if ([LockGuardAlarm sharedAlarm].isAlarming) {
        return;
    }

    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    if (cfg.enabled && cfg.volumeShortcutArm && [LockGuardMonitor sharedMonitor].isDeviceLocked) {
        CFTimeInterval now = CACurrentMediaTime();
        sLastVolDownTimes[sVolDownCursor % 3] = now;
        sVolDownCursor++;
        if (sVolDownCursor >= 3) {
            CFTimeInterval oldest = sLastVolDownTimes[(sVolDownCursor - 3) % 3];
            if (oldest > 0 && (now - oldest) <= 1.1) {
                sVolDownCursor = 0;
                sLastVolDownTimes[0] = sLastVolDownTimes[1] = sLastVolDownTimes[2] = 0;
                [[LockGuardMonitor sharedMonitor] toggleManualArm];
                return;
            }
        }
    }

    if (OrigVolumeDecreaseDown) {
        OrigVolumeDecreaseDown(self, _cmd, modifiers);
    }
}

#pragma mark - Darwin Notification Bridge & Official Lockstate Observer

static int sLockStateToken = 0;

static void LockGuardDarwinCallback(CFNotificationCenterRef center,
                                    void *observer,
                                    CFStringRef name,
                                    const void *object,
                                    CFDictionaryRef userInfo) {
    NSString *notif = (__bridge NSString *)name;
    if ([notif isEqualToString:kLockGuardPrefsChangedNotification]) {
        [[LockGuardMonitor sharedMonitor] syncWithPreferences];
    } else if ([notif isEqualToString:kLockGuardCmdTestCaptureNotification]) {
        [[LockGuardMonitor sharedMonitor] triggerTestCapture];
    } else if ([notif isEqualToString:kLockGuardCmdTestVideoNotification]) {
        [[LockGuardMonitor sharedMonitor] triggerTestVideo];
    } else if ([notif isEqualToString:kLockGuardCmdTestAlarmNotification]) {
        [[LockGuardMonitor sharedMonitor] triggerTestAlarm];
    } else if ([notif isEqualToString:kLockGuardCmdToggleArmNotification]) {
        [[LockGuardMonitor sharedMonitor] toggleManualArm];
    } else if ([notif isEqualToString:kLockGuardCmdFlushPendingNotification]) {
        [[LockGuardCapture sharedCapture] flushPendingPhotosIfNeeded];
    }
}

static void InstallSpringBoardHooks(void) {
    // 1. Face ID / Biometric event hook
    BOOL bioHooked = NO;
    Class bioResCls = objc_getClass("SBUIBiometricResource");
    if (bioResCls) {
        Method m = class_getInstanceMethod(bioResCls, NSSelectorFromString(@"_notifyObserversOfEvent:"));
        if (m) {
            OrigNotifyObserversOfEvent = (void (*)(id, SEL, NSUInteger))method_setImplementation(
                m, (IMP)HookedNotifyObserversOfEvent
            );
            bioHooked = YES;
        }
    }
    if (!bioHooked) {
        Class csCls = objc_getClass("CSCoverSheetViewController");
        if (!csCls) {
            csCls = objc_getClass("SBDashBoardBiometricUnlockController");
        }
        if (csCls) {
            Method m = class_getInstanceMethod(csCls, NSSelectorFromString(@"handleBiometricEvent:"));
            if (m) {
                OrigCoverSheetBiometricEvent = (void (*)(id, SEL, NSUInteger))method_setImplementation(
                    m, (IMP)HookedCoverSheetBiometricEvent
                );
            }
        }
    }

    // 2. Passcode failure & unlock-type hook
    Class authCls = objc_getClass("SBFUserAuthenticationController");
    if (authCls) {
        Method evalM = class_getInstanceMethod(authCls, NSSelectorFromString(@"_evaluateAuthenticationAttempt:outError:"));
        if (evalM) {
            OrigEvaluateAuthAttempt = (long long (*)(id, SEL, id, NSError * __autoreleasing *))method_setImplementation(
                evalM, (IMP)HookedEvaluateAuthAttempt
            );
        } else {
            Method failM = class_getInstanceMethod(authCls, NSSelectorFromString(@"_handleFailedAuthentication:"));
            if (failM) {
                OrigHandleFailedAuth = (void (*)(id, SEL, id))method_setImplementation(
                    failM, (IMP)HookedHandleFailedAuth
                );
            }
        }
    }

    // 3. Primary lock/unlock tracking via system Darwin notification com.apple.springboard.lockstate
    notify_register_dispatch("com.apple.springboard.lockstate",
                             &sLockStateToken,
                             dispatch_get_main_queue(),
                             ^(int token) {
        uint64_t state = 0;
        notify_get_state(token, &state);
        if (state == 0) {
            [[LockGuardMonitor sharedMonitor] handleDeviceUnlocked];
        } else {
            [[LockGuardMonitor sharedMonitor] handleDeviceLocked];
        }
    });
    if (sLockStateToken != 0) {
        uint64_t initState = 0;
        if (notify_get_state(sLockStateToken, &initState) == NOTIFY_STATUS_OK && initState != 0) {
            [[LockGuardMonitor sharedMonitor] handleDeviceLocked];
        }
    }

    // Secondary fast-path unlock hook
    Class lockMgrCls = objc_getClass("SBLockScreenManager");
    if (lockMgrCls) {
        Method unlockM = class_getInstanceMethod(lockMgrCls, NSSelectorFromString(@"_finishUIUnlockFromSource:withOptions:"));
        if (unlockM) {
            OrigFinishUIUnlock = (BOOL (*)(id, SEL, int, id))method_setImplementation(
                unlockM, (IMP)HookedFinishUIUnlock
            );
        }
    }

    // 4. Control Center blocker while armed & locked
    Class ccCls = objc_getClass("SBControlCenterController");
    if (ccCls) {
        Method ccM = class_getInstanceMethod(ccCls, NSSelectorFromString(@"presentAnimated:completion:"));
        if (ccM) {
            OrigCCPresent = (void (*)(id, SEL, BOOL, void (^)(void)))method_setImplementation(
                ccM, (IMP)HookedCCPresent
            );
        }
    }

    // 5. Power-down attempt detector while armed & locked
    Class pdCls = objc_getClass("SBPowerDownViewController");
    if (pdCls) {
        Method pdM = class_getInstanceMethod(pdCls, NSSelectorFromString(@"viewDidAppear:"));
        if (pdM) {
            OrigPowerDownAppear = (void (*)(id, SEL, BOOL))method_setImplementation(
                pdM, (IMP)HookedPowerDownAppear
            );
        }
    }

    // 6. Volume-down lock during alarm + optional 3x arming shortcut
    Class volCls = objc_getClass("SBVolumeHardwareButtonActions");
    if (volCls) {
        Method volM = class_getInstanceMethod(volCls, NSSelectorFromString(@"volumeDecreasePressDownWithModifiers:"));
        if (volM) {
            OrigVolumeDecreaseDown = (void (*)(id, SEL, id))method_setImplementation(
                volM, (IMP)HookedVolumeDecreaseDown
            );
        }
    }

    // 7. Defensive green-dot suppression while LockGuard is capturing
    InstallGreenDotSuppressionHooks();

    // 8. Register Darwin notifications
    CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
    NSArray<NSString *> *notifs = @[
        kLockGuardPrefsChangedNotification,
        kLockGuardCmdTestCaptureNotification,
        kLockGuardCmdTestVideoNotification,
        kLockGuardCmdTestAlarmNotification,
        kLockGuardCmdToggleArmNotification,
        kLockGuardCmdFlushPendingNotification,
    ];
    for (NSString *n in notifs) {
        CFNotificationCenterAddObserver(darwin,
                                        NULL,
                                        LockGuardDarwinCallback,
                                        (__bridge CFStringRef)n,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }

    [[LockGuardMonitor sharedMonitor] syncWithPreferences];
}

__attribute__((constructor))
static void LockGuardInit(void) {
    @autoreleasepool {
        NSString *procName = [NSProcessInfo processInfo].processName;
        if ([procName isEqualToString:@"mediaserverd"] || [procName isEqualToString:@"cameracaptured"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                [[LockGuardDaemonHook sharedHook] install];
            });
            return;
        }
        if ([procName isEqualToString:@"SpringBoard"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                InstallSpringBoardHooks();
            });
        }
    }
}
