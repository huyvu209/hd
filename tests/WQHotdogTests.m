//
//  WQHotdogTests.m
//  WQ Files regression tests
//
//  Include the implementation so the bookmark serializer can be exercised
//  without an iOS device or an XPC service. No sandbox operation is attempted.
//

#import <Foundation/Foundation.h>
#include <stdatomic.h>
#import "WQHotdog.m"

void wq_log(NSString *format, ...) { (void)format; }

static int failures;

// Review of build 142: a run once stopped at the runner's 180 s limit with
// nothing to say where. Each test now prints its name and runs under its own
// limit; a test that hangs fails fast and names itself. The waits that can
// block are the single-flight gate (threads waiting on each other) and
// NSUserDefaults (it waits for the preferences daemon, which a sandbox may
// not offer).
static double PhaseLimit(void)
{
    const char *env = getenv("WQ_HOTDOG_PHASE_TIMEOUT");
    double value = env ? atof(env) : 0;
    return value > 0 ? value : 30;
}

static void Run(const char *name, void (^test)(void))
{
    printf("phase: %s\n", name);
    fflush(stdout);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        @autoreleasepool { test(); }
        dispatch_semaphore_signal(done);
    }];
    thread.stackSize = 8 << 20;
    [thread start];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(PhaseLimit() * NSEC_PER_SEC))) != 0) {
        fprintf(stderr, "FAIL %s: did not finish within %g s\n", name, PhaseLimit());
        fflush(stderr);
        _exit(1);
    }
}

#define WQCheck(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #condition); \
        failures++; \
    } \
} while (0)

static void Put32(NSMutableData *data, NSUInteger offset, uint32_t value)
{
    uint32_t little = OSSwapHostToLittleInt32(value);
    [data replaceBytesInRange:NSMakeRange(offset, 4) withBytes:&little length:4];
}

static void Append32(NSMutableData *data, uint32_t value)
{
    uint32_t little = OSSwapHostToLittleInt32(value);
    [data appendBytes:&little length:4];
}

// Minimal NSURL-bookmark-shaped fixture: 16-byte header, record body and one
// two-entry TOC. The parser does not need the other platform-specific records.
static NSData *Fixture(NSString *fpid)
{
    NSMutableData *body = [NSMutableData data];
    Append32(body, 0);  // first-TOC pointer
    NSData *identifier = [fpid dataUsingEncoding:NSUTF8StringEncoding];
    uint32_t fpOff = wq_bm_append(body, 0x0101, identifier.bytes, (uint32_t)identifier.length);
    const char other[] = "unchanged record";
    uint32_t otherOff = wq_bm_append(body, 0x0101, other, sizeof(other) - 1);

    // wq_bm_append leaves each record and the body four-byte aligned.
    NSCAssert(body.length % 4 == 0, @"unaligned fixture");

    uint32_t toc = (uint32_t)body.length;
    Append32(body, 12 + 2 * 12);
    Append32(body, 0xfffffffe);
    Append32(body, 1);
    Append32(body, 0);
    Append32(body, 2);
    Append32(body, 0x2070);
    Append32(body, fpOff);
    Append32(body, 0);
    Append32(body, 0x1000);
    Append32(body, otherOff);
    Append32(body, 0);
    Put32(body, 0, toc);

    NSMutableData *out = [NSMutableData dataWithLength:16];
    [out replaceBytesInRange:NSMakeRange(0, 4) withBytes:"book" length:4];
    Put32(out, 8, 0x100);
    Put32(out, 12, 16);
    [out appendData:body];
    Put32(out, 4, (uint32_t)out.length);
    return out;
}

static NSData *BookmarkWithoutIdentifier(void)
{
    NSMutableData *body = [NSMutableData data];
    Append32(body, 0);
    const char other[] = "unchanged record";
    uint32_t otherOff = wq_bm_append(body, 0x0101, other, sizeof(other) - 1);
    uint32_t toc = (uint32_t)body.length;
    Append32(body, 12 + 1 * 12);
    Append32(body, 0xfffffffe);
    Append32(body, 1);
    Append32(body, 0);
    Append32(body, 1);
    Append32(body, 0x1000);
    Append32(body, otherOff);
    Append32(body, 0);
    Put32(body, 0, toc);
    NSMutableData *out = [NSMutableData dataWithLength:16];
    [out replaceBytesInRange:NSMakeRange(0, 4) withBytes:"book" length:4];
    Put32(out, 8, 0x100);
    Put32(out, 12, 16);
    [out appendData:body];
    Put32(out, 4, (uint32_t)out.length);
    return out;
}

static NSString *Identifier(NSData *bookmark)
{
    NSData *record = wq_bm_record(bookmark, 0x2070);
    return record ? [[NSString alloc] initWithData:record encoding:NSUTF8StringEncoding] : nil;
}

static void TestLocalCarrierAndRewrite(void)
{
    // Real LocalStorage shape: an empty domain and an fid= item. The prefix is
    // opaque to hotd0g and must survive unchanged while everything else swaps.
    NSString *local = @"fp:/biZXiDYzMIZAUlsolN9EQazrsK9kg4_kfBllhQLgvJM=/com.apple.FileProvider.LocalStorage//fid=209765590";
    NSData *source = Fixture(local);
    NSData *carrier = nil;
    NSString *blob = nil;
    WQCheck(wq_hd_carrier_from_bookmark(source, &carrier, &blob));
    WQCheck([carrier isEqualToData:source]);
    WQCheck([blob isEqualToString:@"biZXiDYzMIZAUlsolN9EQazrsK9kg4_kfBllhQLgvJM="]);

    NSString *target = @"fp:/biZXiDYzMIZAUlsolN9EQazrsK9kg4_kfBllhQLgvJM=/com.apple.mobileslideshow.PhotosFileProvider//../../../../Data/Application";
    NSData *rewritten = wq_bm_rebuild(source, 0x2070,
                                      [target dataUsingEncoding:NSUTF8StringEncoding], 0x0101);
    WQCheck(rewritten.length > source.length);
    WQCheck([Identifier(rewritten) isEqualToString:target]);
    NSData *other = wq_bm_record(rewritten, 0x1000);
    WQCheck(other.length == sizeof("unchanged record") - 1);
    WQCheck(memcmp(other.bytes, "unchanged record", other.length) == 0);

    // Re-serializing an already rewritten bookmark must remain deterministic.
    NSData *again = wq_bm_rebuild(rewritten, 0x2070,
                                  [target dataUsingEncoding:NSUTF8StringEncoding], 0x0101);
    WQCheck([again isEqualToData:rewritten]);

    // An ordinary bookmark without a FileProvider identifier gets the key
    // inserted (the synthetic carrier fallback in wq_hd_synthetic_carrier).
    NSData *ordinary = BookmarkWithoutIdentifier();
    WQCheck(!wq_hd_carrier_from_bookmark(ordinary, NULL, NULL));
    NSString *synthetic = @"fp:/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=/com.apple.FileProvider.LocalStorage//synthetic";
    NSData *inserted = wq_bm_rebuild(ordinary, 0x2070,
                                     [synthetic dataUsingEncoding:NSUTF8StringEncoding], 0x0101);
    WQCheck([Identifier(inserted) isEqualToString:synthetic]);
    NSData *kept = wq_bm_record(inserted, 0x1000);
    WQCheck(kept.length == sizeof("unchanged record") - 1);
    WQCheck(memcmp(kept.bytes, "unchanged record", kept.length) == 0);
}

static void TestMalformedBookmarks(void)
{
    NSData *valid = Fixture(@"fp:/blob/com.apple.FileProvider.LocalStorage//fid=1");
    WQCheck(wq_bm_rebuild(valid, 0x2070, [@"x" dataUsingEncoding:NSUTF8StringEncoding], 0x0101) != nil);
    WQCheck(wq_bm_rebuild([valid subdataWithRange:NSMakeRange(0, 12)], 0x2070,
                          [@"x" dataUsingEncoding:NSUTF8StringEncoding], 0x0101) == nil);
    NSMutableData *bad = [valid mutableCopy];
    Put32(bad, 12, UINT32_MAX);
    WQCheck(wq_bm_rebuild(bad, 0x2070, [@"x" dataUsingEncoding:NSUTF8StringEncoding], 0x0101) == nil);
    WQCheck(!wq_hd_carrier_from_bookmark(Fixture(@"not-a-file-provider-identifier"), NULL, NULL));
    WQCheck(!wq_hd_carrier_from_bookmark(Fixture(@"fp:///"), NULL, NULL));
}

static void TestFpIdentifierParsing(void)
{
    NSString *blob = nil;
    // The prefix is base64 and can contain "/", so it must be split at the
    // provider ("/com."), not at the second "/".
    WQCheck(wq_hd_parse_fp_blob(@"fp:/ab/cd+ef==/com.apple.mobileslideshow.PhotosFileProvider//../../../../Data", &blob));
    WQCheck([blob isEqualToString:@"ab/cd+ef=="]);
    WQCheck(wq_hd_parse_fp_blob(@"fp:/plainblob/com.apple.FileProvider.LocalStorage//fid=42", &blob));
    WQCheck([blob isEqualToString:@"plainblob"]);
    WQCheck(!wq_hd_parse_fp_blob(@"not-a-bookmark", NULL));
    WQCheck(!wq_hd_parse_fp_blob(@"fp:///", NULL));
}

static void TestListingReturnsFullPaths(void)
{
    NSArray *children = wq_hd_child_paths(@"/private/var/mobile/Containers/Data/Application",
                                          @[@"BEEA3FEB-9112-45DB-90FE-E146A96A53D5",
                                            @"0072C909-3063-4578-B0BA-387B4EBBCE06"]);
    WQCheck(([children isEqualToArray:@[
        @"/private/var/mobile/Containers/Data/Application/0072C909-3063-4578-B0BA-387B4EBBCE06",
        @"/private/var/mobile/Containers/Data/Application/BEEA3FEB-9112-45DB-90FE-E146A96A53D5"]]));
    WQCheck([wq_hd_child_paths(@"/x", @[]) isEqualToArray:@[]]);
}

static void TestPlainRouteByVersion(void)
{
    // iOS 15/16/17 resolve a plain bookmark without a carrier; from 18 the
    // forged routes need one, so the UI must not ask for a folder there.
    WQCheck(WQHotdogPlainBookmarkAvailableForVersion(15));
    WQCheck(WQHotdogPlainBookmarkAvailableForVersion(16));
    WQCheck(WQHotdogPlainBookmarkAvailableForVersion(17));
    WQCheck(!WQHotdogPlainBookmarkAvailableForVersion(18));
    WQCheck(!WQHotdogPlainBookmarkAvailableForVersion(26));
    WQCheck(!WQHotdogPlainBookmarkAvailableForVersion(27));
}

static void TestRoutes(void)
{
    WQCheck(wq_hotdog_supports(@"/private/var/mobile/Containers/Data/Application"));
    WQCheck(wq_hotdog_supports(@"/private/var/mobile/Media"));
    WQCheck(wq_hotdog_supports(@"/private/var/mobile/Library/Preferences"));
    WQCheck(!wq_hotdog_supports(@"/private/var/root"));
    WQCheck(!wq_hotdog_supports(@"/private/var/mobile/LibraryEvil"));

    WQCheck(wq_hotdog_supports(@"/private/var/mobile"));
    WQCheck(wq_hotdog_supports(@"/private/var/mobile/Library/Preferences"));
    // A caller may still hold the /var spelling; normalization must accept it.
    WQCheck(wq_hotdog_supports(@"/var/mobile/Containers/Data/Application"));
    WQCheck([wq_hd_norm(@"/var/mobile/Library/Preferences") isEqualToString:@"/private/var/mobile/Library/Preferences"]);
    WQCheck([wq_hd_norm(@"/private/var/mobile/Media") isEqualToString:@"/private/var/mobile/Media"]);
    WQCheck(!wq_hotdog_supports(@"/private/var/mobile/LibraryEvil"));
    WQCheck([wq_hd_photos_item(@"/private/var/mobile") isEqualToString:@"../../../../.."]);
    WQCheck([wq_hd_photos_item(@"/private/var/mobile/Media") isEqualToString:@"../../../../../Media"]);
    WQCheck([wq_hd_photos_item(@"/private/var/mobile/Media/DCIM") isEqualToString:@"../../../../../Media/DCIM"]);
    WQCheck([wq_hd_photos_item(@"/private/var/mobile/Library") isEqualToString:@"../../../../../Library"]);
    WQCheck([wq_hd_photos_item(@"/private/var/mobile/Library/Preferences")
             isEqualToString:@"../../../../../Library/Preferences"]);
    WQCheck([wq_hd_photos_item(@"/private/var/mobile/Containers") isEqualToString:@"../../../.."]);
    WQCheck([wq_hd_photos_item(@"/private/var/mobile/Containers/Data/Application")
             isEqualToString:@"../../../../Data/Application"]);
    // The ConfigurationProfiles system group lives in /private/var/containers,
    // not /private/var/mobile/Containers (hotd0g_wq.py's _photos_item also
    // maps this tree; six levels up reaches /private/var).
    WQCheck([wq_hd_photos_item(@"/private/var/containers") isEqualToString:@"../../../../../../containers"]);
    WQCheck([wq_hd_photos_item(@"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles")
             isEqualToString:@"../../../../../../containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles"]);
}

// Review Dec 19: a Mobile Documents folder with entries is not a carrier.
// Only a validated bookmark is Ready; a full search that found none outweighs
// a non-empty folder, so the setup prompt appears.
static void TestCarrierState(void)
{
    WQCheck(WQHotdogCarrierStateFrom(YES, NO, NO) == WQHotdogCarrierReady);
    WQCheck(WQHotdogCarrierStateFrom(YES, YES, YES) == WQHotdogCarrierReady);
    WQCheck(WQHotdogCarrierStateFrom(NO, NO, YES) == WQHotdogCarrierUnchecked);
    WQCheck(WQHotdogCarrierStateFrom(NO, YES, YES) == WQHotdogCarrierMissing);
    WQCheck(WQHotdogCarrierStateFrom(NO, NO, NO) == WQHotdogCarrierMissing);
    // The real function: no carrier validated here, and a failed full
    // search is Missing whatever Mobile Documents holds; reset forgets it.
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kWQHotdogCarrierPref];
    wq_hotdog_reset();
    gHDCarrierSearchFailed = YES;
    WQCheck(wq_hotdog_carrier_state() == WQHotdogCarrierMissing);
    WQCheck(!wq_hotdog_has_carrier());
    wq_hotdog_reset();
    WQCheck(!gHDCarrierSearchFailed);
    WQCheck(wq_hotdog_carrier_state() != WQHotdogCarrierReady);
}

// Review Dec 19: listing names are read like wq_list_each reads them, and
// "." and ".." are left out.
static void TestReadNames(void)
{
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray *made = @[@"plain", @"Cafe\u0301 decomposed", @"日本語", @".hidden"];
    for (NSString *name in made) [@"x" writeToFile:[dir stringByAppendingPathComponent:name] atomically:NO encoding:NSUTF8StringEncoding error:nil];
    DIR *d = opendir(dir.fileSystemRepresentation);
    WQCheck(d != NULL);
    NSUInteger skipped = 99;
    int readError = 99;
    NSArray *names = d ? wq_hd_read_names(d, &skipped, &readError) : @[];
    if (d) closedir(d);
    WQCheck(skipped == 0 && readError == 0);
    WQCheck(names.count == made.count);
    for (NSString *name in made) WQCheck([names containsObject:name] ||
                                         [names containsObject:name.decomposedStringWithCanonicalMapping] ||
                                         [names containsObject:name.precomposedStringWithCanonicalMapping]);
    WQCheck(![names containsObject:@"."] && ![names containsObject:@".."]);
    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
}

// Review Dec 19: one connection attempt at a time. Callers that arrive
// while one runs wait for it and take its result; a failure isn't retried by
// each of them; a reset makes an attempt's start generation stale.
static void TestConnectSingleFlight(void)
{
    __block _Atomic int attempts = 0;
    __block _Atomic int state = -1;   // what `settled` reports
    int (^settled)(void) = ^int { return atomic_load(&state); };
    __block _Atomic int successes = 0;
    dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t i) {
        (void)i;
        BOOL ok = wq_hd_connect_single(settled, ^BOOL {
            atomic_fetch_add(&attempts, 1);
            usleep(100000);
            atomic_store(&state, 1);
            return YES;
        });
        if (ok) atomic_fetch_add(&successes, 1);
    });
    WQCheck(atomic_load(&attempts) == 1);
    WQCheck(atomic_load(&successes) == 8);

    atomic_store(&attempts, 0);
    atomic_store(&state, -1);
    __block _Atomic int failures = 0;
    dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t i) {
        (void)i;
        BOOL ok = wq_hd_connect_single(settled, ^BOOL {
            atomic_fetch_add(&attempts, 1);
            usleep(100000);
            atomic_store(&state, 0);   // failed; the retry delay applies
            return NO;
        });
        if (!ok) atomic_fetch_add(&failures, 1);
    });
    WQCheck(atomic_load(&attempts) == 1);
    WQCheck(atomic_load(&failures) == 8);

    // An attempt that throws still lets the next one run.
    atomic_store(&state, -1);
    @try { wq_hd_connect_single(settled, ^BOOL { @throw [NSException exceptionWithName:@"t" reason:nil userInfo:nil]; }); }
    @catch (NSException *e) { (void)e; }
    WQCheck(wq_hd_connect_single(settled, ^BOOL { return YES; }));

    uint64_t before = wq_hd_generation();
    wq_hotdog_reset();
    WQCheck(wq_hd_generation() != before);
}

int main(void)
{
    @autoreleasepool {
        Run("TestLocalCarrierAndRewrite", ^{ TestLocalCarrierAndRewrite(); });
        Run("TestMalformedBookmarks", ^{ TestMalformedBookmarks(); });
        Run("TestFpIdentifierParsing", ^{ TestFpIdentifierParsing(); });
        Run("TestListingReturnsFullPaths", ^{ TestListingReturnsFullPaths(); });
        Run("TestPlainRouteByVersion", ^{ TestPlainRouteByVersion(); });
        Run("TestRoutes", ^{ TestRoutes(); });
        Run("TestCarrierState", ^{ TestCarrierState(); });
        Run("TestReadNames", ^{ TestReadNames(); });
        Run("TestConnectSingleFlight", ^{ TestConnectSingleFlight(); });
        if (failures) {
            fprintf(stderr, "WQHotdogTests: %d failure(s)\n", failures);
            return 1;
        }
        puts("WQHotdogTests: all tests passed");
        return 0;
    }
}
