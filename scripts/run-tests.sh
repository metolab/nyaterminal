#!/usr/bin/env bash
# Runs `swift test` under a watchdog, so that a hang fails instead of stalling.
#
#   scripts/run-tests.sh [swift test arguments]
#
# The bound is 15 minutes for a full run and 10 for a filtered one, or NYA_TEST_BOUND seconds. Past
# it, every process below this run gets a `sample` in .build/check-logs, then the whole tree is
# killed and the exit status is 124. Only descendants of this run are ever signalled.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ $# -gt 0 ]]; then default_bound=600; else default_bound=900; fi
BOUND="${NYA_TEST_BOUND:-$default_bound}"
LOG_DIR="$ROOT/.build/check-logs"
mkdir -p "$LOG_DIR"

descendants() { # pid
    local child
    for child in $(pgrep -P "$1" 2>/dev/null); do
        descendants "$child"
        echo "$child"
    done
}

kill_tree() { # pid
    local victims
    victims="$(descendants "$1") $1"
    # shellcheck disable=SC2086
    kill -TERM $victims 2>/dev/null
    sleep 3
    # shellcheck disable=SC2086
    kill -KILL $victims 2>/dev/null
}

# Everything the run prints is kept, so that a hang can say which tests had started and not ended.
OUTPUT="$LOG_DIR/test-output.log"
swift test "$@" > >(tee "$OUTPUT") 2>&1 &
test_pid=$!
trap 'kill_tree "$test_pid"; exit 130' INT TERM

start=$SECONDS
while kill -0 "$test_pid" 2>/dev/null; do
    if (( SECONDS - start >= BOUND )); then
        stamp="$(date +%Y%m%d-%H%M%S)"
        echo "error: tests still running after ${BOUND}s, sampling and killing them" >&2
        for pid in $(descendants "$test_pid"); do
            if ps -o command= -p "$pid" | grep -q 'xctest\|swiftpm-testing-helper'; then
                sample "$pid" 2 -file "$LOG_DIR/hang-$stamp-$pid.txt" >/dev/null 2>&1 \
                    && echo "sample: $LOG_DIR/hang-$stamp-$pid.txt" >&2
            fi
        done
        echo "tests that started and never ended:" >&2
        perl -ne '$s{$1}=1 if /Test (\w+)\(.*? started\./; delete $s{$1} if /Test (\w+)\(.*? (passed|failed|skipped)/;
            END { print "  $_\n" for sort keys %s }' "$OUTPUT" | tee "$LOG_DIR/hang-$stamp-unfinished.txt" >&2
        kill_tree "$test_pid"
        exit 124
    fi
    sleep 1
done
wait "$test_pid"
