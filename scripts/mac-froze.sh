#!/usr/bin/env bash
# mac-froze.sh <freezes.txt> <verdict.txt> <diagnostics .jsonl>...
#
# Succeeds only if the Mac explains a bad grade: every failure is sound that
# ran dry or was thrown away, and every window that lost sound holds a freeze
# or began within a second of one, when its backlog arrives.
# One bad window without a freeze is the app's, and the grade stands.
set -euo pipefail

MIN_MS="${TAILSCREEN_E2E_FREEZE_MS:-100}"
FREEZES="$1"
VERDICT="$2"
shift 2

grep -q '^watching$' "$FREEZES" || { echo "nothing watched the Mac for freezes"; exit 1; }
FAILURES="$(grep -E '^ +FAIL ' "$VERDICT" || true)"
[ -n "$FAILURES" ] || { echo "nothing failed"; exit 1; }
if OTHER="$(grep -vE '^ +FAIL +audio .*(sound ran dry|sound that had arrived was thrown away) in ' <<< "$FAILURES")"; then
    echo "a freeze does not explain:$OTHER"
    exit 1
fi

# 3 is the grader's `audioGlitchesPerWindow`.
jq -rn --rawfile log "$FREEZES" --argjson min "$MIN_MS" '
    def epoch: capture("^(?<s>[^.Z]+)(?<f>\\.[0-9]+)?Z$")
        | (.s + "Z" | fromdateiso8601) + ("0" + (.f // ".0") | tonumber);
    [$log | split("\n")[] | select(startswith("froze ")) | split(" ")
        | {from: (.[1] | tonumber), ms: (.[2] | tonumber)} | select(.ms >= $min)] as $freezes
    | [inputs | select(.event == "audio.summary")
        | select((.fields.underruns // 0) >= 3 or (.fields.overruns // 0) >= 3)
        | (.at | epoch) as $end | ($end - .fields.window_ms / 1000) as $start
        | {at, worst: ([$freezes[] | select(.from < $end and .from + .ms / 1000 > $start - 1) | .ms] | max)}]
    | (map(select(.worst == null)) | length) as $unexplained
    | if length == 0 then "no window lost sound", false
      elif $unexplained > 0 then
        "\($unexplained) of \(length) windows lost sound with no freeze of \($min) ms", false
      else "the Mac froze for up to \(map(.worst) | max) ms, in every window that lost sound", true end
    ' "$@" | {
    read -r why
    read -r explained
    echo "$why"
    [ "$explained" = true ]
}
