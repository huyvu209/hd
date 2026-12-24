//
//  WQAccess.h
//  WQ Files
//
//  File access outside the sandbox through the worse_query technique by
//  Taj C (forcequit), https://github.com/forcequitOS/worse_query,
//  GPL-3.0-or-later. This reimplementation is GPL-3.0-or-later as well.
//

#import <Foundation/Foundation.h>
#import "WQLaunchServices.h"
#import <sys/stat.h>

NS_ASSUME_NONNULL_BEGIN

// The space a file takes on disk, which is what deleting it frees and what
// iOS Settings counts. A sparse file (a disk image, #110) can be far smaller
// on disk than its length (st_size); a tiny file still takes a whole block.
static inline unsigned long long wq_allocated_size(const struct stat *st)
{
    return st->st_blocks > 0 ? (unsigned long long)st->st_blocks * 512ULL : 0;
}

// Log shared with the UI.
void wq_log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

// Which sandbox-escape primitive wq_grant uses (Settings → Troubleshooting).
typedef NS_ENUM(NSInteger, WQAccessRoute) {
    WQAccessRouteAuto = 0,            // hotd0g first (read-write preferred), then worse_query
    WQAccessRoutePreferHotdog = 1,    // hotd0g first, worse_query as fallback (also lists via hotd0g)
    WQAccessRouteWorseQueryOnly = 2,  // worse_query only, never hotd0g
};
WQAccessRoute wq_access_route(void);
void wq_set_access_route(WQAccessRoute route);

// Whether worse_query can work on this device at all: NO before iOS 26,
// without an App Group, or after Apple patched it (iOS 27.3 beta 2+). Where
// it is NO, hotd0g is the only access route and WQ Files lists containers
// directly instead of running a full inode scan.
BOOL wq_worse_query_available(void);
// Whether this iOS build has worse_query at all (iOS 26 up to 27.3 beta 1),
// regardless of the App Group. Where it is NO, hotd0g is the only route and
// it needs no App Group, so a missing one must not be reported as fatal.
BOOL wq_worse_query_supported_os(void);
NSString *wq_log_text(void);

// Picks the app group the signer actually gave us. Nil when there is none.
NSString *_Nullable wq_app_group(void);

// Asks for a sandbox extension covering path (once per path). Returns YES
// when one is held for it.
BOOL wq_grant(NSString *path);
// The reference cfg_grant() step before writing ConfigurationProfiles:
// prefers a read-write token across candidate paths, accepting the first
// usable token as fallback (cfg_push verifies writability with a probe).
BOOL wq_grant_read_write(NSString *path);
// Repairs the token cache (App Group Library/Caches) when another app sharing
// the App Group, or an interrupted run, left it in a state token requests
// refuse. Renames, never deletes. Logs what it did.
BOOL wq_reset_access_cache(NSString *_Nullable *_Nullable errorText);

// Directory listing; asks for access when the plain call is refused. On
// failure errno holds the reason (EACCES/EPERM for a refusal).
NSArray<NSString *> *_Nullable wq_list(NSString *dir, NSString *_Nullable *_Nullable errorText);
// Names one at a time; `each` returns NO to stop. NO if the folder could not
// be listed (or reading it failed partway).
BOOL wq_list_each(NSString *dir, BOOL (^each)(NSString *name));

// Reads a whole file (up to maxBytes; 0 = no limit).
NSData *_Nullable wq_read(NSString *path, NSUInteger maxBytes, NSString *_Nullable *_Nullable errorText);

// A file's identity, size and change timestamps, for optimistic concurrency.
NSDictionary<NSString *, NSNumber *> *_Nullable wq_file_version(NSString *path);

// Overwrites a file in place (same inode, owner and xattrs). The previous
// contents are backed up first, and a failed write attempts to roll back.
// Mutation/backup/rollback use one verified regular-file descriptor and an
// advisory lock where supported. The _if_unchanged forms reject a stale expected
// version before mutation; nil keeps the legacy unconditional behavior. This is
// not an atomic transaction against uncooperative external writers or crashes.
// Backup-storage files cannot be overwritten/deleted through these generic APIs.
BOOL wq_write(NSString *path, NSData *data, NSString *_Nullable *_Nullable errorText);
BOOL wq_write_if_unchanged(NSString *path, NSData *data, NSDictionary<NSString *, NSNumber *> *_Nullable expected,
                           NSString *_Nullable *_Nullable errorText);
// Verifies saved bytes against the intended contents while the descriptor stays
// locked, returning that descriptor's version (never a later pathname sample).
// The returned snapshot still detects later external changes on the next save.
BOOL wq_write_if_unchanged_get_version(NSString *path, NSData *data,
    NSDictionary<NSString *, NSNumber *> *_Nullable expected,
    NSDictionary<NSString *, NSNumber *> *_Nullable *_Nullable savedVersion,
    NSString *_Nullable *_Nullable errorText);

// Same as wq_write / wq_create_file, but streamed from a local file (for large
// files; nothing is held in memory). A failed create leaves no partial file.
BOOL wq_write_from_file(NSString *path, NSString *source, NSString *_Nullable *_Nullable errorText);
// As wq_write_from_file; *backupUnit gets the backup folder (Backups/<stamp>)
// holding the previous contents, so a caller may remove it after success.
BOOL wq_write_from_file_if_unchanged(NSString *path, NSString *source,
                                     NSDictionary<NSString *, NSNumber *> *expected,
                                     NSString *_Nullable *_Nullable errorText);
// As wq_write_from_file_if_unchanged (expected may be nil), also giving the
// backup unit and the backed-up file itself, to write it back on a rollback.
// A unit passed in (*backupUnit set) is joined rather than a new one made:
// the files of one SQLite set go into one unit.
BOOL wq_write_from_file_keeping(NSString *path, NSString *source, NSDictionary *_Nullable expected,
                                NSString *_Nullable *_Nullable backupUnit, NSString *_Nullable *_Nullable backupFile,
                                NSString *_Nullable *_Nullable errorText);
// Import into `dest` (review de650ed): refuses a database whose -wal or
// -journal there holds rows (they would be applied to the incoming file)
// unless the import brings that companion too, and a -wal/-journal beside a
// database that is there but not part of the import. `incoming` holds the
// lowercased names of every file in the import. nil when it may go ahead.
NSString *_Nullable wq_sqlite_import_refusal(NSString *dest, NSSet<NSString *> *incoming);
BOOL wq_write_from_file_with_backup(NSString *path, NSString *source, NSString *_Nullable *_Nullable backupUnit,
                                    NSString *_Nullable *_Nullable errorText);
// Stores the local file `source` in Backups as the previous version of
// `originalPath` (nothing at `originalPath` is touched), inside the unit
// *backupUnit, or a new unit when *backupUnit is nil. For saves whose correct
// "previous version" is not one file's raw bytes: an SQLite database with its
// -wal checkpointed into it, so restoring the unit loses no committed rows.
BOOL wq_backup_local_copy(NSString *originalPath, NSString *source, NSString *_Nullable *_Nonnull backupUnit,
                          NSString *_Nullable *_Nullable errorText);
BOOL wq_create_file_from(NSString *path, NSString *source, NSString *_Nullable *_Nullable errorText);
// Wi-Fi Sharing's Replace Existing Files: overwrites the regular file at path
// with source as wq_write_from_file_if_unchanged does (same inode, owner and
// xattrs; the previous contents go to File Backups). Refuses a database with
// pending -wal/-journal changes. NO with *replaceable = NO when there is no
// regular file at path (nothing, a folder, a link): the caller saves the
// upload under a new name instead.
BOOL wq_replace_file_from(NSString *path, NSString *source, BOOL *replaceable, NSString *_Nullable *_Nullable errorText);
// Streams a regular file into a staged local path, then replaces the destination.
// Same-file aliases are refused; failed streaming leaves the destination intact.
BOOL wq_copy_to_local(NSString *path, NSString *dest, NSString *_Nullable *_Nullable errorText);

// When Unix permissions (not the sandbox) keep this app out of `path`: an
// explanation for the user; nil if the owner and mode allow it.
NSString *_Nullable wq_permission_hint(NSString *path, BOOL forWriting);
// Whether a save could open the file for writing, tried the way a save does
// (in place, through its folder, asking for access when refused) without
// changing anything. nil when it can; otherwise why not (for the Log, not
// localized; the owner-only case returns wq_permission_hint). Blocks: call it off
// the main thread.
NSString *_Nullable wq_write_refusal(NSString *path);

// Whether the owner, group and mode of `st` let this app (uid, gid and its
// supplementary groups) read the item; for folders, read and search. The
// folder lists use it to dim what can't be opened (issue #57).
BOOL wq_stat_readable(const struct stat *st);

// Reads `length` bytes at `offset` (fewer at the end of the file).
NSData *_Nullable wq_read_range(NSString *path, unsigned long long offset, NSUInteger length,
                                NSString *_Nullable *_Nullable errorText);
// Overwrites bytes in place: offset -> replacement bytes. The file keeps its
// size; it is backed up first, and flush/close errors are reported.
BOOL wq_patch(NSString *path, NSDictionary<NSNumber *, NSData *> *runs, NSString *_Nullable *_Nullable errorText);
BOOL wq_patch_if_unchanged(NSString *path, NSDictionary<NSNumber *, NSData *> *runs,
                           NSDictionary<NSString *, NSNumber *> *_Nullable expected, NSString *_Nullable *_Nullable errorText);
BOOL wq_patch_if_unchanged_get_version(NSString *path, NSDictionary<NSNumber *, NSData *> *runs,
    NSDictionary<NSString *, NSNumber *> *_Nullable expected,
    NSDictionary<NSString *, NSNumber *> *_Nullable *_Nullable savedVersion,
    NSString *_Nullable *_Nullable errorText);

// Creates a new file or folder inside dir.
BOOL wq_create_file(NSString *path, NSData *data, NSString *_Nullable *_Nullable errorText);
BOOL wq_create_dir(NSString *path, NSString *_Nullable *_Nullable errorText);

// An item's identity: device, inode and file type, without following a final
// link. Capture it when the user selects an item; the _expecting forms below
// fail with a "changed" error when the path no longer names that object.
NSDictionary<NSString *, NSNumber *> *_Nullable wq_item_identity(NSString *path);
NSDictionary<NSString *, NSNumber *> *wq_identity_for_stat(const struct stat *st);
// A file time with its nanoseconds, as listings show and compare it.
static inline NSDate *wq_date_for_timespec(struct timespec t)
{
    return [NSDate dateWithTimeIntervalSince1970:(double)t.tv_sec + (double)t.tv_nsec / 1e9];
}

// SQLite database sets: "x", "x-wal", "x-shm" and "x-journal" belong together.
// An app with the database open locks x and x-shm but not x-wal, so changing
// any one of them alone while it runs loses data. Writes, replaces and deletes
// refuse every file of a set another process has locked (a readable reason).
// Limits: only a held lock is seen. In WAL mode an open database holds one;
// with a rollback journal it is locked only during a transaction, so an app
// that has it open but idle is not noticed. Sets go by name alone: any file
// ending in -wal, -shm or -journal counts as part of one.
// The base name of a set ("x" for x, x-wal, x-shm, x-journal).
NSString *wq_sqlite_family_base(NSString *name);
BOOL wq_sqlite_is_companion(NSString *name);
// Indices into `paths`: every database before the -wal/-shm/-journal files,
// otherwise in the given order, so a batch can skip the rest of a set whose
// database failed.
NSArray<NSNumber *> *wq_sqlite_family_order(NSArray<NSString *> *paths);
// The name of the first file of path's set (in its folder) that another
// process holds a lock on; nil when none does.
NSString *_Nullable wq_sqlite_family_locked_member(NSString *path);
// Why `name` is not changed when `lockedName` of its set is in use; nil
// when lockedName is nil.
NSString *_Nullable wq_sqlite_family_refusal_text(NSString *name, NSString *_Nullable lockedName);
NSString *_Nullable wq_sqlite_family_refusal(NSString *path);
NSString *_Nullable wq_sqlite_family_pending_refusal(NSString *path);
// Why a file is skipped after `failedName` of its set could not be changed.
NSString *wq_sqlite_family_skipped_text(NSString *failedName);
// Why a file of a SQLite set is not copied: its set has rows in a -wal or a
// hot -journal that aren't in the database yet (a copy would miss them or
// carry them without it). nil when copying it is fine. Grants as needed.
BOOL wq_sqlite_companion_holds_changes(NSString *path, off_t size);
NSString *_Nullable wq_sqlite_copy_refusal(NSString *path);

// A name in dir that nothing uses yet: "Name", "Name 2", … (keeps the
// extension), not in `claimed` (lowercased), which it is added to.
NSString *_Nullable wq_free_name_in(NSString *dir, NSString *name, NSMutableSet<NSString *> *claimed);
// The same, for a file that may be a SQLite database: its -wal, -shm and
// -journal names must be free too, and are claimed with it.
NSString *_Nullable wq_free_family_name_in(NSString *dir, NSString *name, NSMutableSet<NSString *> *claimed);
// Copies files and folders into destDir, each under a free name ("Name 2").
// A SQLite database goes first and its selected -wal/-shm follow under its
// new name; a database with pending rows is refused, and so is a -wal/-shm
// selected without its database (it could attach to another one there).
// `identities` (same order, may be nil) must still match each source.
// Returns how many failed; firstError is the first problem ("name: why"
// for several sources, just "why" for one).
// Replaces `path` with `data` so that it survives a power loss: a temporary
// file is written and fully synced (F_FULLFSYNC), renamed over `path`, and
// the folder synced. NO when any step fails; then `path` may hold either
// version and the caller must treat the write as not done. Because the
// full sync flushes the drive, everything fsynced before is on disk too.
BOOL wq_write_data_durably(NSData *data, NSString *path, NSString *_Nullable *_Nullable errorText);
// As wq_write_data_durably; *published says whether the new contents are in
// place even when NO is returned (the folder sync after the rename failed:
// readers see them now, a power loss may take them back).
BOOL wq_write_data_durably_published(NSData *data, NSString *path, BOOL *_Nullable published,
                                     NSString *_Nullable *_Nullable errorText);
// Fully syncs a folder's entries (after a rename into it). On failure
// *outError (may be NULL) is the open's or the sync's own errno.
BOOL wq_sync_folder(NSString *path, int *_Nullable outError);
// Removes a file this operation itself just created, without a backup, if
// `path` is still that file (identity from right after it was created).
// For taking back part of a SQLite set whose other files failed.
BOOL wq_withdraw_created(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable identity);
NSUInteger wq_copy_batch(NSArray<NSString *> *sources, NSArray *_Nullable identities, NSString *destDir,
                         NSMutableSet<NSString *> *_Nullable claimed, NSString *_Nullable *_Nullable firstError);

// Deletes a file (backed up first) or an empty folder.
BOOL wq_delete(NSString *path, NSString *_Nullable *_Nullable errorText);
BOOL wq_delete_expecting(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                         NSString *_Nullable *_Nullable errorText);
// The file browser's Delete (one item, a selection, Shortcuts): as
// wq_delete_expecting, but an SQLite database takes its -wal, -journal and
// -shm along into the same backup unit, so it is restored whole; a -wal or
// -journal holding rows not yet in its database is refused on its own
// (wq_sqlite_delete_refusal). *alsoDeleted lists the companions that went.
NSString *_Nullable wq_sqlite_delete_refusal(NSString *path);
BOOL wq_delete_set_expecting(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                             NSArray<NSString *> *_Nullable *_Nullable alsoDeleted, NSString *_Nullable *_Nullable errorText);
// Deletes a file or a whole folder. Every regular file is backed up first, all
// into one backup unit (*backupUnit), so Recently Deleted can restore them;
// links and special files are removed without a backup. The folder is walked
// through pinned descriptors: when the selected folder (or one inside it) is
// moved or replaced meanwhile, deleting stops and the new item is not touched.
// Refuses container roots and the folders above them. Stops at the first error
// (what was deleted stays in Backups). Call off the main thread.
BOOL wq_delete_tree(NSString *path, BOOL (^_Nullable cancelled)(void), void (^_Nullable progress)(NSUInteger deleted),
                    NSUInteger *_Nullable deleted, NSString *_Nullable *_Nullable backupUnit, NSString *_Nullable *_Nullable errorText);
BOOL wq_delete_tree_expecting(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                              BOOL (^_Nullable cancelled)(void), void (^_Nullable progress)(NSUInteger deleted),
                              NSUInteger *_Nullable deleted, NSString *_Nullable *_Nullable backupUnit,
                              NSString *_Nullable *_Nullable errorText);
// Whether a folder delete refuses this path (container roots and above).
BOOL wq_is_protected_folder(NSString *path);
typedef NS_ENUM(NSInteger, WQTreeCountState) {
    WQTreeCountExact,        // everything was counted
    WQTreeCountLimited,      // counting stopped at the limit
    WQTreeCountUnreadable,   // some folder or item could not be read
};
typedef struct {
    NSUInteger regular;          // regular files: backed up before deletion
    NSUInteger other;            // links, pipes, sockets, devices: removed without a backup
    unsigned long long bytes;    // size of the regular files
    WQTreeCountState state;
} WQTreeCount;
// What a delete of path would remove (path itself when it is not a folder;
// folders are not counted). Counting stops at `limit` items.
WQTreeCount wq_tree_count(NSString *path, NSUInteger limit);
// YES for a folder that represents one backup unit: a stamp directly under
// the file backup root, or a bundle/date folder directly under the app backup
// root. Used by the backup browser's multi-selection.
BOOL wq_backup_unit_deletable(NSString *path);
// Explicit, user-confirmed removal of one backup unit. Unlike wq_delete, this
// is allowed inside a backup store and removes the whole subtree. No safety
// copy is made.
BOOL wq_delete_backup(NSString *path, NSString *_Nullable *_Nullable errorText);
BOOL wq_rename(NSString *path, NSString *newName, NSString *_Nullable *_Nullable errorText);
BOOL wq_rename_expecting(NSString *path, NSString *newName, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                         NSString *_Nullable *_Nullable errorText);
// Sets the rwx bits (mode & 0777) of a file or folder; setuid, setgid and
// sticky stay. Links and special files are refused, as are backup storage,
// container roots and the folders above them. Only the item's owner (or root)
// may do this, so most system files fail with "Operation not permitted".
// With `identity`, fails when the path no longer names the selected item.
BOOL wq_chmod_expecting(NSString *path, mode_t mode, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                        NSString *_Nullable *_Nullable errorText);
// Moves a file or folder into destDir (same volume), keeping its name. Never
// replaces an existing item; refuses moves into itself and into backups.
BOOL wq_move(NSString *path, NSString *destDir, NSString *_Nullable *_Nullable errorText);
BOOL wq_move_expecting(NSString *path, NSString *destDir, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                       NSString *_Nullable *_Nullable errorText);
// Moves several items into destDir, each by the rules of wq_move_expecting,
// and returns how many did not move (*firstError names the first).
// The files of one SQLite database (its -wal, -shm and -journal) are not
// given a way around those rules for being selected together: a database
// with rows still in its -wal is refused, and once one file of a database
// did not move, the rest of it stays where it is. Moving them one by one
// regardless left a database at the destination without the rows in the
// -wal that stayed behind after a name collision.
NSUInteger wq_move_batch(NSArray<NSString *> *paths, NSArray *_Nullable identities, NSString *destDir,
                         NSString *_Nullable *_Nullable firstError);
// Read-only descriptor for a regular file (asks for access when refused), or -1.
int wq_open_for_reading(NSString *path);

// lstat with access retry. Returns NO if the item does not exist.
BOOL wq_stat(NSString *path, struct stat *st);

// Thread-safe cancellation for expensive filesystem scans.
@interface WQScanCancellation : NSObject
@property (atomic, readonly, getter=isCancelled) BOOL cancelled;
- (void)cancel;
@end

// Discovers direct children of dir by brute-forcing inode numbers with
// fsgetpath (not sandbox-gated), the way KAMUI/bad_query_list do. Needs no
// token on dir. maxInode bounds the scan (0 = up to the newest id on the
// volume); progress is called off the main thread, from several threads.
// Returns absolute child paths, sorted, or nil on failure/cancellation, including
// when the dynamic bound cannot be discovered. No implicit fixed-range fallback.
// With maxInode 0, the App Data, Extensions and Internal Daemons parents are
// scanned together in one pass, reused for 10 minutes (or until
// wq_enumerate_invalidate) and saved: later scans only check the ids created
// since the saved one (a full scan runs weekly). The scan keeps running when
// its caller cancels; concurrent callers wait for that one scan.
// Forget the shared container scan (App Data, Extensions, Internal Daemons),
// so the next wq_enumerate of those scans the ids created since. Call on a
// user's refresh.
void wq_enumerate_invalidate(void);
// NO on iOS 26: there worse_query can't reach System Data, the system groups
// or the App Groups parent folder (only the individual containers).
BOOL wq_system_areas_reachable(void);
// Whether to offer System Data and System Groups: worse_query reaches them
// (wq_system_areas_reachable) and can run, which needs an App Group. Without
// one only hotd0g is used, which never reaches /private/var/containers (#103).
// Reads the entitlement only, so it is cheap on the main thread.
BOOL wq_system_areas_offered(void);
NSArray<NSString *> *_Nullable wq_enumerate(NSString *dir, int64_t maxInode,
                                            WQScanCancellation *_Nullable cancellation,
                                            void (^_Nullable progress)(int64_t done, int64_t total, NSUInteger found));

typedef NS_ENUM(NSInteger, WQMeasureResult) {
    WQMeasureResultMissing,
    WQMeasureResultKnown,
    WQMeasureResultLimited,
    WQMeasureResultCancelled,
};

// Total byte size of regular files below dir. A missing directory is Missing
// (size 0); an unreadable subtree makes the result Limited instead of silently
// undercounting. Grants access when the root cannot be listed.
WQMeasureResult wq_measure_tree(NSString *dir, WQScanCancellation *_Nullable cancellation,
                                unsigned long long *_Nullable bytes);

// Deletes every item *inside* dir (dir itself stays). No backup — for caches.
// Adds freed bytes to *freed. A missing dir counts as done; NO if dir cannot
// be read or listed, ancestry contains links (except canonical /var), the target
// changes, or some items could not be removed. Child links are not followed.
BOOL wq_purge_contents(NSString *dir, unsigned long long *freed);
// Cancellable variant for long cache cleans; returns NO when cancelled.
BOOL wq_purge_contents_cancellable(NSString *dir, unsigned long long *freed,
                                   WQScanCancellation *_Nullable cancellation);
// As wq_purge_contents_cancellable, only when the folder opened at `dir` is
// the object (device, inode) that was scanned; otherwise nothing is removed.
BOOL wq_purge_contents_expecting(NSString *dir, dev_t device, ino_t inode, unsigned long long *_Nullable freed,
                                 WQScanCancellation *_Nullable cancellation);
// Like wq_purge_contents, but leaves a container's own metadata file
// (.com.apple.mobile_container_manager.metadata.plist) directly inside dir in
// place: for emptying an App Group folder, whose identity that file holds.
BOOL wq_purge_contents_keeping_metadata(NSString *dir, unsigned long long *freed);

// Copies every item inside srcDir into dstDir (replacing same-named items).
// Each child is staged/flushed before installation; old children survive failed
// copies. This is not an all-children transaction: callers still own tree rollback.
// Either side may be another app's container. Returns NO if anything failed.
// A container's own metadata file directly inside srcDir is never copied: iOS
// owns it and refuses to create a file with that name.
BOOL wq_copy_contents(NSString *srcDir, NSString *dstDir, NSString *_Nullable *_Nullable errorText);
// Creates the new folder dstDir as a copy of srcDir's contents, all or
// nothing: the items are copied into a private sibling first (never replacing
// anything there), which is renamed to dstDir only when complete and never
// over an existing item. `cancelled` (optional) is checked between items and
// right before publication; a failed or cancelled copy removes the sibling and
// leaves nothing at dstDir. Once it returns YES the copy is published.
BOOL wq_copy_tree_new(NSString *srcDir, NSString *dstDir, BOOL (^_Nullable cancelled)(void),
                      NSString *_Nullable *_Nullable errorText);

// MCM container identifier (bundle or group id) of a container folder.
NSString *_Nullable wq_container_label(NSString *dir);
// Extra source for wq_container_label, tried after the identifier attribute and
// the container-manager table: path (/private/var/...) -> identifier or nil.
// iOS 26: where a full scan takes far too long, the App Data and Extensions
// lists come from this provider (the LaunchServices database). storeHint is a
// database path the scan found, or nil for the remembered one.
// Full scans (every file id; minutes on a well-used device) only start after
// `confirm` returns YES; it's called on a background thread with what is being
// listed, the number of ids and a rough duration. `progress` reports a running
// full scan and its end (finished = YES). Without these hooks no full scan runs.
void wq_set_full_scan_ui(BOOL (*_Nullable confirm)(NSString *what, int64_t ids, double seconds),
                         void (*_Nullable progress)(int64_t done, int64_t total, BOOL finished));
// Stops the running full scan (the scan window's Stop button).
void wq_full_scan_stop(void);
// Whether the last listing failed because a full scan wasn't confirmed.
BOOL wq_full_scan_was_declined(void);
void wq_set_container_list_provider(NSArray<NSString *> *_Nullable (*_Nullable provider)(NSString *_Nullable storeHint));
void wq_set_container_label_resolver(NSString *_Nullable (*_Nullable resolver)(NSString *path));
// App Group folder -> group id, consulted after the metadata plist.
void wq_set_group_label_resolver(NSString *_Nullable (*_Nullable resolver)(NSString *path));

// Backups of overwritten or deleted files, mirrored by original path.
NSString *wq_backup_root(void);
// App backups live in Documents/AppBackups, a sibling of file backups.
NSString *wq_app_backup_root(void);
// YES inside either backup store. Generic create/write/delete/rename must be
// refused there so a backup cannot be recursively backed up or silently
// turned into a different restore source.
BOOL wq_is_backup_storage_path(NSString *path);
NSString *_Nullable wq_backup_original_path(NSString *backupPath);



// Durable directory-by-directory measurement for user-started scan tasks.
// scope is stable (Apps/Clean); taskID changes only for an explicit fresh scan.
// performIO serializes one directory with foreground mutations, yielding between
// directories. Restored byte counts describe measurements taken over time.
WQMeasureResult wq_measure_tree_resumable(NSString *dir, NSString *scope, NSString *taskID,
    WQScanCancellation *_Nullable cancellation, unsigned long long *_Nullable bytes,
    void (^performIO)(void (^work)(void)));

// Cooperative suspension at scan boundaries; never waits on the mutation queue.
void wq_scan_set_paused(BOOL paused);
BOOL wq_scan_wait(WQScanCancellation *_Nullable cancellation);

NS_ASSUME_NONNULL_END
