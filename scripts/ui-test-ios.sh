#!/usr/bin/env bash
# End to end on the iOS simulator through XCUITest: real controls, a local fixture sshd, and optionally the
# real remote host (NYA_E2E_* set, see docs/TESTING.md). Slow, so not part of scripts/check.sh.
#
#   scripts/ui-test-ios.sh [--screenshots] [--ipad] [--part core|polish]
#   scripts/ui-test-ios.sh --all [--part core|polish]     iPhone and iPad at once, each on its own simulator
#
# One build, then one `test-without-building` per stage. A device has its own products, logs and fixture, so two can run together.
# Every xcodebuild run has a hard bound. No Keychain is used: Debug builds use the development store.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
SHOTS=""
DEVICE_NAME="iPhone 17 Pro"
LABEL="ios-iphone"
PART=""
ALL=0
PASSED=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --screenshots) SHOTS="$ROOT/docs/screenshots"; PASSED+=("$1") ;;
        --ipad) DEVICE_NAME="iPad Pro 11-inch (M5)"; LABEL="ios-ipad" ;;
        --all) ALL=1 ;;
        --part)
            shift
            PART="${1:-}"
            [[ "$PART" == "core" || "$PART" == "polish" ]] || { echo "--part is core or polish" >&2; exit 2; }
            PASSED+=(--part "$PART")
            ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done

if [[ "$ALL" -eq 1 ]]; then
    xcodegen generate --quiet
    mkdir -p .build/check-logs/ios-iphone .build/check-logs/ios-ipad
    NYA_UI_NO_GENERATE=1 "$0" ${PASSED[@]+"${PASSED[@]}"} >.build/check-logs/ios-iphone/run.txt 2>&1 &
    phone=$!
    NYA_UI_NO_GENERATE=1 "$0" --ipad ${PASSED[@]+"${PASSED[@]}"} >.build/check-logs/ios-ipad/run.txt 2>&1 &
    pad=$!
    # Only these two, by their exact PIDs, and each ends its own stage's bound and fixture.
    trap 'kill "$phone" "$pad" 2>/dev/null || true' INT TERM
    status=0
    wait "$phone" || status=1
    wait "$pad" || status=1
    for label in ios-iphone ios-ipad; do
        echo "==== $label"
        grep -E "^==> stage|Test Case .*failed|FAIL|error: |passed$|failed$" ".build/check-logs/$label/run.txt" | cut -c1-200 || true
    done
    exit "$status"
fi

LOG_DIR=".build/check-logs/$LABEL"
DERIVED=".build/xcode-uitest-$LABEL"
mkdir -p "$LOG_DIR"
DESTINATION="platform=iOS Simulator,name=$DEVICE_NAME,OS=latest"
SIGNING=(CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= ARCHS=arm64)

bounded() { perl -e 'alarm shift; exec @ARGV' "$@"; }

if [[ -z "${NYA_UI_NO_GENERATE:-}" ]]; then xcodegen generate --quiet; fi
echo "==> build for testing on $DEVICE_NAME"
bounded 590 xcodebuild -project NyaTerminal.xcodeproj -scheme NyaiOS -destination "$DESTINATION" \
    -derivedDataPath "$DERIVED" "${SIGNING[@]}" build-for-testing >"$LOG_DIR/ui-ios-build.log" 2>&1 \
    || { grep -E 'error:' "$LOG_DIR/ui-ios-build.log" | head -20 >&2; exit 1; }

WORK="$(mktemp -d /tmp/nya-ui-XXXXXX)"
FIXTURE="$WORK/fixture"
MAILBOX="$WORK/mailbox"
WATCHER=""
cleanup() {
    status=$?
    # Only the watcher started below, by its exact PID.
    if [[ -n "$WATCHER" ]]; then kill "$WATCHER" 2>/dev/null || true; fi
    scripts/ui-fixture-sshd.sh herdr-stop "$FIXTURE" || true
    scripts/ui-fixture-sshd.sh stop "$FIXTURE" || true
    # A test of a folder that cannot be read may have ended before giving it back its permissions.
    chmod -R u+rwx "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
    exit "$status"
}
trap cleanup EXIT
mkdir -p "$FIXTURE" "$MAILBOX"
PORT="$(scripts/ui-fixture-sshd.sh start "$FIXTURE")"
HAS_HERDR=1
scripts/ui-fixture-sshd.sh herdr-link "$FIXTURE" || HAS_HERDR=0
CLOSED_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"

# Tests run inside the simulator and cannot start processes, but they can write files. A file here asks for one
# `herdr --session nyatest ...` in the fixture's home, which is how an agent's report or a server stop happens
# in the middle of a test. Nothing else can be asked for.
watch_mailbox() {
    while true; do
        for request in "$MAILBOX"/*.cmd; do
            [[ -f "$request" ]] || continue
            args=()
            while IFS= read -r line; do args+=("$line"); done <"$request"
            scripts/ui-fixture-sshd.sh herdr "$FIXTURE" "${args[@]}" >"$request.out" 2>&1 || true
            mv "$request" "$request.done"
        done
        sleep 0.2
    done
}
if [[ "$HAS_HERDR" -eq 1 ]]; then
    watch_mailbox &
    WATCHER=$!
fi

failures=0
DATA_DIR="$WORK/data"
stage() { # name, tests...
    local name="$1" status=0 only=()
    shift
    for test in "$@"; do only+=("-only-testing:NyaiOSUITests/NyaiOSUITests/$test"); done
    echo "==> stage $name"
    # Each stage starts from an empty server. What one stage left would otherwise fill the next one's list, and it passes or
    # fails by what ran before it. The key and host in the data directory are what it keeps.
    if [[ "$HAS_HERDR" -eq 1 && "$name" != "fixture" ]]; then scripts/ui-fixture-sshd.sh herdr-fresh "$FIXTURE"; fi
    # xcodebuild hands variables prefixed TEST_RUNNER_ to the test process, without the prefix.
    env TEST_RUNNER_NYA_UI_DATA_DIR="$DATA_DIR" TEST_RUNNER_NYA_UI_DEVICE="$LABEL" \
        TEST_RUNNER_NYA_UI_FAILSHOTS="$ROOT/$LOG_DIR" \
        ${SHOTS:+TEST_RUNNER_NYA_UI_SHOTS="$SHOTS"} \
        ${NYA_UI_POLISH_SHOTS:+TEST_RUNNER_NYA_UI_POLISH_SHOTS="$NYA_UI_POLISH_SHOTS"} \
        ${NYA_UI_AUDIT_COLLECT:+TEST_RUNNER_NYA_UI_AUDIT_COLLECT="$NYA_UI_AUDIT_COLLECT"} \
        TEST_RUNNER_NYA_FIXTURE_PORT="$PORT" TEST_RUNNER_NYA_FIXTURE_USER="$(id -un)" \
        TEST_RUNNER_NYA_FIXTURE_AUTHORIZED_KEYS="$FIXTURE/home/.ssh/authorized_keys" \
        TEST_RUNNER_NYA_FIXTURE_FINGERPRINT="$(scripts/ui-fixture-sshd.sh fingerprint "$FIXTURE")" \
        TEST_RUNNER_NYA_FIXTURE_MAILBOX="$MAILBOX" TEST_RUNNER_NYA_FIXTURE_CLOSED_PORT="$CLOSED_PORT" \
        TEST_RUNNER_NYA_UI_WORK="$WORK" \
        ${NYA_E2E_HOST:+TEST_RUNNER_NYA_E2E_HOST="$NYA_E2E_HOST"} \
        ${NYA_E2E_PORT:+TEST_RUNNER_NYA_E2E_PORT="$NYA_E2E_PORT"} \
        ${NYA_E2E_USER:+TEST_RUNNER_NYA_E2E_USER="$NYA_E2E_USER"} \
        ${NYA_E2E_KEY_PATH:+TEST_RUNNER_NYA_E2E_KEY_PATH="$NYA_E2E_KEY_PATH"} \
        perl -e 'alarm 480; exec @ARGV' xcodebuild -project NyaTerminal.xcodeproj -scheme NyaiOS \
        -destination "$DESTINATION" -derivedDataPath "$DERIVED" "${SIGNING[@]}" \
        -parallel-testing-enabled NO "${only[@]}" \
        test-without-building >"$LOG_DIR/ui-ios-$name.log" 2>&1 || status=$?
    grep -E "^Test Case .*(passed|failed)|error: |skipped" "$LOG_DIR/ui-ios-$name.log" | sed 's/^/    /' | cut -c1-200 || true
    if [[ "$status" -ne 0 ]]; then echo "FAIL stage $name, exit status $status"; failures=$((failures + 1)); fi
}

# --part splits a full run, which takes over 30 minutes on one device: `core` is everything but the polish stages, and `polish` is those.
if [[ "$PART" == "polish" ]]; then NYA_UI_ONLY=polish; fi
# NYA_UI_FAST=1 stops after the terminal stage, for working on it. NYA_UI_ONLY=terminal, files or paste does the first test and
# that stage.
if [[ -n "${NYA_UI_ONLY:-}" ]]; then
    stage fixture test1FirstRunAgainstFixture
    # NYA_UI_TESTS="testA testB": these and nothing else, on the first test's key and host.
    if [[ -n "${NYA_UI_TESTS:-}" ]]; then
        # shellcheck disable=SC2086
        stage "$NYA_UI_ONLY" $NYA_UI_TESTS
        [[ "$failures" -eq 0 ]] || exit 1
        exit 0
    fi
else
    stage fixture test1FirstRunAgainstFixture test2RelaunchKeepsEverything test3OtherScreensAndChinese test4ImportScreen
fi
if [[ "$HAS_HERDR" -eq 1 && -z "${NYA_UI_ONLY:-}" ]]; then
    stage workspace testW1WorkspaceFlows testW2AgentRowAttaches testW3StaleThenBack testW4OtherMachineFailsAlone \
        testW5WorkspaceInChinese
elif [[ "$HAS_HERDR" -ne 1 ]]; then
    echo "SKIPPED stage workspace: no local herdr"
fi
if [[ "$HAS_HERDR" -eq 1 && ( -z "${NYA_UI_ONLY:-}" || "${NYA_UI_ONLY:-}" == "terminal" ) ]]; then
    stage terminal testT1TypeAndSeeOutput testT2RotateResizes testT3ScrollbackAndKeys testT4SelectAndCopy \
        testT5TakeoverAndForeground testT6ServerStopAndBack testT7PaneToPaneShowsTheOtherSurface testT8InputBoxSendsAndRuns \
        testT9TapBringsNoKeyboard testT10KeyboardKeepsTheTerminalsSize
elif [[ "$HAS_HERDR" -ne 1 ]]; then
    echo "SKIPPED stage terminal: no local herdr"
fi
if [[ -n "${NYA_UI_FAST:-}" ]]; then exit "$failures"; fi
if [[ -z "${NYA_UI_ONLY:-}" || "${NYA_UI_ONLY:-}" == "files" ]]; then
    stage files testF1BrowseAndChange testF2TransfersAndConflicts testF3DeepLinksAndFailures testF4FilesInChinese \
        testF5ColdStartLink testF6SwipeDeleteKeepsPlace
fi
if [[ "$HAS_HERDR" -eq 1 && ( -z "${NYA_UI_ONLY:-}" || "${NYA_UI_ONLY:-}" == "paste" ) ]]; then
    stage paste testA2PasteFromTheBar
fi
# Every screen in every way it can look, on a machine with a herdr. NYA_UI_POLISH_SHOTS=DIR keeps a screenshot of each.
if [[ "$PART" != "core" && "$HAS_HERDR" -eq 1 && ( -z "${NYA_UI_ONLY:-}" || "${NYA_UI_ONLY:-}" == "polish" ) ]]; then
    rm -f "$LOG_DIR/audit-$LABEL.txt"
    # Each in three parts, each a stage of its own: a whole walk, and then its Settings half, came to a stage's bound on an iPad.
    stage polish-light testP1Light
    stage polish-light-hostkey testP1LightHostKey
    stage polish-light-workspace testP1LightWorkspace
    stage polish-dark testP2Dark
    stage polish-dark-hostkey testP2DarkHostKey
    stage polish-dark-workspace testP2DarkWorkspace
    stage polish-zh testP3Chinese
    stage polish-zh-hostkey testP3ChineseHostKey
    stage polish-zh-workspace testP3ChineseWorkspace
    stage polish-landscape testP4Landscape
    stage polish-landscape-hostkey testP4LandscapeHostKey
    stage polish-landscape-workspace testP4LandscapeWorkspace
    stage polish-large testP5LargestType
    stage polish-large-hostkey testP5LargestTypeHostKey
    stage polish-large-workspace testP5LargestTypeWorkspace
    stage polish-background testP6BackgroundAndBack
fi
# From nothing, so with a data directory of its own.
if [[ "$HAS_HERDR" -eq 1 && ( -z "${NYA_UI_ONLY:-}" || "${NYA_UI_ONLY:-}" == "walkthrough" ) ]]; then
    DATA_DIR="$WORK/data-walkthrough"
    stage walkthrough testZWalkthrough
    DATA_DIR="$WORK/data"
fi
if [[ -n "${NYA_UI_ONLY:-}" ]]; then
    [[ "$failures" -eq 0 ]] || exit 1
    exit 0
fi
scripts/ui-fixture-sshd.sh rekey "$FIXTURE" >/dev/null
stage changed test5ChangedKeyNeedsExplicitAccept test6DeleteConfirms
if [[ -n "${NYA_E2E_HOST:-}" ]]; then stage remote test7ReachesRemoteHost; fi

if [[ "$failures" -ne 0 ]]; then
    echo "$failures iOS stage(s) failed" >&2
    exit 1
fi
echo "iOS UI tests passed"
