//
//  WQCache.m
//  WQ Files cache cleaner
//  GPL-3.0-or-later.
//

#import "WQCache.h"
#import "WQDir.h"
#import "WQUI.h"
#import "WQScanTask.h"
#import "WQScanJournal.h"
#import "WQAccess.h"
#import "WQLaunchServices.h"
#import "WQCacheSafety.h"
#import "WQAccessSafety.h"

#import <errno.h>
#import <sys/stat.h>
#import <sys/xattr.h>

#pragma mark - Cache cleaner

// Where iOS keeps crash and diagnostic reports: mobile's Library (the paths
// in the OS's own code), and the osanalytics system group as a fallback.
// That folder doesn't exist on iOS 27.0.1, which made Crash Logs "limited".
static NSArray<NSString *> *WQCacheCrashLogCandidates(void)
{
    // iOS 15-18 have no worse_query, and the osanalytics system group is
    // outside its reach on iOS 26. Trying them there costs a grant that
    // cannot succeed, so the section is left out as the README describes.
    if (!WQCacheCrashLogsReachableForVersion(NSProcessInfo.processInfo.operatingSystemVersion.majorVersion)) return @[];
    return @[@"/private/var/mobile/Library/Logs/CrashReporter",
             @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.osanalytics/Library/Logs/CrashReporter"];
}

@interface WQCacheTargetRecord : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *relativePath;
@property (nonatomic) BOOL existed;
@property (nonatomic) BOOL identityKnown;
@property (nonatomic) dev_t device;
@property (nonatomic) ino_t inode;
@property (nonatomic) mode_t mode;
@end
@implementation WQCacheTargetRecord
@end

@interface WQCacheItem : NSObject
@property (nonatomic, copy) NSString *name;        // app name or "Crash Logs"
@property (nonatomic, copy) NSString *bundleID;    // for the icon; nil for logs
@property (nonatomic, copy) NSArray<NSString *> *targets;  // dirs to purge
@property (nonatomic) unsigned long long cacheBytes;
@property (nonatomic) unsigned long long tempBytes;
@property (nonatomic) BOOL cacheKnown;
@property (nonatomic) BOOL tempKnown;
@property (nonatomic) BOOL limited;
@property (nonatomic) BOOL crashLogs;
@property (nonatomic) BOOL wasExcluded;   // so including it again can select it
@property (nonatomic, copy) NSString *containerPath;
@property (nonatomic) BOOL containerIdentityKnown;
@property (nonatomic) dev_t containerDevice;
@property (nonatomic) ino_t containerInode;
@property (nonatomic) mode_t containerMode;
@property (nonatomic, copy) NSArray<WQCacheTargetRecord *> *targetRecords;
@property (nonatomic) BOOL selected;
@property (nonatomic, readonly) unsigned long long bytes;
// A folder/file added from the file browser: its path in the container.
@property (nonatomic, copy) NSString *customRelative;
@property (nonatomic) BOOL customIsFile;
@property (nonatomic) BOOL customAutoSelect;   // selected like caches
@end
@implementation WQCacheItem
- (unsigned long long)bytes { return self.cacheBytes + self.tempBytes; }
@end

// The rows that are counted and cleaned (review de650ed): a custom target
// inside another row of the same app in `items` (the app's caches and tmp,
// or another custom folder) is left out, its bytes are in that row's
// already. Targets saved before overlaps were refused can still overlap.
static NSArray<WQCacheItem *> *WQCacheWithoutCovered(NSArray<WQCacheItem *> *items)
{
    NSMutableArray<WQCacheItem *> *kept = [NSMutableArray new];
    for (WQCacheItem *item in items) {
        BOOL covered = NO;
        if (item.customRelative) {
            for (WQCacheItem *other in items) {
                if (other == item || other.crashLogs || ![other.containerPath isEqualToString:item.containerPath]) continue;
                if (!other.customRelative) {
                    for (NSString *folder in WQCacheBuiltInRelatives())
                        if (WQCacheRelativeInside(item.customRelative, folder)) covered = YES;
                } else if (![other.customRelative isEqualToString:item.customRelative] &&
                           WQCacheRelativeInside(item.customRelative, other.customRelative)) {
                    covered = YES;
                }
                if (covered) break;
            }
        }
        if (!covered) [kept addObject:item];
    }
    return kept;
}

static void WQCacheSelectionCategories(NSArray<WQCacheItem *> *items,
                                       BOOL *hasApps,
                                       BOOL *hasCrashLogs,
                                       NSUInteger *appCount)
{
    BOOL apps = NO, crashLogs = NO;
    NSUInteger count = 0;
    for (WQCacheItem *item in items) {
        if (item.crashLogs) {
            crashLogs = YES;
        } else if (!item.customRelative) {
            apps = YES;
            count++;
        }
    }
    if (hasApps) *hasApps = apps;
    if (hasCrashLogs) *hasCrashLogs = crashLogs;
    if (appCount) *appCount = count;
}

static NSString *WQCacheConfirmationScope(NSArray<WQCacheItem *> *items)
{
    BOOL hasApps = NO, hasCrashLogs = NO;
    NSUInteger appCount = 0;
    WQCacheSelectionCategories(items, &hasApps, &hasCrashLogs, &appCount);
    if (hasApps && hasCrashLogs) {
        return WQLocalizedFormat(appCount == 1
                ? @"Delete Library/Caches and tmp for %lu app, plus Crash Logs"
                : @"Delete Library/Caches and tmp for %lu apps, plus Crash Logs",
                (unsigned long)appCount);
    }
    if (hasApps) {
        return WQLocalizedFormat(appCount == 1
                ? @"Delete Library/Caches and tmp for %lu app"
                : @"Delete Library/Caches and tmp for %lu apps",
                (unsigned long)appCount);
    }
    if (hasCrashLogs) return WQLocalized(@"Delete Crash Logs");
    return WQLocalized(@"Delete the selected cache targets");
}

static NSString *WQCacheFooterScope(NSArray<WQCacheItem *> *items)
{
    BOOL hasApps = NO, hasCrashLogs = NO;
    WQCacheSelectionCategories(items, &hasApps, &hasCrashLogs, NULL);
    if (hasApps && hasCrashLogs) {
        return WQLocalized(@"Clears each selected app's Library/Caches and tmp, and deletes selected Crash Logs. Apps rebuild their caches as you use them; some keep offline content (music, maps, downloads) there and will download it again. No backup is kept.");
    }
    if (hasApps) {
        return WQLocalized(@"Clears each selected app's Library/Caches and tmp. Apps rebuild their caches as you use them; some keep offline content (music, maps, downloads) there and will download it again. No backup is kept.");
    }
    if (hasCrashLogs) return WQLocalized(@"Deletes selected Crash Logs. This cannot be undone. No backup is kept.");
    return WQLocalized(@"Select app caches or Crash Logs to see the deletion scope. No backup is kept.");
}

// Keep app identity alongside the relative path when several apps have
// identically named custom targets.
static NSString *WQCacheCustomPaths(NSArray<WQCacheItem *> *items)
{
    NSMutableArray *paths = [NSMutableArray new];
    for (WQCacheItem *item in items) {
        if (!item.customRelative.length) continue;
        NSString *owner = item.bundleID.length ? item.bundleID : item.name;
        [paths addObject:owner.length ? [NSString stringWithFormat:@"%@ · %@", owner, item.customRelative]
                                      : item.customRelative];
    }
    return [paths componentsJoinedByString:@"\n"];
}

typedef NS_ENUM(NSInteger, WQCacheMeasurementState) {
    WQCacheMeasurementMissing,
    WQCacheMeasurementKnown,
    WQCacheMeasurementLimited,
    WQCacheMeasurementCancelled,
};

static WQCacheMeasurementState WQCacheMeasureDirectory(NSString *path, NSString *taskID,
                                                        WQScanCancellation *cancellation,
                                                        unsigned long long *bytes)
{
    unsigned long long total = 0;
    WQMeasureResult result = wq_measure_tree_resumable(path, @"clean", taskID, cancellation, &total, ^(void (^work)(void)) { wq_scan_read(work); });
    switch (result) {
        case WQMeasureResultMissing:
            return WQCacheMeasurementMissing;
        case WQMeasureResultKnown:
            if (bytes) *bytes = total;
            return WQCacheMeasurementKnown;
        case WQMeasureResultCancelled:
            return WQCacheMeasurementCancelled;
        case WQMeasureResultLimited:
            wq_log(@"cache scan: limited tree measurement for %@", path);
            return WQCacheMeasurementLimited;
    }
    return WQCacheMeasurementLimited;
}

typedef NS_ENUM(NSInteger, WQCachePathState) {
    WQCachePathMissing,
    WQCachePathExisting,
    WQCachePathInaccessible,
};

static WQCachePathState WQCacheInspectPath(NSString *path, struct stat *st)
{
    if (wq_stat(path, st)) return WQCachePathExisting;
    struct stat direct = {0};
    if (lstat(path.fileSystemRepresentation, &direct) == 0) {
        if (st) *st = direct;
        return WQCachePathExisting;
    }
    if (errno == ENOENT || errno == ENOTDIR) return WQCachePathMissing;
    return WQCachePathInaccessible;
}

static WQCacheTargetRecord *WQCacheTargetRecordForPath(NSString *path, NSString *relativePath)
{
    WQCacheTargetRecord *record = [WQCacheTargetRecord new];
    record.path = path;
    record.relativePath = relativePath;
    struct stat st = {0};
    WQCachePathState state = WQCacheInspectPath(path, &st);
    if (state == WQCachePathExisting) {
        record.existed = YES;
        record.identityKnown = YES;
        record.device = st.st_dev;
        record.inode = st.st_ino;
        record.mode = st.st_mode & S_IFMT;
    }
    return record;
}

static void WQCacheCaptureContainerIdentity(WQCacheItem *item)
{
    struct stat st = {0};
    if (item.containerPath.length && wq_stat(item.containerPath, &st) && S_ISDIR(st.st_mode)) {
        item.containerIdentityKnown = YES;
        item.containerDevice = st.st_dev;
        item.containerInode = st.st_ino;
        item.containerMode = st.st_mode & S_IFMT;
    }
}

static BOOL WQCacheRecordIdentityMatches(WQCacheTargetRecord *record, NSString **reason)
{
    struct stat st = {0};
    WQCachePathState state = WQCacheInspectPath(record.path, &st);
    if (!record.existed) {
        if (state == WQCachePathMissing) return YES;
        if (reason) *reason = WQLocalizedFormat(@"%@ appeared after the scan", record.path);
        return NO;
    }
    if (state != WQCachePathExisting || !record.identityKnown ||
        st.st_dev != record.device || st.st_ino != record.inode ||
        (st.st_mode & S_IFMT) != record.mode) {
        if (reason) *reason = WQLocalizedFormat(@"%@ changed after the scan", record.path);
        return NO;
    }
    return YES;
}

// One of the known crash log folders, spelled exactly, with no link on the
// way and resolving to itself. (Compared without stringByStandardizingPath:
// that drops "/private" only when it can check the path, so the comparison
// with realpath's spelling depended on access.)
static BOOL WQCacheCrashPathIsSafe(NSString *path)
{
    return [WQCacheCrashLogCandidates() containsObject:path] &&
           WQCacheSafetyHasNoSymlinkAncestry(path, YES) &&
           [WQCacheSafetyCanonicalPath(path) isEqualToString:path];
}

// Why the crash-log path check failed, for the Log: the first ancestor that
// can't be checked or is a link, or the canonical spelling it resolves to.
static NSString *WQCacheCrashPathProblem(NSString *path)
{
    NSString *prefix = @"/";
    for (NSString *part in [path.pathComponents subarrayWithRange:NSMakeRange(1, path.pathComponents.count - 1)]) {
        prefix = [prefix stringByAppendingPathComponent:part];
        struct stat st = {0};
        if (lstat(prefix.fileSystemRepresentation, &st) != 0)
            return [NSString stringWithFormat:@"lstat %@: %s (errno %d)", prefix, strerror(errno), errno];
        if (S_ISLNK(st.st_mode)) return [NSString stringWithFormat:@"%@ is a symbolic link", prefix];
    }
    return [NSString stringWithFormat:@"resolves to %@", WQCacheSafetyCanonicalPath(path)];
}

#pragma mark Custom targets

static NSString *const kWQCacheCustomTargetsPref = @"WQCleanerCustomTargets";

static NSArray<NSDictionary *> *wq_cache_custom_targets(void)
{
    NSMutableArray *out = [NSMutableArray new];
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:kWQCacheCustomTargetsPref];
    if (![stored isKindOfClass:NSArray.class]) return out;
    for (id t in stored)
        if ([t isKindOfClass:NSDictionary.class] && [t[@"bundle"] isKindOfClass:NSString.class] &&
            [(NSString *)t[@"bundle"] length] && WQCacheCustomRelativeValid(t[@"path"])) [out addObject:t];
    return out;
}

NSString *const WQCacheCustomTargetsChangedNotification = @"WQCacheCustomTargetsChanged";

static void wq_cache_custom_targets_changed(void)
{
    dispatch_block_t post = ^{
        [NSNotificationCenter.defaultCenter postNotificationName:WQCacheCustomTargetsChangedNotification object:nil];
    };
    if (NSThread.isMainThread) post(); else dispatch_async(dispatch_get_main_queue(), post);
}

// The stored entry for an app's target, or nil when it isn't configured.
static NSDictionary *wq_cache_custom_target_find(NSString *bundleID, NSString *relative)
{
    if (!bundleID.length || !relative.length) return nil;
    for (NSDictionary *t in wq_cache_custom_targets())
        if ([t[@"bundle"] isEqualToString:bundleID] && [t[@"path"] isEqualToString:relative]) return t;
    return nil;
}

BOOL wq_cache_custom_target_contains(NSString *bundleID, NSString *relative)
{
    return wq_cache_custom_target_find(bundleID, relative) != nil;
}

NSDictionary *wq_cache_custom_target_for_path(NSString *path)
{
    NSString *container = nil;
    NSString *relative = WQCacheCustomRelativeForPath(path, &container);
    if (!relative) return nil;
    NSArray<NSDictionary *> *sameRelative = [wq_cache_custom_targets() filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(NSDictionary *t, NSDictionary *__unused b) { return [t[@"path"] isEqualToString:relative]; }]];
    for (NSDictionary *t in sameRelative)
        if ([t[@"container"] isEqual:container]) return t;
    if (!sameRelative.count) return nil;
    // A reinstalled app has a new folder: the entry is the app's, so it is
    // found by the app's identifier (as the scan does). Called for menus on
    // the main thread: only what answers at once, no access request.
    char buf[512];
    ssize_t len = getxattr(container.fileSystemRepresentation, "com.apple.containermanager.identifier", buf, sizeof(buf) - 1, 0, 0);
    NSString *bundle = nil;
    if (len > 0) { buf[len] = 0; bundle = [NSString stringWithUTF8String:buf]; }
    if (!bundle.length && wq_display_names_loaded()) bundle = wq_bundle_id_for_container(container);
    if (!bundle.length) return nil;
    for (NSDictionary *t in sameRelative)
        if ([t[@"bundle"] isEqualToString:bundle]) return t;
    return nil;
}

NSString *wq_cache_custom_target_overlap(NSString *bundleID, NSString *relative, BOOL *builtIn)
{
    NSMutableArray<NSString *> *others = [NSMutableArray new];
    for (NSDictionary *t in wq_cache_custom_targets())
        if ([t[@"bundle"] isEqualToString:bundleID] && ![t[@"path"] isEqualToString:relative]) [others addObject:t[@"path"]];
    return WQCacheCustomOverlap(relative, others, builtIn);
}

void wq_cache_custom_target_add(NSString *bundleID, NSString *appName, NSString *container, NSString *relative, BOOL isFile,
                                BOOL autoSelect)
{
    if (!bundleID.length || !WQCacheCustomRelativeValid(relative) || wq_cache_custom_target_contains(bundleID, relative)) return;
    if (wq_cache_custom_target_overlap(bundleID, relative, NULL)) return;   // the add flow explains it
    NSMutableArray *targets = [wq_cache_custom_targets() mutableCopy];
    [targets addObject:@{@"bundle": bundleID, @"app": appName ?: bundleID, @"container": container ?: @"",
                         @"path": relative, @"file": @(isFile), @"auto": @(autoSelect)}];
    [NSUserDefaults.standardUserDefaults setObject:targets forKey:kWQCacheCustomTargetsPref];
    wq_log(@"cache cleaner: added %@ of %@", relative, bundleID);
    wq_cache_custom_targets_changed();
}

void wq_cache_custom_target_set_auto_select(NSString *bundleID, NSString *relative, BOOL autoSelect)
{
    NSMutableArray *targets = [NSMutableArray new];
    for (NSDictionary *t in wq_cache_custom_targets()) {
        if ([t[@"bundle"] isEqualToString:bundleID] && [t[@"path"] isEqualToString:relative]) {
            NSMutableDictionary *changed = [t mutableCopy];
            changed[@"auto"] = @(autoSelect);
            [targets addObject:changed];
        } else [targets addObject:t];
    }
    [NSUserDefaults.standardUserDefaults setObject:targets forKey:kWQCacheCustomTargetsPref];
    wq_cache_custom_targets_changed();
}

void wq_cache_custom_target_remove(NSString *bundleID, NSString *relative)
{
    NSMutableArray *targets = [NSMutableArray new];
    for (NSDictionary *t in wq_cache_custom_targets())
        if (!([t[@"bundle"] isEqualToString:bundleID] && [t[@"path"] isEqualToString:relative])) [targets addObject:t];
    [NSUserDefaults.standardUserDefaults setObject:targets forKey:kWQCacheCustomTargetsPref];
    wq_log(@"cache cleaner: removed %@ of %@", relative, bundleID);
    wq_cache_custom_targets_changed();
}

// Deletes the scanned file of a custom target: through its no-follow parent,
// only while it is still the same regular file.
static BOOL WQCacheDeleteCustomFile(WQCacheTargetRecord *record, unsigned long long *freed)
{
    if (!record.existed) return YES;
    int parent = WQOpenDirectoryNoLinks(record.path.stringByDeletingLastPathComponent);
    if (parent < 0) return errno == ENOENT;
    const char *name = record.path.lastPathComponent.fileSystemRepresentation;
    struct stat st = {0};
    BOOL ok = YES;
    if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISREG(st.st_mode) || st.st_dev != record.device || st.st_ino != record.inode) ok = NO;
        else if (unlinkat(parent, name, 0) == 0) { if (freed) *freed += wq_allocated_size(&st); }
        else ok = NO;
    } else ok = errno == ENOENT;
    close(parent);
    return ok;
}

static BOOL WQCacheValidateItem(WQCacheItem *item, NSString **reason)
{
    if (item.limited) {
        if (reason) *reason = WQLocalized(@"the scan had limited access");
        return NO;
    }
    if (item.crashLogs) {
        // One record per crash log folder that opened (up to both known ones).
        NSUInteger count = item.targetRecords.count;
        if (!count || count != item.targets.count || count > WQCacheCrashLogCandidates().count) {
            if (reason) *reason = WQLocalized(@"the crash-log target is not the expected canonical directory");
            return NO;
        }
        for (NSUInteger n = 0; n < count; n++) {
            NSString *target = item.targets[n];
            BOOL safe = [target isEqualToString:item.targetRecords[n].path] &&
                (WQCacheCrashPathIsSafe(target) || (wq_grant(target) && WQCacheCrashPathIsSafe(target)));
            if (!safe) {
                if (reason) *reason = WQLocalized(@"the crash-log target is not the expected canonical directory");
                return NO;
            }
            if (!WQCacheRecordIdentityMatches(item.targetRecords[n], reason)) return NO;
        }
        return YES;
    }
    if (item.customRelative) {
        if (!WQCacheCustomRelativeValid(item.customRelative) || item.targetRecords.count != 1 || item.targets.count != 1 ||
            ![item.targets[0] isEqualToString:item.targetRecords[0].path] ||
            ![item.targetRecords[0].relativePath isEqualToString:item.customRelative]) {
            if (reason) *reason = WQLocalized(@"the scanned cache targets are incomplete");
            return NO;
        }
        // Checked right before cleaning: a target removed since the scan
        // (Files → Remove from Cache Cleaner) is never emptied (review de650ed).
        if (!wq_cache_custom_target_contains(item.bundleID, item.customRelative)) {
            if (reason) *reason = WQLocalizedFormat(@"%@ was removed from the Cache Cleaner", item.customRelative);
            return NO;
        }
    } else if (item.targetRecords.count != 2 || item.targets.count != 2 ||
        ![item.targets[0] isEqualToString:item.targetRecords[0].path] ||
        ![item.targets[1] isEqualToString:item.targetRecords[1].path]) {
        if (reason) *reason = WQLocalized(@"the scanned cache targets are incomplete");
        return NO;
    }
    if (!item.containerIdentityKnown || !WQCacheSafetyHasNoSymlinkAncestry(item.containerPath, NO)) {
        if (reason) *reason = WQLocalized(@"the app container identity or ancestry is unavailable");
        return NO;
    }
    struct stat container = {0};
    if (WQCacheInspectPath(item.containerPath, &container) != WQCachePathExisting ||
        !S_ISDIR(container.st_mode) || container.st_dev != item.containerDevice ||
        container.st_ino != item.containerInode || (container.st_mode & S_IFMT) != item.containerMode) {
        if (reason) *reason = WQLocalizedFormat(@"%@ changed after the scan", item.name);
        return NO;
    }
    NSString *label = wq_container_label(item.containerPath);
    if (!item.bundleID.length || ![label isEqualToString:item.bundleID]) {
        if (reason) *reason = WQLocalizedFormat(@"%@ no longer has the scanned container identity", item.name);
        return NO;
    }
    for (WQCacheTargetRecord *record in item.targetRecords) {
        if (!WQCacheSafetyTargetMatchesContainer(record.path, item.containerPath, record.relativePath)) {
            if (reason) *reason = WQLocalizedFormat(@"%@ has unsafe path ancestry", record.path);
            return NO;
        }
        if (!WQCacheRecordIdentityMatches(record, reason)) return NO;
    }
    return YES;
}

// Row: selection circle, icon, name with "cache · temp" below, size in a
// fixed right-hand column so long names never push it out.
@interface WQCleanerCell : UITableViewCell
@property (nonatomic, strong) UIImageView *checkView, *iconView;
@property (nonatomic, strong) UILabel *nameLabel, *detailLabel, *sizeLabel;
@end

@implementation WQCleanerCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        _checkView = [UIImageView new];
        _checkView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView = [UIImageView new];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.layer.cornerRadius = 8;
        _iconView.layer.cornerCurve = kCACornerCurveContinuous;
        _iconView.clipsToBounds = YES;
        _nameLabel = [UILabel new];
        _nameLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _detailLabel = [UILabel new];
        _detailLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        _detailLabel.textColor = UIColor.secondaryLabelColor;
        _detailLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _sizeLabel = [UILabel new];
        _sizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
        // Trailing edge in both layout directions.
        _sizeLabel.textAlignment = [UIView userInterfaceLayoutDirectionForSemanticContentAttribute:self.semanticContentAttribute]
            == UIUserInterfaceLayoutDirectionRightToLeft ? NSTextAlignmentLeft : NSTextAlignmentRight;
        for (UIView *v in @[_checkView, _iconView, _nameLabel, _detailLabel, _sizeLabel]) {
            v.translatesAutoresizingMaskIntoConstraints = NO;
            [self.contentView addSubview:v];
        }
        [_sizeLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [_sizeLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        UILayoutGuide *m = self.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [_checkView.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
            [_checkView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_checkView.widthAnchor constraintEqualToConstant:24],
            [_checkView.heightAnchor constraintEqualToConstant:24],
            [_iconView.leadingAnchor constraintEqualToAnchor:_checkView.trailingAnchor constant:12],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:36],
            [_iconView.heightAnchor constraintEqualToConstant:36],
            [_sizeLabel.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
            [_sizeLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_sizeLabel.widthAnchor constraintGreaterThanOrEqualToConstant:76],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:12],
            [_nameLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_sizeLabel.leadingAnchor constant:-8],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:11],
            [_detailLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_sizeLabel.leadingAnchor constant:-8],
            [_detailLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2],
            [_detailLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-11],
        ]];
    }
    return self;
}

@end

// Summary card: reclaimable total, a bar for the selected share, status.
@interface WQSummaryCell : UITableViewCell
@property (nonatomic, strong) UILabel *captionLabel, *totalLabel, *statusLabel;
@property (nonatomic, strong) UIProgressView *bar;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@end

@implementation WQSummaryCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        _captionLabel = [UILabel new];
        _captionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        _captionLabel.textColor = UIColor.secondaryLabelColor;
        _totalLabel = [UILabel new];
        _totalLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleLargeTitle]
                            scaledFontForFont:[UIFont systemFontOfSize:34 weight:UIFontWeightBold]];
        _totalLabel.adjustsFontForContentSizeCategory = YES;
        _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _bar.progressTintColor = UIColor.systemBlueColor;
        _statusLabel = [UILabel new];
        _statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        _statusLabel.textColor = UIColor.secondaryLabelColor;
        _statusLabel.numberOfLines = 0;
        _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _spinner.hidesWhenStopped = YES;
        UIStackView *captionRow = [[UIStackView alloc] initWithArrangedSubviews:@[_captionLabel, _spinner]];
        captionRow.spacing = 8;
        captionRow.alignment = UIStackViewAlignmentCenter;
        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[captionRow, _totalLabel, _bar, _statusLabel]];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 6;
        [stack setCustomSpacing:10 afterView:_totalLabel];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:stack];
        UILayoutGuide *m = self.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
            [stack.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
            [stack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:14],
            [stack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-14],
        ]];
    }
    return self;
}

@end

// Names a row across scans (the items themselves are rebuilt each time).
static NSString *WQCacheSelectionKey(WQCacheItem *item)
{
    return [NSString stringWithFormat:@"%@\n%@\n%@\n%d", item.containerPath ?: @"", item.bundleID ?: @"",
            item.customRelative ?: @"", (int)item.crashLogs];
}

@implementation WQCacheCleanerViewController {
    WQScanTask *_scanTask;
    NSDictionary *_shownScanResult;
    BOOL _selectNextResult;   // the scan finishing right now ran on this screen
    // Rows the user unchecked by hand. A rescan that starts on its own (after
    // 10 minutes, after cleaning) must not check them again; a pull to
    // refresh starts over.
    NSMutableSet<NSString *> *_handDeselected;
    BOOL _resumeScan;

    NSArray<WQCacheItem *> *_items;
    NSArray<WQCacheItem *> *_visibleItems;
    NSString *_query;
    NSString *_status;   // scan / clean progress, nil when idle
    NSString *_listNote; // what the navigation prompt would say, where the tab bar covers it
    NSString *_result;   // last clean result
    BOOL _scanning, _cleaning, _cleanRequiresRescan;
    // A refresh asked for while cleaning runs once the cleaning has ended:
    // a scan must not replace the list (or the Stop button) under it.
    BOOL _refreshAfterClean, _rescanAfterClean;
    WQScanCancellation *_scanCancellation;
    WQScanCancellation *_cleanCancellation;
    NSUInteger _scanGeneration;
    float _scanProgress;   // 0…1 while scanning
    unsigned long long _scanBytes;   // found so far while scanning
}

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }


- (NSDictionary *)snapshotRows:(NSArray<WQCacheItem *> *)rows note:(NSString *)note
{
    NSMutableArray *saved = [NSMutableArray new];
    for (WQCacheItem *item in rows) {
        NSMutableDictionary *encoded = [WQScanEncode(item, @[@"name", @"bundleID", @"containerPath", @"cacheBytes", @"tempBytes", @"cacheKnown", @"tempKnown", @"limited", @"crashLogs", @"containerIdentityKnown", @"containerDevice", @"containerInode", @"containerMode", @"customRelative", @"customIsFile", @"customAutoSelect"]) mutableCopy];
        NSMutableArray *records = [NSMutableArray new];
        for (WQCacheTargetRecord *record in item.targetRecords)
            [records addObject:WQScanEncode(record, @[@"path", @"relativePath", @"existed", @"identityKnown", @"device", @"inode", @"mode"])];
        encoded[@"records"] = records;
        [saved addObject:encoded];
    }
    return @{@"rows": saved, @"note": note ?: @""};
}

- (void)storeIconsChanged:(NSNotification *)note { (void)note; wq_reload_visible_rows(self.tableView); }

- (void)scanTaskChanged:(NSNotification *__unused)notification
{
    if (_cleaning) return;
    NSDictionary *result = _scanTask.result;
    if (result && result != _shownScanResult) {
        NSMutableArray *rows = [NSMutableArray new];
        for (id encoded in [result[@"rows"] isKindOfClass:NSArray.class] ? result[@"rows"] : @[]) {
            if (![encoded isKindOfClass:NSDictionary.class]) continue;
            WQCacheItem *item = [WQCacheItem new];
            WQScanDecode(item, encoded, @[@"name", @"bundleID", @"containerPath", @"customRelative"], @[@"cacheBytes", @"tempBytes", @"cacheKnown", @"tempKnown", @"limited", @"crashLogs", @"containerIdentityKnown", @"containerDevice", @"containerInode", @"containerMode", @"customIsFile", @"customAutoSelect"]);
            NSMutableArray *records = [NSMutableArray new], *targets = [NSMutableArray new];
            for (id entry in [encoded[@"records"] isKindOfClass:NSArray.class] ? encoded[@"records"] : @[]) {
                if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"path"] isKindOfClass:NSString.class]) continue;
                WQCacheTargetRecord *record = [WQCacheTargetRecord new];
                WQScanDecode(record, entry, @[@"path", @"relativePath"], @[@"existed", @"identityKnown", @"device", @"inode", @"mode"]);
                [records addObject:record]; [targets addObject:record.path];
            }
            item.targetRecords = records;
            item.targets = targets;
            // A custom target removed since this scan is left out; one still
            // there is selected by its current setting, not the scan's.
            if (item.customRelative) {
                NSDictionary *configured = wq_cache_custom_target_find(item.bundleID, item.customRelative);
                if (!configured) continue;
                item.customAutoSelect = [configured[@"auto"] boolValue];
            }
            // A scan that just finished here selects what can be cleaned, as
            // up to 0.9.10 (#67); historical results (restored after a
            // restart, or finished elsewhere) never restore a destructive
            // selection implicitly.
            item.selected = _selectNextResult && !item.limited && (!item.customRelative || item.customAutoSelect) &&
                ![_handDeselected containsObject:WQCacheSelectionKey(item)];
            [rows addObject:item];
        }
        _items = rows;
        _shownScanResult = result;
        _selectNextResult = NO;
        [self rebuildVisibleItems];
    }
    _scanning = _scanTask.running;
    _status = _scanning ? (_scanTask.paused ? WQLocalized(@"Scan paused") :
        (_scanTask.status.length ? WQLocalized(_scanTask.status) : WQLocalized(@"Scan queued; previous results kept"))) :
        (_scanTask.status.length ? WQLocalized(_scanTask.status) :
         // An empty note (a clean scan) is no note: it must not hide the
         // freed space or the selection summary (as in WQApps.m).
         ([result[@"note"] isKindOfClass:NSString.class] && [result[@"note"] length] ? result[@"note"] : nil));
    NSString *prompt = nil;
    // While a scan runs, the date of the last one reads like this scan's:
    // the status row shows the scan instead. Paused, the old results (and
    // their date) are what the list shows, so the line comes back.
    BOOL activelyScanning = _scanning && !_scanTask.paused;
    if (_scanTask.finishedAt && !activelyScanning) {
        NSString *date = [NSDateFormatter localizedStringFromDate:_scanTask.finishedAt dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle];
        prompt = WQLocalizedFormat(@"Last scanned %@ · Pull to refresh", date);
    }
    if (_scanTask.persistenceFailed) prompt = WQLocalized(@"Could not save scan state. Keep WQ Files open.");
    // The iPad's tab bar sits where the prompt is drawn: the list shows it then.
    BOOL covered = wq_tab_bar_covers_prompt(self);
    if (covered) self.navigationItem.prompt = nil;
    else if (prompt || activelyScanning) self.navigationItem.prompt = prompt;
    _listNote = covered ? prompt : nil;
    if (!_scanning) [self.refreshControl endRefreshing];
    [self.tableView reloadData];
    [self updateButtons];
    if (self.navigationController) wq_set_tab_busy(self.navigationController, WQLocalizedNullable(@"Clean"), !_scanTask.running ? WQTabBusyNone : wq_scan_task_waiting(_scanTask) ? WQTabBusyWaiting : WQTabBusyRunning);
}

- (void)toggleScan
{
    if (_scanTask.running) [_scanTask pause];
    else { _resumeScan = YES; [self scan]; }
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = WQLocalizedNullable(@"Cache Cleaner");
    self.tabBarItem.title = WQLocalizedNullable(@"Clean");
    if (wq_prism_enabled()) {
        wq_prism_install_background(self);
        self.tableView.backgroundColor = [UIColor clearColor];
    }
    self.tableView.tableHeaderView = wq_device_header(self.view.bounds.size.width);
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = WQLocalizedNullable(@"Search apps");
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(userRefresh) forControlEvents:UIControlEventValueChanged];
    _scanTask = [WQScanTask taskNamed:@"clean"];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(scanTaskChanged:) name:WQScanTaskChangedNotification object:_scanTask];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(storeIconsChanged:) name:WQStoreIconsChangedNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(excludedAppsChanged) name:WQExcludedAppsChangedNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(customTargetsChanged) name:WQCacheCustomTargetsChangedNotification object:nil];
    // A resized iPad window moves the tab bar between top and bottom, and
    // with it the place for the "Last scanned" line.
    if (@available(iOS 17.0, *)) {
        [self registerForTraitChanges:@[UITraitHorizontalSizeClass.class]
                          withHandler:^(__kindof id<UITraitEnvironment> environment, UITraitCollection *__unused previous) {
            [environment scanTaskChanged:nil];
        }];
    }
    [self scanTaskChanged:nil];
    if (!_scanTask.running && !_scanTask.userPaused && (!_scanTask.result || _scanTask.interrupted)) {
        _resumeScan = _scanTask.interrupted;
        [self scan];
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous
{
    [super traitCollectionDidChange:previous];
    if (previous && previous.horizontalSizeClass != self.traitCollection.horizontalSizeClass)
        [self scanTaskChanged:nil];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self scanTaskChanged:nil];
    // Sizes older than 10 minutes are measured again on their own (the old
    // result stays visible meanwhile); pull to refresh any time.
    NSDate *finished = _scanTask.finishedAt;
    if (!_scanning && !_cleaning && !_scanTask.running && !_scanTask.userPaused && finished && -finished.timeIntervalSinceNow > 600.0)
        [self scan];
}


- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    // Read-only scanning survives navigation; destructive cleaning still stops.
    if (_cleaning) [_cleanCancellation cancel];
}

- (NSArray<WQCacheItem *> *)visibleItems
{
    return _visibleItems ?: @[];
}

- (void)rebuildVisibleItems
{
    // Excluded apps (Settings → Excluded Apps) are neither shown nor cleaned:
    // Clean takes the selected rows, so theirs are deselected here.
    NSMutableArray<WQCacheItem *> *shown = [NSMutableArray new];
    for (WQCacheItem *it in _items) {
        if (!it.crashLogs && wq_app_excluded(it.bundleID)) {
            it.selected = NO;
            it.wasExcluded = YES;
            continue;
        }
        if (_query.length && ![it.name localizedCaseInsensitiveContainsString:_query] &&
            !(it.bundleID && [it.bundleID localizedCaseInsensitiveContainsString:_query])) continue;
        [shown addObject:it];
    }
    _visibleItems = shown;
}

// Files → Add to / Remove from Cache Cleaner, or its selection setting,
// while this screen has results: a removed target's row goes, one switched
// to selecting by hand is no longer selected, and one switched to Always
// Select isn't selected implicitly (only a new scan does that).
- (void)customTargetsChanged
{
    if (_cleaning) return;
    NSMutableArray<WQCacheItem *> *kept = [NSMutableArray new];
    for (WQCacheItem *it in _items) {
        if (it.customRelative) {
            NSDictionary *configured = wq_cache_custom_target_find(it.bundleID, it.customRelative);
            if (!configured) continue;
            BOOL autoSelect = [configured[@"auto"] boolValue];
            if (it.customAutoSelect && !autoSelect) it.selected = NO;
            it.customAutoSelect = autoSelect;
        }
        [kept addObject:it];
    }
    _items = kept;
    [self rebuildVisibleItems];
    [self.tableView reloadData];
    [self updateButtons];   // the only selected row may just have gone
}

- (void)excludedAppsChanged
{
    for (WQCacheItem *it in _items) {
        if (!it.wasExcluded || it.crashLogs || wq_app_excluded(it.bundleID)) continue;
        // Included again: selected as a fresh scan would select it, which
        // keeps a row the user unchecked by hand unchecked (the same rule as
        // in scanTaskChanged).
        it.wasExcluded = NO;
        it.selected = !it.limited && (!it.customRelative || it.customAutoSelect) &&
            ![_handDeselected containsObject:WQCacheSelectionKey(it)];
    }
    [self rebuildVisibleItems];
    [self.tableView reloadData];
    [self updateButtons];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController
{
    _query = [searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    [self rebuildVisibleItems];
    [self.tableView reloadData];
    [self updateButtons];
}

// While scanning, the bar shows how far the scan is; otherwise how much of
// the reclaimable space is selected.
- (void)setStatus:(NSString *)status progress:(float)progress
{
    _scanProgress = MAX(_scanProgress, MIN(1.0f, progress));
    [self setStatus:status];
}

- (void)setStatus:(NSString *)status
{
    if (_scanning && !_cleaning) [_scanTask progress:status generation:_scanTask.generation];
    _status = status;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)updateButtons
{
    // Stop stays while cleaning, whatever else happens.
    if (_cleaning) {
        UIBarButtonItem *stop = [[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Stop") style:UIBarButtonItemStylePlain
                                                                 target:self action:@selector(stopClean)];
        self.navigationItem.rightBarButtonItems = @[stop];
        return;
    }
    if (_scanning || _scanTask.userPaused) {
        self.navigationItem.rightBarButtonItems = @[[[UIBarButtonItem alloc] initWithTitle:WQLocalized(_scanning ? @"Pause Scan" : @"Resume Scan")
            style:UIBarButtonItemStylePlain target:self action:@selector(toggleScan)]];
        return;
    }
    NSUInteger n = 0;
    for (WQCacheItem *it in _items) if (it.selected) n++;
    UIBarButtonItem *clean = [[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Clean") style:wq_primary_button_style()
                                                             target:self action:@selector(confirmClean)];
    clean.enabled = n > 0 && !_cleanRequiresRescan;
    NSArray *visible = self.visibleItems;
    BOOL hasEligible = NO, allVisible = YES;
    for (WQCacheItem *it in visible) {
        if (it.limited || (it.customRelative && !it.customAutoSelect)) continue;
        hasEligible = YES;
        if (!it.selected) allVisible = NO;
    }
    __weak typeof(self) weakSelf = self;
    UIAction *__unused all = [UIAction actionWithTitle:WQLocalizedNullable(@"Select All") image:[UIImage systemImageNamed:@"checkmark.circle"]
                                   identifier:nil handler:^(UIAction *__unused a) { [weakSelf selectWhere:^BOOL(WQCacheItem *__unused it) { return YES; }]; }];
    UIAction *none = [UIAction actionWithTitle:WQLocalizedNullable(@"Select None") image:[UIImage systemImageNamed:@"circle"]
                                    identifier:nil handler:^(UIAction *__unused a) { [weakSelf clearSelection]; }];
    UIAction *invert = [UIAction actionWithTitle:WQLocalizedNullable(@"Invert Selection") image:[UIImage systemImageNamed:@"circle.lefthalf.filled"]
                                    identifier:nil handler:^(UIAction *__unused a) { [weakSelf selectWhere:^BOOL(WQCacheItem *it) { return !it.selected; }]; }];
    if (!hasEligible) invert.attributes = all.attributes = UIMenuElementAttributesDisabled;
    if (!n) none.attributes = UIMenuElementAttributesDisabled;
    UIAction *large = [UIAction actionWithTitle:WQLocalizedNullable(@"Select Large Caches (50 MB+)") image:[UIImage systemImageNamed:@"arrow.up.circle"]
                                     identifier:nil handler:^(UIAction *__unused a) {
        [weakSelf selectWhere:^BOOL(WQCacheItem *__unused it) { return it.bytes >= 50ull * 1000 * 1000; }];
    }];
    all.state = hasEligible && allVisible ? UIMenuElementStateOn : UIMenuElementStateOff;
    UIBarButtonItem *select = [[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Select")
                                                                menu:[UIMenu menuWithChildren:@[all, invert, none, large]]];
    select.enabled = visible.count > 0 || n > 0;
    NSMutableArray<UIBarButtonItem *> *bar = [NSMutableArray arrayWithObjects:clean, select, nil];
    // ⋯ → Delete Crash Logs, on their own and without touching the selection.
    // Only when the row is fully readable and holds something: a limited row
    // (a folder that didn't open) has nothing this could delete for sure.
    WQCacheItem *crash = self.cleanableCrashLogs;
    if (crash && !_cleanRequiresRescan) {
        UIAction *deleteLogs = [UIAction actionWithTitle:WQLocalizedNullable(@"Delete Crash Logs") image:[UIImage systemImageNamed:@"trash"]
                                              identifier:nil handler:^(UIAction *__unused a) { [weakSelf confirmCleanItems:@[crash]]; }];
        deleteLogs.subtitle = wq_size_text(crash.bytes);
        deleteLogs.attributes = UIMenuElementAttributesDestructive;
        NSString *root = crash.targets.firstObject;
        UIAction *show = [UIAction actionWithTitle:WQLocalizedNullable(@"Show Crash Logs in File Browser") image:[UIImage systemImageNamed:@"folder"]
                                        identifier:nil handler:^(UIAction *__unused a) { [weakSelf openFolder:root title:WQLocalizedNullable(@"Crash Logs")]; }];
        UIBarButtonItem *more = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                                                  menu:[UIMenu menuWithChildren:@[deleteLogs, show]]];
        more.accessibilityLabel = WQLocalized(@"More");
        [bar addObject:more];
    }
    self.navigationItem.rightBarButtonItems = bar;
}

// The Crash Logs row, when it can be cleaned on its own: every folder opened
// and measured, and there is something in them.
- (WQCacheItem *)cleanableCrashLogs
{
    for (WQCacheItem *item in _items)
        if (item.crashLogs && !item.limited && item.cacheKnown && item.bytes > 0 && item.targets.count) return item;
    return nil;
}

// Pull to refresh: rescan the containers instead of reusing the shared scan,
// and look for the app name database again if it wasn't found before.
- (void)userRefresh
{
    if (_cleaning) {
        _refreshAfterClean = YES;
        [self.refreshControl endRefreshing];
        return;
    }
    wq_enumerate_invalidate();
    wq_display_names_reset_miss();
    [_handDeselected removeAllObjects];
    [self scan];
}

- (void)noteSelectionByHand:(WQCacheItem *)item
{
    if (!_handDeselected) _handDeselected = [NSMutableSet new];
    if (item.selected) [_handDeselected removeObject:WQCacheSelectionKey(item)];
    else [_handDeselected addObject:WQCacheSelectionKey(item)];
}

// The one refresh after cleaning: the pull to refresh that came in during
// it, a rescan asked for meanwhile, or the rescan the result needs. YES when
// a scan was started.
- (BOOL)rescanAfterClean:(BOOL)needed
{
    BOOL user = _refreshAfterClean, queued = _rescanAfterClean;
    _refreshAfterClean = NO;
    _rescanAfterClean = NO;
    if (!needed && !user && !queued) return NO;
    if (user) {
        wq_enumerate_invalidate();
        wq_display_names_reset_miss();
    }
    [self scan];
    return YES;
}

- (void)scan
{
    if (_cleaning) {
        _rescanAfterClean = YES;
        [self.refreshControl endRefreshing];
        return;
    }
    WQScanCancellation *cancellation = [WQScanCancellation new];
    NSUInteger taskGeneration = [_scanTask beginFresh:!_resumeScan cancel:^{ [cancellation cancel]; }];
    _resumeScan = NO;
    if (!taskGeneration) return;
    NSString *taskID = _scanTask.identifier;
    _scanCancellation = cancellation;
    NSUInteger generation = ++_scanGeneration;
    _scanning = YES;
    _scanProgress = 0;
    _scanBytes = 0;
    _cleanRequiresRescan = NO;
    _result = nil;
    [self updateButtons];
    [self setStatus:WQLocalizedNullable(@"Scan queued; previous results kept")];
    dispatch_async(wq_scan_queue(), ^{
        if (cancellation.isCancelled) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_scanTask progress:WQLocalized(@"Finding apps…") generation:taskGeneration];
        });
        NSMutableArray<WQCacheItem *> *items = [NSMutableArray new];
        NSMutableArray<NSString *> *emptyRoots = [NSMutableArray new];
        NSUInteger failedEnumerations = 0;
        NSUInteger limitedContainers = 0;
        NSUInteger limitedMeasurements = 0;
        NSUInteger missingIdentities = 0;
        NSUInteger checkedContainers = 0;
        __block unsigned long long foundBytes = 0;
        NSArray<NSDictionary *> *customTargets = wq_cache_custom_targets();
        NSString *ownHome = [NSHomeDirectory() stringByResolvingSymlinksInPath];
        NSArray *roots = @[@"/private/var/mobile/Containers/Data/Application",
                           @"/private/var/mobile/Containers/Data/PluginKitPlugin"];
        for (NSString *root in roots) {
            if (cancellation.isCancelled) return;
            float share = 1.0f / (float)roots.count, base = (float)[roots indexOfObject:root] * share;
            BOOL isAppRoot = [root.lastPathComponent isEqualToString:@"Application"];
            NSString *kind = isAppRoot ? WQLocalized(@"App containers") : WQLocalized(@"App extension containers");
            NSArray *containers = wq_enumerate(root, 0, cancellation, ^(int64_t done, int64_t total, NSUInteger __unused f) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                    [self setStatus:[NSString stringWithFormat:@"%@ · %@ %lld%%", kind, WQLocalized(@"Searching…"), (long long)(total ? done * 100 / total : 0)]
                           progress:base + share * 0.1f * (total ? (float)done / (float)total : 0)];
                });
            });
            if (!containers) {
                if (cancellation.isCancelled) return;
                failedEnumerations++;
                wq_log(@"cache scan: %@ container enumeration failed", kind);
                continue;
            }
            // Said before asking: the question waits while the startup check
            // is still reading the app database (seconds on a first launch).
            if (isAppRoot && !cancellation.isCancelled) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                    [self setStatus:WQLocalizedNullable(@"Reading app names…")];
                });
            }
            if (!cancellation.isCancelled && !wq_display_names_loaded()) wq_load_display_names();
            if (!containers.count) [emptyRoots addObject:[NSString stringWithFormat:@"%@ · %@", kind, WQLocalized(@"This folder is empty.")]];
            NSUInteger idx = 0;
            checkedContainers += containers.count;
            for (NSString *c in containers) {
                if (cancellation.isCancelled) return;
                idx++;
                // Never WQ Files itself: its tmp holds an open database's
                // working copy and upload staging, its Caches the saved
                // container scan. The Apps scan leaves it out the same way.
                if ([[c stringByResolvingSymlinksInPath] isEqualToString:ownHome]) continue;
                if (idx % 10 == 0 || idx == containers.count) {
                    unsigned long long soFar = foundBytes;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                        self->_scanBytes = soFar;
                        [self setStatus:[NSString stringWithFormat:@"%@ · %@", kind, WQLocalizedFormat(@"Measuring %lu/%lu…",
                                         (unsigned long)idx, (unsigned long)containers.count)]
                               progress:base + share * (0.1f + 0.9f * (float)idx / (float)containers.count)];
                    });
                }
                BOOL safeContainer = WQCacheSafetyHasNoSymlinkAncestry(c, NO);
                BOOL granted = safeContainer && wq_grant(c);  // one token for the whole container
                NSString *caches = [c stringByAppendingPathComponent:@"Library/Caches"];
                NSString *tmp = [c stringByAppendingPathComponent:@"tmp"];
                unsigned long long cacheBytes = 0, tempBytes = 0;
                BOOL safeCaches = safeContainer &&
                    WQCacheSafetyTargetMatchesContainer(caches, c, @"Library/Caches");
                BOOL safeTmp = safeContainer &&
                    WQCacheSafetyTargetMatchesContainer(tmp, c, @"tmp");
                WQCacheMeasurementState cacheState = granted && safeCaches
                    ? WQCacheMeasureDirectory(caches, taskID, cancellation, &cacheBytes)
                    : WQCacheMeasurementLimited;
                if (cacheState == WQCacheMeasurementCancelled) return;
                WQCacheMeasurementState tempState = granted && safeTmp
                    ? WQCacheMeasureDirectory(tmp, taskID, cancellation, &tempBytes)
                    : WQCacheMeasurementLimited;
                if (tempState == WQCacheMeasurementCancelled) return;
                if (!granted || !safeContainer) {
                    limitedContainers++;
                    wq_log(@"cache scan: %@ (%@) %@", c.lastPathComponent, wq_bundle_id_for_container(c) ?: @"unknown app",
                           safeContainer ? @"refused access" : @"failed the path safety check");
                }
                if (cacheState == WQCacheMeasurementLimited || tempState == WQCacheMeasurementLimited) {
                    limitedMeasurements++;
                }
                BOOL cacheKnown = cacheState != WQCacheMeasurementLimited;
                BOOL tempKnown = tempState != WQCacheMeasurementLimited;
                foundBytes += cacheBytes + tempBytes;
                // Folders/files the user added for this app (never pre-selected).
                if (customTargets.count && isAppRoot && granted && safeContainer) {
                    NSString *cbid = wq_container_label(c);
                    for (NSDictionary *t in customTargets) {
                        if (!cbid.length || ![t[@"bundle"] isEqualToString:cbid]) continue;
                        NSString *relative = t[@"path"];
                        BOOL isFile = [t[@"file"] boolValue];
                        NSString *full = [c stringByAppendingPathComponent:relative];
                        WQCacheItem *custom = [WQCacheItem new];
                        custom.bundleID = cbid;
                        custom.name = wq_display_name(cbid) ?: t[@"app"] ?: cbid;
                        custom.customRelative = relative;
                        custom.customIsFile = isFile;
                        custom.customAutoSelect = [t[@"auto"] boolValue];
                        custom.containerPath = c;
                        custom.targets = @[full];
                        custom.targetRecords = @[WQCacheTargetRecordForPath(full, relative)];
                        unsigned long long bytes = 0;
                        WQCacheMeasurementState state = WQCacheMeasurementLimited;
                        if (WQCacheSafetyTargetMatchesContainer(full, c, relative)) {
                            if (isFile) {
                                struct stat fst;
                                // errno only means something when lstat itself failed:
                                // a target that is a folder now is not "missing".
                                int found = lstat(full.fileSystemRepresentation, &fst);
                                int lstatError = found == 0 ? 0 : errno;
                                if (found == 0 && S_ISREG(fst.st_mode)) {
                                    bytes = wq_allocated_size(&fst);
                                    state = WQCacheMeasurementKnown;
                                } else if (lstatError == ENOENT) state = WQCacheMeasurementMissing;
                            } else {
                                state = WQCacheMeasureDirectory(full, taskID, cancellation, &bytes);
                                if (state == WQCacheMeasurementCancelled) return;
                            }
                        }
                        custom.cacheBytes = bytes;
                        custom.cacheKnown = state != WQCacheMeasurementLimited;
                        custom.tempKnown = YES;
                        custom.limited = !custom.cacheKnown;
                        WQCacheCaptureContainerIdentity(custom);
                        if (!custom.containerIdentityKnown) custom.limited = YES;
                        custom.selected = custom.customAutoSelect && !custom.limited;
                        foundBytes += bytes;
                        [items addObject:custom];
                    }
                }
                if (cacheKnown && tempKnown && cacheBytes + tempBytes < 64 * 1024) continue;
                WQCacheItem *item = [WQCacheItem new];
                NSString *bid = granted ? wq_container_label(c) : nil;
                item.bundleID = bid;
                if (bid) (void)wq_app_icon(bid);   // warm the icon off the main thread
                item.name = wq_display_name(bid) ?: bid ?: c.lastPathComponent;
                item.targets = @[caches, tmp];
                item.cacheBytes = cacheBytes;
                item.tempBytes = tempBytes;
                item.cacheKnown = cacheKnown;
                item.tempKnown = tempKnown;
                item.limited = !cacheKnown || !tempKnown;
                item.containerPath = c;
                item.targetRecords = @[
                    WQCacheTargetRecordForPath(caches, @"Library/Caches"),
                    WQCacheTargetRecordForPath(tmp, @"tmp"),
                ];
                WQCacheCaptureContainerIdentity(item);
                if (!bid.length || !item.containerIdentityKnown) {
                    item.limited = YES;
                    missingIdentities++;
                }
                item.wasExcluded = wq_app_excluded(bid);
                item.selected = !item.limited && !item.wasExcluded;
                [items addObject:item];
            }
        }
        if (cancellation.isCancelled) return;
        unsigned long long crash = 0;
        // Every crash log folder that exists and opens: iOS keeps crash logs
        // in both, and Settings → Analytics Data lists mobile's, so cleaning
        // only the first left some behind (#89). worse_query reaches these on
        // most of iOS 27; where none can be reached (iOS 26) or none exists,
        // the section is left out instead of reported as limited. A folder
        // that exists but doesn't open (mobile's Library/Logs is EPERM even
        // with a token on iOS 27.0.1 and 27.2.1 through worse_query) is
        // skipped and the other one still used.
        NSMutableArray<NSString *> *crashPaths = [NSMutableArray new];
        NSString *crashPath = nil;
        BOOL crashBlocked = NO, crashUnreadable = NO, safeCrashPath = NO;
        for (NSString *candidate in WQCacheCrashLogCandidates()) {
            struct stat cst;
            if (lstat(candidate.fileSystemRepresentation, &cst) != 0 && (errno == EPERM || errno == EACCES)) wq_grant(candidate);
            if (lstat(candidate.fileSystemRepresentation, &cst) != 0) {
                int err = errno;
                // Said in the Log either way: "only one folder cleaned" must
                // tell a folder this iOS doesn't have from one it refused.
                if (err == ENOENT || err == ENOTDIR) {
                    wq_log(@"cache scan: Crash Logs: %@ isn't on this device", candidate);
                } else {
                    crashBlocked = YES;
                    wq_log(@"cache scan: Crash Logs: %@ was refused (%s, errno %d)", candidate, strerror(err), err);
                }
                continue;
            }
            // The path check reads every ancestor, which can need the
            // folder's sandbox token first.
            BOOL safe = WQCacheCrashPathIsSafe(candidate) || (wq_grant(candidate) && WQCacheCrashPathIsSafe(candidate));
            if (!safe) {
                // Kept as a limited row only if nothing better turns up.
                wq_log(@"cache scan: Crash Logs path check failed: %@", WQCacheCrashPathProblem(candidate));
                if (!crashPath) crashPath = candidate;
                continue;
            }
            int fd = open(candidate.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            int err = fd < 0 ? errno : 0;
            // errno is kept from the open itself: a failed grant leaves its
            // own (it logged ENOENT for a folder that exists).
            if (fd < 0 && (err == EPERM || err == EACCES) && wq_grant(candidate)) {
                fd = open(candidate.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                if (fd < 0) err = errno;
            }
            if (fd < 0) {
                wq_log(@"cache scan: Crash Logs can't be read at %@ (%s, errno %d)", candidate, strerror(err), err);
                crashUnreadable = YES;
                continue;
            }
            close(fd);
            [crashPaths addObject:candidate];
            crashPath = crashPaths.firstObject;
            safeCrashPath = YES;
        }
        BOOL crashReachable = crashPath != nil;
        if (safeCrashPath) wq_log(@"cache scan: Crash Logs from %@", [crashPaths componentsJoinedByString:@" and "]);
        else if (!crashPath && crashUnreadable) wq_log(@"cache scan: Crash Logs can't be read on this device; left out");
        else if (!crashPath) wq_log(@"cache scan: no crash log folder %@", crashBlocked ? @"could be reached" : @"exists");
        WQCacheMeasurementState crashState = !crashReachable ? WQCacheMeasurementMissing
                                           : safeCrashPath ? WQCacheMeasurementKnown : WQCacheMeasurementLimited;
        for (NSString *folder in safeCrashPath ? crashPaths : @[]) {
            unsigned long long bytes = 0;
            WQCacheMeasurementState state = WQCacheMeasureDirectory(folder, taskID, cancellation, &bytes);
            if (state == WQCacheMeasurementCancelled) { crashState = state; break; }
            if (state == WQCacheMeasurementLimited) crashState = state;
            crash += bytes;
        }
        if (crashState == WQCacheMeasurementCancelled) return;
        BOOL crashLimited = crashState == WQCacheMeasurementLimited;
        if (crashState == WQCacheMeasurementLimited || crash > 0) {
            WQCacheItem *logs = [WQCacheItem new];
            logs.name = WQLocalized(@"Crash Logs");
            NSArray<NSString *> *folders = safeCrashPath ? crashPaths : crashPath ? @[crashPath] : @[];
            logs.targets = folders;
            logs.cacheBytes = crash;
            logs.cacheKnown = crashState != WQCacheMeasurementLimited;
            logs.crashLogs = YES;
            logs.limited = crashState == WQCacheMeasurementLimited;
            NSMutableArray<WQCacheTargetRecord *> *records = [NSMutableArray new];
            for (NSString *folder in folders) [records addObject:WQCacheTargetRecordForPath(folder, nil)];
            logs.targetRecords = records;
            logs.selected = !logs.limited;
            [items addObject:logs];
        }
        [items sortUsingComparator:^NSComparisonResult(WQCacheItem *a, WQCacheItem *b) {
            return a.bytes > b.bytes ? NSOrderedAscending : (a.bytes < b.bytes ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableArray<NSString *> *notes = [NSMutableArray new];
        if (failedEnumerations) {
            [notes addObject:WQLocalizedFormat(failedEnumerations == 1
                ? @"%lu container enumeration failed" : @"%lu container enumerations failed",
                (unsigned long)failedEnumerations)];
        }
        if (limitedContainers) {
            [notes addObject:WQLocalizedFormat(limitedContainers == 1
                ? @"%lu container had limited access" : @"%lu containers had limited access",
                (unsigned long)limitedContainers)];
        }
        if (limitedMeasurements) {
            [notes addObject:WQLocalizedFormat(limitedMeasurements == 1
                ? @"%lu cache tree measurement was limited" : @"%lu cache tree measurements were limited",
                (unsigned long)limitedMeasurements)];
        }
        if (missingIdentities) {
            [notes addObject:WQLocalizedFormat(missingIdentities == 1
                ? @"%lu container had no identifier or identity" : @"%lu containers had no identifier or identity",
                (unsigned long)missingIdentities)];
        }
        NSString *note = nil;
        // Only app and extension problems make the scan incomplete; Crash
        // Logs that can't be measured get their own sentence. A list without
        // app rows says how many were checked (everything was already clean
        // looked like a broken scan).
        NSUInteger appRows = 0;
        for (WQCacheItem *item in items) if (!item.crashLogs) appRows++;
        NSMutableArray<NSString *> *sentences = [emptyRoots mutableCopy];
        if (!appRows && checkedContainers && !failedEnumerations && !limitedContainers)
            [sentences addObject:WQLocalizedFormat(@"%lu apps and extensions checked: none has 64 KB or more in its caches and temporary files.",
                                                   (unsigned long)checkedContainers)];
        if (notes.count) {
            [notes addObject:WQLocalized(@"limited rows are excluded; the remaining rows can still be cleaned")];
            [sentences addObject:WQLocalizedFormat(@"Scan incomplete: %@. See Log.", [notes componentsJoinedByString:@"; "])];
        }
        if (crashLimited) [sentences addObject:WQLocalized(@"Crash Logs can't be fully measured on this device.")];
        if (sentences.count) note = [sentences componentsJoinedByString:@" "];
        wq_log(@"cache scan: %lu containers checked, %lu rows, %@ found%@", (unsigned long)checkedContainers, (unsigned long)appRows,
               wq_size_text(foundBytes), crashLimited ? @", Crash Logs limited" : @"");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_scanGeneration || cancellation.isCancelled) return;
            NSMutableDictionary *snapshot = [[self snapshotRows:items note:note] mutableCopy];
            snapshot[@"complete"] = @(failedEnumerations == 0);
            // Shown synchronously through the task's change notification.
            self->_selectNextResult = YES;
            [self->_scanTask finish:snapshot generation:taskGeneration];
            self->_selectNextResult = NO;

        });
    });
}

#pragma mark Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return section == 0 ? 1 : (NSInteger)self.visibleItems.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (section == 0 || !_items.count) return nil;
    NSUInteger shown = self.visibleItems.count;
    if (_query.length) return WQLocalizedFormat(@"%lu of %lu", (unsigned long)shown, (unsigned long)_items.count);
    NSUInteger appCount = 0, customCount = 0;
    for (WQCacheItem *item in _items) {
        if (item.customRelative) customCount++;
        else if (!item.crashLogs) appCount++;
    }
    if (customCount) return WQLocalizedFormat(@"%lu items", (unsigned long)_items.count);
    if (!appCount) return WQLocalized(@"Crash Logs");
    return WQLocalizedFormat(@"%lu apps and extensions", (unsigned long)appCount);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section == 0) return _listNote;   // under the summary
    if (!_items.count) return nil;
    NSArray<WQCacheItem *> *selected = [_items filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"selected == YES"]];
    NSString *paths = WQCacheCustomPaths(selected);
    NSString *scope = paths.length ? [NSString stringWithFormat:@"%@\n%@", WQCacheConfirmationScope(selected), paths]
                                   : WQCacheFooterScope(selected);
    return [scope stringByAppendingString:WQLocalized(@" Close running apps first.")];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (indexPath.section == 0) {
        WQSummaryCell *cell = [tableView dequeueReusableCellWithIdentifier:@"summary"]
            ?: [[WQSummaryCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"summary"];
        unsigned long long total = 0, selected = 0;
        NSUInteger n = 0;
        // Overlapping rows count once (WQCacheWithoutCovered).
        for (WQCacheItem *it in WQCacheWithoutCovered(_items)) total += it.bytes;
        for (WQCacheItem *it in WQCacheWithoutCovered([self selectedItems])) { selected += it.bytes; n++; }
        BOOL busy = _scanning || _cleaning;
        cell.captionLabel.text = busy ? (_cleaning ? WQLocalized(@"Cleaning") : WQLocalized(@"Scanning")) : WQLocalized(@"Reclaimable");
        if (busy) [cell.spinner startAnimating]; else [cell.spinner stopAnimating];
        // While the first scan runs, the total found so far counts up.
        cell.totalLabel.text = wq_size_text((_scanning && !_items.count) ? _scanBytes : total);
        cell.bar.progress = _scanning ? _scanProgress : total ? (float)((double)selected / (double)total) : 0;
        cell.bar.hidden = NO;
        cell.statusLabel.text = _status ?: _result
            ?: WQLocalizedFormat(n == 1 ? @"%@ selected in %lu item" : @"%@ selected in %lu items",
                                 wq_size_text(selected), (unsigned long)n);
        return cell;
    }
    WQCleanerCell *cell = [tableView dequeueReusableCellWithIdentifier:@"item"]
        ?: [[WQCleanerCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"item"];
    WQCacheItem *item = self.visibleItems[(NSUInteger)indexPath.row];
    cell.nameLabel.text = item.name;
    if (item.customRelative) {
        cell.detailLabel.text = [WQLocalizedFormat(@"Added by you · %@", WQVerbatim(item.customRelative))
                                 stringByAppendingString:item.limited ? WQLocalized(@" · access limited") : @""];
    } else if (item.crashLogs) {
        cell.detailLabel.text = item.cacheKnown ? WQVerbatim([NSString stringWithFormat:@"%@ · CrashReporter", WQLocalized(@"Crash Logs")]) : WQLocalized(@"Crash Logs · access limited");
    } else {
        NSString *cache = item.cacheKnown ? wq_size_text(item.cacheBytes) : WQLocalized(@"unknown");
        NSString *temp = item.tempKnown ? wq_size_text(item.tempBytes) : WQLocalized(@"unknown");
        cell.detailLabel.text = WQLocalizedFormat(@"cache %@ · temp %@%@", cache, temp,
                                 item.limited ? WQLocalized(@" · access limited") : @"");
    }
    cell.sizeLabel.text = wq_size_text(item.bytes);
    cell.iconView.image = wq_app_icon(item.bundleID)
        ?: [UIImage systemImageNamed:item.bundleID ? @"app.dashed" : @"exclamationmark.triangle"];
    cell.iconView.tintColor = UIColor.secondaryLabelColor;
    cell.checkView.image = [UIImage systemImageNamed:item.selected ? @"checkmark.circle.fill" : @"circle"];
    cell.checkView.tintColor = item.selected ? UIColor.systemBlueColor : UIColor.tertiaryLabelColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 || _scanning || _cleaning) return;
    WQCacheItem *item = self.visibleItems[(NSUInteger)indexPath.row];
    if (item.limited) {
        wq_alert(self, @"Not cleanable",
                 @"This row has incomplete access or identity information. Scan again while the app is closed, or use its file browser entry to inspect it.");
        return;
    }
    item.selected = !item.selected;
    [self noteSelectionByHand:item];
    [tableView reloadData];   // The footer also describes the current selection.
    [self updateButtons];
}

- (void)openFolder:(NSString *)path title:(NSString *)title
{
    [self.navigationController pushViewController:[[WQDirViewController alloc] initWithPath:path title:title] animated:YES];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point
{
    // Not during a scan or clean: the browser would show a tree that changes underneath it.
    if (indexPath.section == 0 || _scanning || _cleaning) return nil;
    WQCacheItem *item = self.visibleItems[(NSUInteger)indexPath.row];
    // Rows restored from a damaged journal can lack targets; the menu indexes
    // them without the validation that cleaning does, so refuse it here.
    if (item.targets.count == 0) return nil;
    if (!item.customRelative && !item.crashLogs && item.targets.count != 2) return nil;
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *__unused suggested) {
        NSMutableArray *actions = [NSMutableArray new];
        if (item.customRelative) {
            NSString *full = item.targets.firstObject;
            NSString *folder = item.customIsFile ? full.stringByDeletingLastPathComponent : full;
            [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Show in File Browser") image:[UIImage systemImageNamed:@"folder"]
                                              identifier:nil handler:^(UIAction *__unused a) { [weakSelf openFolder:folder title:item.name]; }]];
            UIAction *autoSelect = [UIAction actionWithTitle:WQLocalizedNullable(@"Select Automatically") image:[UIImage systemImageNamed:@"checkmark.circle"]
                                                  identifier:nil handler:^(UIAction *__unused a) { [weakSelf toggleAutoSelect:item]; }];
            autoSelect.state = item.customAutoSelect ? UIMenuElementStateOn : UIMenuElementStateOff;
            [actions addObject:autoSelect];
            UIAction *remove = [UIAction actionWithTitle:WQLocalizedNullable(@"Remove from Cache Cleaner") image:[UIImage systemImageNamed:@"minus.circle"]
                                              identifier:nil handler:^(UIAction *__unused a) { [weakSelf removeCustomItem:item]; }];
            remove.attributes = UIMenuElementAttributesDestructive;
            [actions addObject:remove];
        } else if (item.crashLogs) {
            NSString *root = item.targets.firstObject;
            [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Show Crash Logs in File Browser") image:[UIImage systemImageNamed:@"folder"]
                                              identifier:nil handler:^(UIAction *__unused a) { [weakSelf openFolder:root title:WQLocalizedNullable(@"Crash Logs")]; }]];
        } else {
            NSString *caches = item.targets[0], *tmp = item.targets[1];
            [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Show Caches in File Browser") image:[UIImage systemImageNamed:@"folder"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                [weakSelf openFolder:caches title:[item.name stringByAppendingString:WQLocalized(@" · Caches")]];
            }]];
            if (item.tempBytes > 0)
                [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Show tmp in File Browser") image:[UIImage systemImageNamed:@"folder"]
                                                  identifier:nil handler:^(UIAction *__unused a) {
                    [weakSelf openFolder:tmp title:[item.name stringByAppendingString:WQLocalized(@" · tmp")]];
                }]];
            [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Show App Data in File Browser") image:[UIImage systemImageNamed:@"folder.badge.gearshape"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                [weakSelf openFolder:caches.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent title:item.name];
            }]];
        }
        if (item.bundleID.length && !item.crashLogs) {
            NSString *bundleID = item.bundleID;
            // The app's name, not a custom target's: Exclude covers all its rows.
            NSString *appName = item.customRelative ? (wq_display_name(bundleID) ?: bundleID) : item.name;
            UIAction *exclude = [UIAction actionWithTitle:WQLocalizedNullable(@"Exclude") image:[UIImage systemImageNamed:@"eye.slash"] identifier:nil
                                                  handler:^(UIAction *__unused a) { wq_set_app_excluded(bundleID, appName, YES); }];
            exclude.subtitle = WQLocalized(@"Hide in Apps and the Cache Cleaner");
            [actions addObject:exclude];
        }
        if (item.bundleID.length) {
            NSString *bundleID = item.bundleID;
            [actions insertObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Copy Bundle ID") image:[UIImage systemImageNamed:@"tag"]
                                                 identifier:nil handler:^(UIAction *__unused a) { UIPasteboard.generalPasteboard.string = bundleID; }]
                          atIndex:0];
        }
        return [UIMenu menuWithTitle:item.name children:actions];
    }];
}

#pragma mark Actions

// Select Automatically on/off for an added folder/file; on also selects it now.
- (void)toggleAutoSelect:(WQCacheItem *)item
{
    BOOL on = !item.customAutoSelect;
    // The change notice updates every Cleaner, this one included: off
    // takes back a selection that was only automatic.
    wq_cache_custom_target_set_auto_select(item.bundleID ?: @"", item.customRelative ?: @"", on);
    if (item.customAutoSelect != on) {   // no notice came (nothing was saved)
        if (!on) item.selected = NO;
        item.customAutoSelect = on;
    }
    if (on && !item.limited) item.selected = YES;
    [self.tableView reloadData];
    [self updateButtons];
}

// Takes an added folder/file off the list (nothing is deleted).
- (void)removeCustomItem:(WQCacheItem *)item
{
    wq_cache_custom_target_remove(item.bundleID ?: @"", item.customRelative ?: @"");
    NSMutableArray *kept = [_items mutableCopy];
    [kept removeObjectIdenticalTo:item];
    _items = kept;
    [self rebuildVisibleItems];
    [self.tableView reloadData];
    [self updateButtons];
}

// Applies to the rows the current search shows. Added folders/files set to
// "by hand" are left as they are.
- (void)selectWhere:(BOOL (^)(WQCacheItem *item))rule
{
    for (WQCacheItem *it in self.visibleItems)
        if (!it.customRelative || it.customAutoSelect) {
            it.selected = !it.limited && rule(it);
            if (!it.limited) [self noteSelectionByHand:it];
        }
    [self.tableView reloadData];
    [self updateButtons];
}

- (void)clearSelection
{
    for (WQCacheItem *item in _items) {
        item.selected = NO;
        if (!item.limited) [self noteSelectionByHand:item];
    }
    [self.tableView reloadData];
    [self updateButtons];
}

- (void)stopClean
{
    [_cleanCancellation cancel];
    [self setStatus:WQLocalizedNullable(@"Stopping after the current item…")];
}

- (NSArray<WQCacheItem *> *)selectedItems
{
    NSMutableArray<WQCacheItem *> *selected = [NSMutableArray new];
    for (WQCacheItem *item in _items) if (item.selected) [selected addObject:item];
    return selected;
}

- (void)confirmClean
{
    if (wq_refuse_if_deleting_off(self)) return;
    [self confirmCleanItems:[self selectedItems]];
}

- (void)confirmCleanItems:(NSArray<WQCacheItem *> *)selected
{
    if (wq_refuse_if_deleting_off(self) || !selected.count || _scanning || _cleaning) return;
    // A folder inside another selected row is emptied with that row: it
    // isn't counted or cleaned on its own, which also keeps the parent's
    // purge from stopping the clean as "changed after the scan".
    selected = WQCacheWithoutCovered(selected);
    unsigned long long sel = 0;
    for (WQCacheItem *item in selected) sel += item.bytes;
    if (selected.count == 1 && selected.firstObject.crashLogs) {
        UIAlertController *alert = wq_alert_controller(@"Delete Crash Logs",
            WQVerbatim([NSString stringWithFormat:@"%@\n\n%@", wq_size_text(sel), WQLocalized(@"Deletes selected Crash Logs. This cannot be undone. No backup is kept.")]),
            UIAlertControllerStyleAlert);
        [alert addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
        [alert addAction:wq_alert_action(@"Delete", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
            [self cleanItems:selected];
        })];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSString *msg = WQLocalizedFormat(@"%@, about %@? This cannot be undone. Close the selected apps first; you can stop between items.", WQCacheConfirmationScope(selected), wq_size_text(sel));
    NSString *paths = WQCacheCustomPaths(selected);
    if (paths.length) msg = WQVerbatim([msg stringByAppendingFormat:@"\n\n%@", paths]);
    UIAlertController *alert = wq_alert_controller(@"Clean caches?", msg, UIAlertControllerStyleAlert);
    [alert addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:wq_alert_action(@"Clean", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self cleanItems:selected];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)clean
{
    [self cleanItems:WQCacheWithoutCovered([self selectedItems])];
}

// Cleans exactly these rows (the selection, or Crash Logs from the ⋯ menu).
- (void)cleanItems:(NSArray<WQCacheItem *> *)selected
{
    if (_scanning || _cleaning || !selected.count) return;
    WQScanCancellation *cancellation = [WQScanCancellation new];
    _cleanCancellation = cancellation;
    _cleaning = YES;
    [self updateButtons];
    [self setStatus:WQLocalizedNullable(@"Cleaning…")];
    dispatch_async(wq_io(), ^{
        unsigned long long freed = 0;
        BOOL allOk = YES;
        BOOL cancelled = NO;
        NSString *validationFailure = nil;
        for (WQCacheItem *item in selected) {
            if (cancellation.isCancelled) { cancelled = YES; break; }
            NSString *reason = nil;
            if (!WQCacheValidateItem(item, &reason)) {
                allOk = NO;
                validationFailure = validationFailure ?: [NSString stringWithFormat:@"%@ (%@)", item.name, reason ?: WQLocalized(@"identity changed")];
                wq_log(@"clean: refusing %@ because %@", item.name, reason ?: @"identity validation failed");
            }
        }
        if (validationFailure) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_cleaning = NO;
                self->_cleanCancellation = nil;
                self->_cleanRequiresRescan = YES;
                self->_status = nil;
                BOOL rescanned = [self rescanAfterClean:NO];
                self->_result = WQLocalizedFormat(@"Clean cancelled: %@. Scan again before retrying.", validationFailure);
                if (rescanned) return;
                [self.tableView reloadData];
                [self updateButtons];
            });
            return;
        }
        NSUInteger i = 0;
        for (WQCacheItem *item in selected) {
            if (cancellation.isCancelled) { cancelled = YES; break; }
            i++;
            // Excluded after it was selected (Settings → Excluded Apps while
            // this clean waited): never cleaned.
            if (!item.crashLogs && wq_app_excluded(item.bundleID)) {
                wq_log(@"clean: skipping %@, excluded since it was selected", item.name);
                continue;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [self setStatus:WQLocalizedFormat(@"Cleaning %lu of %lu: %@", (unsigned long)i, (unsigned long)selected.count, item.name)];
            });
            for (WQCacheTargetRecord *record in item.targetRecords) {
                if (cancellation.isCancelled) { cancelled = YES; break; }
                NSString *reason = nil;
                if (!WQCacheValidateItem(item, &reason)) {
                    allOk = NO;
                    validationFailure = [NSString stringWithFormat:@"%@ (%@)", item.name, reason ?: WQLocalized(@"identity changed")];
                    wq_log(@"clean: stopped before %@ because %@", record.path, reason ?: @"identity validation failed");
                    break;
                }
                if (item.customIsFile) {
                    if (!WQCacheDeleteCustomFile(record, &freed)) allOk = NO;
                } else if (!record.identityKnown) {
                    // Not there when it was scanned (the check above let it
                    // pass because it still isn't). There is nothing of the
                    // scan to clean; a folder made at that path since then
                    // was never looked at, so it is not emptied by path.
                    continue;
                } else if (!wq_purge_contents_expecting(record.path, record.device, record.inode, &freed, cancellation)) {
                    allOk = NO;
                    if (cancellation.isCancelled) { cancelled = YES; break; }
                }
            }
            if (validationFailure || cancelled) break;
        }
        wq_log(@"clean: freed %llu bytes, allOk=%d cancelled=%d", freed, allOk, cancelled);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_cleaning = NO;
            self->_cleanCancellation = nil;
            if (cancelled) {
                self->_status = nil;
                [self rescanAfterClean:YES];
                self->_result = WQLocalizedFormat(@"Stopped. Freed %@.%@", wq_size_text(freed),
                                 allOk ? @"" : WQLocalized(@" Some items could not be removed (see Log)."));
                return;
            }
            if (validationFailure) {
                self->_cleanRequiresRescan = YES;
                self->_status = nil;
                BOOL rescanned = [self rescanAfterClean:NO];
                self->_result = WQLocalizedFormat(@"Clean stopped: %@. Scan again before retrying.", validationFailure);
                if (rescanned) return;
                [self.tableView reloadData];
                [self updateButtons];
            } else {
                self->_status = nil;
                [self rescanAfterClean:YES];
                self->_result = WQLocalizedFormat(@"Freed %@.%@", wq_size_text(freed),
                                 allOk ? @"" : WQLocalized(@" Some items could not be removed (see Log)."));
            }
        });
    });
}

@end
