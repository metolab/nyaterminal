#!/usr/bin/env bash
# End to end on macOS, by running the built Debug app against a local fixture sshd. No system automation,
# no screen recording, no Keychain: the app drives itself through its real menus and models and renders
# its own screenshots, so nothing here can raise a permission prompt. See docs/TESTING.md.
#
#   scripts/ui-test-mac.sh [--screenshots]
#
# Each step of the app has its own watchdog, and each run of it here a hard bound.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# NYA_UI_SHOTS=DIR keeps the screenshots somewhere other than the repository's, for looking at a change.
SHOTS="${NYA_UI_SHOTS:-}"
[[ "${1:-}" == "--screenshots" ]] && SHOTS="$ROOT/docs/screenshots"
APP=".build/xcode/Build/Products/Debug/Nya Terminal.app/Contents/MacOS/Nya Terminal"
LOG_DIR=".build/check-logs"
mkdir -p "$LOG_DIR"

bounded() { # seconds, command...
    perl -e 'alarm shift; exec @ARGV' "$@"
}

xcodegen generate --quiet
echo "==> build"
bounded 590 xcodebuild -project NyaTerminal.xcodeproj -scheme NyaMac -destination platform=macOS \
    -derivedDataPath .build/xcode CODE_SIGNING_ALLOWED=NO build >"$LOG_DIR/ui-mac-build.log" 2>&1 \
    || { grep -E 'error:' "$LOG_DIR/ui-mac-build.log" | head -20 >&2; exit 1; }

WORK="$(mktemp -d /tmp/nya-ui-XXXXXX)"
FIXTURE="$WORK/fixture"
FIXTURE2="$WORK/fixture2"
cleanup() {
    status=$?
    for dir in "$FIXTURE" "$FIXTURE2"; do
        scripts/ui-fixture-sshd.sh herdr-stop "$dir" || true
        scripts/ui-fixture-sshd.sh stop "$dir" || true
    done
    # A test of a folder that cannot be read may have ended before giving it back its permissions.
    chmod -R u+rwx "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
    exit "$status"
}
trap cleanup EXIT
mkdir -p "$FIXTURE" "$FIXTURE2"
PORT="$(scripts/ui-fixture-sshd.sh start "$FIXTURE")"
PORT2="$(scripts/ui-fixture-sshd.sh start "$FIXTURE2")"
# herdr in each fixture has its own home, so it never sees the real default session.
HAS_HERDR=1
scripts/ui-fixture-sshd.sh herdr-link "$FIXTURE" && scripts/ui-fixture-sshd.sh herdr-link "$FIXTURE2" || HAS_HERDR=0
# A free port that nothing listens on: the machine that cannot be reached.
CLOSED_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"

failures=0
scenario() { # name
    local name="$1" result status=0
    result="$WORK/$name.json"
    echo "==> scenario $name"
    env NYA_TEST_DATA_DIR="$WORK/data" ${NYA_TEST_LOCAL_HOME:+NYA_TEST_LOCAL_HOME="$NYA_TEST_LOCAL_HOME"} \
        NYA_AUTOMATION="$name" NYA_AUTOMATION_RESULT="$result" ${SHOTS:+NYA_AUTOMATION_SHOTS="$SHOTS"} \
        NYA_FIXTURE_PORT="$PORT" NYA_FIXTURE_USER="$(id -un)" \
        NYA_FIXTURE_AUTHORIZED_KEYS="$FIXTURE/home/.ssh/authorized_keys" \
        NYA_FIXTURE_FINGERPRINT="$(scripts/ui-fixture-sshd.sh fingerprint "$FIXTURE")" \
        NYA_FIXTURE2_PORT="$PORT2" NYA_FIXTURE2_AUTHORIZED_KEYS="$FIXTURE2/home/.ssh/authorized_keys" \
        NYA_FIXTURE_CLOSED_PORT="$CLOSED_PORT" NYA_UI_WORK="$WORK" \
        perl -e 'alarm 300; exec @ARGV' "$APP" -AppleLanguages '(en)' >"$LOG_DIR/ui-mac-$name.log" 2>&1 || status=$?
    if [[ -f "$result" ]]; then
        python3 - "$result" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
for step in report["steps"]:
    print("    ok  " + step)
if not report["ok"]:
    print("    FAIL " + report.get("failure", ""))
PY
    fi
    if [[ "$status" -ne 0 ]]; then echo "FAIL scenario $name, exit status $status"; failures=$((failures + 1)); fi
}

# The Local machine, on a real herdr, with its own HOME and only session nyatest. `LocalRunGuard` in the app refuses anything else, and
# this has to see the home is this script's before it starts anything. The real default session is never touched.
local_scenario() {
    local home
    home="$(mktemp -d /tmp/nya-local-XXXXXX)"
    [[ "$home" == /tmp/nya-local-* ]] || { echo "error: not an isolated home: $home" >&2; exit 1; }
    mkdir -p "$home/.local/bin"
    ln -s "${NYA_HERDR:-$HOME/.local/bin/herdr}" "$home/.local/bin/herdr"
    rm -rf "$WORK/data"
    NYA_TEST_LOCAL_HOME="$home" scenario local
    env -i HOME="$home" perl -e 'alarm 20; exec @ARGV' "$home/.local/bin/herdr" --session nyatest server stop \
        >/dev/null 2>&1 || true
    chmod -R u+rwx "$home" 2>/dev/null || true
    rm -rf "$home"
}

if [[ "${NYA_UI_ONLY:-}" == "local" ]]; then
    local_scenario
    [[ "$failures" -eq 0 ]] || exit 1
    exit 0
fi

# NYA_UI_ONLY=NAME stops after the first run's setup and that scenario, for working on it. For example `files` or `paste`.
scenario first
if [[ -n "${NYA_UI_ONLY:-}" ]]; then
    scenario "$NYA_UI_ONLY"
    [[ "$failures" -eq 0 ]] || exit 1
    exit 0
fi
scenario relaunch
scenario screens
scenario settings
if [[ "$HAS_HERDR" -eq 1 ]]; then scenario workspace; else echo "SKIPPED scenario workspace: no local herdr"; fi
if [[ "$HAS_HERDR" -eq 1 ]]; then scenario terminal; else echo "SKIPPED scenario terminal: no local herdr"; fi
scenario files
if [[ "$HAS_HERDR" -eq 1 ]]; then scenario paste; else echo "SKIPPED scenario paste: no local herdr"; fi
scripts/ui-fixture-sshd.sh rekey "$FIXTURE" >/dev/null
scenario changed
scenario delete

# The whole product from an empty data directory, in one run.
if [[ "$HAS_HERDR" -eq 1 ]]; then
    scripts/ui-fixture-sshd.sh rekey "$FIXTURE" >/dev/null
    rm -rf "$WORK/data"
    scenario first
    scenario walkthrough
    scripts/ui-fixture-sshd.sh herdr-stop "$FIXTURE" || true
else
    echo "SKIPPED scenario walkthrough: no local herdr"
fi

if [[ "$HAS_HERDR" -eq 1 ]]; then local_scenario; else echo "SKIPPED scenario local: no local herdr"; fi

# Starting the app must touch nothing outside its own data directory. `CFFIXED_USER_HOME` moves what the system calls home, so anything
# it made in ~/Documents or ~/Downloads would land here, and no real folder is at risk or asked about.
echo "==> scenario launch-touches-nothing"
FAKE_HOME="$WORK/fakehome"
mkdir -p "$FAKE_HOME"
env CFFIXED_USER_HOME="$FAKE_HOME" NYA_TEST_DATA_DIR="$WORK/launchdata" NYA_AUTOMATION=launch NYA_AUTOMATION_RESULT="$WORK/launch.json" \
    perl -e 'alarm 60; exec @ARGV' "$APP" -AppleLanguages '(en)' >"$LOG_DIR/ui-mac-launch.log" 2>&1 || true
TOUCHED="$(find "$FAKE_HOME" -mindepth 1 -maxdepth 2 ! -path "$FAKE_HOME/Library*" | sed -n '1,20p')"
if [[ -n "$TOUCHED" ]]; then
    echo "$TOUCHED"
    echo "FAIL launching touched things outside the app's own directories"
    failures=$((failures + 1))
else
    echo "    ok  nothing outside the data directory"
fi

if [[ "$failures" -ne 0 ]]; then
    echo "$failures macOS scenario(s) failed" >&2
    exit 1
fi
echo "macOS UI scenarios passed"
