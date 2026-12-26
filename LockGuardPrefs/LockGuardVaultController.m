#import "LockGuardVaultController.h"
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#include <sys/stat.h>

static NSString *const kVaultDir = @"/var/mobile/Library/Application Support/.LockGuardVault";
static NSString *const kVaultManifestPath = @"/var/mobile/Library/Application Support/.LockGuardVault/incidents.plist";

@interface LockGuardVaultController ()
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *incidents;
@end

@implementation LockGuardVaultController

- (instancetype)init {
    if (@available(iOS 13.0, *)) {
        self = [super initWithStyle:UITableViewStyleInsetGrouped];
    } else {
        self = [super initWithStyle:UITableViewStyleGrouped];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"证据保险箱";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"清空"
                                                                              style:UIBarButtonItemStylePlain
                                                                             target:self
                                                                             action:@selector(clearAllTapped)];
    [self reloadIncidents];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadIncidents];
}

- (void)reloadIncidents {
    NSArray *arr = [NSArray arrayWithContentsOfFile:kVaultManifestPath];
    if ([arr isKindOfClass:[NSArray class]]) {
        self.incidents = [arr mutableCopy];
    } else {
        self.incidents = [NSMutableArray array];
    }
    self.navigationItem.rightBarButtonItem.enabled = (self.incidents.count > 0);
    [self.tableView reloadData];
}

- (void)saveIncidents {
    @try {
        [self.incidents writeToFile:kVaultManifestPath atomically:YES];
        chmod(kVaultManifestPath.fileSystemRepresentation, 0666);
    } @catch (NSException *exception) {
    }
}

- (NSString *)videoPathForIncident:(NSDictionary *)incident {
    NSString *videoFile = incident[@"videoFile"];
    if (![videoFile isKindOfClass:[NSString class]] || videoFile.length == 0) {
        return nil;
    }
    NSString *fullPath = [kVaultDir stringByAppendingPathComponent:videoFile];
    if ([[NSFileManager defaultManager] fileExistsAtPath:fullPath]) {
        return fullPath;
    }
    return nil;
}

- (NSString *)shortTrailSummaryForIncident:(NSDictionary *)incident {
    NSArray *trail = incident[@"appTrail"];
    if (![trail isKindOfClass:[NSArray class]] || trail.count == 0) {
        return @"未打开第三方软件";
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSInteger limit = MIN((NSInteger)trail.count, 3);
    for (NSInteger i = 0; i < limit; i++) {
        NSDictionary *e = trail[i];
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = e[@"name"] ?: @"应用";
        NSInteger sec = [e[@"durationSec"] integerValue];
        [parts addObject:[NSString stringWithFormat:@"%@(%ld秒)", name, (long)MAX(1, sec)]];
    }
    NSString *joined = [parts componentsJoinedByString:@" → "];
    if ((NSInteger)trail.count > limit) {
        joined = [joined stringByAppendingFormat:@" 等%ld个", (long)trail.count];
    }
    return joined;
}

- (NSString *)detailedDescriptionForIncident:(NSDictionary *)incident {
    NSString *timeStr = incident[@"timeDisplay"] ?: @"--";
    NSString *reason = incident[@"reason"] ?: @"异常解锁";
    NSString *videoStatus = incident[@"videoStatus"] ?: @"无录像";
    NSString *ended = incident[@"endedReason"] ?: @"";

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"时间：%@", timeStr]];
    [lines addObject:[NSString stringWithFormat:@"触发：%@", reason]];
    [lines addObject:[NSString stringWithFormat:@"录像：%@", videoStatus]];
    if (ended.length > 0) {
        [lines addObject:[NSString stringWithFormat:@"轨迹状态：%@", ended]];
    }

    NSArray *trail = incident[@"appTrail"];
    if ([trail isKindOfClass:[NSArray class]] && trail.count > 0) {
        [lines addObject:@"\n打开过的软件时间线："];
        for (NSDictionary *e in trail) {
            if (![e isKindOfClass:[NSDictionary class]]) continue;
            NSString *t = e[@"time"] ?: @"--:--:--";
            NSString *name = e[@"name"] ?: (e[@"bundleID"] ?: @"未知应用");
            NSInteger sec = MAX(1, [e[@"durationSec"] integerValue]);
            [lines addObject:[NSString stringWithFormat:@"• %@  %@（%ld秒）", t, name, (long)sec]];
        }
    } else {
        [lines addObject:@"\n追踪窗口内未检测到打开第三方软件。"];
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (void)playVideoAtPath:(NSString *)path {
    if (path.length == 0) {
        return;
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    AVPlayer *player = [AVPlayer playerWithURL:url];
    AVPlayerViewController *playerVC = [[AVPlayerViewController alloc] init];
    playerVC.player = player;
    [self presentViewController:playerVC animated:YES completion:^{
        [player play];
    }];
}

- (void)deleteIncidentAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.incidents.count) {
        return;
    }
    NSDictionary *item = self.incidents[index];
    NSString *videoPath = [self videoPathForIncident:item];
    if (videoPath.length > 0) {
        [[NSFileManager defaultManager] removeItemAtPath:videoPath error:nil];
    }
    [self.incidents removeObjectAtIndex:index];
    [self saveIncidents];
    self.navigationItem.rightBarButtonItem.enabled = (self.incidents.count > 0);
    [self.tableView reloadData];
}

- (void)clearAllTapped {
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"清空证据保险箱？"
                                                                     message:@"将永久删除所有隐藏录像与软件访问轨迹档案，无法恢复。"
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"全部清空" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSDictionary *item in self.incidents) {
            NSString *vp = [self videoPathForIncident:item];
            if (vp.length > 0) {
                [fm removeItemAtPath:vp error:nil];
            }
        }
        [self.incidents removeAllObjects];
        [self saveIncidents];
        self.navigationItem.rightBarButtonItem.enabled = NO;
        [self.tableView reloadData];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

#pragma mark - UITableViewDataSource & Delegate

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX(1, (NSInteger)self.incidents.count);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"所有档案仅保存在私有隐藏目录，绝不进入系统相册。超出设定保留条数时自动清理最旧档案。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const cellID = @"LockGuardVaultCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellID];
    }

    if (self.incidents.count == 0) {
        cell.textLabel.text = @"暂无入侵档案";
        cell.detailTextLabel.text = @"发生面容失败后密码解锁（或点击测试静默录像）后，档案会出现在这里。";
        cell.detailTextLabel.numberOfLines = 0;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    NSDictionary *item = self.incidents[indexPath.row];
    NSString *timeStr = item[@"timeDisplay"] ?: @"--";
    NSString *reason = item[@"reason"] ?: @"异常解锁";
    NSString *videoStatus = item[@"videoStatus"] ?: @"无录像";
    NSString *trailSummary = [self shortTrailSummaryForIncident:item];

    cell.textLabel.text = [NSString stringWithFormat:@"%@  %@", timeStr, reason];
    cell.textLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightSemibold];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", videoStatus, trailSummary];
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.incidents.count == 0) {
        return;
    }

    NSDictionary *item = self.incidents[indexPath.row];
    NSString *videoPath = [self videoPathForIncident:item];
    NSString *detailMsg = [self detailedDescriptionForIncident:item];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"入侵档案详情"
                                                                   message:detailMsg
                                                            preferredStyle:UIAlertControllerStyleAlert];
    if (videoPath.length > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"播放前置静默录像"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction * _Nonnull action) {
            [self playVideoAtPath:videoPath];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除此档案"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self deleteIncidentAtIndex:indexPath.row];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"关闭"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

@end
