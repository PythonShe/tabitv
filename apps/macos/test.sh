#!/bin/zsh
# Runs the app's tests. With TABITV_SHOTS set to a folder, the tests also
# write a picture of every screen there. TABI_STRESS=1 measures scrolling,
# TABI_LIST=<address> (with TABI_GUIDE, TABI_COUNT) goes through a real list.
set -o pipefail
cd "${0:A:h}"
xcodegen generate -q || exit 1
TEST_RUNNER_TABITV_SHOTS="$TABITV_SHOTS" TEST_RUNNER_TABI_STRESS="$TABI_STRESS" \
    TEST_RUNNER_TABI_LIST="$TABI_LIST" TEST_RUNNER_TABI_GUIDE="$TABI_GUIDE" TEST_RUNNER_TABI_COUNT="$TABI_COUNT" xcodebuild -project Tabitv.xcodeproj -scheme Tabitv -derivedDataPath DerivedData test "$@" 2>&1 |
    grep -E "^/.*(error|warning):|^macro expansion .*error:|✔|✘|recorded an issue|Fatal|crash|^\*\* TEST" | sort -u
