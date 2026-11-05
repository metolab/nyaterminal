#!/usr/bin/env bash
# Puts the app from a disk image scripts/release-mac.sh made in /Applications, replacing the one there: the same app that is
# handed out, checked by Gatekeeper once it is in place.
#
#   scripts/install-mac.sh .build/release/mac/nyaterminal-<version>-<build>.dmg
set -euo pipefail

DMG="${1:?the disk image}"
[[ -f "$DMG" ]] || { echo "error: no disk image at $DMG" >&2; exit 1; }
APP="/Applications/Nya Terminal.app"
# Builds before 9 were called nyaterminal.app. The same app, so it is replaced as well.
OLD="/Applications/nyaterminal.app"
RUNNING="$(pgrep -fl "^($APP|$OLD)/Contents/MacOS/" | sed -E 's|^[0-9]+ (.*\.app)/Contents/MacOS/.*|\1|' | head -1 || true)"
if [[ -n "$RUNNING" ]]; then
    echo "error: $RUNNING is running: quit it, then install again" >&2
    exit 1
fi
xcrun stapler validate -q "$DMG" || { echo "error: the disk image is not notarized" >&2; exit 1; }
MOUNT="$(mktemp -d)"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MOUNT" "$DMG"
trap 'hdiutil detach -quiet "$MOUNT"; rmdir "$MOUNT"' EXIT
rm -rf "$APP" "$OLD"
ditto "$MOUNT/Nya Terminal.app" "$APP"
spctl --assess --type execute "$APP" || { echo "error: Gatekeeper refuses the installed app" >&2; exit 1; }
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist")"
echo "Installed $APP $VERSION ($BUILD)"
