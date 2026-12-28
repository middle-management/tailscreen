#!/usr/bin/env bash
# Two real Tailscreen instances on one Linux or Windows machine call each other
# by share link through a loopback relay: no tailnet or sign-in. Prints one
# PASS/FAIL line per stage, then grades the call from both sides' diagnostics.
# The Mac's is `e2e-mac-link.sh`.
#
# TAILSCREEN_E2E_TONE=1 has both sides talk, each sending a 440 Hz tone in place
# of a microphone, so the grade covers sound too. Voice has no repair for lost
# packets, so it is graded bad on a lossy network.
# TAILSCREEN_E2E_LOSS (percent) and TAILSCREEN_E2E_DELAY (ms), each way, put
# the call on a bad network. That sends it through the relay, which does the
# losing and delaying, so it needs no root and works the same on Windows.
# TAILSCREEN_E2E_EXPECT=FAIL inverts the grade, for a network no call survives:
# it proves the verdict notices.
# TAILSCREEN_E2E_SIDE=sharer or viewer runs that side alone, for a call between
# two machines (`calls.yml`, `mac-calls.yml`) over the public relays. The two trade files: the
# viewer needs the sharer's link in $OUT/sharer/token, and the sharer waits for
# what the viewer recorded in $OUT/peer, then grades both.
# TAILSCREEN_E2E_RELAY_MAP_URL replaces the public relays.
#
# TAILSCREEN_BIN must be built with TAILSCREEN_E2E_HOOKS=1. On Linux this also
# needs Xvfb, xcompmgr, libx11-dev, PipeWire with its ALSA plugin, and
# WirePlumber. On Windows it runs under Git Bash, on a desktop.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
case "$(uname -s)" in
    Linux) HOST=linux EXE="" ;;
    MINGW* | MSYS*) HOST=windows EXE=.exe ;;
    Darwin) exec "$ROOT/scripts/e2e-mac-link.sh" ;;
    *) echo "unknown system" >&2; exit 2 ;;
esac

BIN="${TAILSCREEN_BIN:-$ROOT/Apps/linux/.build/debug/tailscreen}"
OUT="${TAILSCREEN_E2E_DIR:-$(mktemp -d -t tailscreen-calls.XXXXXX)}"
# Six 5 s windows: with fewer, one bad window is enough to fail a call.
SUSTAIN="${TAILSCREEN_E2E_SUSTAIN:-30}"
# Helpers are built here; share it between runs to build them once.
TOOLS="${TAILSCREEN_E2E_TOOLS:-$OUT}"
LOSS="${TAILSCREEN_E2E_LOSS:-0}"
DELAY="${TAILSCREEN_E2E_DELAY:-0}"
EXPECT="${TAILSCREEN_E2E_EXPECT:-PASS}"
TONE="${TAILSCREEN_E2E_TONE:-0}"
SIDES="${TAILSCREEN_E2E_SIDE:-sharer viewer}"
PEER_WAIT="${TAILSCREEN_E2E_PEER_WAIT:-300}"
mkdir -p "$OUT" "$TOOLS"
REPORT="$OUT/report.txt"
DUMPS="$OUT/dumps"
: > "$REPORT"
PIDS=()
declare -A SCREENS=()

report() { echo "$*" | tee -a "$REPORT"; }
runs() { [[ " $SIDES " == *" $1 "* ]]; }
alive() { kill -0 "$1" 2>/dev/null; }
# A path the app can read; Git Bash's own form means nothing to it.
native() { if [ "$HOST" = windows ]; then cygpath -m "$1"; else echo "$1"; fi; }

cleanup() {
    local rc=$?
    trap - EXIT
    for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill -KILL "$pid" 2>/dev/null || true; done
    echo "artifacts: $OUT"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# shot <name>: what is on screen, for whoever reads a failure. Best effort.
shot() {
    if [ "$HOST" = windows ]; then
        powershell -NoProfile -Command "
            Add-Type -AssemblyName System.Windows.Forms, System.Drawing
            \$screen = [System.Windows.Forms.SystemInformation]::VirtualScreen
            \$picture = New-Object System.Drawing.Bitmap(\$screen.Width, \$screen.Height)
            [System.Drawing.Graphics]::FromImage(\$picture).CopyFromScreen(0, 0, 0, 0, \$picture.Size)
            \$picture.Save('$(native "$OUT/$1.png")')" || true
    elif command -v import > /dev/null; then
        for side in "${!SCREENS[@]}"; do
            timeout 10 import -display "${SCREENS[$side]}" -window root "$OUT/$1-$side.png" || true
        done
    fi
}

# crash <setup|watch|report> <path>: see the script.
crash() {
    TAILSCREEN_BIN="$(cygpath -w "$BIN")" powershell -NoProfile -ExecutionPolicy Bypass \
        -File "$(native "$ROOT/scripts/e2e-windows-crash.ps1")" "$@"
}

fail() {
    report "FAIL $1"
    shot failed
    # A Windows GUI app has no output; it logs to a file.
    for log in "$OUT"/*.log "$OUT"/home-*/Tailscreen/logs/*.log "$OUT"/*/problem "$OUT"/*/share-problem; do
        [ -s "$log" ] || continue
        echo "--- tail of ${log#"$OUT"/}"
        tail -n 60 "$log"
    done
    if [ "$HOST" = windows ]; then
        crash report "$(cygpath -w "$DUMPS")" > "$OUT/crash.txt" 2>&1 || true
        echo "--- crash"
        cat "$OUT/exit-codes.txt" "$OUT/crash.txt" 2>/dev/null | head -n 400 || true
    fi
    exit 1
}

# wait_for <seconds> <file that must appear> <pid that must stay alive>
wait_for() {
    local deadline=$((SECONDS + $1))
    while [ "$SECONDS" -lt "$deadline" ]; do
        [ -e "$2" ] && return 0
        alive "$3" || { echo "process $3 exited"; return 1; }
        sleep 0.5
    done
    return 1
}

# start <log name> <command…>, leaving its process id in STARTED
start() {
    local log="$OUT/$1.log"
    shift
    "$@" > "$log" 2>&1 &
    STARTED=$!
    PIDS+=("$STARTED")
}

[ -x "$BIN" ] || { echo "no app at $BIN; build it with TAILSCREEN_E2E_HOOKS=1" >&2; exit 2; }

[ "$SIDES" != "sharer viewer" ] || [ -x "$TOOLS/localderp$EXE" ] \
    || (cd "$ROOT/web/viewer" && go build -o "$(native "$TOOLS")/localderp$EXE" ./cmd/localderp)
# Built before the call: compiling during it would load the machine under test.
GRADER="$TOOLS/grader$EXE"
if runs sharer && [ ! -x "$GRADER" ]; then
    swift build --package-path "$ROOT/Packages/TailscreenKit" --product tailscreen-diagnostics-merge
    cp "$(swift build --package-path "$ROOT/Packages/TailscreenKit" --show-bin-path)/tailscreen-diagnostics-merge$EXE" "$GRADER"
fi

MAP="${TAILSCREEN_E2E_RELAY_MAP_URL:-}"
if [ "$SIDES" = "sharer viewer" ]; then
    start relay "$TOOLS/localderp$EXE" -host 127.0.0.1 -loss "$LOSS" -delay "${DELAY}ms"
    RELAY=$STARTED
    for _ in $(seq 30); do
        MAP="$(sed -nE 's/.*LOCALDERP derpmap=([^ ]+).*/\1/p' "$OUT/relay.log")"
        [ -z "$MAP" ] || break
        alive "$RELAY" || fail "relay"
        sleep 0.5
    done
    [ -n "$MAP" ] || fail "relay"
    if [ "$LOSS" != 0 ] || [ "$DELAY" != 0 ]; then
        export TS_DEBUG_ALWAYS_USE_DERP=1
        report "PASS relay, losing $LOSS% and adding $DELAY ms each way"
    else
        report "PASS relay"
    fi
fi

SHARER_ENV=() VIEWER_ENV=()
if [ "$HOST" = linux ]; then
    [ -x "$TOOLS/motion" ] || cc -O1 "$ROOT/scripts/e2e-motion-x11.c" -o "$TOOLS/motion" -lX11
    # A screen each, so the viewer's window is not in the picture it is showing,
    # and a session bus each: on one bus the second app hands over to the first
    # and exits.
    for side in $SIDES; do
        mkdir -p "$OUT/home-$side"
        mkfifo "$OUT/display-$side" 2>/dev/null || true
        Xvfb -displayfd 9 -screen 0 1280x800x24 -nolisten tcp 9<> "$OUT/display-$side" \
            > "$OUT/xvfb-$side.log" 2>&1 &
        PIDS+=("$!")
        read -r -t 15 number < "$OUT/display-$side" || fail "screen for the $side"
        SCREENS[$side]=":$number"
        DISPLAY=":$number" start "compositor-$side" xcompmgr
        [ "$side" = viewer ] || DISPLAY=":$number" start motion "$TOOLS/motion"
        start "bus-$side" dbus-daemon --session --nofork --print-address=1
        for _ in $(seq 20); do [ -s "$OUT/bus-$side.log" ] && break; sleep 0.25; done
        DBUS_SESSION_BUS_ADDRESS="$(grep -m1 '^unix:' "$OUT/bus-$side.log")" || fail "bus"
        export DBUS_SESSION_BUS_ADDRESS
        # Software GL, and state of its own.
        declare -n vars="${side^^}_ENV"
        vars=(DISPLAY=":$number" DBUS_SESSION_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS" HOME="$OUT/home-$side"
            XDG_SESSION_TYPE=x11 LIBGL_ALWAYS_SOFTWARE=1)
        unset -n vars
    done
    unset WAYLAND_DISPLAY

    # A sound card with no hardware that still plays in real time. ALSA's own
    # null device does not, and playing in real time is what is under test.
    XDG_RUNTIME_DIR="$(mktemp -d)"
    export XDG_RUNTIME_DIR
    start pipewire pipewire
    for _ in $(seq 20); do [ -e "$XDG_RUNTIME_DIR/pipewire-0" ] && break; sleep 0.25; done
    # Its Bluetooth part stops the whole thing where there is no login manager.
    cp -r /usr/share/wireplumber "$XDG_RUNTIME_DIR/wireplumber"
    sed -i '/bluetooth.lua/d' "$XDG_RUNTIME_DIR/wireplumber/wireplumber.conf"
    WIREPLUMBER_CONFIG_DIR="$XDG_RUNTIME_DIR/wireplumber" \
        WIREPLUMBER_DATA_DIR="$XDG_RUNTIME_DIR/wireplumber" start wireplumber wireplumber
    pw-cli create-node adapter '{ factory.name=support.null-audio-sink node.name=calls
        media.class=Audio/Sink object.linger=true audio.position=[FL FR] }' > /dev/null \
        || fail "sound card"
    for side in $SIDES; do
        echo 'pcm.!default { type pipewire }' > "$OUT/home-$side/.asoundrc"
    done
    # An app that opens a sound card nobody is running waits for it forever.
    sleep 1
    alive "$STARTED" || fail "sound card"
else
    mkdir -p "$DUMPS"
    # Changes the machine's crash settings, so not on anyone's own.
    [ -z "${GITHUB_ACTIONS:-}" ] || crash setup "$(cygpath -w "$DUMPS")" || true
    start exits powershell -NoProfile -ExecutionPolicy Bypass \
        -File "$(native "$ROOT/scripts/e2e-windows-crash.ps1")" watch "$(cygpath -w "$OUT/exit-codes.txt")"
    if runs sharer; then
        start motion powershell -NoProfile -ExecutionPolicy Bypass \
            -File "$(native "$ROOT/scripts/e2e-motion-windows.ps1")"
    fi
    for side in $SIDES; do
        mkdir -p "$OUT/home-$side"
        declare -n vars="${side^^}_ENV"
        # Go turns Windows' crash reports off for the whole app, unless told this.
        vars=(LOCALAPPDATA="$(cygpath -w "$OUT/home-$side")" GOTRACEBACK=wer)
        unset -n vars
    done
fi

# launch <side> <variables…>
launch() {
    local side=$1
    shift
    rm -rf "${OUT:?}/$side" "$OUT/diagnostics/$side"
    mkdir -p "$OUT/$side"
    start "$side" env "$@" TAILSCREEN_AUTOSTART_MIC="$TONE" TAILSCREEN_DIAGNOSTICS=1 \
        TAILSCREEN_E2E_CONTROL_DIR="$(native "$OUT/$side")" \
        TAILSCREEN_DIAGNOSTICS_EXPORT_DIR="$(native "$OUT/diagnostics/$side")" "$BIN"
}

if runs sharer; then
    launch sharer "${SHARER_ENV[@]}" TAILSCREEN_AUTOSTART_SHARE=link TAILSCREEN_E2E_RELAY_MAP_URL="$MAP"
    SHARER=$STARTED
    wait_for 90 "$OUT/sharer/token" "$SHARER" || fail "capture + link"
    report "PASS capture + link"
fi

if runs viewer; then
    [ -s "$OUT/sharer/token" ] || fail "the other machine shared no link"
    launch viewer "${VIEWER_ENV[@]}" TAILSCREEN_AUTOJOIN_LINK="$(cat "$OUT/sharer/token")"
    VIEWER=$STARTED
    wait_for 90 "$OUT/viewer/first-frame" "$VIEWER" || fail "first decoded frame"
    report "PASS first decoded frame"

    sleep "$SUSTAIN"
    shot end
    ! runs sharer || alive "$SHARER" || fail "sustained: sharer exited"
    alive "$VIEWER" || fail "sustained: viewer exited"
    report "PASS still running after ${SUSTAIN}s"
else
    wait_for "$PEER_WAIT" "$OUT/sharer/joined" "$SHARER" || fail "the other machine never joined"
    # Stop soon after the viewer does: 15 s of silence is graded as a lost viewer.
    sleep $((SUSTAIN + 10))
    alive "$SHARER" || fail "sustained: sharer exited"
    report "PASS the other machine joined"
fi

for side in $SIDES; do touch "$OUT/$side/end"; done
for side in $SIDES; do
    if [ "$side" = sharer ]; then pid=$SHARER; else pid=$VIEWER; fi
    wait_for 20 "$OUT/$side/ended" "$pid" || [ -e "$OUT/$side/ended" ] \
        || fail "diagnostics: $side exported nothing"
done
if ! runs viewer; then
    wait_for "$PEER_WAIT" "$OUT/peer" $$ || fail "the other machine sent nothing back"
    sed 's/^/other machine: /' "$OUT/peer/report.txt" | tee -a "$REPORT"
    cp -r "$OUT/peer/diagnostics/viewer" "$OUT/diagnostics/" || fail "the other machine recorded nothing"
fi
# The grader passes a side that recorded no call, having nothing against it.
! runs sharer || jq -e 'select(.event == "hello.ack.sent")' "$OUT"/diagnostics/sharer/*.jsonl > /dev/null \
    || fail "diagnostics: the sharer recorded no call"
jq -e 'select(.event == "hello.ack.received")' "$OUT"/diagnostics/viewer/*.jsonl > /dev/null \
    || fail "diagnostics: the viewer recorded no call"
report "PASS diagnostics exported"

# The relay can only spoil a call that goes through it.
if [ "$LOSS" != 0 ]; then
    REPAIRS="$(cat "$OUT"/diagnostics/viewer/*.jsonl | jq -s '[.[]
        | select(.event == "transport.summary" and .role == "viewer")
        | .fields | (.nacks_sent // 0) + (.fec_recovered // 0)] | add // 0' | tr -d '\r')"
    [ "$REPAIRS" -gt 0 ] || fail "bad network: the call lost no packets, so it took another path"
    report "PASS call was lossy: $REPAIRS repairs"
fi

runs sharer || exit 0

if [ "$TONE" = 1 ]; then
    for side in sharer viewer; do
        cat "$OUT/diagnostics/$side"/*.jsonl | jq -se \
            '[.[] | select(.event == "audio.summary" and .fields.voice_streams > 0)] | length >= 3' \
            > /dev/null || fail "tone: the $side heard no voice"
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
