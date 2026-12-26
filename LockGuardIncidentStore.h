#import <Foundation/Foundation.h>

@interface LockGuardIncidentStore : NSObject

+ (instancetype)sharedStore;

- (void)ensureVaultDirectoryExists;
- (NSString *)createIncidentWithReason:(NSString *)reason
                             maxRetain:(NSInteger)maxRetain
                          videoPathOut:(NSString **)videoPathOut;

- (void)updateIncidentID:(NSString *)incidentID
           videoFilename:(NSString *)videoFilename
        videoDurationSec:(double)durationSec
             videoStatus:(NSString *)videoStatus;

- (void)updateIncidentID:(NSString *)incidentID
                appTrail:(NSArray<NSDictionary *> *)appTrail
             endedReason:(NSString *)endedReason;

- (void)pruneToMaxCount:(NSInteger)maxRetain;

@end
