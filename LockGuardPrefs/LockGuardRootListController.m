#import "LockGuardRootListController.h"
#import "LockGuardAppPickerController.h"
#import "LockGuardVaultController.h"
#import <CoreFoundation/CoreFoundation.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <Preferences/PSSpecifier.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString *const kPrefsDomain = @"com.axs.lockguard";
static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.axs.lockguard.plist";
static NSString *const kEventLogPath = @"/var/mobile/Library/LockGuard.events.plist";
static NSString *const kPrefsNotify = @"com.axs.lockguard.prefs.changed";

@implementation LockGuardRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"锁屏守护 LockGuard";
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissKeyboard)];
    tap.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:tap];
}

- (void)dismissKeyboard {
    [self.view endEditing:YES];
}

- (NSMutableDictionary *)loadMutablePrefs {
    NSMutableDictionary *settings = [[NSDictionary dictionaryWithContentsOfFile:kPrefsPath] mutableCopy];
    if (![settings isKindOfClass:[NSMutableDictionary class]]) {
        settings = [NSMutableDictionary dictionary];
    }
    return settings;
}

- (BOOL)isBiometricPrefsProtectionEnabled {
    NSDictionary *settings = [self loadMutablePrefs];
    id val = settings[@"biometricProtectPrefs"];
    return val ? [val boolValue] : YES;
}

- (void)authenticateBiometricsOnlyWithReason:(NSString *)reason
                                  completion:(void (^)(BOOL success, NSString *errorMsg))completion {
    LAContext *ctx = [[LAContext alloc] init];
    ctx.localizedFallbackTitle = @"";

    NSError *canEvalErr = nil;
    if (![ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&canEvalErr]) {
        NSString *msg = canEvalErr.localizedDescription.length > 0
            ? canEvalErr.localizedDescription
            : @"当前设备未启用面容 ID / 触控 ID，无法通过生物识别验证。";
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, msg);
            });
        }
        return;
    }

    [ctx evaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
        localizedReason:(reason.length > 0 ? reason : @"请验证面容 ID 以继续")
                  reply:^(BOOL success, NSError * _Nullable error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(success, error.localizedDescription);
            }
        });
    }];
}

- (void)showAlertTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)savePrefsDict:(NSDictionary *)settings notification:(NSString *)notif {
    [settings writeToFile:kPrefsPath atomically:YES];

    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kPrefsDomain];
    [defaults setPersistentDomain:settings forName:kPrefsDomain];
    [defaults synchronize];

    if (notif.length > 0) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)notif,
                                             NULL,
                                             NULL,
                                             true);
    }
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) {
        return [specifier propertyForKey:@"default"];
    }
    NSDictionary *filePrefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    if (filePrefs && filePrefs[key] != nil) {
        return filePrefs[key];
    }
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kPrefsDomain];
    NSDictionary *domainPrefs = [defaults persistentDomainForName:kPrefsDomain];
    if (domainPrefs && domainPrefs[key] != nil) {
        return domainPrefs[key];
    }
    return [specifier propertyForKey:@"default"];
}

- (void)applyPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) {
        return;
    }
    NSMutableDictionary *settings = [self loadMutablePrefs];
    if (value != nil) {
        settings[key] = value;
    } else {
        [settings removeObjectForKey:key];
    }
    NSString *notif = [specifier propertyForKey:@"PostNotification"] ?: kPrefsNotify;
    [self savePrefsDict:settings notification:notif];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) {
        return;
    }

    // Protect disabling core security switches with Face-ID-only authentication
    BOOL isProtectedDisable = ([self isBiometricPrefsProtectionEnabled] &&
                               [value isKindOfClass:[NSNumber class]] &&
                               ![value boolValue] &&
                               ([key isEqualToString:@"enabled"] ||
                                [key isEqualToString:@"passcodeUnlockVideoEnabled"] ||
                                [key isEqualToString:@"appShieldEnabled"] ||
                                [key isEqualToString:@"biometricProtectPrefs"]));

    if (isProtectedDisable) {
        [self authenticateBiometricsOnlyWithReason:@"关闭核心防盗保护需要验证面容 ID"
                                        completion:^(BOOL success, NSString *errorMsg) {
            if (success) {
                [self applyPreferenceValue:value specifier:specifier];
            } else {
                [self reloadSpecifier:specifier animated:YES];
            }
        }];
        return;
    }

    [self applyPreferenceValue:value specifier:specifier];
}

- (void)postDarwinCommand:(NSString *)name {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)name,
                                         NULL,
                                         NULL,
                                         true);
}

#pragma mark - Biometric-Only Evidence Vault & High-Risk App Picker

- (void)openVaultTapped {
    [self.view endEditing:YES];
    [self authenticateBiometricsOnlyWithReason:@"查看 LockGuard 证据保险箱需要验证面容 ID（禁止密码回退）"
                                    completion:^(BOOL success, NSString *errorMsg) {
        if (success) {
            LockGuardVaultController *vc = [[LockGuardVaultController alloc] init];
            [self.navigationController pushViewController:vc animated:YES];
        } else {
            [self showAlertTitle:@"验证未通过"
                         message:@"证据保险箱仅允许本人通过面容 ID 打开，无法使用锁屏密码替代。"];
        }
    }];
}

- (void)openAppPickerTapped {
    [self.view endEditing:YES];
    void (^openPicker)(void) = ^{
        LockGuardAppPickerController *vc = [[LockGuardAppPickerController alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
    };

    if ([self isBiometricPrefsProtectionEnabled]) {
        [self authenticateBiometricsOnlyWithReason:@"管理高危保护软件列表需要验证面容 ID"
                                        completion:^(BOOL success, NSString *errorMsg) {
            if (success) {
                openPicker();
            } else {
                [self showAlertTitle:@"验证未通过"
                             message:@"仅本人通过面容 ID 才能修改受保护的高危软件列表。"];
            }
        }];
    } else {
        openPicker();
    }
}

#pragma mark - Native Files Folder Picker

- (void)pickFolderTapped {
    [self.view endEditing:YES];
    UIDocumentPickerViewController *picker = nil;
    if (@available(iOS 14.0, *)) {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
    } else {
        picker = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.folder"] inMode:UIDocumentPickerModeOpen];
    }
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    picker.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) {
        return;
    }
    BOOL accessed = [url startAccessingSecurityScopedResource];
    NSString *path = url.path ?: @"";
    NSString *display = url.lastPathComponent.length > 0 ? url.lastPathComponent : path;
    if (accessed) {
        [url stopAccessingSecurityScopedResource];
    }

    if (path.length == 0) {
        return;
    }

    NSMutableDictionary *settings = [self loadMutablePrefs];
    settings[@"customFolderPath"] = path;
    settings[@"customFolderDisplay"] = display;
    [self savePrefsDict:settings notification:kPrefsNotify];

    [self showAlertTitle:@"已设置保存位置"
                 message:[NSString stringWithFormat:@"抓取的照片将保存到文件夹：\n%@\n\n路径：\n%@", display, path]];
}

- (void)resetFolderTapped {
    [self.view endEditing:YES];
    NSMutableDictionary *settings = [self loadMutablePrefs];
    [settings removeObjectForKey:@"customFolderPath"];
    [settings removeObjectForKey:@"customFolderDisplay"];
    [self savePrefsDict:settings notification:kPrefsNotify];

    [self showAlertTitle:@"已恢复默认位置"
                 message:@"照片将保存到「我的 iPhone」下你设置的文件夹名（默认：防盗抓拍）。"];
}

#pragma mark - Test & Log Actions

- (void)testCaptureTapped {
    [self.view endEditing:YES];
    [self postDarwinCommand:@"com.axs.lockguard.cmd.testCapture"];
}

- (void)testVideoTapped {
    [self.view endEditing:YES];
    [self postDarwinCommand:@"com.axs.lockguard.cmd.testVideo"];
}

- (void)testAppShieldTapped {
    [self.view endEditing:YES];
    [self postDarwinCommand:@"com.axs.lockguard.cmd.testAppShield"];
}

- (void)testAlarmTapped {
    [self.view endEditing:YES];
    [self postDarwinCommand:@"com.axs.lockguard.cmd.testAlarm"];
}

- (void)flushPendingTapped {
    [self.view endEditing:YES];
    [self postDarwinCommand:@"com.axs.lockguard.cmd.flushPending"];
    [self showAlertTitle:@"已发送补传指令"
                 message:@"如有锁屏期间暂存的待写入相册照片，将立即补传至指定相簿。"];
}

- (void)viewEventLogTapped {
    [self.view endEditing:YES];
    NSArray *events = [NSArray arrayWithContentsOfFile:kEventLogPath];
    NSString *message = nil;
    if (![events isKindOfClass:[NSArray class]] || events.count == 0) {
        message = @"暂无拦截记录。";
    } else {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        NSInteger limit = MIN((NSInteger)events.count, 20);
        for (NSInteger i = 0; i < limit; i++) {
            NSDictionary *item = events[i];
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSString *time = item[@"time"] ?: @"--";
            NSString *reason = item[@"reason"] ?: @"事件";
            NSInteger photos = [item[@"photos"] integerValue];
            NSString *detail = item[@"detail"] ?: @"";
            if (photos > 0) {
                [lines addObject:[NSString stringWithFormat:@"[%@] %@ · 抓拍%ld张 (%@)", time, reason, (long)photos, detail]];
            } else {
                [lines addObject:[NSString stringWithFormat:@"[%@] %@ (%@)", time, reason, detail]];
            }
        }
        message = [lines componentsJoinedByString:@"\n"];
    }

    [self showAlertTitle:@"最近拦截记录" message:message];
}

- (void)clearEventLogTapped {
    [self.view endEditing:YES];
    void (^doClear)(void) = ^{
        [[NSFileManager defaultManager] removeItemAtPath:kEventLogPath error:nil];
        [self showAlertTitle:@"已清空" message:@"拦截记录已全部清除。"];
    };

    if ([self isBiometricPrefsProtectionEnabled]) {
        [self authenticateBiometricsOnlyWithReason:@"清空拦截记录需要验证面容 ID"
                                        completion:^(BOOL success, NSString *errorMsg) {
            if (success) {
                doClear();
            } else {
                [self showAlertTitle:@"验证未通过" message:@"仅本人通过面容 ID 才能清空记录。"];
            }
        }];
    } else {
        doClear();
    }
}

@end
