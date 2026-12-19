#!/usr/bin/env bash
# Linux smoke test for clients/linux without a Linux VM: a Debian container
# with Xvfb + GTK3 + AT-SPI + the Rust toolchain builds and exercises the
# client (doctor, AT-SPI elements, XTEST click/type, the overlay windows, the
# tray icon against a stand-in StatusNotifierWatcher).
#
#   scripts/linux_smoke.sh            # container checks only
#   scripts/linux_smoke.sh --brain    # also starts `opendive serve --allow-live`
#                                     # on 0.0.0.0:8765 (fake:script), with a
#                                     # fresh per-run token, and runs a dry-run,
#                                     # a live client-executor background run,
#                                     # the Esc×2 kill switch and the overlay
#                                     # confirm strip (a real click on "Yes, run it")
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
IMAGE=opendive-linux-smoke

docker build -q -t "$IMAGE" -f "$ROOT/clients/linux/smoke/Dockerfile" "$ROOT/clients/linux/smoke" >/dev/null

SMOKE_TMP="$(mktemp -d)"
BRAIN_PID=""
cleanup() {
    if [ -n "$BRAIN_PID" ]; then
        kill "$BRAIN_PID" 2>/dev/null || true
    fi
    rm -rf "$SMOKE_TMP"
}
trap cleanup EXIT

BRAIN_URL=""
# The fake script the overlay confirm-strip check runs: it reaches the brain
# (on this host), not the container, so it is written here and handed in by
# path. `press cmd+q` always needs a confirmation (gate rule confirm_quit).
SMOKE_CONFIRM_SCRIPT=""
if [ "${1:-}" = "--brain" ]; then
    SMOKE_CONFIRM_SCRIPT="$SMOKE_TMP/confirm.json"
    cat >"$SMOKE_CONFIRM_SCRIPT" <<'JSON'
["press cmd+q\n", "done \"confirmed by the strip\"\n"]
JSON
    # A fresh token per run: the brain refuses --allow-live without one, and
    # the log/URL carries it to the container's client. The log stays inside
    # the private temp dir.
    SMOKE_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
    BRAIN_LOG="$SMOKE_TMP/brain.log"
    # max_turns is high so the kill-switch run (fake:endless) lasts until we
    # send Escape twice rather than finishing on max_turns first.
    OPENDIVE_MAX_TURNS=200 "$ROOT/.venv/bin/opendive" serve --host 0.0.0.0 --port 8765 \
        --token "$SMOKE_TOKEN" --provider fake:script --allow-live >"$BRAIN_LOG" 2>&1 &
    BRAIN_PID=$!
    for _ in $(seq 1 100); do
        if grep -q "ws://" "$BRAIN_LOG" 2>/dev/null; then
            break
        fi
        sleep 0.1
    done
    grep "ws://" "$BRAIN_LOG" || {
        echo "brain did not start:" >&2
        cat "$BRAIN_LOG" >&2
        exit 1
    }
    BRAIN_URL="ws://host.docker.internal:8765/v1/session?token=$SMOKE_TOKEN"
fi

docker run --rm \
    -v "$ROOT":/src \
    -w /src \
    -e SMOKE_BRAIN_URL="$BRAIN_URL" \
    -e SMOKE_CONFIRM_SCRIPT="$SMOKE_CONFIRM_SCRIPT" \
    "$IMAGE" \
    bash clients/linux/smoke/inside.sh
