#!/usr/bin/env bash
# Archives NyaTerminalIOS in Release and uploads it to App Store Connect for TestFlight.
# Signing uses Xcode automatic cloud-managed signing with an App Store Connect API key (Admin/App Manager),
# so no local Apple Distribution certificate or Keychain prompt is needed on this Mac.
#
# Full release (auto-sources ~/Code/apple-sign/release.env if present):
#   ./scripts/release-ios.sh [--external] [--group Public] [--notes FILE] [--skip-rust] [--skip-preflight] [--no-tag]
#
# Or pass App Store Connect API key explicitly:
#   ASC_KEY_PATH=/path/to/AuthKey_XXXX.p8 ASC_KEY_ID=XXXX ASC_ISSUER_ID=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx \
#     ./scripts/release-ios.sh [--external] [--group Public] [--notes FILE] [--skip-rust] [--skip-preflight]
#
# Archive-only local verification (archive is also copied to Xcode Organizer):
#   ./scripts/release-ios.sh --archive-only [--cloud-sign] [--skip-rust] [--unsigned]
#
# Preflight check / one-time new-app TestFlight bootstrap:
#   ./scripts/release-ios.sh --check
#   ./scripts/release-ios.sh --bootstrap [--copy-from moe.lyn.nyaterminal]
#
# Note: CURRENT_PROJECT_VERSION in apple/project.yml must be strictly higher than any build already
# uploaded for the target Bundle ID. Build outputs and logs are placed in apple/build/release/ios/ (gitignored).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ASC_ENV_FILE="${ASC_ENV_FILE:-$HOME/Code/apple-sign/release.env}"
if [ -z "${ASC_KEY_PATH:-}" ] && [ -f "$ASC_ENV_FILE" ]; then
    # shellcheck disable=SC1090
    source "$ASC_ENV_FILE"
fi

TEAM="${DEVELOPMENT_TEAM:-69SRA4N9BH}"
ARCHIVE_ONLY=0
CHECK_ONLY=0
BOOTSTRAP_ONLY=0
CLOUD_SIGN=0
SKIP_RUST=0
SKIP_PREFLIGHT=0
NO_TAG=0
UNSIGNED=0
ALLOW_UPDATES=0
AFTER=()
BOOTSTRAP_ARGS=()

while (( $# )); do
    case "$1" in
        --archive-only) ARCHIVE_ONLY=1 ;;
        --check) CHECK_ONLY=1 ;;
        --bootstrap) BOOTSTRAP_ONLY=1 ;;
        --copy-from)
            BOOTSTRAP_ARGS+=(--copy-from "$2")
            shift
            ;;
        --cloud-sign) CLOUD_SIGN=1 ;;
        --skip-rust) SKIP_RUST=1 ;;
        --skip-preflight) SKIP_PREFLIGHT=1 ;;
        --no-tag) NO_TAG=1 ;;
        --unsigned) UNSIGNED=1 ;;
        --allow-provisioning-updates) ALLOW_UPDATES=1 ;;
        --external) AFTER+=(--external) ;;
        --group)
            AFTER+=(--group "$2")
            shift
            ;;
        --notes)
            NOTES_ABS="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
            AFTER+=(--notes "$NOTES_ABS")
            shift
            ;;
        -h|--help)
            sed -n '2,24p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "usage: $0 [--archive-only [--cloud-sign]] [--check] [--bootstrap [--copy-from ID]] [--skip-rust] [--skip-preflight] [--no-tag] [--unsigned] [--external] [--group NAME] [--notes FILE]" >&2
            exit 2
            ;;
    esac
    shift
done

# Read current iOS Bundle ID, version & build from apple/project.yml unless overridden via IOS_BUNDLE_ID.
BUNDLE_ID="${IOS_BUNDLE_ID:-$(awk '
    /^  NyaTerminalIOS:/ { in_ios=1; next }
    in_ios && /^  [A-Za-z]/ { in_ios=0 }
    in_ios && /PRODUCT_BUNDLE_IDENTIFIER:/ { gsub(/[[:space:]]/, "", $2); print $2; exit }
' apple/project.yml)}"
EXPECTED_IOS_BUILD="$(awk '
    /^  NyaTerminalIOS:/ { in_ios=1; next }
    in_ios && /^  [A-Za-z]/ { in_ios=0 }
    in_ios && /CURRENT_PROJECT_VERSION:/ { gsub(/[[:space:]"]/, "", $2); print $2; exit }
' apple/project.yml)"
if [ -z "$BUNDLE_ID" ] || [ -z "$EXPECTED_IOS_BUILD" ]; then
    echo "ERROR: could not determine NyaTerminalIOS PRODUCT_BUNDLE_IDENTIFIER / CURRENT_PROJECT_VERSION from apple/project.yml" >&2
    exit 1
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    : "${ASC_KEY_PATH:?set to the .p8 of an App Store Connect API key}"
    : "${ASC_KEY_ID:?set to its key ID}"
    : "${ASC_ISSUER_ID:?set to its issuer ID}"
    exec python3 -I "$ROOT/scripts/testflight.py" --check --bundle-id "$BUNDLE_ID" \
        --expect-build "$EXPECTED_IOS_BUILD" \
        ${AFTER[@]+"${AFTER[@]}"}
fi

if [ "$BOOTSTRAP_ONLY" -eq 1 ]; then
    : "${ASC_KEY_PATH:?set to the .p8 of an App Store Connect API key}"
    : "${ASC_KEY_ID:?set to its key ID}"
    : "${ASC_ISSUER_ID:?set to its issuer ID}"
    exec python3 -I "$ROOT/scripts/testflight.py" --bootstrap --bundle-id "$BUNDLE_ID" \
        ${BOOTSTRAP_ARGS[@]+"${BOOTSTRAP_ARGS[@]}"} ${AFTER[@]+"${AFTER[@]}"}
fi

AUTH=()
if [ "$ARCHIVE_ONLY" -eq 0 ] || [ "$CLOUD_SIGN" -eq 1 ]; then
    : "${ASC_KEY_PATH:?set to the .p8 of an App Store Connect API key (or pass --archive-only)}"
    : "${ASC_KEY_ID:?set to its key ID}"
    : "${ASC_ISSUER_ID:?set to its issuer ID}"
    AUTH=(
        -allowProvisioningUpdates
        -authenticationKeyPath "$ASC_KEY_PATH"
        -authenticationKeyID "$ASC_KEY_ID"
        -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    )
    if [ "$ARCHIVE_ONLY" -eq 0 ] && [ "$SKIP_PREFLIGHT" -eq 0 ]; then
        echo "==> Running App Store Connect preflight for ${BUNDLE_ID} (expect build > existing, target=${EXPECTED_IOS_BUILD})..."
        python3 -I "$ROOT/scripts/testflight.py" --check --bundle-id "$BUNDLE_ID" \
            --expect-build "$EXPECTED_IOS_BUILD" \
            ${AFTER[@]+"${AFTER[@]}"}
    fi
else
    if [ "$UNSIGNED" -eq 1 ]; then
        AUTH=(CODE_SIGNING_ALLOWED=NO)
    elif [ "$ALLOW_UPDATES" -eq 1 ]; then
        AUTH=(-allowProvisioningUpdates)
    fi
fi

XCF="apple/Packages/NyaTerminalKit/Frameworks/NyaTerminalCoreFFI.xcframework"
if [ "$SKIP_RUST" -eq 0 ] || [ ! -d "$XCF/ios-arm64" ]; then
    echo "==> Building Release NyaTerminalCoreFFI.xcframework..."
    "$ROOT/scripts/build-xcframework.sh" release
else
    echo "==> Skipping Rust XCFramework rebuild (--skip-rust)"
fi

OUT="$ROOT/apple/build/release/ios"
rm -rf "$OUT"
mkdir -p "$OUT"

echo "==> Generating apple/NyaTerminal.xcodeproj..."
(cd "$ROOT/apple" && xcodegen generate --quiet)

echo "==> Archiving NyaTerminalIOS (${BUNDLE_ID}, Release, generic/platform=iOS)..."
if ! xcodebuild archive \
    -project "$ROOT/apple/NyaTerminal.xcodeproj" \
    -scheme NyaTerminalIOS \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$ROOT/apple/build/ios-release-dd" \
    -archivePath "$OUT/NyaTerminalIOS.xcarchive" \
    DEVELOPMENT_TEAM="$TEAM" \
    PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
    ${AUTH[@]+"${AUTH[@]}"} > "$OUT/archive.log" 2>&1; then
    grep -E "error:|ARCHIVE FAILED" "$OUT/archive.log" | head -n 30 || true
    echo "Archive failed — full log: $OUT/archive.log" >&2
    exit 1
fi

APP="$(find "$OUT/NyaTerminalIOS.xcarchive/Products/Applications" -maxdepth 1 -name '*.app' | head -n 1)"
if [ -z "$APP" ] || [ ! -f "$APP/Info.plist" ]; then
    echo "ERROR: could not find archived .app bundle in $OUT/NyaTerminalIOS.xcarchive" >&2
    exit 1
fi

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Info.plist"; }
VER="$(plist CFBundleShortVersionString)"
BUILD="$(plist CFBundleVersion)"
ARCHIVED_BID="$(plist CFBundleIdentifier)"
echo "==> Archived: $(basename "$APP") (${ARCHIVED_BID}) v${VER} (${BUILD})"

# Keep a dated copy in Xcode's Archives directory (for Organizer & dSYM symbolication).
KEEP="$HOME/Library/Developer/Xcode/Archives/$(date +%Y-%m-%d)"
mkdir -p "$KEEP"
ARCHIVE_DEST="$KEEP/NyaTerminalIOS-${VER}-${BUILD}-$(date +%H%M%S).xcarchive"
ditto "$OUT/NyaTerminalIOS.xcarchive" "$ARCHIVE_DEST"
echo "==> Copied archive to Xcode Organizer: $ARCHIVE_DEST"

if [ "$ARCHIVE_ONLY" -eq 1 ]; then
    echo "==> Archive-only complete: $OUT/NyaTerminalIOS.xcarchive"
    exit 0
fi

echo "==> Uploading ${ARCHIVED_BID} v${VER} (${BUILD}) to App Store Connect..."
cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>app-store-connect</string>
    <key>destination</key><string>upload</string>
    <key>teamID</key><string>${TEAM}</string>
    <key>signingStyle</key><string>automatic</string>
    <key>uploadSymbols</key><true/>
    <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
EOF

if ! xcodebuild -exportArchive \
    -archivePath "$OUT/NyaTerminalIOS.xcarchive" \
    -exportOptionsPlist "$OUT/ExportOptions.plist" \
    -exportPath "$OUT/export" \
    ${AUTH[@]+"${AUTH[@]}"} > "$OUT/upload.log" 2>&1; then
    grep -E "error:|Upload failed|EXPORT FAILED" -A 3 "$OUT/upload.log" | head -n 40 || true
    echo "Upload failed — full log: $OUT/upload.log" >&2
    exit 1
fi
echo "==> Uploaded to App Store Connect."

python3 -I "$ROOT/scripts/testflight.py" "$BUILD" --bundle-id "$ARCHIVED_BID" ${AFTER[@]+"${AFTER[@]}"}

if [ "$NO_TAG" -eq 0 ]; then
    IOS_TAG="ios-v${VER}-b${BUILD}"
    echo "==> Tagging iOS release: ${IOS_TAG}..."
    if ! git rev-parse "refs/tags/${IOS_TAG}" >/dev/null 2>&1; then
        git tag -a "$IOS_TAG" -m "iOS TestFlight Release ${VER} (build ${BUILD})"
    fi
    git push origin "refs/tags/${IOS_TAG}"
    echo "==> Pushed git tag ${IOS_TAG}."
fi
