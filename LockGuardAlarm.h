#import <Foundation/Foundation.h>

@interface LockGuardAlarm : NSObject

@property (nonatomic, assign, readonly) BOOL isAlarming;

+ (instancetype)sharedAlarm;

- (void)startAlarmWithMaxDuration:(NSTimeInterval)maxDuration
                       flashTorch:(BOOL)flashTorch
                  torchStartDelay:(NSTimeInterval)torchStartDelay;
- (void)stopAlarm;
- (void)testAlarmForDuration:(NSTimeInterval)duration;

@end
