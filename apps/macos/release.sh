#!/bin/zsh
# Makes what a release ships: the app, notarized and stapled, as a zip and in a
# signed disk image, and the feed that offers the zip to installed copies.
# Uploads only to Apple. Takes the release notes as a Markdown file; people
# read them in the update window, so use the same ones on GitHub.
#
# The feed is signed with the key "tabitv" in the keychain. Without that key no
# installed copy takes another update.
#
# The app goes through the account that is signed in to Xcode. That account
# cannot notarize a disk image; with a login stored by
#   xcrun notarytool store-credentials tabitv
# the image gets a ticket of its own. Without one macOS checks the app in it.
set -euo pipefail
here=${0:A:h}
profile=${NOTARY_PROFILE:-tabitv}
notes=${1:-}
[[ -s "$notes" ]] || { echo "usage: release.sh <notes.md>" >&2; exit 1; }
notes=${notes:A}
cd "$here"
if [[ -n "$(git status --porcelain)" ]]; then
    echo "commit first: a release is built from what is in git" >&2
    exit 1
fi

work=$PWD/DerivedData/Release
rm -rf "$work"
mkdir -p "$work/image"
./signed.sh "$work" upload
# Apple mostly answers within a minute; it fails until then.
for try in {1..60}; do
    xcodebuild -exportNotarizedApp -archivePath "$work/tabitv.xcarchive" -exportPath "$work/image" >"$work/fetch.log" 2>&1 && break
    sleep 10
done
app=$work/image/tabitv.app
[[ -d "$app" ]] || { echo "not notarized, see $work/fetch.log" >&2; exit 1; }
xcrun stapler validate -q "$app"
spctl --assess --type execute "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
[[ "$(lipo -archs "$app/Contents/MacOS/tabitv")" == arm64 ]] || { echo "not arm64 only" >&2; exit 1; }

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

# The tools come with the package, in the version the app has.
tools=$PWD/DerivedData/Signed/SourcePackages/artifacts/sparkle/Sparkle/bin
feed=$work/feed
mkdir "$feed"
cp "$out/$name.zip" "$feed/"
cp "$notes" "$feed/$name.md"
"$tools/generate_appcast" --account tabitv --maximum-deltas 0 --embed-release-notes \
    --link https://github.com/PythonShe/tabitv \
    --download-url-prefix "https://github.com/PythonShe/tabitv/releases/download/v$version/" -o "$out/appcast.xml" "$feed"
"$tools/sign_update" --account tabitv --verify "$out/appcast.xml"
# Signed with another key than the app expects, the zip goes in without one.
grep -q 'sparkle:edSignature=' "$out/appcast.xml" || { echo "the update is not signed" >&2; exit 1; }

(cd "$out" && shasum -a 256 "$name.dmg" "$name.zip" >SHA256SUMS.txt)
/bin/ls -l "$out"
