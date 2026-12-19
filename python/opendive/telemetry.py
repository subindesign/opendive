"""Local JSONL telemetry: one file per run, timings only, nothing leaves the machine."""

from __future__ import annotations

import json
import time
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from .clock import CLOCK_NAMES
from .history import build_steps
from .permissions import append_private, ensure_dir
from .redact import scrub

#: Free-text keys in a turn line scrubbed of credentials before writing.
_LINE_SCRUB_KEYS = frozenset({"line", "said", "text", "note"})


def _scrub_line(line: dict[str, Any]) -> dict[str, Any]:
    return {
        key: scrub(value) if key in _LINE_SCRUB_KEYS and isinstance(value, str) else value
        for key, value in line.items()
    }


def _now() -> str:
    return datetime.now(UTC).isoformat(timespec="seconds")


def new_run_path(runs_dir: Path) -> Path:
    ensure_dir(runs_dir)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    path = runs_dir / f"run-{stamp}.jsonl"
    n = 2
    while path.exists():
        path = runs_dir / f"run-{stamp}-{n}.jsonl"
        n += 1
    return path


class Telemetry:
    """Appends one JSON line per turn, plus one for the run summary.

    The run summary carries the optional History fields (mode, provider,
    duration, cumulative clocks, notes and per-action steps); older readers
    ignore them and older files without them stay readable.
    """

    def __init__(
        self, path: Path, *, run: str, task: str = "", mode: str = "", provider: str = ""
    ) -> None:
        self.path = path
        self.run = run
        self.task = scrub(task) if isinstance(task, str) else ""
        self.mode = mode
        self.provider = provider
        self._started = time.monotonic()
        self._clocks: dict[str, float] = {name: 0.0 for name in CLOCK_NAMES}
        self._steps: list[dict[str, Any]] = []
        self._notes: list[str] = []

    def turn(self, *, turn: int, clocks: dict[str, float], lines: list[dict[str, Any]]) -> None:
        record: dict[str, Any] = {"type": "turn", "run": self.run, "ts": _now(), "turn": turn}
        record.update({name: round(clocks.get(name, 0.0), 3) for name in CLOCK_NAMES})
        for name in CLOCK_NAMES:
            self._clocks[name] += float(clocks.get(name, 0.0))
        for kind in ("command", "rejected", "ignored"):
            record[kind] = sum(1 for line in lines if line.get("kind") == kind)
        safe_lines = [_scrub_line(line) if isinstance(line, dict) else line for line in lines]
        record["lines"] = safe_lines
        self._steps.extend(build_steps(safe_lines, clocks))
        for line in safe_lines:
            for key in ("said", "note"):
                text = line.get(key)
                if isinstance(text, str) and text:
                    self._add_note(text)
        self._write(record)

    def _add_note(self, text: str) -> None:
        clean = " ".join(scrub(text).split())[:200].strip()
        if clean and clean not in self._notes and len(self._notes) < 8:
            self._notes.append(clean)

    def finish(
        self,
        *,
        turns: int,
        stop: str,
        mode: str | None = None,
        provider: str | None = None,
        notes: Sequence[str] | None = None,
        duration_ms: float | None = None,
    ) -> None:
        if mode:
            self.mode = mode
        if provider:
            self.provider = provider
        for text in notes or ():
            if isinstance(text, str):
                self._add_note(text)
        elapsed = (
            duration_ms if duration_ms is not None else (time.monotonic() - self._started) * 1000.0
        )
        self._write(
            {
                "type": "run",
                "run": self.run,
                "ts": _now(),
                "task": self.task,
                "turns": turns,
                "stop": stop,
                "mode": self.mode,
                "provider": self.provider,
                "duration_ms": round(max(0.0, elapsed), 3),
                "clocks": {name: round(self._clocks[name], 3) for name in CLOCK_NAMES},
                "notes": list(self._notes),
                "steps": list(self._steps),
            }
        )

    def _write(self, record: dict[str, Any]) -> None:
        append_private(self.path, json.dumps(record, ensure_ascii=False) + "\n")


@dataclass
class ReplayRow:
    turn: int
    clocks: dict[str, float]
    command: int
    rejected: int
    ignored: int


@dataclass
class RunLog:
    path: Path
    stop: str
    turns: int
    rows: list[ReplayRow]


def read_run(path: Path) -> RunLog:
    rows: list[ReplayRow] = []
    stop = ""
    turns = 0
    for raw in path.read_text(encoding="utf-8").splitlines():
        if not raw.strip():
            continue
        record: dict[str, Any] = json.loads(raw)
        if record.get("type") == "turn":
            rows.append(
                ReplayRow(
                    turn=int(record["turn"]),
                    clocks={name: float(record.get(name, 0.0)) for name in CLOCK_NAMES},
                    command=int(record.get("command", 0)),
                    rejected=int(record.get("rejected", 0)),
                    ignored=int(record.get("ignored", 0)),
                )
            )
        elif record.get("type") == "run":
            stop = str(record.get("stop", ""))
            turns = int(record.get("turns", 0))
    return RunLog(path=path, stop=stop, turns=turns, rows=rows)


def latest_run(runs_dir: Path) -> Path | None:
    files = sorted(runs_dir.glob("run-*.jsonl"))
    return files[-1] if files else None


def _epoch_seconds(value: Any, fallback: float) -> float:
    """A run record's ISO `ts` as epoch seconds, or `fallback` (the mtime)."""
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value)
    if isinstance(value, str) and value:
        try:
            return datetime.fromisoformat(value).timestamp()
        except ValueError:
            pass
    return fallback


def _run_summary(path: Path) -> tuple[dict[str, Any], float]:
    mtime = path.stat().st_mtime
    record: dict[str, Any] = {}
    turn_rows = 0
    commands = 0
    rejected = 0
    for raw in path.read_text(encoding="utf-8").splitlines():
        if not raw.strip():
            continue
        try:
            line: dict[str, Any] = json.loads(raw)
        except json.JSONDecodeError:
            continue
        if line.get("type") == "turn":
            turn_rows += 1
            commands += int(line.get("command", 0))
            rejected += int(line.get("rejected", 0))
        elif line.get("type") == "run":
            record = line
    turns = int(record.get("turns", turn_rows))
    summary: dict[str, Any] = {
        "id": path.stem,
        "ts": _epoch_seconds(record.get("ts"), mtime),
        "task": str(record.get("task", "")),
        "turns": turns,
        "commands": commands,
        "rejected": rejected,
        "stop": str(record.get("stop", "")),
    }
    return summary, mtime


def list_runs(runs_dir: Path, limit: int = 20) -> list[dict[str, Any]]:
    """Summaries of the newest `run-*.jsonl` files, newest first."""
    if limit <= 0 or not runs_dir.is_dir():
        return []
    entries = [_run_summary(path) for path in runs_dir.glob("run-*.jsonl")]
    entries.sort(
        key=lambda entry: (entry[0]["ts"], entry[1], entry[0]["id"]),
        reverse=True,
    )
    return [summary for summary, _ in entries[:limit]]


_HEADER = [
    "turn",
    "observe",
    "transport",
    "inference",
    "dispatch",
    "app",
    "feedback",
    "cmd",
    "rej",
    "ign",
]
_WIDTHS = [6, 8, 9, 9, 8, 5, 8, 4, 4, 4]


def format_replay(log: RunLog) -> str:
    """The table `opendive replay` prints."""
    rows: list[list[str]] = []
    for row in log.rows:
        c = row.clocks
        rows.append(
            [
                str(row.turn),
                f"{c['observe_ms']:.1f}",
                f"{c['transport_ms']:.1f}",
                f"{c['inference_ms']:.1f}",
                f"{c['dispatch_ms']:.1f}",
                f"{c['app_ms']:.1f}",
                f"{c['feedback_ms']:.1f}",
                str(row.command),
                str(row.rejected),
                str(row.ignored),
            ]
        )

    def line(cells: list[str]) -> str:
        return "  ".join(cell.rjust(width) for cell, width in zip(cells, _WIDTHS, strict=True))

    out = [f"run {log.path.name} · stop {log.stop or '?'} · turns {log.turns}", line(_HEADER)]
    out.extend(line(row) for row in rows)
    return "\n".join(out)


_HISTORY_HEADER = ["time", "id", "stop", "turns", "commands", "rejected", "task"]
_HISTORY_RIGHT = {3, 4, 5}


def format_history(runs: list[dict[str, Any]]) -> str:
    """The table `opendive history` prints: one row per run, newest first."""
    rows: list[list[str]] = []
    for run in runs:
        ts = float(run.get("ts", 0.0))
        rows.append(
            [
                datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M:%S"),
                str(run.get("id", "")),
                str(run.get("stop", "")) or "?",
                str(run.get("turns", 0)),
                str(run.get("commands", 0)),
                str(run.get("rejected", 0)),
                str(run.get("task", "")),
            ]
        )
    widths = [len(cell) for cell in _HISTORY_HEADER]
    for row in rows:
        widths = [max(width, len(cell)) for width, cell in zip(widths, row, strict=True)]

    def line(cells: list[str]) -> str:
        body = list(cells)
        last = body[-1]
        body[-1] = ""
        head = "  ".join(
            cell.rjust(width) if index in _HISTORY_RIGHT else cell.ljust(width)
            for index, (cell, width) in enumerate(zip(body, widths, strict=True))
        )
        return f"{head}  {last}".rstrip()

    out = [line(_HISTORY_HEADER)]
    out.extend(line(row) for row in rows)
    return "\n".join(out)
