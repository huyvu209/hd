// Compile the real implementation with temp-only backup storage and test barriers.
// Entitlement stubs guarantee that these fixtures cannot issue sandbox tokens.
#define WQ_ACCESS_TESTING 1
#import "../WQAccess.m"
#include <stdlib.h>
#include <sqlite3.h>
SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) { (void)allocator; return NULL; }
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error)
{ (void)task; (void)entitlement; (void)error; return NULL; }

static void check(BOOL ok, NSString *name)
{
    if (!ok) { fprintf(stderr, "FAIL: %s (errno %d)\n", name.UTF8String, errno); exit(1); }
    printf("PASS: %s\n", name.UTF8String);
}
static NSData *bytes(NSString *text) { return [text dataUsingEncoding:NSUTF8StringEncoding]; }
static void put(NSString *path, NSString *text) { check([bytes(text) writeToFile:path atomically:YES], @"write temp file"); }
static BOOL has(NSString *path, NSString *text) { return [[NSData dataWithContentsOfFile:path] isEqual:bytes(text)]; }
// A WAL database with one committed row that stays in the -wal: closing
// without a checkpoint leaves the row only there, as an app that was killed
// does. `checkpoint` moves it into the database first (an empty -wal stays).
static void sqlite_with_wal_row(NSString *path, BOOL checkpoint)
{
    sqlite3 *db = NULL;
    check(sqlite3_open(path.fileSystemRepresentation, &db) == SQLITE_OK, @"open fixture database");
    sqlite3_db_config(db, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1, NULL);
    int persist = 1;
    sqlite3_file_control(db, NULL, SQLITE_FCNTL_PERSIST_WAL, &persist);
    check(sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;"
                           " CREATE TABLE t(x); INSERT INTO t VALUES (1);", NULL, NULL, NULL) == SQLITE_OK, @"fill fixture database");
    if (checkpoint) sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", NULL, NULL, NULL);
    sqlite3_close(db);
}
// Rows in t as a fresh reader sees them (database and -wal), -1 on error.
static int sqlite_rows(NSString *path)
{
    sqlite3 *db = NULL;
    int rows = -1;
    // No checkpoint on close: counting must not move the -wal's rows into
    // the database. (Read-only can't open a WAL database without its -shm.)
    if (sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK) {
        sqlite3_db_config(db, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1, NULL);
        int persist = 1;
        sqlite3_file_control(db, NULL, SQLITE_FCNTL_PERSIST_WAL, &persist);
        sqlite3_stmt *st = NULL;
        if (sqlite3_prepare_v2(db, "SELECT count(*) FROM t", -1, &st, NULL) == SQLITE_OK && sqlite3_step(st) == SQLITE_ROW)
            rows = sqlite3_column_int(st, 0);
        sqlite3_finalize(st);
    }
    sqlite3_close(db);
    return rows;
}
static NSArray<NSString *> *backups(void)
{
    NSMutableArray *result = [NSMutableArray new];
    for (NSString *rel in [NSFileManager.defaultManager enumeratorAtPath:wq_test_backup_root]) {
        NSString *path = [wq_test_backup_root stringByAppendingPathComponent:rel];
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode)) [result addObject:path];
    }
    return result;
}

int main(void)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = [WQCanonicalVarPath(NSTemporaryDirectory().stringByResolvingSymlinksInPath) stringByAppendingPathComponent:
                          [@"WQAccessMutationTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        check([fm createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:nil], @"create temp fixture");
        wq_test_backup_root = [base stringByAppendingPathComponent:@"Backups"];
        wq_test_app_backup_root = [base stringByAppendingPathComponent:@"AppBackups"];
        @try {
            NSString *file = [base stringByAppendingPathComponent:@"file"];
            NSString *error = nil;
            put(file, @"original");
            NSDictionary *version = wq_file_version(file);
            struct stat identity;
            check(wq_stat(file, &identity), @"capture original identity");
            check(wq_write_if_unchanged(file, bytes(@"new"), version, &error), @"conditional write succeeds");
            check(has(file, @"new") && backups().count == 1, @"overwrite retains durable backup");
            NSString *backup = backups().firstObject;
            check(has(backup, @"original") && [wq_backup_original_path(backup) isEqual:file], @"backup maps to original and contains old bytes");
            struct stat after;
            check(wq_stat(file, &after) && WQSameObject(&identity, &after), @"write keeps inode");
            check(!wq_write_if_unchanged(file, bytes(@"stale"), version, &error) && has(file, @"new"), @"stale version rejects without truncation");
            check(wq_write_from_file(file, backup, &error) && has(file, @"original"), @"existing valid backup restores");
            check(!wq_write_from_file(file, file, &error) && has(file, @"original"), @"streamed self-write rejected");
            check(!wq_write(backup, bytes(@"bad"), &error) && has(backup, @"original"), @"backup storage overwrite refused without recursive backup");
            check(!wq_delete(backup, &error) && has(backup, @"original"), @"backup storage delete refused");
            check(wq_delete(file, &error) && ![fm fileExistsAtPath:file] && backups().count == 3, @"regular delete retains durable backup");

            // Restore without keeping the replaced data: the write reports its
            // backup unit, which can be deleted as a whole.
            NSString *restoreFile = [base stringByAppendingPathComponent:@"restore-target"];
            put(restoreFile, @"current");
            NSString *restoreSource = [base stringByAppendingPathComponent:@"restore-source"];
            put(restoreSource, @"from backup");
            NSUInteger before = backups().count;
            NSString *unit = nil;
            check(wq_write_from_file_with_backup(restoreFile, restoreSource, &unit, &error) && has(restoreFile, @"from backup"),
                  @"restore write succeeds");
            check(unit && [unit.stringByDeletingLastPathComponent isEqual:WQCanonicalVarPath(wq_test_backup_root)] &&
                  wq_backup_unit_deletable(unit) && backups().count == before + 1, @"restore write reports its backup unit");
            check(has([unit stringByAppendingString:WQCanonicalVarPath(restoreFile)], @"current"), @"backup unit holds the replaced contents");
            check(wq_delete_backup(unit, &error) && backups().count == before && has(restoreFile, @"from backup"),
                  @"backup unit of a restore can be removed");
            NSString *noUnit = @"unset";
            check(!wq_write_from_file_with_backup(restoreFile, restoreFile, &noUnit, &error) && noUnit == nil,
                  @"failed restore write reports no unit");

            check(wq_is_backup_storage_path(wq_test_backup_root), @"file backup root is protected");
            check(wq_is_backup_storage_path(wq_test_app_backup_root), @"app backup root is protected");
            NSString *appBackup = [[[wq_test_app_backup_root stringByAppendingPathComponent:@"com.example.app"]
                                    stringByAppendingPathComponent:@"2026-11-09 21.00.00"]
                                   stringByAppendingPathComponent:@"Documents/data"];
            check([fm createDirectoryAtPath:appBackup.stringByDeletingLastPathComponent
                  withIntermediateDirectories:YES attributes:nil error:nil], @"create app backup fixture");
            put(appBackup, @"app backup bytes");
            check(!wq_write(appBackup, bytes(@"bad"), &error) && has(appBackup, @"app backup bytes"), @"app backup overwrite refused");
            check(!wq_delete(appBackup, &error) && has(appBackup, @"app backup bytes"), @"app backup delete refused");
            check(!wq_rename(appBackup, @"renamed", &error) && has(appBackup, @"app backup bytes"), @"app backup rename refused");
            check(!wq_create_file([wq_test_app_backup_root stringByAppendingPathComponent:@"new"], bytes(@"x"), &error), @"app backup create refused");
            check(!wq_create_dir([wq_test_app_backup_root stringByAppendingPathComponent:@"newdir"], &error), @"app backup mkdir refused");
            NSString *appSource = [base stringByAppendingPathComponent:@"app-source"];
            put(appSource, @"source");
            check(!wq_create_file_from([wq_test_app_backup_root stringByAppendingPathComponent:@"copy"], appSource, &error), @"app backup streamed create refused");
            check(!wq_copy_to_local(appSource, [wq_test_app_backup_root stringByAppendingPathComponent:@"export"], &error), @"app backup local copy refused");
            NSString *fileBackupStamp = [wq_test_backup_root stringByAppendingPathComponent:@"2026-11-09 22.10.00"];
            check([fm createDirectoryAtPath:fileBackupStamp withIntermediateDirectories:YES attributes:nil error:nil], @"create file backup fixture");
            put([fileBackupStamp stringByAppendingPathComponent:@"sentinel"], @"backup");
            check(wq_backup_unit_deletable(fileBackupStamp), @"file backup stamp is a deletable unit");
            check(!wq_backup_unit_deletable(wq_test_backup_root), @"file backup root is not a unit");
            check(!wq_backup_unit_deletable([fileBackupStamp stringByAppendingPathComponent:@"sentinel"]), @"file backup contents are not units");
            NSString *fakeUnit = [wq_test_backup_root stringByAppendingPathComponent:@"2026-11-09 22.11.00"];
            put(fakeUnit, @"not a folder");
            check(!wq_backup_unit_deletable(fakeUnit) && !wq_delete_backup(fakeUnit, &error) && [fm fileExistsAtPath:fakeUnit],
                  @"a regular file with a unit name is not a unit (DR-07)");
            NSString *linkUnit = [wq_test_backup_root stringByAppendingPathComponent:@"2026-11-09 22.12.00"];
            check(symlink(fileBackupStamp.fileSystemRepresentation, linkUnit.fileSystemRepresentation) == 0, @"create link unit fixture");
            check(!wq_backup_unit_deletable(linkUnit), @"a link with a unit name is not a unit (DR-07)");
            unlink(linkUnit.fileSystemRepresentation); unlink(fakeUnit.fileSystemRepresentation);
            check(wq_delete_backup(fileBackupStamp, &error) && ![fm fileExistsAtPath:fileBackupStamp], @"explicit file backup deletion succeeds");
            NSString *backupBundle = [wq_test_app_backup_root stringByAppendingPathComponent:@"com.example.app"];
            NSString *backupDate = [backupBundle stringByAppendingPathComponent:@"2026-11-09 22.00.00"];
            check([fm createDirectoryAtPath:backupDate withIntermediateDirectories:YES attributes:nil error:nil], @"create backup date fixture");
            put([backupDate stringByAppendingPathComponent:@"sentinel"], @"backup");
            check(wq_backup_unit_deletable(backupDate), @"app backup date is a deletable unit");
            check(wq_backup_unit_deletable(backupBundle), @"app backup bundle is a deletable unit");
            check(!wq_delete_backup(wq_test_app_backup_root, &error), @"backup root cannot be deleted");
            check(!wq_delete_backup([backupDate stringByAppendingPathComponent:@"sentinel"], &error), @"individual backup files cannot be deleted as a backup");
            check(wq_delete_backup(backupDate, &error) && ![fm fileExistsAtPath:backupDate], @"explicit backup date deletion succeeds");
            check([fm createDirectoryAtPath:[backupBundle stringByAppendingPathComponent:@"2026-11-09 22.00.01"] withIntermediateDirectories:YES attributes:nil error:nil], @"create second backup date");
            check(wq_delete_backup(backupBundle, &error) && ![fm fileExistsAtPath:backupBundle], @"explicit bundle backup deletion succeeds");

            NSString *streamSource = [base stringByAppendingPathComponent:@"stream-source"];
            NSString *streamDest = [base stringByAppendingPathComponent:@"stream-dest"];
            put(streamSource, @"source bytes");
            put(streamDest, @"destination original");
            wq_test_stream_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"ready"] && [path isEqual:streamSource]) {
                    put(streamSource, @"source changed while streaming");
                }
            };
            check(!wq_write_from_file(streamDest, streamSource, &error) && has(streamDest, @"destination original"),
                  @"streamed write rejects a source that changes during the copy");
            wq_test_stream_hook = nil;
            put(streamSource, @"source bytes");
            NSString *streamNew = [base stringByAppendingPathComponent:@"stream-new"];
            wq_test_stream_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"ready"] && [path isEqual:streamSource]) {
                    put(streamSource, @"source changed while streaming");
                }
            };
            check(!wq_create_file_from(streamNew, streamSource, &error) && ![fm fileExistsAtPath:streamNew],
                  @"streamed create removes a partial destination when the source changes");
            wq_test_stream_hook = nil;

            NSString *savedBackupRoot = wq_test_backup_root;
            NSString *blockedBackupRoot = [base stringByAppendingPathComponent:@"blocked-backups"];
            put(blockedBackupRoot, @"not a directory");
            wq_test_backup_root = blockedBackupRoot;
            put(file, @"original");
            NSDictionary *blockedVersion = wq_file_version(file);
            error = nil;
            check(!wq_write_if_unchanged(file, bytes(@"new"), blockedVersion, &error) && has(file, @"original"),
                  @"backup I/O failure refuses the write");
            check([error containsString:@"Backup of the current file failed"], @"backup I/O failure reports a specific reason");
            wq_test_backup_root = savedBackupRoot;

            // Deterministic version change after descriptor verification, before backup.
            put(file, @"original");
            version = wq_file_version(file);
            wq_test_mutation_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"verified"]) put(path, @"concurrent");
            };
            check(!wq_write_if_unchanged(file, bytes(@"bad"), version, &error) && has(file, @"concurrent"), @"write rejects pathname replacement after verification");
            wq_test_mutation_hook = nil;
            put(file, @"original"); version = wq_file_version(file);
            wq_test_mutation_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"backedUp"]) {
                    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_TRUNC);
                    check(fd >= 0 && WQWriteBytes(fd, bytes(@"concurrent")), @"inject uncooperative same-inode write");
                    close(fd);
                }
            };
            check(!wq_patch_if_unchanged(file, @{ @0: bytes(@"bad") }, version, &error) && has(file, @"concurrent"), @"patch rejects same-inode change after backup");
            wq_test_mutation_hook = nil;
            put(file, @"original"); version = wq_file_version(file);
            NSString *detached = [base stringByAppendingPathComponent:@"detached"];
            wq_test_mutation_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"written"]) {
                    check(rename(path.fileSystemRepresentation, detached.fileSystemRepresentation) == 0, @"inject target rename during finish");
                    put(path, @"newer-target");
                }
            };
            check(!wq_write_if_unchanged(file, bytes(@"changed"), version, &error), @"target swap during finish reports failure");
            check(has(file, @"newer-target") && has(detached, @"original"), @"rollback restores only pinned inode, not replacement");
            wq_test_mutation_hook = nil;
            int locked = open(file.fileSystemRepresentation, O_RDWR);
            check(locked >= 0 && flock(locked, LOCK_EX | LOCK_NB) == 0, @"hold cooperating writer lock");
            check(!wq_write(file, bytes(@"bad"), &error) && has(file, @"newer-target"), @"mutation refuses another writer lock");
            close(locked);
            check(wq_patch(file, @{ @0: bytes(@"NEW") }, &error) && has(file, @"NEWer-target"), @"valid patch keeps size and remaining bytes");
            check(!wq_patch(file, @{ @999: bytes(@"bad") }, &error), @"out-of-range patch refused");
            NSString *large = [base stringByAppendingPathComponent:@"large-patch"];
            NSMutableData *largeData = [NSMutableData dataWithLength:300000];
            check([largeData writeToFile:large atomically:YES], @"write large patch fixture");
            check(wq_patch(large, @{ @299999: bytes(@"Z") }, &error), @"large patch verifies only its changed range");
            NSData *largeAfter = [NSData dataWithContentsOfFile:large];
            check(largeAfter.length == 300000 && ((const uint8_t *)largeAfter.bytes)[299999] == 'Z',
                  @"large patch keeps size and writes the final byte");

            NSString *fifo = [base stringByAppendingPathComponent:@"fifo"];
            check(mkfifo(fifo.fileSystemRepresentation, 0600) == 0, @"create temp FIFO");
            check(!wq_read(fifo, 0, &error) && !wq_read_range(fifo, 0, 10, &error), @"FIFO reads return without blocking");
            check(!wq_write(fifo, bytes(@"bad"), &error), @"FIFO write refused");
            check(!wq_read(base, 0, &error), @"directory read refused");
            NSString *link = [base stringByAppendingPathComponent:@"link"];
            check(symlink(file.fileSystemRepresentation, link.fileSystemRepresentation) == 0, @"create final symlink fixture");
            check(!wq_write(link, bytes(@"bad"), &error) && has(file, @"NEWer-target"), @"symlink mutation refused");

            NSString *restricted = [base stringByAppendingPathComponent:@"search-only-parent"];
            check([fm createDirectoryAtPath:restricted withIntermediateDirectories:YES attributes:nil error:nil], @"create search-only parent");
            NSString *restrictedFile = [restricted stringByAppendingPathComponent:@"file"];
            put(restrictedFile, @"restricted original");
            check(chmod(restricted.fileSystemRepresentation, 0111) == 0, @"remove ancestor enumeration permission");
            @try {
                check(wq_write(restrictedFile, bytes(@"restricted new"), &error) && has(restrictedFile, @"restricted new"), @"mutation needs search but not ancestor read-directory rights");
            } @finally { chmod(restricted.fileSystemRepresentation, 0700); }
            check(chmod(restrictedFile.fileSystemRepresentation, 0400) == 0, @"make disposable file read-only");
            check(wq_delete(restrictedFile, &error), @"read-only regular file delete still backs up and succeeds");

            for (NSString *stage in @[@"verified", @"backedUp"]) {
                for (NSNumber *patch in @[@NO, @YES]) {
                    for (NSNumber *replace in @[@NO, @YES]) {
                        put(file, @"original");
                        NSDictionary *snapshot = wq_file_version(file);
                        wq_test_mutation_hook = ^(NSString *point, NSString *path) {
                            if (![point isEqual:stage]) return;
                            if (replace.boolValue) put(path, @"newer");
                            else {
                                int fd = open(path.fileSystemRepresentation, O_WRONLY | O_TRUNC);
                                check(fd >= 0 && WQWriteBytes(fd, bytes(@"newer")), @"inject version-race matrix write");
                                close(fd);
                            }
                        };
                        BOOL changed = patch.boolValue ? wq_patch_if_unchanged(file, @{ @0: bytes(@"bad") }, snapshot, &error)
                                                       : wq_write_if_unchanged(file, bytes(@"bad"), snapshot, &error);
                        check(!changed && has(file, @"newer"), @"write/patch reject inode or version swap at both pre-write barriers");
                        wq_test_mutation_hook = nil;
                    }
                }
            }

            check(WQBackupStampValid(@"20261109-203000-123-11") && WQBackupStampValid(@"20261109-203000"), @"current and historical stamps accepted");
            for (NSString *stamp in @[@"garbage", @"20261109-203000\n", @"20261309-203000-123-1", @"20260230-203000-123-1", @"20261109-253000-123-1", @"20261109-203000-123-0", @"20261109-203000-123-01", @"20261109-203000-123-18446744073709551616"]) {
                check(!WQBackupStampValid(stamp), @"malformed stamp rejected");
            }
            check(!wq_backup_original_path([wq_test_backup_root stringByAppendingPathComponent:@"garbage/private/var/file"]), @"arbitrary stamp cannot supply restore path");
            check(!wq_backup_original_path([wq_test_backup_root stringByAppendingString:@"/20261109-203000-123-1/private/var/../file"]), @"raw traversal restore path rejected");

            NSDictionary *savedVersion = nil;
            put(file, @"original");
            check(wq_write_if_unchanged_get_version(file, bytes(@"first"), wq_file_version(file), &savedVersion, &error), @"verified write returns saved descriptor version");
            check([savedVersion isEqual:wq_file_version(file)] && has(file, @"first"), @"saved write version belongs to verified contents");
            check(wq_write_if_unchanged_get_version(file, bytes(@"second"), savedVersion, &savedVersion, &error), @"repeat write does not require reopening");
            check(wq_patch_if_unchanged_get_version(file, @{ @0: bytes(@"S") }, savedVersion, &savedVersion, &error) && has(file, @"Second"), @"verified patch returns reusable version");
            check(wq_patch_if_unchanged_get_version(file, @{ @1: bytes(@"E") }, savedVersion, &savedVersion, &error) && has(file, @"SEcond"), @"repeat patch does not require reopening");
            NSDictionary *oldSavedVersion = savedVersion;
            put(file, @"external later");
            check(!wq_write_if_unchanged_get_version(file, bytes(@"bad"), oldSavedVersion, &savedVersion, &error) && savedVersion == nil && has(file, @"external later"), @"later external edit rejects old result version");
            for (NSNumber *patch in @[@NO, @YES]) {
                put(file, @"original");
                NSDictionary *snapshot = wq_file_version(file);
                wq_test_mutation_hook = ^(NSString *stage, NSString *path) {
                    if ([stage isEqual:@"written"]) {
                        int fd = open(path.fileSystemRepresentation, O_WRONLY | O_TRUNC);
                        check(fd >= 0 && WQWriteBytes(fd, bytes(@"external")), @"inject post-write concurrent contents");
                        close(fd);
                    }
                };
                BOOL ok = patch.boolValue ? wq_patch_if_unchanged_get_version(file, @{ @0: bytes(@"X") }, snapshot, &savedVersion, &error)
                                         : wq_write_if_unchanged_get_version(file, bytes(@"intended"), snapshot, &savedVersion, &error);
                check(!ok && savedVersion == nil && has(file, @"external"), @"post-write interference is not adopted or rolled back over");
                wq_test_mutation_hook = nil;
            }
            NSString *created = [base stringByAppendingPathComponent:@"created"];
            check(wq_create_file(created, bytes(@"created"), &error) && has(created, @"created"), @"create_file succeeds through a parent descriptor");
            NSString *createdFrom = [base stringByAppendingPathComponent:@"created-from"];
            check(wq_create_file_from(createdFrom, streamSource, &error) && has(createdFrom, @"source changed while streaming"),
                  @"create_file_from succeeds when the source is stable");
            NSString *newDir = [base stringByAppendingPathComponent:@"new-dir"];
            check(wq_create_dir(newDir, &error) && [fm fileExistsAtPath:newDir], @"create_dir succeeds through a parent descriptor");
            put([newDir stringByAppendingPathComponent:@"child"], @"child");
            check(!wq_delete(newDir, &error), @"non-empty folder delete refused");
            check(wq_delete([newDir stringByAppendingPathComponent:@"child"], &error) && wq_delete(newDir, &error),
                  @"empty folder delete succeeds");
            NSString *realDir = [base stringByAppendingPathComponent:@"real-dir"];
            check(wq_create_dir(realDir, &error), @"create real directory fixture");
            NSString *linkDir = [base stringByAppendingPathComponent:@"link-dir"];
            check(symlink(realDir.fileSystemRepresentation, linkDir.fileSystemRepresentation) == 0, @"create symlinked parent fixture");
            check(!wq_create_file([linkDir stringByAppendingPathComponent:@"escaped"], bytes(@"x"), &error) &&
                  ![fm fileExistsAtPath:[realDir stringByAppendingPathComponent:@"escaped"]],
                  @"create_file refuses a symlinked parent");
            check(!wq_create_dir([linkDir stringByAppendingPathComponent:@"escaped-dir"], &error) &&
                  ![fm fileExistsAtPath:[realDir stringByAppendingPathComponent:@"escaped-dir"]],
                  @"create_dir refuses a symlinked parent");
            check(!wq_create_file([base stringByAppendingPathComponent:@"../escaped"], bytes(@"x"), &error),
                  @"create_file rejects traversal grammar");
            check(!wq_delete([base stringByAppendingPathComponent:@"../escaped"], &error),
                  @"delete rejects traversal grammar");
            NSString *targetDir = [base stringByAppendingPathComponent:@"symlink-target"];
            check(wq_create_dir(targetDir, &error), @"create symlink target directory");
            NSString *targetFile = [targetDir stringByAppendingPathComponent:@"target-file"];
            check(wq_create_file(targetFile, bytes(@"target"), &error), @"create symlink target file");
            NSString *dirLink = [base stringByAppendingPathComponent:@"dir-link"];
            check(symlink(targetDir.fileSystemRepresentation, dirLink.fileSystemRepresentation) == 0, @"create directory symlink");
            check(wq_delete(dirLink, &error) && [fm fileExistsAtPath:targetDir] && [fm fileExistsAtPath:targetFile],
                  @"deleting a directory symlink removes only the link");

            // SQLite sets: an app with the database open locks x and x-shm, not x-wal.
            check([wq_sqlite_family_base(@"a.sqlite-wal") isEqual:@"a.sqlite"] && [wq_sqlite_family_base(@"a.sqlite-shm") isEqual:@"a.sqlite"] &&
                  [wq_sqlite_family_base(@"a.db-journal") isEqual:@"a.db"] && [wq_sqlite_family_base(@"a.sqlite") isEqual:@"a.sqlite"] &&
                  [wq_sqlite_family_base(@"-wal") isEqual:@"-wal"], @"SQLite set base names");
            check([wq_sqlite_family_order(@[@"/d/a.sqlite-wal", @"/d/b.txt", @"/d/a.sqlite", @"/d/a.sqlite-shm"])
                   isEqual:@[@1, @2, @0, @3]], @"databases are ordered before their -wal/-shm");
            NSString *liveDir = [base stringByAppendingPathComponent:@"live-db"];
            check([fm createDirectoryAtPath:liveDir withIntermediateDirectories:NO attributes:nil error:nil], @"create SQLite set folder");
            NSString *db = [liveDir stringByAppendingPathComponent:@"analytics.sqlite"];
            NSString *wal = [db stringByAppendingString:@"-wal"], *shm = [db stringByAppendingString:@"-shm"];
            put(db, @"db"); put(wal, @"wal"); put(shm, @"shm");
            NSString *unrelated = [liveDir stringByAppendingPathComponent:@"other.sqlite-wal"];
            put(unrelated, @"other");
            check(wq_sqlite_family_locked_member(wal) == nil && wq_sqlite_family_refusal(db) == nil, @"idle SQLite set is not in use");
            int app = open(db.fileSystemRepresentation, O_RDWR);
            check(app >= 0 && flock(app, LOCK_EX | LOCK_NB) == 0, @"another process holds the database lock");
            check([wq_sqlite_family_locked_member(wal) isEqual:@"analytics.sqlite"], @"the locked member of the set is named");
            error = nil;
            check(!wq_delete(db, &error) && has(db, @"db") &&
                  [error isEqual:WQLocalized(@"Another app is using this file and has locked it. Quit that app and try again.")],
                  @"a locked database is refused with a readable reason, not errno 35");
            error = nil;
            check(!wq_delete(wal, &error) && has(wal, @"wal") && [error containsString:@"analytics.sqlite"] && ![error containsString:@"errno"],
                  @"the unlocked -wal of a database in use is not deleted");
            NSString *replacement = [base stringByAppendingPathComponent:@"replacement-wal"];
            put(replacement, @"new wal");
            check(!wq_write_from_file(wal, replacement, &error) && has(wal, @"wal"), @"the -wal of a database in use is not replaced");
            check(!wq_create_file_from([db stringByAppendingString:@"-journal"], replacement, &error) &&
                  ![fm fileExistsAtPath:[db stringByAppendingString:@"-journal"]], @"no -journal is created next to a database in use");
            error = nil;
            check(!wq_rename(db, @"renamed.sqlite", &error) && has(db, @"db") && error.length,
                  @"a database in use is not renamed away from its -wal");
            NSString *elsewhere = [base stringByAppendingPathComponent:@"live-db-elsewhere"];
            check([fm createDirectoryAtPath:elsewhere withIntermediateDirectories:NO attributes:nil error:nil], @"create move target");
            error = nil;
            check(!wq_move(wal, elsewhere, &error) && has(wal, @"wal") && [error containsString:@"analytics.sqlite"],
                  @"the -wal of a database in use is not moved away");
            check(wq_delete(unrelated, &error) && ![fm fileExistsAtPath:unrelated], @"other sets in the same folder are unaffected");
            check(!wq_delete_tree(liveDir, nil, nil, NULL, NULL, &error) && has(db, @"db") && has(wal, @"wal") && has(shm, @"shm"),
                  @"a folder delete stops before any file of a database in use");
            close(app);
            check(wq_sqlite_family_locked_member(wal) == nil, @"the set is free once the app lets go");
            // Idle, but its -wal still holds rows: neither file moves alone.
            error = nil;
            check(!wq_rename(db, @"renamed.sqlite", &error) && has(db, @"db") && [error containsString:@"analytics.sqlite-wal"],
                  @"an idle database is not renamed away from a nonempty -wal");
            error = nil;
            check(!wq_move(wal, elsewhere, &error) && has(wal, @"wal"), @"a nonempty -wal is not moved away from its database");
            check(wq_sqlite_family_pending_refusal(shm) == nil, @"-shm holds no rows and isn't held back");
            NSString *walCopy = [base stringByAppendingPathComponent:@"wal-copy"];
            [fm copyItemAtPath:wal toPath:walCopy error:nil];
            truncate(wal.fileSystemRepresentation, 0);
            NSString *renamedDb = [liveDir stringByAppendingPathComponent:@"renamed.sqlite"];
            check(wq_rename(db, @"renamed.sqlite", &error) && has(renamedDb, @"db"), @"with an empty -wal the database renames");
            check(wq_rename(renamedDb, @"analytics.sqlite", &error) && has(db, @"db"), @"... and back");
            [fm removeItemAtPath:wal error:nil];
            [fm moveItemAtPath:walCopy toPath:wal error:nil];
            check(wq_delete(wal, &error) && wq_delete(db, &error) && ![fm fileExistsAtPath:wal] && ![fm fileExistsAtPath:db],
                  @"an idle SQLite set is deleted normally");
            NSString *setDb = [liveDir stringByAppendingPathComponent:@"set.sqlite"];
            NSString *setWal = [setDb stringByAppendingString:@"-wal"];
            put(setDb, @"set db"); put(setWal, @"set wal");
            error = nil;
            // Selected together or not, a database with rows in its -wal does
            // not move: file by file, a name collision on the -wal left the
            // database at the destination without those rows.
            NSString *plain = [liveDir stringByAppendingPathComponent:@"plain.txt"];
            put(plain, @"plain");
            NSString *firstFailure = nil;
            NSUInteger notMoved = wq_move_batch(@[setWal, plain, setDb], nil, elsewhere, &firstFailure);
            check(notMoved == 2 && [firstFailure hasPrefix:@"set.sqlite: "], @"a database with rows in its -wal is refused in a batch as well");
            check(has(setDb, @"set db") && has(setWal, @"set wal") &&
                  ![fm fileExistsAtPath:[elsewhere stringByAppendingPathComponent:@"set.sqlite"]] &&
                  ![fm fileExistsAtPath:[elsewhere stringByAppendingPathComponent:@"set.sqlite-wal"]],
                  @"... and both of its files stay where they were");
            check(has([elsewhere stringByAppendingPathComponent:@"plain.txt"], @"plain"), @"... while an unrelated file in the same batch moves");
            // With nothing pending the database moves; a name that is taken
            // for its -wal then leaves only an empty -wal behind.
            truncate(setWal.fileSystemRepresentation, 0);
            NSString *takenWal = [elsewhere stringByAppendingPathComponent:@"set.sqlite-wal"];
            put(takenWal, @"someone else's wal");
            notMoved = wq_move_batch(@[setDb, setWal], nil, elsewhere, &firstFailure);
            check(notMoved == 1 && has([elsewhere stringByAppendingPathComponent:@"set.sqlite"], @"set db") &&
                  has(takenWal, @"someone else's wal") && [fm fileExistsAtPath:setWal],
                  @"a taken -wal name is not replaced and loses no rows: the one left behind is empty");
            [fm removeItemAtPath:takenWal error:nil];
            [fm removeItemAtPath:setWal error:nil];

            // Copy and Duplicate (review Dec 19): a copy of a database must
            // hold its committed rows, or not be made at all.
            NSString *copyDir = [base stringByAppendingPathComponent:@"copy-db"];
            NSString *copyTo = [base stringByAppendingPathComponent:@"copy-db-target"];
            check([fm createDirectoryAtPath:copyDir withIntermediateDirectories:NO attributes:nil error:nil] &&
                  [fm createDirectoryAtPath:copyTo withIntermediateDirectories:NO attributes:nil error:nil], @"create copy folders");
            NSString *cdb = [copyDir stringByAppendingPathComponent:@"notes.sqlite"];
            NSString *cwal = [cdb stringByAppendingString:@"-wal"];
            sqlite_with_wal_row(cdb, NO);
            check(sqlite_rows(cdb) == 1, @"fixture: the row is visible through the -wal");
            NSString *copyError = nil;
            check(wq_copy_batch(@[cdb], nil, copyTo, nil, &copyError) == 1 && [copyError containsString:@"notes.sqlite-wal"] &&
                  ![fm fileExistsAtPath:[copyTo stringByAppendingPathComponent:@"notes.sqlite"]],
                  @"a database whose row is only in its -wal is not copied without it");
            copyError = nil;
            check(wq_copy_batch(@[cwal, cdb], nil, copyTo, nil, &copyError) == 2 &&
                  [fm contentsOfDirectoryAtPath:copyTo error:nil].count == 0,
                  @"... nor when its -wal is selected too (in either order): nothing is copied");
            NSMutableSet *dupClaimed = [NSMutableSet setWithObject:@"notes.sqlite"];
            check(wq_copy_batch(@[cdb], nil, copyDir, dupClaimed, &copyError) == 1 &&
                  ![fm fileExistsAtPath:[copyDir stringByAppendingPathComponent:@"notes 2.sqlite"]],
                  @"Duplicate refuses it the same way");
            check(sqlite_rows(cdb) == 1, @"the source keeps its row");
            // Saved into the database: the copy has the row; its -wal and -shm
            // follow under the database's new name, past taken names.
            [fm removeItemAtPath:cdb error:nil]; [fm removeItemAtPath:cwal error:nil];
            [fm removeItemAtPath:[cdb stringByAppendingString:@"-shm"] error:nil];
            sqlite_with_wal_row(cdb, YES);
            put([copyTo stringByAppendingPathComponent:@"notes.sqlite"], @"someone else's database");
            put([copyTo stringByAppendingPathComponent:@"notes 2.sqlite-wal"], @"someone else's wal");
            NSString *cshm = [cdb stringByAppendingString:@"-shm"];
            NSArray *selection = [fm fileExistsAtPath:cshm] ? @[cshm, cwal, cdb] : @[cwal, cdb];
            copyError = nil;
            check(wq_copy_batch(selection, nil, copyTo, nil, &copyError) == 0, @"a saved database copies with its companions");
            NSString *copied = [copyTo stringByAppendingPathComponent:@"notes 3.sqlite"];
            check([fm fileExistsAtPath:copied] && [fm fileExistsAtPath:[copied stringByAppendingString:@"-wal"]] &&
                  ![fm fileExistsAtPath:[copyTo stringByAppendingPathComponent:@"notes 2.sqlite"]],
                  @"... all under one free name, skipping one whose -wal name is taken");
            check(has([copyTo stringByAppendingPathComponent:@"notes.sqlite"], @"someone else's database") &&
                  has([copyTo stringByAppendingPathComponent:@"notes 2.sqlite-wal"], @"someone else's wal"),
                  @"... without touching what was there");
            check(sqlite_rows(copied) == 1, @"... and the copy, reopened, has the committed row");
            // A -wal without its database could attach to another one there.
            copyError = nil;
            check(wq_copy_batch(@[cwal], nil, copyTo, nil, &copyError) == 1 && [copyError containsString:@"notes.sqlite"],
                  @"a -wal selected without its database is not copied");
            NSMutableSet *dupClaimed2 = [NSMutableSet setWithObject:@"notes.sqlite"];
            check(wq_copy_batch(@[cdb], nil, copyDir, dupClaimed2, &copyError) == 0 &&
                  sqlite_rows([copyDir stringByAppendingPathComponent:@"notes 2.sqlite"]) == 1,
                  @"Duplicate of a saved database works");
            // Restore journal and backup manifest writes (review Dec 19): a
            // failed sync is a failed write, and leaves no temporary file.
            NSString *durable = [copyTo stringByAppendingPathComponent:@"journal.plist"];
            NSString *durableError = nil;
            check(wq_write_data_durably(bytes(@"one"), durable, &durableError) && has(durable, @"one"), @"a durable write lands");
            wq_test_fail_durable_sync = 1;
            check(!wq_write_data_durably(bytes(@"two"), durable, &durableError) && has(durable, @"one"),
                  @"a failed file sync is reported and keeps the old contents");
            wq_test_fail_durable_sync = 2;
            check(!wq_write_data_durably(bytes(@"three"), durable, &durableError),
                  @"a failed folder sync is reported as a failed write");
            check([durableError containsString:@(strerror(EIO))], @"the folder sync's own error is reported");
            // Review of build 142 (D2): which failure it was decides what a
            // restore may do next.
            BOOL published = NO;
            check(!wq_write_data_durably_published(bytes(@"six"), durable, &published, &durableError) && published && has(durable, @"six"),
                  @"a failed folder sync says the new contents are in place");
            wq_test_fail_durable_sync = 1;
            check(!wq_write_data_durably_published(bytes(@"seven"), durable, &published, &durableError) && !published && has(durable, @"six"),
                  @"a failed file sync says nothing was published");
            wq_test_fail_durable_sync = 0;
            check(wq_write_data_durably_published(bytes(@"eight"), durable, &published, &durableError) && published,
                  @"a durable write is published");
            // F_FULLFSYNC: a filesystem that can't do it falls back to fsync;
            // a real error is a failed write, not hidden by the fallback.
            wq_test_fullfsync_errno = ENOTSUP;
            check(wq_write_data_durably(bytes(@"four"), durable, &durableError) && has(durable, @"four"),
                  @"unsupported full sync falls back to fsync");
            wq_test_fullfsync_errno = EIO;
            check(!wq_write_data_durably(bytes(@"five"), durable, &durableError) && has(durable, @"four") &&
                  [durableError containsString:@(strerror(EIO))], @"a full sync I/O error fails the write and is reported");
            wq_test_fullfsync_errno = 0;
            NSArray *leftovers = [[fm contentsOfDirectoryAtPath:copyTo error:nil]
                                  filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF ENDSWITH '.tmp'"]];
            check(leftovers.count == 0, @"... and no temporary file stays behind");
            [fm removeItemAtPath:durable error:nil];
            // Import takes back the new files of a set whose -wal failed.
            NSString *fresh = [copyTo stringByAppendingPathComponent:@"fresh.sqlite"];
            put(fresh, @"fresh");
            NSDictionary *freshIdentity = wq_item_identity(fresh);
            put([copyTo stringByAppendingPathComponent:@"other.txt"], @"other");
            check(!wq_withdraw_created([copyTo stringByAppendingPathComponent:@"other.txt"], freshIdentity) &&
                  has([copyTo stringByAppendingPathComponent:@"other.txt"], @"other"),
                  @"withdrawing leaves a file that isn't the one created");
            check(wq_withdraw_created(fresh, freshIdentity) && ![fm fileExistsAtPath:fresh], @"... and removes the one that is");
            NSMutableSet *familyClaimed = [NSMutableSet new];
            NSString *familyName = wq_free_family_name_in(copyTo, @"notes.sqlite", familyClaimed);
            check([familyName isEqualToString:@"notes 4.sqlite"] && [familyClaimed containsObject:@"notes 4.sqlite-wal"] &&
                  [familyClaimed containsObject:@"notes 4.sqlite-journal"],
                  @"a free database name has its companion names free and claimed too");

            check(wq_enumerate([base stringByAppendingPathComponent:@"absent"], 1, nil, nil) == nil, @"missing enumeration base is failure, not empty success");
            wq_test_volume_limit = 0;
            // hotd0g-only: maxInode 0 lists an accessible folder directly instead
            // of running an inode scan, so the volume probe isn't consulted.
            check(wq_enumerate(base, 0, nil, nil) != nil, @"maxInode 0 lists an accessible folder without an inode scan");
            check(wq_enumerate(base, 1, nil, nil) != nil, @"explicit small bound still supports successful empty enumeration");
            check(wq_enumerate(base, INT64_MAX, nil, nil) == nil, @"overflowing scan bound is rejected before work dispatch");
            wq_test_volume_limit = -1;

            // Permissions: rwx bits only, on the selected file or folder.
            NSString *modeFile = [base stringByAppendingPathComponent:@"mode-file"];
            put(modeFile, @"mode");
            check(chmod(modeFile.fileSystemRepresentation, 0600) == 0, @"prepare mode fixture");
            struct stat modeStat;
            NSDictionary *modeIdentity = wq_item_identity(modeFile);
            check(wq_chmod_expecting(modeFile, 0644, modeIdentity, &error) &&
                  lstat(modeFile.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 07777) == 0644,
                  @"chmod sets the requested bits");
            check(has(modeFile, @"mode"), @"chmod leaves the contents alone");
            check(!wq_chmod_expecting(modeFile, 01644, nil, &error) && !wq_chmod_expecting(modeFile, 04755, nil, &error) &&
                  lstat(modeFile.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 07777) == 0644,
                  @"chmod refuses setuid/sticky requests");
            NSString *modeDir = [base stringByAppendingPathComponent:@"mode-dir"];
            check([fm createDirectoryAtPath:modeDir withIntermediateDirectories:NO attributes:nil error:nil], @"create mode folder");
            check(wq_chmod_expecting(modeDir, 0750, wq_item_identity(modeDir), &error) &&
                  lstat(modeDir.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 0777) == 0750,
                  @"chmod works on folders");
            check(chmod(modeDir.fileSystemRepresentation, 0755) == 0, @"reset mode folder");
            // A different file at the selected path is not touched.
            check([fm removeItemAtPath:modeFile error:nil], @"remove selected mode file");
            put(modeFile, @"other");
            check(chmod(modeFile.fileSystemRepresentation, 0600) == 0, @"prepare replacement mode file");
            error = nil;
            check(!wq_chmod_expecting(modeFile, 0666, modeIdentity, &error) && error.length &&
                  lstat(modeFile.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 0777) == 0600,
                  @"chmod refuses a replaced item");
            NSString *modeLink = [base stringByAppendingPathComponent:@"mode-link"];
            check(symlink(modeFile.fileSystemRepresentation, modeLink.fileSystemRepresentation) == 0, @"create mode link");
            check(!wq_chmod_expecting(modeLink, 0666, nil, &error) &&
                  lstat(modeFile.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 0777) == 0600,
                  @"chmod refuses links and never changes their target");
            NSString *storedBackup = backups().firstObject;
            if (storedBackup) {
                check(lstat(storedBackup.fileSystemRepresentation, &modeStat) == 0, @"inspect backup storage file");
                mode_t storedMode = modeStat.st_mode & 0777;
                check(!wq_chmod_expecting(storedBackup, 0777, nil, &error) &&
                      lstat(storedBackup.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 0777) == storedMode,
                      @"chmod refuses backup storage");
            }

            // Wi-Fi Sharing's Replace Existing Files.
            NSString *replaceDir = [base stringByAppendingPathComponent:@"replace"];
            check([fm createDirectoryAtPath:replaceDir withIntermediateDirectories:NO attributes:nil error:nil], @"create replace fixture");
            NSString *upload = [base stringByAppendingPathComponent:@"upload-bytes"];
            put(upload, @"uploaded");
            NSString *target = [replaceDir stringByAppendingPathComponent:@"notes.txt"];
            put(target, @"original");
            struct stat beforeReplace, afterReplace;
            check(lstat(target.fileSystemRepresentation, &beforeReplace) == 0, @"inspect replace target");
            NSUInteger backupsBefore = backups().count;
            BOOL replaceable = NO;
            error = nil;
            check(wq_replace_file_from(target, upload, &replaceable, &error) && replaceable && has(target, @"uploaded") &&
                  lstat(target.fileSystemRepresentation, &afterReplace) == 0 && afterReplace.st_ino == beforeReplace.st_ino,
                  @"replace overwrites the regular file in place");
            BOOL keptOld = NO;
            for (NSString *backup in backups()) keptOld = keptOld || has(backup, @"original");
            check(backups().count == backupsBefore + 1 && keptOld, @"replace keeps the old contents in File Backups");
            check(has(upload, @"uploaded"), @"replace leaves the upload's own bytes alone");

            NSString *absent = [replaceDir stringByAppendingPathComponent:@"new.txt"];
            check(!wq_replace_file_from(absent, upload, &replaceable, &error) && !replaceable &&
                  ![fm fileExistsAtPath:absent], @"replace with nothing there leaves the name to the caller");
            NSString *folder = [replaceDir stringByAppendingPathComponent:@"folder"];
            check([fm createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil], @"create replace folder");
            put([folder stringByAppendingPathComponent:@"inside"], @"inside");
            check(!wq_replace_file_from(folder, upload, &replaceable, &error) && !replaceable &&
                  has([folder stringByAppendingPathComponent:@"inside"], @"inside"), @"replace never touches a folder");
            NSString *outside = [base stringByAppendingPathComponent:@"outside-target"];
            put(outside, @"outside");
            NSString *replaceLink = [replaceDir stringByAppendingPathComponent:@"link.txt"];
            check(symlink(outside.fileSystemRepresentation, replaceLink.fileSystemRepresentation) == 0, @"create replace link");
            check(!wq_replace_file_from(replaceLink, upload, &replaceable, &error) && !replaceable && has(outside, @"outside"),
                  @"replace never writes through a link");
            NSString *database = [replaceDir stringByAppendingPathComponent:@"data.sqlite"];
            put(database, @"db");
            put([database stringByAppendingString:@"-wal"], @"pending rows");
            error = nil;
            check(!wq_replace_file_from(database, upload, &replaceable, &error) && replaceable && error.length &&
                  has(database, @"db"), @"replace refuses a database with pending -wal changes");

            // A regular file the sandbox lets us read without a token: the
            // first unlink is denied, so delete must ask for the entry's
            // folder and retry (as rename does). A user-immutable flag gives
            // the same EPERM the sandbox would; the test grant clears it.
            NSString *grantDir = [base stringByAppendingPathComponent:@"grant-delete"];
            check([fm createDirectoryAtPath:grantDir withIntermediateDirectories:NO attributes:nil error:nil], @"create grant delete fixture");
            NSString *lockedFile = [grantDir stringByAppendingPathComponent:@"locked.plist"];
            put(lockedFile, @"overlay");
            check(chflags(lockedFile.fileSystemRepresentation, UF_IMMUTABLE) == 0, @"lock file to simulate a sandbox-denied unlink");
            NSMutableArray<NSString *> *grantedPaths = [NSMutableArray new];
            wq_test_grant_hook = ^BOOL(NSString *path) {
                [grantedPaths addObject:path];
                if (![path isEqualToString:grantDir]) return NO;
                chflags(lockedFile.fileSystemRepresentation, 0);   // the grant now lets the unlink through
                return YES;
            };
            error = nil;
            BOOL deleted = wq_delete(lockedFile, &error);
            wq_test_grant_hook = nil;
            check(deleted && ![fm fileExistsAtPath:lockedFile], @"regular delete asks for the folder grant and retries");
            check(grantedPaths.count == 1 && [grantedPaths.firstObject isEqualToString:grantDir], @"... for the file's own folder");

            NSString *grantTree = [base stringByAppendingPathComponent:@"grant-tree"];
            check([fm createDirectoryAtPath:grantTree withIntermediateDirectories:NO attributes:nil error:nil], @"create grant tree fixture");
            NSString *treeFile = [grantTree stringByAppendingPathComponent:@"locked2.plist"];
            put(treeFile, @"overlay2");
            check(chflags(treeFile.fileSystemRepresentation, UF_IMMUTABLE) == 0, @"lock tree file to simulate a sandbox-denied unlink");
            [grantedPaths removeAllObjects];
            wq_test_grant_hook = ^BOOL(NSString *path) {
                [grantedPaths addObject:path];
                if (![path isEqualToString:grantTree]) return NO;
                chflags(treeFile.fileSystemRepresentation, 0);
                return YES;
            };
            error = nil;
            deleted = wq_delete_tree(grantTree, nil, nil, NULL, NULL, &error);
            wq_test_grant_hook = nil;
            check(deleted && ![fm fileExistsAtPath:grantTree], @"folder delete asks for the file's folder grant and retries");
            check(grantedPaths.count == 1 && [grantedPaths.firstObject isEqualToString:grantTree], @"... for the deleted tree folder");

            NSString *refusedFile = [grantDir stringByAppendingPathComponent:@"refused.plist"];
            put(refusedFile, @"overlay3");
            check(chflags(refusedFile.fileSystemRepresentation, UF_IMMUTABLE) == 0, @"lock refused fixture");
            [grantedPaths removeAllObjects];
            wq_test_grant_hook = ^BOOL(NSString *path) { [grantedPaths addObject:path]; return NO; };
            error = nil;
            check(!wq_delete(refusedFile, &error) && [fm fileExistsAtPath:refusedFile] && error.length,
                  @"a refused grant still reports the unlink failure");
            check(grantedPaths.count == 1 && [grantedPaths.firstObject isEqualToString:grantDir], @"... after asking the folder once");
            wq_test_grant_hook = nil;
            chflags(refusedFile.fileSystemRepresentation, 0);
            [fm removeItemAtPath:refusedFile error:nil];
        } @finally {
            wq_test_grant_hook = nil;
            wq_test_mutation_hook = nil;
            wq_test_stream_hook = nil;
            wq_test_backup_root = nil;
            wq_test_app_backup_root = nil;
            wq_test_volume_limit = -1;
            [fm removeItemAtPath:base error:nil];
        }
    }
    return 0;
}
