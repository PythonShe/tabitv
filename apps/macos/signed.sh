#!/bin/zsh
# Archives the app in the given folder and exports it, signed with the
# Developer ID in the keychain: as tabitv.app beside the archive or, with
# "upload", to Apple for a ticket. Only an export signs the programs inside
# Sparkle; with a plain build an update could not install.
set -o pipefail
mkdir -p "$1" || exit 1
out=${1:A}
cd "${0:A:h}"
# The team is the certificate's organisational unit; it stays out of the
# repository.
team=$(security find-certificate -c "Developer ID Application" -p |
    openssl x509 -noout -subject -nameopt multiline | sed -n 's/^ *organizationalUnitName *= *//p')
if [[ -z "$team" ]]; then
    echo "no Developer ID Application certificate in the keychain" >&2
    exit 1
fi
feed=https://github.com/PythonShe/tabitv/releases/latest/download/appcast.xml
rm -rf "$out/tabitv.xcarchive" "$out/tabitv.app" "$out/options.plist"
xcodegen generate -q || exit 1
# With a team the hardened runtime can check the libraries it loads.
xcodebuild -project Tabitv.xcodeproj -scheme Tabitv -configuration Release -derivedDataPath DerivedData/Signed \
    -archivePath "$out/tabitv.xcarchive" APP_ID_SUFFIX= UPDATE_FEED=$feed \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" DEVELOPMENT_TEAM="$team" \
    ENABLE_HARDENED_RUNTIME=YES CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp archive 2>&1 |
    grep -E "^/.*(error|warning):|^error:|^\*\* ARCHIVE" | sort -u >&2 || exit 1

plist=$out/options.plist
plutil -create xml1 "$plist"
for pair in method=developer-id destination=${2:-export} signingStyle=manual "signingCertificate=Developer ID Application" teamID=$team; do
    plutil -insert "${pair%%=*}" -string "${pair#*=}" "$plist" || exit 1
done
xcodebuild -exportArchive -archivePath "$out/tabitv.xcarchive" -exportOptionsPlist "$plist" -exportPath "$out/export" >"$out/export.log" 2>&1 ||
    { grep "error:" "$out/export.log" >&2; exit 1; }
[[ "$2" == upload ]] && exit 0
mv "$out/export/tabitv.app" "$out/tabitv.app" && codesign --verify --deep --strict "$out/tabitv.app"
