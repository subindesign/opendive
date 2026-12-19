"""History records: richer run summaries, per-action steps and log formatting.

A run is one JSONL file under ``~/.opendive/runs/`` named
``run-YYYYMMDD-HHMMSS[-n].jsonl``. Older files hold ``turn`` records with the
six turn clocks and parsed lines, then one ``run`` record
``{type, run, ts, task, turns, stop}``. New files add optional fields, so old
readers and old records stay valid:

* each turn line gains ``text`` (plain words), ``ok``, ``act_ms``, ``app_ms``,
  ``waited_ms`` (time inside a confirmation prompt), ``note`` and ``said``;
* the ``run`` record gains ``mode``, ``provider``, ``duration_ms``, cumulative
  ``clocks``, ``notes`` (brain notes: said/done text and refusal notes) and
  ``steps`` — one entry per action with the six clocks See / Send / Think /
  Act / App / Check, ``waitedMs`` and ``totalMs``.

This module holds the pure parts: plain-text descriptions, step shaping from a
turn's lines + clocks, copy-log formatting, and loading up to ``RUN_KEEP``
records newest first. ``telemetry.py`` writes the records; the app reads them.
"""

from __future__ import annotations

import json
from collections.abc import Mapping, Sequence
from datetime import datetime
from pathlib import Path
from typing import Any

from .clock import CLOCK_NAMES

#: How many finished task records History keeps in view (HIST-12).
RUN_KEEP = 200
#: The six per-action clocks, in bar/legend order.
STEP_CLOCKS: tuple[str, ...] = ("see", "send", "think", "act", "app", "check")
#: Which turn clock feeds each action clock (see ``build_steps``).
CLOCK_SOURCES: dict[str, str] = {
    "see": "observe_ms",
    "send": "transport_ms",
    "think": "inference_ms",
    "act": "dispatch_ms",
    "app": "app_ms",
    "check": "feedback_ms",
}
#: Longest plain-text description kept in a step.
MAX_TEXT_CHARS = 60


def _clip(text: str, limit: int = MAX_TEXT_CHARS) -> str:
    text = " ".join(text.split())
    if len(text) <= limit:
        return text
    return text[: limit - 3].rstrip() + "..."


def _unquote(rest: str) -> str:
    text = rest.strip()
    if len(text) >= 2 and text.startswith('"') and text.endswith('"'):
        text = text[1:-1].replace('\\"', '"').replace("\\\\", "\\")
    return text


def _numbers(tokens: Sequence[str]) -> list[float]:
    out: list[float] = []
    for token in tokens:
        try:
            out.append(float(token))
        except ValueError:
            continue
    return out


def _point(values: Sequence[float]) -> str:
    if len(values) >= 2:
        return f"({int(values[0])}, {int(values[1])})"
    return ""


def describe_command(line: str) -> str:
    """Plain words for one command line, for the History action rows."""
    raw = line.strip()
    if not raw:
        return ""
    parts = raw.split(None, 1)
    verb = parts[0].lower()
    rest = parts[1].strip() if len(parts) > 1 else ""
    tokens = rest.split()
    numbers = _numbers(tokens)
    if verb == "click":
        if tokens and tokens[0].startswith("#"):
            return f"Clicked element {tokens[0]}"
        where = _point(numbers)
        button = " right" if "right" in tokens else " middle" if "middle" in tokens else ""
        return f"Clicked{button} at {where}" if where else "Clicked"
    if verb == "double":
        where = _point(numbers)
        return f"Double-clicked at {where}" if where else "Double-clicked"
    if verb == "drag":
        if len(numbers) >= 4:
            start = _point(numbers[:2])
            end = _point(numbers[2:4])
            return f"Dragged from {start} to {end}"
        return "Dragged"
    if verb == "move":
        where = _point(numbers)
        return f"Moved to {where}" if where else "Moved the pointer"
    if verb == "scroll":
        direction = tokens[0].lower() if tokens else ""
        if direction in ("up", "down", "left", "right"):
            return f"Scrolled {direction}"
        return f"Scrolled {_clip(rest)}".strip()
    if verb == "type":
        if tokens and tokens[0].startswith("#"):
            text = _clip(_unquote(" ".join(tokens[1:])))
            return f'Typed "{text}" into element {tokens[0]}'
        return f'Typed "{_clip(_unquote(rest))}"'
    if verb == "press":
        return f"Pressed {_clip(rest)}" if rest else "Pressed a key"
    if verb == "hold":
        return f"Held {_clip(rest)}" if rest else "Held a key"
    if verb == "release":
        return f"Released {_clip(rest)}" if rest else "Released a key"
    if verb == "open":
        target = _clip(_unquote(rest), 40)
        return f"Opened {target}" if target else "Opened an app"
    if verb == "wait":
        ms = int(numbers[0]) if numbers else 0
        return f"Waited {ms} ms" if ms > 0 else "Waited"
    if verb == "say":
        return f'Said "{_clip(_unquote(rest))}"'
    if verb == "done":
        text = _clip(_unquote(rest))
        return f"Done: {text}" if text else "Done"
    if verb == "point":
        return f"Pointed: {_clip(_unquote(rest))}"
    if verb == "circle":
        return "Drew a circle"
    if verb == "arrow":
        return "Drew an arrow"
    if verb == "box":
        return "Drew a box"
    if verb == "label":
        return "Added a label"
    if verb == "card":
        return "Added a card"
    if verb == "clear":
        return "Cleared the drawings"
    return _clip(raw, 80)


def _truthy(value: Any) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    if isinstance(value, str):
        return value.strip().lower() in ("true", "1", "yes")
    return False


def _number(value: Any) -> float:
    if isinstance(value, bool):
        return 0.0
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str):
        try:
            return float(value)
        except ValueError:
            return 0.0
    return 0.0


def line_ok(kind: str, verdict: str = "", ran: bool = False) -> bool:
    """Whether a line succeeded: a planned (dry-run) or ran command, not a refusal."""
    return kind == "command" and (not verdict or ran)


def build_steps(
    lines: Sequence[Mapping[str, Any]], clocks: Mapping[str, float]
) -> list[dict[str, Any]]:
    """One action step per command/rejected line of a turn, with the six clocks.

    A turn's See (observe), Send (transport) and Think (inference) happen once
    before its first action, and Check (feedback) once after its last action;
    Act (dispatch) and App (the app response) belong to each action. That way
    a single-action turn carries all six and a multi-action turn never counts
    the same turn clock twice. ``waitedMs`` is the time spent inside a
    confirmation prompt (the hatch over Act in History).
    """
    actions = [
        line
        for line in lines
        if line.get("kind") in ("command", "rejected") and isinstance(line.get("line"), str)
    ]
    if not actions:
        return []
    last = len(actions) - 1
    steps: list[dict[str, Any]] = []
    for index, line in enumerate(actions):
        kind = str(line.get("kind", ""))
        raw_line = str(line.get("line", ""))
        ok_raw = line.get("ok")
        ok = (
            _truthy(ok_raw)
            if ok_raw is not None
            else line_ok(kind, str(line.get("verdict", "") or ""), _truthy(line.get("ran")))
        )
        act = _number(line.get("act_ms"))
        if "act_ms" not in line and index == 0:
            act = _number(clocks.get("dispatch_ms"))
        app = _number(line.get("app_ms"))
        if "app_ms" not in line and index == last:
            app = _number(clocks.get("app_ms"))
        values = {
            "see": _number(clocks.get("observe_ms")) if index == 0 else 0.0,
            "send": _number(clocks.get("transport_ms")) if index == 0 else 0.0,
            "think": _number(clocks.get("inference_ms")) if index == 0 else 0.0,
            "act": act,
            "app": app,
            "check": _number(clocks.get("feedback_ms")) if index == last else 0.0,
        }
        total = sum(values.values())
        text = line.get("text")
        step: dict[str, Any] = {
            "line": raw_line,
            "text": str(text) if isinstance(text, str) and text else describe_command(raw_line),
            "ok": ok,
            **{name: round(values[name], 3) for name in STEP_CLOCKS},
            "waitedMs": round(_number(line.get("waited_ms")), 3),
            "totalMs": round(total, 3),
            "kind": kind,
        }
        steps.append(step)
    return steps


def format_copy_log(steps: Sequence[Mapping[str, Any]]) -> str:
    """The "Copy log" text: ``<line>\\t<seconds> s`` per action."""
    rows = []
    for step in steps:
        line = str(step.get("line", ""))
        total = _number(step.get("totalMs"))
        rows.append(f"{line}\t{total / 1000.0:.2f} s")
    return "\n".join(rows)


def _epoch_seconds(value: Any, fallback: float) -> float:
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value)
    if isinstance(value, str) and value:
        try:
            return datetime.fromisoformat(value).timestamp()
        except ValueError:
            pass
    return fallback


def _sort_key(path: Path) -> tuple[str, int]:
    """``run-YYYYMMDD-HHMMSS[-n]`` → (stamp, numeric suffix)."""
    parts = path.stem.split("-")
    if len(parts) >= 3:
        stamp = f"{parts[1]}-{parts[2]}"
        suffix = int(parts[3]) if len(parts) >= 4 and parts[3].isdigit() else 0
        return stamp, suffix
    return path.stem, 0


def _clean_step(raw: Mapping[str, Any]) -> dict[str, Any]:
    values = {name: round(_number(raw.get(name)), 3) for name in STEP_CLOCKS}
    waited = round(_number(raw.get("waitedMs", raw.get("waited_ms"))), 3)
    total = raw.get("totalMs")
    total_ms = _number(total) if total is not None else sum(values.values())
    line = str(raw.get("line", ""))
    text = raw.get("text")
    return {
        "line": line,
        "text": str(text) if isinstance(text, str) and text else describe_command(line),
        "ok": _truthy(raw.get("ok", True)),
        **values,
        "waitedMs": waited,
        "totalMs": round(total_ms, 3),
        "kind": str(raw.get("kind", "command")),
    }


def read_history_run(path: Path) -> dict[str, Any]:
    """One run file as a full History record (old files included)."""
    mtime = path.stat().st_mtime
    run_record: dict[str, Any] = {}
    turns: list[dict[str, Any]] = []
    first_ts: Any = None
    for raw in path.read_text(encoding="utf-8").splitlines():
        if not raw.strip():
            continue
        try:
            record: Any = json.loads(raw)
        except json.JSONDecodeError:
            continue
        if not isinstance(record, dict):
            continue
        if record.get("type") == "turn":
            turns.append(record)
            if first_ts is None:
                first_ts = record.get("ts")
        elif record.get("type") == "run":
            run_record = record

    clocks = {name: 0.0 for name in CLOCK_NAMES}
    derived: list[dict[str, Any]] = []
    commands = 0
    rejected = 0
    for turn in turns:
        turn_clocks = {name: _number(turn.get(name)) for name in CLOCK_NAMES}
        for name in CLOCK_NAMES:
            clocks[name] += turn_clocks[name]
        lines = turn.get("lines")
        if isinstance(lines, list):
            row_lines = [line for line in lines if isinstance(line, dict)]
            commands += sum(1 for line in row_lines if line.get("kind") == "command")
            rejected += sum(1 for line in row_lines if line.get("kind") == "rejected")
            derived.extend(build_steps(row_lines, turn_clocks))
        else:
            commands += int(_number(turn.get("command")))
            rejected += int(_number(turn.get("rejected")))

    recorded_clocks = run_record.get("clocks")
    if isinstance(recorded_clocks, dict):
        clocks = {name: _number(recorded_clocks.get(name)) for name in CLOCK_NAMES}

    recorded_steps = run_record.get("steps")
    if isinstance(recorded_steps, list):
        steps = [_clean_step(step) for step in recorded_steps if isinstance(step, dict)]
    else:
        steps = derived

    recorded_notes = run_record.get("notes")
    notes = (
        [str(note) for note in recorded_notes if isinstance(note, str)]
        if isinstance(recorded_notes, list)
        else []
    )
    duration = run_record.get("duration_ms")
    duration_ms = _number(duration) if duration is not None else sum(clocks.values())
    ts_value = run_record.get("ts") if run_record else first_ts
    ts = _epoch_seconds(ts_value, mtime)
    stop = str(run_record.get("stop", ""))
    if not run_record:
        state = "active"
    elif stop == "done":
        state = "done"
    else:
        state = "failed"
    turns_value = run_record.get("turns")
    return {
        "id": path.stem,
        "file": path.name,
        "ts": ts,
        "task": str(run_record.get("task", "")),
        "mode": str(run_record.get("mode", "")),
        "provider": str(run_record.get("provider", "")),
        "turns": int(_number(turns_value)) if turns_value is not None else len(turns),
        "commands": commands,
        "rejected": rejected,
        "stop": stop,
        "state": state,
        "duration_ms": round(duration_ms, 3),
        "clocks": {name: round(clocks[name], 3) for name in CLOCK_NAMES},
        "notes": notes,
        "steps": steps,
    }


def load_runs(runs_dir: Path, limit: int = RUN_KEEP) -> list[dict[str, Any]]:
    """The newest ``limit`` run records, newest first (old records readable)."""
    if limit <= 0 or not runs_dir.is_dir():
        return []
    entries: list[tuple[Path, dict[str, Any]]] = []
    for path in runs_dir.glob("run-*.jsonl"):
        try:
            entries.append((path, read_history_run(path)))
        except OSError:
            continue
    entries.sort(
        key=lambda item: (item[1]["ts"], _sort_key(item[0]), item[0].name),
        reverse=True,
    )
    return [record for _, record in entries[:limit]]
