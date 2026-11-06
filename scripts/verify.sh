#!/usr/bin/env bash
# The check before a commit: only what the change can affect, worked out from the paths it touched (scripts/verify-plan.py).
# scripts/check.sh stays the whole thing, for a release and for changes to the build. See "Which tests to run" in docs/TESTING.md.
#
#   scripts/verify.sh               the working tree against HEAD, untracked files included
#   scripts/verify.sh --base REF    everything since REF as well, for several commits
#   scripts/verify.sh --plan        says what it would run, and runs nothing
#
# Never runs a UI suite. It names the Mac scenarios that could show the change, to run by hand if a person would see it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BASE=HEAD
PLAN_ONLY=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --base) BASE="$2"; shift 2 ;;
        --plan) PLAN_ONLY=1; shift ;;
        *) echo "usage: scripts/verify.sh [--base REF] [--plan]" >&2; exit 2 ;;
    esac
done

step() { printf '\n==> %s\n' "$*"; }
bounded() { perl -e 'alarm shift; exec @ARGV' "$@"; }

for tool in swift swiftlint xcodegen xcodebuild perl python3; do
    command -v "$tool" >/dev/null || { echo "error: missing tool: $tool" >&2; exit 1; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/verify.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# No rename detection: a moved file changes the module it left as well as the one it went to.
{ git diff --no-renames --name-only "$BASE"; git ls-files --others --exclude-standard; } | sort -u >"$WORK/paths"
git diff --no-renames "$BASE" >"$WORK/diff"
# Untracked files are all new lines.
while IFS= read -r path; do
    [[ -f "$path" ]] || continue
    echo "diff --git a/$path b/$path" >>"$WORK/diff"
    # Bytes, not text: a fixture may be binary, which sed in a UTF-8 locale gives up on.
    LC_ALL=C sed 's/^/+/' "$path" >>"$WORK/diff"
done < <(git ls-files --others --exclude-standard)

if [[ ! -s "$WORK/paths" ]]; then
    echo "nothing changed against $BASE"
    exit 0
fi
swift package dump-package >"$WORK/package.json"
python3 -I scripts/verify-plan.py "$WORK/package.json" "$WORK/diff" <"$WORK/paths" >"$WORK/plan"

value() { sed -n "s/^$1=//p" "$WORK/plan" | head -1; }
echo "changed against $BASE: $(wc -l <"$WORK/paths" | tr -d ' ') path(s)"
sed -n 's/^why=/  /p' "$WORK/plan"
UI="$(value ui)"
[[ -n "$UI" ]] && echo "  UI that could show it, not run here: $UI"
[[ "$PLAN_ONLY" -eq 1 ]] && exit 0

start=$SECONDS
if [[ ! -d Vendor/artifacts/CLibSSH2.xcframework || ! -d Vendor/artifacts/COpenSSL.xcframework ]]; then
    step "native artifacts missing, building"
    scripts/build-native.sh
fi
if [[ "$(value boundary_self)" == 1 ]]; then
    step "boundary rule self-test"
    scripts/test-boundaries.sh
fi

if [[ "$(value swift)" == 1 ]]; then
    step "swiftlint"
    swiftlint lint --strict --quiet
    step "boundary rules"
    perl scripts/check-boundaries.pl .
    step "swift build"
    bounded 900 swift build
fi

source scripts/app-checks.sh
temp_names >"$WORK/temp-before"

TESTS="$(value tests)"
case "$TESTS" in
    none) ;;
    all)
        step "swift test, all"
        scripts/run-tests.sh
        ;;
    *)
        filter="^($(echo "$TESTS" | sed 's/,/|/g'))\\."
        step "swift test, $TESTS"
        scripts/run-tests.sh --filter "$filter"
        ;;
esac

if [[ "$(value memory)" == 1 ]]; then
    step "memory bounds, each alone"
    NYA_MEMORY_SOLO=1 NYA_TEST_BOUND=300 scripts/run-tests.sh --filter LocalFilesMemoryTests
    NYA_MEMORY_SOLO=1 NYA_TEST_BOUND=300 scripts/run-tests.sh --filter FixtureFilesMemoryTests
fi

if [[ "$TESTS" != none || "$(value memory)" == 1 ]]; then
    step "tests left nothing in the temporary directories"
    check_nothing_left "$WORK/temp-before"
fi

if [[ "$(value apps)" == 1 || "$(value release)" == 1 ]]; then
    if grep -qE '^(project\.yml|Apps/)' "$WORK/paths" || [[ ! -d NyaTerminal.xcodeproj ]]; then
        step "xcodegen"
        xcodegen generate --quiet
    fi
    build_debug_apps
fi
[[ "$(value release)" == 1 ]] && build_release_apps_and_check_clean

step "verify passed in $((SECONDS - start))s"
[[ -n "$UI" ]] && echo "UI that could show it, not run: $UI. Run one only if a person would see the change, see docs/TESTING.md."
exit 0
