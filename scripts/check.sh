#!/usr/bin/env bash
# Must pass before any phase is done: lint, boundary rules, package build and tests, both app targets.
#
#   scripts/check.sh              everything
#   scripts/check.sh --no-apps    skip the xcodebuild app builds, for quick iteration
#
# Builds the native artifacts first if they are missing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APPS=1
[[ "${1:-}" == "--no-apps" ]] && APPS=0

step() { printf '\n==> %s\n' "$*"; }

for tool in swift swiftlint xcodegen xcodebuild perl; do
    command -v "$tool" >/dev/null || { echo "error: missing tool: $tool" >&2; exit 1; }
done

if [[ ! -d Vendor/artifacts/CLibSSH2.xcframework || ! -d Vendor/artifacts/COpenSSL.xcframework ]]; then
    step "native artifacts missing, building"
    scripts/build-native.sh
fi

step "boundary rule self-test"
scripts/test-boundaries.sh

step "swiftlint"
swiftlint lint --strict --quiet

step "boundary rules"
perl scripts/check-boundaries.pl .

bounded() { # seconds, command...
    perl -e 'alarm shift; exec @ARGV' "$@"
}

step "swift build"
bounded 900 swift build

# Test data, including development secrets files, must not stay behind. Only names that appeared during this run count.
temp_names() { ls -a "${TMPDIR:-/tmp}" /tmp 2>/dev/null | grep -E '^nya-' | sort -u || true; }
TEMP_BEFORE="$(mktemp)"
temp_names >"$TEMP_BEFORE"

step "swift test"
scripts/run-tests.sh

# Footprint is the whole process's, so this bound gets a process of its own.
step "memory bound of a Local transfer, alone"
NYA_MEMORY_SOLO=1 NYA_TEST_BOUND=300 scripts/run-tests.sh --filter LocalFilesMemoryTests
step "memory bound of a transfer over SSH, alone"
NYA_MEMORY_SOLO=1 NYA_TEST_BOUND=300 scripts/run-tests.sh --filter FixtureFilesMemoryTests

step "tests left nothing in the temporary directories"
LEFT="$(temp_names | comm -13 "$TEMP_BEFORE" - || true)"
rm -f "$TEMP_BEFORE"
if [[ -n "$LEFT" ]]; then
    echo "$LEFT" | sed -n '1,20p'
    echo "error: a test left these behind" >&2
    exit 1
fi
echo "none left"

if [[ "$APPS" -eq 1 ]]; then
    step "xcodegen"
    xcodegen generate --quiet

    LOG_DIR=".build/check-logs"
    mkdir -p "$LOG_DIR"
    build_app() { # label, scheme, destination, extra settings...
        local label="$1" scheme="$2" destination="$3"
        shift 3
        step "xcodebuild $label"
        if ! bounded 900 xcodebuild -project NyaTerminal.xcodeproj -scheme "$scheme" -destination "$destination" \
            -derivedDataPath .build/xcode CODE_SIGNING_ALLOWED=NO "$@" build >"$LOG_DIR/$label.log" 2>&1; then
            grep -E 'error:|BUILD FAILED' "$LOG_DIR/$label.log" | head -40 >&2 || true
            echo "error: $label build failed, see $LOG_DIR/$label.log" >&2
            exit 1
        fi
        tail -1 "$LOG_DIR/$label.log" | grep -q . || true
        grep -E '\*\* BUILD SUCCEEDED \*\*' "$LOG_DIR/$label.log"
    }
    build_app macos NyaMac 'platform=macOS'
    build_app ios-simulator NyaiOS 'generic/platform=iOS Simulator' ARCHS=arm64

    step "LocalHostLink stays out of iOS"
    if grep -q 'LocalHostLink' "$LOG_DIR/ios-simulator.log"; then
        echo "error: the iOS build compiled LocalHostLink" >&2
        exit 1
    fi
    echo "not compiled for iOS"

    build_app macos-release NyaMac 'platform=macOS' -configuration Release
    build_app ios-release NyaiOS 'generic/platform=iOS Simulator' ARCHS=arm64 -configuration Release

    # Release must not be able to reach the plaintext store or the test hooks. The Debug binary is the
    # control: if these names were not visible there, their absence in Release would prove nothing.
    step "development store and test hooks stay out of Release"
    DEV_MARKERS='DevelopmentFileSecretStore|NYA_TEST_|NYA_AUTOMATION|NYA_FIXTURE|NYA_UI_'
    PRODUCTS=.build/xcode/Build/Products
    # Debug builds keep their code in a dylib beside a stub executable. `-a` searches every section.
    # Output is captured, not piped into `grep -q` or `head`: under pipefail, their early exit would make
    # the pipeline fail whatever it found.
    found="$(strings -a "$PRODUCTS"/Debug/"Nya Terminal.app"/Contents/MacOS/* | grep -E "$DEV_MARKERS" || true)"
    [[ -n "$found" ]] || { echo "error: control failed, the markers are not in the Debug binary" >&2; exit 1; }
    for binary in "$PRODUCTS/Release/Nya Terminal.app/Contents/MacOS/Nya Terminal" \
        "$PRODUCTS/Release-iphonesimulator/nyaterminal.app/nyaterminal"; do
        [[ -f "$binary" ]] || { echo "error: missing $binary" >&2; exit 1; }
        found="$(strings -a "$binary" | grep -E "$DEV_MARKERS" || true)"
        if [[ -n "$found" ]]; then
            echo "$found" | sed -n '1,5p'
            echo "error: development code in $binary" >&2
            exit 1
        fi
        echo "clean: $binary"
    done
fi

step "check passed"
