#import <Foundation/Foundation.h>

typedef void (^LockGuardCaptureCompletion)(NSInteger savedCount, NSString *errorDetail);

@interface LockGuardCapture : NSObject

@property (nonatomic, assign, readonly) BOOL isCapturing;

+ (instancetype)sharedCapture;

- (void)captureBurstForReason:(NSString *)reasonTag
                        count:(NSInteger)photoCount
                   intervalMs:(NSInteger)intervalMs
                 initialDelay:(NSTimeInterval)initialDelay
        allowPermissionPrompt:(BOOL)allowPermissionPrompt
                   completion:(LockGuardCaptureCompletion)completion;

- (void)flushPendingPhotosIfNeeded;
- (NSInteger)pendingPhotosCount;

@end
