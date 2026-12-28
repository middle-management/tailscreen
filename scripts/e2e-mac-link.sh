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
# TAILSCREEN_E2E_SIDE=sharer or viewer runs that side alone, for a call with
# another machine; see `e2e-calls.sh`, which trades the same files.
#
# Exits 75 if the call was bad only because the Mac was too busy to run it: worth
# one more try. `waits.txt` has every wait.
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
SIDES="${TAILSCREEN_E2E_SIDE:-sharer viewer}"
PEER_WAIT="${TAILSCREEN_E2E_PEER_WAIT:-300}"
IMPAIRED=""
if [ "${TAILSCREEN_E2E_TONE:-0}" = 1 ]; then
    export TAILSCREEN_VOICE_TEST_TONE=1 TAILSCREEN_AUTOSTART_MIC=1
fi
mkdir -p "$OUT" "$TOOLS"
REPORT="$OUT/report.txt"
: > "$REPORT"
PIDS=()

report() { echo "$*" | tee -a "$REPORT"; }
runs() { [[ " $SIDES " == *" $1 "* ]]; }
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

# wait_path <seconds> <path that must appear>
wait_path() {
    local deadline=$((SECONDS + $1))
    until [ -e "$2" ]; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 1
    done
}

[ -x "$BIN" ] || { echo "no debug build at $BIN; run make build" >&2; exit 2; }
command -v gstdbuf >/dev/null || { echo "gstdbuf missing: brew install coreutils" >&2; exit 2; }

RELAY_ARGS=()
if [ "$SIDES" = "sharer viewer" ]; then
    [ -x "$TOOLS/localderp" ] || (cd "$ROOT/web/viewer" && go build -o "$TOOLS/localderp" ./cmd/localderp)
    "$TOOLS/localderp" -host 127.0.0.1 > "$OUT/relay.log" 2>&1 &
    RELAY=$!
    PIDS+=("$RELAY")
    wait_for 15 "$OUT/relay.log" 'LOCALDERP derpmap=' "$RELAY" || fail "relay"
    MAP="$(sed -nE 's/.*LOCALDERP derpmap=([^ ]+).*/\1/p' "$OUT/relay.log")"
    # An NSArgumentDomain default, so no setting is written.
    RELAY_ARGS=(-linkShareRelayURL "$MAP")
    report "PASS relay"
fi

# Built before the call: compiling during it would load the machine under test.
GRADER="$TOOLS/grader"
if runs sharer && [ ! -x "$GRADER" ]; then
    swift build --package-path "$ROOT/Packages/TailscreenKit" --product tailscreen-diagnostics-merge
    cp "$(swift build --package-path "$ROOT/Packages/TailscreenKit" --show-bin-path)/tailscreen-diagnostics-merge" "$GRADER"
fi

if runs sharer; then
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

    TAILSCREEN_INSTANCE=e2e-sharer TAILSCREEN_AUTOSTART_SHARE=link \
        TAILSCREEN_AUTOSHARE_DISPLAY=1 TAILSCREEN_AUTOSHARE_LINK=1 \
        TAILSCREEN_APPROVE_GUESTS=1 TAILSCREEN_DEBUG_FEC=1 \
        TAILSCREEN_DIAGNOSTICS=1 TAILSCREEN_DIAGNOSTICS_EXPORT_DIR="$OUT/diagnostics/sharer" \
        gstdbuf -oL -eL "$BIN" ${RELAY_ARGS[@]+"${RELAY_ARGS[@]}"} > "$OUT/sharer.log" 2>&1 &
    SHARER=$!
    PIDS+=("$SHARER")
    wait_for 120 "$OUT/sharer.log" 'E2E_MARKER shareLink token=' "$SHARER" || fail "capture + link"
    TOKEN="$(sed -nE 's/.*E2E_MARKER shareLink token=([^ ]+).*/\1/p' "$OUT/sharer.log" | head -1)"
    report "PASS capture + link"
    shot "sharing"
    mkdir -p "$OUT/sharer"
    echo "$TOKEN" > "$OUT/sharer/token.part"
    mv "$OUT/sharer/token.part" "$OUT/sharer/token"
fi

# Another program's threads, at the priorities the voice path uses: when these
# wait for a processor, so does Tailscreen. A real-time thread wakes them, since
# macOS slows ordinary timers to save power.
if [ "${TAILSCREEN_E2E_TONE:-0}" = 1 ] && [ "$SIDES" = "sharer viewer" ]; then
    [ -x "$TOOLS/waits" ] || cat > "$TOOLS/waits.swift" <<'SWIFT'
import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
var base = mach_timebase_info_data_t()
mach_timebase_info(&base)
let ticksPerMs = Double(base.denom) / Double(base.numer) * 1e6

var bells: [DispatchSemaphore] = []
for (name, qos) in [("interactive", QualityOfService.userInteractive), ("default", .default)] {
    let bell = DispatchSemaphore(value: 0)
    bells.append(bell)
    let thread = Thread {
        var last = mach_absolute_time()
        while true {
            bell.wait()
            let now = mach_absolute_time()
            let ms = Double(now - last) / ticksPerMs
            last = now
            guard ms > 30 else { continue }
            let from = Date().timeIntervalSince1970 - ms / 1000
            print("waited \(name) \(String(format: "%.3f", from)) \(Int(ms))")
        }
    }
    thread.qualityOfService = qos
    thread.start()
}

var policy = thread_time_constraint_policy_data_t(
    period: UInt32(10 * ticksPerMs), computation: UInt32(0.5 * ticksPerMs),
    constraint: UInt32(2 * ticksPerMs), preemptible: 1)
let size = MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size
let set = withUnsafeMutablePointer(to: &policy) {
    $0.withMemoryRebound(to: integer_t.self, capacity: size) {
        thread_policy_set(
            pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY),
            $0, mach_msg_type_number_t(size))
    }
}
guard set == KERN_SUCCESS else { fatalError("not real-time: \(set)") }
print("watching")
while true {
    mach_wait_until(mach_absolute_time() + UInt64(10 * ticksPerMs))
    for bell in bells { bell.signal() }
}
SWIFT
    [ -x "$TOOLS/waits" ] || swiftc -swift-version 5 "$TOOLS/waits.swift" -o "$TOOLS/waits"
    "$TOOLS/waits" > "$OUT/waits.txt" 2>&1 &
    PIDS+=("$!")
fi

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

if runs viewer; then
    TOKEN="$(cat "$OUT/sharer/token")"
    [ -n "$TOKEN" ] || fail "the other machine shared no link"
    TAILSCREEN_INSTANCE=e2e-viewer TAILSCREEN_AUTOJOIN_LINK="$TOKEN" TAILSCREEN_DEBUG_FEC=1 \
        TAILSCREEN_DIAGNOSTICS=1 TAILSCREEN_DIAGNOSTICS_EXPORT_DIR="$OUT/diagnostics/viewer" \
        gstdbuf -oL -eL "$BIN" ${RELAY_ARGS[@]+"${RELAY_ARGS[@]}"} > "$OUT/viewer.log" 2>&1 &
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
        ! runs sharer || sample "$SHARER" 1 -file "$OUT/sharer-stacks.txt" > /dev/null 2>&1 || true
    fi
    ! runs sharer || kill -0 "$SHARER" 2>/dev/null || fail "sustained: sharer exited"
    kill -0 "$VIEWER" 2>/dev/null || fail "sustained: viewer exited"
    if grep -aE 'Receive\(VS\): (denied|sharer stopped|idle)|Client disconnected' "$OUT/viewer.log"; then
        fail "sustained: session ended"
    fi
    report "PASS still connected after ${SUSTAIN}s"
else
    wait_for "$PEER_WAIT" "$OUT/sharer.log" 'Viewer approved' "$SHARER" || fail "the other machine never joined"
    # Stop soon after the viewer does: 15 s of silence is graded as a lost viewer.
    sleep $((SUSTAIN + 10))
    kill -0 "$SHARER" 2>/dev/null || fail "sustained: sharer exited"
    report "PASS the other machine joined"
fi

# Only the apps, not their groups: a capture helper killed with its parent
# would be recorded as a crash. Each app exports on SIGTERM.
kill -TERM ${SHARER:+"$SHARER"} ${VIEWER:+"$VIEWER"}
for side in $SIDES; do
    deadline=$((SECONDS + 15))
    until compgen -G "$OUT/diagnostics/$side/*.jsonl" > /dev/null; do
        [ "$SECONDS" -lt "$deadline" ] || fail "diagnostics: $side exported nothing"
        sleep 1
    done
done
report "PASS diagnostics exported"
runs sharer || exit 0
if ! runs viewer; then
    wait_path "$PEER_WAIT" "$OUT/peer" || fail "the other machine sent nothing back"
    sed 's/^/other machine: /' "$OUT/peer/report.txt" | tee -a "$REPORT"
    cp -r "$OUT/peer/diagnostics/viewer" "$OUT/diagnostics/" || fail "the other machine recorded nothing"
fi
# The grader passes a side that recorded no call, having nothing against it.
jq -e 'select(.event == "hello.ack.sent")' "$OUT"/diagnostics/sharer/*.jsonl > /dev/null \
    || fail "diagnostics: the sharer recorded no call"
jq -e 'select(.event == "hello.ack.received")' "$OUT"/diagnostics/viewer/*.jsonl > /dev/null \
    || fail "diagnostics: the viewer recorded no call"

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
if [ "$EXPECT:$rc" = PASS:3 ] && [ -f "$OUT/waits.txt" ]; then
    starved=0
    WHY="$("$ROOT/scripts/mac-starved.sh" "$OUT/waits.txt" "$OUT/verdict.txt" "${BUNDLES[@]}")" || starved=$?
    if [ "$starved" = 0 ]; then
        report "FAIL call verdict, but $WHY"
        exit 75
    fi
    report "not the Mac's fault: $WHY"
fi
case "$EXPECT:$rc" in
    PASS:0) ;;
    FAIL:3) report "PASS the verdict caught the bad network" ;;
    *) fail "call verdict: expected $EXPECT, got exit $rc" ;;
esac
