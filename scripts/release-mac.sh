#!/usr/bin/env bash
# The Mac app as it is handed out: archived in Release, signed with Developer ID, notarized, stapled, and checked as Gatekeeper
# and iCloud will see it. An App Store Connect API key (Admin) does the notarizing; the
# certificate is in the keychain scripts/setup-mac-signing.sh makes, so no Keychain prompt comes up.
#
#   ASC_KEY_PATH=…/AuthKey_XXXX.p8 ASC_KEY_ID=XXXX ASC_ISSUER_ID=… \
#   MAC_SIGNING_KEYCHAIN=…/signing.keychain-db MAC_SIGNING_KEYCHAIN_PASSWORD_FILE=…/signing.keychain-password \
#   MAC_PROVISIONING_PROFILE=…/nyaterminal_Developer_ID.provisionprofile scripts/release-mac.sh [--install]
#
# What to hand out is .build/release/mac/nyaterminal-<version>-<build>.dmg (and a .zip of the same app). --install puts that
# same app, from the notarized disk image, in /Applications, replacing the one there. Raise CURRENT_PROJECT_VERSION in
# project.yml for every release.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
: "${ASC_KEY_PATH:?set to the .p8 of an App Store Connect API key}" "${ASC_KEY_ID:?set to its key ID}"
: "${ASC_ISSUER_ID:?set to its issuer ID}"
INSTALL=0
[[ "${1:-}" == "--install" ]] && INSTALL=1
TEAM="${DEVELOPMENT_TEAM:-69SRA4N9BH}"
OUT=".build/release/mac"
rm -rf "$OUT"
mkdir -p "$OUT"
AUTH=(-allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID"
      -authenticationKeyIssuerID "$ASC_ISSUER_ID")
NOTARY=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")

fail() { echo "error: $*" >&2; exit 1; }
# grep reads to the end in the checks below: with -q it would stop early, and under pipefail the writer it left would fail them.

# The Developer ID certificate, from scripts/setup-mac-signing.sh. Only the Account Holder can make one, and an API key cannot
# use the cloud-managed one, so its key is on this Mac, in a keychain of its own: in the search list while this runs only.
: "${MAC_SIGNING_KEYCHAIN:?set to the keychain scripts/setup-mac-signing.sh made}"
: "${MAC_SIGNING_KEYCHAIN_PASSWORD_FILE:?set to its password file}"
security unlock-keychain -p "$(cat "$MAC_SIGNING_KEYCHAIN_PASSWORD_FILE")" "$MAC_SIGNING_KEYCHAIN"
SEARCH=()
while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line#\"}"
    SEARCH+=("${line%\"}")
done < <(security list-keychains -d user)
restore_search() { security list-keychains -d user -s "${SEARCH[@]}"; }
trap restore_search EXIT
security list-keychains -d user -s "$MAC_SIGNING_KEYCHAIN" "${SEARCH[@]}"
security find-identity -v -p codesigning "$MAC_SIGNING_KEYCHAIN" | grep "Developer ID Application" > /dev/null \
    || fail "no Developer ID Application identity in $MAC_SIGNING_KEYCHAIN"

# The Developer ID provisioning profile for that certificate (Developer › Profiles, type Developer ID, or the API's
# MAC_APP_DIRECT), which is what lets a Developer ID app use iCloud and the Keychain group. Automatic signing would go to the
# cloud-managed certificate instead, which an API key may not use: the export names both.
: "${MAC_PROVISIONING_PROFILE:?set to the Developer ID .provisionprofile}"
PROFILE_PLIST="$(mktemp)"
security cms -D -i "$MAC_PROVISIONING_PROFILE" > "$PROFILE_PLIST"
PROFILE_NAME="$(/usr/libexec/PlistBuddy -c "Print :Name" "$PROFILE_PLIST")"
PROFILE_UUID="$(/usr/libexec/PlistBuddy -c "Print :UUID" "$PROFILE_PLIST")"
rm "$PROFILE_PLIST"
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$PROFILES"
cp "$MAC_PROVISIONING_PROFILE" "$PROFILES/$PROFILE_UUID.provisionprofile"

xcodegen generate -q
echo "Archiving…"
xcodebuild archive -project nyaterminal.xcodeproj -scheme NyaMac -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$OUT/NyaMac.xcarchive" "${AUTH[@]}" \
    DEVELOPMENT_TEAM="$TEAM" > "$OUT/archive.log" 2>&1 \
    || { grep -E "error:" "$OUT/archive.log" | head -20; fail "archive failed: $OUT/archive.log"; }

# Developer ID, and iCloud's Production environment: the one a TestFlight or App Store build uses, so the Mac and the phones
# meet in the same container. Without iCloudContainerEnvironment Xcode signs a Developer ID app for Development.
echo "Signing with Developer ID…"
cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>destination</key><string>export</string>
    <key>teamID</key><string>$TEAM</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>Developer ID Application</string>
    <key>provisioningProfiles</key>
    <dict><key>moe.lyn.nyaterminal</key><string>$PROFILE_NAME</string></dict>
    <key>iCloudContainerEnvironment</key><string>Production</string>
</dict>
</plist>
EOF
xcodebuild -exportArchive -archivePath "$OUT/NyaMac.xcarchive" -exportOptionsPlist "$OUT/ExportOptions.plist" \
    -exportPath "$OUT/export" > "$OUT/export.log" 2>&1 \
    || { grep -E "error:" -A3 "$OUT/export.log" | head -20; fail "export failed: $OUT/export.log"; }
APP="$OUT/export/nyaterminal.app"
[[ -d "$APP" ]] || fail "no app in $OUT/export"

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
VERSION="$(plist CFBundleShortVersionString)"
BUILD="$(plist CFBundleVersion)"
NAME="nyaterminal-$VERSION-$BUILD"

echo "Checking the signature and entitlements of $VERSION ($BUILD)…"
codesign --verify --deep --strict "$APP" || fail "the signature does not verify"
codesign -dvv "$APP" 2>&1 | grep "^Authority=Developer ID Application" > /dev/null || fail "not signed with Developer ID"
codesign -dvv "$APP" 2>&1 | grep "flags=.*runtime" > /dev/null || fail "no hardened runtime"
codesign -d --entitlements - --xml "$APP" 2>/dev/null > "$OUT/entitlements.plist"
entitlement() { /usr/libexec/PlistBuddy -c "Print :$1" "$OUT/entitlements.plist" 2>/dev/null || true; }
[[ "$(entitlement com.apple.developer.icloud-container-environment)" == "Production" ]] \
    || fail "iCloud is not the Production environment"
[[ "$(entitlement com.apple.developer.aps-environment)" == "production" ]] || fail "pushes are not production"
entitlement com.apple.developer.icloud-container-identifiers | grep "iCloud.moe.lyn.nyaterminal" > /dev/null \
    || fail "the iCloud container is missing"
[[ -n "$(entitlement com.apple.developer.ubiquity-kvstore-identifier)" ]] || fail "the key-value store is missing"
[[ -n "$(entitlement keychain-access-groups)" ]] || fail "the Keychain access group is missing"
[[ -f "$APP/Contents/embedded.provisionprofile" ]] || fail "no provisioning profile: iCloud would not be allowed"
security cms -D -i "$APP/Contents/embedded.provisionprofile" > "$OUT/profile.plist"
/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.icloud-container-environment" "$OUT/profile.plist" \
    | grep Production > /dev/null || fail "the provisioning profile does not allow iCloud Production"
if grep -a -q -E "DevelopmentFileSecretStore|NYA_UI_|NYA_AUTOMATION" "$APP/Contents/MacOS/nyaterminal"; then
    fail "debug code in the Release binary"
fi

notarize() { # file
    echo "Notarizing $(basename "$1")…"
    xcrun notarytool submit "$1" "${NOTARY[@]}" --wait --timeout 30m --output-format json > "$OUT/notary.json" \
        || true
    local id status
    id="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' "$OUT/notary.json")"
    status="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' "$OUT/notary.json")"
    if [[ "$status" != "Accepted" ]]; then
        [[ -n "$id" ]] && xcrun notarytool log "$id" "${NOTARY[@]}" "$OUT/notary-log.json" > /dev/null 2>&1 || true
        cat "$OUT/notary.json" >&2
        fail "notarization was not accepted ($status); the service's log is in $OUT/notary-log.json"
    fi
}

# The app first, so that it carries its own ticket wherever it is copied, then the disk image it is handed out in.
ditto -c -k --keepParent "$APP" "$OUT/upload.zip"
notarize "$OUT/upload.zip"
rm "$OUT/upload.zip"
xcrun stapler staple -q "$APP"
ditto -c -k --keepParent "$APP" "$OUT/$NAME.zip"

STAGE="$OUT/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/nyaterminal.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "nyaterminal $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$OUT/$NAME.dmg"
rm -rf "$STAGE"
# Gatekeeper takes a disk image only with a signature of its own, besides the app's inside it.
codesign --sign "Developer ID Application" --keychain "$MAC_SIGNING_KEYCHAIN" --timestamp "$OUT/$NAME.dmg"
notarize "$OUT/$NAME.dmg"
xcrun stapler staple -q "$OUT/$NAME.dmg"

echo "Checking as Gatekeeper will…"
xcrun stapler validate -q "$APP" || fail "the app's ticket is not stapled"
xcrun stapler validate -q "$OUT/$NAME.dmg" || fail "the disk image's ticket is not stapled"
spctl --assess --type execute "$APP" || fail "Gatekeeper refuses the app"
spctl --assess --type open --context context:primary-signature "$OUT/$NAME.dmg" || fail "Gatekeeper refuses the disk image"
if command -v syspolicy_check > /dev/null; then
    syspolicy_check distribution "$APP" > "$OUT/syspolicy.log" 2>&1 || { cat "$OUT/syspolicy.log"; fail "syspolicy_check"; }
fi

if (( INSTALL )); then
    echo "Installing from the disk image…"
    if pgrep -f "^/Applications/nyaterminal.app/Contents/MacOS/nyaterminal" > /dev/null; then
        fail "nyaterminal is running from /Applications: quit it, then install with --install again"
    fi
    MOUNT="$(mktemp -d)"
    hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MOUNT" "$OUT/$NAME.dmg"
    rm -rf /Applications/nyaterminal.app
    ditto "$MOUNT/nyaterminal.app" /Applications/nyaterminal.app
    hdiutil detach -quiet "$MOUNT"
    rmdir "$MOUNT"
    spctl --assess --type execute /Applications/nyaterminal.app || fail "Gatekeeper refuses the installed app"
    echo "Installed /Applications/nyaterminal.app"
fi
echo "Done: $OUT/$NAME.dmg and $OUT/$NAME.zip"
