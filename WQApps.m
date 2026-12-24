//
//  WQApps.m
//  WQ Files app backup and restore manager
//  GPL-3.0-or-later.
//

#import "WQApps.h"
#import "WQShortcuts.h"
#import "WQDir.h"
#import "WQUI.h"
#import "WQScanTask.h"
#import "WQScanJournal.h"
#import "WQSharing.h"
#import "WQAccess.h"
#import "WQLaunchServices.h"
#import "WQHealth.h"
#import "WQStoreIconsSupport.h"
#import "WQAccessSafety.h"
#import "WQCore.h"
#import "WQAppsSupport.h"
#import "WQArchive.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <PhotosUI/PhotosUI.h>
#import <errno.h>
#import <sys/mount.h>
#import <sys/stat.h>

#pragma mark - Apps manager

@interface WQAppItem : NSObject
@property (nonatomic, copy) NSString *container;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) unsigned long long bytes;
@property (nonatomic) BOOL sizeKnown;
@property (nonatomic) BOOL hasAccess;
@property (nonatomic) BOOL hasIdentity;
@property (nonatomic) dev_t containerDevice;
@property (nonatomic) ino_t containerInode;
@property (nonatomic, copy) NSArray<NSDictionary *> *backups;
@property (nonatomic) NSInteger installState;   // WQInstallState
// An App Group folder rather than an app: bundleID is the group identifier,
// container the group folder, and its backups have one part, "Group".
@property (nonatomic) BOOL isGroup;
@end
@implementation WQAppItem
@end

#pragma mark - Choose Icon

// An icon the user brings from Photos or Files: the centered square, drawn at
// 256 x 256 points at scale 1, so its PNG stays far below the size the icon
// store accepts (WQStoreIconsMaxIconBytes) whatever the source was.
static const CGFloat kWQCustomIconSide = 256;
static const unsigned long long kWQCustomIconMaxSourceBytes = 50ull << 20;

static UIImage *WQCustomIconImage(NSURL *url)
{
    NSNumber *bytes = nil;
    [url getResourceValue:&bytes forKey:NSURLFileSizeKey error:NULL];
    if (!bytes || bytes.unsignedLongLongValue > kWQCustomIconMaxSourceBytes) return nil;
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:NULL];
    UIImage *source = wq_decode_icon_thumbnail(data);
    CGSize size = source.size;
    if (!source || size.width < 1 || size.height < 1) return nil;
    CGFloat side = MIN(size.width, size.height);
    CGFloat scale = kWQCustomIconSide / side;
    CGRect drawn = CGRectMake(-(size.width - side) / 2 * scale, -(size.height - side) / 2 * scale,
                              size.width * scale, size.height * scale);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(kWQCustomIconSide, kWQCustomIconSide)
                                                                               format:format];
    UIImage *icon = [renderer imageWithActions:^(UIGraphicsImageRendererContext *__unused context) {
        [source drawInRect:drawn];   // honors the photo's orientation
    }];
    return icon.CGImage ? icon : nil;
}

// Long-press an app → Choose Icon…: search the App Store by name and pick the
// app whose icon a sideloaded copy (re-signed under another bundle id) shows.
@interface WQIconPickerViewController : UITableViewController <UISearchBarDelegate, PHPickerViewControllerDelegate, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate>
- (instancetype)initWithBundleID:(NSString *)bundleID name:(NSString *)name;
@end

@implementation WQIconPickerViewController {
    NSString *_bundleID;
    NSString *_term;
    NSArray<NSDictionary *> *_results;
    NSString *_status;   // shown instead of results: searching, nothing found, offline
    NSUInteger _generation;
    // Cancels the App Store requests of the current generation; replaced
    // whenever the generation moves on (review Dec 19).
    WQStoreCancel *_requests;
    NSCache<NSURL *, UIImage *> *_thumbs;
    NSMutableSet<NSURL *> *_loading;
    UISearchBar *_searchBar;
    BOOL _picking, _saving, _closed, _searching;
}

- (instancetype)initWithBundleID:(NSString *)bundleID name:(NSString *)name
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _bundleID = [bundleID copy];
        // A name that is the bundle id itself says little: search its last part.
        _term = [name isEqualToString:bundleID] ? [bundleID componentsSeparatedByString:@"."].lastObject : [name copy];
        _thumbs = [NSCache new];
        _loading = [NSMutableSet new];
        _requests = [WQStoreCancel new];
        self.title = WQLocalized(@"Choose Icon");
    }
    return self;
}

// Whatever is on its way is no longer wanted: its answer is dropped (the
// generation), and its requests stop instead of running to the end.
- (void)dropRequests
{
    _generation++;
    _requests.cancelled = YES;
    _requests = [WQStoreCancel new];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    // The app's own word, not UIKit's system item (that follows the system language).
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:WQLocalized(@"Cancel") style:UIBarButtonItemStylePlain
                                                                            target:self action:@selector(cancel)];
    if (wq_has_chosen_icon(_bundleID))
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:WQLocalized(@"Reset Icon") style:UIBarButtonItemStylePlain
                                                                                 target:self action:@selector(resetIcon)];
    _searchBar = [UISearchBar new];
    _searchBar.placeholder = WQLocalized(@"Search the App Store");
    _searchBar.text = _term;
    _searchBar.delegate = self;
    _searchBar.returnKeyType = UIReturnKeySearch;
    [_searchBar sizeToFit];
    self.tableView.tableHeaderView = _searchBar;
    self.tableView.rowHeight = 64;
    // The keyboard isn't opened by itself (the name is already filled in and
    // the Search the App Store row runs it), and dragging the list closes it:
    // it used to open at once and cover From Photos / From Files with no way
    // to close it short of searching.
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.alwaysBounceVertical = YES;
    // An own image, for apps the App Store doesn't have (sideloaded, removed,
    // system extensions). Nothing leaves the device for these.
    UIBarButtonItem *photos = [[UIBarButtonItem alloc] initWithTitle:WQLocalized(@"From Photos") style:UIBarButtonItemStylePlain
                                                              target:self action:@selector(pickFromPhotos)];
    UIBarButtonItem *files = [[UIBarButtonItem alloc] initWithTitle:WQLocalized(@"From Files") style:UIBarButtonItemStylePlain
                                                             target:self action:@selector(pickFromFiles)];
    UIBarButtonItem *space = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    self.toolbarItems = @[photos, space, files];
    // Nothing is sent before Search is tapped: the footer saying the search
    // text goes to Apple is on screen first.
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self.navigationController setToolbarHidden:NO animated:NO];
    // Swiping the sheet down must end a pick under way, as Cancel does.
    self.navigationController.presentationController.delegate = self;
}

- (BOOL)presentationControllerShouldDismiss:(UIPresentationController *)presentationController
{
    return !_saving;   // the choice is being written: it closes when it's on disk
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController
{
    _closed = YES;
    [self dropRequests];
}

- (BOOL)canPickOwnImage { return !_closed && !_saving; }

- (void)pickFromPhotos
{
    if (![self canPickOwnImage]) return;
    [_searchBar resignFirstResponder];
    // PHPicker runs out of process: no Photos permission is asked for.
    PHPickerConfiguration *config = [PHPickerConfiguration new];
    config.filter = [PHPickerFilter imagesFilter];
    config.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results
{
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (!provider) return;   // cancelled
    if (![provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier]) {
        wq_alert(self, @"This image can't be used as an icon.", nil);
        return;
    }
    NSUInteger generation = _generation;
    __weak typeof(self) weakSelf = self;
    [provider loadFileRepresentationForTypeIdentifier:UTTypeImage.identifier completionHandler:^(NSURL *url, NSError *error) {
        UIImage *icon = url ? WQCustomIconImage(url) : nil;
        if (!icon) wq_log(@"choose icon: Photos image unusable (%@)", error.localizedDescription ?: @"no image");
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf useOwnIcon:icon generation:generation];
        });
    }];
}

- (void)pickFromFiles
{
    if (![self canPickOwnImage]) return;
    [_searchBar resignFirstResponder];
    // A copy, not open mode: open-mode picks never come back for some
    // install methods (README, "Picking a folder does nothing").
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeImage] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSUInteger generation = _generation;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *icon = WQCustomIconImage(url);
        if (!icon) wq_log(@"choose icon: %@ unusable", url.lastPathComponent);
        [NSFileManager.defaultManager removeItemAtURL:url error:NULL];   // the picker's copy
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf useOwnIcon:icon generation:generation];
        });
    });
}

- (void)useOwnIcon:(UIImage *)icon generation:(NSUInteger)generation
{
    if (_closed || generation != _generation) return;
    if (!icon) { wq_alert(self, @"This image can't be used as an icon.", nil); return; }
    [self apply:icon];   // ends an App Store download still on its way
}

// Closing drops a download still on its way: it must not pick an icon after
// Cancel or Reset.
- (void)close
{
    _closed = YES;
    [self dropRequests];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)cancel { [self close]; }

- (void)resetIcon { [self apply:nil]; }

// Saves the choice (nil: back to the usual icon) and closes once it is on
// disk; a failure is shown and the sheet stays.
- (void)apply:(UIImage *)image
{
    if (_closed || _saving) return;
    // Any choice (Reset included) ends every pick still on its way, also
    // when this save fails: an older download can't win afterwards.
    [self dropRequests];
    _saving = YES;
    _picking = NO;
    self.navigationItem.leftBarButtonItem.enabled = NO;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    __weak typeof(self) weakSelf = self;
    wq_set_chosen_icon(_bundleID, image, ^(BOOL saved) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_saving = NO;
        strongSelf.navigationItem.leftBarButtonItem.enabled = YES;
        strongSelf.navigationItem.rightBarButtonItem.enabled = YES;
        if (saved) [strongSelf close];
        else wq_alert(strongSelf, @"Save failed", nil);
    });
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar
{
    [searchBar resignFirstResponder];
    [self search:searchBar.text];
}

- (void)search:(NSString *)term
{
    NSString *trimmed = [term stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return;
    [self dropRequests];   // the previous search, and its icon downloads
    NSUInteger generation = _generation;
    _picking = NO;   // a download for the old results is dropped
    _results = @[];
    _searching = YES;
    _status = WQLocalized(@"Searching…");
    [self.tableView reloadData];
    __weak typeof(self) weakSelf = self;
    wq_store_search(trimmed, _requests, ^(NSArray<NSDictionary *> *results) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf->_generation) return;
        strongSelf->_searching = NO;
        strongSelf->_results = results ?: @[];
        strongSelf->_status = !results ? WQLocalized(@"Couldn't reach the App Store.")
                            : !results.count ? WQLocalized(@"No apps found.") : nil;
        [strongSelf.tableView reloadData];
    });
}

// Without results there is a row that runs the search: typing alone didn't
// say that Search on the keyboard is the way to start it. It sits under the
// status row (nothing found, offline), so a new term can be searched from there.
- (BOOL)showsSearchRow { return !_searching && !_results.count; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return _results.count ? (NSInteger)_results.count : (_status ? 1 : 0) + ([self showsSearchRow] ? 1 : 0);
}

- (BOOL)isSearchRow:(NSIndexPath *)indexPath
{
    return [self showsSearchRow] && indexPath.row == (_status ? 1 : 0);
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText
{
    (void)searchBar; (void)searchText;
    if ([self showsSearchRow]) [self.tableView reloadData];   // the row names the term
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return [NSString stringWithFormat:@"%@ %@",
            WQLocalized(@"Pick the App Store app whose icon this app should show. The search text is sent to Apple."),
            WQLocalized(@"From Photos and From Files use an image of your own; it stays on this device.")];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"result"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"result"];
    UIListContentConfiguration *content = UIListContentConfiguration.subtitleCellConfiguration;
    if ([self isSearchRow:indexPath]) {
        NSString *term = [_searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        content.text = WQLocalized(@"Search the App Store");
        content.secondaryText = term.length ? term : WQLocalized(@"Type an app name above");
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        content.textProperties.color = term.length ? self.view.tintColor : UIColor.secondaryLabelColor;
        content.image = [UIImage systemImageNamed:@"magnifyingglass"];
        content.imageProperties.reservedLayoutSize = CGSizeMake(44, 44);
        cell.contentConfiguration = content;
        cell.selectionStyle = term.length ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (_status) {
        content.text = _status;
        content.textProperties.color = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.contentConfiguration = content;
        return cell;
    }
    NSDictionary *result = _results[(NSUInteger)indexPath.row];
    NSURL *art = result[@"artwork"];
    content.text = result[@"name"];
    NSString *seller = result[@"seller"];
    content.secondaryText = seller.length ? [NSString stringWithFormat:@"%@ · %@", seller, result[@"bundleId"]] : result[@"bundleId"];
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    content.image = [_thumbs objectForKey:art] ?: [UIImage systemImageNamed:@"app.dashed"];
    content.imageProperties.maximumSize = CGSizeMake(44, 44);
    content.imageProperties.reservedLayoutSize = CGSizeMake(44, 44);
    content.imageProperties.cornerRadius = 10;
    content.imageProperties.tintColor = UIColor.tertiaryLabelColor;
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (![_thumbs objectForKey:art] && ![_loading containsObject:art]) {
        [_loading addObject:art];
        NSUInteger generation = _generation;
        __weak typeof(self) weakSelf = self;
        wq_store_download_icon(art, _requests, ^(UIImage *image, BOOL __unused reached) {
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf->_loading removeObject:art];
            if (!image || generation != strongSelf->_generation) return;
            [strongSelf->_thumbs setObject:image forKey:art];
            NSUInteger row = [strongSelf->_results indexOfObjectPassingTest:^BOOL(NSDictionary *r, NSUInteger __unused i, BOOL *__unused stop) {
                return [r[@"artwork"] isEqual:art];
            }];
            if (row != NSNotFound && !strongSelf->_status)
                [strongSelf.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:(NSInteger)row inSection:0]]
                                            withRowAnimation:UITableViewRowAnimationNone];
        });
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if ([self isSearchRow:indexPath]) {
        if (_closed || _saving) return;
        [_searchBar resignFirstResponder];
        [self search:_searchBar.text];
        return;
    }
    if (_status || _picking || _saving || _closed || (NSUInteger)indexPath.row >= _results.count) return;
    NSURL *art = _results[(NSUInteger)indexPath.row][@"artwork"];
    UIImage *thumb = [_thumbs objectForKey:art];
    if (thumb) { [self apply:thumb]; return; }
    _picking = YES;
    NSUInteger generation = _generation;   // a new search, Cancel or Reset drops this download
    __weak typeof(self) weakSelf = self;
    wq_store_download_icon(art, _requests, ^(UIImage *image, BOOL reached) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_closed || generation != strongSelf->_generation) return;
        strongSelf->_picking = NO;
        // The App Store answered but its picture isn't one: not "offline".
        if (!image) { wq_alert(strongSelf, reached ? @"This image can't be used as an icon." : @"Couldn't reach the App Store.", nil); return; }
        [strongSelf apply:image];
    });
}

@end

// What a restore would change: the result of comparing a backup with the
// live data, grouped by what happened since the backup.
@interface WQBackupCompareViewController : UITableViewController
- (instancetype)initWithResult:(NSDictionary<NSString *, NSArray<NSString *> *> *)result backupLabel:(NSString *)label
                       restore:(void (^)(void))restore;
@end

@implementation WQBackupCompareViewController {
    NSDictionary<NSString *, NSArray<NSString *> *> *_result;
    NSArray<NSString *> *_kinds;   // the kinds that have items, in display order
    NSString *_label;
    void (^_restore)(void);
}

// Long lists stay usable: the Log has every path.
static const NSUInteger kWQCompareShown = 300;

- (instancetype)initWithResult:(NSDictionary<NSString *, NSArray<NSString *> *> *)result backupLabel:(NSString *)label
                       restore:(void (^)(void))restore
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _result = [result copy];
        _label = [label copy];
        _restore = [restore copy];
        NSMutableArray *kinds = [NSMutableArray new];
        for (NSString *kind in @[@"changed", @"deleted", @"new", @"unreadable"])
            if (result[kind].count) [kinds addObject:kind];
        _kinds = kinds;
        self.title = WQLocalizedNullable(@"Backup and Current Data");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    if (wq_prism_enabled()) {
        wq_prism_install_background(self);
        self.tableView.backgroundColor = [UIColor clearColor];
    }
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Restore…")
        style:UIBarButtonItemStylePlain target:self action:@selector(restoreTapped)];
    if (!_kinds.count) {
        NSString *title = WQLocalized(@"Nothing Differs");
        NSString *detail = WQLocalizedFormat(@"The current data matches the backup from %@.", _label);
        if (@available(iOS 17.0, *)) {
            UIContentUnavailableConfiguration *config = [UIContentUnavailableConfiguration emptyConfiguration];
            config.image = [UIImage systemImageNamed:@"checkmark.circle"];
            config.text = title;
            config.secondaryText = detail;
            self.contentUnavailableConfiguration = config;
        } else {
            wq_set_table_empty_state(self.tableView, @"checkmark.circle", title, detail);
        }
    }
}

- (void)restoreTapped
{
    void (^restore)(void) = _restore;
    [self.navigationController popViewControllerAnimated:YES];
    if (restore) dispatch_async(dispatch_get_main_queue(), restore);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return (NSInteger)_kinds.count; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)MIN(_result[_kinds[(NSUInteger)section]].count, kWQCompareShown);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    NSString *kind = _kinds[(NSUInteger)section];
    unsigned long count = (unsigned long)_result[kind].count;
    if ([kind isEqualToString:@"changed"]) return WQLocalizedFormat(@"Changed since the backup (%lu)", count);
    if ([kind isEqualToString:@"deleted"]) return WQLocalizedFormat(@"Deleted since the backup (%lu)", count);
    if ([kind isEqualToString:@"new"]) return WQLocalizedFormat(@"New since the backup (%lu)", count);
    return WQLocalizedFormat(@"Could not be read (%lu)", count);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    NSString *kind = _kinds[(NSUInteger)section];
    NSString *text = [kind isEqualToString:@"changed"] ? WQLocalized(@"A restore replaces these with the backup's version.")
        : [kind isEqualToString:@"deleted"] ? WQLocalized(@"A restore brings these back.")
        : [kind isEqualToString:@"new"] ? WQLocalized(@"A restore removes these.")
        : WQLocalized(@"These files have the same size as in the backup, but could not be read to compare them.");
    if (_result[kind].count > kWQCompareShown)
        text = [text stringByAppendingFormat:@" %@", WQLocalizedFormat(@"The first %lu are shown; the Log lists all of them.", (unsigned long)kWQCompareShown)];
    return text;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"item"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"item"];
    NSString *kind = _kinds[(NSUInteger)indexPath.section];
    NSString *relative = _result[kind][(NSUInteger)indexPath.row];
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    c.text = relative.lastPathComponent;
    NSString *folder = relative.stringByDeletingLastPathComponent;
    c.secondaryText = folder.length ? folder : nil;
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    c.secondaryTextProperties.numberOfLines = 2;
    c.image = [UIImage systemImageNamed:[kind isEqualToString:@"changed"] ? @"pencil.circle"
                                        : [kind isEqualToString:@"deleted"] ? @"minus.circle"
                                        : [kind isEqualToString:@"new"] ? @"plus.circle" : @"questionmark.circle"];
    cell.contentConfiguration = c;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

@end

@interface WQAppsViewController () <UIDocumentPickerDelegate>
@end

@implementation WQAppsViewController {
    WQScanTask *_scanTask;
    NSDictionary *_shownScanResult;
    BOOL _resumeScan;
    BOOL _refreshingBackups;
    BOOL _mutating;   // busy with something other than the scan; see setBusy
    NSInteger _shownButtonState;   // which bar buttons scanTaskChanged last built; 0: none yet
    WQScanCancellation *_stoppable;  // the comparison or group measuring that Stop in the bar ends
    NSString *_listNote;   // what the navigation prompt would say, where the tab bar covers it

    NSArray<WQAppItem *> *_apps;
    NSArray<WQAppItem *> *_visibleApps;
    NSString *_query;
    NSString *_status;
    float _fraction;   // progress bar under the status; negative hides it
    BOOL _busy;
    WQScanCancellation *_scanCancellation;
    NSUInteger _scanGeneration;
    BOOL _scanning;
    NSArray<NSString *> *_indexTitles;
    NSDictionary<NSString *, NSNumber *> *_indexRows;
    NSString *_restoreBundleID;
    WQAppItem *_importApp;
}

// Grouped, like the Cache Cleaner: a plain table pins the count header and,
// on iOS 26 and 27, draws it as a band that reached up over the device line
// and left a gap above the first app.
- (instancetype)init { return [super initWithStyle:UITableViewStyleGrouped]; }

- (instancetype)initRestoringBundleID:(NSString *)bundleID
{
    if ((self = [self init])) _restoreBundleID = [bundleID copy];
    return self;
}

static NSString *const kWQAppsSortByNamePref = @"WQAppsSortByName";
// 0 all apps, 1 Apple's, 2 everyone else's, 3 apps with a backup.
static NSString *const kWQAppsFilterPref = @"WQAppsFilter";
// 4 installed, 5 offloaded (issue #28).

typedef NS_ENUM(NSInteger, WQInstallState) { WQInstallUnknown = 0, WQInstallInstalled, WQInstallOffloaded };

// An offloaded app keeps a placeholder bundle (Info.plist and icons) but its
// executable is removed. The bundle path comes from the LaunchServices
// database; *why gets the reason for the Log.
static WQInstallState wq_app_install_state(NSString *bundleID, NSString **why)
{
    NSString *path = bundleID.length ? wq_bundle_path_for_id(bundleID) : nil;
    if (!path.length) { *why = @"no bundle path: not in the app database"; return WQInstallUnknown; }
    // Built-in apps live on the read-only system volume, which this app can't
    // read; they can't be offloaded (removable Apple apps live in bundle
    // containers like everyone else's).
    if ([path hasPrefix:@"/Applications/"] || [path hasPrefix:@"/System/"]) {
        *why = @"built-in: system volume";
        return WQInstallInstalled;
    }
    // Checking whether a path exists works even where reading is refused
    // (iOS 26): the program is almost always named like the bundle
    // (Drive.app/Drive), so finding it there settles "installed" without
    // Info.plist.
    struct stat guessed;
    NSString *guess = [path stringByAppendingPathComponent:path.lastPathComponent.stringByDeletingPathExtension];
    if (lstat(guess.fileSystemRepresentation, &guessed) == 0 && S_ISREG(guessed.st_mode)) {
        *why = @"installed: executable present";
        return WQInstallInstalled;
    }
    NSString *plistPath = [path stringByAppendingPathComponent:@"Info.plist"];
    // Installed apps' bundles refuse reading (iOS 26 and 27.0.1), while an
    // offloaded app's placeholder bundle can be read. A plain read first (no
    // Log line); a token only while tokens for bundles have ever helped.
    NSError *plainError = nil;
    NSData *data = [NSData dataWithContentsOfFile:plistPath options:0 error:&plainError];
    int plainErrno = (int)[plainError.userInfo[NSUnderlyingErrorKey] code];
    static NSInteger tokenAttempts, tokenSuccesses;
    BOOL tryToken = NO;
    @synchronized ([WQAppItem class]) { tryToken = !data && (tokenSuccesses > 0 || tokenAttempts < 3); }
    NSString *readError = nil;
    if (tryToken) {
        data = (wq_grant(path.stringByDeletingLastPathComponent) || wq_grant(path)) ? wq_read(plistPath, 4 * 1024 * 1024, &readError) : nil;
        @synchronized ([WQAppItem class]) { tokenAttempts++; if (data) tokenSuccesses++; }
    }
    id info = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
    if (![info isKindOfClass:NSDictionary.class]) {
        struct stat st;
        BOOL bundleThere = lstat(path.fileSystemRepresentation, &st) == 0;
        BOOL denied = plainErrno == EPERM || plainErrno == EACCES || plainError.code == NSFileReadNoPermissionError;
        if (!data && bundleThere && denied) {
            *why = [NSString stringWithFormat:@"refused: %@ can't be read", path.lastPathComponent];
            return WQInstallUnknown;
        }
        *why = [NSString stringWithFormat:@"%@: %@ (%@)", data ? @"Info.plist not a dictionary" : @"Info.plist unreadable",
                plistPath, data ? @"bad plist" : (readError ?: plainError.localizedDescription ?: @"no reason")];
        if (!data && !bundleThere) *why = [*why stringByAppendingString:@", bundle not visible"];
        return WQInstallUnknown;
    }
    NSString *executable = [info[@"CFBundleExecutable"] isKindOfClass:NSString.class] ? info[@"CFBundleExecutable"] : nil;
    if (!executable.length || [executable containsString:@"/"]) { *why = @"no CFBundleExecutable: in Info.plist"; return WQInstallUnknown; }
    NSString *exePath = [path stringByAppendingPathComponent:executable];
    struct stat st;
    if (lstat(exePath.fileSystemRepresentation, &st) == 0) { *why = @"installed: executable present"; return WQInstallInstalled; }
    int err = errno;
    if (wq_stat(exePath, &st)) { *why = @"installed: executable present"; return WQInstallInstalled; }
    if (err == ENOENT) { *why = [NSString stringWithFormat:@"offloaded: %@ missing from %@", executable, path]; return WQInstallOffloaded; }
    *why = [NSString stringWithFormat:@"executable unchecked: %@ (%s)", exePath, strerror(err)];
    return WQInstallUnknown;
}

static BOOL wq_app_is_apple(WQAppItem *app)
{
    return [app.bundleID hasPrefix:@"com.apple."];
}

static NSString *wq_apps_index_letter(NSString *name)
{
    if (!name.length) return @"#";
    NSString *first = [[name substringWithRange:[name rangeOfComposedCharacterSequenceAtIndex:0]]
                       stringByFoldingWithOptions:NSDiacriticInsensitiveSearch | NSCaseInsensitiveSearch locale:nil].uppercaseString;
    unichar c = first.length ? [first characterAtIndex:0] : 0;
    return (c >= 'A' && c <= 'Z') ? [NSString stringWithCharacters:&c length:1] : @"#";
}

static NSArray<NSString *> *kAppDataParts(void) { return @[@"Documents", @"Library", @"tmp"]; }
static NSArray<NSString *> *kAppBackupParts(void) { return @[@"Documents", @"Library"]; }

// Where a backup part lives in the live folder: an app's Documents or Library
// inside its container, or for an App Group the group folder itself.
static NSString *wq_part_path(NSString *container, NSString *part)
{
    return [part isEqualToString:kWQGroupBackupPart] ? container : [container stringByAppendingPathComponent:part];
}

static NSString *wq_app_backup_root_for_bundle(NSString *bundleID)
{
    if (!WQAppsSupportBundleIDValid(bundleID)) return nil;
    return [wq_app_backup_root() stringByAppendingPathComponent:bundleID];
}

// An app backup is AppBackups/<bundle id>/<date>/{Documents,Library} plus a
// manifest. It is built in a hidden staging folder and only renamed into
// place, with the manifest, once every file was copied: a failed or
// interrupted backup never shows up as one that can be restored.
static NSString *const kBackupManifest = @".wqbackup.plist";
// Checklist entry of a before-restore copy taken while the data kept changing.
static NSString *const kBackupTakenWhileChanging = @"TakenWhileChanging";
// Per-file listing of each part (path -> kind, size, digest prefix), written
// next to the manifest. It is only used to name the files that changed when a
// part no longer matches its manifest hash; it is never trusted for restore.
static NSString *const kBackupListing = @".wqbackup-files.plist";
static NSString *const kBackupStagingPrefix = @".incomplete-";
static NSString *const kBackupReasonBeforeRestore = @"Before restore";

static NSDictionary *wq_backup_manifest(NSString *backup)
{
    struct stat st;
    NSString *path = [backup stringByAppendingPathComponent:kBackupManifest];
    if (lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfFile:path];
    return [manifest isKindOfClass:NSDictionary.class] ? manifest : nil;
}

static BOOL wq_backup_root_child(NSString *path, NSString *bundleID)
{
    NSString *root = [wq_app_backup_root_for_bundle(bundleID) stringByStandardizingPath];
    if (!root.length) return NO;
    NSString *parent = [path.stringByDeletingLastPathComponent stringByStandardizingPath];
    NSString *name = path.lastPathComponent;
    return [parent isEqualToString:root] && name.length && ![name hasPrefix:@"."];
}

static BOOL wq_backup_parts_on_disk(NSString *backup, NSString *bundleID, NSArray<NSString *> *expectedParts,
                                    BOOL hasManifest, NSString **error)
{
    NSArray<NSString *> *allowed = WQAppsSupportBackupParts(bundleID);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *listError = nil;
    NSArray *children = [fm contentsOfDirectoryAtPath:backup error:&listError];
    if (!children) {
        if (error) *error = listError.localizedDescription ?: WQLocalized(@"The backup folder cannot be read");
        return NO;
    }
    NSMutableSet *actual = [NSMutableSet set];
    for (NSString *name in children) {
        if (hasManifest && [name isEqualToString:kBackupManifest]) continue;
        if (hasManifest && [name isEqualToString:kBackupListing]) {
            struct stat listingStat;
            if (lstat([backup stringByAppendingPathComponent:name].fileSystemRepresentation, &listingStat) == 0 &&
                S_ISREG(listingStat.st_mode)) continue;
            if (error) *error = WQLocalizedFormat(@"The backup contains an unexpected item: %@", name);
            return NO;
        }
        if (![allowed containsObject:name]) {
            if (error) *error = WQLocalizedFormat(@"The backup contains an unexpected item: %@", name);
            return NO;
        }
        NSString *part = [backup stringByAppendingPathComponent:name];
        struct stat st;
        if (lstat(part.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) {
            if (error) *error = WQLocalizedFormat(@"The backup part %@ is not a directory", name);
            return NO;
        }
        NSError *partError = nil;
        if (![fm contentsOfDirectoryAtPath:part error:&partError]) {
            if (error) *error = WQLocalizedFormat(@"The backup part %@ cannot be read: %@", name,
                                 partError.localizedDescription ?: WQLocalized(@"unknown error"));
            return NO;
        }
        [actual addObject:name];
    }
    if (![actual isEqualToSet:[NSSet setWithArray:expectedParts]]) {
        if (error) *error = WQLocalized(@"The backup manifest does not match the on-disk parts");
        return NO;
    }
    return YES;
}

// Strict validation is used for current backups and recovery material. A
// no-manifest directory is accepted only as an explicitly unverified legacy
// backup; it never supplies implicit purge instructions for recovery.
static BOOL wq_validate_backup(NSString *backup, NSString *bundleID, BOOL allowLegacy,
                               NSArray<NSString *> **partsOut, NSDictionary **manifestOut,
                               BOOL *verifiedOut, NSString **error)
{
    if (!wq_backup_root_child(backup, bundleID)) {
        if (error) *error = WQLocalized(@"The backup path is outside this app's backup folder");
        return NO;
    }
    struct stat backupStat;
    if (lstat(backup.fileSystemRepresentation, &backupStat) != 0 || !S_ISDIR(backupStat.st_mode)) {
        if (error) *error = WQLocalized(@"The backup folder is missing");
        return NO;
    }
    NSString *manifestPath = [backup stringByAppendingPathComponent:kBackupManifest];
    struct stat manifestStat;
    int manifestResult = lstat(manifestPath.fileSystemRepresentation, &manifestStat);
    if (manifestResult != 0 && errno != ENOENT) {
        if (error) *error = WQLocalizedFormat(@"Cannot inspect the backup manifest (errno %d)", errno);
        return NO;
    }
    BOOL hasManifest = manifestResult == 0;
    if (hasManifest && !S_ISREG(manifestStat.st_mode)) {
        if (error) *error = WQLocalized(@"The backup manifest is not a regular file");
        return NO;
    }
    NSDictionary *manifest = hasManifest ? wq_backup_manifest(backup) : nil;
    NSArray<NSString *> *parts = nil;
    BOOL verified = NO;
    if (hasManifest) {
        NSString *manifestError = nil;
        if (!WQAppsSupportManifestFields(manifest, bundleID, &parts, &manifestError)) {
            if (error) *error = manifestError ? WQLocalized(manifestError) : WQLocalized(@"The backup manifest is invalid");
            return NO;
        }
        verified = YES;
    } else {
        if (!allowLegacy || WQAppsSupportIsGroupID(bundleID)) {   // App Group backups always had one
            if (error) *error = WQLocalized(@"The safety backup has no typed manifest");
            return NO;
        }
        NSMutableArray *legacyParts = [NSMutableArray new];
        NSError *listError = nil;
        NSArray *children = [NSFileManager.defaultManager contentsOfDirectoryAtPath:backup error:&listError];
        if (!children) {
            if (error) *error = listError.localizedDescription ?: WQLocalized(@"The legacy backup cannot be read");
            return NO;
        }
        for (NSString *name in children) {
            if (![(@[@"Documents", @"Library"]) containsObject:name]) {
                if (error) *error = WQLocalizedFormat(@"The legacy backup contains an unexpected item: %@", name);
                return NO;
            }
            [legacyParts addObject:name];
        }
        parts = [legacyParts sortedArrayUsingSelector:@selector(compare:)];
    }
    if (!wq_backup_parts_on_disk(backup, bundleID, parts, hasManifest, error)) return NO;
    if (partsOut) *partsOut = parts;
    if (manifestOut) *manifestOut = manifest;
    if (verifiedOut) *verifiedOut = verified;
    return YES;
}

// Newest first. Current backups are ordered by their manifest timestamp and
// numeric collision sequence, never by the display name's text ordering.
static NSArray<NSDictionary *> *wq_app_backups(NSString *bundleID)
{
    NSString *root = wq_app_backup_root_for_bundle(bundleID);
    NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil];
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *path = [root stringByAppendingPathComponent:name];
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        NSString *validationError = nil;
        NSArray *parts = nil;
        NSDictionary *manifest = nil;
        BOOL verified = NO;
        BOOL valid = wq_validate_backup(path, bundleID, YES, &parts, &manifest, &verified, &validationError);
        BOOL hasManifest = lstat([[path stringByAppendingPathComponent:kBackupManifest] fileSystemRepresentation], &st) == 0;
        if (!valid && !hasManifest) continue;
        // A backup of nothing (older versions saved one when access failed)
        // can't be restored: listed with its reason, like an invalid one.
        BOOL empty = valid && !parts.count;
        if (empty) {
            valid = NO;
            validationError = WQLocalized(@"Empty");
        }
        NSDate *created = [manifest[@"Created"] isKindOfClass:NSDate.class] ? manifest[@"Created"] :
            [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil][NSFileModificationDate] ?: NSDate.distantPast;
        NSUInteger sequence = WQAppsSupportBackupSequence(name);
        if (WQAppsSupportIsInteger(manifest[@"Sequence"]) && [manifest[@"Sequence"] unsignedIntegerValue])
            sequence = [manifest[@"Sequence"] unsignedIntegerValue];
        [out addObject:@{ @"path": path, @"name": name, @"verified": @(valid && verified), @"invalid": @(!valid),
                          @"reason": valid ? (manifest[@"Reason"] ?: @"") : (validationError ?: WQLocalized(@"invalid manifest")),
                          @"created": created, @"sequence": @(sequence),
                          @"changing": @(valid && [manifest[kBackupTakenWhileChanging] isEqual:@YES]) }];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return WQAppsSupportCompareBackupMetadata(b[@"created"], [b[@"sequence"] unsignedIntegerValue], b[@"name"],
                                                    a[@"created"], [a[@"sequence"] unsignedIntegerValue], a[@"name"]);
    }];
    return out;
}

static NSString *wq_backup_label(NSDictionary *__unused backup)
{
    NSString *label = backup[@"name"];
    if ([backup[@"reason"] length]) label = [label stringByAppendingFormat:@" (%@)", WQLocalized(backup[@"reason"])];
    if ([backup[@"changing"] boolValue]) label = [label stringByAppendingString:WQLocalized(@" (taken while the app was writing)")];
    // An invalid one is not "older, unverified": its reason above says what is wrong with it.
    if (![backup[@"verified"] boolValue] && ![backup[@"invalid"] boolValue]) label = [label stringByAppendingString:WQLocalized(@" (older, unverified)")];
    return label;
}

// Whether one of them can be restored. A folder that only looks like a
// backup (a manifest of another app, files added by hand) or an empty one is
// listed, so it can be looked at and removed, but the app is not "backed up"
// by it.
static BOOL wq_has_usable_backup(NSArray<NSDictionary *> *backups)
{
    for (NSDictionary *backup in backups) if (![backup[@"invalid"] boolValue]) return YES;
    return NO;
}

NSSet<NSString *> *wq_apps_backed_up_ids(void)
{
    NSMutableSet<NSString *> *ids = [NSMutableSet new];
    for (NSString *bundleID in [NSFileManager.defaultManager contentsOfDirectoryAtPath:wq_app_backup_root() error:nil]) {
        if ([bundleID hasPrefix:@"."] || !WQAppsSupportBundleIDValid(bundleID)) continue;
        if (wq_has_usable_backup(wq_app_backups(bundleID))) [ids addObject:bundleID];
    }
    return ids;
}

static BOOL wq_validate_container(NSString *container, NSString *bundleID, dev_t expectedDevice,
                                  ino_t expectedInode, NSString **error)
{
    struct stat st;
    if (lstat(container.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) {
        if (error) *error = WQLocalized(@"The app container no longer exists or is not a directory");
        return NO;
    }
    if (expectedDevice && expectedInode && (st.st_dev != expectedDevice || st.st_ino != expectedInode)) {
        if (error) *error = WQLocalized(@"The app container was replaced after it was scanned");
        return NO;
    }
    NSString *label = wq_container_label(container);
    if (!label.length || ![label isEqualToString:bundleID]) {
        if (error) *error = WQLocalized(@"The app container identity no longer matches the selected app");
        return NO;
    }
    return YES;
}

// Sockets, FIFOs and device files are not copied and not compared (see
// WQAppsSupportTreeSignatureOmitting); *omitted gets how many were left out.
// *sourceChanged: the copy failed only because the source was written to
// meanwhile, so trying again may work (a live app container).
static BOOL wq_copy_part_and_verify_noting(NSString *src, NSString *dst, NSUInteger *omitted,
                                           BOOL *sourceChanged, NSString **error)
{
    if (omitted) *omitted = 0;
    if (sourceChanged) *sourceChanged = NO;
    BOOL sourceBeforeExists = NO;
    NSString *sourceBefore = WQAppsSupportTreeSignature(src, YES, &sourceBeforeExists, error);
    if (!sourceBefore) return NO;
    if (!wq_copy_contents(src, dst, error)) {
        // A file deleted mid-copy fails the copy itself.
        if (sourceChanged) {
            NSString *now = WQAppsSupportTreeSignature(src, YES, NULL, NULL);
            if (now && ![now isEqualToString:sourceBefore]) *sourceChanged = YES;
        }
        return NO;
    }
    BOOL srcExists = NO, dstExists = NO;
    NSString *sourceAfter = WQAppsSupportTreeSignature(src, YES, &srcExists, error);
    NSUInteger sourceOmitted = 0;
    NSString *sourceShape = WQAppsSupportTreeSignatureOmitting(src, NO, NULL, &sourceOmitted, error);
    NSString *destinationShape = WQAppsSupportTreeSignature(dst, NO, &dstExists, error);
    if (!sourceAfter || !sourceShape || !destinationShape || !sourceBeforeExists || !srcExists || !dstExists ||
        ![sourceBefore isEqualToString:sourceAfter] ||
        ![sourceShape isEqualToString:destinationShape]) {
        if (error && *error) return NO;
        if (sourceAfter && sourceShape && destinationShape && ![sourceBefore isEqualToString:sourceAfter] &&
            [sourceShape isEqualToString:destinationShape]) {
            // Same files, but the source's dates or inodes moved: something
            // wrote to it while it was copied.
            wq_log(@"copy %@: the source changed while it was copied (the copy itself matches)", src);
            if (sourceChanged) *sourceChanged = YES;
            if (error) *error = WQLocalized(@"The source changed while it was being copied");
            return NO;
        }
        // Name what differs, so a report says which file is the problem.
        NSUInteger total = 0;
        NSArray<NSString *> *differences = WQAppsSupportTreeShapeDifferences(src, dst, 20, &total);
        wq_log(@"copy %@ -> %@: the copy doesn't match (%lu difference(s)%@)", src, dst, (unsigned long)total,
               [sourceBefore isEqualToString:sourceAfter ?: @""] ? @"" : @"; the source also changed meanwhile");
        for (NSString *line in differences) wq_log(@"  %@", line);
        if (total > differences.count) wq_log(@"  … and %lu more", (unsigned long)(total - differences.count));
        // An item added or removed in a live source mid-copy lands here too.
        if (sourceChanged && sourceAfter && ![sourceBefore isEqualToString:sourceAfter]) *sourceChanged = YES;
        NSString *first = differences.firstObject;
        if (error) *error = first.length
            ? WQLocalizedFormat(@"The copy doesn't match the original (%@); the Log lists every difference", first)
            : WQLocalized(@"The copied tree could not be verified (the source changed or the copy is incomplete)");
        return NO;
    }
    if (sourceOmitted) wq_log(@"copy %@: %lu sockets, pipes or device files left out", src, (unsigned long)sourceOmitted);
    if (omitted) *omitted = sourceOmitted;
    return YES;
}

static BOOL wq_copy_part_and_verify(NSString *src, NSString *dst, NSUInteger *omitted, NSString **error)
{
    return wq_copy_part_and_verify_noting(src, dst, omitted, NULL, error);
}

// An App Group folder's own metadata file stays (it holds the folder's
// identity); Documents, Library and tmp can't hold a file with that name.
static BOOL wq_purge_and_verify(NSString *dir, unsigned long long *freed, NSString **error)
{
    if (!wq_purge_contents_keeping_metadata(dir, freed)) return NO;
    struct stat st;
    if (!wq_stat(dir, &st)) return YES;   // a missing part is an acceptable empty result
    if (!S_ISDIR(st.st_mode)) {
        if (error) *error = WQLocalizedFormat(@"%@ is not a directory", dir.lastPathComponent);
        return NO;
    }
    NSError *listError = nil;
    NSArray *remaining = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:&listError]
                          filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF != %@", kWQContainerMetadataName]];
    if (!remaining) {
        if (error) *error = listError.localizedDescription ?: WQLocalizedFormat(@"Cannot read %@", dir.lastPathComponent);
        return NO;
    }
    if (remaining.count) {
        if (error) *error = WQLocalizedFormat(@"Some items remain in %@; keep the app closed and try again", dir.lastPathComponent);
        return NO;
    }
    return YES;
}

// Copies the app's Documents and Library into a new complete backup. Returns
// its path, or nil with *error (nothing is left behind then).
// Copies Documents and Library from `container` (an app's data container,
// or for imports a local folder) into a new verified backup of bundleID.
// `stillValid` (optional) re-checks the source before and after publishing.
// `extraManifest` (optional) adds entries to the manifest (e.g. an import's
// confirmed identity conflict).
static NSString *wq_make_backup_tolerating(NSString *bundleID, NSString *container, NSString *reason,
                                           NSDictionary *extraManifest, BOOL tolerant, BOOL *keptChanging,
                                           BOOL (^stillValid)(NSString **error), NSString **error);

static NSString *wq_make_backup_from(NSString *bundleID, NSString *container, NSString *reason,
                                     NSDictionary *extraManifest,
                                     BOOL (^stillValid)(NSString **error), NSString **error)
{
    return wq_make_backup_tolerating(bundleID, container, reason, extraManifest, NO, NULL, stillValid, error);
}

// `tolerant`: when the data still changes after every attempt, one more copy
// is taken as it comes and marked in its checklist: files written during the
// copy may be caught half-way. Only for the copy kept before a restore the
// user confirmed. *keptChanging (optional) says that a strict backup failed
// for this reason alone, so the caller can ask.
static NSString *wq_make_backup_tolerating(NSString *bundleID, NSString *container, NSString *reason,
                                           NSDictionary *extraManifest, BOOL tolerant, BOOL *keptChanging,
                                           BOOL (^stillValid)(NSString **error), NSString **error)
{
    if (keptChanging) *keptChanging = NO;
    if (!WQAppsSupportBundleIDValid(bundleID)) {
        if (error) *error = WQLocalized(@"The app identifier is not a valid bundle identifier");
        return nil;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    if (stillValid && !stillValid(error)) return nil;
    NSString *root = wq_app_backup_root_for_bundle(bundleID);
    if (!root.length) {
        if (error) *error = WQLocalized(@"Cannot locate the app backup folder");
        return nil;
    }
    [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil])   // leftovers of interrupted runs
        if ([name hasPrefix:kBackupStagingPrefix]) [fm removeItemAtPath:[root stringByAppendingPathComponent:name] error:nil];

    NSString *staging = [root stringByAppendingPathComponent:
                         [kBackupStagingPrefix stringByAppendingString:NSUUID.UUID.UUIDString]];
    if (![fm createDirectoryAtPath:staging withIntermediateDirectories:NO attributes:nil error:nil]) {
        if (error) *error = WQLocalized(@"Cannot create the backup folder");
        return nil;
    }
    // Access first: without a token for the container, lstat of its parts can
    // report "no such file" and the backup would come out empty. An app's
    // data container always holds at least Library, so a container that
    // can't be listed, or seems to hold neither part, fails the backup.
    wq_grant(container);
    NSString *listError = nil;
    NSArray<NSString *> *top = wq_list(container, &listError);
    if (!top) {
        [fm removeItemAtPath:staging error:nil];
        if (error) *error = WQLocalizedFormat(@"WQ Files has no access to the app's data right now (%@). Nothing was backed up; try again.",
                                              listError ?: @"no token");
        return nil;
    }
    BOOL group = WQAppsSupportIsGroupID(bundleID);
    NSArray<NSString *> *backupParts = WQAppsSupportBackupParts(bundleID);
    if (!group && ![top containsObject:@"Documents"] && ![top containsObject:@"Library"]) {
        [fm removeItemAtPath:staging error:nil];
        if (error) *error = WQLocalized(@"The app's data folder holds neither Documents nor Library, so there is nothing to back up.");
        return nil;
    }
    NSMutableArray *parts = [NSMutableArray new];
    NSMutableDictionary<NSString *, NSString *> *partHashes = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, NSDictionary *> *partListings = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, NSNumber *> *omittedSpecial = [NSMutableDictionary new];
    BOOL ok = YES;
    // A live app (or iOS on its behalf: launch snapshots, caches, an
    // extension) can write while the copy runs, most of all right after the
    // app was installed or opened. Each attempt must be snapshot-consistent;
    // when only the source moved, wait and try again, and log what changed
    // between attempts so a report names the files.
    static const NSUInteger kAttempts = 3;
    NSMutableDictionary<NSString *, NSDictionary *> *changedState = nil;
    BOOL takenWhileChanging = NO;
    // The user already saw three strict attempts fail before agreeing to a
    // tolerant copy: one more strict try, then the copy as it comes.
    const NSUInteger strictAttempts = tolerant ? 1 : kAttempts;
    for (NSUInteger attempt = 1; attempt <= strictAttempts + (tolerant ? 1 : 0); attempt++) {
        BOOL changed = NO;
        // The pass after the last strict attempt takes the copy as it comes.
        BOOL lenient = attempt > strictAttempts;
        ok = YES;
        // A part the app created since the last attempt belongs to this one:
        // with the first listing it was skipped and then counted as a change
        // in every attempt.
        NSArray<NSString *> *listedNow = attempt > 1 ? wq_list(container, NULL) : nil;
        if (listedNow) top = listedNow;
        if (error) *error = nil;
        [parts removeAllObjects]; [partHashes removeAllObjects];
        [partListings removeAllObjects]; [omittedSpecial removeAllObjects];
        for (NSString *name in [fm contentsOfDirectoryAtPath:staging error:nil])
            [fm removeItemAtPath:[staging stringByAppendingPathComponent:name] error:nil];
        NSMutableDictionary<NSString *, NSString *> *sourceStates = [NSMutableDictionary new];
        for (NSString *part in backupParts) {
            NSString *src = wq_part_path(container, part);
            struct stat st;
            if (!group && ![top containsObject:part]) continue;   // the app has none (decided from the container listing)
            if (!wq_stat(src, &st)) { ok = NO; if (error) *error = WQLocalizedFormat(@"Cannot access %@", part); break; }
            BOOL sourceExists = NO;
            NSString *sourceState = WQAppsSupportTreeSignature(src, YES, &sourceExists, error);
            if (!sourceState) { ok = NO; break; }
            sourceStates[part] = sourceState;
            NSString *stagedPart = [staging stringByAppendingPathComponent:part];
            NSUInteger omitted = 0;
            if (lenient ? !wq_copy_contents(src, stagedPart, error)
                        : !wq_copy_part_and_verify_noting(src, stagedPart, &omitted, &changed, error)) { ok = NO; break; }
            if (omitted) omittedSpecial[part] = @(omitted);
            BOOL stagedExists = NO;
            NSMutableDictionary<NSString *, NSString *> *listing = [NSMutableDictionary new];
            NSString *contentHash = WQAppsSupportTreeContentSignatureListing(stagedPart, &stagedExists, listing, error);
            if (!contentHash || !stagedExists) {
                ok = NO;
                if (error && !*error) *error = WQLocalized(@"Cannot hash the staged backup part");
                break;
            }
            partHashes[part] = contentHash;
            partListings[part] = listing;
            [parts addObject:part];
        }
        if (ok && lenient) {
            takenWhileChanging = YES;
            wq_log(@"app backup %@: taken while the data was changing; files written during the copy may be incomplete", bundleID);
            break;
        }
        if (ok) {
            for (NSString *part in backupParts) {
                NSString *src = wq_part_path(container, part);
                BOOL sourceExists = NO;
                NSString *sourceState = WQAppsSupportTreeSignature(src, YES, &sourceExists, error);
                NSString *before = sourceStates[part] ?: @"<missing>";
                if (!sourceState || ![before isEqualToString:sourceState]) {
                    ok = NO;
                    changed = sourceState != nil;
                    if (error && !*error) *error = WQLocalized(@"The app data changed while it was being backed up; no snapshot-consistent copy was made");
                    break;
                }
            }
        }
        if (ok || !changed) break;
        // Name what moved since the previous attempt failed the same way.
        NSMutableDictionary<NSString *, NSDictionary *> *now = [NSMutableDictionary new];
        for (NSString *part in backupParts) {
            NSDictionary *items = WQAppsSupportTreeIdentityItems(wq_part_path(container, part));
            if (items) now[part] = items;
        }
        if (changedState) {
            for (NSString *part in backupParts) {
                if (!changedState[part] || !now[part]) continue;
                NSUInteger total = 0;
                NSArray<NSString *> *lines = WQAppsSupportItemDifferences(changedState[part], now[part],
                                                                          @"removed", @"added", 10, &total);
                if (!total) continue;
                wq_log(@"app backup %@: %@ changed during the copy, %lu item(s):", bundleID, part, (unsigned long)total);
                for (NSString *line in lines) wq_log(@"  %@", line);
                if (total > lines.count) wq_log(@"  … and %lu more", (unsigned long)(total - lines.count));
            }
        }
        changedState = now;
        if (attempt < strictAttempts) {
            wq_log(@"app backup %@: the data changed during the copy (attempt %lu of %lu); trying again",
                   bundleID, (unsigned long)attempt, (unsigned long)strictAttempts);
            [NSThread sleepForTimeInterval:2.0 * attempt];
        } else if (attempt == strictAttempts) {
            if (tolerant) continue;   // one lenient pass follows
            if (keptChanging) *keptChanging = YES;
            if (error) *error = WQLocalized(@"The app kept changing its files while they were copied. Close it (swipe it away in the app switcher), wait a moment and try again");
        }
    }
    NSDate *created = NSDate.date;
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat = @"yyyy-MM-dd HH.mm.ss";
    NSString *stamp = [fmt stringFromDate:created];
    NSString *final = [root stringByAppendingPathComponent:stamp];
    NSUInteger sequence = 1;
    for (NSUInteger n = 2; [fm fileExistsAtPath:final]; n++) {
        sequence = n;
        final = [root stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ (%lu)", stamp, (unsigned long)n]];
    }
    NSMutableDictionary *manifest = [NSMutableDictionary dictionaryWithDictionary:extraManifest ?: @{}];
    [manifest addEntriesFromDictionary:@{ @"Complete": @YES, @"BundleID": bundleID, @"Created": created,
                                          @"Parts": parts, @"PartHashes": partHashes,
                                          @"Reason": reason ?: @"", @"Format": @1,
                                          @"Sequence": @(sequence) }];
    // Sockets, pipes and device files hold no data and are never copied.
    if (omittedSpecial.count) manifest[@"OmittedSpecialFiles"] = omittedSpecial;
    if (group) manifest[@"Kind"] = @"AppGroup";
    if (takenWhileChanging) manifest[kBackupTakenWhileChanging] = @YES;
    if (ok) {
        // Diagnostics only: a backup without its listing is still complete.
        NSError *listingError = nil;
        NSData *listingData = [NSPropertyListSerialization dataWithPropertyList:partListings
                                                                         format:NSPropertyListBinaryFormat_v1_0
                                                                        options:0 error:&listingError];
        if (!listingData || ![listingData writeToFile:[staging stringByAppendingPathComponent:kBackupListing]
                                              options:NSDataWritingAtomic error:&listingError])
            wq_log(@"app backup %@: file listing not written (%@)", bundleID, listingError.localizedDescription ?: @"?");
    }
    // Synced: a backup that a restore relies on must still be complete after
    // a power loss (its files were synced as they were copied).
    NSData *manifestData = ok ? [NSPropertyListSerialization dataWithPropertyList:manifest format:NSPropertyListXMLFormat_v1_0
                                                                         options:0 error:NULL] : nil;
    if (ok && (!manifestData || !wq_write_data_durably(manifestData, [staging stringByAppendingPathComponent:kBackupManifest], NULL))) {
        ok = NO;
        if (error) *error = WQLocalized(@"Cannot write the backup manifest");
    }
    BOOL published = NO;
    if (ok) {
        if (stillValid && !stillValid(error)) ok = NO;
    }
    if (ok) {
        if (rename(staging.fileSystemRepresentation, final.fileSystemRepresentation) != 0) {
            ok = NO;
            if (error) *error = WQLocalizedFormat(@"Cannot finish the backup (errno %d)", errno);
        } else {
            published = YES;
            if (!wq_sync_folder(final.stringByDeletingLastPathComponent, NULL)) {
                ok = NO;
                if (error) *error = WQLocalized(@"Cannot write the backup manifest");
            }
            NSString *validationError = nil;
            if (ok && (!wq_validate_backup(final, bundleID, NO, NULL, NULL, NULL, &validationError) ||
                       (stillValid && !stillValid(&validationError)))) {
                ok = NO;
                if (error) *error = validationError ?: WQLocalized(@"The app container changed while the backup was being finalized");
            }
        }
    }
    if (!ok) {
        [fm removeItemAtPath:published ? final : staging error:nil];
        wq_log(@"app backup %@: FAILED (%@)", bundleID, error && *error ? *error : @"?");
        return nil;
    }
    wq_log(@"app backup %@ -> %@ (%@)", bundleID, final.lastPathComponent, [parts componentsJoinedByString:@", "]);
    return final;
}

#pragma mark - Import as Backup

static NSString *const kBackupReasonImported = @"Imported";

static NSString *wq_make_app_backup_tolerating(NSString *bundleID, NSString *container, dev_t expectedDevice,
                                               ino_t expectedInode, NSString *reason, BOOL tolerant,
                                               BOOL *keptChanging, NSString **error)
{
    return wq_make_backup_tolerating(bundleID, container, reason, nil, tolerant, keptChanging, ^BOOL(NSString **validationError) {
        return wq_validate_container(container, bundleID, expectedDevice, expectedInode, validationError);
    }, error);
}

static NSString *wq_make_app_backup(NSString *bundleID, NSString *container, dev_t expectedDevice,
                                    ino_t expectedInode, NSString *reason, NSString **error)
{
    return wq_make_app_backup_tolerating(bundleID, container, expectedDevice, expectedInode, reason, NO, NULL, error);
}

#pragma mark - App Groups

// An App Group folder as an item that backs up and restores like an app:
// nil unless the folder exists and still carries `groupID`. Measures it.
static WQAppItem *wq_group_item(NSString *folder, NSString *groupID, WQScanCancellation *stopMeasuring)
{
    struct stat st;
    if (!wq_stat(folder, &st) && !(wq_grant(folder) && wq_stat(folder, &st))) return nil;
    if (!S_ISDIR(st.st_mode)) return nil;
    NSString *label = wq_container_label(folder);
    if (![label isEqualToString:groupID]) {
        if (label.length) wq_log(@"app groups: %@ is now %@, not %@; skipped", folder.lastPathComponent, label, groupID);
        return nil;
    }
    WQAppItem *group = [WQAppItem new];
    group.container = folder;
    group.bundleID = groupID;
    group.name = groupID;
    group.isGroup = YES;
    group.hasAccess = YES;
    group.hasIdentity = YES;
    group.containerDevice = st.st_dev;
    group.containerInode = st.st_ino;
    unsigned long long bytes = 0;
    // Stopped: the group is offered without its size.
    group.sizeKnown = wq_measure_tree(folder, stopMeasuring, &bytes) == WQMeasureResultKnown;
    group.bytes = bytes;
    group.backups = wq_app_backups(groupID);
    return group;
}

// The group identifiers whose names tie them to `bundleID`, from the apps'
// records (no folder is opened): closest first.
static NSArray<NSString *> *wq_group_ids_for_app(NSString *bundleID)
{
    NSMutableDictionary<NSString *, NSNumber *> *relations = [NSMutableDictionary new];
    for (NSString *groupID in wq_ls_group_folders().allValues) {
        NSInteger relation = WQAppsSupportGroupRelation(groupID, bundleID);
        if (relation > 0) relations[groupID] = @(relation);
    }
    return [relations.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSComparisonResult r = [relations[b] compare:relations[a]];
        return r != NSOrderedSame ? r : [a compare:b];
    }];
}

// The App Group folders for those identifiers that exist now. Off the main
// thread: it can read the LaunchServices database again, and measures.
static NSArray<WQAppItem *> *wq_group_items(NSArray<NSString *> *groupIDs, WQScanCancellation *stopMeasuring)
{
    wq_load_display_names();
    NSDictionary<NSString *, NSString *> *folders = wq_ls_group_folders();
    NSMutableArray<WQAppItem *> *out = [NSMutableArray new];
    for (NSString *groupID in groupIDs) {
        for (NSString *folder in [folders keysOfEntriesPassingTest:^BOOL(NSString *__unused key, NSString *value, BOOL *__unused stop) {
                 return [value isEqualToString:groupID]; }].allObjects) {
            WQAppItem *group = wq_group_item(folder, groupID, stopMeasuring);
            if (!group) continue;
            [out addObject:group];
            break;
        }
    }
    return out;
}

#pragma mark - Shortcuts

static void wq_restore_backup(WQAppItem *app, NSString *backup, NSDictionary<NSString *, NSString *> *accepted,
                              BOOL tolerateChanging, BOOL *keptChanging,
                              BOOL *restored, NSString **title, NSString **message);
static NSDictionary<NSString *, NSString *> *wq_backup_edited_parts(NSString *backup, NSString *bundleID, NSDictionary **approved,
                                                                    NSDictionary<NSString *, NSString *> **details, NSString **error);

// The data container of an app, from the LaunchServices database (no scan:
// a shortcut may run with nobody there to answer the full-scan question).
// The identity read here pins the folder for the action that follows.
// `extensions`: also the container of an app extension, which the Cache
// Cleaner lists (and copies the identifier of) like an app.
static NSArray<NSString *> *wq_shortcut_container_roots(BOOL extensions)
{
    NSString *apps = @"/private/var/mobile/Containers/Data/Application";
    return extensions ? @[apps, @"/private/var/mobile/Containers/Data/PluginKitPlugin"] : @[apps];
}

static NSString *wq_shortcut_app_container(NSString *bundleID, BOOL extensions, dev_t *device, ino_t *inode, NSString **error)
{
    if (!WQAppsSupportBundleIDValid(bundleID)) {
        if (error) *error = WQLocalized(@"The app identifier is not a valid bundle identifier");
        return nil;
    }
    if ([bundleID isEqualToString:NSBundle.mainBundle.bundleIdentifier]) {
        if (error) *error = WQLocalized(@"WQ Files' own data can't be cleaned or backed up with this action.");
        return nil;
    }
    if (!wq_display_names_loaded()) wq_load_display_names();
    NSString *home = [NSHomeDirectory() stringByResolvingSymlinksInPath];
    NSString *found = nil, *stale = nil;
    struct stat st;
    for (NSString *path in wq_ls_container_paths(nil)) {
        BOOL app = [path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"];
        BOOL extension = extensions && [path hasPrefix:@"/private/var/mobile/Containers/Data/PluginKitPlugin/"];
        if (!app && !extension) continue;
        if (![wq_bundle_id_for_container(path) isEqualToString:bundleID]) continue;
        if ([[path stringByResolvingSymlinksInPath] isEqualToString:home]) continue;   // never WQ Files itself
        // The database also remembers folders of earlier installs: the one
        // that still exists is the app's.
        if (wq_grant(path) && wq_stat(path, &st) && S_ISDIR(st.st_mode)) { found = path; break; }
        stale = path;
    }
    // The database does not list every container (many extensions are
    // missing, issue #93): look on disk, as the Cache Cleaner does, by the
    // identifier each folder carries.
    if (!found) {
        for (NSString *root in wq_shortcut_container_roots(extensions)) {
            for (NSString *path in wq_enumerate(root, 0, nil, nil) ?: @[]) {
                if ([[path stringByResolvingSymlinksInPath] isEqualToString:home]) continue;
                if (!(wq_grant(path) && wq_stat(path, &st) && S_ISDIR(st.st_mode))) continue;
                if ([wq_container_label(path) isEqualToString:bundleID]) { found = path; break; }
            }
            if (found) break;
        }
        if (found) wq_log(@"shortcut: %@ is not in the app database; found its container on disk", bundleID);
    }
    if (!found) {
        wq_log(@"shortcut: no data container for %@ (%@)", bundleID,
               stale ? [@"gone or not accessible: " stringByAppendingString:stale] : @"not in the app database");
        if (error) *error = stale ? WQLocalized(@"The app container no longer exists or is not a directory")
                                  : WQLocalized(@"No app with this identifier was found. Use Copy Bundle ID in Apps or Cache Cleaner to get it.");
        return nil;
    }
    *device = st.st_dev;
    *inode = st.st_ino;
    // The folder's own identifier has to agree with the database.
    return wq_validate_container(found, bundleID, st.st_dev, st.st_ino, error) ? found : nil;
}

// Empties one cache folder of a container a Shortcuts action has just
// validated. The folder is looked at first and emptied only if it is still
// that same folder when it is opened: by path alone, something put there
// between the two steps (a link, another folder) would have been emptied.
// A folder that isn't there is fine; anything that is not a folder is not.
static BOOL wq_shortcut_purge_cache_folder(NSString *container, NSString *relative, unsigned long long *freed)
{
    NSString *path = [container stringByAppendingPathComponent:relative];
    struct stat st;
    if (!wq_stat(path, &st)) return errno == ENOENT || errno == ENOTDIR;
    if (!S_ISDIR(st.st_mode)) return NO;
    return wq_purge_contents_expecting(path, st.st_dev, st.st_ino, freed, nil);
}

WQShortcutResult *wq_shortcut_clean_caches(NSString *bundleID)
{
    WQShortcutResult *refusal = wq_shortcut_refusal(YES);
    if (refusal) return refusal;
    return wq_shortcut_perform([@"clean caches of " stringByAppendingString:bundleID ?: @"?"], WQShortcutGateDelete, ^WQShortcutResult *{
        dev_t device = 0;
        ino_t inode = 0;
        NSString *error = nil;
        NSString *container = wq_shortcut_app_container(bundleID, YES, &device, &inode, &error);
        if (!container) return wq_shortcut_failure(error);
        unsigned long long freed = 0;
        BOOL allRemoved = YES;
        // What the Cache Cleaner clears for an app: Library/Caches and tmp.
        for (NSString *relative in @[@"Library/Caches", @"tmp"]) {
            // Again before each folder: the app may have been removed meanwhile.
            if (!wq_validate_container(container, bundleID, device, inode, &error)) return wq_shortcut_failure(error);
            if (!wq_shortcut_purge_cache_folder(container, relative, &freed)) allRemoved = NO;
        }
        if (!allRemoved) wq_log(@"shortcut: some cache items of %@ could not be removed", bundleID);
        // Nothing freed and something refused: not a success. A partly
        // cleaned cache is one (files an app holds open stay, as in the app).
        if (!allRemoved && !freed) return wq_shortcut_failure(WQLocalized(@"Some items could not be removed (see Log)"));
        WQShortcutResult *result = [WQShortcutResult new];
        result.ok = YES;
        result.path = container;
        result.bytes = freed;
        return result;
    });
}

WQShortcutResult *wq_shortcut_clean_all_caches(void)
{
    WQShortcutResult *refusal = wq_shortcut_refusal(YES);
    if (refusal) return refusal;
    return wq_shortcut_perform(@"clean the caches of all apps", WQShortcutGateDelete, ^WQShortcutResult *{
        NSString *home = [NSHomeDirectory() stringByResolvingSymlinksInPath];
        NSString *ownID = NSBundle.mainBundle.bundleIdentifier;
        unsigned long long freed = 0;
        NSUInteger cleaned = 0, skipped = 0, roots = 0, excluded = 0;
        WQShortcutResult *switchedOff = nil;
        // Every app and extension container on disk, as the Cache Cleaner
        // finds them. One that can't be cleaned is left out, not the end of
        // the action: a shortcut should not stop at the first odd app.
        for (NSString *root in wq_shortcut_container_roots(YES)) {
            NSArray<NSString *> *containers = wq_enumerate(root, 0, nil, nil);
            if (!containers) {
                wq_log(@"shortcut: clean all caches: %@ can't be listed", root);
                continue;
            }
            roots++;
            if (switchedOff) break;
            for (NSString *container in containers) { @autoreleasepool {
                if ([[container stringByResolvingSymlinksInPath] isEqualToString:home]) continue;   // never WQ Files itself
                // This runs for minutes: a switch turned off meanwhile stops
                // it at the next app, like Clear Data between its parts.
                if ((switchedOff = wq_shortcut_refusal(YES))) break;
                struct stat st;
                if (!(wq_grant(container) && wq_stat(container, &st) && S_ISDIR(st.st_mode))) { skipped++; continue; }
                NSString *bundleID = wq_container_label(container);
                if (!bundleID.length) { skipped++; continue; }
                if ([bundleID isEqualToString:ownID]) continue;
                // Settings → Excluded Apps: never cleaned in bulk. Clean App
                // Cache with the app named still cleans it.
                if (wq_app_excluded(bundleID)) { excluded++; continue; }
                BOOL allRemoved = YES;
                for (NSString *relative in @[@"Library/Caches", @"tmp"]) {
                    if (!wq_validate_container(container, bundleID, st.st_dev, st.st_ino, NULL)) { allRemoved = NO; break; }
                    if (!wq_shortcut_purge_cache_folder(container, relative, &freed)) allRemoved = NO;
                }
                if (allRemoved) cleaned++;
                else skipped++;
            } }
        }
        if (switchedOff) {
            wq_log(@"shortcut: clean all caches: stopped, its switch was turned off; %lu containers cleaned before that, %llu bytes freed",
                   (unsigned long)cleaned, freed);
            return switchedOff;
        }
        if (!roots) return wq_shortcut_failure(WQLocalized(@"The app containers can't be listed on this device"));
        wq_log(@"shortcut: clean all caches: %lu containers cleaned, %lu not or only partly, %lu excluded, %llu bytes freed",
               (unsigned long)cleaned, (unsigned long)skipped, (unsigned long)excluded, freed);
        WQShortcutResult *result = [WQShortcutResult new];
        result.ok = YES;
        result.bytes = freed;
        return result;
    });
}

WQShortcutResult *wq_shortcut_backup_app(NSString *bundleID)
{
    // The backup lands in Documents/AppBackups, which the Files app shows:
    // like Copy and Move, it takes data out, so it needs the Read switch too.
    WQShortcutResult *refusal = wq_shortcut_refusal(NO) ?: wq_shortcut_read_refusal();
    if (refusal) return refusal;
    return wq_shortcut_perform([@"back up " stringByAppendingString:bundleID ?: @"?"], WQShortcutGateChange, ^WQShortcutResult *{
        WQShortcutResult *noReading = wq_shortcut_read_refusal();
        if (noReading) return noReading;
        dev_t device = 0;
        ino_t inode = 0;
        NSString *error = nil;
        NSString *container = wq_shortcut_app_container(bundleID, NO, &device, &inode, &error);
        if (!container) return wq_shortcut_failure(error);
        NSString *backup = wq_make_app_backup(bundleID, container, device, inode, nil, &error);
        if (!backup) return wq_shortcut_failure(error);
        WQShortcutResult *result = [WQShortcutResult new];
        result.ok = YES;
        result.path = backup;
        return result;
    });
}

// The folder that carries `groupID` now, from the LaunchServices database (no
// scan, and nothing is measured: a shortcut should not wait for that).
static NSString *wq_shortcut_group_folder(NSString *groupID, dev_t *device, ino_t *inode, NSString **error)
{
    if (!WQAppsSupportIsGroupID(groupID)) {
        if (error) *error = WQLocalized(@"This is not an App Group identifier. Group identifiers start with group., for example group.com.example.app.");
        return nil;
    }
    wq_load_display_names();
    NSDictionary<NSString *, NSString *> *folders = wq_ls_group_folders();
    for (NSString *folder in [folders.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if (![folders[folder] isEqualToString:groupID]) continue;
        struct stat st;
        if (!(wq_grant(folder) && wq_stat(folder, &st)) || !S_ISDIR(st.st_mode)) continue;
        // The folder's own identifier has to agree with the database.
        if (![wq_container_label(folder) isEqualToString:groupID]) continue;
        *device = st.st_dev;
        *inode = st.st_ino;
        return folder;
    }
    wq_log(@"shortcut: no folder for the App Group %@", groupID);
    if (error) *error = WQLocalized(@"No App Group with this identifier was found. Use Copy Identifier in Apps → App Groups… to get it.");
    return nil;
}

WQShortcutResult *wq_shortcut_backup_group(NSString *groupID)
{
    // The backup lands in Documents/AppBackups, which the Files app shows:
    // like Copy and Move, it takes data out, so it needs the Read switch too.
    WQShortcutResult *refusal = wq_shortcut_refusal(NO) ?: wq_shortcut_read_refusal();
    if (refusal) return refusal;
    return wq_shortcut_perform([@"back up " stringByAppendingString:groupID ?: @"?"], WQShortcutGateChange, ^WQShortcutResult *{
        WQShortcutResult *noReading = wq_shortcut_read_refusal();
        if (noReading) return noReading;
        dev_t device = 0;
        ino_t inode = 0;
        NSString *error = nil;
        NSString *folder = wq_shortcut_group_folder(groupID, &device, &inode, &error);
        if (!folder) return wq_shortcut_failure(error);
        NSString *backup = wq_make_app_backup(groupID, folder, device, inode, nil, &error);
        if (!backup) return wq_shortcut_failure(error);
        WQShortcutResult *result = [WQShortcutResult new];
        result.ok = YES;
        result.path = backup;
        return result;
    });
}

// Restores one of WQ Files' own backups, named by its folder (as List App
// Backups gives it), into the app or App Group it belongs to. The same restore
// as in the app, with its safety backup and rollback. What the app asks about
// first, a shortcut can't answer: such a backup is refused here.
WQShortcutResult *wq_shortcut_restore_backup(NSString *backupPath)
{
    WQShortcutResult *refusal = wq_shortcut_refusal(NO);
    if (refusal) return refusal;
    NSString *backup = [backupPath isKindOfClass:NSString.class] ? backupPath.stringByStandardizingPath : @"";
    return wq_shortcut_perform([@"restore backup " stringByAppendingString:backup], WQShortcutGateChange, ^WQShortcutResult *{
        // AppBackups/<identifier>/<backup>: the identifier is the folder above.
        NSString *identifier = backup.stringByDeletingLastPathComponent.lastPathComponent;
        if (!backup.isAbsolutePath || !WQAppsSupportBundleIDValid(identifier) || !wq_backup_root_child(backup, identifier))
            return wq_shortcut_failure(WQLocalized(@"This is not the folder of an app backup. List App Backups gives the folders that can be restored."));
        NSString *error = nil;
        BOOL verified = NO;
        NSDictionary *manifest = nil;
        if (!wq_validate_backup(backup, identifier, YES, NULL, &manifest, &verified, &error))
            return wq_shortcut_failure(WQLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.", error ?: WQLocalized(@"invalid manifest")));
        // A copy taken while the app was writing can hold half-written files.
        // The app labels it and a person decides; a shortcut can't.
        if ([manifest[kBackupTakenWhileChanging] isEqual:@YES]) {
            wq_log(@"shortcut: backup %@ of %@ was taken while the app was writing; left to the app", backup.lastPathComponent, identifier);
            return wq_shortcut_failure(WQLocalized(@"This backup is unverified or was changed after it was made. Restore it in WQ Files, which shows what is different and asks first."));
        }
        NSDictionary *approved = nil;
        NSDictionary *edited = verified ? wq_backup_edited_parts(backup, identifier, &approved, NULL, &error) : nil;
        if (verified && !edited)
            return wq_shortcut_failure(WQLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.", error ?: WQLocalized(@"see Log")));
        if (!verified || edited.count) {
            wq_log(@"shortcut: backup %@ of %@ is %@; left to the app", backup.lastPathComponent, identifier,
                   verified ? @"edited" : @"unverified");
            return wq_shortcut_failure(WQLocalized(@"This backup is unverified or was changed after it was made. Restore it in WQ Files, which shows what is different and asks first."));
        }
        BOOL group = WQAppsSupportIsGroupID(identifier);
        dev_t device = 0;
        ino_t inode = 0;
        NSString *container = group ? wq_shortcut_group_folder(identifier, &device, &inode, &error)
                                    : wq_shortcut_app_container(identifier, NO, &device, &inode, &error);
        if (!container) return wq_shortcut_failure(error);
        WQAppItem *app = [WQAppItem new];
        app.container = container;
        app.bundleID = identifier;
        app.name = group ? identifier : (wq_display_name(identifier) ?: identifier);
        app.isGroup = group;
        app.hasAccess = YES;
        app.hasIdentity = YES;
        app.containerDevice = device;
        app.containerInode = inode;
        app.backups = @[];
        BOOL restored = NO;
        NSString *title = nil, *message = nil;
        // Nobody is there to confirm a copy taken while the app writes: strict.
        wq_restore_backup(app, backup, nil, NO, NULL, &restored, &title, &message);
        if (!restored) return wq_shortcut_failure(message ?: title);
        WQShortcutResult *result = [WQShortcutResult new];
        result.ok = YES;
        result.path = container;
        return result;
    });
}

WQShortcutResult *wq_shortcut_list_backups(NSString *identifier)
{
    return wq_shortcut_perform([@"list backups of " stringByAppendingString:identifier ?: @"?"], WQShortcutGateRead, ^WQShortcutResult *{
        // An app's or a group's identifier; the app need not be installed.
        if (!WQAppsSupportBundleIDValid(identifier))
            return wq_shortcut_failure(WQLocalized(@"The app identifier is not a valid bundle identifier"));
        NSMutableArray<NSString *> *paths = [NSMutableArray new];
        // Newest first, as the app lists them, but only what Restore App
        // Backup takes: no unverified backup and no copy taken while the app
        // was writing. The copies WQ Files keeps of the data from before a
        // restore are left out too: with them, "restore the first item" run
        // twice undid itself.
        for (NSDictionary *backup in wq_app_backups(identifier)) {
            if (![backup[@"path"] isKindOfClass:NSString.class]) continue;
            if (![backup[@"verified"] boolValue] || [backup[@"changing"] boolValue]) continue;
            if ([backup[@"reason"] isEqual:kBackupReasonBeforeRestore]) continue;
            [paths addObject:backup[@"path"]];
        }
        WQShortcutResult *result = [WQShortcutResult new];
        result.ok = YES;
        result.paths = paths;
        return result;
    });
}

static BOOL wq_dir_size_cancellable(NSString *dir, NSString *taskID, WQScanCancellation *cancellation,
                                     unsigned long long *sizeOut, BOOL *completeOut)
{
    if (completeOut) *completeOut = NO;
    if (sizeOut) *sizeOut = 0;
    if (cancellation.isCancelled) return NO;
    unsigned long long total = 0;
    WQMeasureResult result = wq_measure_tree_resumable(dir, @"apps", taskID, cancellation, &total, ^(void (^work)(void)) { wq_scan_read(work); });
    if (result == WQMeasureResultCancelled) return NO;
    if (sizeOut) *sizeOut = total;
    if (completeOut) *completeOut = result != WQMeasureResultLimited;
    return YES;
}


- (NSDictionary *)snapshotRows:(NSArray<WQAppItem *> *)rows note:(NSString *)note
{
    NSMutableArray *saved = [NSMutableArray new];
    for (WQAppItem *item in rows) {
        NSMutableDictionary *encoded = [WQScanEncode(item, @[@"container", @"bundleID", @"name", @"bytes", @"sizeKnown", @"hasAccess", @"hasIdentity", @"containerDevice", @"containerInode", @"installState"]) mutableCopy];
        [saved addObject:encoded];
    }
    return @{@"rows": saved, @"note": note ?: @""};
}

- (void)storeIconsChanged:(NSNotification *)note { (void)note; wq_reload_visible_rows(self.tableView); }

- (void)scanTaskChanged:(NSNotification *__unused)notification
{
    if (_busy && !_scanning && !_scanTask.running) return; // preserve mutation progress
    NSDictionary *result = _scanTask.result;
    BOOL resultChanged = result && result != _shownScanResult;
    if (resultChanged) {
        // The result rows carry no backups. Keep the ones the list already
        // knew until refreshBackups reads them again: otherwise the Backed Up
        // filter empties the list after every rescan and fills it again.
        NSMutableDictionary<NSString *, NSArray *> *knownBackups = [NSMutableDictionary new];
        for (WQAppItem *old in _apps)
            if (old.bundleID.length && old.backups.count) knownBackups[old.bundleID] = old.backups;
        NSMutableArray *rows = [NSMutableArray new];
        for (id encoded in [result[@"rows"] isKindOfClass:NSArray.class] ? result[@"rows"] : @[]) {
            if (![encoded isKindOfClass:NSDictionary.class]) continue;
            WQAppItem *item = [WQAppItem new];
            WQScanDecode(item, encoded, @[@"container", @"bundleID", @"name"], @[@"bytes", @"sizeKnown", @"hasAccess", @"hasIdentity", @"containerDevice", @"containerInode", @"installState"]);
            item.backups = (item.bundleID.length ? knownBackups[item.bundleID] : nil) ?: @[];
            [rows addObject:item];
        }
        _apps = rows;
        _shownScanResult = result;
        [self rebuildVisibleApps];
    }
    _scanning = _scanTask.running;
    _fraction = _scanning && !_scanTask.paused ? _scanTask.fraction : -1;
    if (!_mutating) _status = _scanning ? (_scanTask.paused ? WQLocalized(@"Scan paused") :
        (_scanTask.status.length ? WQLocalized(_scanTask.status) : WQLocalized(@"Scan queued; previous results kept"))) :
        (_scanTask.status.length ? WQLocalized(_scanTask.status) : ([result[@"note"] isKindOfClass:NSString.class] && [result[@"note"] length] ? result[@"note"] : nil));
    NSString *prompt = nil;
    // While a scan runs, the date of the last one reads like this scan's:
    // the status row shows the scan instead. Paused, the old results (and
    // their date) are what the list shows, so the line comes back.
    BOOL activelyScanning = _scanning && !_scanTask.paused;
    if (_scanTask.finishedAt && !activelyScanning) {
        NSString *date = [NSDateFormatter localizedStringFromDate:_scanTask.finishedAt dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle];
        prompt = WQLocalizedFormat(@"Last scanned %@ · Pull to refresh", date);
    }
    _busy = _scanning || _mutating;   // a scan from another screen must not unlock a running restore
    if (_scanTask.persistenceFailed) prompt = WQLocalized(@"Could not save scan state. Keep WQ Files open.");
    // The iPad's tab bar sits where the prompt is drawn: the list shows it then.
    BOOL covered = wq_tab_bar_covers_prompt(self);
    if (covered) self.navigationItem.prompt = nil;
    else if (prompt || activelyScanning) self.navigationItem.prompt = prompt;
    _listNote = covered ? prompt : nil;
    if (!_scanning) [self.refreshControl endRefreshing];
    [self.tableView reloadData];
    // New bar buttons only when they change: built for every measured app,
    // they closed an open Sort menu hundreds of times per scan.
    NSInteger buttonState = 1 + (_scanTask.running ? 1 : 0) + (_scanTask.userPaused ? 2 : 0);
    if (buttonState != _shownButtonState || resultChanged) {
        _shownButtonState = buttonState;
        NSMutableArray *buttons = [NSMutableArray arrayWithObject:[self sortButton]];
        if (_scanTask.running || _scanTask.userPaused) {
            [buttons insertObject:[[UIBarButtonItem alloc] initWithTitle:WQLocalized(_scanTask.running ? @"Pause Scan" : @"Resume Scan")
                style:UIBarButtonItemStylePlain target:self action:@selector(toggleScan)] atIndex:0];
        }
        self.navigationItem.rightBarButtonItems = buttons;
    }
    if (self.navigationController) wq_set_tab_busy(self.navigationController, WQLocalizedNullable(@"Apps"), !_scanTask.running ? WQTabBusyNone : wq_scan_task_waiting(_scanTask) ? WQTabBusyWaiting : WQTabBusyRunning);
    if (resultChanged && !_scanning && (self.view.window || _restoreBundleID)) [self refreshBackups];
}

- (void)toggleScan
{
    if (_mutating) return;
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
    _fraction = -1;
    self.title = WQLocalizedNullable(@"Apps");
    if (wq_prism_enabled()) {
        wq_prism_install_background(self);
        self.tableView.backgroundColor = [UIColor clearColor];
    }
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = WQLocalizedNullable(@"Search apps");
    self.navigationItem.rightBarButtonItem = [self sortButton];
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
    self.tableView.tableHeaderView = wq_device_header(self.view.bounds.size.width);
    self.tableView.sectionHeaderTopPadding = 0;   // the device header already leaves space
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(userRefresh) forControlEvents:UIControlEventValueChanged];
    _scanTask = [WQScanTask taskNamed:@"apps"];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(scanTaskChanged:) name:WQScanTaskChangedNotification object:_scanTask];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(storeIconsChanged:) name:WQStoreIconsChangedNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(excludedAppsChanged) name:WQExcludedAppsChangedNotification object:nil];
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

// Pull to refresh: rescan the containers instead of reusing the shared scan,
// and look for the app name database again if it wasn't found before.
- (void)userRefresh
{
    // A restore, backup, clear or import is running: a scan started now
    // would take over the busy state and unlock the list under it.
    if (_mutating) { [self.refreshControl endRefreshing]; return; }
    wq_enumerate_invalidate();
    wq_display_names_reset_miss();
    [self scan];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self scanTaskChanged:nil];
    // A kept or restored list older than 10 minutes rescans on its own (the
    // old list stays visible meanwhile); pull to refresh rescans any time.
    NSDate *finished = _scanTask.finishedAt;
    if (!_scanning && !_busy && !_scanTask.running && !_scanTask.userPaused && finished && -finished.timeIntervalSinceNow > 600.0) {
        [self scan];
        return;
    }
    if (!_scanning && _apps) [self refreshBackups];
}


- (void)refreshBackups
{
    _refreshingBackups = YES;
    NSArray<WQAppItem *> *apps = _apps;
    NSUInteger generation = _scanGeneration;
    dispatch_async(wq_io(), ^{
        NSMutableArray *lists = [NSMutableArray arrayWithCapacity:apps.count];
        for (WQAppItem *app in apps) [lists addObject:app.bundleID.length ? wq_app_backups(app.bundleID) : @[]];
        dispatch_async(dispatch_get_main_queue(), ^{
            // Not this list any more (or a scan owns the rows): drop the
            // result, but do not leave the flag set. offerPendingRestore
            // refuses while it is set, and a later scan does not clear it.
            if (generation != self->_scanGeneration || self->_scanning) {
                self->_refreshingBackups = NO;
                return;
            }
            self->_refreshingBackups = NO;
            BOOL changed = NO;
            for (NSUInteger i = 0; i < apps.count; i++) {
                if ([apps[i].backups isEqualToArray:lists[i]]) continue;
                apps[i].backups = lists[i];
                changed = YES;
            }
            if (changed) {
                [self rebuildVisibleApps];
                [self.tableView reloadData];
            }
            [self offerPendingRestore];
        });
    });
}

- (void)setBusy:(BOOL)busy status:(NSString *)status
{
    _busy = busy;
    // A restore, backup, clear, import or comparison. Also when one starts
    // while a scan runs (the automatic rescan on coming back from Compare):
    // the scan's end must not unlock the list under it.
    _mutating = busy;
    _status = status;
    _fraction = -1;
    [self.tableView reloadData];
    if (!busy && _stoppable) {
        // Stop leaves the bar with what it stopped.
        _stoppable = nil;
        _shownButtonState = 0;
        [self scanTaskChanged:nil];
    }
}

// Work that only reads (a comparison, measuring App Groups) can be stopped:
// Stop takes the place of the bar buttons until setBusy:NO.
- (WQScanCancellation *)showStop
{
    _stoppable = [WQScanCancellation new];
    self.navigationItem.rightBarButtonItems = @[[[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Stop")
        style:UIBarButtonItemStylePlain target:self action:@selector(stopReading)]];
    return _stoppable;
}

- (void)stopReading { [_stoppable cancel]; }

// Watchdog for the app scan: each step records what it's doing; a timer logs
// any step that stays unchanged for 10 s, so a hang shows up in the Log.
static NSObject *gAppScanStepLock;
static NSString *gAppScanStep;
static CFAbsoluteTime gAppScanStepAt;
static NSUInteger gAppScanStepSerial;

static void WQAppScanStep(NSString *step)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gAppScanStepLock = [NSObject new]; });
    @synchronized (gAppScanStepLock) {
        gAppScanStep = [step copy];
        gAppScanStepAt = CFAbsoluteTimeGetCurrent();
        gAppScanStepSerial++;
    }
}

// The scan the watchdog belongs to: a newer scan starts its own, and the
// older chain ends instead of reporting the new scan's steps as well.
static __weak WQScanCancellation *gAppScanWatched;

static void WQAppScanWatch(WQScanCancellation *cancellation, NSUInteger lastSerial, NSUInteger reported)
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *step = nil;
        NSUInteger serial = 0;
        double age = 0;
        @synchronized (gAppScanStepLock) {
            step = gAppScanStep;
            serial = gAppScanStepSerial;
            age = CFAbsoluteTimeGetCurrent() - gAppScanStepAt;
        }
        if (!step || gAppScanWatched != cancellation) return;   // scan finished, or a newer one has its own watchdog
        NSUInteger nowReported = serial == lastSerial ? reported : 0;
        if (age >= 10 && nowReported < 6) {
            wq_log(@"app scan: still %@ after %.0f s%@", step, age, cancellation.isCancelled ? @" (screen left)" : @"");
            nowReported++;
        }
        WQAppScanWatch(cancellation, serial, nowReported);
    });
}

- (void)scan
{
    // Refresh supersedes a scan; navigating away does not cancel it.
    WQScanCancellation *cancellation = [WQScanCancellation new];
    NSUInteger taskGeneration = [_scanTask beginFresh:!_resumeScan cancel:^{ [cancellation cancel]; }];
    _resumeScan = NO;
    if (!taskGeneration) return;
    NSString *taskID = _scanTask.identifier;
    _scanCancellation = cancellation;
    NSUInteger generation = ++_scanGeneration;
    _scanning = YES;
    _refreshingBackups = NO;
    // The scan's own busy state: not setBusy, which is for mutations.
    _busy = YES;
    _status = WQLocalizedNullable(@"Scan queued; previous results kept");
    _fraction = -1;
    [self.tableView reloadData];
    NSString *home = [NSHomeDirectory() stringByResolvingSymlinksInPath];
    dispatch_async(wq_scan_queue(), ^{
        if (cancellation.isCancelled) return;
        WQAppScanStep(@"finding app containers");
        WQAppScanWatch(cancellation, 0, 0);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_scanTask progress:WQLocalized(@"Finding apps…") generation:taskGeneration];
        });
        CFAbsoluteTime scanStarted = CFAbsoluteTimeGetCurrent();
        NSArray *containers = wq_enumerate(@"/private/var/mobile/Containers/Data/Application", 0, cancellation,
            ^(int64_t done, int64_t total, NSUInteger __unused f) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                    self->_status = WQLocalizedFormat(@"Finding apps… %lld%%", total ? (long long)(done * 100 / total) : 0);
                    [self->_scanTask progress:self->_status fraction:total ? (float)((double)done / (double)total) : 0 generation:taskGeneration];
                });
            });
        // Said before asking whether the names are loaded: that question
        // waits while another caller (the startup check, on a first launch)
        // is still reading the app database, which can take seconds, and
        // "Finding apps… 100%" stayed on screen meanwhile.
        if (!cancellation.isCancelled) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                self->_status = WQLocalized(@"Reading app names…");
                [self->_scanTask progress:self->_status generation:taskGeneration];
            });
        }
        if (!cancellation.isCancelled && !wq_display_names_loaded()) {
            WQAppScanStep(@"reading app names");
            CFAbsoluteTime namesStarted = CFAbsoluteTimeGetCurrent();
            wq_load_display_names();
            wq_log(@"app scan: app names %@ in %.1f s", wq_display_names_loaded() ? @"loaded" : @"not loaded",
                   CFAbsoluteTimeGetCurrent() - namesStarted);
        }
        if (containers) wq_log(@"app scan: %lu containers found in %.1f s; measuring", (unsigned long)containers.count,
                               CFAbsoluteTimeGetCurrent() - scanStarted);
        if (!containers && !cancellation.isCancelled) wq_log(@"app scan: container enumeration failed; see the preceding enumerate log");
        else if (containers && containers.count == 0) wq_log(@"app scan: enumeration returned no container paths; check the base path and inode bound");
        NSMutableArray<WQAppItem *> *apps = [NSMutableArray new];
        NSMutableArray<NSString *> *refused = [NSMutableArray new];
        NSUInteger i = 0, missingLabels = 0, limited = 0, sizeLimited = 0;
        NSUInteger installCounts[3] = {0}, installNotes = 0;
        NSMutableDictionary<NSString *, NSNumber *> *installReasons = [NSMutableDictionary new];
        NSMutableArray<WQAppItem *> *refusedBundles = [NSMutableArray new];
        for (NSString *c in containers) {
            if (cancellation.isCancelled) { WQAppScanStep(nil); return; }
            i++;
            if ([[c stringByResolvingSymlinksInPath] isEqualToString:home]) continue;  // ourselves
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                self->_status = WQLocalizedFormat(@"Measuring %lu/%lu…", (unsigned long)i, (unsigned long)containers.count);
                // The task's change notice reloads the list (scanTaskChanged): once per app, not twice.
                [self->_scanTask progress:self->_status fraction:(float)((double)i / (double)containers.count) generation:taskGeneration];
            });
            NSString *shortName = c.lastPathComponent;
            WQAppScanStep([NSString stringWithFormat:@"getting access to %@ (%lu/%lu)", shortName, (unsigned long)i, (unsigned long)containers.count]);
            BOOL granted = wq_grant(c);
            if (!granted) {
                [refused addObject:[NSString stringWithFormat:@"%@ (%@)", c.lastPathComponent,
                                    wq_bundle_id_for_container(c) ?: @"unknown app"]];
            }
            WQAppScanStep([NSString stringWithFormat:@"reading the identifier of %@", shortName]);
            NSString *bid = wq_container_label(c);
            if (!bid.length) {
                missingLabels++;
                if (missingLabels <= 3) wq_log(@"app scan: no container identifier for %@", c);
            }
            struct stat identity;
            BOOL validBundle = WQAppsSupportBundleIDValid(bid);
            BOOL hasIdentity = validBundle && wq_stat(c, &identity) && S_ISDIR(identity.st_mode);
            if (!granted || !validBundle || !hasIdentity) limited++;
            WQAppItem *app = [WQAppItem new];
            app.container = c;
            app.bundleID = bid;
            app.hasAccess = granted;
            app.hasIdentity = hasIdentity;
            app.containerDevice = hasIdentity ? identity.st_dev : 0;
            app.containerInode = hasIdentity ? identity.st_ino : 0;
            if (bid.length) (void)wq_app_icon(bid);   // warm the icon off the main thread
            app.name = bid.length ? (wq_display_name(bid) ?: bid)
                                  : WQLocalizedFormat(@"Unknown container (%@)", c.lastPathComponent);
            app.bytes = 0;
            app.sizeKnown = NO;
            unsigned long long appSize = 0;
            BOOL sizeKnown = NO;
            WQAppScanStep([NSString stringWithFormat:@"measuring %@ (%@)", shortName, bid ?: @"no identifier"]);
            if (granted && hasIdentity && !wq_dir_size_cancellable(c, taskID, cancellation, &appSize, &sizeKnown)) { WQAppScanStep(nil); return; }
            app.bytes = appSize;
            app.sizeKnown = sizeKnown;
            if (granted && hasIdentity && !sizeKnown) sizeLimited++;
            // Not read here: the result rows don't carry backups, and
            // refreshBackups reads them for the list once the scan is shown.
            app.backups = @[];
            NSString *why = nil;
            app.installState = bid.length ? wq_app_install_state(bid, &why) : WQInstallUnknown;
            installCounts[app.installState]++;
            NSString *reasonKind = [why componentsSeparatedByString:@":"].firstObject ?: @"no identifier";
            if ([reasonKind isEqualToString:@"refused"]) [refusedBundles addObject:app];
            installReasons[reasonKind] = @([installReasons[reasonKind] unsignedIntegerValue] + 1);
            // Every offloaded app (there are few, and they're the claim to check),
            // and a few of the unknown ones.
            if (app.installState == WQInstallOffloaded || (app.installState == WQInstallUnknown && installNotes < 6)) {
                if (app.installState == WQInstallUnknown) installNotes++;
                wq_log(@"install state: %@: %@", bid ?: c.lastPathComponent, why ?: @"no identifier");
            }
            [apps addObject:app];
        }
        WQAppScanStep(nil);
        if (cancellation.isCancelled) return;
        // Offloaded apps' placeholder bundles can be read while installed
        // apps' bundles refuse: once a placeholder was read on this device, a
        // refused bundle is an installed app.
        if (installCounts[WQInstallOffloaded] && refusedBundles.count) {
            for (WQAppItem *app in refusedBundles) app.installState = WQInstallInstalled;
            installCounts[WQInstallInstalled] += refusedBundles.count;
            installCounts[WQInstallUnknown] -= refusedBundles.count;
            wq_log(@"install state: %lu refused bundles counted as installed (offloaded placeholders are readable here)",
                   (unsigned long)refusedBundles.count);
        }
        wq_log(@"app scan: %lu apps measured in %.1f s", (unsigned long)apps.count, CFAbsoluteTimeGetCurrent() - scanStarted);
        wq_log(@"app scan: %lu installed, %lu offloaded, %lu unknown", (unsigned long)installCounts[WQInstallInstalled],
               (unsigned long)installCounts[WQInstallOffloaded], (unsigned long)installCounts[WQInstallUnknown]);
        NSMutableArray *reasonParts = [NSMutableArray new];
        for (NSString *kind in [installReasons keysSortedByValueUsingSelector:@selector(compare:)].reverseObjectEnumerator)
            [reasonParts addObject:[NSString stringWithFormat:@"%@ %@", installReasons[kind], kind]];
        if (reasonParts.count) wq_log(@"install state by reason: %@", [reasonParts componentsJoinedByString:@", "]);
        if (refused.count) wq_log(@"app scan: %lu containers refused access: %@", (unsigned long)refused.count,
                                  [refused componentsJoinedByString:@", "]);
        [apps sortUsingComparator:^NSComparisonResult(WQAppItem *a, WQAppItem *b) {
            return a.bytes > b.bytes ? NSOrderedAscending : (a.bytes < b.bytes ? NSOrderedDescending : NSOrderedSame);
        }];
        NSString *note = nil;
        if (!containers && !wq_app_group() && wq_worse_query_supported_os()) note = WQLocalized(@"WQ Files has no App Group, so it can't open other apps' folders. Re-sign it with a tool that keeps the App Group (see Signing in the README).");
        else if (!containers && !wq_worse_query_available())
            note = WQLocalized(@"Apps aren't listed: worse_query does not exist on this iOS version. See Log.");
        else if (!containers && wq_full_scan_was_declined()) note = WQLocalized(@"Apps aren't listed yet: this needs a scan of all files. Pull down to start it.");
        else if (!containers) note = WQLocalized(@"Container enumeration failed. See Log for the statfs/inode reason.");
        else if (!containers.count) note = WQLocalized(@"No app containers were found. Refresh, and check Log for the enumeration reason.");
        else if (limited || sizeLimited) note = WQLocalizedFormat(@"%lu containers · %lu with limited access, identity, size, or no identifier. See Log.", (unsigned long)apps.count, (unsigned long)(limited + sizeLimited));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_scanGeneration || cancellation.isCancelled) return;
            NSMutableDictionary *snapshot = [[self snapshotRows:apps note:note] mutableCopy];
            snapshot[@"complete"] = @(containers != nil);
            [self->_scanTask finish:snapshot generation:taskGeneration];
            [self offerPendingRestore];
        });
    });
}

- (void)excludedAppsChanged
{
    [self rebuildVisibleApps];
    [self.tableView reloadData];
}

- (NSArray<WQAppItem *> *)visibleApps
{
    return _visibleApps ?: @[];
}

- (void)rebuildVisibleApps
{
    NSArray<WQAppItem *> *shown = [_apps ?: @[] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(WQAppItem *a, NSDictionary *__unused b) {
        return !wq_app_excluded(a.bundleID);   // Settings → Excluded Apps
    }]];
    NSInteger filter = [NSUserDefaults.standardUserDefaults integerForKey:kWQAppsFilterPref];
    if (filter > 0) {
        shown = [shown filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(WQAppItem *a, NSDictionary *__unused b) {
            if (filter == 1) return wq_app_is_apple(a);
            if (filter == 2) return !wq_app_is_apple(a);
            if (filter == 4) return a.installState == WQInstallInstalled;
            if (filter == 5) return a.installState == WQInstallOffloaded;
            return wq_has_usable_backup(a.backups);
        }]];
    }
    if (_query.length) {
        shown = [shown filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(WQAppItem *a, NSDictionary *__unused b) {
            return [a.name localizedCaseInsensitiveContainsString:self->_query] ||
                   [a.bundleID localizedCaseInsensitiveContainsString:self->_query];
        }]];
    }
    BOOL byName = [NSUserDefaults.standardUserDefaults boolForKey:kWQAppsSortByNamePref];
    _visibleApps = [shown sortedArrayUsingComparator:^NSComparisonResult(WQAppItem *a, WQAppItem *b) {
        NSComparisonResult names = [(a.name ?: @"") localizedStandardCompare:(b.name ?: @"")];
        if (byName || a.bytes == b.bytes) return names;
        return a.bytes > b.bytes ? NSOrderedAscending : NSOrderedDescending;
    }];
    // Alphabet sidebar when sorted by name.
    NSMutableArray *titles = [NSMutableArray new];
    NSMutableDictionary *rows = [NSMutableDictionary new];
    if (byName && _visibleApps.count >= 25) {
        [_visibleApps enumerateObjectsUsingBlock:^(WQAppItem *app, NSUInteger row, BOOL *__unused stop) {
            NSString *letter = wq_apps_index_letter(app.name);
            if (!rows[letter]) { rows[letter] = @(row); [titles addObject:letter]; }
        }];
    }
    _indexTitles = titles.count > 1 ? titles : nil;
    _indexRows = rows;
}

- (NSArray<NSString *> *)sectionIndexTitlesForTableView:(UITableView *)tableView
{
    return (_busy && !_apps.count) ? nil : _indexTitles;
}

- (NSInteger)tableView:(UITableView *)tableView sectionForSectionIndexTitle:(NSString *)title atIndex:(NSInteger)index
{
    NSNumber *row = _indexRows[title];
    if (row && row.unsignedIntegerValue < self.visibleApps.count)
        [tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:row.integerValue inSection:0]
                         atScrollPosition:UITableViewScrollPositionTop animated:NO];
    return -1;   // already scrolled to the row; the list has one section
}

- (UIBarButtonItem *)sortButton
{
    __weak typeof(self) weakSelf = self;
    UIDeferredMenuElement *items = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        BOOL byName = [NSUserDefaults.standardUserDefaults boolForKey:kWQAppsSortByNamePref];
        UIAction *size = [UIAction actionWithTitle:WQLocalizedNullable(@"Size") image:nil identifier:nil handler:^(UIAction *__unused a) {
            [NSUserDefaults.standardUserDefaults setBool:NO forKey:kWQAppsSortByNamePref];
            [weakSelf resortApps];
        }];
        UIAction *name = [UIAction actionWithTitle:WQLocalizedNullable(@"Name") image:nil identifier:nil handler:^(UIAction *__unused a) {
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:kWQAppsSortByNamePref];
            [weakSelf resortApps];
        }];
        size.state = byName ? UIMenuElementStateOff : UIMenuElementStateOn;
        name.state = byName ? UIMenuElementStateOn : UIMenuElementStateOff;
        size.subtitle = WQLocalized(@"Largest first");
        name.subtitle = WQLocalized(@"A–Z");
        UIMenu *sort = [UIMenu menuWithTitle:WQLocalizedNullable(@"Sort By") image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[size, name]];
        NSInteger current = [NSUserDefaults.standardUserDefaults integerForKey:kWQAppsFilterPref];
        NSArray *titles = @[WQLocalized(@"All Apps"), WQLocalized(@"Apple Apps"), WQLocalized(@"Other Apps"), WQLocalized(@"Backed Up"),
                            WQLocalized(@"Installed"), WQLocalized(@"Offloaded")];
        // Installed/Offloaded only where bundles could be checked (not on iOS 26).
        WQAppsViewController *strongSelf = weakSelf;
        // Only offer Installed/Offloaded when nearly every app's state is
        // known; otherwise those filters would quietly hide the unknown ones.
        NSArray<WQAppItem *> *all = strongSelf ? strongSelf->_apps : @[];
        NSUInteger unknown = 0;
        for (WQAppItem *app in all) if (app.installState == WQInstallUnknown) unknown++;
        BOOL installKnown = all.count > 0 && unknown * 10 <= all.count;
        NSMutableArray *filters = [NSMutableArray new];
        for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
            if (i >= 4 && !installKnown && i != current) continue;
            UIAction *f = [UIAction actionWithTitle:WQLocalizedNullable(titles[(NSUInteger)i]) image:nil identifier:nil handler:^(UIAction *__unused a) {
                [NSUserDefaults.standardUserDefaults setInteger:i forKey:kWQAppsFilterPref];
                [weakSelf resortApps];
            }];
            f.state = i == current ? UIMenuElementStateOn : UIMenuElementStateOff;
            [filters addObject:f];
        }
        UIMenu *show = [UIMenu menuWithTitle:WQLocalizedNullable(@"Show") image:nil identifier:nil options:UIMenuOptionsDisplayInline children:filters];
        completion(@[sort, show]);
    }];
    return [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"line.3.horizontal.decrease.circle"]
                                             menu:[UIMenu menuWithChildren:@[items]]];
}

- (void)resortApps
{
    [self rebuildVisibleApps];
    [self.tableView reloadData];
    [self.tableView reloadSectionIndexTitles];
}

// Long-press: copy the bundle ID or container path, open the data folder.
- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point
{
    if (_busy || (NSUInteger)indexPath.row >= self.visibleApps.count) return nil;
    WQAppItem *app = self.visibleApps[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *__unused suggested) {
        NSMutableArray *actions = [NSMutableArray new];
        if (app.bundleID.length) {
            [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Copy Bundle ID") image:[UIImage systemImageNamed:@"tag"] identifier:nil
                                                  handler:^(UIAction *__unused a) { UIPasteboard.generalPasteboard.string = app.bundleID; }]];
        }
        [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Copy Container Path") image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil
                                              handler:^(UIAction *__unused a) { UIPasteboard.generalPasteboard.string = app.container; }]];
        if (app.hasAccess) {
            [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Open Data Folder") image:[UIImage systemImageNamed:@"folder"] identifier:nil
                                                  handler:^(UIAction *__unused a) {
                [weakSelf.navigationController pushViewController:[[WQDirViewController alloc] initWithPath:app.container title:app.name]
                                                         animated:YES];
            }]];
            if (wq_windows_available())
                [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Open in New Window") image:[UIImage systemImageNamed:@"plus.square.on.square"]
                                                  identifier:nil handler:^(UIAction *__unused a) { wq_open_in_new_window(weakSelf, app.container, app.name, NO); }]];
        }
        if (app.bundleID.length) {
            UIAction *exclude = [UIAction actionWithTitle:WQLocalizedNullable(@"Exclude") image:[UIImage systemImageNamed:@"eye.slash"] identifier:nil
                                                  handler:^(UIAction *__unused a) { wq_set_app_excluded(app.bundleID, app.name, YES); }];
            exclude.subtitle = WQLocalized(@"Hide in Apps and the Cache Cleaner");
            [actions addObject:exclude];
        }
        if (app.container.length) {
            // The app's data folder as a favorite, without opening it first.
            NSString *favoritePath = WQCanonicalVarPath(app.container);
            BOOL saved = wq_is_favorite(favoritePath);
            [actions addObject:[UIAction actionWithTitle:WQLocalized(saved ? @"Remove from Favorites" : @"Add to Favorites")
                                                   image:[UIImage systemImageNamed:saved ? @"star.slash" : @"star"] identifier:nil
                                                 handler:^(UIAction *__unused a) {
                wq_set_favorite(favoritePath, app.name ?: app.bundleID, NO, !saved);
            }]];
        }
        if (app.bundleID.length && !app.isGroup) {
            [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Choose Icon…") image:[UIImage systemImageNamed:@"photo.badge.plus"] identifier:nil
                                                  handler:^(UIAction *__unused a) {
                WQIconPickerViewController *picker = [[WQIconPickerViewController alloc] initWithBundleID:app.bundleID name:app.name ?: app.bundleID];
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
                [weakSelf presentViewController:nav animated:YES completion:nil];
            }]];
            if (wq_has_chosen_icon(app.bundleID)) {
                [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Reset Icon") image:[UIImage systemImageNamed:@"arrow.uturn.backward"] identifier:nil
                                                      handler:^(UIAction *__unused a) {
                    wq_set_chosen_icon(app.bundleID, nil, ^(BOOL saved) {
                        if (!saved && weakSelf) wq_alert(weakSelf, @"Save failed", nil);
                    });
                }]];
            }
        }
        // Only where bundle containers open (see the startup check).
        NSString *bundlePath = app.bundleID.length && wq_app_bundles_reachable() && wq_display_names_loaded()
            ? wq_bundle_path_for_id(app.bundleID) : nil;
        if (bundlePath.length) {
            [actions addObject:[UIAction actionWithTitle:WQLocalizedNullable(@"Open App Bundle") image:[UIImage systemImageNamed:@"app.badge"] identifier:nil
                                                  handler:^(UIAction *__unused a) {
                [weakSelf.navigationController pushViewController:[[WQDirViewController alloc] initWithPath:bundlePath title:app.name]
                                                         animated:YES];
            }]];
        }
        return [UIMenu menuWithChildren:actions];
    }];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController
{
    _query = [searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    [self rebuildVisibleApps];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (_busy && !_apps.count) ? 1 : (NSInteger)self.visibleApps.count;
}

// Always our own header view: iOS 27 draws the plain-style title header as an
// empty band (no text), which left a blank gap above the list.
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section
{
    WQProgressHeaderView *header = [tableView dequeueReusableHeaderFooterViewWithIdentifier:@"progress"]
        ?: [[WQProgressHeaderView alloc] initWithReuseIdentifier:@"progress"];
    [header setText:[self headerText] fraction:_status ? _fraction : -1];
    return header;
}

- (NSString *)headerText
{
    NSString *text = [self countsText];
    return _listNote.length ? [NSString stringWithFormat:@"%@\n%@", text, _listNote] : text;
}

- (NSString *)countsText
{
    if (_status) return _status;
    unsigned long long total = 0;
    for (WQAppItem *a in _apps) total += a.bytes;
    if (_query.length || [NSUserDefaults.standardUserDefaults integerForKey:kWQAppsFilterPref] > 0 || self.visibleApps.count < _apps.count)
        return WQLocalizedFormat(@"%lu of %lu apps", (unsigned long)self.visibleApps.count, (unsigned long)_apps.count);
    return WQLocalizedFormat(@"%lu apps · %@ of app data", (unsigned long)_apps.count, wq_size_text(total));
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return WQLocalized(@"Tap an app to back up, restore or clear its Documents and Library. Close the app first (swipe it away in the app switcher); operations are not snapshot-consistent while it runs. Backups are stored in WQFiles/AppBackups and are visible in the Files app. tmp is cleared when requested but is not backed up or restored.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"app"];
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    if (_busy && !_apps.count) {
        c.text = WQLocalizedNullable(@"Scanning…");
        cell.contentConfiguration = c;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    WQAppItem *app = self.visibleApps[(NSUInteger)indexPath.row];
    c.text = app.name;
    NSString *identifier = app.bundleID.length ? app.bundleID : app.container.lastPathComponent;
    BOOL hasBackup = wq_has_usable_backup(app.backups);
    if (!app.hasAccess) {
        c.secondaryText = WQLocalizedFormat(@"Access unavailable · %@", identifier);
    } else if (!app.bundleID.length) {
        c.secondaryText = WQLocalizedFormat(@"%@ · %@ · no identifier", wq_size_text(app.bytes), identifier);
    } else if (!app.hasIdentity) {
        c.secondaryText = WQLocalizedFormat(@"%@ · %@ · container identity unavailable", wq_size_text(app.bytes), app.bundleID);
    } else if (!app.sizeKnown) {
        c.secondaryText = WQLocalizedFormat(@"size unavailable · %@%@", app.bundleID, hasBackup ? WQLocalized(@" · backed up") : @"");
    } else {
        c.secondaryText = WQLocalizedFormat(@"%@ · %@%@", wq_size_text(app.bytes), app.bundleID, hasBackup ? WQLocalized(@" · backed up") : @"");
    }
    if (app.installState == WQInstallOffloaded) c.secondaryText = [c.secondaryText stringByAppendingString:WQLocalized(@" · offloaded")];
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    c.image = wq_app_icon(app.bundleID) ?: [UIImage systemImageNamed:@"app.dashed"];
    c.imageProperties.maximumSize = CGSizeMake(36, 36);
    cell.contentConfiguration = c;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

// An app's menu points at where its row was when tapped, not at the row
// itself: a running scan redraws and re-sorts the list for every app it
// measures, and a menu anchored to the row's cell jumped with each redraw
// (#114).
- (void)anchorAppSheet:(UIAlertController *)sheet atRow:(NSIndexPath *)indexPath
{
    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (!popover) return;
    UITableView *table = self.tableView;
    CGRect rect = indexPath.row < [table numberOfRowsInSection:indexPath.section] ? [table rectForRowAtIndexPath:indexPath] : CGRectNull;
    if (CGRectIsNull(rect) || CGRectIsEmpty(rect)) {
        popover.sourceView = self.view;
        popover.sourceRect = self.view.bounds;
        return;
    }
    popover.sourceView = table;
    popover.sourceRect = rect;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    // While only a scan runs, a tap still opens the app (#109), with what is
    // safe meanwhile; during a backup, restore or clear it waits.
    BOOL scanOnly = _scanning && !_mutating;
    if ((_busy && !scanOnly) || !self.visibleApps.count) return;
    // With the search keyboard up, the app's menu (a popover on the row) was
    // laid out around the keyboard and broke when it went away. Put the
    // keyboard away first and open the menu once it's gone.
    UISearchBar *searchBar = self.navigationItem.searchController.searchBar;
    if (searchBar.isFirstResponder) {
        WQAppItem *tapped = self.visibleApps[(NSUInteger)indexPath.row];
        [searchBar resignFirstResponder];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            // An active search counts as presented; anything else means
            // something opened meanwhile.
            UIViewController *presented = strongSelf.presentedViewController;
            if (presented && presented != strongSelf.navigationItem.searchController) return;
            NSUInteger row = [strongSelf.visibleApps indexOfObjectIdenticalTo:tapped];
            if (row == NSNotFound) return;
            NSIndexPath *again = [NSIndexPath indexPathForRow:(NSInteger)row inSection:indexPath.section];
            [strongSelf.tableView scrollToRowAtIndexPath:again atScrollPosition:UITableViewScrollPositionNone animated:NO];
            [strongSelf tableView:strongSelf.tableView didSelectRowAtIndexPath:again];
        });
        return;
    }
    WQAppItem *app = self.visibleApps[(NSUInteger)indexPath.row];
    if (!app.hasAccess || !app.bundleID.length || !app.hasIdentity) {
        NSString *why = app.hasAccess && app.bundleID.length && !app.hasIdentity
            ? WQLocalized(@"The container identity is unavailable or changed. Backup, restore and clear are disabled for this entry.")
            : app.hasAccess
            ? WQLocalized(@"The container identifier is unavailable. Backup, restore and clear are disabled for this entry.")
            : WQLocalized(@"Sandbox access is unavailable. Check the App Group and see Log; only the container path can be copied.");
        UIAlertController *sheet = wq_alert_controller(WQVerbatim(app.name), WQVerbatim([NSString stringWithFormat:@"%@\n\n%@", app.container, why]), UIAlertControllerStyleActionSheet);
        if (app.hasAccess) {
            [sheet addAction:wq_alert_action(@"Open Data Folder", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                [self.navigationController pushViewController:[[WQDirViewController alloc] initWithPath:app.container title:app.name] animated:YES];
            })];
        }
        [sheet addAction:wq_alert_action(@"Copy Container Path", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            UIPasteboard.generalPasteboard.string = app.container;
        })];
        [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
        [self anchorAppSheet:sheet atRow:indexPath];
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }
    if (_busy) {
        // Backing up, restoring and clearing mark this screen busy, which a
        // running scan would undo when it ends: they wait for the scan.
        UIAlertController *sheet = wq_alert_controller(WQVerbatim(app.name), WQVerbatim([NSString stringWithFormat:@"%@\n\n%@", app.bundleID,
                     WQLocalized(@"Back up, restore and clear are available when the scan is done.")]), UIAlertControllerStyleActionSheet);
        [sheet addAction:wq_alert_action(@"Open Data Folder", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self.navigationController pushViewController:[[WQDirViewController alloc] initWithPath:app.container title:app.name] animated:YES];
        })];
        [sheet addAction:wq_alert_action(@"Copy Bundle ID", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            UIPasteboard.generalPasteboard.string = app.bundleID;
        })];
        [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
        [self anchorAppSheet:sheet atRow:indexPath];
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }
    UIAlertController *sheet = wq_alert_controller(WQVerbatim(app.name), WQVerbatim([NSString stringWithFormat:@"%@\n%@", app.bundleID,
                 app.sizeKnown ? WQLocalizedFormat(@"%@ of data", wq_size_text(app.bytes)) : WQLocalized(@"size unavailable")]), UIAlertControllerStyleActionSheet);
    [sheet addAction:wq_alert_action(@"Back Up Data", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self backUp:app then:nil];
    })];
    [sheet addAction:wq_alert_action(@"Import as Backup…", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self pickImportFor:app from:[tableView cellForRowAtIndexPath:indexPath]];
    })];
    NSUInteger groupCount = wq_group_ids_for_app(app.bundleID).count;
    if (groupCount) {
        [sheet addAction:wq_alert_action(WQVerbatim(WQLocalizedFormat(@"App Groups… (%lu)", (unsigned long)groupCount)), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self showGroupsFor:app from:[tableView cellForRowAtIndexPath:indexPath] ?: self.view];
        })];
    }
    NSArray *backups = app.backups;
    NSString *latest = backups.firstObject[@"path"];
    if (latest) {
        NSString *title = backups.count == 1 ? WQLocalizedFormat(@"Restore Backup (%@)", wq_backup_label(backups.firstObject))
                                             : WQLocalizedFormat(@"Restore a Backup… (%lu)", (unsigned long)backups.count);
        [sheet addAction:wq_alert_action(title, UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self pickBackupToRestore:app from:[tableView cellForRowAtIndexPath:indexPath]];
        })];
        [sheet addAction:wq_alert_action([self shareBackupTitle:app], UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self pickBackupToShare:app from:[tableView cellForRowAtIndexPath:indexPath]];
        })];
    }
    if (wq_deleting_allowed()) {
        [sheet addAction:wq_alert_action(@"Clear Data…", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
            [self confirmClear:app];
        })];
    }
    [sheet addAction:wq_alert_action(@"Open Data Folder", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self.navigationController pushViewController:[[WQDirViewController alloc] initWithPath:app.container title:app.name] animated:YES];
    })];
    [sheet addAction:wq_alert_action(@"Copy Bundle ID", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        UIPasteboard.generalPasteboard.string = app.bundleID;
    })];
    [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [self anchorAppSheet:sheet atRow:indexPath];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)finish:(NSString *)title message:(NSString *)message
{
    [self finish:title message:message dataChanged:YES];
}

// `dataChanged`: the app's own data may be different now (a restore, a
// clear), so every size is measured again. A backup, an import or an action
// that was refused changes only the list of backups: reading that again is
// enough, and measuring every container after each of them was not.
- (void)finish:(NSString *)title message:(NSString *)message dataChanged:(BOOL)dataChanged
{
    [self setBusy:NO status:nil];
    // finish: callers already localize their title and message. Kept: the
    // outcome of a restore, backup or clear must not be lost because the app
    // was in the background or another message was up when it finished.
    wq_alert_kept(self, WQVerbatim(title), WQVerbatim(message));
    if (dataChanged) [self scan];
    else [self refreshBackups];
}

// Import as Backup: a folder or ZIP with Documents and/or Library (from the
// Files app, another device's shared backup or another tool, such as an Apps
// Manager .adbk) becomes a normal, verified backup of this app, ready to restore.
- (void)pickImportFor:(WQAppItem *)app from:(UIView *)source
{
    // Files and folders are asked for separately: one picker for both left
    // nothing selectable on some devices (issue #72).
    UIAlertController *ask = wq_alert_controller(@"Import as Backup…",
        app.isGroup ? @"Choose an App Group backup shared from WQ Files: its ZIP file, or the unpacked folder."
                    : @"Choose a ZIP or Apps Manager .adbk file, or a folder that holds Documents or Library.",
        UIAlertControllerStyleActionSheet);
    [ask addAction:wq_alert_action(@"File", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self presentImportPickerFor:app folder:NO];
    })];
    [ask addAction:wq_alert_action(@"Folder", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self presentImportPickerFor:app folder:YES];
    })];
    [ask addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    ask.popoverPresentationController.sourceView = source ?: self.view;
    ask.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
    [self presentViewController:ask animated:YES completion:nil];
}

- (void)presentImportPickerFor:(WQAppItem *)app folder:(BOOL)folder
{
    _importApp = app;
    UIDocumentPickerViewController *picker;
    if (folder) {
        // A folder can't be handed over as a copy; it is read in place.
        wq_log(@"import backup %@: asking for a folder", app.bundleID);
        if (!wq_present_folder_picker(self, self, NO)) _importApp = nil;
        return;
    } else {
        // Info.plist imports .adbk as a ZIP. Any other file can be chosen
        // too, so a file iOS gives another type on this device isn't locked
        // out; one that is no ZIP is refused by the import.
        NSMutableArray<UTType *> *types = [NSMutableArray arrayWithObject:UTTypeZIP];
        UTType *adbk = [UTType typeWithFilenameExtension:@"adbk"];
        if (adbk && ![types containsObject:adbk]) [types addObject:adbk];
        [types addObject:UTTypeData];
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    }
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    wq_log(@"import backup %@: asking for a %@", app.bundleID, folder ? @"folder" : @"file");
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    WQAppItem *app = _importApp;
    _importApp = nil;
    wq_log(@"import backup %@: the picker returned %@", app.bundleID ?: @"(no app)", urls.firstObject.lastPathComponent ?: @"nothing");
    if (app && urls.firstObject) [self importBackupFrom:urls.firstObject for:app confirmedDeclarations:nil];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller
{
    wq_log(@"import backup %@: the picker was cancelled", _importApp.bundleID ?: @"(no app)");
    _importApp = nil;
}

// A picked file arrives as a copy in the temporary folder, and a backup ZIP
// can be large: the copy goes as soon as the import is settled. A folder is
// read in place and never touched.
static void wq_import_discard_copy(NSURL *url)
{
    NSString *tmp = NSTemporaryDirectory().stringByStandardizingPath;
    NSString *path = url.path.stringByStandardizingPath;
    if (!tmp.length || ![path hasPrefix:[tmp stringByAppendingString:@"/"]]) return;
    BOOL isDir = NO;
    if ([NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && !isDir)
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
}

// `confirmed`: the declared bundle IDs the user already agreed to import
// anyway; the import asks again if the data now declares anything else.
- (void)importBackupFrom:(NSURL *)url for:(WQAppItem *)app confirmedDeclarations:(NSArray<NSString *> *)confirmed
{
    [self setBusy:YES status:WQLocalizedFormat(@"Importing a backup of %@…", app.name)];
    NSString *bundleID = app.bundleID;
    BOOL group = app.isGroup;
    dispatch_async(wq_io(), ^{
        BOOL scoped = [url startAccessingSecurityScopedResource];
        __block NSString *error = nil, *dest = nil;
        __block NSArray<NSString *> *declared = @[];
        __block NSArray *ignored = @[], *adbkGroups = @[];
        __block BOOL adbkKeychain = NO;
        __block NSUInteger skippedLinks = 0;
        NSString *work = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [@"wq-import-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSError *coordinationError = nil;
        // Coordinated, so a folder in iCloud Drive is downloaded first.
        [[NSFileCoordinator new] coordinateReadingItemAtURL:url options:NSFileCoordinatorReadingWithoutChanges
                                                      error:&coordinationError byAccessor:^(NSURL *readURL) {
            NSString *source = readURL.path;
            BOOL isDir = NO;
            [fm fileExistsAtPath:source isDirectory:&isDir];
            if (!isDir) {
                // A ZIP: unpack it locally first, with the usual safety checks.
                struct statfs fs;
                unsigned long long available = statfs(NSTemporaryDirectory().fileSystemRepresentation, &fs) == 0
                    ? (unsigned long long)fs.f_bavail * fs.f_bsize : 0;
                unsigned long long reserve = 256ull * 1024 * 1024;
                unsigned long long limit = available > reserve ? (available - reserve) / 2 : 0;
                [fm createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:nil];
                NSUInteger files = 0, skipped = 0;
                if (!wq_zip_extract(source, work, wq_archive_posix_io(), limit, nil, nil, &files, &skipped, &error)) {
                    error = WQLocalizedFormat(@"The ZIP couldn't be unpacked: %@", error ?: WQLocalized(@"unknown error"));
                    return;
                }
                skippedLinks = skipped;
                source = work;
            }
            // An App Group backup keeps the group's files in its Group folder.
            NSString *root = group ? WQAppsSupportGroupImportRoot(source, &error) : WQAppsSupportImportRoot(source, &error);
            if (!root) return;
            // Every identity declaration counts: a manifest naming this app
            // must not hide container metadata naming another one.
            NSString *invalid = nil;
            declared = WQAppsSupportImportDeclaredBundlesIn(source, root, &invalid);
            if (invalid) {
                error = WQLocalizedFormat(@"The data names an invalid app identifier (%@).", invalid);
                return;
            }
            BOOL foreign = declared.count > 1 || (declared.count == 1 && ![declared.firstObject isEqualToString:bundleID]);
            if (foreign && ![[NSSet setWithArray:confirmed ?: @[]] isEqualToSet:[NSSet setWithArray:declared]]) return;   // ask first
            if (!group) ignored = WQAppsSupportImportIgnored(root);
            NSString *adbkDir = group ? nil : WQAppsSupportADBKDir(source, root);
            if (adbkDir) {
                adbkGroups = WQAppsSupportADBKGroups(adbkDir);
                adbkKeychain = WQAppsSupportADBKHasKeychain(adbkDir);
            }
            NSDictionary *extra = foreign ? @{ @"ImportDeclaredBundleIDs": declared } : nil;
            dest = wq_make_backup_from(bundleID, group ? [root stringByAppendingPathComponent:kWQGroupBackupPart] : root,
                                       kBackupReasonImported, extra, nil, &error);
        }];
        if (coordinationError && !error && !dest) error = coordinationError.localizedDescription;
        if (scoped) [url stopAccessingSecurityScopedResource];
        [fm removeItemAtPath:work error:nil];
        if (dest || error || !declared.count) wq_import_discard_copy(url);   // otherwise the question below decides
        wq_log(@"import backup %@ from %@ (declares %@): %@%@", bundleID, url.lastPathComponent,
               declared.count ? [declared componentsJoinedByString:@", "] : @"nothing",
               dest ? dest.lastPathComponent : (error ?: @"needs confirmation"),
               ignored.count ? [NSString stringWithFormat:@" (left out: %@)", [ignored componentsJoinedByString:@", "]] : @"");
        if (dest && skippedLinks)
            wq_log(@"import backup %@: %lu symbolic links in the ZIP were left out", bundleID, (unsigned long)skippedLinks);
        // An import may hold one part only; restoring it leaves the other alone.
        NSMutableArray<NSString *> *absent = [NSMutableArray new];
        for (NSString *part in kAppBackupParts())
            if (dest && !group && ![fm fileExistsAtPath:[dest stringByAppendingPathComponent:part]]) [absent addObject:part];
        if (adbkGroups.count || adbkKeychain)
            wq_log(@"import backup %@: Apps Manager backup; App Groups not imported: %@; keychain items: %@", bundleID,
                   adbkGroups.count ? [adbkGroups componentsJoinedByString:@", "] : @"none", adbkKeychain ? @"not imported" : @"none");
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO status:nil];
            if (!dest && !error && declared.count) {
                NSString *names = [declared componentsJoinedByString:@", "];
                NSString *text = declared.count == 1
                    ? WQLocalizedFormat(@"This data says it belongs to %@, not %@ (%@). Importing it as a backup of %@ and restoring it can break the app.",
                                        names, app.name, bundleID, app.name)
                    : WQLocalizedFormat(@"This data names more than one app (%@). Importing it as a backup of %@ (%@) and restoring it can break the app.",
                                        names, app.name, bundleID);
                UIAlertController *ask = wq_alert_controller(@"Different app?", text, UIAlertControllerStyleAlert);
                [ask addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) {
                    dispatch_async(wq_io(), ^{ wq_import_discard_copy(url); });
                })];
                [ask addAction:wq_alert_action(@"Import Anyway", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
                    [self importBackupFrom:url for:app confirmedDeclarations:declared];
                })];
                [self presentViewController:ask animated:YES completion:nil];
                return;
            }
            if (!dest) {
                wq_alert(self, @"Not imported", WQVerbatim(WQLocalizedFormat(@"%@ Nothing was changed.", error ?: WQLocalized(@"The import failed."))));
                return;
            }
            NSMutableString *notes = [NSMutableString new];
            if (ignored.count)
                [notes appendString:WQLocalizedFormat(@"\n\nLeft out (only Documents and Library are backed up): %@.",
                                                      [ignored componentsJoinedByString:@", "])];
            if (adbkGroups.count)
                [notes appendString:WQLocalizedFormat(@"\n\nThe Apps Manager backup also holds App Group data (%@). It isn't imported: a backup holds the app's own data folder only.",
                                                      [adbkGroups componentsJoinedByString:@", "])];
            if (adbkKeychain)
                [notes appendString:WQLocalized(@"\n\nIts keychain items are encrypted by Apps Manager and can't be imported.")];
            if (skippedLinks)
                [notes appendString:WQLocalizedFormat(@"\n\nSymbolic links in the ZIP that were left out: %lu.", (unsigned long)skippedLinks)];
            if (absent.count == 1)
                [notes appendString:WQLocalizedFormat(@"\n\nThis data holds no %@ folder. Restoring it leaves the app's %@ as it is.",
                                                      absent.firstObject, absent.firstObject)];
            NSString *message = WQLocalizedFormat(@"Saved as backup %@ of %@. It's verified like any other backup and can be restored from Apps.%@",
                dest.lastPathComponent, app.name, notes);
            UIAlertController *done = wq_alert_controller(@"Imported", message, UIAlertControllerStyleAlert);
            // Only the backups changed: they are read again, nothing is measured.
            [done addAction:wq_alert_action(@"Done", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) {
                [self refreshBackups];
            })];
            [done addAction:wq_alert_action(@"Restore Now…", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                self->_restoreBundleID = bundleID;   // offered once the backups are read again
                [self refreshBackups];
            })];
            [self presentViewController:done animated:YES completion:nil];
        });
    });
}

- (void)backUp:(WQAppItem *)app then:(void (^)(BOOL ok))next
{
    [self setBusy:YES status:WQLocalizedFormat(@"Backing up %@…", app.name)];
    dispatch_async(wq_io(), ^{
        NSString *error = nil;
        NSString *dest = wq_make_app_backup(app.bundleID, app.container, app.containerDevice,
                                             app.containerInode, nil, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (next) { next(dest != nil); return; }
            [self finish:dest ? WQLocalized(@"Backed up") : WQLocalized(@"Backup failed")
                 message:dest ? WQLocalizedFormat(@"Saved to AppBackups/%@/%@", app.bundleID, dest.lastPathComponent)
                              : WQLocalizedFormat(@"Nothing was saved: %@", error ?: @"see Log")
             dataChanged:NO];
        });
    });
}

- (void)clear:(WQAppItem *)app
{
    // Checked again here: "Back Up, Then Clear" can run long, and Allow
    // Deleting may have been turned off meanwhile (review DR-21).
    if (!wq_deleting_allowed()) {
        [self finish:WQLocalized(@"Not cleared") message:WQLocalized(@"Allow Deleting was turned off, so nothing was deleted.") dataChanged:NO];
        return;
    }
    [self setBusy:YES status:WQLocalizedFormat(@"Clearing %@…", app.name)];
    dispatch_async(wq_io(), ^{
        // Read again where the deleting happens: this block can wait behind
        // other work on the queue, and the switch may be turned off meanwhile.
        if (!wq_deleting_allowed()) {
            wq_log(@"clear data: %@ not started; Allow Deleting was turned off", app.bundleID);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self finish:WQLocalized(@"Not cleared") message:WQLocalized(@"Allow Deleting was turned off, so nothing was deleted.") dataChanged:NO];
            });
            return;
        }
        unsigned long long freed = 0;
        NSString *error = nil;
        BOOL ok = wq_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error);
        for (NSString *part in kAppDataParts()) {
            if (!ok) break;
            // And before each part: turned off now, the parts not reached
            // stay, and the result says it was only partly cleared.
            if (!wq_deleting_allowed()) {
                wq_log(@"clear data: %@ stopped before %@; Allow Deleting was turned off", app.bundleID, part);
                ok = NO;
                break;
            }
            if (!wq_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error) ||
                !wq_purge_and_verify([app.container stringByAppendingPathComponent:part], &freed, &error)) ok = NO;
        }
        if (ok && !wq_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error)) ok = NO;
        wq_log(@"clear data: %@ freed %llu ok=%d", app.bundleID, freed, ok);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finish:ok ? WQLocalized(@"Data cleared") : WQLocalized(@"Partly cleared")
                 message:WQLocalizedFormat(@"Freed about %@.%@ Open %@ to start fresh.", wq_size_text(freed),
                          ok ? @"" : WQLocalizedFormat(@" %@. Keep the app closed and try again.", error ?: WQLocalized(@"Some items could not be removed (see Log)")), app.name)];
        });
    });
}

- (void)confirmClear:(WQAppItem *)app
{
    if (wq_refuse_if_deleting_off(self)) return;
    UIAlertController *alert = wq_alert_controller(WQVerbatim(WQLocalizedFormat(@"Clear %@?", app.name)),
        @"Deletes everything in the app's Documents, Library and tmp, like a fresh install. "
                "The optional backup covers Documents and Library only; tmp is discarded and cannot be restored. "
                "Logins, settings and offline content are lost. Close the app first.", UIAlertControllerStyleAlert);
    [alert addAction:wq_alert_action(@"Back Up, Then Clear", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self backUp:app then:^(BOOL ok) {
            if (ok) [self clear:app];
            else [self finish:WQLocalized(@"Not cleared") message:WQLocalized(@"The backup did not complete, so nothing was deleted.") dataChanged:NO];
        }];
    })];
    [alert addAction:wq_alert_action(@"Clear Without Backup", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self clear:app];
    })];
    [alert addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - App Group backups

// The installed apps whose identifiers tie them to `groupID` (they may all
// use it), for the restore warning.
- (NSString *)appsUsingGroup:(NSString *)groupID
{
    NSMutableArray<NSString *> *names = [NSMutableArray new];
    for (WQAppItem *app in _apps)
        if (app.bundleID.length && WQAppsSupportGroupRelation(groupID, app.bundleID) > 0) [names addObject:app.name ?: app.bundleID];
    [names sortUsingSelector:@selector(localizedStandardCompare:)];
    return [names componentsJoinedByString:@", "];
}

- (void)showGroupsFor:(WQAppItem *)app from:(UIView *)source
{
    NSArray<NSString *> *groupIDs = wq_group_ids_for_app(app.bundleID);
    [self setBusy:YES status:WQLocalized(@"Looking at App Groups…")];
    // Stop ends the measuring of a large group: it is listed without its size.
    WQScanCancellation *stop = [self showStop];
    dispatch_async(wq_io(), ^{
        NSArray<WQAppItem *> *groups = wq_group_items(groupIDs, stop);
        wq_log(@"app groups for %@: %lu named, %lu found", app.bundleID, (unsigned long)groupIDs.count, (unsigned long)groups.count);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO status:nil];
            if (!groups.count) {
                wq_alert(self, @"No App Groups", WQVerbatim(WQLocalizedFormat(@"WQ Files found no App Group folder for %@ that it can open.", app.name)));
                return;
            }
            UIAlertController *sheet = wq_alert_controller(WQVerbatim(WQLocalizedFormat(@"App Groups of %@", app.name)),
                @"iOS doesn't say which app a group belongs to: these are the groups whose names match this app. Other apps from the same developer can share them.",
                UIAlertControllerStyleActionSheet);
            for (WQAppItem *group in groups) {
                NSString *title = group.sizeKnown ? [NSString stringWithFormat:@"%@ (%@)", group.bundleID, wq_size_text(group.bytes)] : group.bundleID;
                [sheet addAction:wq_alert_action(WQVerbatim(title), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                    [self showGroup:group from:source];
                })];
            }
            if (groups.count > 1) {
                [sheet addAction:wq_alert_action(WQVerbatim(WQLocalizedFormat(@"Back Up All (%lu)", (unsigned long)groups.count)), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                    [self backUpGroups:groups];
                })];
            }
            [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
            sheet.popoverPresentationController.sourceView = source ?: self.view;
            sheet.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
            [self presentViewController:sheet animated:YES completion:nil];
        });
    });
}

- (void)showGroup:(WQAppItem *)group from:(UIView *)source
{
    NSString *users = [self appsUsingGroup:group.bundleID];
    NSString *message = group.sizeKnown ? WQLocalizedFormat(@"%@ of data", wq_size_text(group.bytes)) : WQLocalized(@"size unavailable");
    if (users.length) message = [message stringByAppendingFormat:@"\n%@", WQLocalizedFormat(@"Probably used by: %@", users)];
    UIAlertController *sheet = wq_alert_controller(WQVerbatim(group.bundleID), WQVerbatim(message), UIAlertControllerStyleActionSheet);
    [sheet addAction:wq_alert_action(@"Back Up Data", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self backUp:group then:nil];
    })];
    NSArray *backups = group.backups;
    NSString *latest = backups.firstObject[@"path"];
    if (latest) {
        NSString *title = backups.count == 1 ? WQLocalizedFormat(@"Restore Backup (%@)", wq_backup_label(backups.firstObject))
                                             : WQLocalizedFormat(@"Restore a Backup… (%lu)", (unsigned long)backups.count);
        [sheet addAction:wq_alert_action(title, UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self pickBackupToRestore:group from:source];
        })];
        [sheet addAction:wq_alert_action([self shareBackupTitle:group], UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self pickBackupToShare:group from:source];
        })];
    }
    // The way in for a group backup shared from another device.
    [sheet addAction:wq_alert_action(@"Import as Backup…", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self pickImportFor:group from:source];
    })];
    [sheet addAction:wq_alert_action(@"Open Data Folder", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self.navigationController pushViewController:[[WQDirViewController alloc] initWithPath:group.container title:group.bundleID] animated:YES];
    })];
    [sheet addAction:wq_alert_action(@"Copy Identifier", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        UIPasteboard.generalPasteboard.string = group.bundleID;
    })];
    [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    sheet.popoverPresentationController.sourceView = source ?: self.view;
    sheet.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)backUpGroups:(NSArray<WQAppItem *> *)groups
{
    [self setBusy:YES status:WQLocalized(@"Backing up App Groups…")];
    dispatch_async(wq_io(), ^{
        NSMutableArray<NSString *> *lines = [NSMutableArray new];
        BOOL all = YES;
        for (WQAppItem *group in groups) {
            NSString *error = nil;
            NSString *dest = wq_make_app_backup(group.bundleID, group.container, group.containerDevice,
                                                 group.containerInode, nil, &error);
            if (!dest) all = NO;
            [lines addObject:[NSString stringWithFormat:@"%@: %@", group.bundleID,
                              dest ? dest.lastPathComponent : WQLocalizedFormat(@"Nothing was saved: %@", error ?: @"see Log")]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finish:all ? WQLocalized(@"Backed up") : WQLocalized(@"Backup failed")
                 message:[lines componentsJoinedByString:@"\n"]];
        });
    });
}

// From App Backups: a group's backup is restored into the group folder that
// carries its identifier now.
- (void)offerGroupRestore:(NSString *)groupID
{
    [self setBusy:YES status:WQLocalized(@"Looking at App Groups…")];
    WQScanCancellation *stop = [self showStop];
    dispatch_async(wq_io(), ^{
        WQAppItem *group = wq_group_items(@[groupID], stop).firstObject;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO status:nil];
            if (!group) {
                wq_alert(self, @"App Group not found", WQVerbatim(WQLocalizedFormat(@"WQ Files can't find the App Group %@ on this device. A group backup can only be restored into the group: install an app that uses it, open it once, then try again.", groupID)));
            } else if (!group.backups.count) {
                wq_alert(self, @"No backup", WQVerbatim(WQLocalizedFormat(@"There is no complete backup of %@ to restore.", groupID)));
            } else {
                [self pickBackupToRestore:group from:nil];
            }
        });
    });
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    if (_apps && !_scanning) [self offerPendingRestore];   // the list was read before the push finished
}

- (void)offerPendingRestore
{
    NSString *bid = _restoreBundleID;
    if (!bid || _refreshingBackups || !self.view.window || self.presentedViewController) return;
    if (self.navigationController && self.navigationController.topViewController != self) return;
    if (self.tabBarController && self.tabBarController.selectedViewController != self.navigationController) return;
    for (UIViewController *parent = self.parentViewController; parent; parent = parent.parentViewController)
        if (parent.presentedViewController) return;
    _restoreBundleID = nil;
    if (WQAppsSupportIsGroupID(bid)) { [self offerGroupRestore:bid]; return; }
    WQAppItem *app = nil;
    for (WQAppItem *candidate in _apps) if ([candidate.bundleID isEqualToString:bid]) { app = candidate; break; }
    if (!app) {
        wq_alert(self, @"App not found", WQVerbatim(WQLocalizedFormat(@"%@ isn't installed, or WQ Files can't reach its data. "
                 "A backup can only be restored into the installed app: install it, open it once, then try again.", bid)));
    } else if (!app.backups.count) {
        wq_alert(self, @"No backup", WQVerbatim(WQLocalizedFormat(@"There is no complete backup of %@ to restore.", app.name)));
    } else {
        [self pickBackupToRestore:app from:nil];
    }
}

- (void)pickBackupToRestore:(WQAppItem *)app from:(UIView *)source
{
    NSArray *backups = app.backups;
    if (backups.count == 1) { [self confirmRestore:app from:backups.firstObject]; return; }
    UIAlertController *sheet = wq_alert_controller(@"Restore which backup?", WQVerbatim(app.name), UIAlertControllerStyleActionSheet);
    for (NSDictionary *__unused b in backups) {
        [sheet addAction:wq_alert_action(WQVerbatim(wq_backup_label(b)), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) { [self confirmRestore:app from:b]; })];
    }
    [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    sheet.popoverPresentationController.sourceView = source ?: self.view;
    sheet.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

// Sharing: the newest backup when there is one, otherwise any of them. The
// ZIP is what Import as Backup takes on another device.
- (NSString *)shareBackupTitle:(WQAppItem *)app
{
    return app.backups.count > 1 ? WQLocalizedFormat(@"Share a Backup… (%lu)", (unsigned long)app.backups.count)
                                 : WQLocalized(@"Share Latest Backup (AirDrop…)");
}

- (void)pickBackupToShare:(WQAppItem *)app from:(UIView *)source
{
    NSArray *backups = app.backups;
    NSString *name = app.isGroup ? app.bundleID : app.name;
    void (^share)(NSDictionary *) = ^(NSDictionary *backup) {
        NSString *path = backup[@"path"];
        wq_share_folder(self, path, [NSString stringWithFormat:@"%@ %@", name, path.lastPathComponent], source);
    };
    if (backups.count <= 1) { if (backups.firstObject) share(backups.firstObject); return; }
    UIAlertController *sheet = wq_alert_controller(@"Share which backup?", WQVerbatim(name), UIAlertControllerStyleActionSheet);
    for (NSDictionary *b in backups)
        [sheet addAction:wq_alert_action(WQVerbatim(wq_backup_label(b)), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) { share(b); })];
    [sheet addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    sheet.popoverPresentationController.sourceView = source ?: self.view;
    sheet.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (NSString *)groupRestoreBody:(WQAppItem *)group label:(NSString *)label warning:(NSString *)warning
{
    NSString *body = WQLocalizedFormat(@"Replaces everything in the App Group %@ with the backup from %@. The current contents are backed up first, and put back if anything fails. Every app that uses this group sees the change: close them first.", group.bundleID, label);
    if (!wq_keep_before_restore())
        body = [body stringByAppendingFormat:@" %@", WQLocalized(@"After a successful restore that backup is deleted (Keep Data Before Restore is off).")];
    NSString *users = [self appsUsingGroup:group.bundleID];
    if (users.length) body = [body stringByAppendingFormat:@"\n\n%@", WQLocalizedFormat(@"Probably used by: %@", users)];
    return [body stringByAppendingString:warning];
}

- (void)confirmRestore:(WQAppItem *)app from:(NSDictionary *)backup
{
    NSString *path = backup[@"path"];
    NSString *warning = [backup[@"verified"] boolValue] ? @""
        : WQLocalizedFormat(@"\n\nThis backup is unverified (%@). WQ Files will re-check its parts before changing anything.", backup[@"reason"] ?: WQLocalized(@"no typed manifest"));
    NSString *body = app.isGroup ? [self groupRestoreBody:app label:wq_backup_label(backup) warning:warning]
        : wq_keep_before_restore()
        ? WQLocalizedFormat(@"Replaces the app's current Documents and Library with the backup from %@; tmp is left untouched. The current data is backed up first, and put back if anything fails. Close the app first: a running app can make the operation non-snapshot-consistent.%@", wq_backup_label(backup), warning)
        : WQLocalizedFormat(@"Replaces the app's current Documents and Library with the backup from %@; tmp is left untouched. The current data is backed up first, and put back if anything fails; after a successful restore that backup is deleted (Keep Data Before Restore is off). Close the app first: a running app can make the operation non-snapshot-consistent.%@", wq_backup_label(backup), warning);
    UIAlertController *alert = wq_alert_controller(WQVerbatim(WQLocalizedFormat(@"Restore %@?", app.name)), body, UIAlertControllerStyleAlert);
    [alert addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:wq_alert_action(@"Compare with Current Data…", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self compare:app with:backup];
    })];
    [alert addAction:wq_alert_action(@"Restore", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self setBusy:YES status:WQLocalizedFormat(@"Restoring %@…", app.name)];
        dispatch_async(wq_io(), ^{
            // A backup whose files were swapped (e.g. from another backup
            // tool) no longer matches its manifest: ask before using it.
            NSString *checkError = nil;
            NSDictionary *approved = nil, *details = nil;
            NSDictionary *edited = [backup[@"verified"] boolValue] ? wq_backup_edited_parts(path, app.bundleID, &approved, &details, &checkError) : @{};
            if (!edited) {
                NSString *message = WQLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.",
                                                       checkError ?: WQLocalized(@"The selected backup changed before restore"));
                dispatch_async(dispatch_get_main_queue(), ^{ [self finish:WQLocalized(@"Not restored") message:message dataChanged:NO]; });
                return;
            }
            if (edited.count) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self setBusy:NO status:nil];
                    [self confirmEditedRestore:app from:path edited:edited details:details approved:approved];
                });
                return;
            }
            [self runRestore:app from:path accepting:nil tolerating:NO];
        });
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

// Shows what a restore would change, without changing anything. Restore…
// on that screen leads back to the question above.
- (void)compare:(WQAppItem *)app with:(NSDictionary *)backup
{
    NSString *path = backup[@"path"];
    NSString *name = app.name;
    [self setBusy:YES status:WQLocalizedFormat(@"Comparing %@ with the backup…", name)];
    WQScanCancellation *stop = [self showStop];
    __weak typeof(self) weakSelf = self;
    dispatch_async(wq_io(), ^{
        NSString *error = nil;
        __block CFAbsoluteTime lastShown = 0;
        NSDictionary<NSString *, NSArray<NSString *> *> *result = wq_compare_backup_with_live(path, app.bundleID, app.container,
            ^BOOL{ return stop.isCancelled; },
            ^(NSString *part, NSUInteger done, NSUInteger total) {
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (now - lastShown < 0.3 || !total) return;
                lastShown = now;
                dispatch_async(dispatch_get_main_queue(), ^{
                    typeof(self) strongSelf = weakSelf;
                    if (!strongSelf || !strongSelf->_busy) return;
                    strongSelf->_status = WQLocalizedFormat(@"Comparing %@: %lu of %lu…", part, (unsigned long)done, (unsigned long)total);
                    strongSelf->_fraction = (float)((double)done / (double)total);
                    [strongSelf.tableView reloadData];
                });
            }, &error);
        // Every path goes to the Log; the screen shows the first few hundred.
        for (NSString *kind in @[@"changed", @"deleted", @"new", @"unreadable"])
            for (NSString *relative in result[kind]) wq_log(@"  %@: %@", kind, relative);
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf setBusy:NO status:nil];
            if (stop.isCancelled) return;   // stopped by hand: nothing to report, even if it had just finished
            if (!result) {
                wq_alert(strongSelf, @"Not compared", WQVerbatim(WQLocalizedFormat(@"%@ Nothing was changed.", error ?: WQLocalized(@"The comparison failed."))));
                return;
            }
            WQBackupCompareViewController *screen = [[WQBackupCompareViewController alloc] initWithResult:result
                backupLabel:wq_backup_label(backup) restore:^{ [weakSelf confirmRestore:app from:backup]; }];
            [strongSelf.navigationController pushViewController:screen animated:YES];
        });
    });
}

- (void)confirmEditedRestore:(WQAppItem *)app from:(NSString *)path edited:(NSDictionary<NSString *, NSString *> *)edited
                  details:(NSDictionary<NSString *, NSString *> *)details
                 approved:(NSDictionary<NSString *, NSString *> *)approved
{
    NSArray<NSString *> *sorted = [edited.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSString *parts = [sorted componentsJoinedByString:@", "];
    NSMutableArray<NSString *> *lines = [NSMutableArray new];
    for (NSString *part in sorted)
        if (details[part]) [lines addObject:details[part]];
    NSString *what = [lines componentsJoinedByString:@"\n"];
    wq_log(@"restore %@: backup %@ was edited after it was made (%@)", app.bundleID, path.lastPathComponent,
           what.length ? what : parts);
    NSString *body = WQLocalizedFormat(@"The files in %@ of this backup changed after WQ Files made it, for example because files from another backup were put in. Restore the backup as it is now? The app's current data is still backed up first.", parts);
    if (what.length) body = [body stringByAppendingFormat:@"\n\n%@", what];
    // Backups made before 0.9.31 have no file list, so there's nothing to name.
    if (lines.count < sorted.count)
        body = [body stringByAppendingFormat:@"\n\n%@", WQLocalized(@"This backup was made before WQ Files 0.9.31, so it can't show which files changed. Newer backups list them here.")];
    UIAlertController *alert = wq_alert_controller(@"Backup was edited", body, UIAlertControllerStyleAlert);
    [alert addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:wq_alert_action(@"Restore Anyway", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self setBusy:YES status:WQLocalizedFormat(@"Restoring %@…", app.name)];
        dispatch_async(wq_io(), ^{
            [self runRestore:app from:path accepting:approved tolerating:NO];
        });
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

// Puts the verified tree `src` in place of the live part `dst`.
// Strict (the normal case): `dst` must be empty after the purge and equal to
// `src` in shape after the copy. `lenient`: the user confirmed a restore
// although the app keeps writing, so the part can't be expected to hold still.
// What the app creates meanwhile stays, what can't be removed stays, and every
// item of `src` is put in place over anything of the same name. Refusing here
// would leave the part purged with nothing to fill it.
static BOOL wq_install_part(NSString *src, NSString *dst, BOOL lenient, NSString **error)
{
    unsigned long long ignored = 0;
    if (!lenient) return wq_purge_and_verify(dst, &ignored, error) && wq_copy_part_and_verify(src, dst, NULL, error);
    if (!wq_purge_contents_keeping_metadata(dst, &ignored))
        wq_log(@"restore: some items in %@ could not be removed; continuing (the app is writing)", dst);
    if (!wq_copy_contents(src, dst, error)) return NO;
    NSUInteger total = 0;
    NSArray<NSString *> *differences = WQAppsSupportTreeShapeDifferences(src, dst, 10, &total);
    if (total) {
        wq_log(@"restore: %@ differs from the backup in %lu item(s) right after the copy (the app is writing):", dst, (unsigned long)total);
        for (NSString *line in differences) wq_log(@"  %@", line);
    }
    return YES;
}

// Empties a live part the backup doesn't hold; see wq_install_part for `lenient`.
static BOOL wq_empty_part(NSString *dst, BOOL lenient, NSString **error)
{
    unsigned long long ignored = 0;
    if (!lenient) return wq_purge_and_verify(dst, &ignored, error);
    if (!wq_purge_contents_keeping_metadata(dst, &ignored))
        wq_log(@"restore: some items in %@ could not be removed; continuing (the app is writing)", dst);
    return YES;
}

// Replaces one part (Documents/Library) of the container with `src`.
static BOOL wq_replace_part(NSString *src, NSString *dst, BOOL lenient, NSString **error)
{
    // Stage the source before purging the live destination. If a named safety
    // part disappears or becomes unreadable, no live data may be purged first.
    NSString *staging = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"WQAppsRestore-%@", NSUUID.UUID.UUIDString]];
    BOOL staged = wq_copy_part_and_verify(src, staging, NULL, error);
    if (!staged) {
        [NSFileManager.defaultManager removeItemAtPath:staging error:nil];
        return NO;
    }
    BOOL ok = wq_install_part(staging, dst, NO, error);
    if (!ok && lenient) {
        // The copy this comes from was taken while the app was writing, with
        // the user's consent: the app is probably still writing now, and
        // giving up here leaves the part purged or half filled.
        wq_log(@"restore: putting %@ back strictly failed (%@); trying again without requiring it to hold still",
               dst.lastPathComponent, error && *error ? *error : @"no reason");
        if (error) *error = nil;
        ok = wq_install_part(staging, dst, YES, error);
    }
    if (!ok && error && !*error) *error = WQLocalizedFormat(@"Could not restore %@", dst.lastPathComponent);
    [NSFileManager.defaultManager removeItemAtPath:staging error:nil];
    return ok;
}

static NSString *wq_restore_journal_path(void)
{
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [support stringByAppendingPathComponent:@"active-restore.plist"];
}

static BOOL wq_read_restore_journal(NSMutableDictionary **journalOut, BOOL *existsOut, NSString **error)
{
    if (journalOut) *journalOut = nil;
    if (existsOut) *existsOut = NO;
    NSString *path = wq_restore_journal_path();
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return YES;
    NSDictionary *journal = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![journal isKindOfClass:NSDictionary.class]) {
        if (error) *error = WQLocalized(@"The restore recovery journal is unreadable");
        return NO;
    }
    if (existsOut) *existsOut = YES;
    if (journalOut) *journalOut = [journal mutableCopy];
    return YES;
}

static BOOL wq_write_restore_journal(NSDictionary *journal, BOOL *published, NSString **error)
{
    if (published) *published = NO;
    NSString *path = wq_restore_journal_path();
    if (![NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                                  withIntermediateDirectories:YES attributes:nil error:nil]) {
        if (error) *error = WQLocalized(@"Cannot create the restore recovery folder");
        return NO;
    }
    // Durable, and a barrier: Active must be on disk after the safety backup
    // and before the first change to the app; Committed after the restored
    // files and before the safety backup can go. A failed sync counts as a
    // failed write, so the restore stops (or rolls back) instead.
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:journal format:NSPropertyListXMLFormat_v1_0
                                                             options:0 error:NULL];
    NSString *writeError = nil;
    if (!data || !wq_write_data_durably_published(data, path, published, &writeError)) {
        wq_log(@"restore journal: not written (%@)", writeError ?: @"not serializable");
        if (error) *error = WQLocalized(@"Cannot write the restore recovery journal");
        return NO;
    }
    return YES;
}

static BOOL wq_remove_restore_journal(NSString **error);

// Whether an earlier restore's journal refuses a new restore. Asked before
// the safety backup is made, so a refusal costs no full copy of the app.
static BOOL wq_restore_journal_refuses(NSString **error)
{
    BOOL exists = NO;
    NSMutableDictionary *existing = nil;
    NSString *readError = nil;
    if (!wq_read_restore_journal(&existing, &exists, &readError)) {
        if (error) *error = readError;
        return YES;
    }
    if (!exists) return NO;
    NSString *policyError = nil;
    if (WQAppsSupportJournalAllowsNewRestore(WQAppsSupportJournalStateForDictionary(existing), &policyError)) return NO;
    if (error) *error = policyError ? WQLocalized(policyError) : nil;
    return YES;
}

static BOOL wq_begin_restore_journal(WQAppItem *app, NSString *backup, NSString *safety, BOOL *published, NSString **error)
{
    if (published) *published = NO;
    if (!wq_backup_root_child(backup, app.bundleID) || !wq_backup_root_child(safety, app.bundleID)) {
        if (error) *error = WQLocalized(@"The restore paths are not inside this app's backup folder");
        return NO;
    }
    BOOL exists = NO;
    NSMutableDictionary *existing = nil;
    NSString *readError = nil;
    if (!wq_read_restore_journal(&existing, &exists, &readError)) {
        if (error) *error = readError;
        return NO;
    }
    if (exists) {
        WQAppsSupportJournalState state = WQAppsSupportJournalStateForDictionary(existing);
        NSString *policyError = nil;
        if (!WQAppsSupportJournalAllowsNewRestore(state, &policyError)) {
            if (error) *error = policyError ? WQLocalized(policyError) : nil;
            return NO;
        }
        if (state == WQAppsSupportJournalCommitted &&
            !wq_remove_restore_journal(&readError)) {
            if (error) *error = readError ?: WQLocalized(@"Cannot remove the completed restore journal");
            return NO;
        }
    }
    NSDictionary *journal = @{ @"Format": @2, @"State": @"Active", @"BundleID": app.bundleID,
                               @"Container": app.container, @"Backup": backup, @"Safety": safety,
                               @"ContainerDevice": @(app.containerDevice), @"ContainerInode": @(app.containerInode),
                               @"Started": NSDate.date };
    return wq_write_restore_journal(journal, published, error);
}

// Marking committed is the point of no return for a completed restore. It is
// deliberately separate from removal: a committed journal must never cause a
// later rollback, even if the file itself cannot be deleted right now.
static BOOL wq_mark_restore_journal_committed(BOOL *published, NSString **error)
{
    if (published) *published = NO;
    BOOL exists = NO;
    NSMutableDictionary *journal = nil;
    NSString *readError = nil;
    if (!wq_read_restore_journal(&journal, &exists, &readError)) {
        if (error) *error = readError;
        return NO;
    }
    if (!exists) return YES;
    journal[@"State"] = @"Committed";
    return wq_write_restore_journal(journal, published, error);
}

static BOOL wq_remove_restore_journal(NSString **error)
{
    NSString *path = wq_restore_journal_path();
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:path]) return YES;
    NSError *removeError = nil;
    if (![fm removeItemAtPath:path error:&removeError]) {
        if (error) *error = removeError.localizedDescription ?: WQLocalized(@"Cannot remove the restore recovery journal");
        return NO;
    }
    return YES;
}

// A journal that can't be used is renamed, not deleted: it stops blocking
// restores, and the file is still there to look at.
static BOOL wq_set_restore_journal_aside(void)
{
    NSString *path = wq_restore_journal_path();
    NSString *aside = [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:
                       [NSString stringWithFormat:@"restore-journal-set-aside-%@.plist", NSUUID.UUID.UUIDString]];
    BOOL moved = [NSFileManager.defaultManager moveItemAtPath:path toPath:aside error:nil];
    wq_log(@"restore recovery: unusable journal %@", moved ? [@"set aside as " stringByAppendingString:aside.lastPathComponent]
                                                           : @"could not be set aside");
    return moved;
}

static BOOL wq_finish_restore_journal(NSString **error)
{
    BOOL published = NO;
    // Committed in place, if not yet for sure on disk: removing it is the
    // next step either way.
    if (!wq_mark_restore_journal_committed(&published, error) && !published) return NO;
    return wq_remove_restore_journal(error);
}

// `accepted` (optional): part -> content hash the user confirmed for a backup
// that was edited after it was made (files swapped in from another backup).
// The backup must still match what was confirmed, so nothing changes unseen
// between the confirmation and the restore.
static BOOL wq_validate_backup_hashes_accepting(NSString *backup, NSArray<NSString *> *parts,
                                                NSDictionary *manifest, NSDictionary<NSString *, NSString *> *accepted,
                                                NSString **error)
{
    NSDictionary *hashes = manifest[@"PartHashes"];
    if (!hashes && !accepted) return YES;   // backups made before content hashes existed
    if (accepted && ![[NSSet setWithArray:accepted.allKeys] isEqualToSet:[NSSet setWithArray:parts]]) {
        if (error) *error = WQLocalized(@"The selected backup changed before restore");
        return NO;
    }
    for (NSString *part in parts) {
        NSString *expected = accepted[part] ?: hashes[part];
        if (![expected isKindOfClass:NSString.class] || !expected.length) {
            if (error) *error = WQLocalizedFormat(@"The backup has no hash for %@", part);
            return NO;
        }
        BOOL exists = NO;
        NSString *actual = WQAppsSupportTreeContentSignature([backup stringByAppendingPathComponent:part],
                                                              &exists, error);
        if (!actual || !exists || ![actual isEqualToString:expected]) {
            if (error) *error = WQLocalizedFormat(@"The backup's %@ contents changed after it was created", part);
            return NO;
        }
    }
    return YES;
}

static BOOL wq_validate_backup_hashes(NSString *backup, NSArray<NSString *> *parts,
                                      NSDictionary *manifest, NSString **error)
{
    return wq_validate_backup_hashes_accepting(backup, parts, manifest, nil, error);
}

// The listing a backup recorded for each part, or nil when it has none (made
// before listings existed) or it cannot be read.
static NSDictionary<NSString *, NSDictionary *> *wq_backup_listing(NSString *backup)
{
    struct stat st;
    NSString *path = [backup stringByAppendingPathComponent:kBackupListing];
    if (lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    id listing = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable
                                                                   format:NULL error:NULL] : nil;
    return [listing isKindOfClass:NSDictionary.class] ? listing : nil;
}

// Parts whose contents differ from the manifest (part -> current hash), or
// nil with an error. Empty when the backup is as it was made. `details`
// (optional) gets part -> a short summary of the files that differ, from the
// listing the backup recorded when it was made; a part without a listing (a
// backup made before 0.9.31) gets none.
static NSDictionary<NSString *, NSString *> *wq_backup_edited_parts(NSString *backup, NSString *bundleID, NSDictionary **approved,
                                                                    NSDictionary<NSString *, NSString *> **details, NSString **error)
{
    NSArray<NSString *> *parts = nil;
    NSDictionary *manifest = nil;
    if (details) *details = @{};
    if (!wq_validate_backup(backup, bundleID, YES, &parts, &manifest, NULL, error)) return nil;
    NSDictionary *hashes = manifest[@"PartHashes"];
    NSMutableDictionary *edited = [NSMutableDictionary new];
    NSMutableDictionary *current = [NSMutableDictionary new];
    if (![hashes isKindOfClass:NSDictionary.class]) return edited;
    NSDictionary *recorded = wq_backup_listing(backup);
    NSMutableDictionary<NSString *, NSString *> *summaries = [NSMutableDictionary new];
    for (NSString *part in parts) {
        BOOL exists = NO;
        id before = recorded[part];
        NSMutableDictionary<NSString *, NSString *> *listing = [before isKindOfClass:NSDictionary.class] ? [NSMutableDictionary new] : nil;
        NSString *actual = WQAppsSupportTreeContentSignatureListing([backup stringByAppendingPathComponent:part], &exists, listing, error);
        if (!actual || !exists) return nil;
        current[part] = actual;
        if ([actual isEqual:hashes[part]]) continue;
        edited[part] = actual;
        if (!listing) {
            wq_log(@"  %@: no file listing (backup made before 0.9.31)", part);
            continue;
        }
        NSDictionary *diff = WQAppsSupportListingDiff(before, listing);
        for (NSString *kind in @[@"changed", @"removed", @"added"])
            for (NSString *relative in diff[kind])
                wq_log(@"  %@ %@/%@: %@ -> %@", kind, part, relative,
                       before[relative] ?: @"-", listing[relative] ?: @"-");
        summaries[part] = WQAppsSupportListingDiffSummary(diff, part, 3);
    }
    *approved = [current copy];
    if (details) *details = [summaries copy];
    return edited;
}

// What a restore of `backup` would change in the live data: paths (with their
// part in front, e.g. "Library/Preferences/a.plist") that changed, are new or
// were deleted since the backup, and files that couldn't be read. Nothing is
// written. nil with *error when the backup or the live data can't be read.
static NSDictionary<NSString *, NSArray<NSString *> *> *wq_compare_backup_with_live(NSString *backup, NSString *bundleID, NSString *container,
                                                                                    BOOL (^cancelled)(void),
                                                                                    void (^progress)(NSString *part, NSUInteger done, NSUInteger total),
                                                                                    NSString **error)
{
    NSArray<NSString *> *parts = nil;
    NSDictionary *manifest = nil;
    if (!wq_validate_backup(backup, bundleID, YES, &parts, &manifest, NULL, error)) return nil;
    wq_grant(container);
    if (!wq_list(container, NULL)) {
        if (error) *error = WQLocalized(@"WQ Files has no access to the current data right now. Try again.");
        return nil;
    }
    BOOL group = WQAppsSupportIsGroupID(bundleID);
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *all = [NSMutableDictionary new];
    for (NSString *kind in @[@"changed", @"new", @"deleted", @"unreadable"]) all[kind] = [NSMutableArray new];
    for (NSString *part in parts) {
        if (cancelled && cancelled()) return nil;
        // From the backup's files as they are now, not from the list recorded
        // when it was made: a backup whose files were swapped afterwards (the
        // "Backup was edited" case) restores what is in it, and the recorded
        // list would show the comparison for a backup that no longer exists.
        NSMutableDictionary<NSString *, NSString *> *recorded = [NSMutableDictionary new];
        BOOL exists = NO;
        if (progress) progress(part, 0, 0);
        if (!WQAppsSupportTreeContentSignatureListingCancellable([backup stringByAppendingPathComponent:part], &exists, recorded, cancelled, error) || !exists) {
            if (cancelled && cancelled()) return nil;
            if (error && !*error) *error = WQLocalizedFormat(@"Cannot access %@", part);
            return nil;
        }
        NSString *live = wq_part_path(container, part);
        NSDictionary<NSString *, NSArray<NSString *> *> *diff = nil;
        struct stat st;
        if (!wq_stat(live, &st)) {
            // The app has no such folder now: everything in the backup's part is gone.
            diff = @{ @"deleted": [[recorded allKeys] sortedArrayUsingSelector:@selector(compare:)] };
        } else {
            diff = WQAppsSupportCompareListingWithTree(recorded, live, cancelled, ^(NSUInteger done, NSUInteger total) {
                if (progress) progress(part, done, total);
            });
            if (!diff) {
                if (cancelled && cancelled()) return nil;
                if (error) *error = WQLocalizedFormat(@"Cannot access %@", part);
                return nil;
            }
        }
        for (NSString *kind in all)
            for (NSString *relative in diff[kind])
                [all[kind] addObject:group ? relative : [part stringByAppendingPathComponent:relative]];
    }
    // A part the backup doesn't hold: unless the backup was imported, the
    // restore empties it, so everything in it now is "new" (and would go).
    if (manifest != nil && WQAppsSupportRestorePurgesMissingPart(manifest[@"Reason"])) {
        for (NSString *part in WQAppsSupportBackupParts(bundleID)) {
            if ([parts containsObject:part]) continue;
            if (cancelled && cancelled()) return nil;
            NSString *live = wq_part_path(container, part);
            struct stat st;
            if (!wq_stat(live, &st)) continue;   // the app has none now either
            NSDictionary<NSString *, NSArray<NSString *> *> *diff = WQAppsSupportCompareListingWithTree(@{}, live, cancelled, ^(NSUInteger done, NSUInteger total) {
                if (progress) progress(part, done, total);
            });
            if (!diff) {
                if (cancelled && cancelled()) return nil;
                if (error) *error = WQLocalizedFormat(@"Cannot access %@", part);
                return nil;
            }
            for (NSString *relative in diff[@"new"])
                [all[@"new"] addObject:group ? relative : [part stringByAppendingPathComponent:relative]];
        }
    }
    wq_log(@"compare %@ with backup %@: %lu changed, %lu new, %lu deleted, %lu unreadable", bundleID, backup.lastPathComponent,
           (unsigned long)all[@"changed"].count, (unsigned long)all[@"new"].count,
           (unsigned long)all[@"deleted"].count, (unsigned long)all[@"unreadable"].count);
    return all;
}

static BOOL wq_rollback_safety(NSString *container, NSString *bundleID, NSString *safety,
                               dev_t expectedDevice, ino_t expectedInode, NSString **error)
{
    NSArray<NSString *> *parts = nil;
    NSDictionary *safetyManifest = nil;
    // Validated immediately before the first mutation, and once: the hashes
    // read every byte of the safety backup. In particular, a missing named
    // safety part is never interpreted as an instruction to purge the live part.
    if (!wq_validate_container(container, bundleID, expectedDevice, expectedInode, error) ||
        !wq_validate_backup(safety, bundleID, NO, &parts, &safetyManifest, NULL, error) ||
        !wq_validate_backup_hashes(safety, parts, safetyManifest, error)) return NO;
    BOOL ok = YES;
    // A copy taken while the app was writing: the same app can't be expected
    // to hold still while its data is put back.
    BOOL lenient = [safetyManifest[kBackupTakenWhileChanging] isEqual:@YES];
    for (NSString *part in WQAppsSupportBackupParts(bundleID)) {
        NSString *saved = [safety stringByAppendingPathComponent:part];
        NSString *dst = wq_part_path(container, part);
        if (!wq_validate_container(container, bundleID, expectedDevice, expectedInode, error)) {
            ok = NO;
            break;
        }
        if ([parts containsObject:part]) {
            if (!wq_replace_part(saved, dst, lenient, error)) ok = NO;
        } else if (!wq_empty_part(dst, NO, error)) {
            // Strict first, as above; a part the copy doesn't hold was absent
            // (or appeared mid-copy) and is emptied as far as it goes.
            if (lenient) { if (error) *error = nil; ok = wq_empty_part(dst, YES, error); }
            else ok = NO;
        }
        if (!ok) break;
    }
    if (ok && !wq_validate_container(container, bundleID, expectedDevice, expectedInode, error)) ok = NO;
    return ok;
}

// Called on the serial I/O queue at launch. An active journal means termination
// may have left only some restored parts in place, so reapply the safety state.
NSString *wq_recover_interrupted_restore(void)
{
    NSString *path = wq_restore_journal_path();
    // The same checked reader that admits new restores: a journal that is
    // there but can't be read was treated as none here, while every new
    // restore was refused because of it, with nothing said at launch.
    BOOL exists = NO;
    NSMutableDictionary *journal = nil;
    NSString *readError = nil;
    if (!wq_read_restore_journal(&journal, &exists, &readError)) {
        wq_log(@"restore recovery: the journal at %@ can't be read", path);
        // Kept under another name for manual recovery; the safety backup it
        // points at stays in Backups.
        if (wq_set_restore_journal_aside())
            return WQLocalized(@"An interrupted restore was found, but its recovery journal can't be read. It was set aside, so new restores work again. The data from before that restore is kept in Backups.");
        return readError;
    }
    if (!exists) return nil;
    NSString *state = [journal[@"State"] isKindOfClass:NSString.class] ? journal[@"State"] : nil;
    if ([state isEqualToString:@"Committed"]) {
        NSString *removeError = nil;
        if (!wq_remove_restore_journal(&removeError)) {
            wq_log(@"restore recovery: committed journal cleanup failed: %@", removeError);
        }
        return nil;
    }
    if (![state isEqualToString:@"Active"]) {
        wq_log(@"restore recovery: unknown journal state at %@", path);
        wq_set_restore_journal_aside();
        return WQLocalized(@"An interrupted restore was found with an unknown recovery state. The journal was retained for manual recovery.");
    }
    NSString *bundleID = journal[@"BundleID"], *container = journal[@"Container"], *safety = journal[@"Safety"];
    NSString *backup = journal[@"Backup"];
    id deviceValue = journal[@"ContainerDevice"];
    id inodeValue = journal[@"ContainerInode"];
    NSString *journalError = nil;
    BOOL stringFields = [bundleID isKindOfClass:NSString.class] && [container isKindOfClass:NSString.class] &&
        [safety isKindOfClass:NSString.class] && [backup isKindOfClass:NSString.class];
    BOOL identityFields = WQAppsSupportIsInteger(deviceValue) && WQAppsSupportIsInteger(inodeValue) &&
        [deviceValue compare:@1] != NSOrderedAscending && [inodeValue compare:@1] != NSOrderedAscending;
    dev_t device = identityFields ? [deviceValue unsignedLongLongValue] : 0;
    ino_t inode = identityFields ? [inodeValue unsignedLongLongValue] : 0;
    BOOL fieldsValid = stringFields && WQAppsSupportIsInteger(journal[@"Format"]) && [journal[@"Format"] unsignedIntegerValue] == 2 &&
        identityFields && bundleID.length && container.length && safety.length && backup.length && device && inode &&
        wq_backup_root_child(backup, bundleID) && wq_backup_root_child(safety, bundleID);
    // Only definite answers count: ENOENT, or a folder with another identity.
    // A refusal (EPERM) may pass, so it keeps the journal for the next launch.
    struct stat containerStat, safetyStat;
    BOOL containerGone = NO, safetyMissing = NO;
    if (fieldsValid) {
        int rc = lstat(container.fileSystemRepresentation, &containerStat);
        // Without a token a folder that exists can be reported as missing
        // (see wq_make_backup_from): ask for access, then look again, before
        // "gone" closes the journal for good.
        if (rc != 0 && errno == ENOENT) {
            if (!wq_grant(container)) wq_grant(container.stringByDeletingLastPathComponent);
            rc = lstat(container.fileSystemRepresentation, &containerStat);
        }
        if (rc != 0) containerGone = errno == ENOENT;
        else containerGone = S_ISDIR(containerStat.st_mode) && (containerStat.st_dev != device || containerStat.st_ino != inode);
        safetyMissing = lstat(safety.fileSystemRepresentation, &safetyStat) != 0 && errno == ENOENT;
    }
    WQAppsSupportJournalFate fate = WQAppsSupportJournalFateFor(fieldsValid, containerGone, safetyMissing);
    if (fate == WQAppsSupportJournalCloseNoContainer || fate == WQAppsSupportJournalCloseNoSafety) {
        // Nothing can be rolled back any more, now or at any later launch.
        NSString *closeError = nil;
        if (wq_remove_restore_journal(&closeError)) {
            wq_log(@"restore recovery for %@: closed without a rollback (%@)", bundleID,
                   fate == WQAppsSupportJournalCloseNoContainer ? @"the container is gone or was replaced" : @"the safety backup is gone");
            return fate == WQAppsSupportJournalCloseNoContainer
                ? [NSString stringWithFormat:WQLocalized(@"An interrupted restore of %@ was closed because the app was removed or reinstalled since. The data from before the restore is kept as backup %@."),
                   bundleID, safety.lastPathComponent]
                : [NSString stringWithFormat:WQLocalized(@"An interrupted restore of %@ could not be undone because its safety backup %@ no longer exists. The recovery was closed; check the app's data and restore a backup if needed."),
                   bundleID, safety.lastPathComponent];
        }
        wq_log(@"restore recovery for %@: the journal could not be removed (%@)", bundleID, closeError);
    }
    if (fate == WQAppsSupportJournalSetAside) wq_set_restore_journal_aside();
    BOOL journalTyped = fieldsValid && wq_validate_container(container, bundleID, device, inode, &journalError);
    if (!journalTyped) {
        wq_log(@"restore recovery: invalid journal or incomplete safety backup at %@", path);
        return [NSString stringWithFormat:WQLocalized(@"An interrupted restore was found, but its recovery journal is invalid. The journal was retained for manual recovery%@."),
                journalError.length ? [NSString stringWithFormat:@" (%@)", journalError] : @""];
    }
    NSString *error = nil;
    if (!wq_rollback_safety(container, bundleID, safety, device, inode, &error)) {
        wq_log(@"restore recovery for %@: FAILED (%@)", bundleID, error);
        return [NSString stringWithFormat:WQLocalized(@"Automatic recovery of %@ failed: %@. The safety backup is %@; see Log."),
                bundleID, error ?: WQLocalized(@"unknown error"), safety.lastPathComponent];
    }
    NSString *commitError = nil;
    NSString *removeError = nil;
    BOOL commitPublished = NO;
    if (!wq_mark_restore_journal_committed(&commitPublished, &commitError) && !commitPublished) {
        wq_log(@"restore recovery for %@: recovered, journal commit failed (%@)", bundleID, commitError);
        return [NSString stringWithFormat:WQLocalized(@"An interrupted restore of %@ was recovered, but its journal could not be committed (%@). It will be checked again at the next launch."),
                bundleID, commitError ?: WQLocalized(@"unknown error")];
    }
    if (!wq_remove_restore_journal(&removeError)) {
        wq_log(@"restore recovery for %@: recovered, cleanup pending (%@)", bundleID, removeError);
        return [NSString stringWithFormat:WQLocalized(@"An interrupted restore of %@ was recovered. Its committed journal will be cleaned up at the next launch (%@)."),
                bundleID, removeError ?: WQLocalized(@"cleanup failed")];
    }
    wq_log(@"restore recovery for %@: OK", bundleID);
    return [NSString stringWithFormat:WQLocalized(@"An interrupted restore of %@ was recovered from its safety backup."), bundleID];
}

// Runs the restore (on the I/O queue) and shows its outcome. When the current
// data can't be copied first because the app keeps writing, nothing was
// changed yet: the user decides whether to go on with a copy taken as it comes.
- (void)runRestore:(WQAppItem *)app from:(NSString *)backup accepting:(NSDictionary<NSString *, NSString *> *)accepted
        tolerating:(BOOL)tolerate
{
    BOOL keptChanging = NO;
    NSString *title = nil, *message = nil;
    wq_restore_backup(app, backup, accepted, tolerate, &keptChanging, NULL, &title, &message);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!keptChanging || tolerate) { [self finish:title message:message]; return; }
        [self setBusy:NO status:nil];
        NSString *body = app.isGroup
            ? WQLocalizedFormat(@"The files in the App Group %@ kept changing, so WQ Files could not make a clean copy of the current data before the restore. Nothing was changed.\n\nClose every app that uses the group and try again. Or restore anyway: the copy of the current data is then taken as it is, and files being written at that moment may be incomplete in it. That copy is only needed to put the current data back.", app.bundleID)
            : WQLocalizedFormat(@"%@ kept changing its files, so WQ Files could not make a clean copy of the current data before the restore. Nothing was changed.\n\nClose the app (swipe it away in the app switcher), wait a moment and try again. Or restore anyway: the copy of the current data is then taken as it is, and files being written at that moment may be incomplete in it. That copy is only needed to put the current data back.", app.name);
        UIAlertController *ask = wq_alert_controller(@"Current Data Keeps Changing", body, UIAlertControllerStyleAlert);
        [ask addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) { [self refreshBackups]; })];
        [ask addAction:wq_alert_action(@"Try Again", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self setBusy:YES status:WQLocalizedFormat(@"Restoring %@…", app.name)];
            dispatch_async(wq_io(), ^{ [self runRestore:app from:backup accepting:accepted tolerating:NO]; });
        })];
        [ask addAction:wq_alert_action(@"Restore Anyway", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
            wq_log(@"restore %@: the user chose to restore although the current data keeps changing", app.bundleID);
            [self setBusy:YES status:WQLocalizedFormat(@"Restoring %@…", app.name)];
            dispatch_async(wq_io(), ^{ [self runRestore:app from:backup accepting:accepted tolerating:YES]; });
        })];
        [self presentViewController:ask animated:YES completion:nil];
    });
}

// The restore itself, for the app's own screens and the Shortcuts action.
// *restored (optional) says whether the app now holds the backup's data.
// *keptChanging (optional): nothing was changed, because the current data
// couldn't be copied while the app kept writing; `tolerateChanging` runs it
// again accepting such a copy, once the user agreed.
static void wq_restore_backup(WQAppItem *app, NSString *backup, NSDictionary<NSString *, NSString *> *accepted,
                              BOOL tolerateChanging, BOOL *keptChanging,
                              BOOL *restored, NSString **title, NSString **message)
{
    if (restored) *restored = NO;
    if (keptChanging) *keptChanging = NO;
    // 1. Validate all typed manifest fields and all required parts before any
    // safety backup, journal, purge, or replacement is allowed.
    NSArray<NSString *> *parts = nil;
    NSDictionary *manifest = nil;
    BOOL verified = NO;
    NSString *error = nil;
    if (!wq_validate_backup(backup, app.bundleID, YES, &parts, &manifest, &verified, &error)) {
        *title = WQLocalized(@"Not restored");
        *message = WQLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.", error ?: WQLocalized(@"invalid manifest"));
        return;
    }
    if (!parts.count) {
        // Restoring nothing would empty the app's Documents and Library.
        // Older versions could save such an empty backup when access failed.
        *title = WQLocalized(@"Not restored");
        *message = verified ? WQLocalized(@"This backup is empty (it was made while WQ Files had no access to the app). Restoring it would delete the app's data, so nothing was changed.")
                            : WQLocalized(@"The legacy backup is empty. Nothing was changed.");
        return;
    }
    if (!wq_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error)) {
        *title = WQLocalized(@"Not restored");
        *message = WQLocalizedFormat(@"The selected app container is no longer safe to use (%@). Nothing was changed.", error);
        return;
    }
    if (wq_restore_journal_refuses(&error)) {
        *title = WQLocalized(@"Not restored");
        *message = WQLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.", error ?: WQLocalized(@"see Log"));
        return;
    }
    // 2. Keep the current data and a durable recovery journal before touching
    // anything, so both ordinary failures and process termination are covered.
    BOOL sourceKeptChanging = NO;
    NSString *safety = wq_make_app_backup_tolerating(app.bundleID, app.container, app.containerDevice, app.containerInode,
                                                      kBackupReasonBeforeRestore, tolerateChanging, &sourceKeptChanging, &error);
    if (!safety) {
        if (keptChanging) *keptChanging = sourceKeptChanging;
        *title = WQLocalized(@"Not restored");
        *message = WQLocalizedFormat(@"The current data couldn't be backed up first (%@). Nothing was changed.", error ?: WQLocalized(@"see Log"));
        return;
    }
    // Copy every part into private staging and verify the exact copies that
    // will be installed before starting a journal or touching live data.
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *staging = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [@"WQAppsRestore-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSError *stageError = nil;
    BOOL staged = [fm createDirectoryAtPath:staging withIntermediateDirectories:NO attributes:nil error:&stageError];
    BOOL activePublished = NO;
    for (NSString *part in parts) {
        if (!staged) break;
        staged = wq_copy_part_and_verify([backup stringByAppendingPathComponent:part],
                                        [staging stringByAppendingPathComponent:part], NULL, &error);
    }
    if (!staged ||
        !wq_validate_backup_hashes_accepting(staging, parts, manifest, accepted, &error) ||
        !wq_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error) ||
        !wq_begin_restore_journal(app, backup, safety, &activePublished, &error)) {
        [fm removeItemAtPath:staging error:nil];
        // An Active journal in place (only its folder sync failed) must not
        // point at a safety backup that is gone: it goes first, and while it
        // can't, the backup stays for the next launch's recovery.
        NSString *journalError = nil;
        BOOL journalGone = !activePublished || wq_remove_restore_journal(&journalError);
        if (!journalGone) wq_log(@"restore %@: the unused Active journal stays (%@)", app.bundleID, journalError);
        // Nothing was touched, so the copy just made is the same as the live
        // data: it is not left behind as a "Before restore" backup.
        NSString *unusedError = nil;
        if (journalGone && !wq_delete_backup(safety, &unusedError))
            wq_log(@"restore %@: couldn't remove the unused before-restore backup %@ (%@)", app.bundleID,
                   safety.lastPathComponent, unusedError);
        *title = WQLocalized(@"Not restored");
        *message = WQLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.",
                                     error ?: stageError.localizedDescription ?: WQLocalized(@"The selected backup changed before restore"));
        return;
    }
    BOOL ok = YES;
    NSDictionary *restorePlan = app.isGroup ? @{ kWQGroupBackupPart: @YES }
        : WQRestorePlan([parts containsObject:@"Documents"], [parts containsObject:@"Library"]);
    // A backup without a checklist (made before manifests) never recorded
    // which parts the app had: a part it lacks is left alone, not emptied.
    BOOL purgeMissing = manifest != nil && WQAppsSupportRestorePurgesMissingPart(manifest[@"Reason"]);
    for (NSString *part in WQAppsSupportBackupParts(app.bundleID)) {
        if (!ok) break;
        NSString *src = [staging stringByAppendingPathComponent:part];
        NSString *dst = wq_part_path(app.container, part);
        if (!wq_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error)) {
            ok = NO;
            break;
        }
        if ([restorePlan[part] boolValue]) {
            // With the user's consent to restore while the app writes, a part
            // that doesn't hold still is not a failure (see wq_install_part).
            BOOL installed = wq_install_part(src, dst, NO, &error);
            if (!installed && tolerateChanging) {
                wq_log(@"restore %@: %@ did not hold still (%@); installing the backup over it", app.bundleID, part, error ?: @"no reason");
                error = nil;
                installed = wq_install_part(src, dst, YES, &error);
            }
            if (!installed) { ok = NO; break; }
        } else if (!purgeMissing) {
            wq_log(@"restore %@: the imported backup holds no %@; the app's %@ is left as it is", app.bundleID, part, part);
        } else if (!wq_empty_part(dst, NO, &error)) {
            if (!tolerateChanging) { ok = NO; break; }
            error = nil;
            (void)wq_empty_part(dst, YES, &error);
        }
    }
    [fm removeItemAtPath:staging error:nil];
    if (ok && !wq_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error))
        ok = NO;
    if (ok) {
        NSString *commitError = nil;
        NSString *removeError = nil;
        BOOL commitPublished = NO;
        BOOL committed = wq_mark_restore_journal_committed(&commitPublished, &commitError);
        WQAppsSupportCommitOutcome outcome = WQAppsSupportCommitOutcomeFor(committed, commitPublished);
        if (outcome != WQAppsSupportCommitRollBack) {
            // Unsure on disk: the journal stays Committed for the next launch
            // to clear, and with it the safety backup (below: removed == NO).
            if (outcome == WQAppsSupportCommitKeepAll)
                wq_log(@"restore %@: journal Committed but its folder sync failed (%@); journal and safety backup kept",
                       app.bundleID, commitError);
            BOOL removed = outcome == WQAppsSupportCommitDone && wq_remove_restore_journal(&removeError);
            if (!removed) wq_log(@"restore %@: journal cleanup pending (%@)", app.bundleID, removeError);
            wq_log(@"restore %@ from %@: OK", app.bundleID, backup.lastPathComponent);
            *title = WQLocalized(@"Restored");
            if (restored) *restored = YES;
            NSString *cleanup = removed ? @"" : WQLocalized(@" The recovery journal is committed and will be cleaned up at the next launch.");
            // Keep Data Before Restore off: the safety backup was only needed
            // while the restore could still fail. Kept while the journal still
            // points at it.
            NSString *discardError = nil;
            if (!wq_keep_before_restore() && removed) {
                if (wq_delete_backup(safety, &discardError)) {
                    wq_log(@"restore %@: removed the before-restore backup %@ (Keep Data Before Restore is off)",
                           app.bundleID, safety.lastPathComponent);
                    *message = app.isGroup
                        ? WQLocalizedFormat(@"The App Group %@ holds the backup's files again. The data from before was not kept (Keep Data Before Restore is off).", app.name)
                        : WQLocalizedFormat(@"Open %@ to use the restored Documents and Library; tmp was not changed. The data from before was not kept (Keep Data Before Restore is off).", app.name);
                    return;
                }
                wq_log(@"restore %@: couldn't remove the before-restore backup %@ (%@)", app.bundleID,
                       safety.lastPathComponent, discardError);
            }
            *message = app.isGroup
                ? WQLocalizedFormat(@"The App Group %@ holds the backup's files again. The data from before is kept as backup %@.%@", app.name, safety.lastPathComponent, cleanup)
                : WQLocalizedFormat(@"Open %@ to use the restored Documents and Library. The data from before is kept as backup %@; tmp was not changed. Keep the app closed during this operation.%@", app.name, safety.lastPathComponent, cleanup);
            return;
        }
        // The journal is still Active. Rolling back is the only safe outcome
        // if it cannot be marked committed, because a completed restore must
        // not be rolled back by the next launch.
        error = WQLocalizedFormat(@"The restore finished, but its recovery journal could not be committed (%@)", commitError);
    }
    wq_log(@"restore %@ from %@: FAILED (%@), rolling back", app.bundleID, backup.lastPathComponent, error);
    NSString *rollbackError = nil;
    BOOL rolledBack = wq_rollback_safety(app.container, app.bundleID, safety,
                                          app.containerDevice, app.containerInode, &rollbackError);
    // Keep the journal when the rollback failed, so the next launch tries the
    // recovery again instead of leaving the app half restored.
    NSString *cleanupError = nil;
    BOOL cleared = NO;
    if (rolledBack) cleared = wq_finish_restore_journal(&cleanupError);
    if (!rolledBack) cleanupError = @"kept for recovery at the next launch";
    wq_log(@"restore %@: rollback %@, journal %@", app.bundleID,
           rolledBack ? @"OK" : @"FAILED", cleared ? @"cleared" : cleanupError);
    *title = WQLocalized(@"Restore failed");
    *message = rolledBack
        ? WQVerbatim(WQLocalizedFormat(@"%@. The previous data was put back.%@", error ?: WQLocalized(@"Some files couldn't be written"),
           cleared ? @"" : WQLocalized(@" Recovery will run again at the next launch because the journal could not be removed.")))
        : WQVerbatim(WQLocalizedFormat(@"%@, and putting the previous data back also failed (%@). It is in backup %@; see the Log.%@",
           error ?: WQLocalized(@"Some files couldn't be written"), rollbackError ?: WQLocalized(@"see Log"), safety.lastPathComponent,
           cleared ? @"" : WQLocalized(@" Recovery will run again at the next launch.")));
}

@end
