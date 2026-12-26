#import "LockGuardMonitor.h"
#import "LockGuardAlarm.h"
#import "LockGuardAppAudit.h"
#import "LockGuardAppShield.h"
#import "LockGuardCapture.h"
#import "LockGuardConfig.h"
#import "LockGuardIncidentStore.h"
#import <CoreMotion/CoreMotion.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <math.h>

@interface LockGuardToastWindow : UIWindow
@end

@implementation LockGuardToastWindow
- (BOOL)_canShowWhileLocked {
    return YES;
}
@end

@interface LockGuardMonitor ()
@property (nonatomic, assign, readwrite) BOOL isArmed;
@property (nonatomic, assign, readwrite) BOOL isDeviceLocked;
@property (nonatomic, assign) BOOL armedUnplugOnly;
@property (nonatomic, assign) BOOL wasChargingWhenArmed;

@property (nonatomic, assign) NSInteger faceIDFailCount;
@property (nonatomic, assign) NSInteger passcodeFailCount;
@property (nonatomic, assign) BOOL faceIDFailedSinceLock;
@property (nonatomic, assign) CFTimeInterval lastFaceIDEventTime;
@property (nonatomic, assign) CFTimeInterval lastFaceIDSuccessTime;
@property (nonatomic, assign) CFTimeInterval lastPasscodeEventTime;
@property (nonatomic, assign) CFTimeInterval lastPasscodeSuccessTime;
@property (nonatomic, assign) CFTimeInterval lastPowerDownEventTime;
@property (nonatomic, assign) CFTimeInterval lastCaptureTriggerTime;
@property (nonatomic, assign) CFTimeInterval lastUnlockHandledTime;
@property (nonatomic, assign) CFTimeInterval lastLockHandledTime;

@property (nonatomic, strong) NSTimer *armDelayTimer;
@property (nonatomic, strong) NSTimer *autoChargeArmTimer;
@property (nonatomic, strong) CMMotionManager *motionManager;
@property (nonatomic, strong) NSOperationQueue *motionQueue;
@property (nonatomic, assign) BOOL hasBaselineAttitude;
@property (nonatomic, assign) double basePitch;
@property (nonatomic, assign) double baseRoll;
@property (nonatomic, assign) double baseYaw;
@property (nonatomic, assign) NSInteger motionSpikeCount;

// Pending unlock summary state (deferred until genuine Face ID unlock if suspicious unlock occurred)
@property (nonatomic, assign) NSInteger pendingFaceIDEvents;
@property (nonatomic, assign) NSInteger pendingPasscodeEvents;
@property (nonatomic, assign) NSInteger pendingUnplugEvents;
@property (nonatomic, assign) NSInteger pendingMotionEvents;
@property (nonatomic, assign) NSInteger pendingPowerDownEvents;
@property (nonatomic, assign) NSInteger pendingCapturedPhotos;
@property (nonatomic, assign) NSInteger pendingSuspiciousUnlocks;

@property (nonatomic, strong) LockGuardToastWindow *toastWindow;
@property (nonatomic, strong) NSTimer *toastDismissTimer;
@end

@implementation LockGuardMonitor

+ (instancetype)sharedMonitor {
    static LockGuardMonitor *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _motionQueue = [[NSOperationQueue alloc] init];
        _motionQueue.maxConcurrentOperationCount = 1;
        _motionQueue.name = @"com.axs.lockguard.motion";

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(batteryStateChanged:)
                                                     name:UIDeviceBatteryStateDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (NSString *)destinationLabelForConfig:(LockGuardConfig *)cfg {
    switch (cfg.saveDestination) {
        case LockGuardSaveDestinationPhotos:
            return @"系统相册";
        case LockGuardSaveDestinationBoth:
            return @"文件+相册";
        default:
            return @"文件App";
    }
}

#pragma mark - Preferences Sync & Manual Toggle

- (void)syncWithPreferences {
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    [cfg reload];

    [[LockGuardIncidentStore sharedStore] pruneToMaxCount:cfg.vaultMaxIncidents];

    if (!cfg.enabled) {
        [[LockGuardAlarm sharedAlarm] stopAlarm];
        [[LockGuardAppShield sharedShield] deactivateGuard];
        [self disarmAntiTheftSyncPref:NO showToast:NO];
        return;
    }

    if (!cfg.appShieldEnabled) {
        [[LockGuardAppShield sharedShield] deactivateGuard];
    }

    if (cfg.alarmArmedPref && !self.isArmed) {
        [self armAntiTheftWithDelay:YES unplugOnly:NO showToast:YES];
    } else if (!cfg.alarmArmedPref && self.isArmed && !self.armedUnplugOnly) {
        [self disarmAntiTheftSyncPref:NO showToast:YES];
    }
}

- (void)toggleManualArm {
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    [cfg reload];
    if (!cfg.enabled) {
        [self showToastMessage:@"锁屏守护总开关未开启"];
        return;
    }
    if (self.isArmed) {
        [self disarmAntiTheftSyncPref:YES showToast:YES];
    } else {
        [cfg setAlarmArmedPref:YES];
        [self armAntiTheftWithDelay:YES unplugOnly:NO showToast:YES];
    }
}

#pragma mark - Arming & Sensor Monitoring

- (void)armAntiTheftWithDelay:(BOOL)useDelay unplugOnly:(BOOL)unplugOnly showToast:(BOOL)showToast {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.armDelayTimer invalidate];
        self.armDelayTimer = nil;

        self.isArmed = YES;
        self.armedUnplugOnly = unplugOnly;

        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        NSInteger delaySec = useDelay ? cfg.armDelaySec : 0;

        [self playHapticPulseCount:2];

        if (showToast) {
            NSString *msg = (delaySec > 0)
                ? [NSString stringWithFormat:@"锁屏守护已布防（%ld秒后生效）", (long)delaySec]
                : @"锁屏守护已布防";
            [self showToastMessage:msg];
        }

        if (delaySec > 0) {
            __weak typeof(self) weakSelf = self;
            self.armDelayTimer = [NSTimer scheduledTimerWithTimeInterval:(NSTimeInterval)delaySec
                                                                 repeats:NO
                                                                   block:^(NSTimer * _Nonnull timer) {
                [weakSelf activateSensors];
            }];
        } else {
            [self activateSensors];
        }
    });
}

- (void)activateSensors {
    if (!self.isArmed) {
        return;
    }
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];

    UIDevice *dev = [UIDevice currentDevice];
    dev.batteryMonitoringEnabled = YES;
    UIDeviceBatteryState state = dev.batteryState;
    self.wasChargingWhenArmed = (state == UIDeviceBatteryStateCharging || state == UIDeviceBatteryStateFull);

    if (!self.armedUnplugOnly && cfg.motionTriggerEnabled) {
        [self startMotionMonitoring];
    }
}

- (void)startMotionMonitoring {
    [self stopMotionMonitoring];

    if (!self.motionManager) {
        self.motionManager = [[CMMotionManager alloc] init];
    }
    if (!self.motionManager.isDeviceMotionAvailable) {
        return;
    }

    self.hasBaselineAttitude = NO;
    self.motionSpikeCount = 0;
    self.motionManager.deviceMotionUpdateInterval = 0.05; // 20 Hz

    LockGuardMotionSensitivity sens = [LockGuardConfig sharedConfig].motionSensitivity;
    double accelThreshold = 0.45;
    double angleThreshold = 0.35;
    if (sens == LockGuardMotionSensitivityHigh) {
        accelThreshold = 0.22;
        angleThreshold = 0.18;
    } else if (sens == LockGuardMotionSensitivityLow) {
        accelThreshold = 0.80;
        angleThreshold = 0.60;
    }

    __weak typeof(self) weakSelf = self;
    [self.motionManager startDeviceMotionUpdatesToQueue:self.motionQueue
                                            withHandler:^(CMDeviceMotion * _Nullable motion, NSError * _Nullable error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.isArmed || !motion || error) {
            return;
        }
        CMAttitude *att = motion.attitude;
        if (!strongSelf.hasBaselineAttitude) {
            strongSelf.basePitch = att.pitch;
            strongSelf.baseRoll = att.roll;
            strongSelf.baseYaw = att.yaw;
            strongSelf.hasBaselineAttitude = YES;
            return;
        }

        CMAcceleration acc = motion.userAcceleration;
        double mag = sqrt(acc.x * acc.x + acc.y * acc.y + acc.z * acc.z);
        double dPitch = fabs(att.pitch - strongSelf.basePitch);
        double dRoll = fabs(att.roll - strongSelf.baseRoll);

        if (mag > accelThreshold || dPitch > angleThreshold || dRoll > angleThreshold) {
            strongSelf.motionSpikeCount++;
            if (strongSelf.motionSpikeCount >= 3) {
                strongSelf.motionSpikeCount = 0;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [strongSelf handleMotionTriggered];
                });
            }
        } else if (strongSelf.motionSpikeCount > 0) {
            strongSelf.motionSpikeCount--;
        }
    }];
}

- (void)stopMotionMonitoring {
    if (self.motionManager && self.motionManager.isDeviceMotionActive) {
        [self.motionManager stopDeviceMotionUpdates];
    }
    self.hasBaselineAttitude = NO;
    self.motionSpikeCount = 0;
}

- (void)disarmAntiTheftSyncPref:(BOOL)syncPref showToast:(BOOL)showToast {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.armDelayTimer invalidate];
        self.armDelayTimer = nil;
        [self.autoChargeArmTimer invalidate];
        self.autoChargeArmTimer = nil;

        BOOL wasArmed = self.isArmed;
        self.isArmed = NO;
        self.armedUnplugOnly = NO;
        self.wasChargingWhenArmed = NO;

        [self stopMotionMonitoring];
        [UIDevice currentDevice].batteryMonitoringEnabled = NO;

        if (syncPref) {
            [[LockGuardConfig sharedConfig] setAlarmArmedPref:NO];
        }
        if (showToast && wasArmed) {
            [self showToastMessage:@"锁屏守护已撤防"];
        }
    });
}

#pragma mark - Trigger Handlers

- (BOOL)canFireCaptureNow {
    CFTimeInterval now = CACurrentMediaTime();
    NSInteger cooldown = [LockGuardConfig sharedConfig].captureCooldownSec;
    if (self.lastCaptureTriggerTime > 0 && (now - self.lastCaptureTriggerTime) < (double)cooldown) {
        return NO;
    }
    self.lastCaptureTriggerTime = now;
    return YES;
}

- (void)fireCaptureForReasonTag:(NSString *)reasonTag
                    reasonTitle:(NSString *)reasonTitle
                   initialDelay:(NSTimeInterval)initialDelay
                     startAlarm:(BOOL)startAlarm {
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    if (!cfg.enabled) {
        return;
    }

    BOOL willCapture = [self canFireCaptureNow];

    if (startAlarm) {
        NSTimeInterval torchDelay = willCapture
            ? MIN(4.0, initialDelay + 0.8 + (double)cfg.capturePhotoCount * ((double)cfg.captureIntervalMs / 1000.0))
            : 0.0;
        [[LockGuardAlarm sharedAlarm] startAlarmWithMaxDuration:(NSTimeInterval)cfg.alarmMaxDurationSec
                                                     flashTorch:cfg.alarmFlashTorch
                                                torchStartDelay:torchDelay];
    }

    NSString *destLabel = [self destinationLabelForConfig:cfg];
    if (!willCapture) {
        LockGuardAppendEventLog(reasonTitle, 0, startAlarm ? @"冷却期内已响警报" : @"冷却期内跳过重复抓拍");
        return;
    }

    __weak typeof(self) weakSelf = self;
    [[LockGuardCapture sharedCapture] captureBurstForReason:reasonTag
                                                      count:cfg.capturePhotoCount
                                                 intervalMs:cfg.captureIntervalMs
                                               initialDelay:initialDelay
                                      allowPermissionPrompt:NO
                                                 completion:^(NSInteger savedCount, NSString *errorDetail) {
        if (savedCount > 0) {
            weakSelf.pendingCapturedPhotos += savedCount;
        }
        NSString *detail = (savedCount > 0)
            ? [NSString stringWithFormat:@"%@%@", startAlarm ? @"已响警报 · " : @"静默 · ", destLabel]
            : (errorDetail ?: @"抓拍失败");
        LockGuardAppendEventLog(reasonTitle, savedCount, detail);
    }];
}

- (void)handleFaceIDFailure {
    dispatch_async(dispatch_get_main_queue(), ^{
        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        if (!cfg.enabled) {
            return;
        }
        CFTimeInterval now = CACurrentMediaTime();
        if (now - self.lastFaceIDEventTime < 0.85) {
            return;
        }
        self.lastFaceIDEventTime = now;
        self.faceIDFailedSinceLock = YES;

        if (!cfg.faceIDFailEnabled) {
            return;
        }

        self.faceIDFailCount++;
        if (self.faceIDFailCount >= cfg.faceIDFailThreshold) {
            self.faceIDFailCount = 0;
            self.pendingFaceIDEvents++;
            [self fireCaptureForReasonTag:@"FaceID"
                              reasonTitle:@"面容识别失败"
                             initialDelay:0.35
                               startAlarm:cfg.faceIDFailAlarm];
        }
    });
}

- (void)handleFaceIDSuccess {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.faceIDFailCount = 0;
        self.faceIDFailedSinceLock = NO;
        self.lastFaceIDSuccessTime = CACurrentMediaTime();
    });
}

- (void)handlePasscodeFailure {
    dispatch_async(dispatch_get_main_queue(), ^{
        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        if (!cfg.enabled || !cfg.passcodeFailEnabled) {
            return;
        }
        CFTimeInterval now = CACurrentMediaTime();
        if (now - self.lastPasscodeEventTime < 0.6) {
            return;
        }
        self.lastPasscodeEventTime = now;

        self.passcodeFailCount++;
        if (self.passcodeFailCount >= cfg.passcodeFailThreshold) {
            self.passcodeFailCount = 0;
            self.pendingPasscodeEvents++;
            [self fireCaptureForReasonTag:@"Passcode"
                              reasonTitle:@"密码输入错误"
                             initialDelay:0.05
                               startAlarm:cfg.passcodeFailAlarm];
        }
    });
}

- (void)handlePasscodeUnlockSuccess {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.lastPasscodeSuccessTime = CACurrentMediaTime();
    });
}

- (void)handlePowerDownAttempt {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isArmed || !self.isDeviceLocked) {
            return;
        }
        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        if (!cfg.enabled || !cfg.blockPowerDownWhileArmed) {
            return;
        }
        CFTimeInterval now = CACurrentMediaTime();
        if (now - self.lastPowerDownEventTime < 2.0) {
            return;
        }
        self.lastPowerDownEventTime = now;
        self.pendingPowerDownEvents++;
        [self fireCaptureForReasonTag:@"PowerOff"
                          reasonTitle:@"布防期尝试关机"
                         initialDelay:0.05
                           startAlarm:YES];
    });
}

- (void)batteryStateChanged:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isArmed) {
            return;
        }
        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        if (!cfg.enabled || !cfg.unplugTriggerEnabled) {
            return;
        }
        UIDeviceBatteryState state = [UIDevice currentDevice].batteryState;
        if (state == UIDeviceBatteryStateCharging || state == UIDeviceBatteryStateFull) {
            self.wasChargingWhenArmed = YES;
            return;
        }
        if (self.wasChargingWhenArmed && state == UIDeviceBatteryStateUnplugged) {
            self.wasChargingWhenArmed = NO;
            self.pendingUnplugEvents++;
            [self fireCaptureForReasonTag:@"Unplug"
                              reasonTitle:@"拔掉充电线"
                             initialDelay:0.05
                               startAlarm:YES];
        }
    });
}

- (void)handleMotionTriggered {
    if (!self.isArmed || self.armedUnplugOnly) {
        return;
    }
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    if (!cfg.enabled || !cfg.motionTriggerEnabled) {
        return;
    }
    [self stopMotionMonitoring];
    self.pendingMotionEvents++;
    [self fireCaptureForReasonTag:@"Motion"
                      reasonTitle:@"检测到移动/拿起"
                     initialDelay:0.05
                       startAlarm:YES];
}

#pragma mark - Suspicious Passcode Unlock Incident Session (v2.0 + v2.1 App Shield)

- (void)startSuspiciousPasscodeIncidentSession {
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];

    // v2.1: Activate high-risk App shield immediately for this suspicious session
    if (cfg.appShieldEnabled) {
        [[LockGuardAppShield sharedShield] activateSuspiciousSessionGuard];
    }

    if (!cfg.passcodeUnlockVideoEnabled) {
        return;
    }

    NSString *videoPath = nil;
    NSString *incidentID = [[LockGuardIncidentStore sharedStore] createIncidentWithReason:@"面容失败后密码解锁"
                                                                                maxRetain:cfg.vaultMaxIncidents
                                                                             videoPathOut:&videoPath];
    if (incidentID.length == 0 || videoPath.length == 0) {
        return;
    }

    // 1. Start foreground App audit trail (runs silently for user-configured duration)
    [[LockGuardAppAudit sharedAudit] startAuditForIncidentID:incidentID durationSec:cfg.appAuditDurationSec];

    // 2. Start silent 720p H.264 video recording (preempts any active photo burst, bypasses cooldown)
    NSString *videoFilename = videoPath.lastPathComponent;
    [[LockGuardCapture sharedCapture] recordSilentVideoToPath:videoPath
                                                  durationSec:cfg.passcodeVideoDurationSec
                                                    reasonTag:@"PasscodeUnlock"
                                        allowPermissionPrompt:NO
                                                   completion:^(BOOL success, double recordedDurationSec, NSString *statusText) {
        [[LockGuardIncidentStore sharedStore] updateIncidentID:incidentID
                                                 videoFilename:(success ? videoFilename : @"")
                                              videoDurationSec:recordedDurationSec
                                                   videoStatus:statusText];
        LockGuardAppendEventLog(@"面容失败后密码解锁",
                                0,
                                [NSString stringWithFormat:@"保险箱留证 · %@", statusText ?: @""]);
    }];
}

#pragma mark - Lock / Unlock Lifecycle

- (void)handleDeviceLocked {
    dispatch_async(dispatch_get_main_queue(), ^{
        CFTimeInterval now = CACurrentMediaTime();
        if (self.isDeviceLocked && (now - self.lastLockHandledTime) < 0.5) {
            return;
        }
        self.lastLockHandledTime = now;
        self.isDeviceLocked = YES;
        self.faceIDFailedSinceLock = NO;

        // Gracefully finalize any active suspicious video or app audit on lock
        [[LockGuardCapture sharedCapture] stopVideoRecordingIfActive];
        [[LockGuardAppAudit sharedAudit] stopAuditWithReason:@"设备锁屏"];
        [[LockGuardAppShield sharedShield] handleDeviceLocked];

        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        if (cfg.enabled && cfg.autoArmOnChargeLock && !self.isArmed) {
            UIDevice *dev = [UIDevice currentDevice];
            dev.batteryMonitoringEnabled = YES;
            UIDeviceBatteryState state = dev.batteryState;
            if (state == UIDeviceBatteryStateCharging || state == UIDeviceBatteryStateFull) {
                [self.autoChargeArmTimer invalidate];
                __weak typeof(self) weakSelf = self;
                self.autoChargeArmTimer = [NSTimer scheduledTimerWithTimeInterval:10.0
                                                                          repeats:NO
                                                                            block:^(NSTimer * _Nonnull timer) {
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf || !strongSelf.isDeviceLocked || strongSelf.isArmed) {
                        return;
                    }
                    UIDeviceBatteryState cur = [UIDevice currentDevice].batteryState;
                    if (cur == UIDeviceBatteryStateCharging || cur == UIDeviceBatteryStateFull) {
                        [strongSelf armAntiTheftWithDelay:NO unplugOnly:YES showToast:NO];
                    }
                }];
            }
        }
    });
}

- (void)handleDeviceUnlocked {
    dispatch_async(dispatch_get_main_queue(), ^{
        CFTimeInterval now = CACurrentMediaTime();
        if (!self.isDeviceLocked && (now - self.lastUnlockHandledTime) < 0.5) {
            return;
        }
        self.lastUnlockHandledTime = now;
        self.isDeviceLocked = NO;
        self.faceIDFailCount = 0;
        self.passcodeFailCount = 0;

        [[LockGuardAlarm sharedAlarm] stopAlarm];

        if (self.isArmed) {
            [self disarmAntiTheftSyncPref:YES showToast:NO];
        } else {
            [self.autoChargeArmTimer invalidate];
            self.autoChargeArmTimer = nil;
        }

        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        BOOL unlockedViaFaceID = (self.lastFaceIDSuccessTime > 0 && (now - self.lastFaceIDSuccessTime) < 3.5);
        BOOL unlockedViaPasscode = (self.lastPasscodeSuccessTime > 0 && (now - self.lastPasscodeSuccessTime) < 3.5 && !unlockedViaFaceID);
        BOOL hadFaceIDFail = self.faceIDFailedSinceLock;

        self.faceIDFailedSinceLock = NO;
        self.lastFaceIDSuccessTime = 0;
        self.lastPasscodeSuccessTime = 0;

        BOOL isSuspiciousPasscodeUnlock = (cfg.enabled &&
                                           (cfg.passcodeUnlockVideoEnabled || cfg.appShieldEnabled) &&
                                           !unlockedViaFaceID &&
                                           hadFaceIDFail &&
                                           (unlockedViaPasscode || YES));

        if (isSuspiciousPasscodeUnlock) {
            // Absolute stealth: NO toast, NO haptics; defer all alerts until genuine Face ID unlock
            self.pendingSuspiciousUnlocks++;
            [self startSuspiciousPasscodeIncidentSession];
            return;
        }

        if (unlockedViaFaceID) {
            // Genuine owner returned via Face ID: disarm App Shield, finalize any audit, show deferred summary
            [[LockGuardAppShield sharedShield] deactivateGuard];
            [[LockGuardCapture sharedCapture] stopVideoRecordingIfActive];
            [[LockGuardAppAudit sharedAudit] stopAuditWithReason:@"本人面容解锁"];
            [[LockGuardCapture sharedCapture] flushPendingPhotosIfNeeded];
            [self showPendingUnlockSummaryAllowSuspicious:YES];
        } else {
            // Normal passcode unlock without prior Face ID failure: never leak pending suspicious alerts
            [[LockGuardCapture sharedCapture] flushPendingPhotosIfNeeded];
            if (self.pendingSuspiciousUnlocks == 0) {
                [self showPendingUnlockSummaryAllowSuspicious:NO];
            }
        }
    });
}

- (void)showPendingUnlockSummaryAllowSuspicious:(BOOL)allowSuspicious {
    NSInteger suspCount = allowSuspicious ? self.pendingSuspiciousUnlocks : 0;
    NSInteger totalEvents = self.pendingFaceIDEvents + self.pendingPasscodeEvents +
                            self.pendingUnplugEvents + self.pendingMotionEvents +
                            self.pendingPowerDownEvents + suspCount;
    NSInteger totalPhotos = self.pendingCapturedPhotos;

    if (totalEvents == 0 && totalPhotos == 0) {
        return;
    }

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (suspCount > 0) {
        [parts addObject:[NSString stringWithFormat:@"%ld次异常密码解锁(已留证)", (long)suspCount]];
    }
    if (self.pendingFaceIDEvents > 0) {
        [parts addObject:[NSString stringWithFormat:@"%ld次面容失败", (long)self.pendingFaceIDEvents]];
    }
    if (self.pendingPasscodeEvents > 0) {
        [parts addObject:[NSString stringWithFormat:@"%ld次错密", (long)self.pendingPasscodeEvents]];
    }
    if (self.pendingUnplugEvents > 0) {
        [parts addObject:[NSString stringWithFormat:@"%ld次拔线", (long)self.pendingUnplugEvents]];
    }
    if (self.pendingMotionEvents > 0) {
        [parts addObject:[NSString stringWithFormat:@"%ld次移动", (long)self.pendingMotionEvents]];
    }
    if (self.pendingPowerDownEvents > 0) {
        [parts addObject:[NSString stringWithFormat:@"%ld次关机尝试", (long)self.pendingPowerDownEvents]];
    }

    self.pendingFaceIDEvents = 0;
    self.pendingPasscodeEvents = 0;
    self.pendingUnplugEvents = 0;
    self.pendingMotionEvents = 0;
    self.pendingPowerDownEvents = 0;
    self.pendingCapturedPhotos = 0;
    if (allowSuspicious) {
        self.pendingSuspiciousUnlocks = 0;
    }

    if (![LockGuardConfig sharedConfig].unlockSummaryEnabled) {
        return;
    }

    NSString *detail = [parts componentsJoinedByString:@"、"];
    NSString *message = nil;
    if (suspCount > 0) {
        message = [NSString stringWithFormat:@"锁屏守护：%@，请进保险箱查看", detail];
    } else if (totalPhotos > 0) {
        message = [NSString stringWithFormat:@"锁屏守护：记录%@，已抓拍 %ld 张", detail, (long)totalPhotos];
    } else {
        message = [NSString stringWithFormat:@"锁屏守护：记录%@", detail];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self showToastMessage:message];
    });
}

#pragma mark - Test Actions

- (void)triggerTestCapture {
    dispatch_async(dispatch_get_main_queue(), ^{
        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        [cfg reload];
        [self showToastMessage:@"正在测试静默前置抓拍..."];
        [[LockGuardCapture sharedCapture] captureBurstForReason:@"Test"
                                                          count:cfg.capturePhotoCount
                                                     intervalMs:cfg.captureIntervalMs
                                                   initialDelay:0.1
                                          allowPermissionPrompt:YES
                                                     completion:^(NSInteger savedCount, NSString *errorDetail) {
            NSString *destLabel = [self destinationLabelForConfig:cfg];
            NSString *msg = (savedCount > 0)
                ? [NSString stringWithFormat:@"测试完成：已抓拍 %ld 张 -> %@", (long)savedCount, destLabel]
                : [NSString stringWithFormat:@"抓拍失败：%@", errorDetail ?: @"未知原因"];
            LockGuardAppendEventLog(@"手动测试抓拍", savedCount, savedCount > 0 ? destLabel : (errorDetail ?: @"未知原因"));
            [self showToastMessage:msg];
        }];
    });
}

- (void)triggerTestVideo {
    dispatch_async(dispatch_get_main_queue(), ^{
        LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
        [cfg reload];
        [self showToastMessage:@"正在测试 5 秒静默录像并写入保险箱..."];

        NSString *videoPath = nil;
        NSString *incidentID = [[LockGuardIncidentStore sharedStore] createIncidentWithReason:@"手动测试静默录像"
                                                                                    maxRetain:cfg.vaultMaxIncidents
                                                                                 videoPathOut:&videoPath];
        if (incidentID.length == 0 || videoPath.length == 0) {
            [self showToastMessage:@"测试录像失败：无法创建保险箱目录"];
            return;
        }

        NSString *videoFilename = videoPath.lastPathComponent;
        [[LockGuardAppAudit sharedAudit] startAuditForIncidentID:incidentID durationSec:15];
        [[LockGuardCapture sharedCapture] recordSilentVideoToPath:videoPath
                                                      durationSec:5
                                                        reasonTag:@"TestVideo"
                                            allowPermissionPrompt:YES
                                                       completion:^(BOOL success, double recordedDurationSec, NSString *statusText) {
            [[LockGuardIncidentStore sharedStore] updateIncidentID:incidentID
                                                     videoFilename:(success ? videoFilename : @"")
                                                  videoDurationSec:recordedDurationSec
                                                       videoStatus:statusText];
            NSString *msg = success
                ? [NSString stringWithFormat:@"测试录像完成（%@），请进证据保险箱查看", statusText]
                : [NSString stringWithFormat:@"测试录像失败：%@", statusText ?: @"未知原因"];
            LockGuardAppendEventLog(@"手动测试静默录像", 0, statusText ?: @"");
            [self showToastMessage:msg];
        }];
    });
}

- (void)triggerTestAppShield {
    [[LockGuardAppShield sharedShield] triggerTestShieldPreview];
}

- (void)triggerTestAlarm {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self showToastMessage:@"测试警报声（3秒后自动停止）"];
        [[LockGuardAlarm sharedAlarm] testAlarmForDuration:3.0];
    });
}

#pragma mark - Minimalist SpringBoard Top Pill Toast & Haptics

- (void)playHapticPulseCount:(NSInteger)count {
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [gen prepare];
    for (NSInteger i = 0; i < count; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.16 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [gen impactOccurred];
        });
    }
}

- (void)dismissToast {
    [self.toastDismissTimer invalidate];
    self.toastDismissTimer = nil;
    if (!self.toastWindow) return;

    UIWindow *win = self.toastWindow;
    self.toastWindow = nil;
    [UIView animateWithDuration:0.25 animations:^{
        win.alpha = 0.0;
    } completion:^(BOOL finished) {
        win.hidden = YES;
    }];
}

- (void)showToastMessage:(NSString *)message {
    if (message.length == 0) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self dismissToast];

        UIWindowScene *activeScene = nil;
        UIWindowScene *fallbackScene = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                if (!fallbackScene) {
                    fallbackScene = ws;
                }
                if (ws.activationState == UISceneActivationStateForegroundActive) {
                    activeScene = ws;
                    break;
                }
            }
        }
        UIWindowScene *targetScene = activeScene ?: fallbackScene;

        CGRect screenBounds = [UIScreen mainScreen].bounds;
        CGFloat topInset = 54.0;
        CGFloat pillWidth = MIN(screenBounds.size.width - 32.0, 340.0);
        CGFloat pillHeight = 46.0;
        CGRect winFrame = CGRectMake((screenBounds.size.width - pillWidth) / 2.0, topInset, pillWidth, pillHeight);

        LockGuardToastWindow *win = targetScene
            ? [[LockGuardToastWindow alloc] initWithWindowScene:targetScene]
            : [[LockGuardToastWindow alloc] initWithFrame:winFrame];
        win.frame = winFrame;
        win.windowLevel = UIWindowLevelAlert + 50.0;
        win.backgroundColor = [UIColor clearColor];
        win.userInteractionEnabled = YES;
        win.alpha = 0.0;

        UIViewController *vc = [[UIViewController alloc] init];
        vc.view.backgroundColor = [UIColor clearColor];
        win.rootViewController = vc;

        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        blur.frame = CGRectMake(0, 0, pillWidth, pillHeight);
        blur.layer.cornerRadius = pillHeight / 2.0;
        blur.layer.masksToBounds = YES;
        blur.layer.borderWidth = 0.5;
        blur.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.18] CGColor];
        [vc.view addSubview:blur];

        UILabel *label = [[UILabel alloc] initWithFrame:CGRectInset(blur.bounds, 16.0, 4.0)];
        label.text = message;
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
        label.textAlignment = NSTextAlignmentCenter;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.8;
        [blur.contentView addSubview:label];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissToast)];
        [blur addGestureRecognizer:tap];

        win.hidden = NO;
        self.toastWindow = win;

        [UIView animateWithDuration:0.25 animations:^{
            win.alpha = 1.0;
        }];

        __weak typeof(self) weakSelf = self;
        self.toastDismissTimer = [NSTimer scheduledTimerWithTimeInterval:5.2
                                                                 repeats:NO
                                                                   block:^(NSTimer * _Nonnull timer) {
            [weakSelf dismissToast];
        }];
    });
}

@end
