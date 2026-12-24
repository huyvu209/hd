//
//  WQHideMDM.m
//  WQ Files
//
//  See WQHideMDM.h. The heavy lifting (hotd0g grants, in-place writes with
//  backup, creating files and folders in other apps' areas) is WQAccess's,
//  so this file only finds the bundled clean copy, unpacks it locally and
//  copies its files one by one into the ConfigurationProfiles system group.
//

#import "WQHideMDM.h"
#import "WQAccess.h"
#import "WQArchive.h"
#import "WQHotdog.h"
#import <sys/stat.h>

NSString *const kWQHideMDMTargetRoot =
    @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles/Library/ConfigurationProfiles";

static NSString *const kWQHideMDMTopFolder = @"ConfigurationProfiles";
static NSString *const kWQHideMDMZipName = @"ConfigurationProfiles";
// The clean folder is about 30 KB; anything near this is not the template.
static const unsigned long long kWQHideMDMMaxUnpackedBytes = 64ULL * 1024 * 1024;

// Makes every folder from the target root down to `dir` (inclusive) exist.
// `relDir` is a relative path inside the target root; "" means the root.
static BOOL wq_hidemdm_ensure_dir(NSString *relDir, NSString *_Nullable *_Nullable errorText)
{
    NSString *cur = kWQHideMDMTargetRoot;
    NSArray<NSString *> *parts = relDir.length ? relDir.pathComponents : @[];
    for (NSString *part in parts) {
        cur = [cur stringByAppendingPathComponent:part];
        struct stat st;
        if (wq_stat(cur, &st)) {
            if (!S_ISDIR(st.st_mode)) {
                if (errorText) *errorText = [NSString stringWithFormat:@"%@ exists but is not a folder", cur];
                return NO;
            }
            continue;
        }
        NSString *err = nil;
        if (!wq_create_dir(cur, &err)) {
            if (errorText) *errorText = [NSString stringWithFormat:@"%@: %@", cur, err ?: @"could not create folder"];
            return NO;
        }
    }
    return YES;
}

BOOL wq_hidemdm_restore(NSUInteger *written, NSString **errorText)
{
    if (written) *written = 0;
    NSString *zip = [NSBundle.mainBundle pathForResource:kWQHideMDMZipName ofType:@"zip"];
    if (!zip) {
        NSString *msg = @"ConfigurationProfiles.zip is missing from the app bundle";
        wq_log(@"hidemdm: %@", msg);
        if (errorText) *errorText = msg;
        return NO;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"wq-hidemdm-%@", NSUUID.UUID.UUIDString]];
    if (![fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil]) {
        NSString *msg = @"Could not create a temporary folder";
        wq_log(@"hidemdm: %@", msg);
        if (errorText) *errorText = msg;
        return NO;
    }

    BOOL ok = NO;
    NSString *failure = nil;
    NSUInteger done = 0, failed = 0;

    NSUInteger unpacked = 0, skipped = 0;
    NSString *extractError = nil;
    if (!wq_zip_extract(zip, tmp, wq_archive_posix_io(), kWQHideMDMMaxUnpackedBytes, nil, nil,
                        &unpacked, &skipped, &extractError)) {
        failure = extractError.length ? extractError : @"Could not unpack ConfigurationProfiles.zip";
    } else {
        NSString *srcRoot = [tmp stringByAppendingPathComponent:kWQHideMDMTopFolder];
        BOOL isDir = NO;
        if (!([fm fileExistsAtPath:srcRoot isDirectory:&isDir] && isDir)) {
            failure = @"ConfigurationProfiles.zip has no ConfigurationProfiles folder";
        } else if (!wq_grant_read_write(kWQHideMDMTargetRoot)) {
            failure = [NSString stringWithFormat:
                       @"hotd0g did not grant access to ConfigurationProfiles (%@)",
                       wq_hotdog_status() ?: @"unknown"];
            wq_log(@"hidemdm: %@", failure);
        } else {
            // hotd0g_wq.py's cfg_push writability check: probe the folder with
            // a real create/remove instead of trusting the token class. This
            // also catches a read-only token before the first file fails EPERM.
            NSString *probe = [kWQHideMDMTargetRoot stringByAppendingPathComponent:
                               [NSString stringWithFormat:@".wq_cfg_write_probe_%d", getpid()]];
            int probeFD = open(probe.fileSystemRepresentation,
                               O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
            BOOL writable = probeFD >= 0;
            int probeErr = writable ? 0 : errno;
            if (writable) {
                close(probeFD);
                unlink(probe.fileSystemRepresentation);
            }
            if (!writable) {
                failure = [NSString stringWithFormat:
                           @"ConfigurationProfiles is not writable: %s (errno %d)",
                           strerror(probeErr), probeErr];
                wq_log(@"hidemdm: %@", failure);
            } else {
            NSArray<NSString *> *entries = [fm subpathsAtPath:srcRoot] ?: @[];
            entries = [entries sortedArrayUsingSelector:@selector(compare:)];
            wq_log(@"hidemdm: %lu entries in the clean copy, target %@", (unsigned long)entries.count, kWQHideMDMTargetRoot);
            for (NSString *rel in entries) {
                if (failed) break;
                NSString *src = [srcRoot stringByAppendingPathComponent:rel];
                struct stat srcSt;
                if (lstat(src.fileSystemRepresentation, &srcSt) != 0) {
                    failure = [NSString stringWithFormat:@"%@: cannot read the clean copy (%s)", rel, strerror(errno)];
                    failed++;
                    break;
                }
                if (S_ISDIR(srcSt.st_mode)) continue;
                if (!S_ISREG(srcSt.st_mode)) {
                    // The clean template holds regular files only; never write links or special files.
                    wq_log(@"hidemdm: skipping %@ (not a regular file)", rel);
                    continue;
                }
                NSString *relDir = rel.stringByDeletingLastPathComponent;
                if (relDir.length == 0 || [relDir isEqualToString:@"."]) relDir = @"";
                NSString *dirErr = nil;
                if (!wq_hidemdm_ensure_dir(relDir, &dirErr)) {
                    failure = dirErr ?: [NSString stringWithFormat:@"%@: cannot create folder", rel];
                    failed++;
                    break;
                }
                NSString *dst = [kWQHideMDMTargetRoot stringByAppendingPathComponent:rel];
                struct stat dstSt;
                BOOL exists = wq_stat(dst, &dstSt);
                NSString *err = nil;
                BOOL wrote;
                if (exists && S_ISDIR(dstSt.st_mode)) {
                    err = @"a folder is in the way";
                    wrote = NO;
                } else if (exists) {
                    // Overwrites in place (same inode, owner, xattrs); previous contents go to File Backups.
                    wrote = wq_write_from_file(dst, src, &err);
                } else {
                    wrote = wq_create_file_from(dst, src, &err);
                }
                if (!wrote) {
                    failure = [NSString stringWithFormat:@"%@: %@", rel, err ?: @"write failed"];
                    failed++;
                    break;
                }
                // Read back: the file in place must be byte for byte the clean copy.
                NSData *want = [NSData dataWithContentsOfFile:src];
                NSData *got = want.length ? wq_read(dst, want.length, nil) : [NSData data];
                if (!want || !got || ![got isEqualToData:want]) {
                    failure = [NSString stringWithFormat:@"%@: the written file does not match the clean copy", rel];
                    failed++;
                    break;
                }
                done++;
                wq_log(@"hidemdm: %@ -> %@ (%lu bytes) OK", rel, exists ? @"overwritten" : @"created", (unsigned long)want.length);
            }
            }
        }
    }

    [fm removeItemAtPath:tmp error:nil];
    if (failed == 0 && done > 0) {
        ok = YES;
        wq_log(@"hidemdm: restored %lu files in %@", (unsigned long)done, kWQHideMDMTargetRoot);
    } else {
        if (!failure) failure = @"the clean copy holds no files";
        wq_log(@"hidemdm: failed after %lu files: %@", (unsigned long)done, failure);
    }
    if (written) *written = done;
    if (!ok && errorText) *errorText = failure ?: @"Hide MDM failed";
    return ok;
}
