#!/bin/zsh
# Generates the project and builds the app; prints errors and warnings only.
set -o pipefail
cd "${0:A:h}"
xcodegen generate -q || exit 1
xcodebuild -project Tabitv.xcodeproj -scheme Tabitv -configuration "${1:-Debug}" -derivedDataPath DerivedData build 2>&1 | grep -E "^/.*(error|warning):|^\*\* BUILD" | sort -u
