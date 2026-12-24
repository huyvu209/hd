#!/usr/bin/env bash
# All host-side fixtures are disposable; no iOS app/container operation is run.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
mkdir -p "$ROOT/.work/tests"
# Runs pile up (each one held its own module caches, ~200 MB): only the
# newest WQ_TEST_KEEP_RUNS (default 10) are kept, and the module caches are
# shared between runs, where clang and swiftc reuse what is still valid.
KEEP_RUNS=${WQ_TEST_KEEP_RUNS:-10}
MODULES="$ROOT/.work/tests/modules"
mkdir -p "$MODULES"
prune_old_runs() {
    local old
    # Newest first; everything past the newest KEEP_RUNS goes.
    while IFS= read -r old; do
        [[ -n "$old" && -d "$old" ]] || continue
        chmod -R u+w -- "$old" 2>/dev/null || true
        rm -rf -- "$old"
    done < <(ls -dt "$ROOT/.work/tests"/all.* 2>/dev/null | tail -n "+$((KEEP_RUNS + 1))")
}
prune_old_runs
OUT=$(mktemp -d "$ROOT/.work/tests/all.XXXXXX")
mkdir -p "$OUT/fixtures"
export TMPDIR="$OUT/fixtures/"
export PYTHONDONTWRITEBYTECODE=1
MAC_SDK=$(xcrun --sdk macosx --show-sdk-path)
ASAN_FLAG=""
if [[ "${WQ_ASAN:-0}" == "1" ]]; then
    ASAN_FLAG="-fsanitize=address -fno-omit-frame-pointer"
    export ASAN_OPTIONS="detect_leaks=0"
fi

# Every test program runs with a time limit (seconds; WQ_TEST_TIMEOUT
# overrides), so one hung fixture can't stall the suite or build preflight.
TEST_TIMEOUT=${WQ_TEST_TIMEOUT:-900}

# Runs "$@" and kills it after $1 seconds. Exit status 124 means it timed out.
# It runs in a process group of its own, and the whole group is killed, so a
# child it started (zip, python, a helper) can't outlive the limit.
run_bounded() {
    local limit=$1
    shift
    local fired
    fired=$(mktemp "${TMPDIR:-/tmp}/wq-timeout.XXXXXX")
    rm -f -- "$fired"
    perl -e 'setpgrp(0, 0); exec @ARGV or die "exec $ARGV[0]: $!\n"' -- "$@" &
    local pid=$!
    (
        sleep "$limit" &
        local sleeper=$!
        trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM
        wait "$sleeper" 2>/dev/null || exit 0
        : > "$fired"
        kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || exit 0
        sleep 5
        kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    ) &
    local watchdog=$!
    local status=0
    wait "$pid" 2>/dev/null || status=$?
    kill "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
    if [[ -e "$fired" ]]; then
        rm -f -- "$fired"
        return 124
    fi
    return "$status"
}

compile_run() {
    local name=$1
    shift
    printf '\n== %s ==\n' "$name"
    xcrun --sdk macosx clang -fobjc-arc -fmodules -fmodules-cache-path="$MODULES/macos" \
        -isysroot "$MAC_SDK" -Wall -Wextra -Werror $ASAN_FLAG -I. "$@" \
        -framework Foundation -o "$OUT/$name" > "$OUT/$name-build.log" 2>&1 || {
            cat "$OUT/$name-build.log" >&2
            return 1
        }
    local status=0
    local run_env=()
    # The crash recorder test crashes on purpose and checks how: under
    # AddressSanitizer its signal handlers must stay out of the way.
    if [[ -n "$ASAN_FLAG" && "$name" == WQCrashTests ]]; then
        run_env=(env "ASAN_OPTIONS=$ASAN_OPTIONS:handle_segv=0:handle_sigbus=0:handle_abort=0:handle_sigill=0:handle_sigfpe=0")
    fi
    run_bounded "$TEST_TIMEOUT" ${run_env[@]+"${run_env[@]}"} "$OUT/$name" > "$OUT/$name-run.log" 2>&1 || status=$?
    if [[ $status -ne 0 ]]; then
        cat "$OUT/$name-run.log" >&2
        if [[ $status -eq 124 ]]; then
            echo "TIMEOUT: $name did not finish within ${TEST_TIMEOUT}s (last phase above)" >&2
        fi
        return 1
    fi
    tail -3 "$OUT/$name-run.log"
}

compile_run WQCoreTests WQCore.m tests/WQCoreTests.m
compile_run WQAccessSafetyTests tests/WQAccessSafetyTests.m
compile_run WQAccessMutationTests WQLocalization.m tests/WQAccessMutationTests.m WQCore.m -lsqlite3
compile_run WQAccessTreeTests WQLocalization.m tests/WQAccessTreeTests.m WQCore.m
compile_run WQAccessMeasureTests WQLocalization.m tests/WQAccessMeasureTests.m WQCore.m
compile_run WQAccessCopyTests WQLocalization.m tests/WQAccessCopyTests.m WQCore.m
compile_run WQGrantCacheTests WQLocalization.m tests/WQGrantCacheTests.m WQCore.m
compile_run WQAccessScanTests WQLocalization.m tests/WQAccessScanTests.m WQCore.m
compile_run WQScanRecoveryTests -DWQ_ACCESS_TESTING WQScanTask.m WQLocalization.m tests/WQScanRecoveryTests.m WQCore.m
compile_run WQScanInodeCheckpointTests WQLocalization.m tests/WQScanInodeCheckpointTests.m WQCore.m
compile_run WQAppsCopyTests WQLocalization.m tests/WQAppsCopyTests.m WQCore.m
compile_run WQAppsSupportTests WQLocalization.m tests/WQAppsSupportTests.m
compile_run WQStoreIconsTests WQLocalization.m tests/WQStoreIconsTests.m
compile_run WQTextSupportTests tests/WQTextSupportTests.m
compile_run WQCacheSafetyTests tests/WQCacheSafetyTests.m
compile_run WQPlistEditorSupportTests tests/WQPlistEditorSupportTests.m
compile_run WQThemeNamingTests tests/WQThemeNamingTests.m
compile_run WQWindowsTests WQWindows.m tests/WQWindowsTests.m
compile_run WQHexViewerHelpersTests tests/WQHexViewerHelpersTests.m
compile_run WQArchiveTests WQArchive.m WQLocalization.m tests/WQArchiveTests.m -lz
compile_run WQSyntaxTests WQSyntax.m tests/WQSyntaxTests.m
compile_run WQWebSupportTests tests/WQWebSupportTests.m
compile_run WQMediaStreamTests WQMediaStream.m WQLocalization.m tests/WQMediaStreamTests.m -framework AVFoundation -framework UniformTypeIdentifiers
compile_run WQSQLiteSaveTests WQLocalization.m WQCore.m tests/WQSQLiteSaveTests.m -lsqlite3
compile_run WQSQLiteSupportTests WQLocalization.m tests/WQSQLiteSupportTests.m -lsqlite3
compile_run WQTrashTests WQLocalization.m WQCore.m tests/WQTrashTests.m -lsqlite3
compile_run WQInspectorTests -DWQ_INSPECTOR_TESTING WQLocalization.m WQArchive.m WQInspector.m tests/WQInspectorTests.m -framework JavaScriptCore -lz
compile_run WQCrashTests WQCrash.m tests/WQCrashTests.m
compile_run WQLaunchServicesTests -DWQ_LS_TESTING WQLaunchServices.m WQLocalization.m tests/WQLaunchServicesTests.m

printf '\n== WQLocalizationTests (runtime, all languages) ==\n'
localization_status=0
run_bounded "$TEST_TIMEOUT" tests/run_localization_tests.sh > "$OUT/localization-runtime.log" 2>&1 || localization_status=$?
if [[ $localization_status -ne 0 ]]; then
    cat "$OUT/localization-runtime.log" >&2
    [[ $localization_status -eq 124 ]] && echo "TIMEOUT: localization tests did not finish within ${TEST_TIMEOUT}s" >&2
    exit 1
fi
tail -1 "$OUT/localization-runtime.log"

printf '\n== Python release and static UI checks ==\n'
python_status=0
run_bounded "$TEST_TIMEOUT" python3 -m unittest discover -s tests -p 'test_*.py' -v > "$OUT/python-tests.log" 2>&1 || python_status=$?
if [[ $python_status -ne 0 ]]; then
    cat "$OUT/python-tests.log" >&2
    [[ $python_status -eq 124 ]] && echo "TIMEOUT: Python tests did not finish within ${TEST_TIMEOUT}s" >&2
    exit 1
fi
tail -5 "$OUT/python-tests.log"
browser_status=0
run_bounded "$TEST_TIMEOUT" python3 tests/browser_ui_regressions.py > "$OUT/browser-ui.log" 2>&1 || browser_status=$?
cat "$OUT/browser-ui.log"
if [[ $browser_status -ne 0 ]]; then
    [[ $browser_status -eq 124 ]] && echo "TIMEOUT: browser UI checks did not finish within ${TEST_TIMEOUT}s" >&2
    exit 1
fi

if [[ "${WQ_SKIP_IOS_CHECK:-0}" != 1 ]]; then
    printf '\n== Strict iOS arm64 syntax/link checks ==\n'
    IOS_SDK=$(xcrun --sdk iphoneos --show-sdk-path)
    MIN_OS=$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' Info.plist)
    SOURCES=(WQCore.m WQAccess.m WQScanTask.m WQLocalization.m WQLaunchServices.m WQUI.m WQSharing.m WQApps.m WQCache.m WQPlistEditor.m WQHexViewer.m WQSQLiteViewer.m WQSQLiteSave.m WQHealth.m WQTrash.m WQArchive.m WQSyntax.m WQMediaStream.m WQWebServer.m WQTheme.m WQInspector.m WQShortcuts.m WQCrash.m WQWindows.m main.m)
    FLAGS=(-fobjc-arc -fmodules "-fmodules-cache-path=$MODULES/ios" -arch arm64 "-miphoneos-version-min=$MIN_OS" -isysroot "$IOS_SDK" -Wall -Wextra -Werror -O2)
    xcrun --sdk iphoneos clang -fsyntax-only "${FLAGS[@]}" "${SOURCES[@]}" > "$OUT/ios-syntax.log" 2>&1 || {
        cat "$OUT/ios-syntax.log" >&2
        exit 1
    }
    xcrun --sdk iphoneos clang "${FLAGS[@]}" -framework UIKit -framework Foundation -framework Security -framework UniformTypeIdentifiers -framework JavaScriptCore -lsqlite3 -lz \
        "${SOURCES[@]}" -o "$OUT/WQFiles-link-check" > "$OUT/ios-link.log" 2>&1 || {
        cat "$OUT/ios-link.log" >&2
        exit 1
    }
    # The Shortcuts actions: the Swift file compiles against the same header
    # the Objective-C side implements, and links with it.
    xcrun --sdk iphoneos swiftc -target "arm64-apple-ios$MIN_OS" -sdk "$IOS_SDK" -module-name WQFiles -parse-as-library -O \
        -swift-version 5 -warnings-as-errors -module-cache-path "$MODULES/swift" -import-objc-header WQShortcuts.h \
        -c WQShortcuts.swift -o "$OUT/WQShortcutsIntents.o" > "$OUT/ios-swift.log" 2>&1 || {
        cat "$OUT/ios-swift.log" >&2
        exit 1
    }
    xcrun --sdk iphoneos clang "${FLAGS[@]}" -framework UIKit -framework Foundation -framework Security -framework UniformTypeIdentifiers -framework JavaScriptCore -lsqlite3 -lz \
        -weak_framework AppIntents -L "$IOS_SDK/usr/lib/swift" \
        -L "$(dirname "$(dirname "$(xcrun --sdk iphoneos --find swiftc)")")/lib/swift/iphoneos" \
        "${SOURCES[@]}" "$OUT/WQShortcutsIntents.o" -o "$OUT/WQFiles-link-check-swift" > "$OUT/ios-link-swift.log" 2>&1 || {
        cat "$OUT/ios-link-swift.log" >&2
        exit 1
    }
    printf 'iOS syntax and link checks: PASS\n'
else
    printf '\niOS syntax/link checks explicitly skipped (WQ_SKIP_IOS_CHECK=1).\n'
fi
plutil -lint Info.plist entitlements.plist | tee "$OUT/plist-lint.log"
for script in build.sh tests/*.sh; do
    bash -n "$script"
done
# Passed: the logs stay, the test programs and fixtures go (a failed run
# exits before this and keeps everything, to look at).
chmod -R u+w -- "$OUT" 2>/dev/null || true
find "$OUT" -mindepth 1 \( -type f -o -type l \) ! -name '*.log' -delete 2>/dev/null || true
find "$OUT" -mindepth 1 -type d -empty -delete 2>/dev/null || true
printf '\nAll requested regression suites passed. Logs retained in: %s\n' "$OUT"
