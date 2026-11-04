#!/usr/bin/env bash
# Puts the app from a disk image scripts/release-mac.sh made in /Applications, replacing the one there: the same app that is
# handed out, checked by Gatekeeper once it is in place.
#
#   scripts/install-mac.sh .build/release/mac/nyaterminal-<version>-<build>.dmg
set -euo pipefail

DMG="${1:?the disk image}"
[[ -f "$DMG" ]] || { echo "error: no disk image at $DMG" >&2; exit 1; }
if pgrep -f "^/Applications/nyaterminal.app/Contents/MacOS/nyaterminal" > /dev/null; then
    echo "error: nyaterminal is running from /Applications: quit it, then install again" >&2
    exit 1
fi
xcrun stapler validate -q "$DMG" || { echo "error: the disk image is not notarized" >&2; exit 1; }
MOUNT="$(mktemp -d)"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MOUNT" "$DMG"
trap 'hdiutil detach -quiet "$MOUNT"; rmdir "$MOUNT"' EXIT
rm -rf /Applications/nyaterminal.app
ditto "$MOUNT/nyaterminal.app" /Applications/nyaterminal.app
spctl --assess --type execute /Applications/nyaterminal.app || { echo "error: Gatekeeper refuses the installed app" >&2; exit 1; }
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" /Applications/nyaterminal.app/Contents/Info.plist)"
BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" /Applications/nyaterminal.app/Contents/Info.plist)"
echo "Installed /Applications/nyaterminal.app $VERSION ($BUILD)"
