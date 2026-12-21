#import <Foundation/Foundation.h>

@interface LockGuardDaemonHook : NSObject
+ (instancetype)sharedHook;
- (void)install;
@end
