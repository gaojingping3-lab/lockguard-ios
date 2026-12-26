#import <Foundation/Foundation.h>

typedef void (^LockGuardCaptureCompletion)(NSInteger savedCount, NSString *errorDetail);
typedef void (^LockGuardVideoCompletion)(BOOL success, double recordedDurationSec, NSString *statusText);

@interface LockGuardCapture : NSObject

@property (atomic, assign, readonly) BOOL isCapturing;
@property (atomic, assign, readonly) BOOL isRecordingVideo;

+ (instancetype)sharedCapture;

- (void)captureBurstForReason:(NSString *)reasonTag
                        count:(NSInteger)photoCount
                   intervalMs:(NSInteger)intervalMs
                 initialDelay:(NSTimeInterval)initialDelay
        allowPermissionPrompt:(BOOL)allowPermissionPrompt
                   completion:(LockGuardCaptureCompletion)completion;

- (void)recordSilentVideoToPath:(NSString *)outputPath
                    durationSec:(NSInteger)durationSec
                      reasonTag:(NSString *)reasonTag
          allowPermissionPrompt:(BOOL)allowPermissionPrompt
                     completion:(LockGuardVideoCompletion)completion;

- (void)stopVideoRecordingIfActive;

- (void)flushPendingPhotosIfNeeded;
- (NSInteger)pendingPhotosCount;

@end
