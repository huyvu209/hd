// The grant cache and its two locks (review Dec 19): a cached folder never
// waits behind a slow request, one folder is requested once however many
// callers ask, and the cache stays within its limit under concurrent grants.
#define WQ_ACCESS_TESTING 1
#import "../WQAccess.m"
#include <stdatomic.h>
#include <stdlib.h>
SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) { (void)allocator; return NULL; }
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error)
{ (void)task; (void)entitlement; (void)error; return NULL; }
static void check(BOOL ok, NSString *name)
{
    if (!ok) { fprintf(stderr, "FAIL: %s\n", name.UTF8String); exit(1); }
    printf("PASS: %s\n", name.UTF8String);
}
static NSUInteger cached(void) { [gGrantLock lock]; NSUInteger n = gGrants.count; [gGrantLock unlock]; return n; }
static NSString *folder(NSString *name) { return [@"/private/var/mobile/Containers/Data/Application" stringByAppendingPathComponent:name]; }

int main(void)
{
    @autoreleasepool {
        __block _Atomic int64_t nextHandle = 1;
        __block _Atomic int released = 0;
        wq_test_release_hook = ^(int64_t handle) { (void)handle; atomic_fetch_add(&released, 1); };
        dispatch_queue_t pool = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);

        // 1. A slow request for A doesn't hold up B, which is cached.
        dispatch_semaphore_t slowStarted = dispatch_semaphore_create(0), letSlowFinish = dispatch_semaphore_create(0);
        wq_test_acquire_hook = ^int64_t(NSString *key) {
            if ([key hasSuffix:@"/slow"]) {
                dispatch_semaphore_signal(slowStarted);
                dispatch_semaphore_wait(letSlowFinish, DISPATCH_TIME_FOREVER);
            }
            return atomic_fetch_add(&nextHandle, 1);
        };
        check(wq_grant(folder(@"cached")), @"grant a folder");
        dispatch_semaphore_t slowDone = dispatch_semaphore_create(0);
        dispatch_async(pool, ^{ wq_grant(folder(@"slow")); dispatch_semaphore_signal(slowDone); });
        dispatch_semaphore_wait(slowStarted, DISPATCH_TIME_FOREVER);
        CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        check(wq_grant(folder(@"cached")) && CFAbsoluteTimeGetCurrent() - start < 0.5,
              @"a cached folder is answered while another request is waiting");
        // 2. The slow request completes and stores its grant.
        dispatch_semaphore_signal(letSlowFinish);
        dispatch_semaphore_wait(slowDone, DISPATCH_TIME_FOREVER);
        check(atomic_load(&released) == 0 && cached() == 2,
              @"a slow request finishes and stores its grant");

        // 3. Many callers for one folder: one request.
        __block _Atomic int sameCalls = 0;
        wq_test_acquire_hook = ^int64_t(NSString *key) {
            (void)key;
            atomic_fetch_add(&sameCalls, 1);
            usleep(50000);
            return atomic_fetch_add(&nextHandle, 1);
        };
        __block _Atomic int granted = 0;
        dispatch_apply(12, pool, ^(size_t i) { (void)i; if (wq_grant(folder(@"same"))) atomic_fetch_add(&granted, 1); });
        check(atomic_load(&sameCalls) == 1 && atomic_load(&granted) == 12, @"twelve callers for one folder: one request");

        // 4. A failure isn't stored; the next call asks again.
        __block _Atomic int failCalls = 0;
        wq_test_acquire_hook = ^int64_t(NSString *key) { (void)key; atomic_fetch_add(&failCalls, 1); return -1; };
        check(!wq_grant(folder(@"refused")) && !wq_grant(folder(@"refused")) && atomic_load(&failCalls) == 2,
              @"a refused folder is asked for again next time");

        // 5. The cache keeps its limit with grants from many threads.
        wq_test_acquire_hook = ^int64_t(NSString *key) { (void)key; return atomic_fetch_add(&nextHandle, 1); };
        atomic_store(&released, 0);
        NSUInteger before = cached();
        NSUInteger extra = kMaxGrants + 40;
        dispatch_apply(extra, pool, ^(size_t i) { wq_grant(folder([NSString stringWithFormat:@"many-%zu", i])); });
        check(cached() == kMaxGrants && (NSUInteger)atomic_load(&released) == before + extra - kMaxGrants,
              @"concurrent grants keep the cache at its limit, releasing exactly the overflow");
        [gGrantLock lock];
        BOOL consistent = gGrantOrder.count == gGrants.count && [NSSet setWithArray:gGrantOrder].count == gGrantOrder.count;
        [gGrantLock unlock];
        check(consistent, @"cache order and contents agree, without duplicates");

        wq_test_acquire_hook = nil;
        wq_test_release_hook = nil;
        puts("All grant cache tests passed.");
    }
    return 0;
}
