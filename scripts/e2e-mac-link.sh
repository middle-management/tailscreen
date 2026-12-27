#!/usr/bin/env bash
# Two real Tailscreen instances on one Mac, connected by share link through a
# loopback relay: no tailnet, headscale or sign-in. Prints one PASS/FAIL line
# per stage, so a failure says which layer stopped.
#
# Ends by grading both instances' diagnostics (`make call-verdict`), so a call
# that connects and is bad fails too.
#
# TAILSCREEN_E2E_LOSS (percent) and TAILSCREEN_E2E_DELAY (ms, one way) put the
# call on a bad network, which needs passwordless sudo.
# TAILSCREEN_E2E_TONE=1 has both sides talk, each sending a 440 Hz tone in place
# of a microphone, so the grade covers sound too.
# TAILSCREEN_E2E_EXPECT=FAIL inverts the grade, for a network no call survives:
# it proves the verdict notices.
#
# Needs a debug build (guest auto-approval is compiled out of release),
# `gstdbuf` (brew install coreutils), Go, and Screen Recording permission.
set -euo pipefail
set -m # each background job gets its own process group, killed as one

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${TAILSCREEN_BIN:-$ROOT/Apps/macOS/.build/debug/Tailscreen}"
OUT="${TAILSCREEN_E2E_DIR:-$(mktemp -d -t tailscreen-mac-link)}"
# Six 5 s windows: with fewer, one bad window is enough to fail a call.
SUSTAIN="${TAILSCREEN_E2E_SUSTAIN:-30}"
# Helpers are built here; share it between runs to build them once.
TOOLS="${TAILSCREEN_E2E_TOOLS:-$OUT}"
LOSS="${TAILSCREEN_E2E_LOSS:-0}"
DELAY="${TAILSCREEN_E2E_DELAY:-0}"
EXPECT="${TAILSCREEN_E2E_EXPECT:-PASS}"
IMPAIRED=""
if [ "${TAILSCREEN_E2E_TONE:-0}" = 1 ]; then
    export TAILSCREEN_VOICE_TEST_TONE=1 TAILSCREEN_AUTOSTART_MIC=1
fi
mkdir -p "$OUT" "$TOOLS"
REPORT="$OUT/report.txt"
: > "$REPORT"
PIDS=()

report() { echo "$*" | tee -a "$REPORT"; }
shot() { screencapture -x "$OUT/$1.png" || true; }

cleanup() {
    local rc=$?
    trap - EXIT
    if [ -n "$IMPAIRED" ]; then sudo -n "$ROOT/scripts/net-impair.sh" down || true; fi
    for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill -TERM -- "-$pid" 2>/dev/null || true; done
    sleep 4 # the capture helper needs ~3 s to stop its SCStream cleanly
    for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill -KILL -- "-$pid" 2>/dev/null || true; done
    echo "artifacts: $OUT"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
    report "FAIL $1"
    shot "failed"
    for log in "$OUT"/*.log; do
        echo "--- tail of $(basename "$log")"
        tail -n 60 "$log"
    done
    exit 1
}

# wait_for <seconds> <file> <extended regex> <pid that must stay alive>
wait_for() {
    local deadline=$((SECONDS + $1))
    while [ "$SECONDS" -lt "$deadline" ]; do
        grep -aqE "$3" "$2" && return 0
        kill -0 "$4" 2>/dev/null || { echo "process $4 exited"; return 1; }
        sleep 1
    done
    return 1
}

[ -x "$BIN" ] || { echo "no debug build at $BIN; run make build" >&2; exit 2; }
command -v gstdbuf >/dev/null || { echo "gstdbuf missing: brew install coreutils" >&2; exit 2; }

[ -x "$TOOLS/localderp" ] || (cd "$ROOT/web/viewer" && go build -o "$TOOLS/localderp" ./cmd/localderp)
"$TOOLS/localderp" -host 127.0.0.1 > "$OUT/relay.log" 2>&1 &
RELAY=$!
PIDS+=("$RELAY")
wait_for 15 "$OUT/relay.log" 'LOCALDERP derpmap=' "$RELAY" || fail "relay"
MAP="$(sed -nE 's/.*LOCALDERP derpmap=([^ ]+).*/\1/p' "$OUT/relay.log")"
report "PASS relay"

# Built before the call: compiling during it would load the machine under test.
GRADER="$TOOLS/grader"
if [ ! -x "$GRADER" ]; then
    swift build --package-path "$ROOT/Packages/TailscreenKit" --product tailscreen-diagnostics-merge
    cp "$(swift build --package-path "$ROOT/Packages/TailscreenKit" --show-bin-path)/tailscreen-diagnostics-merge" "$GRADER"
fi

# A static screen starves the encoder, so keep something moving on it.
[ -x "$TOOLS/motion" ] || cat > "$TOOLS/motion.swift" <<'SWIFT'
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
    styleMask: .borderless, backing: .buffered, defer: false)
window.level = .floating
window.orderFrontRegardless()
var hue: CGFloat = 0
Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
    hue = (hue + 0.01).truncatingRemainder(dividingBy: 1)
    window.backgroundColor = NSColor(hue: hue, saturation: 1, brightness: 1, alpha: 1)
    window.display()
}
app.run()
SWIFT
[ -x "$TOOLS/motion" ] || swiftc -swift-version 5 "$TOOLS/motion.swift" -o "$TOOLS/motion"
"$TOOLS/motion" > "$OUT/motion.log" 2>&1 &
PIDS+=("$!")

# The relay goes in as an NSArgumentDomain default, so no setting is written.
TAILSCREEN_INSTANCE=e2e-sharer TAILSCREEN_AUTOSTART_SHARE=link \
    TAILSCREEN_AUTOSHARE_DISPLAY=1 TAILSCREEN_AUTOSHARE_LINK=1 \
    TAILSCREEN_APPROVE_GUESTS=1 TAILSCREEN_DEBUG_FEC=1 \
    TAILSCREEN_DIAGNOSTICS=1 TAILSCREEN_DIAGNOSTICS_EXPORT_DIR="$OUT/diagnostics/sharer" \
    gstdbuf -oL -eL "$BIN" -linkShareRelayURL "$MAP" > "$OUT/sharer.log" 2>&1 &
SHARER=$!
PIDS+=("$SHARER")
wait_for 120 "$OUT/sharer.log" 'E2E_MARKER shareLink token=' "$SHARER" || fail "capture + link"
TOKEN="$(sed -nE 's/.*E2E_MARKER shareLink token=([^ ]+).*/\1/p' "$OUT/sharer.log" | head -1)"
report "PASS capture + link"
shot "sharing"

# Before the viewer joins, so the handshake suffers too.
if [ "$LOSS" != 0 ] || [ "$DELAY" != 0 ]; then
    IMPAIRED=1
    sudo -n "$ROOT/scripts/net-impair.sh" up --loss "$LOSS" --delay "$DELAY" || fail "impair network"
    MEASURED="$("$ROOT/scripts/net-impair.sh" probe)"
    # Half to one-and-a-half times: catches rules that do nothing or apply twice.
    echo "$MEASURED" | tr '=' ' ' | awk -v l="$LOSS" -v d="$DELAY" \
        '{ exit !($2 >= l * 0.5 && $2 <= l * 1.5 && $4 >= d * 0.9 && $4 <= d * 1.5 + 5) }' \
        || fail "impair network: asked loss=$LOSS delay=$DELAY, measured $MEASURED"
    report "PASS impair network: $MEASURED"
fi

TAILSCREEN_INSTANCE=e2e-viewer TAILSCREEN_AUTOJOIN_LINK="$TOKEN" TAILSCREEN_DEBUG_FEC=1 \
    TAILSCREEN_DIAGNOSTICS=1 TAILSCREEN_DIAGNOSTICS_EXPORT_DIR="$OUT/diagnostics/viewer" \
    gstdbuf -oL -eL "$BIN" -linkShareRelayURL "$MAP" > "$OUT/viewer.log" 2>&1 &
VIEWER=$!
PIDS+=("$VIEWER")
wait_for 60 "$OUT/viewer.log" 'Guest tunnel up' "$VIEWER" || fail "guest tunnel"
report "PASS guest tunnel"
wait_for 60 "$OUT/viewer.log" 'E2E_MARKER firstFrame' "$VIEWER" || fail "first decoded frame"
report "PASS first decoded frame: $(grep -aoE 'firstFrame width=.*' "$OUT/viewer.log" | head -1)"
shot "viewing-start"

# How busy the machine is, to tell an overloaded runner from a broken app.
top -l "$((SUSTAIN / 5))" -s 5 -n 12 -o cpu -stats pid,command,cpu,th > "$OUT/load.txt" 2>&1 &
PIDS+=("$!")
sleep "$SUSTAIN"
shot "viewing-end"
# Where each app is, for a picture that has stopped. Only then: `sample` pauses
# the app for long enough that a healthy call throws sound away and fails.
presented() { grep -ac 'presented frame' "$OUT/viewer.log" || true; }
BEFORE="$(presented)"
sleep 3 # the viewer logs every 60th frame, about one a second
if [ "$(presented)" = "$BEFORE" ]; then
    report "NOTE the picture has stopped; saved both apps' stacks"
    sample "$VIEWER" 1 -file "$OUT/viewer-stacks.txt" > /dev/null 2>&1 || true
    sample "$SHARER" 1 -file "$OUT/sharer-stacks.txt" > /dev/null 2>&1 || true
fi
kill -0 "$SHARER" 2>/dev/null || fail "sustained: sharer exited"
kill -0 "$VIEWER" 2>/dev/null || fail "sustained: viewer exited"
if grep -aE 'Receive\(VS\): (denied|sharer stopped|idle)|Client disconnected' "$OUT/viewer.log"; then
    fail "sustained: session ended"
fi
report "PASS still connected after ${SUSTAIN}s"

# Only the apps, not their groups: a capture helper killed with its parent
# would be recorded as a crash. Each app exports on SIGTERM.
kill -TERM "$SHARER" "$VIEWER"
for side in sharer viewer; do
    deadline=$((SECONDS + 15))
    until compgen -G "$OUT/diagnostics/$side/*.jsonl" > /dev/null; do
        [ "$SECONDS" -lt "$deadline" ] || fail "diagnostics: $side exported nothing"
        sleep 1
    done
done
report "PASS diagnostics exported"

# The probe shows loopback is lossy, not that this call was on it.
if [ "$LOSS" != 0 ]; then
    REPAIRS="$(cat "$OUT"/diagnostics/viewer/*.jsonl | jq -s '[.[]
        | select(.event == "transport.summary" and .role == "viewer")
        | .fields | (.nacks_sent // 0) + (.fec_recovered // 0)] | add // 0')"
    [ "$REPAIRS" -gt 0 ] || fail "impair network: the call lost no packets, so it took another path"
    report "PASS call was lossy: $REPAIRS repairs"
fi

if [ "${TAILSCREEN_E2E_TONE:-0}" = 1 ]; then
    for side in sharer viewer; do
        jq -se '[.[] | select(.event == "audio.summary" and .fields.voice_streams > 0)] | length >= 3' \
            "$OUT/diagnostics/$side"/*.jsonl > /dev/null || fail "tone: the $side heard no voice"
    done
    report "PASS both sides heard the tone"
fi

BUNDLES=("$OUT"/diagnostics/*/*.jsonl)
"$GRADER" "${BUNDLES[@]}" > "$OUT/timeline.txt" || true
rc=0
"$GRADER" --verdict "${BUNDLES[@]}" > "$OUT/verdict.txt" || rc=$?
report "$(cat "$OUT/verdict.txt")"
case "$EXPECT:$rc" in
    PASS:0) ;;
    FAIL:3) report "PASS the verdict caught the bad network" ;;
    *) fail "call verdict: expected $EXPECT, got exit $rc" ;;
esac
