"""Client-side execution (V2.1): a `Live` whose `execute()` asks the client.

A session created with `executor: "client"` runs a brain on another machine
from the client. The brain gates and confirms every command as usual, then
sends `computer.execute` (the command's event plan) and waits for the client's
`command.result` — it never posts input itself (that needs the client's
machine: X11/XTEST for `clients/linux`).

A kill switch on the client side is `stop.request`: the run stops before its
next command (`Live.should_stop`) and the current `wait` is abandoned.
"""

from __future__ import annotations

import threading
from collections.abc import Callable
from dataclasses import dataclass, field
from enum import StrEnum

from .. import _core
from ..brain.loop import Live
from ..capture import Frame
from ..decide.base import Decider
from ..decide.heuristic import HeuristicDecider
from ..safety.gate import available as gate_available
from ..safety.gate import check as gate_check

# How long one `computer.execute` may take before it counts as not run.
EXECUTE_TIMEOUT_S = 120.0

Send = Callable[[str, dict[str, object]], None]


class Answer(StrEnum):
    """What a `command.result` meant to the executor."""

    #: The result woke the waiting run.
    ANSWERED = "answered"
    #: A late result for a request `stop()` already resolved (the kill switch
    #: raced the in-flight plan) — expected, not an error.
    STALE = "stale"
    #: No such `computer.execute` in this session.
    UNKNOWN = "unknown"


@dataclass
class _Pending:
    """One `computer.execute` waiting for its `command.result`."""

    event: threading.Event = field(default_factory=threading.Event)
    ran: bool = False
    note: str = ""
    answered: bool = False


class ClientExecutor:
    """Pending `computer.execute` requests; the client answers `command.result`."""

    def __init__(self, send: Send, *, timeout: float = EXECUTE_TIMEOUT_S) -> None:
        self._send = send
        self._timeout = timeout
        self._seq = 0
        self._waiting: dict[int, _Pending] = {}
        # Ids that `stop()` resolved itself: their late `command.result` (the
        # client aborting the same plan) is stale, not an unknown execution.
        self._abandoned: set[int] = set()
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._note = ""

    def open(self, line: str, events: list[str]) -> int:
        """Ask the client to post one plan; returns the request id."""
        with self._lock:
            self._seq += 1
            request_id = self._seq
            self._waiting[request_id] = _Pending()
            self._note = ""
        self._send(
            "computer.execute",
            {"id": request_id, "line": line, "events": list(events)},
        )
        return request_id

    def answer(self, request_id: int, ran: bool, note: str) -> Answer:
        """The client's `command.result`: wake the waiting run (once per id)."""
        with self._lock:
            entry = self._waiting.get(request_id)
            if entry is None:
                if request_id in self._abandoned:
                    self._abandoned.discard(request_id)
                    return Answer.STALE
                return Answer.UNKNOWN
            if entry.answered:
                if self._stop.is_set() or request_id in self._abandoned:
                    # stop() answered it first; this is the client's own
                    # result for the same plan.
                    self._abandoned.discard(request_id)
                    return Answer.STALE
                return Answer.UNKNOWN
            entry.answered = True
            entry.ran = bool(ran)
            entry.note = str(note)
        entry.event.set()
        return Answer.ANSWERED

    def wait(self, request_id: int) -> bool:
        """Block until the client answers; False on a no, a timeout or a stop."""
        with self._lock:
            entry = self._waiting.get(request_id)
        if entry is None:
            self._note = "the command was not sent to the client"
            return False
        answered = entry.event.wait(self._timeout)
        with self._lock:
            self._waiting.pop(request_id, None)
        if not answered:
            self._note = f"the client did not answer within {self._timeout:.0f} s"
            return False
        if not entry.ran:
            self._note = entry.note or "the client did not post the input"
        return entry.ran

    def stop(self) -> None:
        """The client asked to stop (`stop.request`): wake a waiting execute."""
        self._stop.set()
        with self._lock:
            waiting = list(self._waiting.items())
        for request_id, entry in waiting:
            with self._lock:
                if entry.answered:
                    continue
                entry.answered = True
                entry.note = "stopped (Esc twice)"
                self._abandoned.add(request_id)
            entry.event.set()

    def reset(self) -> None:
        """A new run begins: forget an earlier stop and note."""
        self._stop.clear()
        self._note = ""
        with self._lock:
            self._abandoned.clear()

    def stopped(self) -> bool:
        """True once the client sent `stop.request` in this run."""
        return self._stop.is_set()

    def explain(self) -> str:
        """Why the last `wait` returned False."""
        if self._note:
            return self._note
        if self._stop.is_set():
            return "stopped (Esc twice)"
        return "stopped mid-command (Esc twice)"


def make_client_live(
    executor: ClientExecutor,
    decider: Decider | None = None,
    *,
    privacy_app: str | None = None,
    privacy_box: tuple[int, int, int, int] | None = None,
) -> Live | str:
    """The `Live` for a `session.create {executor: "client"}` session.

    The gate and the confirmation stay in the brain; only posting the input
    moves to the client (`computer.execute` → `command.result`). Returns a
    string (the reason) when the gate is unavailable: live then refuses to
    start. A private session (`privacy_app` / `privacy_box`) is refused: the
    client posts the input and `computer.execute` carries no target app or
    box, so the brain cannot pin it to the private app — fail closed instead
    of letting the client's frontmost app take the keys.
    """
    if privacy_app or privacy_box is not None:
        return (
            "private mode cannot use the client executor: the brain cannot pin the "
            "client's input to the target app — use the brain executor"
        )
    if decider is None:
        decider = HeuristicDecider()
    if not gate_available():
        return "the safety gate extension is unavailable; refusing to run live"

    def gate(
        command: _core.Command,
        *,
        target_name: str | None = None,
        context: str | None = None,
    ) -> _core.Verdict:
        verdict = gate_check(command, target_name=target_name, context=context)
        if verdict.wants_risk:
            verdict = gate_check(
                command,
                target_name=target_name,
                risk_score=decider.risk(command),
                context=context,
            )
        return verdict

    def execute(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        del frame
        if should_stop():
            return False
        request_id = executor.open(command.line, list(command.events))
        return executor.wait(request_id)

    from ..act.focus import FocusGuard, make_front_app
    from ..ax import focused_context

    return Live(
        gate=gate,
        execute=execute,
        should_stop=executor.stopped,
        explain=executor.explain,
        context=focused_context,
        focus_guard=FocusGuard(make_front_app()),
    )
