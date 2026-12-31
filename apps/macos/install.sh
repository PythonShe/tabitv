#!/bin/zsh
# Builds the app, signs it with the Developer ID in the keychain and puts it
# into /Applications. The app must not be running.
set -o pipefail
cd "${0:A:h}"
app=/Applications/tabitv.app
# The team is the certificate's organisational unit; it stays out of the
# repository.
team=$(security find-certificate -c "Developer ID Application" -p |
    openssl x509 -noout -subject -nameopt multiline | sed -n 's/^ *organizationalUnitName *= *//p')
if [[ -z "$team" ]]; then
    echo "no Developer ID Application certificate in the keychain" >&2
    exit 1
fi
xcodegen generate -q || exit 1
# With a team the hardened runtime can check the libraries it loads.
xcodebuild -project Tabitv.xcodeproj -scheme Tabitv -configuration Release -derivedDataPath DerivedData/Signed \
    APP_ID_SUFFIX= CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" DEVELOPMENT_TEAM="$team" \
    ENABLE_HARDENED_RUNTIME=YES CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp build 2>&1 |
    grep -E "^/.*(error|warning):|^error:|^\*\* BUILD" | sort -u || exit 1
built=DerivedData/Signed/Build/Products/Release/tabitv.app
codesign --verify --deep --strict "$built" || exit 1
if pgrep -f "^$app/" >/dev/null; then
    echo "tabitv is running; quit it and run this again" >&2
    exit 1
fi
rm -rf "$app"
ditto "$built" "$app" || exit 1
# The copy keeps the date of the build folder, which an incremental build does
# not renew, and macOS would go on showing the icon it has cached.
touch "$app"
echo "installed $app"
