#import <Foundation/Foundation.h>

@interface LockGuardAppShield : NSObject

@property (nonatomic, assign, readonly) BOOL isGuardActive;

+ (instancetype)sharedShield;

- (void)activateSuspiciousSessionGuard;
- (void)deactivateGuard;
- (void)handleDeviceLocked;
- (void)triggerTestShieldPreview;

@end
