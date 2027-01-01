#!/bin/zsh
# Builds the app, signs it with the Developer ID in the keychain and prints
# where it is. With a path it makes an Xcode archive there, which is what
# release.sh sends to Apple.
set -o pipefail
cd "${0:A:h}"
# The team is the certificate's organisational unit; it stays out of the
# repository.
team=$(security find-certificate -c "Developer ID Application" -p |
    openssl x509 -noout -subject -nameopt multiline | sed -n 's/^ *organizationalUnitName *= *//p')
if [[ -z "$team" ]]; then
    echo "no Developer ID Application certificate in the keychain" >&2
    exit 1
fi
if [[ -n "$1" ]]; then
    action=(-archivePath "$1" archive)
    built=$1/Products/Applications/tabitv.app
else
    action=(build)
    built=$PWD/DerivedData/Signed/Build/Products/Release/tabitv.app
fi
xcodegen generate -q || exit 1
# With a team the hardened runtime can check the libraries it loads.
xcodebuild -project Tabitv.xcodeproj -scheme Tabitv -configuration Release -derivedDataPath DerivedData/Signed \
    APP_ID_SUFFIX= CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" DEVELOPMENT_TEAM="$team" \
    ENABLE_HARDENED_RUNTIME=YES CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp $action 2>&1 |
    grep -E "^/.*(error|warning):|^error:|^\*\* (BUILD|ARCHIVE)" | sort -u >&2 || exit 1
codesign --verify --deep --strict "$built" || exit 1
echo "$built"
