#!/bin/zsh
# Makes what a release ships: the app, notarized and stapled, as a zip and in a
# disk image that is signed, notarized and stapled too. Uploads only to Apple.
#
# Needs a notary login in the keychain, stored once with
#   xcrun notarytool store-credentials tabitv
# NOTARY_PROFILE names another one.
set -euo pipefail
cd "${0:A:h}"
profile=${NOTARY_PROFILE:-tabitv}
if [[ -n "$(git status --porcelain)" ]]; then
    echo "commit first: a release is built from what is in git" >&2
    exit 1
fi
xcrun notarytool history --keychain-profile "$profile" >/dev/null || exit 1

built=$(./signed.sh)
version=$(plutil -extract CFBundleShortVersionString raw "$built/Contents/Info.plist")
[[ "$(lipo -archs "$built/Contents/MacOS/tabitv")" == arm64 ]] || { echo "not arm64 only" >&2; exit 1; }
out=$PWD/DerivedData/Release/$version
name=tabitv-$version-arm64
rm -rf "$out"
mkdir -p "$out/image"
app=$out/image/tabitv.app
ditto "$built" "$app"

# Any answer but Accepted is a failure, and the log says why.
notarize() {
    local answer id
    answer=$(xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --output-format json)
    [[ "$(plutil -extract status raw - <<<"$answer")" == Accepted ]] && return
    id=$(plutil -extract id raw - <<<"$answer")
    xcrun notarytool log "$id" --keychain-profile "$profile" >&2
    return 1
}

ditto -c -k --keepParent "$app" "$out/$name.zip"
notarize "$out/$name.zip"
xcrun stapler staple -q "$app"
# Again, because the ticket belongs into the app that people unpack.
rm "$out/$name.zip"
ditto -c -k --keepParent "$app" "$out/$name.zip"

ln -s /Applications "$out/image/Applications"
hdiutil create -quiet -volname tabitv -srcfolder "$out/image" -fs APFS -format ULFO "$out/$name.dmg"
codesign --sign "Developer ID Application" --timestamp "$out/$name.dmg"
notarize "$out/$name.dmg"
xcrun stapler staple -q "$out/$name.dmg"

# What somebody gets who downloads them.
spctl --assess --type execute "$app"
spctl --assess --type open --context context:primary-signature "$out/$name.dmg"
xcrun stapler validate -q "$app"
xcrun stapler validate -q "$out/$name.dmg"
(cd "$out" && shasum -a 256 "$name.dmg" "$name.zip" >SHA256SUMS.txt)
rm -rf "$out/image"
/bin/ls -l "$out"
