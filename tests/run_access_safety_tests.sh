#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Generated compiler output stays inside this worktree; fixtures use UUID temp paths.
OUT=.work/access-tests
mkdir -p "$OUT/tmp"
export TMPDIR="$PWD/$OUT/tmp/"
SDK=$(xcrun --sdk macosx --show-sdk-path)
# The sources of each test come from its compile_run line in run_all_tests.sh,
# the one place that lists them: a copy of the lists here went stale when a
# test gained a source file, and this runner stopped linking.
for test in WQAccessSafetyTests WQAccessMutationTests WQAccessTreeTests WQAccessCopyTests; do
    line=$(grep -E "^compile_run $test( |\$)" tests/run_all_tests.sh || true)
    if [[ -z "$line" ]]; then
        echo "run_all_tests.sh has no compile_run line for $test" >&2
        exit 1
    fi
    read -r -a sources <<< "${line#compile_run "$test"}"
    xcrun --sdk macosx clang -fobjc-arc -fmodules -fmodules-cache-path="$OUT/ModuleCache" -isysroot "$SDK" \
        -Wall -Wextra -Werror -I. "${sources[@]}" \
        -framework Foundation -o "$OUT/$test"
    "$OUT/$test"
done
