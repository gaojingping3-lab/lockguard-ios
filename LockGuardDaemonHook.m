#import "LockGuardDaemonHook.h"
#import "LockGuardConfig.h"
#import <objc/message.h>
#import <objc/runtime.h>

static BOOL (*LockGuardOrigHasBackgroundCameraAccess)(id self, SEL _cmd);

static BOOL LockGuardHookedHasBackgroundCameraAccess(id self, SEL _cmd) {
    @try {
        NSDictionary *prefs = LockGuardLoadPreferencesDictionary();
        BOOL enabled = prefs[@"enabled"] ? [prefs[@"enabled"] boolValue] : YES;
        if (enabled && LockGuardReadRuntimeCapturingState()) {
            SEL appIDSel = NSSelectorFromString(@"applicationID");
            if ([self respondsToSelector:appIDSel]) {
                NSString *appID = ((id (*)(id, SEL))objc_msgSend)(self, appIDSel);
                if ([appID isEqualToString:@"com.apple.springboard"]) {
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

- (void)install {
    if (self.installed) {
        return;
    }
    @try {
        NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/CMCapture.framework"];
        if (!bundle) {
            return;
        }
        NSError *error = nil;
        [bundle loadAndReturnError:&error];

        Class targetClass = objc_getClass("FigCaptureClientSessionMonitorClient");
        if (!targetClass) {
            targetClass = objc_getClass("FigCaptureClientApplicationStateMonitorClient");
        }
        if (!targetClass) {
            return;
        }
        Method method = class_getInstanceMethod(targetClass, NSSelectorFromString(@"hasBackgroundCameraAccess"));
        if (!method) {
            return;
        }
        LockGuardOrigHasBackgroundCameraAccess = (BOOL (*)(id, SEL))method_setImplementation(
            method, (IMP)LockGuardHookedHasBackgroundCameraAccess
        );
        self.installed = YES;
    } @catch (NSException *exception) {
    }
}

@end
