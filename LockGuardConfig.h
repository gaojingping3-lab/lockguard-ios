#import <Foundation/Foundation.h>

extern NSString *const kLockGuardPrefsPath;
extern NSString *const kLockGuardStatePath;
extern NSString *const kLockGuardPendingPhotosDir;
extern NSString *const kLockGuardEventLogPath;

extern NSString *const kLockGuardPrefsChangedNotification;
extern NSString *const kLockGuardCmdTestCaptureNotification;
extern NSString *const kLockGuardCmdTestAlarmNotification;
extern NSString *const kLockGuardCmdToggleArmNotification;
extern NSString *const kLockGuardCmdFlushPendingNotification;

typedef NS_ENUM(NSInteger, LockGuardSaveDestination) {
    LockGuardSaveDestinationFiles = 0,
    LockGuardSaveDestinationPhotos = 1,
    LockGuardSaveDestinationBoth = 2,
};

typedef NS_ENUM(NSInteger, LockGuardMotionSensitivity) {
    LockGuardMotionSensitivityLow = 0,
    LockGuardMotionSensitivityMedium = 1,
    LockGuardMotionSensitivityHigh = 2,
};

NSDictionary *LockGuardLoadPreferencesDictionary(void);
void LockGuardWriteRuntimeCapturingState(BOOL capturing);
BOOL LockGuardReadRuntimeCapturingState(void);
NSString *LockGuardFilesAppRoot(void);
void LockGuardAppendEventLog(NSString *reasonTitle, NSInteger photoCount, NSString *detail);

@interface LockGuardConfig : NSObject

@property (nonatomic, assign, readonly) BOOL enabled;

// Face ID & Passcode triggers
@property (nonatomic, assign, readonly) BOOL faceIDFailEnabled;
@property (nonatomic, assign, readonly) NSInteger faceIDFailThreshold;
@property (nonatomic, assign, readonly) BOOL faceIDFailAlarm;

@property (nonatomic, assign, readonly) BOOL passcodeFailEnabled;
@property (nonatomic, assign, readonly) NSInteger passcodeFailThreshold;
@property (nonatomic, assign, readonly) BOOL passcodeFailAlarm;

// Capture & Save
@property (nonatomic, assign, readonly) NSInteger capturePhotoCount;
@property (nonatomic, assign, readonly) NSInteger captureIntervalMs;
@property (nonatomic, assign, readonly) NSInteger captureCooldownSec;
@property (nonatomic, assign, readonly) LockGuardSaveDestination saveDestination;
@property (nonatomic, copy, readonly) NSString *folderName;
@property (nonatomic, copy, readonly) NSString *customFolderPath;
@property (nonatomic, copy, readonly) NSString *customFolderDisplay;
@property (nonatomic, assign, readonly) BOOL unlockSummaryEnabled;

// Anti-Theft Arming & Alarm
@property (nonatomic, assign, readonly) BOOL alarmArmedPref;
@property (nonatomic, assign, readonly) BOOL autoArmOnChargeLock;
@property (nonatomic, assign, readonly) BOOL unplugTriggerEnabled;
@property (nonatomic, assign, readonly) BOOL motionTriggerEnabled;
@property (nonatomic, assign, readonly) LockGuardMotionSensitivity motionSensitivity;
@property (nonatomic, assign, readonly) NSInteger armDelaySec;
@property (nonatomic, assign, readonly) BOOL alarmFlashTorch;
@property (nonatomic, assign, readonly) NSInteger alarmMaxDurationSec;
@property (nonatomic, assign, readonly) BOOL volumeShortcutArm;
@property (nonatomic, assign, readonly) BOOL blockCCWhileArmed;
@property (nonatomic, assign, readonly) BOOL blockPowerDownWhileArmed;

+ (instancetype)sharedConfig;
- (void)reload;
- (void)setAlarmArmedPref:(BOOL)armed;

@end
