#!/usr/bin/env bash
# mac-starved.sh <waits.txt> <verdict.txt> <diagnostics .jsonl>...
#
# Succeeds only if a Mac too busy to run anything explains a bad grade: every
# failure is sound that ran dry or was thrown away, and in every window that lost
# sound, or the second before it, another program's top-priority thread waited
# too. One bad window without a wait is the app's, and the grade stands.
set -euo pipefail

# The least sound a player holds back: three packets of 20 ms.
MIN_MS="${TAILSCREEN_E2E_WAIT_MS:-60}"
WAITS="$1"
VERDICT="$2"
shift 2

grep -q '^watching$' "$WAITS" || { echo "nothing watched the Mac"; exit 1; }
FAILURES="$(grep -E '^ +FAIL ' "$VERDICT" || true)"
[ -n "$FAILURES" ] || { echo "nothing failed"; exit 1; }
if OTHER="$(grep -vE '^ +FAIL +audio .*(sound ran dry|sound that had arrived was thrown away) in ' <<< "$FAILURES")"; then
    echo "a busy Mac does not explain:$OTHER"
    exit 1
fi

# 3 is the grader's `audioGlitchesPerWindow`.
jq -rn --rawfile log "$WAITS" --argjson min "$MIN_MS" '
    def epoch: capture("^(?<s>[^.Z]+)(?<f>\\.[0-9]+)?Z$")
        | (.s + "Z" | fromdateiso8601) + ("0" + (.f // ".0") | tonumber);
    [$log | split("\n")[] | select(startswith("waited interactive ")) | split(" ")
        | {from: (.[2] | tonumber), ms: (.[3] | tonumber)} | select(.ms >= $min)] as $waits
    | [inputs | select(.event == "audio.summary")
        | select((.fields.underruns // 0) >= 3 or (.fields.overruns // 0) >= 3)
        | (.at | epoch) as $end | ($end - .fields.window_ms / 1000) as $start
        | {at, worst: ([$waits[] | select(.from < $end and .from + .ms / 1000 > $start - 1) | .ms] | max)}]
    | (map(select(.worst == null)) | length) as $unexplained
    | if length == 0 then "no window lost sound", false
      elif $unexplained > 0 then
        "\($unexplained) of \(length) windows lost sound with nothing else kept waiting \($min) ms", false
      else "the Mac kept other programs waiting up to \(map(.worst) | max) ms whenever sound was lost", true end
    ' "$@" | {
    read -r why
    read -r explained
    echo "$why"
    [ "$explained" = true ]
}
