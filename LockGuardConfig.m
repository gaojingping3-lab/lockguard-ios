#import "LockGuardConfig.h"
#include <sys/stat.h>
#include <unistd.h>

static NSString *const kLockGuardPrefsDomain = @"com.axs.lockguard";
NSString *const kLockGuardPrefsPath = @"/var/mobile/Library/Preferences/com.axs.lockguard.plist";
NSString *const kLockGuardStatePath = @"/var/mobile/Library/LockGuard.state.plist";
NSString *const kLockGuardPendingPhotosDir = @"/var/mobile/Library/Caches/LockGuardPendingPhotos";
NSString *const kLockGuardEventLogPath = @"/var/mobile/Library/LockGuard.events.plist";
NSString *const kLockGuardVaultDir = @"/var/mobile/Library/Application Support/.LockGuardVault";
NSString *const kLockGuardVaultManifestPath = @"/var/mobile/Library/Application Support/.LockGuardVault/incidents.plist";

NSString *const kLockGuardPrefsChangedNotification = @"com.axs.lockguard.prefs.changed";
NSString *const kLockGuardCmdTestCaptureNotification = @"com.axs.lockguard.cmd.testCapture";
NSString *const kLockGuardCmdTestVideoNotification = @"com.axs.lockguard.cmd.testVideo";
NSString *const kLockGuardCmdTestAlarmNotification = @"com.axs.lockguard.cmd.testAlarm";
NSString *const kLockGuardCmdTestAppShieldNotification = @"com.axs.lockguard.cmd.testAppShield";
NSString *const kLockGuardCmdToggleArmNotification = @"com.axs.lockguard.cmd.toggleArm";
NSString *const kLockGuardCmdFlushPendingNotification = @"com.axs.lockguard.cmd.flushPending";

NSString *const kLockGuardCaptureActiveChangedNotification = @"LockGuardCaptureActiveChangedNotification";

NSDictionary *LockGuardLoadPreferencesDictionary(void) {
    @try {
        NSMutableDictionary *merged = [NSMutableDictionary dictionary];
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kLockGuardPrefsDomain];
        NSDictionary *domainDict = [defaults persistentDomainForName:kLockGuardPrefsDomain];
        if ([domainDict isKindOfClass:[NSDictionary class]]) {
            [merged addEntriesFromDictionary:domainDict];
        }
        NSDictionary *fileDict = [NSDictionary dictionaryWithContentsOfFile:kLockGuardPrefsPath];
        if ([fileDict isKindOfClass:[NSDictionary class]]) {
            [merged addEntriesFromDictionary:fileDict];
        }
        return merged;
    } @catch (NSException *exception) {
        return @{};
    }
}

void LockGuardWriteRuntimeCapturingState(BOOL capturing) {
    @try {
        NSMutableDictionary *state = [[NSDictionary dictionaryWithContentsOfFile:kLockGuardStatePath] mutableCopy];
        if (![state isKindOfClass:[NSMutableDictionary class]]) {
            state = [NSMutableDictionary dictionary];
        }
        state[@"capturing"] = @(capturing);
        state[@"pid"] = @(getpid());
        state[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
        [state writeToFile:kLockGuardStatePath atomically:YES];
        chmod(kLockGuardStatePath.fileSystemRepresentation, 0666);
    } @catch (NSException *exception) {
    }
}

BOOL LockGuardReadRuntimeCapturingState(void) {
    @try {
        NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:kLockGuardStatePath];
        if (![state isKindOfClass:[NSDictionary class]]) {
            return NO;
        }
        if (![state[@"capturing"] boolValue]) {
            return NO;
        }
        NSTimeInterval updatedAt = [state[@"updatedAt"] doubleValue];
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (updatedAt > 0 && (now - updatedAt) > 90.0) {
            return NO;
        }
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

void LockGuardAppendEventLog(NSString *reasonTitle, NSInteger photoCount, NSString *detail) {
    @try {
        NSMutableArray *events = [[NSArray arrayWithContentsOfFile:kLockGuardEventLogPath] mutableCopy];
        if (![events isKindOfClass:[NSMutableArray class]]) {
            events = [NSMutableArray array];
        }

        static NSDateFormatter *formatter = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            formatter = [[NSDateFormatter alloc] init];
            formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            formatter.dateFormat = @"MM-dd HH:mm:ss";
        });

        NSDictionary *entry = @{
            @"time": [formatter stringFromDate:[NSDate date]],
            @"reason": reasonTitle ?: @"未知事件",
            @"photos": @(MAX(0, photoCount)),
            @"detail": detail ?: @"",
        };
        [events insertObject:entry atIndex:0];
        while (events.count > 50) {
            [events removeLastObject];
        }
        [events writeToFile:kLockGuardEventLogPath atomically:YES];
        chmod(kLockGuardEventLogPath.fileSystemRepresentation, 0666);
    } @catch (NSException *exception) {
    }
}

NSString *LockGuardFilesAppRoot(void) {
    NSString *appGroupBase = @"/var/mobile/Containers/Shared/AppGroup";
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:appGroupBase error:nil];
    for (NSString *entry in entries) {
        NSString *container = [appGroupBase stringByAppendingPathComponent:entry];
        NSString *metaPath = [container stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
        NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:metaPath];
        NSString *ident = meta[@"MCMMetadataIdentifier"];
        if ([ident isEqualToString:@"group.com.apple.FileProvider.LocalStorage"]) {
            NSString *storage = [container stringByAppendingPathComponent:@"File Provider Storage"];
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:storage isDirectory:&isDir] && isDir) {
                return storage;
            }
        }
    }
    return @"/var/mobile/Documents";
}

@interface LockGuardConfig ()
@property (nonatomic, assign, readwrite) BOOL enabled;
@property (nonatomic, assign, readwrite) BOOL faceIDFailEnabled;
@property (nonatomic, assign, readwrite) NSInteger faceIDFailThreshold;
@property (nonatomic, assign, readwrite) BOOL faceIDFailAlarm;
@property (nonatomic, assign, readwrite) BOOL passcodeFailEnabled;
@property (nonatomic, assign, readwrite) NSInteger passcodeFailThreshold;
@property (nonatomic, assign, readwrite) BOOL passcodeFailAlarm;

@property (nonatomic, assign, readwrite) BOOL passcodeUnlockVideoEnabled;
@property (nonatomic, assign, readwrite) NSInteger passcodeVideoDurationSec;
@property (nonatomic, assign, readwrite) NSInteger appAuditDurationSec;
@property (nonatomic, assign, readwrite) NSInteger vaultMaxIncidents;
@property (nonatomic, assign, readwrite) BOOL hideGreenDotDuringCapture;
@property (nonatomic, assign, readwrite) BOOL biometricProtectPrefs;

@property (nonatomic, assign, readwrite) BOOL appShieldEnabled;
@property (nonatomic, assign, readwrite) LockGuardAppShieldMode appShieldMode;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *protectedAppBundleIDs;

@property (nonatomic, assign, readwrite) NSInteger capturePhotoCount;
@property (nonatomic, assign, readwrite) NSInteger captureIntervalMs;
@property (nonatomic, assign, readwrite) NSInteger captureCooldownSec;
@property (nonatomic, assign, readwrite) LockGuardSaveDestination saveDestination;
@property (nonatomic, copy, readwrite) NSString *folderName;
@property (nonatomic, copy, readwrite) NSString *customFolderPath;
@property (nonatomic, copy, readwrite) NSString *customFolderDisplay;
@property (nonatomic, assign, readwrite) BOOL unlockSummaryEnabled;
@property (nonatomic, assign, readwrite) BOOL alarmArmedPref;
@property (nonatomic, assign, readwrite) BOOL autoArmOnChargeLock;
@property (nonatomic, assign, readwrite) BOOL unplugTriggerEnabled;
@property (nonatomic, assign, readwrite) BOOL motionTriggerEnabled;
@property (nonatomic, assign, readwrite) LockGuardMotionSensitivity motionSensitivity;
@property (nonatomic, assign, readwrite) NSInteger armDelaySec;
@property (nonatomic, assign, readwrite) BOOL alarmFlashTorch;
@property (nonatomic, assign, readwrite) NSInteger alarmMaxDurationSec;
@property (nonatomic, assign, readwrite) BOOL volumeShortcutArm;
@property (nonatomic, assign, readwrite) BOOL blockCCWhileArmed;
@property (nonatomic, assign, readwrite) BOOL blockPowerDownWhileArmed;
@end

@implementation LockGuardConfig

+ (instancetype)sharedConfig {
    static LockGuardConfig *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self reload];
    }
    return self;
}

static BOOL lg_bool(NSDictionary *d, NSString *key, BOOL def) {
    id val = d[key];
    return val ? [val boolValue] : def;
}

static NSInteger lg_int(NSDictionary *d, NSString *key, NSInteger def, NSInteger minVal, NSInteger maxVal) {
    id val = d[key];
    NSInteger v = val ? [val integerValue] : def;
    if (v < minVal) v = minVal;
    if (v > maxVal) v = maxVal;
    return v;
}

- (void)reload {
    NSDictionary *d = LockGuardLoadPreferencesDictionary();
    self.enabled = lg_bool(d, @"enabled", YES);

    self.faceIDFailEnabled = lg_bool(d, @"faceIDFailEnabled", YES);
    self.faceIDFailThreshold = lg_int(d, @"faceIDFailThreshold", 1, 1, 5);
    self.faceIDFailAlarm = lg_bool(d, @"faceIDFailAlarm", NO);

    self.passcodeFailEnabled = lg_bool(d, @"passcodeFailEnabled", YES);
    self.passcodeFailThreshold = lg_int(d, @"passcodeFailThreshold", 1, 1, 5);
    self.passcodeFailAlarm = lg_bool(d, @"passcodeFailAlarm", NO);

    self.passcodeUnlockVideoEnabled = lg_bool(d, @"passcodeUnlockVideoEnabled", YES);
    self.passcodeVideoDurationSec = lg_int(d, @"passcodeVideoDurationSec", 15, 5, 60);
    self.appAuditDurationSec = lg_int(d, @"appAuditDurationSec", 120, 0, 300);
    self.vaultMaxIncidents = lg_int(d, @"vaultMaxIncidents", 10, 5, 50);
    self.hideGreenDotDuringCapture = lg_bool(d, @"hideGreenDotDuringCapture", YES);
    self.biometricProtectPrefs = lg_bool(d, @"biometricProtectPrefs", YES);

    self.appShieldEnabled = lg_bool(d, @"appShieldEnabled", YES);
    NSInteger shieldMode = lg_int(d, @"appShieldMode", LockGuardAppShieldModeFaceID, 0, 1);
    self.appShieldMode = (LockGuardAppShieldMode)shieldMode;

    id rawApps = d[@"protectedAppBundleIDs"];
    if ([rawApps isKindOfClass:[NSArray class]]) {
        NSMutableArray<NSString *> *clean = [NSMutableArray array];
        for (id item in (NSArray *)rawApps) {
            if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length > 0) {
                [clean addObject:(NSString *)item];
            }
        }
        self.protectedAppBundleIDs = clean;
    } else {
        // Sensible default out of the box: Photos + WeChat
        self.protectedAppBundleIDs = @[
            @"com.apple.mobileslideshow",
            @"com.tencent.xin",
        ];
    }

    self.capturePhotoCount = lg_int(d, @"capturePhotoCount", 1, 1, 5);
    self.captureIntervalMs = lg_int(d, @"captureIntervalMs", 600, 300, 3000);
    self.captureCooldownSec = lg_int(d, @"captureCooldownSec", 8, 2, 60);

    NSInteger dest = lg_int(d, @"saveDestination", LockGuardSaveDestinationFiles, 0, 2);
    self.saveDestination = (LockGuardSaveDestination)dest;

    NSString *rawFolder = [d[@"folderName"] isKindOfClass:[NSString class]] ? d[@"folderName"] : @"";
    rawFolder = [rawFolder stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    rawFolder = [rawFolder stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    self.folderName = (rawFolder.length > 0) ? rawFolder : @"防盗抓拍";

    NSString *rawCustomPath = [d[@"customFolderPath"] isKindOfClass:[NSString class]] ? d[@"customFolderPath"] : @"";
    rawCustomPath = [rawCustomPath stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.customFolderPath = rawCustomPath;

    NSString *rawCustomDisplay = [d[@"customFolderDisplay"] isKindOfClass:[NSString class]] ? d[@"customFolderDisplay"] : @"";
    self.customFolderDisplay = (rawCustomDisplay.length > 0) ? rawCustomDisplay : rawCustomPath.lastPathComponent;

    self.unlockSummaryEnabled = lg_bool(d, @"unlockSummaryEnabled", YES);

    self.alarmArmedPref = lg_bool(d, @"alarmArmed", NO);
    self.autoArmOnChargeLock = lg_bool(d, @"autoArmOnChargeLock", NO);
    self.unplugTriggerEnabled = lg_bool(d, @"unplugTriggerEnabled", YES);
    self.motionTriggerEnabled = lg_bool(d, @"motionTriggerEnabled", YES);

    NSInteger sens = lg_int(d, @"motionSensitivity", LockGuardMotionSensitivityMedium, 0, 2);
    self.motionSensitivity = (LockGuardMotionSensitivity)sens;

    self.armDelaySec = lg_int(d, @"armDelaySec", 5, 0, 15);
    self.alarmFlashTorch = lg_bool(d, @"alarmFlashTorch", YES);
    self.alarmMaxDurationSec = lg_int(d, @"alarmMaxDurationSec", 60, 10, 180);
    self.volumeShortcutArm = lg_bool(d, @"volumeShortcutArm", NO);
    self.blockCCWhileArmed = lg_bool(d, @"blockCCWhileArmed", YES);
    self.blockPowerDownWhileArmed = lg_bool(d, @"blockPowerDownWhileArmed", YES);
}

- (void)setAlarmArmedPref:(BOOL)armed {
    _alarmArmedPref = armed;
    @try {
        NSMutableDictionary *d = [LockGuardLoadPreferencesDictionary() mutableCopy];
        if (![d isKindOfClass:[NSMutableDictionary class]]) {
            d = [NSMutableDictionary dictionary];
        }
        d[@"alarmArmed"] = @(armed);
        [d writeToFile:kLockGuardPrefsPath atomically:YES];
        chmod(kLockGuardPrefsPath.fileSystemRepresentation, 0644);

        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kLockGuardPrefsDomain];
        [defaults setPersistentDomain:d forName:kLockGuardPrefsDomain];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
}

@end
