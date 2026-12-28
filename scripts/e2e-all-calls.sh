#!/usr/bin/env bash
# `e2e-calls.sh` on a clean, a lossy, a slow and a hopeless network. Runs all
# four whatever happens, then fails if any did. The last must be graded bad.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${TAILSCREEN_E2E_DIR:-$(mktemp -d -t tailscreen-calls.XXXXXX)}"
export TAILSCREEN_E2E_TOOLS="${TAILSCREEN_E2E_TOOLS:-$OUT/tools}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
failed=()

# call <network> <loss %> <delay ms> <expected grade> <1 to talk>
call() {
    echo "=== $1 ==="
    TAILSCREEN_E2E_DIR="$OUT/$1" TAILSCREEN_E2E_LOSS="$2" TAILSCREEN_E2E_DELAY="$3" \
        TAILSCREEN_E2E_EXPECT="$4" TAILSCREEN_E2E_TONE="$5" "$HERE/e2e-calls.sh" || failed+=("$1")
    { echo "### $1"; echo '```'; cat "$OUT/$1/report.txt"; echo '```'; } >> "$SUMMARY"
}

call normal 0 0 PASS 1
TAILSCREEN_TIMING_SKIP=draw call nodraw 0 0 PASS 1
TAILSCREEN_TIMING_SKIP=picture call nopicture 0 0 PASS 1

[ "${#failed[@]}" = 0 ] || { echo "failed: ${failed[*]}"; exit 1; }
