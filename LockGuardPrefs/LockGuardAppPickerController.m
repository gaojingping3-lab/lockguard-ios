#import "LockGuardAppPickerController.h"
#import <CoreFoundation/CoreFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString *const kPrefsDomain = @"com.axs.lockguard";
static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.axs.lockguard.plist";
static NSString *const kPrefsNotify = @"com.axs.lockguard.prefs.changed";

@interface LockGuardAppPickerController ()
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, NSString *> *> *allApps;
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, NSString *> *> *filteredApps;
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedBundleIDs;
@property (nonatomic, strong) UISearchController *searchController;
@end

@implementation LockGuardAppPickerController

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
    self.title = @"选择高危保护软件";

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"搜索软件名称或包名（如 微信、照片）";
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    [self loadSelectedBundleIDs];
    [self loadInstalledApps];
    [self applyFilter];
}

- (void)loadSelectedBundleIDs {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    id raw = prefs[@"protectedAppBundleIDs"];
    if ([raw isKindOfClass:[NSArray class]]) {
        self.selectedBundleIDs = [NSMutableSet setWithArray:(NSArray *)raw];
    } else {
        self.selectedBundleIDs = [NSMutableSet setWithArray:@[
            @"com.apple.mobileslideshow",
            @"com.tencent.xin",
        ]];
    }
}

- (void)persistSelectedBundleIDs {
    NSMutableDictionary *settings = [[NSDictionary dictionaryWithContentsOfFile:kPrefsPath] mutableCopy];
    if (![settings isKindOfClass:[NSMutableDictionary class]]) {
        settings = [NSMutableDictionary dictionary];
    }
    NSArray<NSString *> *sorted = [[self.selectedBundleIDs allObjects] sortedArrayUsingSelector:@selector(compare:)];
    settings[@"protectedAppBundleIDs"] = sorted;
    [settings writeToFile:kPrefsPath atomically:YES];

    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kPrefsDomain];
    [defaults setPersistentDomain:settings forName:kPrefsDomain];
    [defaults synchronize];

    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kPrefsNotify,
                                         NULL,
                                         NULL,
                                         true);
}

- (void)loadInstalledApps {
    NSSet<NSString *> *keySystemApps = [NSSet setWithArray:@[
        @"com.apple.mobileslideshow",
        @"com.apple.mobilenotes",
        @"com.apple.MobileSMS",
        @"com.apple.mobilemail",
        @"com.apple.DocumentsApp",
        @"com.apple.Preferences",
        @"com.apple.Passwords",
        @"com.apple.mobilephone",
        @"com.apple.mobilesafari",
        @"com.apple.Health",
        @"com.apple.Passbook",
    ]];

    NSMutableDictionary<NSString *, NSString *> *appMap = [NSMutableDictionary dictionary];

    @try {
        Class wsCls = objc_getClass("LSApplicationWorkspace");
        SEL defSel = NSSelectorFromString(@"defaultWorkspace");
        SEL allSel = NSSelectorFromString(@"allInstalledApplications");
        if (wsCls && [wsCls respondsToSelector:defSel]) {
            id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, defSel);
            if (ws && [ws respondsToSelector:allSel]) {
                NSArray *proxies = ((id (*)(id, SEL))objc_msgSend)(ws, allSel);
                SEL bidSel = NSSelectorFromString(@"applicationIdentifier");
                SEL bidFallbackSel = NSSelectorFromString(@"bundleIdentifier");
                SEL typeSel = NSSelectorFromString(@"applicationType");
                SEL nameSel = NSSelectorFromString(@"localizedName");
                SEL tagsSel = NSSelectorFromString(@"appTags");

                for (id proxy in proxies) {
                    NSString *bid = nil;
                    if ([proxy respondsToSelector:bidSel]) {
                        bid = ((id (*)(id, SEL))objc_msgSend)(proxy, bidSel);
                    } else if ([proxy respondsToSelector:bidFallbackSel]) {
                        bid = ((id (*)(id, SEL))objc_msgSend)(proxy, bidFallbackSel);
                    }
                    if (![bid isKindOfClass:[NSString class]] || bid.length == 0) {
                        continue;
                    }
                    if ([bid isEqualToString:@"com.apple.springboard"]) {
                        continue;
                    }

                    NSString *appType = nil;
                    if ([proxy respondsToSelector:typeSel]) {
                        appType = ((id (*)(id, SEL))objc_msgSend)(proxy, typeSel);
                    }
                    BOOL isUser = ([appType isKindOfClass:[NSString class]] && [appType isEqualToString:@"User"]);
                    BOOL isKeySystem = [keySystemApps containsObject:bid];
                    BOOL isAlreadySelected = [self.selectedBundleIDs containsObject:bid];
                    if (!isUser && !isKeySystem && !isAlreadySelected) {
                        continue;
                    }

                    if (!isKeySystem && !isAlreadySelected && [proxy respondsToSelector:tagsSel]) {
                        NSArray *tags = ((id (*)(id, SEL))objc_msgSend)(proxy, tagsSel);
                        if ([tags isKindOfClass:[NSArray class]] && [tags containsObject:@"hidden"]) {
                            continue;
                        }
                    }

                    NSString *name = nil;
                    if ([proxy respondsToSelector:nameSel]) {
                        name = ((id (*)(id, SEL))objc_msgSend)(proxy, nameSel);
                    }
                    if (![name isKindOfClass:[NSString class]] || name.length == 0) {
                        name = bid;
                    }
                    appMap[bid] = name;
                }
            }
        }
    } @catch (NSException *exception) {
    }

    // Ensure key privacy apps appear even if workspace query is restricted
    NSDictionary<NSString *, NSString *> *fallbackNames = @{
        @"com.apple.mobileslideshow": @"照片",
        @"com.apple.mobilenotes": @"备忘录",
        @"com.apple.MobileSMS": @"信息",
        @"com.apple.mobilemail": @"邮件",
        @"com.apple.DocumentsApp": @"文件",
        @"com.apple.Preferences": @"设置",
        @"com.tencent.xin": @"微信",
    };
    for (NSString *bid in fallbackNames) {
        if (!appMap[bid]) {
            appMap[bid] = fallbackNames[bid];
        }
    }

    NSMutableArray<NSDictionary<NSString *, NSString *> *> *list = [NSMutableArray arrayWithCapacity:appMap.count];
    for (NSString *bid in appMap) {
        [list addObject:@{@"bundleID": bid, @"name": appMap[bid]}];
    }

    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL selA = [self.selectedBundleIDs containsObject:a[@"bundleID"]];
        BOOL selB = [self.selectedBundleIDs containsObject:b[@"bundleID"]];
        if (selA != selB) {
            return selA ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];

    self.allApps = list;
}

- (void)applyFilter {
    NSString *query = [self.searchController.searchBar.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
    if (query.length == 0) {
        self.filteredApps = self.allApps;
    } else {
        NSMutableArray *matched = [NSMutableArray array];
        for (NSDictionary *item in self.allApps) {
            NSString *name = [item[@"name"] lowercaseString] ?: @"";
            NSString *bid = [item[@"bundleID"] lowercaseString] ?: @"";
            if ([name containsString:query] || [bid containsString:query]) {
                [matched addObject:item];
            }
        }
        self.filteredApps = matched;
    }
    [self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self applyFilter];
}

#pragma mark - UITableViewDataSource & Delegate

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.filteredApps.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return [NSString stringWithFormat:@"已勾选 %lu 个高危保护软件（已选排在最前）", (unsigned long)self.selectedBundleIDs.count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"平时你本人刷 Face ID 解锁手机时，以上软件全部无感直开；仅在“面容失败后用密码解锁”的可疑会话里触发拦截。全程不向目标 App 注入代码。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const cellID = @"LockGuardAppPickerCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellID];
    }

    NSDictionary *item = self.filteredApps[indexPath.row];
    NSString *bid = item[@"bundleID"];
    NSString *name = item[@"name"];

    cell.textLabel.text = name;
    cell.textLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightMedium];
    cell.detailTextLabel.text = bid;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = [self.selectedBundleIDs containsObject:bid]
        ? UITableViewCellAccessoryCheckmark
        : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *item = self.filteredApps[indexPath.row];
    NSString *bid = item[@"bundleID"];
    if (bid.length == 0) {
        return;
    }

    if ([self.selectedBundleIDs containsObject:bid]) {
        [self.selectedBundleIDs removeObject:bid];
    } else {
        [self.selectedBundleIDs addObject:bid];
    }

    [self persistSelectedBundleIDs];
    [tableView reloadData];
}

@end
