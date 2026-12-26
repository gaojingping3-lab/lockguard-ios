#import <Foundation/Foundation.h>

@interface LockGuardMonitor : NSObject

@property (nonatomic, assign, readonly) BOOL isArmed;
@property (nonatomic, assign, readonly) BOOL isDeviceLocked;

+ (instancetype)sharedMonitor;

- (void)syncWithPreferences;
- (void)toggleManualArm;
- (void)armAntiTheftWithDelay:(BOOL)useDelay unplugOnly:(BOOL)unplugOnly showToast:(BOOL)showToast;
- (void)disarmAntiTheftSyncPref:(BOOL)syncPref showToast:(BOOL)showToast;

- (void)handleFaceIDFailure;
- (void)handleFaceIDSuccess;
- (void)handlePasscodeFailure;
- (void)handlePasscodeUnlockSuccess;
- (void)handlePowerDownAttempt;
- (void)handleDeviceLocked;
- (void)handleDeviceUnlocked;

- (void)triggerTestCapture;
- (void)triggerTestVideo;
- (void)triggerTestAppShield;
- (void)triggerTestAlarm;

@end
