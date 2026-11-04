#!/usr/bin/env bash
# Archives the iOS app in Release and uploads it to App Store Connect, for TestFlight. Signing is Xcode's automatic, cloud
# managed signing through an App Store Connect API key (Admin), so no certificate or Keychain prompt is needed on this Mac.
#
#   ASC_KEY_PATH=…/AuthKey_XXXX.p8 ASC_KEY_ID=XXXX ASC_ISSUER_ID=… scripts/release-ios.sh
#
# The build number is CURRENT_PROJECT_VERSION in project.yml, and App Store Connect refuses one it has seen: raise it first.
# The archive and its logs are in .build/release/ios/.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
: "${ASC_KEY_PATH:?set to the .p8 of an App Store Connect API key}" "${ASC_KEY_ID:?set to its key ID}"
: "${ASC_ISSUER_ID:?set to its issuer ID}"
TEAM="${DEVELOPMENT_TEAM:-69SRA4N9BH}"
OUT=".build/release/ios"
rm -rf "$OUT"
mkdir -p "$OUT"
AUTH=(-allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID"
      -authenticationKeyIssuerID "$ASC_ISSUER_ID")

xcodegen generate -q
echo "Archiving…"
if ! xcodebuild archive -project nyaterminal.xcodeproj -scheme NyaiOS -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$OUT/NyaiOS.xcarchive" "${AUTH[@]}" \
    DEVELOPMENT_TEAM="$TEAM" > "$OUT/archive.log" 2>&1; then
    grep -E "error:" "$OUT/archive.log" | head -20
    echo "Archive failed: $OUT/archive.log" >&2
    exit 1
fi

APP="$OUT/NyaiOS.xcarchive/Products/Applications/nyaterminal.app"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Info.plist"; }
echo "Uploading $(plist CFBundleShortVersionString) ($(plist CFBundleVersion))…"
cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>app-store-connect</string>
    <key>destination</key><string>upload</string>
    <key>teamID</key><string>$TEAM</string>
    <key>signingStyle</key><string>automatic</string>
    <key>uploadSymbols</key><true/>
    <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
EOF
if ! xcodebuild -exportArchive -archivePath "$OUT/NyaiOS.xcarchive" -exportOptionsPlist "$OUT/ExportOptions.plist" \
    -exportPath "$OUT/export" "${AUTH[@]}" > "$OUT/upload.log" 2>&1; then
    grep -E "error:|Upload failed" -A3 "$OUT/upload.log" | head -30
    echo "Upload failed: $OUT/upload.log" >&2
    exit 1
fi
echo "Uploaded. App Store Connect processes it for a few minutes before TestFlight shows it."
