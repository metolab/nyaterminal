#!/usr/bin/env bash
# Several machines for a long time, watched for growth. See docs/TESTING.md.
#
#   scripts/soak.sh [minutes]           default 20, on fixtures and an isolated Local machine
#   NYA_E2E_HOST=... scripts/soak.sh    with lyn as well, gently, in session nyatest and /tmp/nyatest only
#
# Under the watchdog, with room for setting up and tidying. Lines tagged `[soak]` are the numbers.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
MINUTES="${1:-20}"
export NYA_SOAK_MINUTES="$MINUTES"
export NYA_TEST_BOUND="$(python3 -c "print(int(float('$MINUTES') * 60 + 600))")"
exec scripts/run-tests.sh --filter SoakTests
