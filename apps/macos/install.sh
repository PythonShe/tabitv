#!/bin/zsh
# Builds and signs the app and puts it into /Applications. The app must not be
# running.
app=/Applications/tabitv.app
work=${0:A:h}/DerivedData/Install
"${0:A:h}/signed.sh" "$work" || exit 1
if pgrep -f "^$app/" >/dev/null; then
    echo "tabitv is running; quit it and run this again" >&2
    exit 1
fi
rm -rf "$app"
ditto "$work/tabitv.app" "$app" || exit 1
# The copy keeps the date of the build folder, which an incremental build does
# not renew, and macOS would go on showing the icon it has cached.
touch "$app"
echo "installed $app"
