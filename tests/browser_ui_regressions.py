#!/usr/bin/env python3
"""Static regression checks for UIKit-only browser and sharing paths."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
main = (ROOT / "main.m").read_text()
sharing = (ROOT / "WQSharing.m").read_text()
ui = (ROOT / "WQUI.m").read_text()
header = (ROOT / "WQSharing.h").read_text()
web = (ROOT / "WQWebServer.m").read_text()


def require(text: str, needle: str, label: str) -> None:
    if needle not in text:
        raise AssertionError(f"missing {label}: {needle}")


def forbid(text: str, needle: str, label: str) -> None:
    if needle in text:
        raise AssertionError(f"stale {label}: {needle}")


require(main, "BOOL _scanNeedsRefresh;", "scan refresh state")
require(main, "_scanNeedsRefresh || _lastReloadFinished <= 0", "restart after canceled scan or stale metadata")
require(main, "self->_scanStatus = nil;", "canceled scan status cleanup")
require(main, "self->_scanInFlight = NO;", "scan completion state cleanup")
require(main, "self->_error = (names || childPaths != nil) ? nil", "empty enumeration success")
require(main, "item.isRegular = S_ISREG(st.st_mode);", "regular-file metadata")
require(main, "Only regular files can be viewed.", "special-file view refusal")
require(main, "wq_backup_original_path(item.path)", "typed backup path derivation")
require(main, "initWithPath:wq_backup_root() title:WQLocalizedNullable(@\"File Backups\")", "Backups root navigation")
require(main, "if (!_version)", "nil editor version refusal")
forbid(main, "childPaths.count) ? nil : error", "count-based enumeration success check")
health_present = main.split("- (void)presentPendingHealthFailure", 1)[1].split("// Each set of warnings", 1)[0]
require(health_present, "if (![self healthFailureCanPresent])", "startup failure waits for an idle start screen")
forbid(health_present, "while (host.presentedViewController)", "startup failure presented over open actions")
forbid(main, "wq_backup_root().stringByDeletingLastPathComponent title:@\"Backups\"", "parent-path Backups navigation")
forbid(main, "item.isDir = S_ISDIR(target.st_mode);", "symlink target directory override")
require(main, "WQ Files does not follow symbolic links", "symlink UI contract")
require(main, "latest.bundleID ?: latest.label", "copy identifier uses the identifier")
require(main, "@\"App Backups\"", "App Backups shortcut")
require(main, "wq_delete_backup", "explicit backup management deletion")
require(main, "wq_backup_unit_deletable", "backup units are selectable")
require(main, "@\"Select Backups\"", "backup multi-selection mode")
require(main, "deleteSelectedBackups", "multi-backup deletion action")
require(main, "Selected: %lu. This permanently removes the selection",
        "plural-neutral backup deletion warning")
directory_reload = main.split("- (void)userRefresh\n", 1)[1].split("NSUInteger generation", 1)[0]
if directory_reload.index("[_sizeCancellation cancel]") >= directory_reload.index("wq_folder_size_forget(_path)"):
    raise AssertionError("folder size refresh must cancel before invalidating its cache")
size_store = main.split("static void wq_folder_size_store", 1)[1].split("static void wq_folder_size_forget", 1)[0]
require(size_store, "@synchronized (cache) {\n        if (cancellation.isCancelled) return;",
        "cancelled folder measurements cannot repopulate the cache")
require(web, "NSString *language = WQLanguageInUse();", "browser uses the app's selected language")
require(web, 'lang=\\"%@\\" dir=\\"%@\\"', "browser uses the selected language's text direction")
require(main, "@\"Delete Backup…\"", "single backup deletion action")
shortcuts = (ROOT / "WQShortcuts.m").read_text()
apps = (ROOT / "WQApps.m").read_text()
# Every changing Shortcuts action refuses WQ Files' own container outside
# Documents: a file moved into its tmp was deleted by the launch sweep.
for action in ("copy", "move", "rename", "new_folder", "save", "delete"):
    body = shortcuts.split(f"WQShortcutResult *wq_shortcut_{action}(", 1)[1].split("\nWQShortcutResult *", 1)[0]
    if "wq_shortcut_is_private(" not in body:
        raise AssertionError(f"Shortcuts {action} must refuse WQ Files' own container")
# Copy and Move can take a file out of an app's data: they need the read
# switch as well, before queueing and again on the I/O queue.
for action in ("copy", "move"):
    body = shortcuts.split(f"WQShortcutResult *wq_shortcut_{action}(", 1)[1].split("\nWQShortcutResult *", 1)[0]
    if body.count("wq_shortcut_read_refusal()") != 2:
        raise AssertionError(f"Shortcuts {action} must check Allow Shortcuts to Read Files twice")
access = (ROOT / "WQAccess.m").read_text()
cache = (ROOT / "WQCache.m").read_text()
# "worse_query only" counts only where worse_query can work; the reverse
# condition left folders unopenable where hotd0g is the only route.
require(access, "wq_hotdog_supports(candidate) && (!worsened || route != WQAccessRouteWorseQueryOnly);",
        "wq_grant applies the route preference only where worse_query works")
# hotd0g is tried first for each candidate, worse_query only as its fallback
# (the same structure as hotd0g_wq.py's acquire), and read-write tokens win.
require(access, "int64_t handle = wq_hotdog_token_ex(candidate, &readWrite);",
        "wq_grant asks hotd0g for the token class")
require(access, "int64_t handle = wq_hotdog_grant_handle(key, candidate, &rw);",
        "wq_grant tries hotd0g before worse_query per candidate")
require(access, "static NSArray<NSString *> *wq_grant_candidate_paths(NSString *target)",
        "wq_grant walks candidate paths like hotd0g_wq.py")
require((ROOT / "WQHotdog.m").read_text(), "int64_t wq_hotdog_token_ex(NSString *path, BOOL *outReadWrite)",
        "hotd0g reports whether its token is read-write")
cache_scan = cache.split("for (NSString *c in containers) {", 1)[1].split("WQCacheMeasureDirectory", 1)[0]
if "isEqualToString:ownHome]) continue;" not in cache_scan:
    raise AssertionError("the Cache Cleaner must leave WQ Files' own container out")
restore_action = apps.split("WQShortcutResult *wq_shortcut_restore_backup(", 1)[1].split("\nWQShortcutResult *", 1)[0]
if "manifest[kBackupTakenWhileChanging] isEqual:@YES" not in restore_action:
    raise AssertionError("Shortcuts restore must refuse a copy taken while the app was writing")
# Before iOS 17 the empty state shares the table's background view with the
# new design's backdrop: it must go through the helper that keeps both.
for name, text in (("main.m", main), ("WQApps.m", apps)):
    if "tableView.backgroundView = " in text:
        raise AssertionError(f"{name} sets a table background view directly; use wq_set_table_empty_state")
require(main, "BOOL ownBack = left.count == 1 && left.firstObject.tag == kWQBackActionItemTag;",
        "iOS 15: Home is added next to an editor's own Back button")
hotdog = (ROOT / "WQHotdog.m").read_text()
launch_services = (ROOT / "WQLaunchServices.m").read_text()
# The update banner names a version: with one known, the check runs again
# after minutes, not half a day, and never from a cached answer.
require(main, "NSTimeInterval interval = knownNewer ? 5 * 60 : 12 * 3600;", "a shown update banner is refreshed soon")
require(main, "config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;", "the update check bypasses caches")
# hotd0g: a lost or silent service ends the connection instead of costing a
# timeout per folder, and a stale connection cannot clear the current one.
require(hotdog, "id<WQHDVoiceShortcuts> proxy = [connection remoteObjectProxyWithErrorHandler:", "each resolve has its own error handler")
require(hotdog, "gHDLastConnectFailure = CFAbsoluteTimeGetCurrent();\n            gHDLastConnectDetail = [@\"connection lost: \" stringByAppendingString:reason];\n            // 4097", "a failed resolve drops the connection")
require(hotdog, "if ((__bridge const void *)gConnection == identity) {", "invalidation only clears its own connection")
require(hotdog, "wq_hd_hold_extra(wq_hd_consume_scope(scope), @\"Mobile Documents bootstrap\");", "the bootstrap extension is not leaked")
require(hotdog, "now - gHDLastCarrierAttempt < kWQHDCarrierSearchRetry", "the automatic carrier search is not repeated every few seconds")
require(access, "for (NSNumber *handle in gGrants.allValues) wq_release_handle(handle.longLongValue);", "changing the route drops cached grants")
require(main, ": !wq_worse_query_available() && wq_hotdog_service_refused() ? WQLocalized(", "the restart hint only shows where hotd0g is in use")
require(launch_services, "if (searched) *searched = bestPath != nil || searchedDaemons;", "a store search that found nothing is not repeated at once")
# A backup without a checklist never said which parts the app had: restoring
# it must not empty the part it lacks.
require(apps, "BOOL purgeMissing = manifest != nil && WQAppsSupportRestorePurgesMissingPart(manifest[@\"Reason\"]);",
        "a legacy backup does not empty a part it lacks")
require(apps, "if (_mutating) { [self.refreshControl endRefreshing]; return; }", "pull to refresh waits for a running restore")
require(apps, "_busy = _scanning || _mutating;", "a scan cannot unlock the list under a running restore")
webserver = (ROOT / "WQWebServer.m").read_text()
require(webserver, "NSTimeInterval lockout = WQWebAuthLockout(failures);", "wrong Wi-Fi passwords lead to a lockout")
require(webserver, "if (attempt && blockedFor > 0) {", "a locked-out sign-in is refused before the password is looked at")
for name in ("WQSQLiteViewer.m", "WQSQLiteSave.m"):
    text = (ROOT / name).read_text()
    if "@(sqlite3_errmsg" in text or "@((const char *)" in text:
        raise AssertionError(f"{name}: SQLite text must go through WQSQLiteString (nil for non-UTF-8 bytes)")
require((ROOT / "WQPlistEditor.m").read_text(), "if (shared && !WQPCountNodes(shared, &budget)) {",
        "the plist editor counts values before making the editable copy")
require((ROOT / "WQInspector.m").read_text(), "wq_inspector_plain(plist, 0, &budget, &deep)", "inspectors get a bounded copy of a plist")
require(ui, "wq_alert_not_shown(title, message,", "a message that cannot be shown goes to the Log")
require(main, "- (void)placeFavorites", "Favorites can be placed at the top of the start screen")
require(main, "CGFloat bottom = wq_content_bottom_inset(self);", "the bottom inset follows the tab bar")
# Second batch of review fixes.
require(access, "wq_grants_make_room();\n        gGrants[key] = @(handle);", "a grant is only evicted when a new one is stored")
if access.count("gGrants[key] = @(handle);") != 1:
    raise AssertionError("every grant is stored in one place (wq_grant_store), which makes room first")
require(access, "if (!ok && wq_error_is_refusal(copyError) && wq_grant(src) &&", "a failed copy is retried only after a refusal")
require(access, "if (count.regular + count.other + folders >= limit) { limited = YES; break; }", "folders count toward the tree count limit")
require(access, "if (fchflags(parent, parentStat.st_flags) != 0)", "a folder's lock flags are put back after a purge")
require(access, "rc = fchmod(item, wanted);", "permissions are changed through the checked descriptor")
require(access, "NSMutableData *scratch = [NSMutableData dataWithLength:kWQMeasureBufferSize];", "one measure buffer per walk")
require(apps, "else [self refreshBackups];", "a backup-only action does not rescan every container")
require(apps, "if ([backup[@\"reason\"] isEqual:kBackupReasonBeforeRestore]) continue;", "List App Backups leaves out before-restore copies")
if "wq_backup_listing(backup);\n    BOOL group" in apps:
    raise AssertionError("Compare must read the backup's files, not its recorded list")
require(main, "if (!_sortedAll || sortedBy != _sortedBy) {", "a folder is sorted once, not per search keystroke")
require(main, "dispatch_async(countQueue, ^{", "the Delete count does not run on the shared I/O queue")
syntax = (ROOT / "WQSyntax.m").read_text()
if "^\\\\s*" in syntax:
    raise AssertionError("WQSyntax.m: a line-start rule with \\s* runs over line breaks (quadratic on blank lines)")
require(syntax, "options:NSMatchingReportProgress", "highlighting can be cancelled between matches")
sqlite_save = (ROOT / "WQSQLiteSave.m").read_text()
require(sqlite_save, "original = WQCanonicalVarPath(original);", "a database reached through /var can be saved")
require(webserver, "[_addresses countForObject:address] >= kWQWebMaxPerAddress", "one address cannot take every connection")
require(webserver, "gone = WQWebClientGone(fd);", "a ZIP stops when the browser has left")
# Fixes from the code review of December 12.
require(main, "NSUInteger failed = wq_move_batch(paths, identities, dest, &first);", "multi-select Move goes through wq_move_batch")
if "wq_move_set_member_expecting" in main + access or "wholeSet" in access:
    raise AssertionError("no move may skip the pending -wal check for a selected SQLite set")
if "wq_purge_contents_cancellable(record.path" in cache:
    raise AssertionError("the Cache Cleaner must not empty a target by path alone")
for action in ("clean_caches", "clean_all_caches"):
    if f"wq_shortcut_{action}(" in apps:
        body = apps.split(f"WQShortcutResult *wq_shortcut_{action}(", 1)[1].split("\nWQShortcutResult *", 1)[0]
        if "wq_purge_contents(" in body:
            raise AssertionError(f"Shortcuts {action} must empty the folder it looked at, not a path")
clear = apps.split("- (void)clear:(WQAppItem *)app", 1)[1].split("- (void)confirmClear:", 1)[0]
if clear.count("wq_deleting_allowed()") < 3:
    raise AssertionError("Clear Data re-reads Allow Deleting on the queue and before each part")
if "wq_write_from_file(dest, source, error)" in main:
    raise AssertionError("single-file import must not replace a file whose version is unknown")
require(main, "- (UIViewController<WQUnsavedEditing> *)wq_editorToAskBeforeHomeSkipping:(NSHashTable *)asked",
        "Home and tab reselect ask every screen with unsaved changes, not only the top one")
runner = (ROOT / "tests/run_access_safety_tests.sh").read_text()
require(runner, 'grep -E "^compile_run $test( |\\$)" tests/run_all_tests.sh', "the standalone runner takes its sources from the main suite")
require(main, "shouldSelectViewController:(UIViewController *)viewController",
        "re-tapping a tab asks before leaving an editor with unsaved changes")
require(main, "self.delegate = self;\n    self.tabBar.tintColor", "the tab controller is its own delegate")
require(apps, "installed = wq_install_part(src, dst, YES, &error);",
        "a confirmed restore installs over a part that does not hold still")
require(apps, "BOOL lenient = [safetyManifest[kBackupTakenWhileChanging] isEqual:@YES];",
        "rollback from a copy taken while the app wrote does not require it to hold still")
require(apps, "if (manifest != nil && WQAppsSupportRestorePurgesMissingPart(manifest[@\"Reason\"])) {\n        for (NSString *part in WQAppsSupportBackupParts(bundleID)) {\n            if ([parts containsObject:part]) continue;",
        "compare lists what a restore removes from a part the backup lacks")
require((ROOT / "WQAccess.m").read_text(), "BOOL moved = !error && wq_move_expecting(path, destDir, identity, &error);",
        "Move Here revalidates the picked identity")
require(main, "wq_delete_tree_expecting(path, wq_identity_at(identities, i)", "folder delete revalidates the selected identity")
require(main, "wq_rename_expecting(item.path, name, item.identity", "rename revalidates the listed identity")
favorites = main.split("static NSArray<NSDictionary *> *wq_favorites(void)", 1)[1].split("static NSUInteger wq_favorite_index", 1)[0]
require(favorites, '[entry[@"path"] isKindOfClass:NSString.class]', "stored favorites are type-checked")
require(main, "links or special files (pipes, sockets) are removed without a backup", "delete confirmation discloses unbacked entries")
forbid(main, "wq_tree_count(path, 1000000, &files, &bytes)", "delete count that lumps links with backed-up files")
text_save = main.split("- (void)toggleEdit:", 1)[1].split("- (void)share:", 1)[0]
require(text_save, "wq_write_if_unchanged_get_version", "descriptor-verified text save result")
forbid(text_save, "wq_file_version(", "post-write pathname version adoption")

require(header, "void wq_share_cancel(UIViewController *host);", "share cancellation API")
cache = (ROOT / "WQCache.m").read_text()
require(cache, "_cleanRequiresRescan", "clean requires rescan after a validation failure")
forbid(cache, "_scanLimited", "unused cache scan-limited state")
require(cache, "item.selected = !item.limited", "limited cache rows are not selected")
require(cache, "if (item.crashLogs)", "crash-log context menu branch")
cache_menu = cache.split("contextMenuConfigurationForRowAtIndexPath", 1)[1].split("UIContextMenuConfiguration configurationWithIdentifier", 1)[0]
require(cache_menu, "item.targets.count == 0", "cache menu refuses a row without targets")
require(cache_menu, "item.targets.count != 2", "cache menu refuses an app row with incomplete targets")
cache_excluded = cache.split("- (void)excludedAppsChanged", 1)[1].split("- (void)rebuildVisibleItems", 1)[0]
require(cache_excluded, "_handDeselected containsObject:WQCacheSelectionKey(it)", "re-included app keeps a manual deselection")
require(cache, "NSUInteger appCount = 0;", "cache header excludes crash logs from app count")
require(cache, "self.refreshControl = [UIRefreshControl new];", "cache refresh control")
require(cache, "WQScanTaskChangedNotification", "cache reconnects to application-owned scan state")
forbid(cache, "_lastScanFinished > 600.0", "automatic discard and rescan on appearance")
require(cache, "_cleanCancellation", "cache clean cancellation")
require(cache, "action:@selector(stopClean)", "cache clean stop button")
cache_buttons = cache.split("- (void)updateButtons", 1)[1].split("    if (_scanning || _scanTask.userPaused) {", 1)[0]
require(cache_buttons, "if (_cleaning)", "cache Stop button checked before the scanning state")
cache_refresh = cache.split("- (void)userRefresh", 1)[1].split("- (void)scan\n", 1)[0]
require(cache_refresh, "_refreshAfterClean = YES;", "pull to refresh is queued while cleaning")
cache_scan = cache.split("- (void)scan\n", 1)[1].split("[_scanCancellation cancel];", 1)[0]
require(cache_scan, "if (_cleaning)", "no cache scan starts while cleaning")
require(cache, "[self rescanAfterClean:YES];", "one serialized refresh after cleaning")
require(cache, "Close running apps first.", "cache clean warning")
require(sharing, "__weak UIViewController *weakHost", "weak sharing host")
require(sharing, "preparation.cancelled", "abandoned folder preparation")
require(sharing, "wq_remove_export(outDir)", "abandoned export cleanup")
require(sharing, "Only regular files can be shared.", "special-file share refusal")
require(ui, "presenter.presentedViewController && !presenter.presentedViewController.isBeingDismissed", "validated alert host")
require(sharing, "Share in progress", "share in-flight guard")
require(sharing, "wq_clear_in_flight", "share in-flight cleanup")
require(sharing, "wq_alert_action(@\"Cancel\"", "folder share cancel action")
clear_preparation = sharing.split("static void wq_clear_preparation", 1)[1].split("static BOOL wq_present_share", 1)[0]
require(clear_preparation, "if (!host) return;", "nil weak host association guard")


# Excluding an app took a second tap: the cache of excluded ids was cleared by
# a notification observer that could run after the Apps list or the Cache
# Cleaner had already rebuilt their rows from the same notification.
excluded_setter = ui.split("void wq_set_app_excluded(", 1)[1].split("\n}\n", 1)[0]
require(excluded_setter, "gExcludedIDs = nil;", "exclude cache cleared where the list is written")
if excluded_setter.index("gExcludedIDs = nil;") > excluded_setter.index("postNotificationName:WQExcludedAppsChangedNotification"):
    raise AssertionError("exclude cache must be cleared before WQExcludedAppsChangedNotification is posted")
if excluded_setter.index("wq_excluded_apps()") < excluded_setter.index("@synchronized (WQExcludedAppsChangedNotification)"):
    raise AssertionError("the excluded-apps read-modify-write must be inside the lock")
forbid(ui, "usingBlock:^(NSNotification *__unused n) { generation++; }", "exclude cache cleared by a notification observer")

print("browser UI regression checks: PASS")

# App backups never come out empty because access wasn't there yet, and an
# empty backup is never restored (it would empty the app's data).
apps = (ROOT / "WQApps.m").read_text()
require(apps, "NSArray<NSString *> *top = wq_list(container, &listError);", "backup lists the container before choosing parts")
forbid(apps, "errno == ENOENT) continue;   // the app has none", "part skipped on an ENOENT that may be a missing token")
require(apps, "if (!parts.count) {", "empty backups are refused on restore")
apps_refresh = apps.split("- (void)refreshBackups", 1)[1].split("- (void)setBusy:", 1)[0]
require(apps_refresh, "if (generation != self->_scanGeneration || self->_scanning) {\n                self->_refreshingBackups = NO;", "backup refresh clears its flag on an early return")

# Whole-project review of December 19 (third pass), first batch.
main = (ROOT / "main.m").read_text()
apps = (ROOT / "WQApps.m").read_text()
ui = (ROOT / "WQUI.m").read_text()
web = (ROOT / "WQWebServer.m").read_text()
sqlite_viewer = (ROOT / "WQSQLiteViewer.m").read_text()
unsaved = main.split("static BOOL wq_any_unsaved_editor(void)", 1)[1].split("static BOOL wq_design_switch_allowed", 1)[0]
require(unsaved, "[gWQWindows anyUnsavedEditor]", "the design switch asks the windows behind the one shown")
media = main.split("static void wq_open_media(UINavigationController *nav", 1)[1].split("#pragma mark", 1)[0]
forbid(media, "presenter.presentedViewController == hud", "Preparing is closed through the folder, which presents the search instead")
require(media, "wq_dismiss_hud(hud, finish);", "Preparing is closed through its own presenter")
delete_flow = main.split("the question for %lu item(s) was not asked", 1)[0][-900:]
forbid(delete_flow, "host.presentedViewController ||", "an active search drops the delete question")
require(delete_flow, "wq_presentation_host(host).presentedViewController", "delete question asked over an active search")
forbid(web, 'hasPrefix:[root stringByAppendingString:@"/"]]', "sharing / serves nothing below it")
forbid(ui, "batch = wanted.array;", "icon batch is a live view of the set that is cleared next")
if apps.count("!wq_validate_backup_hashes(safety, parts, safetyManifest, error)) return NO;") != 1:
    raise AssertionError("rollback hashes the safety backup exactly once")
clean_all = apps.split("WQShortcutResult *wq_shortcut_clean_all_caches(void)", 1)[1].split("WQShortcutResult *wq_shortcut_backup_app", 1)[0]
if clean_all.count("wq_shortcut_refusal(YES)") < 2:
    raise AssertionError("Clean All Caches reads its switches again for each app")
require(sqlite_viewer, "if (!self->_rows.count) { self->_error = error; self->_done = YES; }", "a stopped page keeps the rows already shown")
require(sqlite_viewer, "_rows.count && !_pageStopped) [self loadMore];", "a stopped page is not started again by the reload")

print("December 19 third-pass checks: PASS")

# Whole-project review of December 19 (third pass), second batch.
import re as _re
main = (ROOT / "main.m").read_text()
apps = (ROOT / "WQApps.m").read_text()
web = (ROOT / "WQWebServer.m").read_text()
access = (ROOT / "WQAccess.m").read_text()
trash = (ROOT / "WQTrash.m").read_text()
sqlite_save = (ROOT / "WQSQLiteSave.m").read_text()
shortcuts = (ROOT / "WQShortcuts.m").read_text()
hotdog = (ROOT / "WQHotdog.m").read_text()
launch_services = (ROOT / "WQLaunchServices.m").read_text()
# SQLite sets: one rule for what holds rows, -journal restored like -wal.
for label, text in (("WQAccess.m", access), ("WQSQLiteSave.m", sqlite_save)):
    if _re.search(r"S_ISREG\((?:st|cs)\.st_mode\) && (?:st|cs)\.st_size > 0\)\s*\n\s*return WQLocalizedFormat\(@\"Not ", text):
        raise AssertionError(f"{label}: a companion's size alone decides whether it holds rows")
require(sqlite_save, 'return @[@"-wal", @"-journal", @"-shm"];', "restore resets -journal like -wal")
require(sqlite_save, "if (!wq_sqlite_backup_is_set(backup)) return YES;", "restore agrees with delete on what a SQLite set is")
forbid(trash, '[name hasSuffix:@"-wal"] || [name hasSuffix:@"-shm"]', "Recently Deleted hides companions by suffix")
require(trash, "wq_sqlite_import_refusal(item.originalPath, [NSSet set])", "a lone -wal is not restored beside another database")
if shortcuts.count("wq_sqlite_import_refusal(") < 2 or "wq_sqlite_family_pending_refusal(wanted)" not in shortcuts or "wq_sqlite_copy_refusal(path)" not in shortcuts:
    raise AssertionError("Shortcuts copy and save keep the app's SQLite guards")
require(web, "wq_sqlite_import_refusal([dir stringByAppendingPathComponent:name], [NSSet set])", "Wi-Fi upload keeps the import guard")
# Apps
forbid(apps, "_mutating = busy && !_scanning;", "a mutation started during a scan is not marked")
require(apps, "gAppScanWatched != cancellation) return;", "an older scan's watchdog ends")
forbid(apps, "generation:taskGeneration];\n                [self.tableView reloadData];", "two reloads per measured app")
require(apps, "if (buttonState != _shownButtonState || resultChanged) {", "bar buttons rebuilt only when they change")
# Windows
exists = main.split("static BOOL wq_window_folder_exists(NSString *path)", 1)[1].split("\n}", 1)[0]
require(exists, "errno == ENOENT || errno == ENOTDIR", "a window's folders are cut only when they are gone")
manager = main.split("@implementation WQWindowManager", 1)[1].split("\n@end", 1)[0]
forbid(manager, "dispatch_async(wq_io(), ^{\n        NSArray<NSDictionary *> *kept = WQWindowFoldersExisting", "window switch waits behind the file queue")
require(manager, "generation != strongSelf->_switchGeneration", "a window built for an older tap is not shown")
require(manager, "NSArray<NSDictionary *> *folders = wq_window_shown(nav);\n    if (_restorePending && window == _list.currentWindow) {\n        // Log, Settings or another list opened during the access check is\n        // not a folder: the saved screens still come back, or stay saved.\n        if (!folders.count) return;", "Log or Settings during the check keeps the folders to reopen")
require(main, "- (void)setSelectedIndex:(NSUInteger)selectedIndex\n{\n    [super setSelectedIndex:selectedIndex];\n    [_windows tabSelected];", "a tab selected in code stays with its window")
require(manager, "format.scale = MIN(1.0, 400.0 / MAX(view.bounds.size.width, 1.0));", "window pictures are card sized")
# hotd0g
lost = hotdog.split("resolveBookmarkData failed (%@); dropping the connection", 1)[1].split("return NO;", 1)[0]
require(lost, "if (current) {\n            gProxy = nil;\n            gConnection = nil;\n            gHDConnected = NO;", "only the connection in use marks the route failed")
require(hotdog, "BOOL ok = wq_hd_carrier_search(outBM, outBlob);\n    [searching unlock];", "callers wait for a carrier search under way")
require(hotdog, "if (!ok && code != -1001) {", "no second and third wait after a timeout")
# Wi-Fi lockout, Shortcuts own Library
require(web, "_peerBlockedUntil[peer] = @(CFAbsoluteTimeGetCurrent() + lockout);", "wrong passwords block the guessing address")
for action in ('[@"list "', '[@"get "'):
    before = shortcuts.split(f"return wq_shortcut_perform({action}", 1)[0][-260:]
    require(before, "wq_shortcut_is_private(", "reading actions stay out of WQ Files' own Library")
# Performance
require(main, "if (!asked) [blocks addObject:[arrived copy]];", "one thumbnail callback per screen and picture")
require(launch_services, "if (now >= validatedAt && now - validatedAt < 1.0) return;", "the names store is not re-read for every lookup")
# Translations
serbian = (ROOT / "sr.lproj" / "Localizable.strings").read_text() + (ROOT / "sr.lproj" / "Localizable.stringsdict").read_text()
if _re.search("[\u0400-\u04FF]", serbian):
    raise AssertionError("sr is a Latin table: no Cyrillic values")
for table in sorted(ROOT.glob("*.lproj/Localizable.strings")):
    language = table.parent.name
    if language in ("en.lproj", "fil.lproj"):
        continue
    for key, value in _re.findall(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";', table.read_text(), _re.M):
        if "On My iPhone" in value:
            raise AssertionError(f"{language}: On My iPhone left in English in: {key[:50]}")
    if '"Home.Button"' in table.read_text():
        raise AssertionError(f"{language}: dead key Home.Button")

print("December 19 third-pass checks, second batch: PASS")

# The backup actions put an app's data where the Files app shows it: they
# need Allow Shortcuts to Read Files like Copy and Move, before queuing and
# again on the queue.
apps = (ROOT / "WQApps.m").read_text()
swift = (ROOT / "WQShortcuts.swift").read_text()
for name in ("wq_shortcut_backup_app", "wq_shortcut_backup_group"):
    body = apps.split(f"WQShortcutResult *{name}(", 1)[1].split("\n}\n", 1)[0]
    if body.count("wq_shortcut_read_refusal()") != 2:
        raise AssertionError(f"{name} needs the Read switch, before queuing and on the queue")
for title in ('"Back Up App Data"', '"Back Up App Group"'):
    described = swift.split(f"static let title: LocalizedStringResource = {title}", 1)[1].split("IntentDescription(", 1)[1][:420]
    require(described, "Needs Allow Shortcuts to Read Files + Allow Shortcuts to Change Files", f"{title} names both switches")

print("backup actions need the Read switch: PASS")

# Third pass, third batch: the smaller items.
main = (ROOT / "main.m").read_text()
access = (ROOT / "WQAccess.m").read_text()
hotdog = (ROOT / "WQHotdog.m").read_text()
sqlite_viewer = (ROOT / "WQSQLiteViewer.m").read_text()
backup_fd = access.split("fclonefileat(fd, parent, name, 0) == 0", 1)[1].split("NSString *wq_backup_original_path", 1)[0]
if "if (!ok) unlinkat(parent, name, 0);" in backup_fd:
    raise AssertionError("a backup name that was already taken is unlinked")
require(hotdog, "memo[@(oldOff)] = (id)kCFNull;   // being emitted", "a bookmark array that names itself is refused")
require(hotdog, "[gHDKnownInodes removeObjectForKey:canonical];", "a folder id that no longer opens is forgotten")
require((ROOT / "WQScanJournal.h").read_text(), '[key hasPrefix:@"task-result:"]) continue;', "finished scan results are not pruned")
require((ROOT / "WQArchive.m").read_text(), "if (st && (uint64_t)st->st_size >= kWQZipMax32) return wq_zip_too_big(w);", "a file too large for a ZIP is refused before it is read")
require(sqlite_viewer, "if (!missing) return;", "tables are counted once")
require(sqlite_viewer, "[_counting cancel];\n    [self.navigationController pushViewController:rows animated:YES];", "opening a table stops the counting ahead of it")
forbid(sqlite_viewer, "(strongSelf->_pageCancel != page && strongSelf->_exportCancel != export)", "Stop appears for a page that only just started")
forbid((ROOT / "WQInspector.m").read_text(), 'containsString:@"terminated"]', "any error with the word terminated reads as a timeout")
require(main, "self.interactiveContentPopGestureRecognizer.enabled = ![vc conformsToProtocol:@protocol(WQUnsavedEditing)];", "the iOS 26 full-screen back swipe is off on editors")
forbid(main, "waiting.presentingViewController ?: host", "the carrier test dismisses its host")
require(main, 'completion:^{ [defaults setObject:key forKey:@"WQHealthWarned"]; }', "a warning counts as shown once it is on screen")
require((ROOT / "WQWebServer.m").read_text(), "time(NULL) - ls.st_mtime > 3600", "leftovers of interrupted uploads are removed")

print("December 19 third-pass checks, third batch: PASS")

# Third pass, fourth batch: the items that were still open.
apps = (ROOT / "WQApps.m").read_text()
access = (ROOT / "WQAccess.m").read_text()
require(access, "if (strlen(dest.fileSystemRepresentation) >= PATH_MAX) {", "no backup is made at a path that can't be opened again")
require(apps, "wq_compare_backup_with_live(path, app.bundleID, app.container,\n            ^BOOL{ return stop.isCancelled; },", "a comparison can be stopped")
if apps.count("[self showStop]") != 3:
    raise AssertionError("Compare and both App Group lookups show Stop")
require(apps, "wq_measure_tree(folder, stopMeasuring, &bytes)", "measuring an App Group can be stopped")
require(apps, "return wq_has_usable_backup(a.backups);", "Backed Up lists apps with a backup that can be restored")
require(apps, "BOOL hasBackup = wq_has_usable_backup(app.backups);", "an invalid backup doesn't mark the app as backed up")
require((ROOT / "WQLaunchServices.m").read_text(), '@"com.apple.Home": @"Home (Apple’s app)"', "Apple's Home app has its own name, apart from the Home tab")

print("December 19 third-pass checks, fourth batch: PASS")

# Review of build 142
viewer = (ROOT / "WQSQLiteViewer.m").read_text()
stop_timer = viewer.split("- (void)showStopAfterDelay", 1)[1].split("\n}\n", 1)[0]
if stop_timer.index("if (!strongSelf) return;") > stop_timer.index("strongSelf->"):
    raise AssertionError("the Stop timer reads the table's ivars before checking it is still there")
require(main, "NSDictionary *legacy = !saved && reopen ? WQWindowFolderEntry([defaults dictionaryForKey:kWQLastFolderPref]) : nil;",
        "the first launch with windows keeps the last folder")
require(cache, "wq_cache_custom_target_set_auto_select(item.bundleID ?: @\"\", item.customRelative ?: @\"\", on);\n    if (item.customAutoSelect != on) {",
        "Select Automatically off is seen by the change notice before the row changes")
require(apps, "if (stop.isCancelled) return;   // stopped by hand", "a finished compare after Stop is not shown")
require(apps, "WQAppsSupportCompareListingWithTree(@{}, live, cancelled,", "Stop reaches a live part the backup doesn't hold")
require(apps, "BOOL empty = valid && !parts.count;", "an empty backup does not count as a backup")
require(main, "return wq_apps_backed_up_ids();", "the folder browser's Backed Up uses the Apps rule")
# SQLite sets (review of build 142, D1/D3/D4)
set_delete = access.split("BOOL wq_delete_set_expecting(", 1)[1].split("\n}\n", 1)[0]
if set_delete.find("wq_mutation_backup_into(member") < 0 or set_delete.find("wq_unlinkat_granted(") < set_delete.find("wq_mutation_backup_into(member"):
    raise AssertionError("a SQLite set is backed up whole before any of it is removed")
forbid(set_delete, "wq_delete_regular(path, &st, stamp", "the database is not removed before its companions are backed up")
require(main, "NSString *backupFile = nil, *unit = setUnits[set];", "Replace All keeps a set's replaced files in one unit")
require(sqlite_save, "wq_sqlite_restore_sidecars_into(original, backup, mainUnit, sideUnits, error)", "a set restore keeps what it replaced in one unit")
require(main, "BOOL leftover = !exists && wq_sqlite_import_refusal(dest, incoming) != nil;", "a single import beside a left-over -wal gets a free name")
# App Restore journal (review of build 142, D2)
require(apps, "WQAppsSupportCommitOutcome outcome = WQAppsSupportCommitOutcomeFor(committed, commitPublished);\n        if (outcome != WQAppsSupportCommitRollBack) {",
        "a journal already Committed in place is never followed by a rollback")
require(apps, "BOOL journalGone = !activePublished || wq_remove_restore_journal(&journalError);",
        "an Active journal left in place keeps its safety backup")
require(main, "if (!screen) return entry[@\"titleKey\"] ? WQLocalized(entry[@\"titleKey\"]) : entry[@\"title\"];", "a window's built-in place is named in today's language")
require(main, "title:entry[@\"titleKey\"] ? WQLocalized(entry[@\"titleKey\"]) : entry[@\"title\"]];", "a rebuilt built-in folder gets today's name")
# Window switcher text size (review of build 142, A3)
card = main.split("@implementation WQWindowCardCell", 1)[1].split("@end", 1)[0]
if card.count("adjustsFontForContentSizeCategory = YES") < 2:
    raise AssertionError("window card labels follow a text-size change")
require(main, "name:UIContentSizeCategoryDidChangeNotification object:nil];\n", "the switcher measures its cards again after a text-size change")
# Favorites order (issue #123) and Minimal's Favorites rows
require(main, "- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to\n{\n    if (!wq_move_favorite(", "Favorites can be reordered and the order is saved")
require(main, "BOOL rows = _homeLayout == WQHomeLayoutMinimal;", "Minimal shows Favorites as rows like Containers")
