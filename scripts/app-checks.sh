# Sourced by scripts/check.sh and scripts/verify.sh, from the repository's root, with `step` and `bounded` defined.

LOG_DIR=".build/check-logs"
mkdir -p "$LOG_DIR"

# Names in the temporary directories that look like test data, to compare before and after a run.
temp_names() { ls -a "${TMPDIR:-/tmp}" /tmp 2>/dev/null | grep -E '^nya-' | sort -u || true; }

# Fails if names appeared since BEFORE_FILE was written by temp_names: development secrets files must not stay behind.
check_nothing_left() { # before_file
    local left
    left="$(temp_names | comm -13 "$1" - || true)"
    if [[ -n "$left" ]]; then
        echo "$left" | sed -n '1,20p'
        echo "error: a test left these behind" >&2
        exit 1
    fi
    echo "none left"
}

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
    grep -E '\*\* BUILD SUCCEEDED \*\*' "$LOG_DIR/$label.log"
}

build_debug_apps() {
    build_app macos NyaMac 'platform=macOS'
    build_app ios-simulator NyaiOS 'generic/platform=iOS Simulator' ARCHS=arm64
    step "LocalHostLink stays out of iOS"
    if grep -q 'LocalHostLink' "$LOG_DIR/ios-simulator.log"; then
        echo "error: the iOS build compiled LocalHostLink" >&2
        exit 1
    fi
    echo "not compiled for iOS"
}

# Release must not be able to reach the plaintext store or the test hooks. The Debug binary is the control: if these names were
# not visible there, their absence in Release would prove nothing. Needs build_debug_apps first.
build_release_apps_and_check_clean() {
    build_app macos-release NyaMac 'platform=macOS' -configuration Release
    build_app ios-release NyaiOS 'generic/platform=iOS Simulator' ARCHS=arm64 -configuration Release

    step "development store and test hooks stay out of Release"
    local markers='DevelopmentFileSecretStore|NYA_TEST_|NYA_AUTOMATION|NYA_FIXTURE|NYA_UI_'
    local products=.build/xcode/Build/Products found binary
    # Debug builds keep their code in a dylib beside a stub executable. `-a` searches every section.
    # Output is captured, not piped into `grep -q` or `head`: under pipefail, their early exit would make
    # the pipeline fail whatever it found.
    found="$(strings -a "$products"/Debug/"Nya Terminal.app"/Contents/MacOS/* | grep -E "$markers" || true)"
    [[ -n "$found" ]] || { echo "error: control failed, the markers are not in the Debug binary" >&2; exit 1; }
    for binary in "$products/Release/Nya Terminal.app/Contents/MacOS/Nya Terminal" \
        "$products/Release-iphonesimulator/nyaterminal.app/nyaterminal"; do
        [[ -f "$binary" ]] || { echo "error: missing $binary" >&2; exit 1; }
        found="$(strings -a "$binary" | grep -E "$markers" || true)"
        if [[ -n "$found" ]]; then
            echo "$found" | sed -n '1,5p'
            echo "error: development code in $binary" >&2
            exit 1
        fi
        echo "clean: $binary"
    done
}
