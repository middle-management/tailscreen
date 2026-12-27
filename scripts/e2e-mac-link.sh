#!/usr/bin/env bash
# Two real Tailscreen instances on one Mac, connected by share link through a
# loopback relay: no tailnet, headscale or sign-in. Prints one PASS/FAIL line
# per stage, so a failure says which layer stopped.
#
# Ends by grading both instances' diagnostics (`make call-verdict`), so a call
# that connects and is bad fails too.
#
# Needs a debug build (guest auto-approval is compiled out of release),
# `gstdbuf` (brew install coreutils), Go, and Screen Recording permission.
set -euo pipefail
set -m # each background job gets its own process group, killed as one

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${TAILSCREEN_BIN:-$ROOT/Apps/macOS/.build/debug/Tailscreen}"
OUT="${TAILSCREEN_E2E_DIR:-$(mktemp -d -t tailscreen-mac-link)}"
SUSTAIN="${TAILSCREEN_E2E_SUSTAIN:-45}"
mkdir -p "$OUT"
REPORT="$OUT/report.txt"
: > "$REPORT"
PIDS=()

report() { echo "$*" | tee -a "$REPORT"; }
shot() { screencapture -x "$OUT/$1.png" || true; }

cleanup() {
    local rc=$?
    trap - EXIT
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

(cd "$ROOT/web/viewer" && go build -o "$OUT/localderp" ./cmd/localderp)
"$OUT/localderp" -host 127.0.0.1 > "$OUT/relay.log" 2>&1 &
RELAY=$!
PIDS+=("$RELAY")
wait_for 15 "$OUT/relay.log" 'LOCALDERP derpmap=' "$RELAY" || fail "relay"
MAP="$(sed -nE 's/.*LOCALDERP derpmap=([^ ]+).*/\1/p' "$OUT/relay.log")"
report "PASS relay"

# Built before the call: compiling during it would load the machine under test.
swift build --package-path "$ROOT/Packages/TailscreenKit" --product tailscreen-diagnostics-merge
GRADER="$(swift build --package-path "$ROOT/Packages/TailscreenKit" --show-bin-path)/tailscreen-diagnostics-merge"

# A static screen starves the encoder, so keep something moving on it.
cat > "$OUT/motion.swift" <<'SWIFT'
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
swiftc -swift-version 5 "$OUT/motion.swift" -o "$OUT/motion"
"$OUT/motion" > "$OUT/motion.log" 2>&1 &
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

sleep "$SUSTAIN"
shot "viewing-end"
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

BUNDLES=("$OUT"/diagnostics/*/*.jsonl)
"$GRADER" "${BUNDLES[@]}" > "$OUT/timeline.txt" || true
rc=0
"$GRADER" --verdict "${BUNDLES[@]}" > "$OUT/verdict.txt" || rc=$?
report "$(cat "$OUT/verdict.txt")"
[ "$rc" -eq 0 ] || fail "call verdict (exit $rc)"
