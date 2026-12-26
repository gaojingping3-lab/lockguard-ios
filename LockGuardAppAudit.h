#import <Foundation/Foundation.h>

@interface LockGuardAppAudit : NSObject

@property (nonatomic, assign, readonly) BOOL isAuditing;

+ (instancetype)sharedAudit;

- (void)startAuditForIncidentID:(NSString *)incidentID durationSec:(NSInteger)durationSec;
- (void)stopAuditWithReason:(NSString *)endedReason;

@end
