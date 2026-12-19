"""Protocol v1: the brain server — one WebSocket per session, loopback by default.

Text frames carry one JSON envelope ``{"v": 1, "type": "<event>", "data": {...}}``.
Binary frames carry media: a 13-byte header ``>BdI`` (kind, ts, seq) then the
payload; kind 1 is a JPEG screen frame from the client.

client -> brain: session.create, memory.set, routines.set, input.text.append,
                 confirm.reply, client.state, ping, ax.elements, ax.result
brain -> client: session.created, run.started, turn, frame, computer.commands,
                 rejected, confirm.request, outcome, run.finished, error, pong
"""

from __future__ import annotations

import asyncio
import contextlib
import hmac
import json
import os
import secrets
import ssl
import struct
import threading
import time
import uuid
from collections.abc import Callable
from contextlib import ExitStack
from dataclasses import dataclass, field
from typing import Any, TypedDict, cast
from urllib.parse import parse_qs, urlsplit

from websockets.asyncio.server import Server, ServerConnection
from websockets.asyncio.server import serve as ws_serve
from websockets.exceptions import ConnectionClosed

from .. import _core, app_notes, consent, privacy
from ..brain.loop import Live, run_task
from ..capture import Capturer, CaptureTimeout, Frame, ScreenCapturer, screen_recording_trusted
from ..config import ConfigError, load_config
from ..elstore import ElementStore, table_from_result
from ..first_model import is_demo_provider
from ..memory import validate as validate_memory
from ..providers import ProviderError, get_provider, validate_spec
from ..routines import Routine, catalog, match_name
from ..safety.acting import ActingLocked, acting
from ..telemetry import Telemetry, list_runs, new_run_path
from ..wiring import make_live
from .executor import Answer, ClientExecutor, make_client_live

PROTOCOL_VERSION = 1
SESSION_PATH = "/v1/session"
DEFAULT_PORT = 8765
HEADER = struct.Struct(">BdI")
FRAME_KIND = 1
CONFIRM_TIMEOUT_S = 180.0
# How long a disconnected session stays parked for `session.create {resume}`.
RESUME_TTL_S = 300.0
# How long a disconnect waits for its stopped run to unwind before parking.
DISCONNECT_GRACE_S = 5.0
# How long `ax.query` waits for the client's `ax.result` before the run falls
# back to the brain's own accessibility reader (`session.create.capabilities`
# is optional in protocol v1: clients that send none are asked, with this
# short cap).
AX_QUERY_TIMEOUT_S = 1.0


def _parse_privacy_box(value: object) -> tuple[int, int, int, int]:
    """`session.create.privacy_box`: [x0, y0, x1, y1] in frame pixels."""
    if (
        not isinstance(value, list)
        or len(value) != 4
        or not all(isinstance(v, int) and not isinstance(v, bool) for v in value)
    ):
        raise ValueError("privacy_box must be [x0, y0, x1, y1] in frame pixels")
    x0, y0, x1, y1 = value
    if x0 < 0 or y0 < 0 or x1 <= x0 or y1 <= y0:
        raise ValueError("privacy_box must be [x0, y0, x1, y1] with x1 > x0 and y1 > y0")
    return x0, y0, x1, y1


MAX_PRIVACY_APP_CHARS = 200

# Modes that post real input; everything else only plans or points.
LIVE_MODES = ("background", "drive")


def _demo_mode(mode: str, demo: bool) -> str:
    """FM-3: a Demo session only ever plans (dry-run) or points (guide)."""
    if demo and mode in LIVE_MODES:
        return "dry-run"
    return mode


def _parse_privacy_app(value: object) -> str:
    """`session.create.privacy_app`: a bundle identifier (stripped, capped)."""
    if not isinstance(value, str):
        raise ValueError("privacy_app must be a bundle identifier string")
    app = value.strip()
    if len(app) > MAX_PRIVACY_APP_CHARS:
        raise ValueError(f"privacy_app must be at most {MAX_PRIVACY_APP_CHARS} characters")
    return app


class LastFrameCapturer:
    """The client streams frames; the brain keeps the newest one for the planner."""

    def __init__(self) -> None:
        self._frame: Frame | None = None
        self._lock = threading.Lock()

    def set(self, frame: Frame) -> None:
        with self._lock:
            self._frame = frame

    def has_frame(self) -> bool:
        """True once the client has streamed at least one frame."""
        with self._lock:
            return self._frame is not None

    def latest(self) -> Frame | None:
        """The newest frame, or None before the first one (for session parking)."""
        with self._lock:
            return self._frame

    def grab(self) -> Frame:
        with self._lock:
            frame = self._frame
        if frame is None:
            raise CaptureTimeout("no frame from the client yet")
        return frame

    def clear(self) -> None:
        """Drop the held frame (private mode: a frame from before the target
        app's box was known must not be used for a run)."""
        with self._lock:
            self._frame = None

    def close(self) -> None:
        pass


def _int_field(data: dict[str, Any], key: str) -> int:
    """An integer field, or 0 when the client sent anything else (never raises)."""
    value = data.get(key, 0)
    if isinstance(value, bool) or not isinstance(value, int):
        return 0
    return value


def _parse_frame_meta(data: dict[str, Any]) -> tuple[int, int, float]:
    """`media.frame.meta`: {width, height, ts} for the binary frame that follows."""
    width, height = data.get("width"), data.get("height")
    if not all(isinstance(v, int) and not isinstance(v, bool) for v in (width, height)):
        raise ValueError("width and height must be integers")
    assert isinstance(width, int) and isinstance(height, int)
    if width < 0 or height < 0:
        raise ValueError("width and height must not be negative")
    ts = data.get("ts", 0.0)
    if not isinstance(ts, (int, float)) or isinstance(ts, bool):
        raise ValueError("ts must be a number (epoch seconds)")
    return width, height, float(ts)


@dataclass
class _ConfirmWait:
    """One pending `confirm.request`: decided exactly once (reply, stop, cancel or timeout)."""

    event: threading.Event = field(default_factory=threading.Event)
    answer: bool = False
    decided: bool = False


class ConfirmBox:
    """A confirm.request waiting for confirm.reply from the client (thread-safe)."""

    def __init__(self, send: Send) -> None:
        self._send = send
        self._seq = 0
        self._waiting: dict[int, _ConfirmWait] = {}
        self._cancelled = False
        self._lock = threading.Lock()

    def open(self, data: dict[str, Any]) -> int:
        with self._lock:
            self._seq += 1
            request_id = self._seq
            if self._cancelled:
                # The connection is gone: fail closed, never wait (wait() sees
                # no entry and answers False).
                return request_id
            self._waiting[request_id] = _ConfirmWait()
        self._send("confirm.request", dict(data, id=request_id))
        return request_id

    def _resolve(self, wait: _ConfirmWait, yes: bool) -> bool:
        """Decide a waiting confirm once (the first resolver wins); False if already decided."""
        with self._lock:
            if wait.decided:
                return False
            wait.decided = True
            wait.answer = yes
        wait.event.set()
        return True

    def _resolve_all(self, yes: bool) -> None:
        with self._lock:
            waiting = list(self._waiting.values())
        for wait in waiting:
            self._resolve(wait, yes)

    def cancel(self) -> None:
        """The connection closed: every waiting confirm answers no, and so does any later one."""
        with self._lock:
            self._cancelled = True
        self._resolve_all(False)

    def cancel_pending(self) -> None:
        """`stop.request`: every waiting confirm answers no at once; later ones still work."""
        self._resolve_all(False)

    def wait(self, request_id: int, timeout: float = CONFIRM_TIMEOUT_S) -> bool:
        with self._lock:
            wait = self._waiting.get(request_id)
        if wait is None:
            return False
        if not wait.event.wait(timeout):
            # Timeout and a late reply race on one decision: whichever resolves
            # first wins, so a reply arriving after the timeout can never turn
            # the timed-out No into a Yes (and it is refused as unknown).
            self._resolve(wait, False)
        with self._lock:
            self._waiting.pop(request_id, None)
            return wait.answer

    def answer(self, request_id: int, yes: bool) -> bool:
        with self._lock:
            wait = self._waiting.get(request_id)
        if wait is None:
            return False
        return self._resolve(wait, bool(yes))


@dataclass
class _AxQuery:
    """One `ax.query` waiting for its `ax.result`."""

    event: threading.Event = field(default_factory=threading.Event)
    reply: dict[str, Any] | None = None
    answered: bool = False


class AxQueries:
    """Pending `ax.query` requests; the client answers `ax.result` (thread-safe)."""

    def __init__(self, send: Send, *, timeout: float = AX_QUERY_TIMEOUT_S) -> None:
        self._send = send
        self._timeout = timeout
        self._waiting: dict[str, _AxQuery] = {}
        self._lock = threading.Lock()

    def query(self, app: str | None = None) -> dict[str, Any] | None:
        """Ask the client for its element table; None when no answer arrives in time."""
        query_id = "ax_" + uuid.uuid4().hex
        waiter = _AxQuery()
        with self._lock:
            self._waiting[query_id] = waiter
        self._send("ax.query", {"query_id": query_id, "app": app})
        answered = waiter.event.wait(self._timeout)
        with self._lock:
            self._waiting.pop(query_id, None)
        if not answered or waiter.reply is None:
            return None
        return waiter.reply

    def answer(self, query_id: object, data: dict[str, Any]) -> bool:
        """An `ax.result`: wake the waiting query (once per id)."""
        if not isinstance(query_id, str) or not query_id:
            return False
        with self._lock:
            waiter = self._waiting.get(query_id)
            if waiter is None or waiter.answered:
                return False
            waiter.answered = True
            waiter.reply = data
        waiter.event.set()
        return True

    def cancel(self) -> None:
        """The connection closed: every waiting query resolves with no reply."""
        with self._lock:
            waiters = list(self._waiting.values())
        for waiter in waiters:
            if not waiter.answered:
                waiter.answered = True
                waiter.reply = None
            waiter.event.set()


Send = Any  # callable(kind: str, data: dict) — a WsReporter's transport


class WsReporter:
    """Reporter that pushes protocol v1 events to the client (thread-safe)."""

    def __init__(
        self,
        send: Send,
        confirms: ConfirmBox,
        on_finish: Callable[[], None] | None = None,
        should_stop: Callable[[], bool] | None = None,
    ) -> None:
        self._send = send
        self._confirms = confirms
        # Called before `run.finished` goes out: the session must accept the
        # next `input.text.append` by the time the client sees the event (a
        # client that fires the next task right away used to get `busy`).
        self._on_finish = on_finish
        # True when the connection closed or `stop.request` arrived: a yes
        # that raced the stop is still a No.
        self._should_stop = should_stop

    def start(self, *, task: str, provider: str, live: bool) -> None:
        self._send("run.started", {"task": task, "provider": provider, "live": live})

    def turn(self, turn: int) -> None:
        self._send("turn", {"turn": turn})

    def frame(self, turn: int, frame: Frame) -> None:
        self._send(
            "frame",
            {"turn": turn, "width": frame.width, "height": frame.height, "source": frame.source},
        )

    def command(self, turn: int, command: _core.Command, events: list[str]) -> None:
        self._send(
            "computer.commands",
            {"turn": turn, "verb": command.verb, "line": command.line, "events": events},
        )

    def rejected(self, turn: int, rejected: _core.Rejected) -> None:
        self._send(
            "rejected",
            {
                "turn": turn,
                "line": rejected.raw,
                "code": rejected.code,
                "message": rejected.message,
            },
        )

    def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool:
        request_id = self._confirms.open(
            {
                "turn": turn,
                "line": command.line,
                "code": verdict.code,
                "reason": verdict.reason,
                "timeout_s": int(CONFIRM_TIMEOUT_S),
            }
        )
        ok = self._confirms.wait(request_id)
        if self._should_stop is not None and self._should_stop():
            return False
        return ok

    def outcome(
        self, turn: int, command: _core.Command, verdict: str, ran: bool, note: str
    ) -> None:
        self._send(
            "outcome",
            {"turn": turn, "line": command.line, "verdict": verdict, "ran": ran, "note": note},
        )

    def finish(self, *, stop: str, turns: int, commands: int, rejected: int) -> None:
        if self._on_finish is not None:
            self._on_finish()
        self._send(
            "run.finished",
            {"stop": stop, "turns": turns, "commands": commands, "rejected": rejected},
        )


@dataclass
class ParkedSession:
    """A disconnected session's state, kept for `session.create {resume}`."""

    id: str
    app: str
    created: float
    last_seen: float
    provider_spec: str | None
    mode: str
    consent: bool
    # FM-3: a Demo session stays dry-run/guide and never live, also after resume.
    demo: bool
    # The accepted recipient set sent with `session.create.consent_recipients`
    # (None: none sent, legacy behaviour); see `opendive.consent`.
    consent_recipients: list[str] | None
    executor: str
    memory: str
    routines: dict[str, Routine]
    privacy_box: tuple[int, int, int, int] | None
    privacy_app: str | None
    privacy_blocked: bool
    frame: Frame | None


class SessionUnavailable(Exception):
    """Why `session.create {resume}` was refused: a protocol error code + message."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


class SessionRow(TypedDict):
    """One row of a `sessions` reply (the `sessions` data list's objects)."""

    id: str
    app: str
    mode: str
    provider: str | None
    connected: bool
    running: bool
    created: float
    last_seen: float


class SessionHub:
    """The sessions one server knows: attached to a connection, or parked.

    A session is parked when its connection closes (a run in flight is stopped
    first, never parked running) and can be resumed by id until ``ttl`` seconds
    pass. `session.list` → `sessions` shows both kinds.
    """

    def __init__(self, ttl: float = RESUME_TTL_S) -> None:
        self._ttl = ttl
        self._attached: dict[str, Session] = {}
        self._parked: dict[str, tuple[float, ParkedSession]] = {}
        self._lock = threading.Lock()

    def attach(self, session: Session) -> None:
        """Record a connection's session as attached (and no longer parked)."""
        with self._lock:
            self._attached[session.id] = session
            self._parked.pop(session.id, None)

    def resume(self, session_id: str) -> ParkedSession:
        """Claim a parked session for a new connection; raises SessionUnavailable."""
        with self._lock:
            self._expire()
            if session_id in self._attached:
                raise SessionUnavailable(
                    "session_active", f"session {session_id} is connected to another client"
                )
            entry = self._parked.pop(session_id, None)
            if entry is None:
                raise SessionUnavailable(
                    "unknown_session", f"no resumable session {session_id} (unknown or expired)"
                )
            return entry[1]

    def detach(self, session: Session) -> None:
        """Park a closing connection's session (only if no run is still going)."""
        with self._lock:
            if self._attached.get(session.id) is not session:
                return
            del self._attached[session.id]
            if session.running:
                # The stopped run did not unwind within the grace window: the
                # session is gone rather than parked in a running state.
                return
            self._parked[session.id] = (
                time.monotonic() + self._ttl,
                ParkedSession(
                    id=session.id,
                    app=session.app,
                    created=session.created_at,
                    last_seen=session.last_seen,
                    provider_spec=session.provider_spec,
                    mode=session.mode,
                    consent=session.consent,
                    demo=session.demo,
                    consent_recipients=session.consent_recipients,
                    executor=session.executor,
                    memory=session.memory,
                    routines=dict(session.routines),
                    privacy_box=session.privacy_box,
                    privacy_app=session.privacy_app,
                    privacy_blocked=session.privacy_blocked,
                    frame=session.capturer.latest(),
                ),
            )

    def snapshot(self) -> list[SessionRow]:
        """Rows for a `sessions` reply: the attached sessions first, then parked ones."""
        with self._lock:
            self._expire()
            connected: list[SessionRow] = [
                {
                    "id": session.id,
                    "app": session.app,
                    "mode": session.mode,
                    "provider": session.provider_spec,
                    "connected": True,
                    "running": session.running,
                    "created": session.created_at,
                    "last_seen": session.last_seen,
                }
                for session in self._attached.values()
            ]
            parked: list[SessionRow] = [
                {
                    "id": state.id,
                    "app": state.app,
                    "mode": state.mode,
                    "provider": state.provider_spec,
                    "connected": False,
                    "running": False,
                    "created": state.created,
                    "last_seen": state.last_seen,
                }
                for _expires, state in self._parked.values()
            ]
        connected.sort(key=lambda row: row["created"])
        parked.sort(key=lambda row: row["created"])
        return connected + parked

    def _expire(self, now: float | None = None) -> None:
        cutoff = time.monotonic() if now is None else now
        for key in [key for key, (expires, _state) in self._parked.items() if expires <= cutoff]:
            del self._parked[key]


@dataclass
class Session:
    """One WebSocket connection: client state, at most one run at a time."""

    ws: ServerConnection
    loop: asyncio.AbstractEventLoop
    provider_spec: str | None = None
    token: str | None = None
    allow_live: bool = False
    pointer_spec: str | None = None
    # The bounded-question decider (decide/registry); None = the offline heuristic.
    decider: Any = None
    # The decider spec string (e.g. `structured:openai:...`), for the consent gate.
    decider_spec: str | None = None
    id: str = field(default_factory=lambda: uuid.uuid4().hex[:12])
    mode: str = "dry-run"
    consent: bool = False
    # FM-3: the Demo model (or a server started in demo mode) is scripted and
    # never acts: dry-run/guide only, live refused.
    demo: bool = False
    # The accepted recipient set from `session.create.consent_recipients`
    # (None: no consent data sent, legacy behaviour); see `opendive.consent`.
    consent_recipients: list[str] | None = None
    running: bool = False
    # Who posts a live command's input: "brain" (the default: this machine) or
    # "client" (`computer.execute` → `command.result`).
    executor: str = "brain"
    # The user's memory (sent with memory.set): held for this session only,
    # never written here; it reaches only the planner prompt.
    memory: str = ""
    # Named routines supplied by this client only, never read from another session.
    routines: dict[str, Routine] = field(default_factory=dict)
    # Private mode: when set, a streamed frame with lit content outside this box
    # (x0, y0, x1, y1 in frame pixels) is dropped and the session stops taking runs.
    privacy_box: tuple[int, int, int, int] | None = None
    privacy_blocked: bool = False
    # Private mode: when set, accessibility reads cover only this app's windows
    # (a bundle identifier).
    privacy_app: str | None = None
    # `media.frame.meta` for the binary frame that follows: (width, height, ts).
    frame_meta: tuple[int, int, float] | None = None
    # The server's registry (attach / park / resume, `session.list`).
    hub: SessionHub | None = None
    # The client's name from session.create (`sessions` rows show it).
    app: str = ""
    # Wall-clock epoch seconds: when the session was created / last active.
    created_at: float = field(default_factory=time.time)
    last_seen: float = field(default_factory=time.time)
    # Set when the connection closes: a run's `should_stop` sees it.
    closed: bool = False
    # Set by `stop.request`: a run's `should_stop` sees it (cleared per run).
    stop_requested: bool = False
    # True once this connection completed a session.create (it is in the hub).
    attached: bool = False
    # Client accessibility tables (`ax.elements`), only accepted from a
    # session bound to a target app (`privacy_app`); empty until one arrives.
    elements: ElementStore = field(default_factory=ElementStore)
    # Capabilities advertised in `session.create` (`None`: none sent, ask every
    # client for `ax.query` with the short timeout and fall back to local AX).
    capabilities: set[str] | None = None

    def __post_init__(self) -> None:
        if is_demo_provider(self.provider_spec):
            self.demo = True
        self.capturer = LastFrameCapturer()
        self.confirms = ConfirmBox(self.send)
        self.reporter = WsReporter(
            self.send, self.confirms, on_finish=self._run_finished, should_stop=self._stopped
        )
        self.client_executor = ClientExecutor(self.send)
        self.ax_queries = AxQueries(self.send, timeout=AX_QUERY_TIMEOUT_S)
        self._task: asyncio.Task[None] | None = None

    def _run_finished(self) -> None:
        """The run is over: clear `busy` before the client hears `run.finished`."""
        self.running = False

    def _stopped(self) -> bool:
        """True once the connection closed or the client sent `stop.request`."""
        return self.closed or self.stop_requested

    # -- sending ---------------------------------------------------------

    async def asend(self, kind: str, data: dict[str, Any]) -> None:
        await self.ws.send(json.dumps(self._envelope(kind, data), ensure_ascii=False))

    def send(self, kind: str, data: dict[str, Any]) -> None:
        """Send from any thread."""
        text = json.dumps(self._envelope(kind, data), ensure_ascii=False)
        try:
            future = asyncio.run_coroutine_threadsafe(self.ws.send(text), self.loop)
        except RuntimeError:
            return
        with contextlib.suppress(Exception):  # the client went away mid-send
            future.result(timeout=10)

    @staticmethod
    def _envelope(kind: str, data: dict[str, Any]) -> dict[str, Any]:
        return {"v": PROTOCOL_VERSION, "type": kind, "data": data}

    # -- receiving -------------------------------------------------------

    async def run(self) -> None:
        try:
            async for raw in self.ws:
                try:
                    if isinstance(raw, bytes):
                        await self._on_binary(raw)
                    else:
                        await self._on_text(raw)
                except ConnectionClosed:
                    raise
                except Exception:
                    # One malformed message must never drop the connection.
                    with contextlib.suppress(ConnectionClosed):
                        await self.asend(
                            "error",
                            {
                                "code": "protocol_error",
                                "message": "the message could not be handled",
                            },
                        )
        except ConnectionClosed:
            pass
        finally:
            await self._on_closed()

    async def _on_closed(self) -> None:
        """The connection is gone: stop the run, wait for it, park the session.

        A run in flight is stopped (confirmations answer no, a waiting
        `computer.execute` resolves, `should_stop` is true) and given
        DISCONNECT_GRACE_S to unwind; the session is only parked once it is
        not running, so a `resume` can never pick up a live run.
        """
        self.closed = True
        self.confirms.cancel()
        self.ax_queries.cancel()
        self.client_executor.stop()
        task = self._task
        if task is not None and not task.done():
            try:
                await asyncio.wait_for(asyncio.shield(task), timeout=DISCONNECT_GRACE_S)
            except asyncio.CancelledError:
                pass
            except Exception:  # the run thread reported its own failure
                pass
        if self.hub is not None and self.attached:
            self.hub.detach(self)

    def _guarded(self, live: Live) -> Live:
        """Wrap a `Live` so `should_stop` also sees a closed connection and a
        `stop.request`, and the app-response mode it was built with is kept."""
        return Live(
            gate=live.gate,
            execute=live.execute,
            should_stop=lambda: self._stopped() or live.should_stop(),
            explain=live.explain,
            app_response=live.app_response,
            context=live.context,
            focus_guard=live.focus_guard,
        )

    async def _on_binary(self, raw: bytes) -> None:
        self.last_seen = time.time()
        if len(raw) <= HEADER.size:
            return
        kind, ts, _seq = HEADER.unpack_from(raw)
        if kind != FRAME_KIND:
            return
        jpeg = raw[HEADER.size :]
        if self.privacy_box is not None:
            # Private mode: a frame that shows anything lit outside the target's
            # box is dropped before any model can see it, and the session stops
            # taking runs (fail closed).
            if self.privacy_blocked:
                return
            try:
                frac = privacy.lit_outside(jpeg, self.privacy_box)
            except OSError:
                frac = 1.0  # an unreadable frame is never passed on
            if frac > privacy.MAX_LIT_OUTSIDE:
                self.privacy_blocked = True
                await self.asend(
                    "error",
                    {
                        "code": "privacy",
                        "message": (
                            "frame shows content outside the private area "
                            f"({frac:.1%} lit); session blocked"
                        ),
                    },
                )
                return
        elif self.privacy_app is not None:
            # Private mode without the target's window box (the app has no
            # on-screen window): no frame may show lit content at all — a lit
            # frame would be an unchecked screen capture (fail closed).
            if self.privacy_blocked:
                return
            try:
                lit = privacy.lit_outside(jpeg, (0, 0, 0, 0))
            except OSError:
                lit = 1.0
            if lit > privacy.MAX_LIT_OUTSIDE:
                self.privacy_blocked = True
                await self.asend(
                    "error",
                    {
                        "code": "privacy",
                        "message": (
                            "frame shows content but the private target has no verified "
                            f"window box ({lit:.1%} lit); session blocked"
                        ),
                    },
                )
                return
        width, height, meta_ts = self.frame_meta or (0, 0, 0.0)
        self.frame_meta = None
        captured_at = ts if ts > 0 else (meta_ts if meta_ts > 0 else time.time())
        self.capturer.set(
            Frame(
                jpeg=jpeg,
                width=width,
                height=height,
                captured_at=captured_at,
                source="client",
            )
        )

    def _decider_spec(self) -> str | None:
        """The decider spec string for the consent gate (from the CLI or the object)."""
        if self.decider_spec:
            return self.decider_spec
        name = getattr(self.decider, "name", None)
        return name if isinstance(name, str) else None

    def _consent_problem(self, accepted: list[str], provider: str) -> str | None:
        """Every recipient of this session (planner, decider, speech, pointer) must be accepted."""
        return consent.consent_problem(
            accepted,
            provider,
            decider=self._decider_spec(),
            pointer=self.pointer_spec,
            stt_url=os.environ.get("OPENDIVE_STT_URL", "").strip() or None,
        )

    def _consent_gate(
        self,
        claimed: bool,
        accepted: list[str] | None,
        data: dict[str, Any],
        *,
        fallback: str | None = None,
    ) -> dict[str, str] | None:
        """The error payload for a consent claim the accepted set does not cover.

        No check when no consent is claimed. A claimed consent on an
        ``--allow-live`` server needs a recipient set (`consent_recipients`);
        the legacy consent-only path is refused there (fail closed). The
        effective provider is the spec this `session.create` carries, else the
        session's, else the server's default from the config. Every recipient
        of the session (decider, pointer, speech-to-text too) must be covered.
        """
        if not claimed:
            return None
        if data.get("provider"):
            provider = str(data["provider"])
        else:
            spec = fallback if fallback is not None else self.provider_spec
            if spec:
                provider = spec
            else:
                try:
                    provider = load_config({}).provider
                except ConfigError as exc:
                    return {"code": "config", "message": str(exc)}
        if accepted is None:
            if self.allow_live and not self.demo:
                return {
                    "code": "live_refused",
                    "message": (
                        "live needs consent_recipients in session.create (the accepted "
                        "recipient list); the legacy consent-only path is refused on --allow-live"
                    ),
                }
            return None
        problem = self._consent_problem(accepted, provider)
        if problem is None:
            return None
        return {"code": "live_refused", "message": problem}

    async def _on_session_create(self, data: dict[str, Any]) -> None:
        """`session.create`: a fresh session, a state update, or (with `resume`) a parked one."""
        resume = data.get("resume")
        if resume is not None and (not isinstance(resume, str) or not resume):
            await self.asend(
                "error", {"code": "invalid_resume", "message": "resume must be a session id"}
            )
            return
        if resume is not None and self.attached:
            await self.asend(
                "error",
                {"code": "session_active", "message": "this connection already has a session"},
            )
            return
        privacy_box: tuple[int, int, int, int] | None = None
        if "privacy_box" in data:
            try:
                privacy_box = _parse_privacy_box(data.get("privacy_box"))
            except ValueError as exc:
                await self.asend("error", {"code": "invalid_privacy_box", "message": str(exc)})
                return
        privacy_app: str | None = None
        if "privacy_app" in data:
            try:
                privacy_app = _parse_privacy_app(data.get("privacy_app"))
            except ValueError as exc:
                await self.asend("error", {"code": "invalid_privacy_app", "message": str(exc)})
                return
        # Optional `session.create.capabilities` (names from the spec's
        # x-capabilities, e.g. ax.query / ax.elements): a list of strings.
        # Absent leaves None (ask with the short timeout); [] advertises none.
        capabilities: set[str] | None = None
        if "capabilities" in data:
            raw_capabilities = data.get("capabilities")
            if not isinstance(raw_capabilities, list) or not all(
                isinstance(c, str) for c in raw_capabilities
            ):
                await self.asend(
                    "error",
                    {
                        "code": "invalid_capabilities",
                        "message": "capabilities must be a list of strings",
                    },
                )
                return
            capabilities = set(raw_capabilities)
        executor = data.get("executor")
        if executor is not None and executor not in ("brain", "client"):
            await self.asend(
                "error",
                {"code": "invalid_executor", "message": "executor must be brain or client"},
            )
            return
        # `consent_recipients`: the accepted recipient set the app stored in
        # `opendive.consentRecipients` (see `opendive.consent`). Absent keeps
        # the legacy behaviour; present is validated strictly (fail closed).
        parsed_recipients: list[str] | None = None
        if "consent_recipients" in data:
            try:
                parsed_recipients = consent.parse_consent_recipients(data.get("consent_recipients"))
            except ValueError as exc:
                await self.asend(
                    "error", {"code": "invalid_consent_recipients", "message": str(exc)}
                )
                return

        requested_provider: str | None = None
        raw_provider = data.get("provider")
        if raw_provider:
            # A client-chosen provider spec is validated before it is stored:
            # an unknown vendor or a `fake:<path>` file read is refused.
            try:
                requested_provider = validate_spec(raw_provider, allow_fake_path=False)
            except ValueError as exc:
                await self.asend("error", {"code": "invalid_provider", "message": str(exc)})
                return
        if requested_provider is not None and is_demo_provider(requested_provider):
            self.demo = True

        resumed = False
        if resume is not None:
            if self.hub is None:
                await self.asend(
                    "error", {"code": "unknown_session", "message": "sessions are not kept"}
                )
                return
            try:
                state = self.hub.resume(resume)
            except SessionUnavailable as exc:
                await self.asend("error", {"code": exc.code, "message": exc.message})
                return
            # Consent gate on the resumed session: a consent claim whose
            # accepted set does not cover this provider is refused before the
            # parked session is adopted (fail closed).
            claimed = data.get("consent") is True or ("consent" not in data and state.consent)
            accepted = (
                parsed_recipients if "consent_recipients" in data else state.consent_recipients
            )
            error = self._consent_gate(claimed, accepted, data, fallback=state.provider_spec)
            if error is not None:
                await self.asend("error", error)
                return
            self._restore(state)
            resumed = True

        # Apply what this session.create carries. On a resume an absent field
        # keeps the resumed session's value; a fresh session starts at the
        # defaults (dry-run, no consent, brain executor).
        if not resumed:
            claimed = data.get("consent") is True or ("consent" not in data and self.consent)
            accepted = (
                parsed_recipients if "consent_recipients" in data else self.consent_recipients
            )
            error = self._consent_gate(claimed, accepted, data)
            if error is not None:
                await self.asend("error", error)
                return
            # A Demo session only ever plans (dry-run) or points (guide),
            # even when the client asks for background/drive.
            self.mode = _demo_mode(str(data.get("mode") or "dry-run"), self.demo)
            # Only a JSON boolean grants consent: "false" or 1 is not a yes.
            self.consent = claimed
        else:
            if data.get("mode") is not None:
                self.mode = _demo_mode(str(data["mode"]), self.demo)
            if "consent" in data:
                self.consent = data.get("consent") is True
        if requested_provider is not None:
            self.provider_spec = requested_provider
        # Enforce the demo lock once more: a provider sent on a resume (or a
        # restored demo session) must not slip into a live mode.
        self.mode = _demo_mode(self.mode, self.demo)
        if "consent_recipients" in data:
            self.consent_recipients = parsed_recipients
        if executor is not None:
            self.executor = str(executor)
        if "privacy_box" in data:
            if privacy_box != self.privacy_box:
                # A frame held from before the box was known (or under an
                # earlier box) was never checked against the new private
                # area: drop it, the next run needs a fresh checked frame.
                self.capturer.clear()
            self.privacy_box = privacy_box
        if "privacy_app" in data:
            if privacy_app != self.privacy_app:
                self.capturer.clear()
            self.privacy_app = privacy_app
        if data.get("app"):
            self.app = str(data["app"])
        # Capabilities belong to this connection: absent on create/resume means
        # nothing was advertised, so `ax.query` is sent with a short timeout.
        self.capabilities = capabilities

        if not self.attached:
            self.attached = True
            if self.hub is not None:
                self.hub.attach(self)

        reply: dict[str, Any] = {
            "session": self.id,
            "protocol": PROTOCOL_VERSION,
            "mode": self.mode,
        }
        if resumed:
            reply["resumed"] = True
        await self.asend("session.created", reply)

    def _restore(self, state: ParkedSession) -> None:
        """Adopt a parked session's state (its id, config, memory, frame)."""
        self.id = state.id
        self.app = state.app
        self.created_at = state.created
        self.last_seen = state.last_seen
        self.provider_spec = state.provider_spec
        self.demo = self.demo or state.demo or is_demo_provider(state.provider_spec)
        self.mode = _demo_mode(state.mode, self.demo)
        self.consent = state.consent
        self.consent_recipients = state.consent_recipients
        self.executor = state.executor
        self.memory = state.memory
        self.routines = dict(state.routines)
        self.privacy_box = state.privacy_box
        self.privacy_app = state.privacy_app
        self.privacy_blocked = state.privacy_blocked
        if state.frame is not None:
            self.capturer.set(state.frame)

    async def _on_text(self, raw: str) -> None:
        self.last_seen = time.time()
        try:
            message = json.loads(raw)
        except json.JSONDecodeError:
            await self.asend("error", {"code": "bad_json", "message": "not a JSON envelope"})
            return
        if not isinstance(message, dict):
            await self.asend(
                "error",
                {"code": "protocol_error", "message": "the envelope must be a JSON object"},
            )
            return
        raw_data = message.get("data")
        if raw_data is None:
            data: dict[str, Any] = {}
        elif isinstance(raw_data, dict):
            data = raw_data
        else:
            await self.asend(
                "error",
                {"code": "protocol_error", "message": "the envelope data must be a JSON object"},
            )
            return
        kind = message.get("type")
        if not isinstance(kind, str) or not kind:
            await self.asend(
                "error",
                {"code": "protocol_error", "message": "the envelope type must be a string"},
            )
            return
        if kind == "session.create":
            await self._on_session_create(data)
        elif kind == "session.list":
            if not self.attached:
                await self.asend(
                    "error",
                    {
                        "code": "no_session",
                        "message": "session.list needs an attached session (send session.create first)",
                    },
                )
                return
            rows = self.hub.snapshot() if self.hub is not None else []
            await self.asend("sessions", {"sessions": rows})
        elif kind == "history.list":
            if not self.attached:
                await self.asend(
                    "error",
                    {
                        "code": "no_session",
                        "message": "history.list needs an attached session (send session.create first)",
                    },
                )
                return
            try:
                runs_dir = load_config({}).runs_dir
            except ConfigError as exc:
                await self.asend("error", {"code": "config", "message": str(exc)})
                return
            raw_limit = data.get("limit", 20)
            limit = (
                raw_limit if isinstance(raw_limit, int) and not isinstance(raw_limit, bool) else 20
            )
            limit = max(1, min(100, limit))
            await self.asend("history", {"runs": list_runs(runs_dir, limit)})
        elif kind == "media.frame.meta":
            try:
                self.frame_meta = _parse_frame_meta(data)
            except ValueError as exc:
                await self.asend("error", {"code": "invalid_frame_meta", "message": str(exc)})
        elif kind == "memory.set":
            try:
                self.memory = validate_memory(data.get("text"))
            except ValueError as exc:
                await self.asend("error", {"code": "invalid_memory", "message": str(exc)})
                return
        elif kind == "routines.set":
            try:
                self.routines = catalog(data)
            except ValueError as exc:
                await self.asend("error", {"code": "invalid_routines", "message": str(exc)})
                return
        elif kind == "input.text.append":
            text = str(data.get("text", "")).strip()
            if not self.attached:
                await self.asend(
                    "error",
                    {
                        "code": "no_session",
                        "message": "input.text.append needs an attached session (send session.create first)",
                    },
                )
            elif not text:
                await self.asend("error", {"code": "empty_task", "message": "no text"})
            elif self.privacy_blocked:
                await self.asend(
                    "error",
                    {
                        "code": "privacy_blocked",
                        "message": "a frame showed content outside the private area",
                    },
                )
            elif self.running:
                await self.asend("error", {"code": "busy", "message": "a run is in progress"})
            else:
                self._start_run(text)
        elif kind == "confirm.reply":
            answered = self.confirms.answer(_int_field(data, "id"), data.get("answer") is True)
            if not answered:
                await self.asend("error", {"code": "unknown_confirm", "message": "no such confirm"})
        elif kind == "client.state":
            self.mode = _demo_mode(str(data.get("mode") or self.mode), self.demo)
        elif kind == "command.result":
            verdict = self.client_executor.answer(
                _int_field(data, "id"),
                data.get("ran") is True,
                str(data.get("note", "")),
            )
            if verdict is Answer.UNKNOWN:
                await self.asend(
                    "error", {"code": "unknown_execution", "message": "no such computer.execute"}
                )
        elif kind == "ax.elements":
            await self._on_ax_elements(data)
        elif kind == "ax.result":
            if not self.ax_queries.answer(data.get("query_id"), data):
                await self.asend(
                    "error", {"code": "unknown_ax_query", "message": "no such ax.query"}
                )
        elif kind == "stop.request":
            # Stop reaches the brain-side executor too: a run waiting in
            # `should_stop` (a `wait`, a slow command) sees this at once, and
            # a pending confirmation answers No immediately (no 180 s stall).
            self.stop_requested = True
            self.client_executor.stop()
            self.confirms.cancel_pending()
        elif kind == "ping":
            await self.asend("pong", {})
        else:
            await self.asend("error", {"code": "unknown_event", "message": str(kind)})

    async def _on_ax_elements(self, data: dict[str, Any]) -> None:
        """`ax.elements`: the client's numbered table for the target app.

        Refused unless the session is bound to a target app (`privacy_app`):
        the table holds the target app's elements and nothing else.
        """
        if not (self.privacy_app or "").strip():
            await self.asend(
                "error",
                {
                    "code": "ax_elements_refused",
                    "message": "element tables need a session bound to a target app (privacy_app)",
                },
            )
            return
        try:
            self.elements.receive(data)
        except ValueError as exc:
            await self.asend("error", {"code": "invalid_ax_elements", "message": str(exc)})

    def _refresh_elements(self) -> None:
        """Ask the client for its element table (`ax.query`) before a run.

        Only a session bound to a target app (`privacy_app`) uses client
        tables. A table already pushed for the current frame needs no query.
        A client that advertised capabilities without `ax.query` is not asked
        (the pushed table or the local reader is used); a client that sent no
        capabilities is asked, and no reply within AX_QUERY_TIMEOUT_S leaves
        the local accessibility reader in charge.
        """
        if not (self.privacy_app or "").strip():
            return
        if self.capabilities is not None and "ax.query" not in self.capabilities:
            return
        frame = self.capturer.latest()
        size = (frame.width, frame.height) if frame is not None else None
        if size is not None and self.elements.for_frame(*size) is not None:
            return
        reply = self.ax_queries.query(app=self.privacy_app)
        if reply is None:
            return
        table = table_from_result(reply, frame=size)
        if table is not None:
            self.elements.put(table)

    # -- runs ------------------------------------------------------------

    def _start_run(self, text: str) -> None:
        self.running = True
        self.stop_requested = False
        self.client_executor.reset()
        routine = match_name(self.routines, text)

        async def runner() -> None:
            try:
                await asyncio.to_thread(self._run_blocking, text, routine)
            finally:
                self.running = False

        self._task = asyncio.create_task(runner())

    def _run_blocking(self, text: str, routine: Routine | None = None) -> None:
        # FM-3: a Demo session is scripted `fake:script` and never live — the
        # mode is re-checked here so no path (client.state, resume) can lift it,
        # and the provider stays the scripted Demo even if the client sent
        # another name.
        mode = _demo_mode(self.mode, self.demo)
        provider_spec = "fake:script" if self.demo else self.provider_spec
        try:
            config = load_config({"provider": provider_spec, "pointer": self.pointer_spec})
            provider = get_provider(config.provider, timeout_s=config.timeout_s, config=config)
        except (ConfigError, ProviderError, ValueError) as exc:
            self.send("error", {"code": "provider", "message": str(exc)})
            return

        pointer = None
        if self.privacy_box is not None and config.pointer:
            # The pointer lane sends frames to dexter-server: only in a private
            # session (the client captured one target app's windows).
            from ..point import PointerError, get_pointer

            try:
                pointer = get_pointer(config.pointer, config)
            except PointerError as exc:
                self.send("error", {"code": "pointer", "message": str(exc)})
                return

        live = None
        kill = None
        stack = ExitStack()
        captured = False
        try:
            capturer: Capturer = self.capturer
            private = self.privacy_box is not None or self.privacy_app is not None
            if private and mode in LIVE_MODES and self.privacy_box is None:
                # Private mode acts only inside the target app's on-screen
                # window, which the client reports as `privacy_box`. Without
                # it there is no frame leak gate at all: refuse to act, never
                # fall back to the whole screen.
                self.send(
                    "error",
                    {
                        "code": "privacy_no_window",
                        "message": (
                            "private session has no verified target window "
                            "(privacy_box); refusing to act — the target app must "
                            "have an on-screen window"
                        ),
                    },
                )
                return
            if not private and screen_recording_trusted() and not self.capturer.has_frame():
                # The client streams its own (change-gated) frames; the brain
                # only grabs its own screen when the client sent none — never
                # in a private session (that would send the whole screen).
                capturer = ScreenCapturer(
                    max_edge=config.max_edge, jpeg_quality=config.jpeg_quality
                )
                captured = True
            if private and not self.capturer.has_frame():
                # A private session without a client frame has nothing safe to
                # look at: refuse the run instead of capturing the screen.
                self.send(
                    "error",
                    {
                        "code": "privacy_no_frame",
                        "message": "private session needs a client frame: refusing to capture the full screen",
                    },
                )
                return
            if mode in LIVE_MODES:
                if self.demo or not self.allow_live or not self.consent:
                    self.send(
                        "error",
                        {
                            "code": "live_refused",
                            "message": "live needs --allow-live on the server and consent in session.create",
                        },
                    )
                    return
                # Accepted recipient set: required on an --allow-live server,
                # and it must cover every recipient of the run (the planner
                # provider/model plus decider, pointer and speech-to-text).
                if self.consent_recipients is None:
                    self.send(
                        "error",
                        {
                            "code": "live_refused",
                            "message": (
                                "live needs consent_recipients in session.create (the "
                                "accepted recipient list); the legacy consent-only path is refused"
                            ),
                        },
                    )
                    return
                problem = consent.consent_problem(
                    self.consent_recipients,
                    config.provider,
                    decider=self._decider_spec(),
                    pointer=config.pointer or self.pointer_spec,
                    stt_url=os.environ.get("OPENDIVE_STT_URL", "").strip() or None,
                )
                if problem is not None:
                    self.send("error", {"code": "live_refused", "message": problem})
                    return
                if self.executor == "client":
                    # The client posts the input (`computer.execute` →
                    # `command.result`): this brain never posts it itself.
                    prepared_client = make_client_live(
                        self.client_executor,
                        privacy_app=self.privacy_app,
                        privacy_box=self.privacy_box,
                    )
                    if isinstance(prepared_client, str):
                        self.send("error", {"code": "live_refused", "message": prepared_client})
                        return
                    live = prepared_client
                else:
                    prepared = make_live(
                        mode,
                        self.decider,
                        privacy_app=self.privacy_app,
                        privacy_box=self.privacy_box,
                    )
                    if isinstance(prepared, str):
                        self.send("error", {"code": "live_refused", "message": prepared})
                        return
                    live, kill = prepared
                    try:
                        stack.enter_context(acting(config.data_dir))
                    except ActingLocked as exc:
                        self.send("error", {"code": "live_refused", "message": str(exc)})
                        kill.stop()
                        return
                live = self._guarded(live)
            self._refresh_elements()
            telemetry_path = new_run_path(config.runs_dir)
            telemetry = Telemetry(telemetry_path, run=telemetry_path.stem, task=text)
            try:
                asyncio.run(
                    run_task(
                        text,
                        provider=provider,
                        max_turns=config.max_turns,
                        max_tokens=config.max_tokens,
                        reporter=self.reporter,
                        telemetry=telemetry,
                        capturer=capturer,
                        live=live,
                        mode=mode,
                        routine=routine,
                        memory=self.memory,
                        notes=app_notes.load(),
                        pointer=pointer,
                        elements=True,  # the app path: the model acts by element (#N)
                        privacy_app=self.privacy_app,
                        elements_store=self.elements,
                        decider=self.decider,
                    )
                )
            except ProviderError as exc:
                self.send("error", {"code": "provider", "message": str(exc)})
        finally:
            stack.close()
            if kill is not None:
                kill.stop()
            if captured:
                capturer.close()


def _handler(
    ws: ServerConnection,
    *,
    provider: str | None,
    token: str | None,
    allow_live: bool,
    demo: bool = False,
    pointer: str | None = None,
    hub: SessionHub | None = None,
    decider: Any = None,
    decider_spec: str | None = None,
) -> Session | None:
    request = ws.request
    if request is None:
        return None
    # A browser page always sends Origin on a WebSocket handshake: a local
    # `opendive serve` has no business accepting one (DNS-rebinding / a web
    # page dialling ws://127.0.0.1). Native clients send no Origin.
    headers = getattr(request, "headers", None)
    if headers is not None and headers.get("Origin") is not None:
        return None
    path = urlsplit(request.path)
    if path.path != SESSION_PATH:
        return None
    if token is not None:
        supplied = parse_qs(path.query, keep_blank_values=True).get("token", [""])[0]
        if not hmac.compare_digest(
            supplied.encode("utf-8", "surrogateescape"), token.encode("utf-8")
        ):
            return None
    # FM-3: `demo` marks `fake:script` as the Demo model (the CLI resolves
    # `--provider demo` to it); a `demo` provider is recognised on its own.
    demo_session = demo or is_demo_provider(provider)
    return Session(
        ws,
        asyncio.get_running_loop(),
        provider_spec=provider,
        token=token,
        allow_live=allow_live and not demo_session,
        demo=demo_session,
        pointer_spec=pointer,
        decider=decider,
        decider_spec=decider_spec,
        hub=hub,
    )


async def start_server(
    *,
    host: str = "127.0.0.1",
    port: int = DEFAULT_PORT,
    provider: str | None = None,
    token: str | None = None,
    allow_live: bool = False,
    demo: bool = False,
    pointer: str | None = None,
    tls: ssl.SSLContext | None = None,
    resume_ttl: float = RESUME_TTL_S,
    decider: Any = None,
    decider_spec: str | None = None,
) -> Server:
    """Start the protocol v1 brain server and return the websockets Server.

    `resume_ttl` is how long a disconnected session stays parked for
    `session.create {resume}` (seconds; 0 disables parking). `demo` marks
    the server's `fake:script` provider as the Demo model: every session is
    locked to dry-run/guide and `allow_live` is refused (FM-3).

    An `allow_live` server always has a token: one is generated when none is
    given and kept on the returned server as `server.token` (the CLI prints
    it in the `?token=` URL so the app can connect).
    """
    demo = demo or is_demo_provider(provider)
    if demo:
        allow_live = False
    if allow_live and not token:
        token = secrets.token_urlsafe(32)
    hub = SessionHub(ttl=resume_ttl)

    async def accept(ws: ServerConnection) -> None:
        session = _handler(
            ws,
            provider=provider,
            token=token,
            allow_live=allow_live,
            demo=demo,
            pointer=pointer,
            hub=hub,
            decider=decider,
            decider_spec=decider_spec,
        )
        if session is None:
            await ws.close(1008, "wrong path, token or origin")
            return
        await session.run()

    server = await ws_serve(accept, host, port, ssl=tls)
    # The generated/configured token rides on the returned server so callers
    # and tests can read `server.token` (the CLI prints it in the URL).
    cast(Any, server).token = token
    return server


def tls_context(certfile: str, keyfile: str) -> ssl.SSLContext:
    """Server-side TLS: `opendive serve --tls-cert cert.pem --tls-key key.pem` → wss://."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(certfile=certfile, keyfile=keyfile)
    return context


def port_of(server: Server) -> int:
    """The bound port (useful when the server was started with port 0)."""
    for sock in server.sockets or ():
        name = sock.getsockname()
        if isinstance(name, tuple) and len(name) >= 2:
            return int(name[1])
    return 0


def _watch_parent(loop: asyncio.AbstractEventLoop, server: Server) -> None:
    """Stop when the app that started us goes away (we are reparented to launchd)."""
    parent = os.getppid()
    while True:
        time.sleep(1.0)
        if os.getppid() != parent:
            loop.call_soon_threadsafe(server.close)
            return


def server_url(host: str, port: int, *, tls: bool = False, token: str | None = None) -> str:
    """The printed session URL; carries `?token=` when the server has a token."""
    scheme = "wss" if tls else "ws"
    url = f"{scheme}://{host}:{port}{SESSION_PATH}"
    if token:
        url += f"?token={token}"
    return url


def serve_forever(**kwargs: Any) -> asyncio.AbstractEventLoop:
    """Blocking helper for the CLI: start the server and run the loop forever."""
    loop = asyncio.new_event_loop()
    server = loop.run_until_complete(start_server(**kwargs))
    token = getattr(server, "token", None) or kwargs.get("token")
    print(
        "opendive serve: "
        + server_url(
            str(kwargs.get("host", "127.0.0.1")),
            port_of(server),
            tls=kwargs.get("tls") is not None,
            token=token,
        ),
        flush=True,
    )
    threading.Thread(target=_watch_parent, args=(loop, server), daemon=True).start()
    try:
        loop.run_until_complete(server.serve_forever())
    except KeyboardInterrupt:
        pass
    finally:
        server.close()
        loop.close()
    return loop


__all__ = [
    "AX_QUERY_TIMEOUT_S",
    "DISCONNECT_GRACE_S",
    "PROTOCOL_VERSION",
    "RESUME_TTL_S",
    "SESSION_PATH",
    "AxQueries",
    "ConfirmBox",
    "LastFrameCapturer",
    "ParkedSession",
    "Session",
    "SessionHub",
    "SessionUnavailable",
    "WsReporter",
    "port_of",
    "serve_forever",
    "server_url",
    "start_server",
]
