#!/usr/bin/env bash
# Runs INSIDE the smoke container (see Dockerfile + scripts/linux_smoke.sh):
# Xvfb, a dbus session with AT-SPI, the GTK probe window, then the Linux
# client: doctor / elements / XTEST click+type, the overlay, the tray icon
# (with a stand-in StatusNotifierWatcher: sni_watcher.py), voice (cpal over an
# ALSA `file` plugin fixture and a stand-in STT server: stt_stub.py), and
# against the brain when SMOKE_BRAIN_URL is set: a dry run, a live
# client-executor background run, the Esc×2 kill switch and a spoken task.
set -uo pipefail

ROOT=${ROOT:-/src}
HERE="$(cd "$(dirname "$0")" && pwd)"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/xdg}"
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
export PROBE_LOG=/tmp/opendive-probe.log
rm -f "$PROBE_LOG"
export CARGO_TARGET_DIR=/tmp/opendive-target

FAIL=0
check() {
    # check LABEL PATTERN FILE — a fixed-string match in FILE, failing loudly.
    if grep -qF -- "$2" "$3"; then
        echo "ok: $1"
    else
        echo "FAIL: $1 — $2 not found in $3"
        FAIL=1
    fi
}

echo "== build (rust $(rustc --version | cut -d' ' -f2))"
cargo build --quiet --manifest-path "$ROOT/Cargo.toml" -p opendive-linux || exit 1
BIN="$CARGO_TARGET_DIR/debug/opendive-linux"

# Voice fixtures + ALSA capture: the `default` PCM replays a raw tone through
# the ALSA `file` plugin (smoke/asoundrc), so cpal captures real samples.
python3 "$HERE/voice_fixture.py" --raw /tmp/opendive-voice.raw \
    --wav /tmp/opendive-voice.wav --silence /tmp/opendive-silence.wav
cp "$HERE/asoundrc" "$HOME/.asoundrc"

Xvfb :99 -screen 0 1280x800x24 -nolisten tcp >/tmp/xvfb.log 2>&1 &
XVFB_PID=$!
export DISPLAY=:99
sleep 1

eval "$(dbus-launch --sh-syntax)"
export NO_AT_BRIDGE=0

python3 "$HERE/gtk_probe.py" &
APP_PID=$!
sleep 2

echo "== doctor"
"$BIN" doctor >/tmp/doctor.log 2>&1
cat /tmp/doctor.log
echo "doctor exit: $?"
check "doctor names the X11 session and its capture plan" \
    "session: x11 (capture auto: x11)" /tmp/doctor.log
check "doctor probes the ScreenCast portal (absent in the container)" \
    "wayland: no ScreenCast portal" /tmp/doctor.log

echo "== voice: input devices and the STT stub on 8799"
"$BIN" voice --devices >/tmp/voice-devices.log 2>&1
cat /tmp/voice-devices.log
check "an input device is listed" "device: " /tmp/voice-devices.log
check "the default input device is marked" "(default)" /tmp/voice-devices.log

rm -f /tmp/stt-stub.log
python3 "$HERE/stt_stub.py" --port 8799 --log /tmp/stt-stub.log &
STT_PID=$!
for _ in $(seq 1 50); do
    grep -q '^ready' /tmp/stt-stub.log 2>/dev/null && break
    sleep 0.1
done
STT_URL=http://127.0.0.1:8799/v1/audio/transcriptions

echo "== voice: a WAV file is transcribed through the STT stub (--wav, --stt-language ko)"
"$BIN" voice --wav /tmp/opendive-voice.wav --stt-url "$STT_URL" --stt-language ko --yes \
    >/tmp/voice-wav.log 2>&1
voice_wav_code=$?
cat /tmp/voice-wav.log
if [ "$voice_wav_code" -eq 0 ]; then
    echo "ok: voice --wav exited 0"
else
    FAIL=1
    echo "FAIL: voice --wav exited $voice_wav_code"
fi
check "the WAV file was transcribed" "voice: open the pod bay doors" /tmp/voice-wav.log
check "the stub saw a 16 kHz mono 16-bit WAV" "wav: 16000 Hz 1ch 16-bit" /tmp/stt-stub.log
check "the stub saw the model and language fields" \
    "model=whisper-small language=ko" /tmp/stt-stub.log

echo "== voice: silence is gated (no STT request)"
before=$(grep -c '^request:' /tmp/stt-stub.log || true)
"$BIN" voice --wav /tmp/opendive-silence.wav --stt-url "$STT_URL" --yes >/tmp/voice-silence.log 2>&1
silence_code=$?
cat /tmp/voice-silence.log
if [ "$silence_code" -eq 0 ]; then
    echo "ok: voice --wav silence exited 0"
else
    FAIL=1
    echo "FAIL: voice --wav silence exited $silence_code"
fi
after=$(grep -c '^request:' /tmp/stt-stub.log || true)
check "silence prints the RMS gate" "voice: silence (rms 0.0000 < 0.004)" /tmp/voice-silence.log
if [ "$before" = "$after" ]; then
    echo "ok: silence sent no STT request"
else
    FAIL=1
    echo "FAIL: silence sent an STT request ($before -> $after)"
fi

echo "== voice: cpal capture from the ALSA file-plugin fixture (default input device)"
"$BIN" voice --seconds 1.6 --stt-url "$STT_URL" --yes >/tmp/voice-mic.log 2>&1
mic_code=$?
cat /tmp/voice-mic.log
if [ "$mic_code" -eq 0 ]; then
    echo "ok: voice capture exited 0"
else
    FAIL=1
    echo "FAIL: voice capture exited $mic_code"
fi
check "the captured tone was transcribed" "voice: open the pod bay doors" /tmp/voice-mic.log
check "a partial transcript arrived while recording" "partial: open the pod bay doors" /tmp/voice-mic.log
check "the captured samples are above the silence floor" "rms 0.17" /tmp/stt-stub.log
kill "$STT_PID" 2>/dev/null

echo "== elements"
"$BIN" elements
echo "elements exit: $?"

echo "== XTEST click on the Probe Button (from the element table)"
button_line=$("$BIN" elements | grep -m1 '"Probe Button"' || true)
echo "button: $button_line"
coords=$(echo "$button_line" | grep -oE '[0-9]+,[0-9]+ [0-9]+x[0-9]+' | tail -1)
if [ -n "$coords" ]; then
    x=${coords%%,*}
    rest=${coords#*,}
    y=${rest%% *}
    size=${rest#* }
    w=${size%x*}
    h=${size#*x}
    "$BIN" click $((x + w / 2)) $((y + h / 2))
fi

echo "== XTEST click on the entry, then type"
text_line=$("$BIN" elements | grep -m1 ' text ' || true)
echo "entry: $text_line"
tcoords=$(echo "$text_line" | grep -oE '[0-9]+,[0-9]+ [0-9]+x[0-9]+' | tail -1)
if [ -n "$tcoords" ]; then
    tx=${tcoords%%,*}
    trest=${tcoords#*,}
    ty=${trest%% *}
    tsize=${trest#* }
    tw=${tsize%x*}
    th=${tsize#*x}
    "$BIN" click $((tx + tw / 2)) $((ty + th / 2))
    sleep 0.3
fi
"$BIN" type "hello world"
sleep 0.5

echo "== exec (client executor: XTEST plan lines, non-input skipped)"
"$BIN" exec "mouse.move 20 20" "scroll 0 1" "say \"hi\""
echo "exec exit: $?"

echo "== probe log"
cat "$PROBE_LOG" 2>/dev/null || echo "(no probe log)"

echo "== overlay: the companion strip is an override-redirect X11 window, drawn"
"$BIN" overlay --status working --caption "OpenDive overlay" --detail "working" --seconds 4 &
OVERLAY_PID=$!
comp_id=""
for _ in $(seq 1 50); do
    comp_id=$(xwininfo -root -tree 2>/dev/null | grep -oE '0x[0-9a-f]+ "opendive-companion"' | awk '{print $1}' | head -1)
    [ -n "$comp_id" ] && break
    sleep 0.1
done
if [ -n "$comp_id" ]; then
    echo "ok: companion window $comp_id"
    info=$(xwininfo -id "$comp_id")
    if echo "$info" | grep -q "Override Redirect State: yes"; then
        echo "ok: companion is override-redirect"
    else
        FAIL=1
        echo "FAIL: companion is not override-redirect"
    fi
    if echo "$info" | grep -q "Width: 330" && echo "$info" | grep -q "Height: 66"; then
        echo "ok: companion is 330x66"
    else
        FAIL=1
        echo "FAIL: companion has the wrong size"
    fi
    ax=$(echo "$info" | awk '/Absolute upper-left X:/ {print $4}')
    ay=$(echo "$info" | awk '/Absolute upper-left Y:/ {print $4}')
    echo "companion at $ax,$ay"
    panel=$("$BIN" pixel $((ax + 5)) $((ay + 5)))
    echo "pixel panel: $panel"
    if [ "$panel" = "#1e1e1e" ]; then
        echo "ok: companion panel is drawn"
    else
        FAIL=1
        echo "FAIL: panel pixel $panel (want #1e1e1e)"
    fi
    border=$("$BIN" pixel "$ax" "$ay")
    echo "pixel border: $border"
    if [ "$border" = "#3c3c3c" ]; then
        echo "ok: companion border is drawn"
    else
        FAIL=1
        echo "FAIL: border pixel $border (want #3c3c3c)"
    fi
    dot=$("$BIN" pixel $((ax + 17)) $((ay + 19)))
    echo "pixel dot: $dot"
    if [ "$dot" = "#ff8c26" ]; then
        echo "ok: working status dot is drawn"
    else
        FAIL=1
        echo "FAIL: status dot pixel $dot (want #ff8c26)"
    fi
else
    FAIL=1
    echo "FAIL: the companion window did not appear"
fi
wait "$OVERLAY_PID"
overlay_code=$?
if [ "$overlay_code" -eq 0 ]; then
    echo "ok: overlay demo exited 0"
else
    FAIL=1
    echo "FAIL: overlay demo exited $overlay_code"
fi

echo "== tray: a StatusNotifierItem registers with a watcher, a click and Quit reach the client"
rm -f /tmp/sni-watcher.log /tmp/tray.log
python3 "$HERE/sni_watcher.py" /tmp/sni-watcher.log &
WATCHER_PID=$!
for _ in $(seq 1 50); do
    grep -q '^ready$' /tmp/sni-watcher.log 2>/dev/null && break
    sleep 0.1
done
"$BIN" tray --title "OpenDive" --status working --caption "OpenDive tray" --detail checking \
    --seconds 15 >/tmp/tray.log 2>&1 &
TRAY_PID=$!
wait "$TRAY_PID"
tray_code=$?
cat /tmp/tray.log
if [ "$tray_code" -eq 0 ]; then
    echo "ok: tray demo exited 0"
else
    FAIL=1
    echo "FAIL: tray demo exited $tray_code"
fi
wait "$WATCHER_PID" 2>/dev/null
cat /tmp/sni-watcher.log
check "the watcher saw the item register" "registered: org.kde.StatusNotifierItem-" /tmp/sni-watcher.log
check "the item title is OpenDive" "title: OpenDive" /tmp/sni-watcher.log
check "the item status is Active" "status: Active" /tmp/sni-watcher.log
check "the item has a menu at /MenuBar" "menu: /MenuBar" /tmp/sni-watcher.log
check "the item has a 22x22 ARGB icon" "icon: 22x22 1936 bytes" /tmp/sni-watcher.log
check "the tooltip carries the state" "tooltip: OpenDive — working · OpenDive tray — checking" /tmp/sni-watcher.log
check "the menu mirrors the macOS menu-bar item" \
    "children 3 [1 Show OpenDive, 2 separator, 3 Quit OpenDive]" /tmp/sni-watcher.log
check "a click on the icon reached the client" "tray: activated" /tmp/tray.log
check "the Quit menu item reached the client" "tray: menu quit" /tmp/tray.log

echo "== overlay: the client crate's tests against this display"
cargo test --manifest-path "$ROOT/Cargo.toml" -p opendive-linux \
    >/tmp/opendive-linux-tests.log 2>&1 \
    && echo "ok: opendive-linux cargo test" || { FAIL=1; echo "FAIL: opendive-linux cargo test"; tail -40 /tmp/opendive-linux-tests.log; }
check "the Wayland portal ScreenCast handshake test ran on the session bus" \
    "test the_portal_handshake_starts_a_screencast_session ... ok" \
    /tmp/opendive-linux-tests.log
check "the PipeWire capture test ran against a pipewire daemon" \
    "test wayland_frames_arrive_over_pipewire_and_change ... ok" \
    /tmp/opendive-linux-tests.log
check "the client TLS test ran (wss:// with a private CA)" \
    "test wss_with_the_ca_cert_runs_a_session_over_tls ... ok" \
    /tmp/opendive-linux-tests.log

if [ -n "${SMOKE_BRAIN_URL:-}" ]; then
    echo "== dry-run against $SMOKE_BRAIN_URL (with the tray icon on the session bus)"
    "$BIN" run --task "scroll down" --url "$SMOKE_BRAIN_URL" --timeout 30 --tray --yes
    echo "run exit: $?"

    echo "== live client-executor background run (--mode background --consent)"
    live_log=/tmp/live-run.log
    "$BIN" run --task "write an email" --url "$SMOKE_BRAIN_URL" \
        --mode background --consent --timeout 40 --yes >"$live_log" 2>&1
    live_code=$?
    cat "$live_log"
    echo "live run exit: $live_code"
    if [ "$live_code" -ne 0 ]; then
        FAIL=1
        echo "FAIL: the live client-executor run exited $live_code"
    fi
    check "the brain asked the client to post click 40 60" \
        "⚡ 3 input steps · click 40 60" "$live_log"
    check "the brain asked the client to post type" \
        "⚡ 1 input steps · type \"hello world\"" "$live_log"
    check "the live run finished done" "stop: done" "$live_log"

    # The click in the live plan lands on the Probe Button (40,40 420x34):
    # the probe log shows a second "clicked" when the client posted real XTEST.
    clicks=$(grep -c '^clicked$' "$PROBE_LOG" 2>/dev/null || true)
    if [ "${clicks:-0}" -ge 2 ]; then
        echo "ok: the live click reached the GTK button ($clicks clicks)"
    else
        FAIL=1
        echo "FAIL: the live click did not reach the GTK button ($clicks clicks)"
    fi

    echo "== live kill switch: Esc twice stops the run (stop.request)"
    kill_log=/tmp/live-kill.log
    "$BIN" run --task "keep waiting" --url "$SMOKE_BRAIN_URL" \
        --mode background --consent --provider fake:endless --no-frames \
        --timeout 30 --yes >"$kill_log" 2>&1 &
    KILL_PID=$!
    sleep 3
    xdotool key --delay 80 Escape Escape
    wait "$KILL_PID"
    kill_code=$?
    cat "$kill_log"
    echo "kill run exit: $kill_code"
    if [ "$kill_code" -ne 0 ]; then
        FAIL=1
        echo "FAIL: the kill-switch run exited $kill_code"
    fi
    check "the client requested a stop (Esc twice)" "⏹ Esc twice — stop requested" "$kill_log"
    check "the brain stopped the run" "stop: stopped" "$kill_log"

    echo "== overlay confirm strip: a click on Yes answers the brain's confirm.request"
    xdotool mousemove 300 400
    confirm_log=/tmp/confirm-run.log
    "$BIN" run --task "confirm me" --url "$SMOKE_BRAIN_URL" --mode background --consent \
        --overlay --no-frames --provider "fake:${SMOKE_CONFIRM_SCRIPT}" \
        --timeout 40 --yes >"$confirm_log" 2>&1 &
    CONFIRM_PID=$!
    pill_id=""
    for _ in $(seq 1 100); do
        pill_id=$(xwininfo -root -tree 2>/dev/null | grep -oE '0x[0-9a-f]+ "opendive-confirm"' | awk '{print $1}' | head -1)
        [ -n "$pill_id" ] && break
        sleep 0.1
    done
    if [ -n "$pill_id" ]; then
        echo "ok: confirm strip window $pill_id"
        pinfo=$(xwininfo -id "$pill_id")
        if echo "$pinfo" | grep -q "Override Redirect State: yes"; then
            echo "ok: confirm strip is override-redirect"
        else
            FAIL=1
            echo "FAIL: confirm strip is not override-redirect"
        fi
        pax=$(echo "$pinfo" | awk '/Absolute upper-left X:/ {print $4}')
        pay=$(echo "$pinfo" | awk '/Absolute upper-left Y:/ {print $4}')
        # The "Yes, run it" button is (10, 56, 96, 26) inside the strip: click its centre.
        xdotool mousemove $((pax + 10 + 48)) $((pay + 56 + 13)) click 1
    else
        FAIL=1
        echo "FAIL: the confirm strip window did not appear"
    fi
    wait "$CONFIRM_PID"
    confirm_code=$?
    cat "$confirm_log"
    echo "confirm run exit: $confirm_code"
    if [ "$confirm_code" -ne 0 ]; then
        FAIL=1
        echo "FAIL: the confirm run exited $confirm_code"
    fi
    check "the brain asked to confirm press cmd+q" \
        "? confirm (confirm_quit): cmd+q closes or quits an app" "$confirm_log"
    check "the click on Yes ran the command (client executor)" \
        "⚡ 4 input steps · press cmd+q" "$confirm_log"
    check "the confirm run finished done" "stop: done" "$confirm_log"

    echo "== live voice run: run --voice records, transcribes and sends the task"
    rm -f /tmp/stt-stub.log
    python3 "$HERE/stt_stub.py" --port 8799 --log /tmp/stt-stub.log &
    STT_PID=$!
    for _ in $(seq 1 50); do
        grep -q '^ready' /tmp/stt-stub.log 2>/dev/null && break
        sleep 0.1
    done
    voice_run_log=/tmp/voice-run.log
    "$BIN" run --voice --voice-seconds 1.5 --stt-url http://127.0.0.1:8799/v1/audio/transcriptions \
        --url "$SMOKE_BRAIN_URL" --no-frames --timeout 30 --yes >"$voice_run_log" 2>&1
    voice_run_code=$?
    cat "$voice_run_log"
    echo "voice run exit: $voice_run_code"
    if [ "$voice_run_code" -ne 0 ]; then
        FAIL=1
        echo "FAIL: the voice run exited $voice_run_code"
    fi
    check "the spoken task was transcribed" "voice: open the pod bay doors" "$voice_run_log"
    check "the transcript became the session task" 'task "open the pod bay doors"' "$voice_run_log"
    check "the voice run finished done" "stop: done" "$voice_run_log"
    check "the stub saw the captured tone (live run)" "rms 0.17" /tmp/stt-stub.log
    kill "$STT_PID" 2>/dev/null
fi

kill "$APP_PID" 2>/dev/null
kill "$XVFB_PID" 2>/dev/null
wait 2>/dev/null
exit "$FAIL"
