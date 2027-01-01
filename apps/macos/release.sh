#!/bin/zsh
# Makes what a release ships: the app, notarized and stapled, as a zip and in a
# signed disk image. Uploads only to Apple.
#
# The app goes through the account that is signed in to Xcode. That account
# cannot notarize a disk image; with a login stored by
#   xcrun notarytool store-credentials tabitv
# the image gets a ticket of its own. Without one macOS checks the app in it.
set -euo pipefail
cd "${0:A:h}"
profile=${NOTARY_PROFILE:-tabitv}
if [[ -n "$(git status --porcelain)" ]]; then
    echo "commit first: a release is built from what is in git" >&2
    exit 1
fi

work=$PWD/DerivedData/Release
rm -rf "$work"
mkdir -p "$work/image"
built=$(./signed.sh "$work/tabitv.xcarchive")
version=$(plutil -extract CFBundleShortVersionString raw "$built/Contents/Info.plist")
[[ "$(lipo -archs "$built/Contents/MacOS/tabitv")" == arm64 ]] || { echo "not arm64 only" >&2; exit 1; }

options=$work/options.plist
plutil -create xml1 "$options"
for pair in method=developer-id destination=upload signingStyle=manual "signingCertificate=Developer ID Application" \
    "teamID=$(codesign -dv "$built" 2>&1 | sed -n 's/^TeamIdentifier=//p')"; do
    plutil -insert "${pair%%=*}" -string "${pair#*=}" "$options"
done
xcodebuild -exportArchive -archivePath "$work/tabitv.xcarchive" -exportOptionsPlist "$options" -exportPath "$work/upload" >"$work/upload.log" 2>&1 ||
    { grep "error:" "$work/upload.log" >&2; exit 1; }
# Apple mostly answers within a minute; it fails until then.
for try in {1..60}; do
    xcodebuild -exportNotarizedApp -archivePath "$work/tabitv.xcarchive" -exportPath "$work/image" >"$work/fetch.log" 2>&1 && break
    sleep 10
done
app=$work/image/tabitv.app
[[ -d "$app" ]] || { echo "not notarized, see $work/fetch.log" >&2; exit 1; }
xcrun stapler validate -q "$app"
spctl --assess --type execute "$app"

out=$work/$version
name=tabitv-$version-arm64
mkdir "$out"
ditto -c -k --keepParent "$app" "$out/$name.zip"
ln -s /Applications "$work/image/Applications"
hdiutil create -quiet -volname tabitv -srcfolder "$work/image" -fs APFS -format ULFO "$out/$name.dmg"
codesign --sign "Developer ID Application" --timestamp "$out/$name.dmg"
if xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1; then
    xcrun notarytool submit "$out/$name.dmg" --keychain-profile "$profile" --wait
    # Fails without a ticket, so a refusal ends here.
    xcrun stapler staple -q "$out/$name.dmg"
else
    echo "the disk image is signed but has no ticket of its own"
fi
(cd "$out" && shasum -a 256 "$name.dmg" "$name.zip" >SHA256SUMS.txt)
/bin/ls -l "$out"
