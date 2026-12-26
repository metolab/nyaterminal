#!/usr/bin/env bash
# Archives, signs, optionally notarizes, Sparkle-signs, and publishes NyaTerminalMac (`mac-vX.Y.Z`).
#
# Usage:
#   ./scripts/release-mac.sh [--sign-mode auto|developer-id|local] [--skip-rust] [--skip-notarize]
#                            [--skip-upload] [--allow-dirty] [--notes FILE] [--sparkle-key FILE]
#
# Signing modes:
#   auto          Automatically unlocks & mounts $MAC_SIGNING_KEYCHAIN (if set in release.env) to
#                 locate "Developer ID Application"; falls back to `local` ONLY when --skip-upload
#                 is set (public GitHub releases strictly require Developer ID signing).
#   developer-id  Requires Developer ID Application signing + Apple Notarization (for public release).
#   local         Signs with local Apple Development cert in Keychain (local testing only; upload blocked).
#
# Outputs are written to apple/build/release/mac/ (gitignored):
#   - NyaTerminalNext-<ver>-arm64.zip   (Sparkle 2 auto-update archive)
#   - NyaTerminalNext-<ver>-arm64.dmg   (Fresh-install disk image)
#   - sparkle-meta.json                 (Consumed by publish-mac-channel.yml to update appcast*.xml)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ASC_ENV_FILE="${ASC_ENV_FILE:-$HOME/Code/apple-sign/release.env}"
if [ -f "$ASC_ENV_FILE" ]; then
    # shellcheck disable=SC1090
    source "$ASC_ENV_FILE"
fi

TEAM="${DEVELOPMENT_TEAM:-69SRA4N9BH}"
SIGN_MODE="auto"
SKIP_RUST=0
SKIP_NOTARIZE=0
SKIP_UPLOAD=0
ALLOW_DIRTY=0
NOTES_FILE=""
SPARKLE_KEY_FILE="${SPARKLE_ED_KEY_FILE:-$ROOT/.local/sparkle-eddsa-private.key}"

while (( $# )); do
    case "$1" in
        --sign-mode)
            SIGN_MODE="$2"
            shift 2
            ;;
        --skip-rust)
            SKIP_RUST=1
            shift
            ;;
        --skip-notarize)
            SKIP_NOTARIZE=1
            shift
            ;;
        --skip-upload|--archive-only)
            SKIP_UPLOAD=1
            shift
            ;;
        --allow-dirty)
            ALLOW_DIRTY=1
            shift
            ;;
        --notes)
            NOTES_FILE="$2"
            shift 2
            ;;
        --sparkle-key)
            SPARKLE_KEY_FILE="$2"
            shift 2
            ;;
        -h|--help)
            sed -n '2,22p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

case "$SIGN_MODE" in
    auto|developer-id|local) ;;
    *)
        echo "ERROR: invalid --sign-mode '$SIGN_MODE' (expected auto|developer-id|local)" >&2
        exit 2
        ;;
esac

if [ ! -f "$SPARKLE_KEY_FILE" ]; then
    echo "ERROR: Sparkle EdDSA private key not found at '$SPARKLE_KEY_FILE'." >&2
    echo "Pass --sparkle-key <path> or set SPARKLE_ED_KEY_FILE." >&2
    exit 1
fi

# Auto-unlock & temporarily mount $MAC_SIGNING_KEYCHAIN into the user keychain search list,
# restoring the exact original keychain list and locking the signing keychain on exit/signals.
ORIG_KEYCHAINS=()
MOUNTED_SIGNING_KEYCHAIN=0
SIGNING_KEYCHAIN_WAS_ORIGINALLY_MOUNTED=0
cleanup_keychains() {
    if [ "$MOUNTED_SIGNING_KEYCHAIN" -eq 1 ]; then
        if [ "${#ORIG_KEYCHAINS[@]}" -gt 0 ]; then
            security list-keychains -d user -s "${ORIG_KEYCHAINS[@]}" >/dev/null 2>&1 || true
        fi
        if [ "$SIGNING_KEYCHAIN_WAS_ORIGINALLY_MOUNTED" -eq 0 ] && [ -n "${MAC_SIGNING_KEYCHAIN:-}" ]; then
            security lock-keychain "$MAC_SIGNING_KEYCHAIN" >/dev/null 2>&1 || true
        fi
    fi
}
trap cleanup_keychains EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if [ -n "${MAC_SIGNING_KEYCHAIN:-}" ] && [ -f "$MAC_SIGNING_KEYCHAIN" ]; then
    KC_PASS="${MAC_SIGNING_KEYCHAIN_PASSWORD:-}"
    if [ -z "$KC_PASS" ] && [ -n "${MAC_SIGNING_KEYCHAIN_PASSWORD_FILE:-}" ] && [ -f "$MAC_SIGNING_KEYCHAIN_PASSWORD_FILE" ]; then
        KC_PASS="$(tr -d '\r\n' < "$MAC_SIGNING_KEYCHAIN_PASSWORD_FILE")"
    fi
    if [ -n "$KC_PASS" ]; then
        echo "==> Unlocking & temporarily mounting signing keychain: $(basename "$MAC_SIGNING_KEYCHAIN")..."
        while IFS= read -r kc; do
            kc_clean="$(printf '%s' "$kc" | sed -E 's/^[[:space:]]*"?//; s/"?[[:space:]]*$//')"
            if [ -n "$kc_clean" ]; then
                ORIG_KEYCHAINS+=("$kc_clean")
                if [ "$kc_clean" = "$MAC_SIGNING_KEYCHAIN" ]; then
                    SIGNING_KEYCHAIN_WAS_ORIGINALLY_MOUNTED=1
                fi
            fi
        done < <(security list-keychains -d user)
        security unlock-keychain -p "$KC_PASS" "$MAC_SIGNING_KEYCHAIN"
        security list-keychains -d user -s "$MAC_SIGNING_KEYCHAIN" ${ORIG_KEYCHAINS[@]+"${ORIG_KEYCHAINS[@]}"}
        MOUNTED_SIGNING_KEYCHAIN=1
    else
        echo "WARN: MAC_SIGNING_KEYCHAIN is set but no password/password file found; searching existing keychains." >&2
    fi
fi

HAS_DEV_ID=0
CODESIGN_IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
if printf '%s\n' "$CODESIGN_IDENTITIES" | grep -F "Developer ID Application" >/dev/null; then
    HAS_DEV_ID=1
fi

EFFECTIVE_MODE="$SIGN_MODE"
if [ "$EFFECTIVE_MODE" = "auto" ]; then
    if [ "$HAS_DEV_ID" -eq 1 ] || [ "${USE_CLOUD_DEVELOPER_ID:-0}" = "1" ]; then
        EFFECTIVE_MODE="developer-id"
    else
        EFFECTIVE_MODE="local"
        echo "==> No 'Developer ID Application' certificate found in Keychain; using --sign-mode local."
    fi
fi

if [ "$EFFECTIVE_MODE" = "local" ] && [ "$SKIP_UPLOAD" -eq 0 ]; then
    echo "ERROR: refusing to publish a public GitHub release in 'local' signing mode." >&2
    echo "Ensure Developer ID Application cert is unlocked (MAC_SIGNING_KEYCHAIN) or pass --skip-upload." >&2
    exit 1
fi

# Read version, build & public EdDSA key from apple/project.yml (NyaTerminalMac target)
MAC_VER="$(awk '
    /^  NyaTerminalMac:/ { in_mac=1; next }
    in_mac && /^  [A-Za-z]/ { in_mac=0 }
    in_mac && /MARKETING_VERSION:/ { gsub(/[[:space:]"]/, "", $2); print $2; exit }
' apple/project.yml)"
MAC_BUILD="$(awk '
    /^  NyaTerminalMac:/ { in_mac=1; next }
    in_mac && /^  [A-Za-z]/ { in_mac=0 }
    in_mac && /CURRENT_PROJECT_VERSION:/ { gsub(/[[:space:]"]/, "", $2); print $2; exit }
' apple/project.yml)"
SUPUBLIC_ED_KEY="$(awk '
    /^  NyaTerminalMac:/ { in_mac=1; next }
    in_mac && /^  [A-Za-z]/ { in_mac=0 }
    in_mac && /SUPublicEDKey:/ { gsub(/[[:space:]"]/, "", $2); print $2; exit }
' apple/project.yml)"
if [ -z "$MAC_VER" ] || [ -z "$MAC_BUILD" ] || [ -z "$SUPUBLIC_ED_KEY" ]; then
    echo "ERROR: could not read NyaTerminalMac MARKETING_VERSION / CURRENT_PROJECT_VERSION / SUPublicEDKey from apple/project.yml" >&2
    exit 1
fi
TAG="mac-v${MAC_VER}"

# Preflight release integrity checks before building & uploading publicly.
if [ "$SKIP_UPLOAD" -eq 0 ]; then
    if [ "$ALLOW_DIRTY" -eq 0 ]; then
        if ! git diff --quiet || ! git diff --cached --quiet; then
            echo "ERROR: working tree has uncommitted changes. Commit or stash before public release (or pass --allow-dirty)." >&2
            exit 1
        fi
    fi

    HEAD_SHA="$(git rev-parse HEAD)"
    if git rev-parse "refs/tags/${TAG}" >/dev/null 2>&1; then
        TAG_SHA="$(git rev-parse "refs/tags/${TAG}^{commit}")"
        if [ "$TAG_SHA" != "$HEAD_SHA" ]; then
            echo "ERROR: existing git tag '${TAG}' points to ${TAG_SHA:0:12}, not HEAD (${HEAD_SHA:0:12})." >&2
            exit 1
        fi
    fi

    if [ -x "$ROOT/scripts/build-preview-assets.sh" ]; then
        echo "==> Verifying PreviewWeb bundle freshness..."
        "$ROOT/scripts/build-preview-assets.sh"
        if ! git diff --quiet -- apple/Packages/NyaTerminalKit/Sources/NyaFilesUI/Resources/PreviewWeb; then
            echo "ERROR: PreviewWeb assets are out of date; rebuild & commit PreviewWeb before releasing." >&2
            exit 1
        fi
    fi
fi

echo "==> Preparing NyaTerminalMac v${MAC_VER} (build ${MAC_BUILD}, tag ${TAG}, sign_mode=${EFFECTIVE_MODE})..."

XCF="apple/Packages/NyaTerminalKit/Frameworks/NyaTerminalCoreFFI.xcframework"
if [ "$SKIP_RUST" -eq 0 ] || [ ! -d "$XCF" ]; then
    echo "==> Building Release NyaTerminalCoreFFI.xcframework (--macos-only)..."
    "$ROOT/scripts/build-xcframework.sh" release --macos-only
else
    echo "==> Skipping Rust XCFramework rebuild (--skip-rust)"
fi

OUT="$ROOT/apple/build/release/mac"
DD="$ROOT/apple/build/mac-release-dd"
rm -rf "$OUT"
mkdir -p "$OUT"

echo "==> Generating apple/NyaTerminal.xcodeproj..."
(cd "$ROOT/apple" && xcodegen generate --quiet)

ARCHIVE_AUTH=()
if [ "$EFFECTIVE_MODE" = "developer-id" ] && [ -n "${ASC_KEY_PATH:-}" ]; then
    ARCHIVE_AUTH=(
        -allowProvisioningUpdates
        -authenticationKeyPath "$ASC_KEY_PATH"
        -authenticationKeyID "$ASC_KEY_ID"
        -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    )
fi

echo "==> Archiving NyaTerminalMac (Release, macOS arm64)..."
if ! xcodebuild archive \
    -project "$ROOT/apple/NyaTerminal.xcodeproj" \
    -scheme NyaTerminalMac \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$DD" \
    -archivePath "$OUT/NyaTerminalMac.xcarchive" \
    ARCHS=arm64 \
    DEVELOPMENT_TEAM="$TEAM" \
    ${ARCHIVE_AUTH[@]+"${ARCHIVE_AUTH[@]}"} > "$OUT/archive.log" 2>&1; then
    grep -E "error:|ARCHIVE FAILED" "$OUT/archive.log" | head -n 30 || true
    echo "Archive failed — full log: $OUT/archive.log" >&2
    exit 1
fi

APP_BUNDLE=""
if [ "$EFFECTIVE_MODE" = "developer-id" ]; then
    echo "==> Exporting Developer ID signed .app bundle..."
    cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>teamID</key><string>${TEAM}</string>
    <key>signingStyle</key><string>automatic</string>
</dict>
</plist>
EOF
    if ! xcodebuild -exportArchive \
        -archivePath "$OUT/NyaTerminalMac.xcarchive" \
        -exportOptionsPlist "$OUT/ExportOptions.plist" \
        -exportPath "$OUT/export" \
        ${ARCHIVE_AUTH[@]+"${ARCHIVE_AUTH[@]}"} > "$OUT/export.log" 2>&1; then
        grep -E "error:|EXPORT FAILED" -A 3 "$OUT/export.log" | head -n 40 || true
        echo "Developer ID export failed — full log: $OUT/export.log" >&2
        exit 1
    fi
    APP_BUNDLE="$(find "$OUT/export" -maxdepth 1 -name '*.app' | head -n 1)"
else
    echo "==> Using locally signed .app bundle from archive..."
    mkdir -p "$OUT/export"
    SRC_APP="$(find "$OUT/NyaTerminalMac.xcarchive/Products/Applications" -maxdepth 1 -name '*.app' | head -n 1)"
    APP_BUNDLE="$OUT/export/$(basename "$SRC_APP")"
    ditto "$SRC_APP" "$APP_BUNDLE"
fi

if [ -z "$APP_BUNDLE" ] || [ ! -d "$APP_BUNDLE" ]; then
    echo "ERROR: exported .app bundle not found" >&2
    exit 1
fi

echo "==> Verifying code signature on $(basename "$APP_BUNDLE")..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

ZIP_NAME="NyaTerminalNext-${MAC_VER}-arm64.zip"
DMG_NAME="NyaTerminalNext-${MAC_VER}-arm64.dmg"
ZIP_PATH="$OUT/$ZIP_NAME"
DMG_PATH="$OUT/$DMG_NAME"

echo "==> Packaging Sparkle update archive ($ZIP_NAME)..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

if [ "$EFFECTIVE_MODE" = "developer-id" ] && [ "$SKIP_NOTARIZE" -eq 0 ]; then
    : "${ASC_KEY_PATH:?set ASC_KEY_PATH for Apple notarization (or pass --skip-notarize)}"
    : "${ASC_KEY_ID:?set ASC_KEY_ID for Apple notarization}"
    : "${ASC_ISSUER_ID:?set ASC_ISSUER_ID for Apple notarization}"
    echo "==> Submitting $ZIP_NAME to Apple Notary Service..."
    xcrun notarytool submit "$ZIP_PATH" \
        --key "$ASC_KEY_PATH" \
        --key-id "$ASC_KEY_ID" \
        --issuer "$ASC_ISSUER_ID" \
        --wait
    echo "==> Stapling notarization ticket to $(basename "$APP_BUNDLE")..."
    xcrun stapler staple "$APP_BUNDLE"
    # Re-zip the stapled .app so Sparkle installs carry the stapled ticket!
    rm -f "$ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
fi

echo "==> Creating DMG ($DMG_NAME)..."
DMG_STAGE="$OUT/dmg-stage"
rm -rf "$DMG_STAGE"
mkdir -p "$DMG_STAGE"
ditto "$APP_BUNDLE" "$DMG_STAGE/$(basename "$APP_BUNDLE")"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create \
    -volname "NyaTerminal Next ${MAC_VER}" \
    -srcfolder "$DMG_STAGE" \
    -ov -format UDZO \
    "$DMG_PATH" >/dev/null
rm -rf "$DMG_STAGE"

if [ "$EFFECTIVE_MODE" = "developer-id" ] && [ "$SKIP_NOTARIZE" -eq 0 ]; then
    echo "==> Submitting $DMG_NAME to Apple Notary Service & stapling..."
    xcrun notarytool submit "$DMG_PATH" \
        --key "$ASC_KEY_PATH" \
        --key-id "$ASC_KEY_ID" \
        --issuer "$ASC_ISSUER_ID" \
        --wait
    xcrun stapler staple "$DMG_PATH"
fi

# Locate Sparkle's official `sign_update` binary from SPM artifacts
SIGN_UPDATE="${SPARKLE_SIGN_UPDATE:-}"
if [ -z "$SIGN_UPDATE" ]; then
    for candidate in \
        "$DD/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update" \
        "$ROOT/apple/build/mac/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"; do
        if [ -x "$candidate" ]; then
            SIGN_UPDATE="$candidate"
            break
        fi
    done
fi
if [ -z "$SIGN_UPDATE" ] || [ ! -x "$SIGN_UPDATE" ]; then
    echo "ERROR: Sparkle 'sign_update' tool not found; set SPARKLE_SIGN_UPDATE or check SPM artifacts." >&2
    exit 1
fi

echo "==> Signing $ZIP_NAME with Sparkle 2 EdDSA key..."
SIGN_OUT="$("$SIGN_UPDATE" --ed-key-file "$SPARKLE_KEY_FILE" "$ZIP_PATH")"
ED_SIG="$(printf '%s' "$SIGN_OUT" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
ZIP_LEN="$(stat -f%z "$ZIP_PATH")"
if [ -z "$ED_SIG" ]; then
    echo "ERROR: failed to parse sparkle:edSignature from sign_update output: $SIGN_OUT" >&2
    exit 1
fi

# Independently verify the EdDSA signature against the app's bundled SUPublicEDKey
# using native macOS Apple CryptoKit (no dependency on OpenSSL 3 vs stock LibreSSL).
echo "==> Verifying Sparkle EdDSA signature against SUPublicEDKey..."
swift - "$ZIP_PATH" "$SUPUBLIC_ED_KEY" "$ED_SIG" <<'SWIFT'
import CryptoKit
import Foundation

guard CommandLine.arguments.count == 4 else {
    fputs("ERROR: expected <zip_path> <pub_b64> <sig_b64>\n", stderr)
    exit(2)
}
let zipPath = CommandLine.arguments[1]
let pubB64 = CommandLine.arguments[2]
let sigB64 = CommandLine.arguments[3]

guard let pubRaw = Data(base64Encoded: pubB64), pubRaw.count == 32 else {
    fputs("ERROR: invalid SUPublicEDKey base64 or length\n", stderr)
    exit(1)
}
guard let sigRaw = Data(base64Encoded: sigB64), sigRaw.count == 64 else {
    fputs("ERROR: invalid Sparkle edSignature base64 or length\n", stderr)
    exit(1)
}
let key = try Curve25519.Signing.PublicKey(rawRepresentation: pubRaw)
let payload = try Data(contentsOf: URL(fileURLWithPath: zipPath), options: .mappedIfSafe)
guard key.isValidSignature(sigRaw, for: payload) else {
    fputs("ERROR: Sparkle EdDSA signature verification FAILED against SUPublicEDKey!\n", stderr)
    exit(1)
}
print("EdDSA signature verified cleanly against SUPublicEDKey (CryptoKit).")
SWIFT

NOTES_TEXT=""
if [ -n "$NOTES_FILE" ] && [ -f "$NOTES_FILE" ]; then
    NOTES_TEXT="$(cat "$NOTES_FILE")"
else
    NOTES_TEXT="NyaTerminal Next ${MAC_VER} (build ${MAC_BUILD})"
fi

META_PATH="$OUT/sparkle-meta.json"
python3 - "$META_PATH" "$MAC_VER" "$MAC_BUILD" "$TAG" "$ZIP_NAME" "$DMG_NAME" "$ZIP_LEN" "$ED_SIG" "$NOTES_TEXT" <<'PY'
import datetime as dt, json, sys
out, ver, build, tag, zip_name, dmg_name, length, sig, notes = sys.argv[1:]
meta = {
    "version": ver,
    "build": str(build),
    "tag": tag,
    "filename": zip_name,
    "dmg_filename": dmg_name,
    "length": int(length),
    "ed_signature": sig,
    "min_os": "14.0",
    "published_at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "notes": notes,
}
with open(out, "w", encoding="utf-8") as f:
    json.dump(meta, f, indent=2)
    f.write("\n")
PY

echo "==> Generated $META_PATH:"
cat "$META_PATH"

if [ "$SKIP_UPLOAD" -eq 1 ]; then
    echo "==> Local build complete (--skip-upload). Artifacts in: $OUT"
    ls -lh "$ZIP_PATH" "$DMG_PATH" "$META_PATH"
    exit 0
fi

echo "==> Publishing GitHub Release ${TAG} (triggers publish-mac-channel.yml -> appcast & CNB mirror)..."
if ! git rev-parse "$TAG" >/dev/null 2>&1; then
    git tag -a "$TAG" -m "macOS Release ${MAC_VER} (build ${MAC_BUILD})"
fi
git push origin "refs/tags/${TAG}"

if gh release view "$TAG" >/dev/null 2>&1; then
    gh release upload "$TAG" "$ZIP_PATH" "$DMG_PATH" "$META_PATH" --clobber
    echo "==> Existing release updated via --clobber; explicitly dispatching publish-mac-channel.yml..."
    gh workflow run publish-mac-channel.yml -f "tag=${TAG}"
else
    PRE_FLAG=()
    case "$MAC_VER" in
        *-*) PRE_FLAG=(--prerelease) ;;
    esac
    gh release create "$TAG" "$ZIP_PATH" "$DMG_PATH" "$META_PATH" \
        --title "NyaTerminal macOS ${MAC_VER}" \
        --notes "$NOTES_TEXT" \
        --latest=false \
        ${PRE_FLAG[@]+"${PRE_FLAG[@]}"}
fi

echo "==> Published ${TAG}! GitHub Actions will now update appcast.xml / appcast-cnb.xml and sync to CNB."
