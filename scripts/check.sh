#!/usr/bin/env bash
# Everything: lint, boundary rules, package build and tests, both app targets in Debug and Release. Before a release, and after a
# change to the build itself. Before an ordinary commit, scripts/verify.sh runs the part a change can affect.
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

source scripts/app-checks.sh

# Test data, including development secrets files, must not stay behind. Only names that appeared during this run count.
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
check_nothing_left "$TEMP_BEFORE"
rm -f "$TEMP_BEFORE"

if [[ "$APPS" -eq 1 ]]; then
    step "xcodegen"
    xcodegen generate --quiet
    build_debug_apps
    build_release_apps_and_check_clean
fi

step "check passed"
