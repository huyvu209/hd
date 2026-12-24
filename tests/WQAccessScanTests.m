// Shared container scan lifecycle: refresh invalidation (CR-08), the full-scan
// coordinator (CR-10) and identity-bound label caches (CR-12). No real scan
// runs: the shared-scan worker is replaced by a blocking test runner.
#define WQ_ACCESS_TESTING 1
#import "../WQAccess.m"
#include <stdlib.h>
SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) { (void)allocator; return NULL; }
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error)
{ (void)task; (void)entitlement; (void)error; return NULL; }

static void check(BOOL ok, NSString *name)
{
    if (!ok) { fprintf(stderr, "FAIL: %s\n", name.UTF8String); exit(1); }
    printf("PASS: %s\n", name.UTF8String);
}

static BOOL waitFor(dispatch_semaphore_t sem, double seconds)
{
    return dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) == 0;
}

static NSString *kRoot;
static fsid_t kFsid;

static NSArray<NSString *> *children(void)
{
    return wq_shared_children(kRoot, kFsid, nil, nil);
}

// The worker started before a refresh blocks; the refresh happens; a caller
// after the refresh must get a new scan, never the pre-refresh result.
static void testInvalidationDuringBlockedWorker(void)
{
    wq_enumerate_invalidate();
    __block _Atomic int calls = 0;
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    wq_test_shared_scan_runner = ^NSDictionary *(BOOL __unused inodeOnly) {
        int n = atomic_fetch_add(&calls, 1) + 1;
        if (n == 1) {
            dispatch_semaphore_signal(entered);
            dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
            return @{ kRoot: @[@"old"] };
        }
        return @{ kRoot: @[[NSString stringWithFormat:@"new%d", n]] };
    };
    __block NSArray *first = nil, *second = nil;
    dispatch_semaphore_t firstDone = dispatch_semaphore_create(0), secondDone = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ first = children(); dispatch_semaphore_signal(firstDone); });
    check(waitFor(entered, 5), @"first worker started");
    wq_enumerate_invalidate();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ second = children(); dispatch_semaphore_signal(secondDone); });
    usleep(400000);
    check(atomic_load(&calls) == 1, @"post-refresh worker waits for the detached one instead of overlapping");
    dispatch_semaphore_signal(release);
    check(waitFor(firstDone, 5) && waitFor(secondDone, 5), @"both callers finish");
    check([first isEqualToArray:@[@"old"]], @"pre-refresh caller keeps its own result");
    check([second isEqualToArray:@[@"new2"]], @"post-refresh caller gets a fresh generation");
    check([children() isEqualToArray:@[@"new2"]] && atomic_load(&calls) == 2, @"slot caches the fresh result, not the stale one");
    wq_test_shared_scan_runner = nil;
}

// The detached worker completes before anyone asks again: its result must not
// be published as the post-refresh cache.
static void testStaleWorkerDoesNotRepublish(void)
{
    wq_enumerate_invalidate();
    __block _Atomic int calls = 0;
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    wq_test_shared_scan_runner = ^NSDictionary *(BOOL __unused inodeOnly) {
        int n = atomic_fetch_add(&calls, 1) + 1;
        if (n == 1) {
            dispatch_semaphore_signal(entered);
            dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
            return @{ kRoot: @[@"stale"] };
        }
        return @{ kRoot: @[@"fresh"] };
    };
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ (void)children(); dispatch_semaphore_signal(done); });
    check(waitFor(entered, 5), @"stale worker started");
    wq_enumerate_invalidate();
    dispatch_semaphore_signal(release);
    check(waitFor(done, 5), @"stale worker finished");
    usleep(100000);
    check([children() isEqualToArray:@[@"fresh"]] && atomic_load(&calls) == 2, @"stale worker result not reused after refresh");
    // Without an invalidation the result is reused.
    check([children() isEqualToArray:@[@"fresh"]] && atomic_load(&calls) == 2, @"current result reused within the TTL");
    wq_test_shared_scan_runner = nil;
}

// Only one full scan holds the stop token / window / background task at a time.
static void testFullScanCoordinator(void)
{
    check(wq_full_scan_acquire(@"first", nil), @"first full scan acquires the gate");
    WQScanCancellation *stop = [WQScanCancellation new];
    @synchronized (NSNull.null) { gFullScanStop = stop; }
    __block _Atomic BOOL secondIn = NO;
    dispatch_semaphore_t secondDone = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL ok = wq_full_scan_acquire(@"second", nil);
        atomic_store(&secondIn, ok);
        dispatch_semaphore_signal(secondDone);
    });
    usleep(400000);
    check(!atomic_load(&secondIn), @"second full scan waits while the first runs");
    WQScanCancellation *caller = [WQScanCancellation new];
    __block BOOL thirdResult = YES;
    dispatch_semaphore_t thirdDone = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        thirdResult = wq_full_scan_acquire(@"third", caller);
        dispatch_semaphore_signal(thirdDone);
    });
    [caller cancel];
    check(waitFor(thirdDone, 3) && !thirdResult, @"a cancelled caller stops waiting for the gate");
    wq_full_scan_stop();
    check(stop.isCancelled, @"Stop addresses the running scan");
    wq_full_scan_end(stop);
    check(waitFor(secondDone, 3) && atomic_load(&secondIn), @"next full scan starts only after the first ended");
    @synchronized (NSNull.null) { check(gFullScanStop == nil, @"ended scan's token cleared"); }
    wq_full_scan_release();
}

// API labels are bound to the folder they were recorded for and dropped on refresh.
static void testLabelCacheIdentity(void)
{
    NSString *base = [WQCanonicalVarPath(NSTemporaryDirectory().stringByResolvingSymlinksInPath) stringByAppendingPathComponent:
                      [@"WQAccessScanTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *dir = [base stringByAppendingPathComponent:@"4CE791DB-6B04-4A39-8F59-AF32BA61D494"];
    check([NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil], @"create label fixture");
    NSString *key = wq_norm(dir);
    NSArray<NSNumber *> *identity = nil;
    check(wq_label_identity(dir, &identity) == WQLabelIdentityKnown, @"fixture identity readable");
    @synchronized (NSNull.null) {
        gLSAPILabels = @{ key: @"com.example.old" };
        gLSAPIIdentities = [@{ key: identity } mutableCopy];
    }
    check([wq_container_label(dir) isEqualToString:@"com.example.old"], @"cached id used for the same folder");
    // Path reuse: same path, another folder object.
    NSString *aside = [base stringByAppendingPathComponent:@"aside"];
    check(rename(dir.fileSystemRepresentation, aside.fileSystemRepresentation) == 0 &&
          mkdir(dir.fileSystemRepresentation, 0700) == 0, @"replace folder at the same path");
    check(wq_container_label(dir) == nil, @"cached id rejected for a replaced folder");
    check(rmdir(dir.fileSystemRepresentation) == 0, @"remove replacement");
    check(wq_container_label(dir) == nil, @"cached id rejected for a missing folder");
    check(rename(aside.fileSystemRepresentation, dir.fileSystemRepresentation) == 0, @"restore original folder");
    // Entries recorded without an identity bind it on first use.
    @synchronized (NSNull.null) { gLSAPIIdentities = [NSMutableDictionary new]; }
    check([wq_container_label(dir) isEqualToString:@"com.example.old"], @"unbound entry binds on first use");
    @synchronized (NSNull.null) { check([gLSAPIIdentities[key] isEqualToArray:identity], @"first use recorded the identity"); }
    wq_enumerate_invalidate();
    @synchronized (NSNull.null) { check(gLSAPILabels == nil && gLSAPIIdentities == nil, @"refresh drops the API label cache"); }
    check(wq_container_label(dir) == nil, @"no stale id after refresh");
    [NSFileManager.defaultManager removeItemAtPath:base error:nil];
}

static void testResumeWhileWorkerStops(void)
{
    wq_enumerate_invalidate();
    __block _Atomic int calls = 0;
    dispatch_semaphore_t entered = dispatch_semaphore_create(0), release = dispatch_semaphore_create(0);
    wq_test_shared_scan_runner = ^NSDictionary *(BOOL __unused inodeOnly) {
        int n = atomic_fetch_add(&calls, 1) + 1;
        if (n == 1) {
            dispatch_semaphore_signal(entered);
            dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
            return @{kRoot: @[@"stopping"]};
        }
        return @{kRoot: @[@"resumed"]};
    };
    WQScanCancellation *cancel = [WQScanCancellation new];
    dispatch_semaphore_t left = dispatch_semaphore_create(0), resumed = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        (void)wq_shared_children(kRoot, kFsid, cancel, nil);
        dispatch_semaphore_signal(left);
    });
    check(waitFor(entered, 5), @"worker started before pause");
    [cancel cancel];
    check(waitFor(left, 5), @"paused task releases its shared worker demand");
    __block NSArray *result = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        result = children(); dispatch_semaphore_signal(resumed);
    });
    usleep(300000);
    check(atomic_load(&calls) == 1, @"replacement waits for old worker to checkpoint and exit");
    dispatch_semaphore_signal(release);
    check(waitFor(resumed, 5) && [result isEqual:@[@"resumed"]], @"rapid resume joins the replacement, never the stopping worker");
    check([children() isEqual:@[@"resumed"]], @"stopping worker cannot republish stale results");
    wq_test_shared_scan_runner = nil;
}

// On iOS 18/17 (or patched 27.3+) hotd0g lists the container parents
// directly. wq_enumerate must use that and never fall through to the inode
// scan, which would ask the user to scan every file for hours.
static void testHotdogDirectEnumerationReplacesScan(void)
{
    NSString *appRoot = @"/private/var/mobile/Containers/Data/Application";
    NSArray<NSString *> *wanted = @[[appRoot stringByAppendingPathComponent:@"A"],
                                    [appRoot stringByAppendingPathComponent:@"B"]];
    __block NSString *asked = nil;
    wq_test_set_hotdog_enumerator(^NSArray<NSString *> *(NSString *base) {
        asked = [base copy];
        return [base isEqualToString:appRoot] ? wanted : nil;
    });
    NSArray<NSString *> *got = wq_enumerate(appRoot, 0, nil, nil);
    check([asked isEqualToString:appRoot], @"hotd0g is asked to list the container parent");
    check([got isEqualToArray:wanted], @"the direct hotd0g list is returned unchanged");
    // hotd0g is the only route: a persisted old route preference must not
    // leave the app with no access.
    wq_set_access_route(WQAccessRouteWorseQueryOnly);
    asked = nil;
    wq_test_set_hotdog_enumerator(^NSArray<NSString *> *(NSString *base) {
        asked = [base copy];
        return [base isEqualToString:appRoot] ? wanted : nil;
    });
    got = wq_enumerate(appRoot, 0, nil, nil);
    check([asked isEqualToString:appRoot] && [got isEqualToArray:wanted],
          @"the old worse_query only preference is ignored (hotd0g only)");
    wq_set_access_route(WQAccessRouteAuto);
    wq_test_set_hotdog_enumerator(^NSArray<NSString *> *(NSString *base) {
        (void)base;
        return nil;
    });
    check(wq_enumerate(@"/private/var/containers/Data/System", 0, nil, nil) == nil,
          @"an unlistable base fails instead of starting a full inode scan");
    wq_test_set_hotdog_enumerator(nil);
    // worse_query is gone: the query helper must never be attempted.
    check(wq_query(@"/private/var/mobile", NO) == -1,
          @"worse_query is never attempted");
}

// With worse_query removed, hotd0g lists the parent directly on every route
// (no app-database list, no full scan).
static void testHotdogListsDirectlyOnEveryRoute(void)
{
    NSString *appRoot = @"/private/var/mobile/Containers/Data/Application";
    NSArray<NSString *> *wanted = @[[appRoot stringByAppendingPathComponent:@"A"],
                                    [appRoot stringByAppendingPathComponent:@"B"]];
    __block NSUInteger asked = 0;
    wq_test_set_hotdog_enumerator(^NSArray<NSString *> *(NSString *base) {
        asked++;
        return [base isEqualToString:appRoot] ? wanted : nil;
    });
    for (NSNumber *route in @[@(WQAccessRouteAuto), @(WQAccessRoutePreferHotdog), @(WQAccessRouteWorseQueryOnly)]) {
        wq_set_access_route((WQAccessRoute)route.integerValue);
        asked = 0;
        NSArray<NSString *> *got = wq_enumerate(appRoot, 0, nil, nil);
        check(asked == 1 && [got isEqualToArray:wanted], @"hotd0g lists the container parent directly");
    }
    // A fixed maxInode bypasses the shared full scan, so nothing slow runs.
    wq_set_access_route(WQAccessRouteAuto);
    asked = 0;
    (void)wq_enumerate(@"/private/var/mobile/Containers/Data/Application/none", 1, nil, nil);
    check(asked == 0, @"a bounded scan (maxInode > 0) is never replaced");
    wq_test_set_hotdog_enumerator(nil);
}

static void testSharedDemand(void)
{
    WQScanDemand *demand = [WQScanDemand new];
    check([demand join] && [demand join], @"two tasks can share an index worker");
    [demand leave];
    check([demand wait:nil], @"pausing one task leaves the other task's worker running");
    [demand leave];
    check(![demand wait:nil], @"last waiter leaving stops the worker at its next checkpoint");
    check(![demand join], @"rapid resume cannot join a worker already stopping");
    WQScanDemand *abandoned = [WQScanDemand new];
    [abandoned abandon];
    check(![abandoned wait:nil], @"invalidated unused worker cannot hold the full-scan gate");
}

int main(void)
{
    @autoreleasepool {
        testHotdogDirectEnumerationReplacesScan();
        testHotdogListsDirectlyOnEveryRoute();
        testSharedDemand();
        kRoot = wq_shared_scan_roots()[0];
        memset(&kFsid, 0, sizeof(kFsid));
        testInvalidationDuringBlockedWorker();
        testStaleWorkerDoesNotRepublish();
        testFullScanCoordinator();
        testLabelCacheIdentity();
        testResumeWhileWorkerStops();
        printf("All WQAccess scan lifecycle tests passed.\n");
    }
    return 0;
}
