#import "LockGuardDaemonHook.h"
#import "LockGuardConfig.h"
#import <objc/message.h>
#import <objc/runtime.h>

static BOOL (*LockGuardOrigHasBackgroundCameraAccess)(id self, SEL _cmd);
static BOOL LockGuardIOS17RenamedClientActive = NO;

static BOOL LockGuardDaemonIsEnabledFromPlist(void) {
    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kLockGuardPrefsPath];
        if ([prefs isKindOfClass:[NSDictionary class]] && prefs[@"enabled"] != nil) {
            return [prefs[@"enabled"] boolValue];
        }
    } @catch (NSException *exception) {
    }
    return YES;
}

static BOOL LockGuardHookedHasBackgroundCameraAccess(id self, SEL _cmd) {
    @try {
        SEL appIDSel = NSSelectorFromString(@"applicationID");
        if ([self respondsToSelector:appIDSel]) {
            NSString *appID = ((id (*)(id, SEL))objc_msgSend)(self, appIDSel);
            if ([appID isEqualToString:@"com.apple.springboard"] && LockGuardDaemonIsEnabledFromPlist()) {
                // On iOS 17+ (FigCaptureClientApplicationStateMonitorClient), cameracaptured checks/caches
                // background camera access for SpringBoard before state.plist updates — matching AxsYinCamera's
                // proven iOS 17 compat path, always allow when enabled.
                if (LockGuardIOS17RenamedClientActive) {
                    return YES;
                }
                if (LockGuardReadRuntimeCapturingState()) {
                    return YES;
                }
            }
        }
    } @catch (NSException *exception) {
    }
    return LockGuardOrigHasBackgroundCameraAccess ? LockGuardOrigHasBackgroundCameraAccess(self, _cmd) : NO;
}

@interface LockGuardDaemonHook ()
@property (nonatomic, assign) BOOL installed;
@end

@implementation LockGuardDaemonHook

+ (instancetype)sharedHook {
    static LockGuardDaemonHook *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (BOOL)hookClassNamed:(NSString *)className {
    Class targetClass = objc_getClass(className.UTF8String);
    if (!targetClass) {
        return NO;
    }
    Method method = class_getInstanceMethod(targetClass, NSSelectorFromString(@"hasBackgroundCameraAccess"));
    if (!method) {
        return NO;
    }
    if (!LockGuardOrigHasBackgroundCameraAccess) {
        LockGuardOrigHasBackgroundCameraAccess = (BOOL (*)(id, SEL))method_setImplementation(
            method, (IMP)LockGuardHookedHasBackgroundCameraAccess
        );
    } else {
        method_setImplementation(method, (IMP)LockGuardHookedHasBackgroundCameraAccess);
    }
    return YES;
}

- (void)install {
    if (self.installed) {
        return;
    }
    @try {
        NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/CMCapture.framework"];
        if (bundle) {
            NSError *error = nil;
            [bundle loadAndReturnError:&error];
        }

        BOOL hOld = [self hookClassNamed:@"FigCaptureClientSessionMonitorClient"];
        BOOL hNew = [self hookClassNamed:@"FigCaptureClientApplicationStateMonitorClient"];
        if (hNew) {
            LockGuardIOS17RenamedClientActive = YES;
        }
        self.installed = (hOld || hNew);
    } @catch (NSException *exception) {
    }
}

@end
