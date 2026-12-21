#import "LockGuardRootListController.h"
#import <CoreFoundation/CoreFoundation.h>
#import <Preferences/PSSpecifier.h>

static NSString *const kPrefsDomain = @"com.axs.lockguard";
static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.axs.lockguard.plist";
static NSString *const kEventLogPath = @"/var/mobile/Library/LockGuard.events.plist";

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

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) {
        return;
    }
    NSMutableDictionary *settings = [[NSDictionary dictionaryWithContentsOfFile:kPrefsPath] mutableCopy];
    if (![settings isKindOfClass:[NSMutableDictionary class]]) {
        settings = [NSMutableDictionary dictionary];
    }
    if (value != nil) {
        settings[key] = value;
    } else {
        [settings removeObjectForKey:key];
    }
    [settings writeToFile:kPrefsPath atomically:YES];

    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kPrefsDomain];
    [defaults setPersistentDomain:settings forName:kPrefsDomain];
    [defaults synchronize];

    NSString *notif = [specifier propertyForKey:@"PostNotification"];
    if (notif.length > 0) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)notif,
                                             NULL,
                                             NULL,
                                             true);
    }
}

- (void)postDarwinCommand:(NSString *)name {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)name,
                                         NULL,
                                         NULL,
                                         true);
}

- (void)testCaptureTapped {
    [self.view endEditing:YES];
    [self postDarwinCommand:@"com.axs.lockguard.cmd.testCapture"];
}

- (void)testAlarmTapped {
    [self.view endEditing:YES];
    [self postDarwinCommand:@"com.axs.lockguard.cmd.testAlarm"];
}

- (void)flushPendingTapped {
    [self.view endEditing:YES];
    [self postDarwinCommand:@"com.axs.lockguard.cmd.flushPending"];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已发送补传指令"
                                                                   message:@"如有锁屏期间暂存的待写入相册照片，将立即补传至指定相簿。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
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

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"最近拦截记录"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)clearEventLogTapped {
    [self.view endEditing:YES];
    [[NSFileManager defaultManager] removeItemAtPath:kEventLogPath error:nil];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已清空"
                                                                   message:@"拦截记录已全部清除。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
