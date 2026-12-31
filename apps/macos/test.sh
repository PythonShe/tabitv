#!/bin/zsh
# Runs the app's tests. With TABITV_SHOTS set to a folder, the tests also
# write a picture of every screen there.
set -o pipefail
cd "${0:A:h}"
xcodegen generate -q || exit 1
TEST_RUNNER_TABITV_SHOTS="$TABITV_SHOTS" xcodebuild -project Tabitv.xcodeproj -scheme Tabitv -derivedDataPath DerivedData test "$@" 2>&1 |
    grep -E "^/.*(error|warning):|✔|✘|recorded an issue|Fatal|crash|^\*\* TEST" | sort -u
