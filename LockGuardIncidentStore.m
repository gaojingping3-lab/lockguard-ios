#import "LockGuardIncidentStore.h"
#import "LockGuardConfig.h"
#include <sys/stat.h>

@interface LockGuardIncidentStore ()
@property (nonatomic, strong) dispatch_queue_t storeQueue;
@end

@implementation LockGuardIncidentStore

+ (instancetype)sharedStore {
    static LockGuardIncidentStore *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _storeQueue = dispatch_queue_create("com.axs.lockguard.vault", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)ensureVaultDirectoryExistsLocked {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:kLockGuardVaultDir]) {
            [fm createDirectoryAtPath:kLockGuardVaultDir
          withIntermediateDirectories:YES
                           attributes:nil
                                error:nil];
        }
        chmod(kLockGuardVaultDir.fileSystemRepresentation, 0777);
    } @catch (NSException *exception) {
    }
}

- (void)ensureVaultDirectoryExists {
    dispatch_sync(self.storeQueue, ^{
        [self ensureVaultDirectoryExistsLocked];
    });
}

- (NSMutableArray<NSDictionary *> *)loadManifestLocked {
    NSArray *arr = [NSArray arrayWithContentsOfFile:kLockGuardVaultManifestPath];
    if ([arr isKindOfClass:[NSArray class]]) {
        return [arr mutableCopy];
    }
    return [NSMutableArray array];
}

- (void)saveManifestLocked:(NSArray<NSDictionary *> *)list {
    @try {
        [self ensureVaultDirectoryExistsLocked];
        [list writeToFile:kLockGuardVaultManifestPath atomically:YES];
        chmod(kLockGuardVaultManifestPath.fileSystemRepresentation, 0666);
    } @catch (NSException *exception) {
    }
}

- (void)pruneManifestLocked:(NSMutableArray<NSDictionary *> *)list maxRetain:(NSInteger)maxRetain {
    NSInteger limit = MAX(5, MIN(50, maxRetain));
    NSFileManager *fm = [NSFileManager defaultManager];
    while ((NSInteger)list.count > limit) {
        NSDictionary *oldest = list.lastObject;
        if ([oldest isKindOfClass:[NSDictionary class]]) {
            NSString *videoFile = oldest[@"videoFile"];
            if ([videoFile isKindOfClass:[NSString class]] && videoFile.length > 0) {
                NSString *fullPath = [kLockGuardVaultDir stringByAppendingPathComponent:videoFile];
                [fm removeItemAtPath:fullPath error:nil];
            }
        }
        [list removeLastObject];
    }
}

- (NSString *)createIncidentWithReason:(NSString *)reason
                             maxRetain:(NSInteger)maxRetain
                          videoPathOut:(NSString **)videoPathOut {
    __block NSString *incidentID = nil;
    __block NSString *videoFullPath = nil;

    dispatch_sync(self.storeQueue, ^{
        [self ensureVaultDirectoryExistsLocked];

        static NSDateFormatter *idFmt = nil;
        static NSDateFormatter *dispFmt = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            idFmt = [[NSDateFormatter alloc] init];
            idFmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            idFmt.dateFormat = @"yyyyMMdd_HHmmss";

            dispFmt = [[NSDateFormatter alloc] init];
            dispFmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            dispFmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        });

        NSDate *now = [NSDate date];
        NSString *randSuffix = [[NSUUID UUID].UUIDString substringToIndex:4].lowercaseString;
        incidentID = [NSString stringWithFormat:@"%@_%@", [idFmt stringFromDate:now], randSuffix];
        NSString *videoFilename = [NSString stringWithFormat:@"%@.mp4", incidentID];
        videoFullPath = [kLockGuardVaultDir stringByAppendingPathComponent:videoFilename];

        NSDictionary *record = @{
            @"id": incidentID,
            @"startedAt": @([now timeIntervalSince1970]),
            @"timeDisplay": [dispFmt stringFromDate:now],
            @"reason": reason ?: @"面容失败后密码解锁",
            @"videoFile": @"",
            @"videoDurationSec": @(0),
            @"videoStatus": @"正在静默录制...",
            @"appTrail": @[],
            @"endedReason": @"进行中",
        };

        NSMutableArray<NSDictionary *> *list = [self loadManifestLocked];
        [list insertObject:record atIndex:0];
        [self pruneManifestLocked:list maxRetain:maxRetain];
        [self saveManifestLocked:list];
    });

    if (videoPathOut) {
        *videoPathOut = videoFullPath;
    }
    return incidentID;
}

- (void)updateIncidentID:(NSString *)incidentID
           videoFilename:(NSString *)videoFilename
        videoDurationSec:(double)durationSec
             videoStatus:(NSString *)videoStatus {
    if (incidentID.length == 0) {
        return;
    }
    dispatch_async(self.storeQueue, ^{
        NSMutableArray<NSDictionary *> *list = [self loadManifestLocked];
        for (NSUInteger i = 0; i < list.count; i++) {
            NSDictionary *item = list[i];
            if ([item isKindOfClass:[NSDictionary class]] && [item[@"id"] isEqualToString:incidentID]) {
                NSMutableDictionary *mut = [item mutableCopy];
                mut[@"videoFile"] = videoFilename ?: @"";
                mut[@"videoDurationSec"] = @(MAX(0.0, durationSec));
                mut[@"videoStatus"] = videoStatus ?: @"";
                list[i] = mut;
                [self saveManifestLocked:list];
                break;
            }
        }
    });
}

- (void)updateIncidentID:(NSString *)incidentID
                appTrail:(NSArray<NSDictionary *> *)appTrail
             endedReason:(NSString *)endedReason {
    if (incidentID.length == 0) {
        return;
    }
    NSArray<NSDictionary *> *trailCopy = [appTrail copy] ?: @[];
    NSString *reasonCopy = [endedReason copy] ?: @"";
    dispatch_async(self.storeQueue, ^{
        NSMutableArray<NSDictionary *> *list = [self loadManifestLocked];
        for (NSUInteger i = 0; i < list.count; i++) {
            NSDictionary *item = list[i];
            if ([item isKindOfClass:[NSDictionary class]] && [item[@"id"] isEqualToString:incidentID]) {
                NSMutableDictionary *mut = [item mutableCopy];
                mut[@"appTrail"] = trailCopy;
                if (reasonCopy.length > 0) {
                    mut[@"endedReason"] = reasonCopy;
                }
                list[i] = mut;
                [self saveManifestLocked:list];
                break;
            }
        }
    });
}

- (void)pruneToMaxCount:(NSInteger)maxRetain {
    dispatch_async(self.storeQueue, ^{
        NSMutableArray<NSDictionary *> *list = [self loadManifestLocked];
        NSUInteger before = list.count;
        [self pruneManifestLocked:list maxRetain:maxRetain];
        if (list.count != before) {
            [self saveManifestLocked:list];
        }
    });
}

@end
