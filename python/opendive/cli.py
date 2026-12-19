"""The `opendive` command line: `run`, `see`, `doctor`, `replay`."""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import json
import os
import platform
import socket
import ssl
import struct
import sys
import threading
import time
import tomllib
from collections.abc import Callable
from contextlib import ExitStack
from dataclasses import replace
from functools import partial
from pathlib import Path
from typing import TYPE_CHECKING, Any

from . import __version__, _core, app_notes, memory
from .audio.stt import SttError, SttLike
from .ax import element_table, focused_context
from .brain.loop import Live, run_task
from .brain.report import JsonReporter, Reporter, TextReporter
from .capture import (
    Capturer,
    CaptureTimeout,
    ContinuousCapturer,
    Frame,
    PrivacyBlocked,
    ScreenCapturer,
    screen_recording_trusted,
)
from .config import Config, ConfigError, load_config
from .macos import ACCESSIBILITY_PANE, SCREEN_RECORDING_PANE, host_app
from .point import PointerError, get_pointer
from .providers import ProviderError, get_provider
from .routines import Routine, RoutineStore, match_name
from .safety.acting import ActingLocked, acting
from .safety.killswitch import KillSwitch
from .safety.terminal import ask_line
from .telemetry import (
    Telemetry,
    format_history,
    format_replay,
    latest_run,
    list_runs,
    new_run_path,
    read_run,
)
from .wiring import PrivacyBox, make_live, parse_privacy_app, parse_privacy_box

if TYPE_CHECKING:
    from .live.core import Grounder


def _is_demo(spec: str | None) -> bool:
    """True for the built-in Demo model name (`demo`): scripted, dry run only."""
    from .first_model import is_demo_provider

    return is_demo_provider(spec)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="opendive",
        description="Voice + screen agent for macOS: dry-run by default, live behind a gate.",
    )
    parser.add_argument("--version", action="version", version=f"opendive {__version__}")
    sub = parser.add_subparsers(dest="command", required=True)

    run = sub.add_parser("run", help="plan a task: dry-run (default) or --live")
    run.add_argument("--text", "-t", help="the task, as you would say it")
    run.add_argument(
        "--voice", action="store_true", help="push-to-talk: record until you stop speaking"
    )
    run.add_argument("--voice-file", help="transcribe this WAV and use it as the task")
    run.add_argument("--stt", help="STT spec: qwen3 (8001, default), whisper (8014) or a URL")
    run.add_argument("--stt-language", help="language code sent to STT, e.g. ko or en")
    run.add_argument(
        "--provider",
        "-p",
        help="vendor:model — fake:script, openrouter:<model>, openai:<model>, ollama:<model>",
    )
    run.add_argument("--max-turns", type=int)
    run.add_argument("--max-tokens", type=int)
    run.add_argument("--runs-dir", help="where the JSONL telemetry goes")
    run.add_argument("--no-screen", action="store_true", help="do not capture the screen")
    run.add_argument(
        "--json", action="store_true", help="report JSON lines on stdout (for the app)"
    )
    run.add_argument(
        "--consent", action="store_true", help="live: the caller already asked the user"
    )
    mode = run.add_mutually_exclusive_group()
    mode.add_argument(
        "--dry-run", action="store_true", default=True, help="plan only, post nothing (the default)"
    )
    mode.add_argument("--live", action="store_true", help="post real input, every command gated")
    mode.add_argument(
        "--mode",
        choices=("dry-run", "guide", "background", "drive"),
        help="input mode: dry-run (default), guide, background, drive",
    )
    run.add_argument(
        "--fps",
        type=float,
        default=0.0,
        help="continuous capture at this many frames per second (0 = grab per turn)",
    )
    run.add_argument(
        "--elements",
        dest="elements",
        action="store_true",
        default=True,
        help="put the accessibility element table in the prompt (click #N) — on by default",
    )
    run.add_argument(
        "--no-elements",
        dest="elements",
        action="store_false",
        help="leave the accessibility element table out of the prompt",
    )
    run.add_argument(
        "--no-confirm",
        action="store_true",
        help="never ask: a confirm verdict becomes a refusal",
    )
    run.add_argument(
        "--decider",
        default="local",
        help="decision model for the gate's risk question: local (heuristic, default) or fake:<file.json>",
    )
    run.add_argument(
        "--routine", metavar="NAME", help="replay a saved routine instead of the planner"
    )
    run.add_argument(
        "--pointer",
        help="pointer lane for `point` lines: dexter or dexter:ws://host:port/ws",
    )
    run.add_argument(
        "--frames-stdin",
        action="store_true",
        help="read JPEG frames from stdin (4-byte big-endian length + bytes) instead of capturing",
    )
    run.add_argument(
        "--privacy-app",
        metavar="BUNDLE_ID",
        help="private mode: act only in this app (needs --privacy-box, and --frames-stdin or --no-screen)",
    )
    run.add_argument(
        "--privacy-box",
        metavar="X0,Y0,X1,Y1",
        help="private mode: the target app's window box in frame pixels (needs --privacy-app)",
    )

    see = sub.add_parser("see", help="capture the screen once and write a JPEG")
    see.add_argument("--out", default="opendive-frame.jpg", help="where to write the frame")
    see.add_argument("--max-edge", type=int, help="longest edge in pixels (default: config)")

    doctor = sub.add_parser("doctor", help="check permissions, config and providers")
    doctor.add_argument(
        "--ping", action="store_true", help="send one tiny request to the configured provider"
    )

    speech_p = sub.add_parser(
        "speech-model",
        help="on-device speech models: status | install <spec> | remove <spec>"
        " (bare: check the local speech servers)",
    )
    speech_p.add_argument(
        "action", nargs="?", choices=("status", "install", "remove"), help="what to do"
    )
    speech_p.add_argument("spec", nargs="?", help="model spec: parakeet:v3, canary:180m-flash, ...")
    first_model_p = sub.add_parser(
        "first-model", help="the first-launch model pick (the app asks this)"
    )
    first_model_p.add_argument("--json", action="store_true", help="print one JSON object")
    first_model_p.add_argument(
        "--fast",
        action="store_true",
        help="skip the slow checks (Codex sign-in, pulled Ollama models)",
    )
    accounts_p = sub.add_parser(
        "accounts", help="which agent CLIs are signed in on this Mac (read-only)"
    )
    accounts_p.add_argument("--json", action="store_true", help="print the categories as JSON")
    accounts_p.add_argument(
        "--timeout", type=float, default=None, help="seconds per status command (default 5)"
    )
    models_p = sub.add_parser("models", help="list provider vendors and whether their key is set")
    models_p.add_argument("--json", action="store_true", help="print JSON for the app pickers")
    models_p.add_argument(
        "--vendor", help="with --json: fetch this vendor's model list (e.g. ollama-cloud)"
    )

    tasks_list = sub.add_parser("list", help="list tasks in the local task store")
    tasks_list.add_argument("--all", action="store_true", help="include done tasks")
    tasks_add = sub.add_parser("add", help="add a task to the store")
    tasks_add.add_argument("text", nargs="+")
    tasks_remove = sub.add_parser("remove", help="remove a task by id")
    tasks_remove.add_argument("id", type=int)
    sub.add_parser("clear", help="clear every task in the store")
    mcp_p = sub.add_parser("mcp", help="MCP server on stdio for other agents")
    mcp_p.add_argument("--provider", help="provider spec for opendive_plan")
    update_p = sub.add_parser(
        "update", help="check the release feed; optionally download the DMG (sha256 checked)"
    )
    update_p.add_argument("--check", action="store_true", help="only report (the default)")
    update_p.add_argument(
        "--json", action="store_true", help="print one JSON object (the app reads this)"
    )
    update_p.add_argument(
        "--download", metavar="DIR", help="download the release DMG into DIR (sha256 checked)"
    )
    bench_p = sub.add_parser("bench", help="measure capture, grammar, loop and provider latency")
    bench_p.add_argument("--n", type=int, default=10)
    bench_p.add_argument(
        "--provider",
        help="also time this provider spec (needs a key/network): e.g. openai:gpt-4o-mini",
    )
    bench_p.add_argument(
        "--provider-n", type=int, default=3, help="provider requests to time (default 3)"
    )

    bench_live_p = sub.add_parser(
        "bench-live", help="live-mode benchmark: scripted spoken/visual requests through a session"
    )
    bench_live_p.add_argument(
        "--provider",
        required=True,
        help="live provider spec: gemini-live:<model> or openai-realtime:<model>",
    )
    bench_live_p.add_argument(
        "--runs", type=int, default=1, help="runs per scripted request (default 1)"
    )
    bench_live_p.add_argument(
        "--wav",
        help="send this 16-bit mono WAV as the first scripted request's spoken audio",
    )
    bench_live_p.add_argument("--frame", help="attach this JPEG as the visual frame")
    bench_live_p.add_argument(
        "--audio", action="store_true", help="render each request to a WAV with macOS `say`"
    )
    bench_live_p.add_argument("--out-dir", help="where results.json and artifacts go")
    bench_live_p.add_argument(
        "--timeout", type=float, default=15.0, help="per-request timeout in seconds"
    )
    bench_live_p.add_argument("--pause", type=float, default=0.0, help="seconds between requests")
    bench_live_p.add_argument("--json", help="also write the results JSON to this path")
    bench_live_p.add_argument(
        "--live", action="store_true", help="post act commands through the gate (default: dry run)"
    )
    bench_live_p.add_argument(
        "--mode", default="drive", help="input mode for --live: drive or background"
    )
    bench_live_p.add_argument(
        "--stt-language", default="", help="the language the user speaks (steers live replies)"
    )

    routine_p = sub.add_parser("routine", help="saved routines: list, show, add, remove")
    routine_p.add_argument("action", choices=("list", "show", "add", "remove"))
    routine_p.add_argument("name", nargs="?")
    routine_p.add_argument("--file", help="JSON file with {request, target, steps}")

    notes_p = sub.add_parser(
        "notes", help="per-app notes: instructions the planner follows in one app only"
    )
    notes_sub = notes_p.add_subparsers(dest="notes_action")
    notes_sub.add_parser("list", help="show every app's note (the default)")
    notes_add = notes_sub.add_parser(
        "add", help='add a note: opendive notes add Mail "Sign emails with Best, Sam"'
    )
    notes_add.add_argument("app")
    notes_add.add_argument("text")
    notes_remove = notes_sub.add_parser("remove", help="forget an app's note")
    notes_remove.add_argument("app")
    notes_sub.add_parser("clear", help="forget all notes")

    memory_p = sub.add_parser(
        "memory", help="the user's memory the planner sees as untrusted context"
    )
    memory_sub = memory_p.add_subparsers(dest="memory_action")
    memory_sub.add_parser("show", help="show the memory (the default)")
    memory_set = memory_sub.add_parser("set", help="replace the memory")
    memory_set.add_argument("text", nargs="+")
    memory_sub.add_parser("clear", help="forget the memory")

    serve = sub.add_parser("serve", help="run the protocol v1 WebSocket brain server")
    serve.add_argument("--host", default="127.0.0.1", help="listen address (loopback by default)")
    serve.add_argument("--port", type=int, default=8765)
    serve.add_argument("--provider", help="default provider spec for sessions")
    serve.add_argument("--token", help="require ?token= on the WebSocket URL")
    serve.add_argument("--tls-cert", help="PEM certificate for wss:// (with --tls-key)")
    serve.add_argument("--tls-key", help="PEM private key for wss:// (with --tls-cert)")
    serve.add_argument(
        "--allow-live", action="store_true", help="accept live sessions (consent per session)"
    )
    serve.add_argument(
        "--pointer",
        help="pointer lane for `point` lines (private sessions only): dexter or dexter:ws://host:port/ws",
    )
    serve.add_argument(
        "--decider",
        help="decider spec: local (default), fake:<file>, structured:<vendor:model>",
    )

    sessions = sub.add_parser(
        "sessions", help="list the sessions a brain server knows (session.list)"
    )
    sessions.add_argument(
        "--url", default="ws://127.0.0.1:8765", help="brain server URL (ws:// or wss://)"
    )
    sessions.add_argument("--token", help="?token= for a server started with --token")
    sessions.add_argument("--ca-cert", help="PEM certificate to trust for wss:// (a private CA)")
    sessions.add_argument("--json", action="store_true", help="print the reply as JSON")

    live_p = sub.add_parser(
        "live", help="live mode: an always-on voice and screen session over a realtime model"
    )
    live_p.add_argument(
        "--provider", required=True, help="gemini-live:<model> or openai-realtime:<model>"
    )
    live_p.add_argument("--seconds", type=float, default=30.0, help="how long to keep the session")
    live_p.add_argument("--fps", type=float, default=4.0, help="screen frames per second")
    live_p.add_argument("--prompt", help="text for the first turn")
    live_p.add_argument(
        "--live", action="store_true", help="run act commands through the gate (default: dry run)"
    )
    live_p.add_argument("--mode", default="drive", help="mode for --live: drive or background")
    live_p.add_argument("--audio", action="store_true", help="stream the microphone to the model")
    live_p.add_argument("--no-screen", action="store_true", help="send no screen frames")
    live_p.add_argument(
        "--frames-stdin",
        action="store_true",
        help="read JPEG frames from stdin (4-byte big-endian length + bytes) instead of capturing",
    )
    live_p.add_argument(
        "--privacy-app",
        metavar="BUNDLE_ID",
        help="private mode: act only in this app (needs --privacy-box and --frames-stdin)",
    )
    live_p.add_argument(
        "--privacy-box",
        metavar="X0,Y0,X1,Y1",
        help="private mode: the target app's window box in frame pixels (needs --privacy-app)",
    )
    live_p.add_argument(
        "--stt-language",
        default="",
        help="the language the user speaks (e.g. ko) — steers the live transcript and replies",
    )

    replay = sub.add_parser("replay", help="print the timing table of a run")
    replay.add_argument("path", nargs="?", help="a run-*.jsonl file (default: the newest)")
    replay.add_argument("--runs-dir")

    history = sub.add_parser("history", help="list recent runs")
    history.add_argument("--limit", type=int, default=20, help="how many runs (default 20)")
    history.add_argument("--json", action="store_true", help="print one JSON object")
    history.add_argument("--runs-dir", help="where the JSONL telemetry lives")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.command == "replay":
        return _replay(args)
    if args.command == "history":
        return _history(args)
    if args.command == "see":
        return _see(args)
    if args.command == "doctor":
        return _doctor(args)
    if args.command == "serve":
        return _serve(args)
    if args.command == "live":
        return _live(args)
    if args.command == "sessions":
        return _sessions(args)
    if args.command == "speech-model":
        return _speech_model(args)
    if args.command == "first-model":
        return _first_model(args)
    if args.command == "accounts":
        return _accounts(args)
    if args.command == "models":
        return _models(args)
    if args.command in ("list", "add", "remove", "clear"):
        return _tasks(args)
    if args.command == "mcp":
        from .mcp import main as mcp_main

        return mcp_main(args.provider)
    if args.command == "bench":
        return _bench(args)
    if args.command == "bench-live":
        return _bench_live(args)
    if args.command == "update":
        return _update(args)
    if args.command == "routine":
        return _routines(args)
    if args.command == "notes":
        return _notes(args)
    if args.command == "memory":
        return _memory(args)
    return _run(args)


def _notes(args: argparse.Namespace) -> int:
    action = args.notes_action or "list"
    try:
        if action == "add":
            app_notes.set_note(args.app, args.text)
            print(f"note saved for {args.app.strip()}")
        elif action == "remove":
            print("removed" if app_notes.remove_note(args.app) else f"no note for {args.app!r}")
        elif action == "clear":
            print(f"cleared {app_notes.clear()} notes")
        else:
            notes = app_notes.load()
            if not notes:
                print("no notes")
            for app, note in sorted(notes.items()):
                print(f"{app}: {note}")
    except ValueError as exc:
        print(f"notes: {exc}", file=sys.stderr)
        return 2
    return 0


def _memory(args: argparse.Namespace) -> int:
    action = args.memory_action or "show"
    try:
        if action == "set":
            memory.save(" ".join(args.text))
            print("memory saved")
        elif action == "clear":
            memory.save("")
            print("memory cleared")
        else:
            print(memory.load() or "no memory")
    except ValueError as exc:
        print(f"memory: {exc}", file=sys.stderr)
        return 2
    return 0


def _routines(args: argparse.Namespace) -> int:
    import json

    store = RoutineStore()
    try:
        if args.action == "list":
            routines = store.load()
            if not routines:
                print("no routines")
            for name, routine in routines.items():
                print(f"{name} · {len(routine.steps)} steps · {routine.request}")
            return 0
        if args.action == "add":
            if not args.name or not args.file:
                print("routine add: need a name and --file", file=sys.stderr)
                return 2
            payload = json.loads(Path(args.file).read_text(encoding="utf-8"))
            saved = Routine.read(payload)
            store.add(args.name, saved)
            print(f"saved routine {args.name!r} ({len(saved.steps)} steps)")
            return 0
        if not args.name:
            print(f"routine {args.action}: need a name", file=sys.stderr)
            return 2
        if args.action == "show":
            found = store.get(args.name)
            if found is None:
                print(f"no routine named {args.name!r}", file=sys.stderr)
                return 1
            print(json.dumps(found.payload(), indent=2, ensure_ascii=False))
            return 0
        print("removed" if store.remove(args.name) else f"no routine named {args.name!r}")
        return 0
    except (OSError, ValueError) as exc:
        print(f"routine: {exc}", file=sys.stderr)
        return 2


def _tasks(args: argparse.Namespace) -> int:
    from .tasks import TaskStore

    store = TaskStore()
    try:
        if args.command == "add":
            task = store.add(" ".join(args.text))
            print(f"added #{task.id}: {task.text}")
        elif args.command == "remove":
            print("removed" if store.remove(args.id) else f"no task #{args.id}")
        elif args.command == "clear":
            print(f"cleared {store.clear()} tasks")
        else:
            rows = store.list(include_done=args.all)
            if not rows:
                print("no tasks")
            for task in rows:
                print(f"#{task.id} [{task.status}] {task.text}")
    finally:
        store.close()
    return 0


def _update(args: argparse.Namespace | None = None) -> int:
    import json
    from pathlib import Path

    from . import __version__
    from .update import UpdateError, check_update, download_asset, is_newer, latest_release

    if getattr(args, "json", False):
        payload = check_update(__version__)
        print(json.dumps(payload))
        return 2 if payload["error"] else 0

    print(f"opendive {__version__}")
    try:
        release = latest_release()
    except UpdateError as exc:
        print(f"update: {exc}")
        return 2
    if not is_newer(release.version, __version__):
        print(f"up to date (latest: {release.version})")
    else:
        print(f"new version {release.version} available: {release.url}")
        if release.asset_name and release.asset_url:
            print(f"  {release.asset_name}: {release.asset_url}")
    download_dir = getattr(args, "download", None)
    if download_dir:
        if not (release.asset_name and release.asset_url):
            print("update: the latest release has no DMG asset")
            return 1
        target = Path(download_dir) / release.asset_name
        target.parent.mkdir(parents=True, exist_ok=True)
        try:
            digest = download_asset(release.asset_url, target)
        except UpdateError as exc:
            print(f"update: {exc}")
            return 1
        print(f"downloaded {target} (sha256 {digest})")
    return 0


def _bench(args: argparse.Namespace) -> int:
    from . import bench

    n = max(1, args.n)
    width, height = bench.DEFAULT_FRAME
    try:
        capture = bench.measure_capture(n)
    except (bench.BenchError, CaptureTimeout, OSError) as exc:
        print(f"capture   skipped — {exc}", file=sys.stderr)
    else:
        width, height = capture.width, capture.height
        note = f"frame {capture.width}x{capture.height} {capture.jpeg_bytes // 1024} KB"
        print(bench.format_stats("capture", capture.stats, note))

    grammar = bench.measure_grammar(n, width, height)
    print(
        f'instant   mean {grammar.phrase_us:.1f} µs  n={grammar.loops}  parse_phrase("scroll down")'
    )
    print(f'parse     mean {grammar.parse_us:.1f} µs  n={grammar.loops}  parse_line("click 40 60")')
    if grammar.gate_us is not None:
        print(
            f"gate      mean {grammar.gate_us:.1f} µs  n={grammar.loops}"
            "  gate_check(click 40 60, risk 0.2)"
        )

    try:
        loop = asyncio.run(bench.measure_loop(n * 10))
    except bench.BenchError as exc:
        print(f"loop      skipped — {exc}", file=sys.stderr)
    else:
        print(bench.format_stats("loop", loop, "dry-run turn, fake model, no capture"))

    if not args.provider:
        return 0
    try:
        config = load_config()
        provider = get_provider(args.provider, timeout_s=config.timeout_s, config=config)
        timing = asyncio.run(bench.measure_provider(provider, max(1, args.provider_n)))
    except (ConfigError, ProviderError, ValueError, bench.BenchError) as exc:
        print(f"bench: provider {args.provider}: {exc}", file=sys.stderr)
        return 1
    print(bench.format_provider(timing))
    return 0


def _bench_live(args: argparse.Namespace) -> int:
    from . import bench_live

    try:
        config = load_config({})
    except ConfigError as exc:
        print(f"config: {exc}", file=sys.stderr)
        return 2
    return asyncio.run(bench_live.bench_live(args, config))


def _explicit_provider(args: argparse.Namespace | None = None) -> str | None:
    """The user's own provider choice: --provider, OPENDIVE_PROVIDER or user config."""
    flag = getattr(args, "provider", None) if args is not None else None
    if isinstance(flag, str) and flag.strip():
        return flag.strip()
    env = os.environ.get("OPENDIVE_PROVIDER", "")
    if env.strip():
        return env.strip()
    from .config import user_config_path

    try:
        data = tomllib.loads(user_config_path().read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError):
        return None
    value = data.get("provider")
    return value.strip() if isinstance(value, str) and value.strip() else None


def _resolved_provider(fallback: str | None, args: argparse.Namespace | None = None) -> str | None:
    """`fallback`, or the first-launch benchmark pick when the user chose nothing."""
    from .first_model import resolve_provider

    return resolve_provider(_explicit_provider(args), fallback)


def _models(args: argparse.Namespace | None = None) -> int:
    import os

    from .providers.openai_compatible import VENDORS

    if args is not None and getattr(args, "json", False):
        import json

        from .catalog import CatalogError, list_models, vendor_table

        if getattr(args, "vendor", None):
            vendor = str(args.vendor)
            try:
                result: dict[str, object] = {"vendor": vendor, "models": list_models(vendor)}
            except CatalogError as exc:
                result = {"vendor": vendor, "models": [], "error": str(exc)}
            print(json.dumps(result))
            return 0
        print(json.dumps({"vendors": vendor_table()}))
        return 0

    for vendor, (url, key_env) in sorted(VENDORS.items()):
        if key_env is None:
            status = "no key needed"
        else:
            status = f"{key_env} {'set' if os.environ.get(key_env) else 'missing'}"
        print(f"{vendor:20s} {url:36s} {status}")
    for vendor, key_env in (
        ("anthropic", "ANTHROPIC_API_KEY"),
        ("gemini", "GEMINI_API_KEY"),
        ("gemini-computer-use", "GEMINI_API_KEY"),
        ("gemini-live", "GEMINI_API_KEY"),
        ("openai-realtime", "OPENAI_API_KEY"),
        ("qwen", "DASHSCOPE_API_KEY"),
    ):
        status = "set" if os.environ.get(key_env) else "missing"
        print(f"{vendor:20s} {'(native adapter)':36s} {key_env} {status}")
    print(f"{'chatgpt':20s} {'(Codex CLI, own login)':36s} no API key - `codex login`")
    print("fake                 scripted: fake:script | fake:<replies.json>")
    return 0


def _speech_model(args: argparse.Namespace | None = None) -> int:
    """`speech-model status|install|remove <spec>`: machine-readable lines the
    app's voice page reads (`<spec> ready|missing`, `progress <0..1>`,
    `error <why>`, `unavailable`, `needs-runtime`, `catalogue <json>`).
    Bare `speech-model` keeps the old probe of the local speech servers."""
    action = getattr(args, "action", None) if args is not None else None
    spec = getattr(args, "spec", None) if args is not None else None
    if action is None:
        return _speech_model_probe()
    import json

    from .audio import local_speech

    if action == "status":
        if not local_speech.python_supported():
            print("unavailable", flush=True)
        elif not local_speech.runtime_available():
            print("needs-runtime", flush=True)
        for entry in local_speech.catalogue():
            print("catalogue " + json.dumps(entry), flush=True)
        specs = [spec] if spec else list(local_speech.MODELS)
        for name in specs:
            if not local_speech.is_local(name):
                print(f"error unknown speech model {name!r}", flush=True)
                return 2
            state = "ready" if local_speech.installed(name) else "missing"
            print(f"{name} {state}", flush=True)
        return 0

    if spec is None:
        print("error give a speech model spec (parakeet:v3, canary:180m-flash, ...)", flush=True)
        return 2
    if not local_speech.is_local(spec):
        print(f"error unknown speech model {spec!r}", flush=True)
        return 2

    if action == "install":
        last = -1.0

        def progress(value: float) -> None:
            nonlocal last
            value = min(1.0, max(0.0, value))
            if value < 1.0 and value - last < 0.05:
                return
            last = value
            print(f"progress {value:.3f}", flush=True)

        try:
            local_speech.install(spec, progress)
        except local_speech.LocalSpeechError as exc:
            print(f"error {exc}", flush=True)
            return 1
        except KeyboardInterrupt:
            print("error cancelled", flush=True)
            return 130
        local_speech.set_chosen(spec)
        print(f"{spec} ready", flush=True)
        return 0

    try:
        local_speech.remove(spec)
    except local_speech.LocalSpeechError as exc:
        print(f"error {exc}", flush=True)
        return 1
    if local_speech.chosen() == spec:
        local_speech.set_chosen("")
    print(f"{spec} missing", flush=True)
    return 0


def _speech_model_probe() -> int:
    import httpx

    from .audio.stt import DEFAULT_ENDPOINTS

    healthy = True
    for endpoint in DEFAULT_ENDPOINTS:
        health = endpoint.replace("/v1/audio/transcriptions", "/health")
        try:
            response = httpx.get(health, timeout=2.0)
            payload = response.json() if response.status_code == 200 else {}
            print(f"{health}: {payload.get('status', '?')} · {payload.get('model', '')}")
        except httpx.HTTPError as exc:
            healthy = False
            print(f"{health}: down ({exc})")
    return 0 if healthy else 1


def _first_model(args: argparse.Namespace | None = None) -> int:
    import json

    from .first_model import first_model_report

    fast = bool(getattr(args, "fast", False))
    report = first_model_report(slow=not fast)
    if args is not None and getattr(args, "json", False):
        print(json.dumps(report))
        return 0
    provider = str(report.get("provider", ""))
    reason = str(report.get("reason", ""))
    print(f"{provider} ({reason})")
    return 0


def _accounts(args: argparse.Namespace | None = None) -> int:
    import json

    from . import accounts

    timeout = accounts.TIMEOUT
    if args is not None and getattr(args, "timeout", None) is not None:
        timeout = float(args.timeout)
    found = accounts.detect(timeout=timeout)
    if args is not None and getattr(args, "json", False):
        print(json.dumps(found))
        return 0
    for line in accounts.summary(found):
        print(line)
    return 0


def _serve_token(args: argparse.Namespace, *, allow_live: bool) -> str | None:
    """The server token: `--token`, a generated one for `--allow-live`, else None.

    An `--allow-live` server must never bind without authentication: when no
    token is given one is generated per launch and printed in the URL.
    """
    if args.token:
        return str(args.token)
    if not allow_live:
        return None
    import secrets

    return secrets.token_urlsafe(32)


def _serve(args: argparse.Namespace) -> int:
    from .server import serve_forever, tls_context

    tls = None
    if args.tls_cert or args.tls_key:
        if not (args.tls_cert and args.tls_key):
            print("serve: --tls-cert and --tls-key go together", file=sys.stderr)
            return 2
        try:
            tls = tls_context(args.tls_cert, args.tls_key)
        except (OSError, ssl.SSLError) as exc:
            print(f"serve: tls: {exc}", file=sys.stderr)
            return 2
    try:
        from .decide.registry import get_decider

        try:
            decider = get_decider(args.decider)
        except (ValueError, OSError) as exc:
            print(f"decider: {exc}", file=sys.stderr)
            return 2
        served_provider = _resolved_provider(None, args)
        demo = _is_demo(served_provider)
        if demo:
            # The Demo model is the scripted provider and never live: a
            # session may plan (dry run) or point (guide), never act.
            served_provider = "fake:script"
        serve_forever(
            host=args.host,
            port=args.port,
            provider=served_provider,
            token=_serve_token(args, allow_live=args.allow_live and not demo),
            allow_live=args.allow_live and not demo,
            # The Demo model is scripted `fake:script` here; tell the server
            # it is a demo so every session stays dry-run/guide (FM-3).
            demo=demo,
            pointer=args.pointer,
            tls=tls,
            decider=decider,
            decider_spec=args.decider,
        )
    except OSError as exc:
        print(f"serve: {exc}", file=sys.stderr)
        return 2
    return 0


def _sessions(args: argparse.Namespace) -> int:
    """`opendive sessions`: ask a brain server for its sessions (session.list)."""
    import json

    from websockets.exceptions import WebSocketException

    from .server.client import list_sessions, session_url

    try:
        target = session_url(args.url, token=args.token)
    except ValueError as exc:
        print(f"sessions: {exc}", file=sys.stderr)
        return 2
    try:
        rows = asyncio.run(list_sessions(args.url, token=args.token, ca_cert=args.ca_cert))
    except (OSError, ssl.SSLError, TimeoutError, RuntimeError, WebSocketException) as exc:
        print(f"sessions: {target}: {exc}", file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps({"sessions": rows}, ensure_ascii=False))
        return 0
    if not rows:
        print("no sessions")
        return 0
    for row in rows:
        state = "connected" if row.get("connected") else "parked"
        if row.get("running"):
            state += ", running"
        print(
            f"{row.get('id', '?'):12}  {state:20}  {row.get('mode', '?'):10}  "
            f"{row.get('app', '')}  {row.get('provider') or ''}".rstrip()
        )
    return 0


def jpeg_size(data: bytes) -> tuple[int, int] | None:
    """(width, height) from a JPEG's SOF marker, or None when it is not a JPEG."""
    i, n = 2, len(data)
    while i + 9 < n:
        if data[i] != 0xFF:
            i += 1
            continue
        marker = data[i + 1]
        if marker in (0xD8, 0xD9) or 0xD0 <= marker <= 0xD7 or marker == 0xFF:
            i += 2
            continue
        if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
            height = int.from_bytes(data[i + 5 : i + 7], "big")
            width = int.from_bytes(data[i + 7 : i + 9], "big")
            return (width, height) if width and height else None
        length = int.from_bytes(data[i + 2 : i + 4], "big")
        if length < 2:
            return None
        i += 2 + length
    return None


#: Largest length-prefixed frame accepted on stdin (16 MiB): a bogus length
#: must not make the reader allocate unbounded memory (fail closed).
MAX_FRAME_BYTES = 16 * 1024 * 1024


class StdinFrameCapturer:
    """`run --frames-stdin`: frames pushed by the app over stdin.

    Each frame is a 4-byte big-endian length followed by the JPEG bytes (the
    same stream `live --frames-stdin` reads). `grab()` returns the newest frame.
    In private mode (`privacy_box`) a frame lit outside the target's box is
    never handed to the loop: the stream is not trusted and further frames are
    refused (fail closed), as `live`'s stdin pump and the brain server do.
    """

    def __init__(
        self,
        *,
        privacy_box: tuple[int, int, int, int] | None = None,
        first_frame_timeout_s: float = 3.0,
    ) -> None:
        self._privacy_box = privacy_box
        self._first_frame_timeout_s = first_frame_timeout_s
        self._frame: Frame | None = None
        self._blocked: str | None = None
        self._eof = False
        self._closed = False
        self._condition = threading.Condition()
        self._thread = threading.Thread(
            target=self._read, daemon=True, name="opendive-frames-stdin"
        )
        self._thread.start()

    def _read(self) -> None:
        stream = sys.stdin.buffer
        while True:
            header = stream.read(4)
            if len(header) < 4:
                break
            (size,) = struct.unpack(">I", header)
            if size > MAX_FRAME_BYTES:
                print(
                    f"run: frame of {size} bytes is larger than {MAX_FRAME_BYTES}; refusing frames",
                    file=sys.stderr,
                )
                break
            data = stream.read(size)
            if len(data) < size:
                break
            dimensions = jpeg_size(data)
            if dimensions is None:
                continue
            if self._privacy_box is not None:
                from . import privacy

                try:
                    frac = privacy.lit_outside(data, self._privacy_box)
                except OSError:
                    frac = 1.0  # an unreadable frame is never passed on
                if frac > privacy.MAX_LIT_OUTSIDE:
                    message = (
                        "run: frame shows content outside the private app "
                        f"({frac:.1%} lit); refusing further frames"
                    )
                    print(message, file=sys.stderr)
                    with self._condition:
                        self._blocked = message
                        self._condition.notify_all()
                    return
            frame = Frame(
                jpeg=data,
                width=dimensions[0],
                height=dimensions[1],
                captured_at=time.time(),
                source="client",
            )
            with self._condition:
                self._frame = frame
                self._condition.notify_all()
        with self._condition:
            self._eof = True
            self._condition.notify_all()

    def grab(self) -> Frame:
        deadline = time.monotonic() + self._first_frame_timeout_s
        with self._condition:
            while (
                self._frame is None and not self._eof and self._blocked is None and not self._closed
            ):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                self._condition.wait(remaining)
            if self._blocked is not None:
                raise PrivacyBlocked(self._blocked)
            if self._frame is not None:
                return self._frame
        if self._eof:
            raise CaptureTimeout("no frame from stdin")
        if self._closed:
            raise CaptureTimeout("the stdin frame stream is closed")
        raise CaptureTimeout("no frame from stdin yet")

    def close(self) -> None:
        with self._condition:
            self._closed = True
            self._condition.notify_all()


async def _pump_stdin_frames(
    model: Any,
    latest: list[Any] | None,
    session: Any,
    *,
    privacy_box: tuple[int, int, int, int] | None = None,
    should_stop: Callable[[], bool] | None = None,
) -> None:
    """Frames pushed by the app (its ScreenCaptureKit stream): read from stdin.

    Each frame is a 4-byte big-endian length followed by the JPEG bytes. The
    app writes them as it captures, so a frame reaches the model without a
    `screencapture` subprocess per frame (~0.2 s each).

    In private mode (`privacy_box`) a frame lit outside the target's box is
    never sent: the stream is not trusted and the pump stops (fail closed),
    as the brain server does for its private sessions.
    """
    import struct
    import threading

    from . import privacy
    from .capture import Frame

    loop = asyncio.get_running_loop()
    queue: asyncio.Queue[bytes | None] = asyncio.Queue()

    def reader() -> None:
        stream = sys.stdin.buffer
        while True:
            header = stream.read(4)
            if len(header) < 4:
                break
            (size,) = struct.unpack(">I", header)
            if size > MAX_FRAME_BYTES:
                print(
                    f"live: frame of {size} bytes is larger than {MAX_FRAME_BYTES}; "
                    "refusing frames",
                    file=sys.stderr,
                )
                break
            data = stream.read(size)
            if len(data) < size:
                break
            loop.call_soon_threadsafe(queue.put_nowait, data)
        loop.call_soon_threadsafe(queue.put_nowait, None)

    threading.Thread(target=reader, daemon=True, name="frames-stdin").start()
    while True:
        jpeg = await queue.get()
        if jpeg is None:
            return
        if should_stop is not None and should_stop():
            return
        size = jpeg_size(jpeg)
        if size is None:
            continue
        if privacy_box is not None:
            try:
                frac = privacy.lit_outside(jpeg, privacy_box)
            except OSError:
                frac = 1.0  # an unreadable frame is never passed on
            if frac > privacy.MAX_LIT_OUTSIDE:
                print(
                    "live: frame shows content outside the private app "
                    f"({frac:.1%} lit); refusing further frames",
                    file=sys.stderr,
                )
                return
        frame = Frame(jpeg=jpeg, width=size[0], height=size[1], captured_at=time.time())
        if latest is not None:
            latest[0] = frame
        session.frame_size = size
        await model.send_image(jpeg)


async def _pump_frames(
    model: Any,
    capturer: Capturer,
    fps: float,
    latest: list[Any] | None = None,
    *,
    should_stop: Callable[[], bool] | None = None,
) -> None:
    """Send a screen frame to the live model every 1/fps seconds until cancelled.

    `latest[0]` keeps the newest frame so `act` clicks map from the current
    frame's pixel grid to screen points (a stale or missing frame misplaces
    every click). Stops at once when `should_stop` turns true (Esc twice).
    """
    period = 1.0 / max(0.5, fps)
    while should_stop is None or not should_stop():
        started = time.perf_counter()
        try:
            # The grab (screencapture CLI, ~0.2 s) blocks: run it in a thread so
            # the event loop keeps draining tool calls and audio meanwhile.
            frame = await asyncio.to_thread(capturer.grab)
        except CaptureTimeout:
            frame = None
        if should_stop is not None and should_stop():
            return
        if frame is not None:
            if latest is not None:
                latest[0] = frame
            # No change gate in live: the model should see the screen as it
            # changes (and feel time pass) — an identical frame is not sent
            # twice in a row only to avoid a duplicate packet.
            await model.send_image(frame.jpeg)
        elapsed = time.perf_counter() - started
        await asyncio.sleep(max(0.0, period - elapsed))


async def _pump_audio(
    model: Any, rate: int, *, should_stop: Callable[[], bool] | None = None
) -> None:
    """Stream the microphone as 16-bit mono PCM at the vendor's input rate."""
    try:
        import sounddevice as sd
    except Exception as exc:  # the optional `voice` extra
        print(f"live: microphone needs the voice extra (sounddevice): {exc}", file=sys.stderr)
        return
    loop = asyncio.get_running_loop()
    queue: asyncio.Queue[bytes] = asyncio.Queue()

    def _callback(indata: Any, *_rest: Any) -> None:
        loop.call_soon_threadsafe(queue.put_nowait, bytes(indata))

    with sd.RawInputStream(
        samplerate=rate,
        blocksize=max(256, rate // 10),
        channels=1,
        dtype="int16",
        callback=_callback,
    ):
        while should_stop is None or not should_stop():
            pcm = await queue.get()
            if should_stop is not None and should_stop():
                return
            await model.send_audio(pcm)


async def _run_live_session(
    session: Any, seconds: float, should_stop: Callable[[], bool] | None
) -> None:
    """Run the live session until `seconds` pass or Esc x2 (`should_stop`) fires."""
    task = asyncio.create_task(session.run())
    if should_stop is None:
        with contextlib.suppress(TimeoutError):
            await asyncio.wait_for(task, timeout=seconds)
        return

    async def watch() -> None:
        while not should_stop():
            await asyncio.sleep(0.05)

    watcher = asyncio.create_task(watch())
    try:
        done, _ = await asyncio.wait(
            {task, watcher}, timeout=seconds, return_when=asyncio.FIRST_COMPLETED
        )
        if task in done:
            task.result()
    finally:
        for pending in (task, watcher):
            if not pending.done():
                pending.cancel()
        await asyncio.gather(task, watcher, return_exceptions=True)


def _live_ui(event: str, data: dict[str, Any]) -> None:
    """One machine-readable UI event for the app — the same vocabulary the
    overlay already handles for a task run (transcript, frame, command,
    rejected, outcome, say). Printed as an `@@ui {json}` line on stdout."""
    payload: dict[str, Any] = dict(data)
    payload["event"] = event
    print("@@ui " + json.dumps(payload, ensure_ascii=False), flush=True)


def _live_grounder(spec: str) -> Grounder | None:
    """A vision grounder for the live session, or None when no provider is usable.

    The live provider spec often names a one-turn Provider that also takes
    images (`gemini-live`, `openai-realtime`, `qwen`); when it does not
    (`gemini-interactions`), fall back to OPENDIVE_PROVIDER or the user's
    configured provider. A missing key or unknown vendor just leaves the
    accessibility-only lookup in place — live mode still runs.
    """
    from .live.resolve import ProviderGrounder

    candidates: list[str] = []
    for candidate in (spec, _explicit_provider(None)):
        if candidate and candidate not in candidates:
            candidates.append(candidate)
    for candidate in candidates:
        try:
            provider = get_provider(candidate)
        except (ProviderError, ValueError, OSError):
            continue
        return ProviderGrounder(provider)
    return None


def _privacy_flags(args: argparse.Namespace) -> tuple[str | None, PrivacyBox | None]:
    """`--privacy-app` + `--privacy-box` as a validated pair, or neither."""
    raw_app = getattr(args, "privacy_app", None)
    raw_box = getattr(args, "privacy_box", None)
    if raw_app is None and raw_box is None:
        return None, None
    if raw_app is None:
        raise ValueError("--privacy-box needs --privacy-app (give both or neither)")
    if raw_box is None:
        raise ValueError("--privacy-app needs --privacy-box X0,Y0,X1,Y1 (give both or neither)")
    return parse_privacy_app(raw_app), parse_privacy_box(raw_box)


def _live(args: argparse.Namespace) -> int:
    """Live mode: an always-on voice and screen session over a realtime model."""
    from .live import LiveSession, get_live_model
    from .live.registry import live_instructions

    try:
        privacy_app, privacy_box = _privacy_flags(args)
    except ValueError as exc:
        print(f"live: {exc}", file=sys.stderr)
        return 2
    if privacy_app is not None and not args.frames_stdin and not args.no_screen:
        print(
            "live: private mode needs frames from the app (--frames-stdin) or --no-screen; "
            "refusing to capture the whole screen",
            file=sys.stderr,
        )
        return 2
    try:
        model = get_live_model(
            args.provider, instructions=live_instructions(getattr(args, "stt_language", ""))
        )
    except (ProviderError, ValueError) as exc:
        print(f"live: {exc}", file=sys.stderr)
        return 2
    rate = 24000 if args.provider.startswith(("openai-realtime:", "qwen:")) else 16000
    grounder = _live_grounder(args.provider)

    async def run() -> int:
        capturer: Capturer | None = None
        if args.frames_stdin or args.no_screen:
            capturer = None
        elif screen_recording_trusted():
            capturer = ScreenCapturer()
        else:
            print(
                "screen: no Screen Recording permission — continuing without frames",
                file=sys.stderr,
            )

        live_ctx: Live | None = None
        kill: KillSwitch | None = None
        stack = ExitStack()
        try:
            if args.live:
                prepared = make_live(args.mode, privacy_app=privacy_app, privacy_box=privacy_box)
                if isinstance(prepared, str):
                    print(f"live: {prepared}", file=sys.stderr)
                    return 2
                live_ctx, kill = prepared
                try:
                    stack.enter_context(acting(load_config({}).data_dir))
                except ActingLocked as exc:
                    print(f"live: {exc}", file=sys.stderr)
                    kill.stop()
                    return 2
            latest: list[Any] = [None]
            execute = (
                (lambda command: live_ctx.execute(command, latest[0], live_ctx.should_stop))
                if live_ctx is not None
                else None
            )
            if live_ctx is not None and live_ctx.context is not None:
                context = live_ctx.context
            elif privacy_app is not None:
                context = partial(focused_context, app=privacy_app)
            else:
                context = focused_context
            elements = partial(element_table, app=privacy_app) if privacy_app is not None else None

            session = LiveSession(
                model,
                dry_run=not args.live,
                execute=execute,
                ui=_live_ui,
                context=context,
                elements=elements,
                latest_frame=lambda: latest[0],
                grounder=grounder,
            )
            await model.open()
            should_stop = (lambda: kill.triggered) if kill is not None else None
            # Gemini Live takes a ~1 fps video stream.
            # a faster pump only burns the context.
            gemini_cap = float(os.environ.get("OPENDIVE_GEMINI_MAX_FPS", "1.0") or 1.0)
            fps = (
                min(args.fps, gemini_cap) if args.provider.startswith("gemini-live:") else args.fps
            )
            if capturer is not None:
                print(f"live: screen frames at {fps:g} fps", file=sys.stderr)
                try:
                    first = capturer.grab()
                except CaptureTimeout:
                    first = None
                if first is not None:
                    latest[0] = first
                    await model.send_image(first.jpeg)
                    session.frame_size = (first.width, first.height)
                    _live_ui("frame", {"width": first.width, "height": first.height})
            pump = None
            if getattr(args, "frames_stdin", False):
                print("live: screen frames from the app (stdin)", file=sys.stderr)
                pump = asyncio.create_task(
                    _pump_stdin_frames(
                        model,
                        latest,
                        session,
                        privacy_box=privacy_box,
                        should_stop=should_stop,
                    )
                )
            elif capturer is not None:
                pump = asyncio.create_task(
                    _pump_frames(model, capturer, fps, latest, should_stop=should_stop)
                )
            audio = (
                asyncio.create_task(_pump_audio(model, rate, should_stop=should_stop))
                if args.audio
                else None
            )
            if args.prompt:
                await model.send_text(args.prompt)
            try:
                await _run_live_session(session, args.seconds, should_stop)
            finally:
                tasks = [task for task in (pump, audio) if task is not None]
                for task in tasks:
                    task.cancel()
                if tasks:
                    await asyncio.gather(*tasks, return_exceptions=True)
                await model.close()
        except ProviderError as exc:
            print(f"live: {exc}", file=sys.stderr)
            return 1
        except KeyboardInterrupt:
            print("\nstopped", file=sys.stderr)
            return 130
        finally:
            stack.close()
            if kill is not None:
                kill.stop()
            if capturer is not None:
                capturer.close()
        return 0

    return asyncio.run(run())


def _stt_client(args: argparse.Namespace) -> SttLike:
    from .audio.stt import stt_for

    return stt_for(getattr(args, "stt", None), language=getattr(args, "stt_language", None))


def _resolve_task(args: argparse.Namespace) -> str:
    """The task text: --text, or a transcript from --voice / --voice-file."""
    if args.voice_file:
        text = _stt_client(args).transcribe(Path(args.voice_file).read_bytes())
    elif args.voice:
        from .audio.early import EarlyTranscriber
        from .audio.utterance import looks_complete
        from .audio.voice import record_until_silence

        client = _stt_client(args)
        parts: list[str] = []
        for attempt in range(3):
            if attempt:
                print("voice: still listening — finish your request", file=sys.stderr)
            else:
                print("voice: listening — speak, then stop", file=sys.stderr)
            early = EarlyTranscriber(client)
            samples = record_until_silence(on_pause=early.offer)
            if not samples:
                break
            from .audio.utterance import heard_speech
            from .audio.vad import SAMPLE_RATE
            from .audio.voice import wav_bytes

            if not heard_speech(wav_bytes(samples)[44:], SAMPLE_RATE):
                break  # silence: nothing was said, do not transcribe
            piece = early.finish(samples).strip()
            if piece:
                parts.append(piece)
            if looks_complete(" ".join(parts)):
                break
        text = " ".join(parts)
    else:
        return args.text or ""
    from .audio.utterance import clean_transcript

    text = clean_transcript(text)
    if not text:
        print("voice: nothing transcribed", file=sys.stderr)
        return ""
    print(f"voice: {text}", file=sys.stderr if args.json else sys.stdout)
    return text


def _run(args: argparse.Namespace) -> int:
    try:
        privacy_app, privacy_box = _privacy_flags(args)
    except ValueError as exc:
        print(f"run: {exc}", file=sys.stderr)
        return 2
    if privacy_app is not None and not args.frames_stdin and not args.no_screen:
        print(
            "run: private mode needs frames from the app (--frames-stdin) or --no-screen; "
            "refusing to capture the whole screen",
            file=sys.stderr,
        )
        return 2
    try:
        config = load_config(
            {
                "provider": args.provider,
                "max_turns": args.max_turns,
                "max_tokens": args.max_tokens,
                "runs_dir": args.runs_dir,
                "pointer": args.pointer,
            }
        )
    except ConfigError as exc:
        print(f"config: {exc}", file=sys.stderr)
        return 2
    provider_spec = _resolved_provider(config.provider, args)
    demo = _is_demo(provider_spec)
    if demo:
        # The Demo model: scripted replies, no key, no network, never live.
        provider_spec = "fake:script"
        print("demo: scripted model; runs as a dry run", file=sys.stderr)
    if provider_spec is not None and provider_spec != config.provider:
        config = replace(config, provider=provider_spec)

    try:
        pointer = get_pointer(config.pointer, config)
    except PointerError as exc:
        print(f"pointer: {exc}", file=sys.stderr)
        return 2

    try:
        provider = get_provider(config.provider, timeout_s=config.timeout_s, config=config)
    except (ProviderError, ValueError) as exc:
        print(f"provider: {exc}", file=sys.stderr)
        return 2

    try:
        task = _resolve_task(args)
    except (OSError, RuntimeError, SttError, ValueError) as exc:
        print(f"voice: {exc}", file=sys.stderr)
        return 2
    if not task:
        print("run: give --text, --voice or --voice-file", file=sys.stderr)
        return 2

    routine: Routine | None = None
    if args.routine:
        try:
            routine = RoutineStore().get(args.routine)
        except ValueError as exc:
            print(f"routine: {exc}", file=sys.stderr)
            return 2
        if routine is None:
            print(f"routine: no routine named {args.routine!r}", file=sys.stderr)
            return 2
    else:
        try:
            routine = match_name(RoutineStore().load(), task)
        except ValueError as exc:
            print(f"routine: {exc} — going to the planner", file=sys.stderr)

    capturer: Capturer | None = None
    if args.frames_stdin:
        print("run: screen frames from the app (stdin)", file=sys.stderr)
        capturer = StdinFrameCapturer(privacy_box=privacy_box)
    elif config.screen and not args.no_screen:
        if screen_recording_trusted():
            screen = ScreenCapturer(max_edge=config.max_edge, jpeg_quality=config.jpeg_quality)
            if args.fps > 0:
                stream = ContinuousCapturer(screen, fps=args.fps)
                stream.start()
                capturer = stream
            else:
                capturer = screen
        else:
            print(
                f"screen: no Screen Recording permission for {host_app()} — enable it in "
                "System Settings > Privacy & Security > Screen Recording (see `opendive doctor`); "
                "continuing without a screenshot",
                file=sys.stderr,
            )

    kill: KillSwitch | None = None
    live: Live | None = None
    stack = ExitStack()
    stop_reason = ""
    try:
        mode = "dry-run" if demo else (args.mode or ("drive" if args.live else "dry-run"))
        live_requested = mode in ("background", "drive")
        from .decide.registry import get_decider

        try:
            decider = get_decider(args.decider)
        except (ValueError, OSError) as exc:
            print(f"decider: {exc}", file=sys.stderr)
            return 2
        if live_requested:
            prepared = make_live(mode, decider, privacy_app=privacy_app, privacy_box=privacy_box)
            if isinstance(prepared, str):
                print(f"live: {prepared}", file=sys.stderr)
                return 2
            live, kill = prepared
            try:
                stack.enter_context(acting(config.data_dir))
            except ActingLocked as exc:
                print(f"live: {exc}", file=sys.stderr)
                return 2

        if live_requested and not args.consent:
            if args.json:
                print(
                    "live with --json needs --consent (the caller asks the user)", file=sys.stderr
                )
                return 2
            print(
                "live mode posts real mouse and keyboard input. Esc twice within a second stops it."
            )
            if ask_line("type 'live' to continue: ").strip().lower() != "live":
                print("cancelled", file=sys.stderr)
                return 1

        telemetry_path = new_run_path(config.runs_dir)
        telemetry = Telemetry(telemetry_path, run=telemetry_path.stem, task=task)

        reporter: Reporter
        if args.json:
            frames_dir = telemetry_path.parent / f"{telemetry_path.stem}-frames"
            reporter = JsonReporter(lambda line: print(line, flush=True), frames_dir=frames_dir)
        else:
            print(f"{mode} · provider {provider.name} · task: {task}")
            reporter = TextReporter(print)

        try:
            result = asyncio.run(
                run_task(
                    task,
                    provider=provider,
                    max_turns=config.max_turns,
                    max_tokens=config.max_tokens,
                    reporter=reporter,
                    telemetry=telemetry,
                    capturer=capturer,
                    live=live,
                    mode=mode,
                    confirmations=not args.no_confirm,
                    routine=routine,
                    memory=memory.load(),
                    notes=app_notes.load(),
                    pointer=pointer,
                    elements=args.elements,
                    privacy_app=privacy_app,
                    privacy_box=privacy_box,
                    decider=decider,
                )
            )
            stop_reason = result.stop
        except ProviderError as exc:
            print(f"provider: {exc}", file=sys.stderr)
            return 1
        except KeyboardInterrupt:
            print("\nstopped", file=sys.stderr)
            return 130
    finally:
        stack.close()
        if kill is not None:
            kill.stop()
        if capturer is not None:
            capturer.close()

    print(f"log: {telemetry_path}", file=sys.stderr)
    return 1 if stop_reason == "privacy" else 0


def _see(args: argparse.Namespace) -> int:
    try:
        config = load_config()
    except ConfigError as exc:
        print(f"config: {exc}", file=sys.stderr)
        return 2
    if not screen_recording_trusted():
        print(
            "screen: no Screen Recording permission — System Settings → Privacy & Security → "
            "Screen Recording",
            file=sys.stderr,
        )
        return 2
    max_edge = args.max_edge if args.max_edge is not None else config.max_edge
    capturer = ScreenCapturer(max_edge=max_edge, jpeg_quality=config.jpeg_quality)
    try:
        frame = capturer.grab()
    finally:
        capturer.close()
    out = Path(args.out)
    out.write_bytes(frame.jpeg)
    print(f"{out} · {frame.width}x{frame.height} · {len(frame.jpeg)} bytes")
    return 0


def _port_open(host: str, port: int, timeout: float = 0.2) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def pointer_check(cfg: Config, probe: Callable[..., Any] | None = None) -> tuple[str, str | None]:
    """(status line, fix or None) for the pointer lane. Sends no frames."""
    if not cfg.pointer or cfg.pointer.strip().lower() in ("off", "none"):
        return (
            "off (optional: OPENDIVE_POINTER=dexter and OPENDIVE_DEXTER_URL=ws://host:port/ws)",
            None,
        )
    from .point import pointer_url
    from .point.dexter import cleartext_remote
    from .point.dexter import probe as dexter_probe

    try:
        url = pointer_url(cfg.pointer, cfg)
    except PointerError as exc:
        return f"MISCONFIGURED: {exc}", f"The pointer lane is on but {exc}."
    warning = ""
    if cleartext_remote(url) and cfg.dexter_allow_cleartext:
        warning = " (WARNING: unencrypted ws:// to another host)"
    try:
        key = os.environ.get("OPENDIVE_DEXTER_KEY") or None
        status = asyncio.run((probe or dexter_probe)(url, key))
    except PointerError as exc:
        return (
            f"NOT REACHABLE at {url}{warning}: {exc}",
            "The pointer lane is on but no dexter-server answers at "
            f"{url}. Start one (on a Mac: dexter-server serve --host 127.0.0.1 --port 8770 "
            "--device mlx), fix OPENDIVE_DEXTER_URL, or set OPENDIVE_POINTER=off.",
        )
    return f"ok, {status} at {url}{warning}", None


def _doctor(args: argparse.Namespace | None = None) -> int:
    from .act.quartz import accessibility_trusted

    print(
        f"opendive {__version__} · Python {platform.python_version()} · {platform.platform(terse=True)}"
    )
    print(f"core: opendive-core {_core.core_version()} (Rust extension loaded)")
    try:
        config = load_config()
    except ConfigError as exc:
        print(f"config: ERROR {exc}")
        return 1
    provider_spec = _resolved_provider(config.provider)
    if provider_spec is not None and provider_spec != config.provider:
        config = replace(config, provider=provider_spec)
    print(
        f"config: provider {config.provider} · max_turns {config.max_turns} · runs {config.runs_dir}"
    )

    screen_ok = screen_recording_trusted()
    ax_ok = accessibility_trusted()
    app = host_app()
    print("\npermissions")
    print(
        "  screen recording   "
        + (
            "✓ granted"
            if screen_ok
            else f"✗ missing — enable {app} in Privacy & Security > Screen Recording"
        )
    )
    print(
        "  accessibility      "
        + (
            "✓ granted"
            if ax_ok
            else f"✗ missing — enable {app} in Privacy & Security > Accessibility"
        )
    )
    from . import app_status

    app_lines, app_notes = app_status.report(
        app_status.read_status(), terminal_screen=screen_ok, terminal_ax=ax_ok
    )
    for line in app_lines:
        print("  " + line)
    for note in app_notes:
        print("  ⚠ " + note)
    if not (screen_ok and ax_ok):
        print("\n  grant them, then quit and reopen the app (macOS reads permissions at launch):")
        print(f'    open "{SCREEN_RECORDING_PANE}"')
        print(f'    open "{ACCESSIBILITY_PANE}"')

    print("\nproviders")
    print("  fake:script        ok (scripted, offline)")
    print(
        "  openrouter         "
        + (
            "OPENROUTER_API_KEY is set"
            if os.environ.get("OPENROUTER_API_KEY")
            else "OPENROUTER_API_KEY is not set"
        )
    )
    print(
        "  openai             "
        + (
            "OPENAI_API_KEY is set"
            if os.environ.get("OPENAI_API_KEY")
            else "OPENAI_API_KEY is not set"
        )
    )
    print(
        "  ollama             "
        + (
            "reachable at 127.0.0.1:11434"
            if _port_open("127.0.0.1", 11434)
            else "not running at 127.0.0.1:11434"
        )
    )
    from .providers.chatgpt import find_codex, login_status

    codex = find_codex(config.codex_bin or None)
    if codex is None:
        print("  chatgpt            no trusted Codex CLI found (install it, or set codex_bin)")
    else:
        state = login_status(codex)
        wording = {
            "chatgpt": "signed in with ChatGPT",
            "api-key": "signed in with an API key",
            "signed-out": "not signed in - run `codex login`",
        }.get(state, "sign-in state unknown")
        print(f"  chatgpt            {wording} ({codex})")
    from . import accounts

    print()
    for row in accounts.doctor_lines():
        print(row)
    line, fix = pointer_check(config)
    print("\npointer")
    print(f"  {line}")
    if fix:
        print(f"  fix: {fix}")
    if args is not None and getattr(args, "ping", False):
        from .providers.base import Message

        print("\nping")
        try:
            provider = get_provider(config.provider, timeout_s=config.timeout_s, config=config)
        except (ProviderError, ValueError) as exc:
            print(f"  {config.provider}: {exc}")
            return 1

        async def ask() -> str:
            chunks: list[str] = []
            async for delta in provider.stream(
                [Message("user", "Reply with the single word: pong")], max_tokens=8
            ):
                chunks.append(delta)
            return "".join(chunks)

        try:
            reply = asyncio.run(ask()).strip()
        except ProviderError as exc:
            print(f"  {config.provider}: FAILED — {exc}")
            return 1
        print(f"  {config.provider}: {'ok' if reply else 'empty reply'} — {reply[:60]!r}")
    return 0


def _replay(args: argparse.Namespace) -> int:
    try:
        config = load_config({"runs_dir": args.runs_dir})
    except ConfigError as exc:
        print(f"config: {exc}", file=sys.stderr)
        return 2
    path = Path(args.path) if args.path else latest_run(config.runs_dir)
    if path is None or not path.exists():
        print(f"no runs in {config.runs_dir}", file=sys.stderr)
        return 1
    print(format_replay(read_run(path)))
    return 0


def _history(args: argparse.Namespace) -> int:
    try:
        config = load_config({"runs_dir": args.runs_dir})
    except ConfigError as exc:
        print(f"config: {exc}", file=sys.stderr)
        return 2
    runs = list_runs(config.runs_dir, args.limit)
    if args.json:
        print(json.dumps({"runs": runs}, ensure_ascii=False))
        return 0
    if not runs:
        print(f"no runs in {config.runs_dir}", file=sys.stderr)
        return 0
    print(format_history(runs))
    return 0
