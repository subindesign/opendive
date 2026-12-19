"""Reporters: how the loop tells someone what happened.

`TextReporter` prints to the terminal (the golden tests pin its output).
`JsonReporter` writes one JSON object per line for the macOS app, and asks
confirmations over stdin.
"""

from __future__ import annotations

import json
import sys
from collections.abc import Callable
from pathlib import Path
from typing import Any, Protocol

from .. import _core
from ..capture import Frame
from ..permissions import write_private
from ..safety.terminal import ask_line

Emit = Callable[[str], None]


class Reporter(Protocol):
    """What the loop reports to."""

    def start(self, *, task: str, provider: str, live: bool) -> None: ...

    def turn(self, turn: int) -> None: ...

    def frame(self, turn: int, frame: Frame) -> None: ...

    def command(self, turn: int, command: _core.Command, events: list[str]) -> None: ...

    def rejected(self, turn: int, rejected: _core.Rejected) -> None: ...

    def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool: ...

    def outcome(
        self, turn: int, command: _core.Command, verdict: str, ran: bool, note: str
    ) -> None: ...

    def finish(self, *, stop: str, turns: int, commands: int, rejected: int) -> None: ...


class TextReporter:
    """Terminal output: the format the golden tests pin."""

    def __init__(self, emit: Emit = print) -> None:
        self._print = emit

    def start(self, *, task: str, provider: str, live: bool) -> None:
        del task, provider, live

    def turn(self, turn: int) -> None:
        self._print(f"\nturn {turn}")

    def frame(self, turn: int, frame: Frame) -> None:
        del turn, frame

    def command(self, turn: int, command: _core.Command, events: list[str]) -> None:
        del turn
        self._print(f"  {command.line}")
        for event in events:
            self._print(f"    → {event}")

    def rejected(self, turn: int, rejected: _core.Rejected) -> None:
        del turn
        self._print(f"  {rejected.raw}")
        self._print(f"    ✗ {rejected.code} — {rejected.message}")

    def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool:
        del turn
        self._print(f"    ? confirm ({verdict.code}): {verdict.reason}")
        answer = ask_line(f"    run {command.line}? [y/N] ")
        return answer.strip().lower() in ("y", "yes")

    def outcome(
        self, turn: int, command: _core.Command, verdict: str, ran: bool, note: str
    ) -> None:
        del turn, command, verdict
        self._print("    ✓ ran" if ran else f"    ✗ {note}")

    def finish(self, *, stop: str, turns: int, commands: int, rejected: int) -> None:
        self._print(
            f"\nstop: {stop} · turns: {turns} · commands: {commands} · rejected: {rejected}"
        )


class JsonReporter:
    """One JSON object per line on stdout; confirmations are read from stdin.

    Events: start, turn, frame, command, rejected, confirm, outcome, end.
    A confirmation is answered by writing ``{"id": <id>, "answer": true|false}``
    to stdin.
    """

    def __init__(self, emit: Emit = print, *, frames_dir: Path | None = None) -> None:
        self._emit = emit
        self._frames_dir = frames_dir
        self._next_id = 1

    def _json(self, obj: dict[str, Any]) -> None:
        self._emit(json.dumps(obj, ensure_ascii=False))

    def start(self, *, task: str, provider: str, live: bool) -> None:
        self._json({"type": "start", "task": task, "provider": provider, "live": live})

    def turn(self, turn: int) -> None:
        self._json({"type": "turn", "turn": turn})

    def frame(self, turn: int, frame: Frame) -> None:
        if self._frames_dir is None:
            return
        path = self._frames_dir / f"turn-{turn}.jpg"
        write_private(path, frame.jpeg)
        self._json(
            {
                "type": "frame",
                "turn": turn,
                "width": frame.width,
                "height": frame.height,
                "source": frame.source,
                "path": str(path),
            }
        )

    def command(self, turn: int, command: _core.Command, events: list[str]) -> None:
        self._json({"type": "command", "turn": turn, "line": command.line, "events": events})

    def rejected(self, turn: int, rejected: _core.Rejected) -> None:
        self._json(
            {
                "type": "rejected",
                "turn": turn,
                "line": rejected.raw,
                "code": rejected.code,
                "message": rejected.message,
            }
        )

    def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool:
        request_id = self._next_id
        self._next_id += 1
        self._json(
            {
                "type": "confirm",
                "id": request_id,
                "turn": turn,
                "line": command.line,
                "code": verdict.code,
                "reason": verdict.reason,
            }
        )
        for raw in sys.stdin:
            raw = raw.strip()
            if not raw:
                continue
            try:
                message: dict[str, Any] = json.loads(raw)
            except json.JSONDecodeError:
                continue
            if message.get("id") == request_id and "answer" in message:
                return bool(message["answer"])
        return False

    def outcome(
        self, turn: int, command: _core.Command, verdict: str, ran: bool, note: str
    ) -> None:
        self._json(
            {
                "type": "outcome",
                "turn": turn,
                "line": command.line,
                "verdict": verdict,
                "ran": ran,
                "note": note,
            }
        )

    def finish(self, *, stop: str, turns: int, commands: int, rejected: int) -> None:
        self._json(
            {
                "type": "end",
                "stop": stop,
                "turns": turns,
                "commands": commands,
                "rejected": rejected,
            }
        )
