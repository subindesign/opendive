#!/bin/bash
# Walk the companion pill through its seven states (idle, listening, thinking,
# working, paused, error, done) and capture one screenshot per state.
#
# The app is launched with OPENDIVE_OVERLAY_TOUR=1 (see AppDelegate), which
# takes ~3 s per state and logs "overlay tour: <state>" to ~/.opendive/app.log;
# this script follows that log and runs `screencapture -x` during each state.
#
# Usage: bash scripts/overlay_tour.sh [OUT_DIR]
#   OUT_DIR defaults to app/build/overlay-tour.
#   OPENDIVE_SKIP_BUILD=1 reuses the already-built app/build/OpenDive.app.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="${1:-$PWD/app/build/overlay-tour}"
APP="app/build/OpenDive.app"
LOG="$HOME/.opendive/app.log"
mkdir -p "$OUT" "$HOME/.opendive"
touch "$LOG"

if [ "${OPENDIVE_SKIP_BUILD:-0}" != "1" ]; then
    bash scripts/build_app.sh
fi

cleanup() {
    launchctl unsetenv OPENDIVE_OVERLAY_TOUR 2>/dev/null || true
    launchctl unsetenv OPENDIVE_NO_UPDATE_CHECK 2>/dev/null || true
}
trap cleanup EXIT

# Start from a clean app instance so the log lines and overlay state are ours.
pkill -f "MacOS/OpenDive" 2>/dev/null || true
sleep 0.5
START_LINE=$(wc -l < "$LOG" | tr -d ' ')

launchctl setenv OPENDIVE_OVERLAY_TOUR 1
launchctl setenv OPENDIVE_NO_UPDATE_CHECK 1
caffeinate -u -t 2 || true
open "$APP"

new_log() {
    tail -n +"$((START_LINE + 1))" "$LOG"
}

capture_state() {
    local name="$1"
    local deadline=$((SECONDS + 45))
    while [ "$SECONDS" -lt "$deadline" ]; do
        if new_log | grep -q "overlay tour: $name\$"; then
            # Let the state's animation settle (working emits a command at +0
            # and +1.6 s; the ring lives ~1.1 s and the trail ~0.9 s).
            sleep 0.6
            local file="$OUT/$name.png"
            screencapture -x "$file"
            if [ -s "$file" ]; then
                echo "captured $name -> $file ($(stat -f%z "$file") bytes)"
                return 0
            fi
            echo "error: empty screenshot for $name" >&2
            return 1
        fi
        sleep 0.1
    done
    echo "error: timed out waiting for state '$name' (see $LOG)" >&2
    return 1
}

for state in idle listening thinking working paused error done; do
    capture_state "$state"
done

# Wait for the tour to finish and clean up the app.
for _ in $(seq 1 50); do
    if new_log | grep -q "overlay tour: finished"; then break; fi
    sleep 0.1
done
sleep 0.3
pkill -f "MacOS/OpenDive" 2>/dev/null || true

echo
echo "Screenshots in $OUT:"
for state in idle listening thinking working paused error done; do
    file="$OUT/$state.png"
    if [ ! -s "$file" ]; then
        echo "error: missing or empty $file" >&2
        exit 1
    fi
    ls -l "$file"
done
