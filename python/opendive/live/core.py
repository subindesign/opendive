"""Live session core: the vendor-agnostic tool loop over a streaming model.

A live model streams `TextDelta` and `ToolCall` events; every call is
dispatched to one of the live tools (`act`, `say`, `find`, `check`, `task`,
`draw`, `frame`, `crop`, `hold`, `resume` — see `LIVE_TOOL_SPECS`) and
the tool's string result is sent back to the model. `act` goes through the
same Rust grammar and safety gate as the planner loop; dry-run stays the
default and posts nothing.
"""

from __future__ import annotations

import asyncio
import contextlib
import hashlib
import inspect
import io
import math
import re
import time
from collections.abc import AsyncIterator, Awaitable, Callable, Iterable
from dataclasses import dataclass
from typing import TYPE_CHECKING, Any, Protocol
from urllib.parse import urlsplit

from .. import _core, ax
from ..audio.utterance import is_stop
from ..audit import audit
from ..decide.base import Decider
from ..decide.heuristic import HeuristicDecider
from ..safety.gate import call_gate
from ..safety.gate import check as gate_check

if TYPE_CHECKING:
    from ..capture import Frame

FrameSize = tuple[int, int]
Gate = Callable[..., _core.Verdict]
Confirm = Callable[[_core.Command, _core.Verdict], bool]
Execute = Callable[[_core.Command], bool]
Runner = Callable[[str], Awaitable[str]]
Elements = Callable[[], list[ax.Element]]
#: UI events for the app, in the same vocabulary the overlay already handles
#: for a task run: transcript, command, rejected, outcome, say.
Ui = Callable[[str, dict[str, Any]], None]


@dataclass(frozen=True)
class TextDelta:
    """A chunk of model text to show the user."""

    text: str


@dataclass(frozen=True)
class InputTranscript:
    """What the live model heard the user say (input transcription)."""

    text: str


@dataclass(frozen=True)
class ToolCall:
    """One tool invocation requested by the live model."""

    id: str
    name: str
    arguments: dict[str, Any]


@dataclass(frozen=True)
class Interrupted:
    """The user started talking over the model (barge-in): cancel in-flight tools."""


@dataclass(frozen=True)
class ToolCallCancelled:
    """The server cancelled tool calls by id (`toolCallCancellation`)."""

    ids: tuple[str, ...]


LiveEvent = TextDelta | InputTranscript | Interrupted | ToolCallCancelled | ToolCall

#: Verbs that change the screen: repeating one of these after it changed nothing
#: is a live loop (the model re-opening the same URL, clicking the same spot).
_MUTATING_VERBS = frozenset(
    {"click", "double", "drag", "press", "type", "scroll", "open", "hold", "release", "point"}
)

#: Grammar verbs a model sometimes writes inside a `type` text after a
#: connective (`type "x" then press return`), instead of a separate act call.
_TYPE_COMMAND_WORDS = (
    "press",
    "click",
    "double",
    "scroll",
    "open",
    "move",
    "drag",
    "wait",
    "type",
    "hold",
    "release",
    "hit",
    "tap",
    "key",
)
_TYPE_COMMAND = "|".join(_TYPE_COMMAND_WORDS)
#: `... then press return`, `..., click 10 20`, `...; press enter`
_EMBEDDED_COMMAND_RE = re.compile(
    rf"(?i)(?:\bthen\s+|[,;]\s*)(?:{_TYPE_COMMAND})\b(?:\s+[a-z0-9+]+)?"
)
#: `... and press enter`: `and` needs a following argument, so literal text
#: like "press and hold" is not mistaken for an embedded command.
_EMBEDDED_AND_RE = re.compile(rf"""(?i)\band\s+(?:{_TYPE_COMMAND})\b\s+[a-z0-9"'@#+-][^\s]*""")
#: A quoted phrase followed by a command word: `"x" then press return`.
_QUOTED_COMMAND_RE = re.compile(
    rf"""(?i)^\s*["'][^"']*["']\s+(?P<command>(?:(?:then|and)\s+)?(?:{_TYPE_COMMAND})\b(?:\s+[a-z0-9+]+)?)"""
)

#: The ink shapes the app's Ink parser accepts, plus `clear` which the overlay
#: handles before parsing. The order is the parser's own.
INK_SHAPES: tuple[str, ...] = (
    "box",
    "highlight",
    "circle",
    "ellipse",
    "line",
    "arrow",
    "stroke",
    "step",
    "label",
    "card",
    "text",
    "pen",
    "marker",
    "erase",
    "answer",
)
#: Aliases the Ink parser accepts (`rect`, `oval`, `polyline`, ...).
_INK_ALIASES = {
    "rect": "box",
    "rectangle": "box",
    "oval": "ellipse",
    "polyline": "stroke",
    "highlighter": "marker",
    "badge": "step",
    "eraser": "erase",
    "callout": "card",
}
_MAX_DRAW_LINES = 24
_MAX_DRAW_LINE_CHARS = 400

#: The live tools every adapter declares (name, description, JSON-schema
#: parameters). `GeminiLive` upper-cases the schema types for BidiGenerateContent;
#: the OpenAI-shaped adapters use them as they are. The order is stable.
LIVE_TOOL_SPECS: list[dict[str, Any]] = [
    {
        "name": "act",
        "description": "Run one OpenDive command line through the grammar and safety gate.",
        "parameters": {
            "type": "object",
            "properties": {
                "command": {"type": "string", "description": "The command line to run."}
            },
            "required": ["command"],
        },
    },
    {
        "name": "say",
        "description": "Show a short line of text to the user.",
        "parameters": {
            "type": "object",
            "properties": {"text": {"type": "string", "description": "What to say."}},
            "required": ["text"],
        },
    },
    {
        "name": "find",
        "description": "Find a control on screen by title or role.",
        "parameters": {
            "type": "object",
            "properties": {"target": {"type": "string", "description": "What to look for."}},
            "required": ["target"],
        },
    },
    {
        "name": "check",
        "description": "Ask the decider a question about the current screen.",
        "parameters": {
            "type": "object",
            "properties": {"question": {"type": "string", "description": "The question to ask."}},
            "required": ["question"],
        },
    },
    {
        "name": "task",
        "description": "Hand a larger goal off to the planner.",
        "parameters": {
            "type": "object",
            "properties": {"text": {"type": "string", "description": "The task to hand off."}},
            "required": ["text"],
        },
    },
    {
        "name": "draw",
        "description": (
            "Draw on the screen overlay (never input): mark a control, number steps, or "
            "annotate a reply. Give a shape with frame-pixel coordinates, or ink lines in "
            "`lines`."
        ),
        "parameters": {
            "type": "object",
            "properties": {
                "shape": {
                    "type": "string",
                    "enum": [*INK_SHAPES, "clear"],
                    "description": "The ink shape to draw.",
                },
                "x": {"type": "integer", "description": "Anchor X in frame pixels."},
                "y": {"type": "integer", "description": "Anchor Y in frame pixels."},
                "x2": {"type": "integer", "description": "End X for line/arrow."},
                "y2": {"type": "integer", "description": "End Y for line/arrow."},
                "w": {"type": "integer", "description": "Width for box/highlight/ellipse/erase."},
                "h": {"type": "integer", "description": "Height for box/highlight/ellipse/erase."},
                "r": {"type": "integer", "description": "Radius for circle (default 24)."},
                "k": {"type": "integer", "description": "Step number for step."},
                "label": {
                    "type": "string",
                    "description": "Short label, or the text for label/card/text/answer.",
                },
                "points": {
                    "type": "string",
                    "description": "stroke: 'x1 y1 x2 y2 ...' in frame pixels.",
                },
                "moves": {
                    "type": "string",
                    "description": "pen/marker: relative 'dx dy ...' moves from x y.",
                },
                "id": {"type": "string", "description": "erase: id of a drawing to remove."},
                "color": {"type": "string", "description": "Named colour or #RRGGBB."},
                "width": {"type": "number", "description": "Stroke width in pixels."},
                "lines": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "One or more ink draw lines, e.g. 'box 10 20 100 40 \"Send\"'.",
                },
            },
        },
    },
    {
        "name": "frame",
        "description": (
            "Control screen frames: op=crop zooms into a region of the latest frame (x y w "
            "h), op=hold pauses frames (reason), op=resume lets frames flow again."
        ),
        "parameters": {
            "type": "object",
            "properties": {
                "op": {
                    "type": "string",
                    "enum": ["crop", "hold", "resume"],
                    "description": "What to do with the frame stream.",
                },
                "x": {"type": "integer", "description": "Crop region left in frame pixels."},
                "y": {"type": "integer", "description": "Crop region top in frame pixels."},
                "w": {"type": "integer", "description": "Crop region width in frame pixels."},
                "h": {"type": "integer", "description": "Crop region height in frame pixels."},
                "reason": {"type": "string", "description": "Why frames are held."},
            },
            "required": ["op"],
        },
    },
    {
        "name": "crop",
        "description": (
            "Zoom into a region of the latest screen frame: x y w h in frame pixels "
            "(shorthand for frame op=crop)."
        ),
        "parameters": {
            "type": "object",
            "properties": {
                "x": {"type": "integer", "description": "Crop region left in frame pixels."},
                "y": {"type": "integer", "description": "Crop region top in frame pixels."},
                "w": {"type": "integer", "description": "Crop region width in frame pixels."},
                "h": {"type": "integer", "description": "Crop region height in frame pixels."},
            },
            "required": ["x", "y", "w", "h"],
        },
    },
    {
        "name": "hold",
        "description": "Pause screen frames while a menu or animation would blur (frame op=hold).",
        "parameters": {
            "type": "object",
            "properties": {
                "reason": {"type": "string", "description": "Why frames are held."},
            },
        },
    },
    {
        "name": "resume",
        "description": "Let screen frames flow again after a hold (frame op=resume).",
        "parameters": {"type": "object", "properties": {}},
    },
]

#: Result prefixes that mean a tool did not do what was asked.
_ERROR_PREFIXES = (
    "rejected",
    "denied",
    "not run",
    "not found",
    "no executor",
    "stopped mid-command",
    "check is not configured",
    "task hand-off is not configured",
    "the typed text could not be read back",
    "unknown tool",
    "error:",
    "stopped:",
    "open failed",
)

#: Tool result after the user talked over the model (barge-in).
BARGED_IN = "stopped: the user started talking over you"
#: Tool result after the user said a whole-utterance stop word.
HEARD_STOP = "stopped: the user said stop; nothing runs until they ask again"


def result_payload(result: str) -> dict[str, object]:
    """The structured tool result a live model receives.

    `{"ok": True, "result": ...}` / `{"ok": False, "error": ...}`, plus
    `"dry_run": True` when nothing was posted (`act` in dry-run).
    """
    for prefix in _ERROR_PREFIXES:
        if result.startswith(prefix):
            return {"ok": False, "error": result}
    if result.startswith("dry run:"):
        return {"ok": True, "dry_run": True, "result": result}
    return {"ok": True, "result": result}


class LiveModel(Protocol):
    """A live model session: streams events, accepts tool results."""

    name: str

    def events(self) -> AsyncIterator[LiveEvent]:
        """Yield events as they arrive."""
        ...

    async def send_tool_result(self, call_id: str, result: str) -> None:
        """Return one tool result to the model."""
        ...


class Grounder(Protocol):
    """Vision fallback: ask a model that can see the frame where a control is."""

    async def locate(
        self, description: str, jpeg: bytes, frame_size: FrameSize
    ) -> tuple[int, int] | None: ...


def _text(arguments: dict[str, Any], key: str) -> str:
    value = arguments.get(key)
    if not isinstance(value, str):
        raise ValueError(f"missing string argument {key!r}")
    return value


def _embedded_type_command(text: str) -> str | None:
    """The extra command inside a `type` text (`then press return`), or None."""
    for pattern in (_EMBEDDED_COMMAND_RE, _EMBEDDED_AND_RE):
        match = pattern.search(text)
        if match is not None:
            return match.group(0).strip()
    quoted = _QUOTED_COMMAND_RE.search(text)
    if quoted is not None:
        return quoted.group("command").strip()
    return None


def _normalise_open_host(host: str) -> str | None:
    """`host` lowercased with a trailing root dot and a leading `www.` removed."""
    host = host.lower().rstrip(".")
    if host.startswith("www."):
        host = host[len("www.") :]
    return host or None


def _is_host_label(label: str) -> bool:
    """One DNS label: non-empty, alphanumeric (any script) with inner hyphens."""
    return (
        bool(label)
        and not label.startswith("-")
        and not label.endswith("-")
        and all(ch.isalnum() or ch == "-" for ch in label)
    )


def _bare_open_host(text: str) -> str | None:
    """The hostname of a scheme-less host-shaped target, or None.

    `youtube.com`, `www.youtube.com/watch?v=x`, `example.co.uk:8443/path` are
    host-shaped: no whitespace, at least one dot, a TLD-like final label and
    an optional port/path/query. App names (`Spotify`, `Google Chrome`),
    paths (`/Applications/...`, `~/Desktop`, `./x`) and explicit non-`://`
    schemes (`mailto:`, `file:`, `tel:`, ...) are not.
    """
    if not text or not text.isprintable() or any(ch.isspace() for ch in text):
        return None
    if text.startswith(("/", "~", ".")):
        return None
    before_path = text.split("/", 1)[0].split("?", 1)[0].split("#", 1)[0]
    if ":" in before_path and "." not in before_path.partition(":")[0]:
        return None  # an explicit scheme (`mailto:`, `file:`, `javascript:`...)
    try:
        parsed = urlsplit("//" + text)
        _ = parsed.port  # a non-numeric port raises ValueError
    except ValueError:
        return None
    if parsed.username is not None or parsed.password is not None or not parsed.hostname:
        return None
    labels = parsed.hostname.lower().rstrip(".").split(".")
    if len(labels) < 2 or not all(_is_host_label(label) for label in labels):
        return None
    tld = labels[-1]
    if len(tld) < 2 or not (tld.isalpha() or tld.startswith("xn--")):
        return None
    return parsed.hostname


def _open_host(command: _core.Command) -> str | None:
    """The normalised host of an `open` URL or bare host target, or None.

    `open "https://www.youtube.com/x"` and the scheme-less `open "youtube.com"`
    both yield `youtube.com`; app names, paths and other schemes yield None.
    """
    if command.verb != "open":
        return None
    target = command.args.get("text")
    if not isinstance(target, str):
        return None
    text = target.strip()
    if not text:
        return None
    if "://" in text:
        try:
            parsed = urlsplit(text)
        except ValueError:
            return None
        if parsed.scheme.lower() not in ("http", "https") or not parsed.hostname:
            return None
        return _normalise_open_host(parsed.hostname)
    host = _bare_open_host(text)
    return _normalise_open_host(host) if host is not None else None


def _hold_generation(frame: object) -> int | None:
    """The hold generation a frame was captured in, when it carries one."""
    meta = getattr(frame, "meta", None)
    if isinstance(meta, dict):
        value = meta.get("hold_generation")
        if isinstance(value, int):
            return value
    value = getattr(frame, "hold_generation", None)
    return value if isinstance(value, int) else None


def _jpeg_size(jpeg: bytes) -> FrameSize | None:
    """The pixel size of a JPEG, or None when it cannot be decoded."""
    try:
        from PIL import Image

        with Image.open(io.BytesIO(jpeg)) as image:
            return image.width, image.height
    except Exception:
        return None


def _box_argument(arguments: dict[str, Any]) -> tuple[int, int, int, int] | None:
    """`x y w h`, `x y x2 y2` or `box=[x0,y0,x1,y1]` as corners, or None."""
    try:
        if "box" in arguments:
            raw = arguments["box"]
            if isinstance(raw, (list, tuple)) and len(raw) == 4:
                x0, y0, x1, y1 = (int(value) for value in raw)
                if x1 > x0 and y1 > y0:
                    return x0, y0, x1, y1
            return None
        x, y = int(arguments["x"]), int(arguments["y"])
        if "w" in arguments or "h" in arguments:
            width, height = int(arguments.get("w", 0)), int(arguments.get("h", 0))
            if width > 0 and height > 0:
                return x, y, x + width, y + height
            return None
        if "x2" in arguments and "y2" in arguments:
            x2, y2 = int(arguments["x2"]), int(arguments["y2"])
            if x2 > x and y2 > y:
                return x, y, x2, y2
            return None
    except (KeyError, TypeError, ValueError):
        return None
    return None


def _int_value(value: Any) -> int:
    """A coordinate/number argument as an int; raises ValueError when not numeric."""
    if isinstance(value, bool):
        raise ValueError("not a number")
    if isinstance(value, float):
        if not math.isfinite(value):
            raise ValueError("not a finite number")
        return round(value)
    if isinstance(value, str):
        text = value.strip()
        try:
            return int(text)
        except ValueError:
            parsed = float(text)
            if not math.isfinite(parsed):
                raise ValueError("not a finite number") from None
            return round(parsed)
    return int(value)


def _int_arg(arguments: dict[str, Any], key: str, default: int | None = None) -> int | None:
    """One integer argument, or `default` when missing; raises on a bad value."""
    value = arguments.get(key)
    if value is None:
        return default
    return _int_value(value)


def _number_list(value: Any) -> list[int] | None:
    """A flat number list from `[x, y, ...]`, `[[x, y], ...]` or `"x y ..."`."""
    if isinstance(value, str):
        raw: list[Any] = value.replace(",", " ").split()
    elif isinstance(value, (list, tuple)):
        raw = []
        for item in value:
            if isinstance(item, (list, tuple)):
                raw.extend(item)
            else:
                raw.append(item)
    else:
        return None
    try:
        return [_int_value(item) for item in raw]
    except (TypeError, ValueError):
        return None


def _clean_ink_text(value: Any, limit: int) -> str:
    """One printable, single-line, quote-safe label for an ink line."""
    if value is None:
        return ""
    text = "".join(ch if ch.isprintable() else " " for ch in str(value))
    return " ".join(text.split()).replace('"', "'")[:limit]


def _ink_label(label: str) -> str:
    """The quoted label suffix of an ink line, or empty."""
    return f' "{label}"' if label else ""


def _ink_options(arguments: dict[str, Any], *, include_id: bool = True) -> tuple[str, str | None]:
    """The trailing ink options (`@id`, `color=`, `width=`) or a rejection."""
    parts: list[str] = []
    if include_id:
        raw_id = arguments.get("id")
        if raw_id is not None and str(raw_id).strip():
            ident = str(raw_id).strip().lstrip("@")
            if not ident or not all(ch.isalnum() or ch in "_-." for ch in ident):
                return "", "rejected: draw id must be letters, digits, _ . -"
            parts.append("@" + ident)
    color = arguments.get("color")
    if color is not None and str(color).strip():
        value = str(color).strip().lower()
        if not (value.startswith("#") or value[0].isalpha()) or not all(
            ch.isalnum() or ch == "#" for ch in value
        ):
            return "", "rejected: draw color must be a name or #RRGGBB"
        parts.append("color=" + value)
    width = arguments.get("width")
    if width is not None and width != "":
        try:
            parsed = float(width)
        except (TypeError, ValueError):
            return "", "rejected: draw width must be a positive number"
        if not math.isfinite(parsed) or parsed <= 0:
            return "", "rejected: draw width must be a positive number"
        parts.append(f"width={parsed:g}")
    return (" " + " ".join(parts) if parts else ""), None


def _describe(element: ax.Element, frame_size: FrameSize | None = None) -> str:
    """`#N role "title" at X,Y` — the element's centre, in frame pixels when the
    frame size is known (the AX table gives screen points: mixing the two is
    how a click from `find` lands somewhere else). The title and role are
    screen text: the result is fenced as untrusted data for the model."""
    cx = element.x + element.width / 2
    cy = element.y + element.height / 2
    if frame_size is not None:
        from ..ax import element_point
        from ..capture import display_size

        point = element_point(element, frame_size[0], frame_size[1], display_size())
        if point is not None:
            cx, cy = point
    from ..brain.prompt import fence_untrusted

    return fence_untrusted(
        f'#{element.index} {element.role} "{element.title}" at {round(cx)},{round(cy)}',
        label="Found element",
    )


class LiveSession:
    """Drains a live model's events and dispatches its tool calls.

    `dry_run` is the default: `act` reports what it would post and never
    calls `execute`. A `deny` verdict is final; a `confirm` verdict asks the
    `confirm` callback (without one, or when it answers False, nothing runs).
    """

    def __init__(
        self,
        model: LiveModel,
        *,
        out: Callable[[str], None] = print,
        gate: Gate = gate_check,
        decider: Decider | None = None,
        confirm: Confirm | None = None,
        execute: Execute | None = None,
        dry_run: bool = True,
        runner: Runner | None = None,
        elements: Elements | None = None,
        frame_size: FrameSize | None = None,
        ui: Ui | None = None,
        context: Callable[[], str | None] | None = None,
        latest_frame: Callable[[], Any] | None = None,
        grounder: Grounder | None = None,
    ) -> None:
        self.model = model
        self.out = out
        self.gate = gate
        self.decider: Decider = decider if decider is not None else HeuristicDecider()
        self.confirm = confirm
        self.execute = execute
        self.dry_run = dry_run
        self.runner = runner
        self.elements = elements
        self.frame_size = frame_size
        self.ui = ui
        #: The focused element's description for the gate's context rules.
        self.context = context
        #: The newest screen frame (JPEG bytes or a capture.Frame), for crops
        #: and the grounding fallback. May also be assigned after construction.
        self.latest_frame = latest_frame
        #: Optional vision grounder (ProviderGrounder) used by find and `@"..."`
        #: when the accessibility table has no match.
        self.grounder = grounder
        #: The newest JPEG accepted by `send_frame`, when no callback was given.
        self._latest_jpeg: bytes | None = None
        #: Recent mutating command lines run in this user request, mapped to
        #: the frame digest seen when the line ran (None when no frame was
        #: available). A second identical line is refused unless the frame
        #: changed; cleared when the user speaks again.
        self._recent: dict[str, bytes | None] = {}
        #: http(s) hosts already opened this user request (`www.` stripped):
        #: reopening youtube.com or www.youtube.com is refused.
        self._opened_hosts: set[str] = set()
        #: The accessible name of the element a `click #N` was resolved from —
        #: the gate judges a click by what it hits (`Send` is not a bare click).
        self._target_name: str = ""
        #: Set by `Interrupted` (barge-in). Tool calls from the interrupted
        #: turn are answered as stopped until the user speaks again.
        self._interrupted: bool = False
        #: Set by a spoken stop word: tool calls are refused until the user
        #: speaks again (`_spoken_stop`).
        self._heard_stop: bool = False
        #: Tool call ids already handled in this stream: a re-delivered call
        #: (same id) never runs twice.
        self._handled_ids: set[str] = set()
        #: Frames are never sent while held, and after a
        #: release the old generation stays held until a fresh frame arrives.
        self.frames_held: tuple[str, float] | None = None
        self._frame_hold: tuple[str, float] | None = None
        self._frame_generation: int = 0
        #: Background delegate jobs and their watchers (`_watch_delegate`).
        self._delegates: dict[int, asyncio.Task[str]] = {}
        self._watchers: set[asyncio.Task[None]] = set()
        self._next_task_id: int = 0

    def _emit(self, kind: str, data: dict[str, Any]) -> None:
        if self.ui is None:
            return
        # a UI callback must never end the session
        with contextlib.suppress(Exception):
            self.ui(kind, data)

    async def run(self) -> None:
        """Drain the model's events until the stream ends."""
        cancelled: set[str] = set()
        self._interrupted = False
        self._heard_stop = False
        self._recent.clear()
        self._opened_hosts.clear()
        self._handled_ids.clear()
        async for event in self.model.events():
            if isinstance(event, InputTranscript):
                self._emit("transcript", {"text": event.text})
                audit("transcript", source="live", text=event.text)
                if is_stop(event.text):
                    await self._spoken_stop()
                else:
                    self._recent.clear()  # a new request: the old lines may be tried again
                    self._opened_hosts.clear()
                    cancelled.clear()  # a new request: old cancellations no longer apply
                    self._interrupted = False  # a fresh turn: tool calls run again
                    self._heard_stop = False
            elif isinstance(event, TextDelta):
                if not self._heard_stop:
                    self.out(event.text)
            elif isinstance(event, Interrupted):
                # Barge-in: the user talks over the model — say so on the
                # overlay; tool calls from the interrupted turn are answered
                # as stopped until the user speaks again.
                await self._barge_in()
            elif isinstance(event, ToolCallCancelled):
                cancelled.update(event.ids)
            elif isinstance(event, ToolCall):
                if event.id in cancelled:
                    cancelled.discard(event.id)
                    self._handled_ids.add(event.id)
                    await self.model.send_tool_result(event.id, self._stopped_result())
                    continue
                if event.id in self._handled_ids:
                    # the same call delivered twice runs once
                    await self.model.send_tool_result(event.id, "stopped: this call already ran")
                    continue
                if self._heard_stop or self._interrupted:
                    await self.model.send_tool_result(event.id, self._stopped_result())
                    continue
                self._handled_ids.add(event.id)
                result = await self.handle(event)
                await self.model.send_tool_result(event.id, result)

    def _stopped_result(self) -> str:
        """The result for a tool call from an interrupted or stopped turn."""
        return HEARD_STOP if self._heard_stop else BARGED_IN

    async def _barge_in(self) -> None:
        """The user talked over the model: stop the current turn.

        Tool calls from the interrupted turn are answered as stopped until
        the user speaks again (a fresh InputTranscript).
        """
        self._emit("interrupted", {})
        self._interrupted = True

    async def _spoken_stop(self) -> None:
        """The user's whole utterance was a stop word ("stop", "멈춰"...).

        Stop the current turn like Esc twice: cancel delegated jobs, drop the
        current turn's text, and refuse later tool calls until the user speaks
        again.
        """
        self._heard_stop = True
        self._interrupted = True
        self._recent.clear()
        self._opened_hosts.clear()
        self._cancel_delegates()
        self._emit("interrupted", {})
        audit("stop", source="live", reason="spoken_stop")

    async def handle(self, call: ToolCall) -> str:
        """Dispatch one tool call; any failure becomes an `error: ...` string."""
        try:
            if call.name == "act":
                return await self._act(call.arguments)
            if call.name == "say":
                return self._say(call.arguments)
            if call.name == "find":
                return await self._find(call.arguments)
            if call.name == "check":
                return await self._check(call.arguments)
            if call.name == "task":
                return await self._task(call.arguments)
            if call.name == "draw":
                return self._draw(call.arguments)
            if call.name == "frame":
                return await self._frame_control(call.arguments)
            if call.name == "crop":
                arguments = dict(call.arguments)
                arguments.setdefault("op", "crop")
                return await self._frame_control(arguments)
            if call.name == "hold":
                arguments = dict(call.arguments)
                arguments.setdefault("op", "hold")
                return await self._frame_control(arguments)
            if call.name == "resume":
                arguments = dict(call.arguments)
                arguments.setdefault("op", "resume")
                return await self._frame_control(arguments)
        except Exception as exc:
            return "error: " + str(exc)
        return "unknown tool " + call.name

    def _draw_bounds(self, points: Iterable[tuple[int, int]]) -> str | None:
        """Reject a draw whose points fall outside the known frame."""
        if self.frame_size is None:
            return None
        width, height = self.frame_size
        for x, y in points:
            if not (0 <= x < width and 0 <= y < height):
                return f"rejected: out_of_bounds ({x}, {y}) is outside the {width}x{height} frame"
        return None

    def _draw_lines(self, raw_lines: Any) -> str:
        """`draw` with raw ink lines: pass them to the app's Ink parser."""
        if isinstance(raw_lines, str):
            raw_lines = [raw_lines]
        if not isinstance(raw_lines, (list, tuple)) or not raw_lines:
            return "rejected: draw lines must be a non-empty list of strings"
        if len(raw_lines) > _MAX_DRAW_LINES:
            return f"rejected: draw takes at most {_MAX_DRAW_LINES} lines"
        lines: list[str] = []
        for raw in raw_lines:
            if not isinstance(raw, str):
                return "rejected: draw lines must be strings"
            line = raw.strip()
            if not line or len(line) > _MAX_DRAW_LINE_CHARS or not line.isprintable():
                return "rejected: each draw line must be one printable line"
            lines.append(line)
        self._emit("draw", {"lines": lines})
        return "ran"

    def _draw(self, arguments: dict[str, Any]) -> str:
        """`draw`: mark the screen with the overlay's ink layer (never input).

        Takes either raw ink `lines` (15 shapes plus `clear`), or a
        structured `shape` from the same set with frame-pixel coordinates.
        Emits the `draw` UI event with canonical `lines` for the app's parser.
        """
        raw_lines = arguments.get("lines")
        if raw_lines is None and isinstance(arguments.get("line"), str):
            raw_lines = [arguments["line"]]
        if raw_lines is not None:
            return self._draw_lines(raw_lines)
        shape = str(arguments.get("shape", "")).strip().lower()
        shape = _INK_ALIASES.get(shape, shape)
        if shape == "clear":
            self._emit("draw", {"shape": "clear", "lines": ["clear"]})
            return "ran"
        if shape not in INK_SHAPES:
            return f"rejected: draw shape must be one of {', '.join(INK_SHAPES)} (or clear)"
        options, error = _ink_options(arguments)
        if error is not None:
            return error
        text_key = "label" if arguments.get("label") not in (None, "") else "text"
        raw_text = arguments.get(text_key)
        label = _clean_ink_text(
            raw_text, 60 if shape not in ("label", "card", "text", "answer") else 200
        )
        try:
            if shape == "circle":
                x, y = _int_arg(arguments, "x"), _int_arg(arguments, "y")
                if x is None or y is None:
                    return "rejected: draw needs x y"
                radius = _int_arg(arguments, "r", 24)
                if radius is None or radius <= 0:
                    return "rejected: draw circle needs r > 0"
                bounds = self._draw_bounds([(x, y)])
                if bounds is not None:
                    return bounds
                line = f"circle {x} {y} {radius}{_ink_label(label)}{options}"
                event: dict[str, Any] = {
                    "shape": "circle",
                    "x": x,
                    "y": y,
                    "r": radius,
                    "lines": [line],
                }
            elif shape in ("box", "highlight", "ellipse"):
                x, y = _int_arg(arguments, "x"), _int_arg(arguments, "y")
                if x is None or y is None:
                    return "rejected: draw needs x y"
                width = _int_arg(arguments, "w", 120)
                height = _int_arg(arguments, "h", 48)
                if width is None or height is None or width <= 0 or height <= 0:
                    return f"rejected: draw {shape} needs w h > 0"
                bounds = self._draw_bounds([(x, y)])
                if bounds is not None:
                    return bounds
                line = f"{shape} {x} {y} {width} {height}{_ink_label(label)}{options}"
                event = {"shape": shape, "x": x, "y": y, "w": width, "h": height, "lines": [line]}
            elif shape in ("line", "arrow"):
                x, y = _int_arg(arguments, "x"), _int_arg(arguments, "y")
                x2, y2 = _int_arg(arguments, "x2"), _int_arg(arguments, "y2")
                if x is None or y is None or x2 is None or y2 is None:
                    return f"rejected: draw {shape} needs x y x2 y2"
                bounds = self._draw_bounds([(x, y), (x2, y2)])
                if bounds is not None:
                    return bounds
                if shape == "arrow":
                    line = f"arrow {x} {y} {x2} {y2}{_ink_label(label)}{options}"
                    event = {"shape": "arrow", "x": x, "y": y, "x2": x2, "y2": y2, "lines": [line]}
                else:
                    line = f"line {x} {y} {x2} {y2}{options}"
                    event = {"shape": "line", "x": x, "y": y, "x2": x2, "y2": y2, "lines": [line]}
                    label = ""
            elif shape == "stroke":
                nums = _number_list(arguments.get("points", arguments.get("path")))
                if nums is None or len(nums) < 4 or len(nums) % 2:
                    return "rejected: draw stroke needs points x1 y1 x2 y2 ..."
                points = [(nums[i], nums[i + 1]) for i in range(0, len(nums), 2)]
                bounds = self._draw_bounds(points)
                if bounds is not None:
                    return bounds
                coords = " ".join(str(n) for n in nums)
                line = f"stroke {coords}{options}"
                event = {
                    "shape": "stroke",
                    "points": [list(point) for point in points],
                    "lines": [line],
                }
                label = ""
            elif shape == "step":
                x, y = _int_arg(arguments, "x"), _int_arg(arguments, "y")
                if x is None or y is None:
                    return "rejected: draw step needs x y"
                k = _int_arg(arguments, "k", _int_arg(arguments, "n", 1))
                if k is None or k < 1:
                    return "rejected: draw step needs k >= 1"
                bounds = self._draw_bounds([(x, y)])
                if bounds is not None:
                    return bounds
                line = f"step {k} {x} {y}{_ink_label(label)}{options}"
                event = {"shape": "step", "k": k, "x": x, "y": y, "lines": [line]}
            elif shape in ("label", "card", "text"):
                x, y = _int_arg(arguments, "x"), _int_arg(arguments, "y")
                if x is None or y is None:
                    return f"rejected: draw {shape} needs x y"
                if not label:
                    return f"rejected: draw {shape} needs a label"
                bounds = self._draw_bounds([(x, y)])
                if bounds is not None:
                    return bounds
                line = f'{shape} {x} {y} "{label}"{options}'
                event = {"shape": shape, "x": x, "y": y, "lines": [line]}
            elif shape in ("pen", "marker"):
                x, y = _int_arg(arguments, "x"), _int_arg(arguments, "y")
                if x is None or y is None:
                    return f"rejected: draw {shape} needs x y"
                moves = _number_list(arguments.get("moves", arguments.get("points")))
                if moves is None or len(moves) < 2 or len(moves) % 2:
                    return f"rejected: draw {shape} needs moves dx dy ..."
                bounds = self._draw_bounds([(x, y)])
                if bounds is not None:
                    return bounds
                move_text = " ".join(str(n) for n in moves)
                line = f"{shape} {x} {y} {move_text}{options}"
                event = {"shape": shape, "x": x, "y": y, "moves": moves, "lines": [line]}
                label = ""
            elif shape == "erase":
                ident = arguments.get("id")
                if ident is not None and str(ident).strip():
                    name = str(ident).strip().lstrip("@")
                    if not name or not all(ch.isalnum() or ch in "_-." for ch in name):
                        return "rejected: draw erase id must be letters, digits, _ . -"
                    extra, error = _ink_options(arguments, include_id=False)
                    if error is not None:
                        return error
                    line = f"erase @{name}{extra}"
                    self._emit("draw", {"shape": "erase", "id": name, "lines": [line]})
                    return "ran"
                x, y = _int_arg(arguments, "x"), _int_arg(arguments, "y")
                width = _int_arg(arguments, "w")
                height = _int_arg(arguments, "h")
                if (
                    x is None
                    or y is None
                    or width is None
                    or height is None
                    or width <= 0
                    or height <= 0
                ):
                    return "rejected: draw erase needs x y w h or an id"
                bounds = self._draw_bounds([(x, y)])
                if bounds is not None:
                    return bounds
                line = f"erase {x} {y} {width} {height}{options}"
                event = {
                    "shape": "erase",
                    "x": x,
                    "y": y,
                    "w": width,
                    "h": height,
                    "lines": [line],
                }
            elif shape == "answer":
                if not label:
                    return "rejected: draw answer needs a label"
                x, y = _int_arg(arguments, "x"), _int_arg(arguments, "y")
                if (x is None) != (y is None):
                    return "rejected: draw answer needs x y or neither"
                event = {"shape": "answer", "lines": []}
                if x is not None and y is not None:
                    bounds = self._draw_bounds([(x, y)])
                    if bounds is not None:
                        return bounds
                    line = f'answer {x} {y} "{label}"{options}'
                    event.update({"x": x, "y": y})
                else:
                    line = f'answer "{label}"{options}'
                event["lines"] = [line]
            else:  # pragma: no cover - guarded by INK_SHAPES above
                return f"rejected: draw shape must be one of {', '.join(INK_SHAPES)}"
        except (TypeError, ValueError, OverflowError):
            return f"rejected: draw {shape} needs numbers"
        if label:
            event["label"] = label
        self._emit("draw", event)
        return "ran"

    def _verdict(self, command: _core.Command) -> _core.Verdict:
        target_name = self._target_name
        self._target_name = ""
        context: str | None = None
        if self.context is not None:
            try:
                context = self.context()
            except Exception:
                context = None
        verdict = call_gate(self.gate, command, target_name=target_name, context=context)
        if verdict.wants_risk:
            verdict = call_gate(
                self.gate,
                command,
                target_name=target_name,
                risk_score=self.decider.risk(command),
                context=context,
            )
        return verdict

    def _frame_digest(self) -> bytes | None:
        """A digest of the newest screen frame's JPEG bytes, or None without a frame."""
        try:
            frame = self._raw_frame()
        except Exception:
            return None
        if frame is None:
            return None
        return hashlib.blake2b(frame[0], digest_size=16).digest()

    async def _act(self, arguments: dict[str, Any]) -> str:
        """The model's act call: run the line, and put it in the audit log."""
        raw = _text(arguments, "command")
        self._last_verdict = ""
        result = await self._act_inner(arguments)
        audit(
            "command",
            source="live",
            kind="command",
            line=raw,
            verb=getattr(self, "_last_command_verb", ""),
            verdict=getattr(self, "_last_verdict", ""),
            ran=result == "ran",
            note="" if result == "ran" else result,
        )
        return result

    async def _act_inner(self, arguments: dict[str, Any]) -> str:
        line = _text(arguments, "command")
        self._target_name = ""
        line, missing = await self._resolve_refs(line)
        if missing is not None:
            self._emit("rejected", {"code": "unknown_element", "message": missing})
            return f"not found: {missing} — use find, or a coordinate from the screenshot"
        if self.frame_size is not None:
            width, height = self.frame_size
            parsed = _core.parse_line(line, width=width, height=height)
        else:
            parsed = _core.parse_line(line)
        rejected = parsed.rejected
        if rejected is not None:
            self._emit("rejected", {"code": rejected.code, "message": rejected.message})
            return f"rejected: {rejected.code} {rejected.message}"
        command = parsed.command
        if command is None:
            return "rejected: not a command"
        if command.verb == "click" and command.args.get("element") is not None:
            resolved = self._resolve_element_click(command)
            if resolved is None:
                self._emit(
                    "rejected",
                    {"code": "unknown_element", "message": "no such accessibility element"},
                )
                return (
                    f"rejected: unknown_element no accessibility element "
                    f"#{command.args.get('element')} on screen"
                )
            command = resolved
        if command.verb == "type":
            text = command.args.get("text")
            embedded = _embedded_type_command(text) if isinstance(text, str) else None
            if embedded is not None:
                message = (
                    f"the type text contains another command ({embedded!r}): type holds only "
                    'the literal text. Send two act calls instead: type "..." first, then '
                    "the separate command (e.g. press return)."
                )
                self._emit("rejected", {"code": "embedded_command", "message": message})
                return f"rejected: embedded_command {message}"
        host = _open_host(command)
        if host is not None and host in self._opened_hosts:
            message = f"already opened {host} this request — look at the latest frame"
            self._emit("rejected", {"code": "already_open", "message": message})
            return (
                f"not run: {message}. Wait for the frame that shows it loaded; do not open "
                "it again."
            )
        digest = self._frame_digest() if command.verb in _MUTATING_VERBS else None
        if (
            command.verb in _MUTATING_VERBS
            and command.line in self._recent
            and self._recent[command.line] == digest
        ):
            self._emit(
                "rejected",
                {"code": "repeat", "message": "already ran this line without a change"},
            )
            return (
                f"not run: `{command.line}` already ran without a change — do not "
                "repeat it. Look at the latest frame, call find for the control you need, "
                "or click a different point."
            )
        if command.verb in _MUTATING_VERBS:
            self._recent[command.line] = digest
            if host is not None:
                self._opened_hosts.add(host)
        if command.verb == "type" and command.args.get("element") is not None:
            return self._type_element(command)
        self._emit("command", {"line": command.line})
        result = self._run_act(command)
        self._emit(
            "outcome",
            {
                "line": command.line,
                "ran": result == "ran",
                "note": "" if result == "ran" else result,
            },
        )
        return result

    def _run_act(self, command: _core.Command) -> str:
        verdict = self._verdict(command)
        self._last_verdict = verdict.action
        self._last_command_verb = command.verb
        if verdict.action == "deny":
            return f"denied: {verdict.code} {verdict.reason}"
        if verdict.action != "allow" and (
            self.confirm is None or not self.confirm(command, verdict)
        ):
            return "not run: not confirmed"
        if self.dry_run:
            return "dry run: would post " + " ".join(command.events)
        if self.execute is None:
            return "no executor"
        try:
            ran = self.execute(command)
        except Exception as exc:  # refused (e.g. bare desktop): say why
            return str(exc)
        if ran:
            return "ran"
        return "stopped mid-command"

    def _say(self, arguments: dict[str, Any]) -> str:
        text = _text(arguments, "text")
        self.out(text)
        self._emit("say", {"text": text})
        return "said"

    async def _find(self, arguments: dict[str, Any]) -> str:
        target = _text(arguments, "target").strip()
        needle = target.casefold()
        if not needle:
            return "not found"
        rows = self.elements() if self.elements is not None else ax.element_table()
        for element in rows:
            if needle in element.title.casefold():
                return _describe(element, self.frame_size)
        for element in rows:
            if needle in element.role.casefold():
                return _describe(element, self.frame_size)
        point = await self._ground(target)
        if point is not None:
            return f'"{target}" at {point[0]},{point[1]}'
        return "not found"

    async def _resolve_refs(self, line: str) -> tuple[str, str | None]:
        """`click @"Send button"` -> `click #N`: resolve @"..." against the AX table.

        Matching is forgiving: a substring of the element title first, then the
        element sharing the most words with the description (title or role).
        When the table has no match and a grounder + frame are available, the
        description is grounded to a frame pixel point. Returns the line
        unchanged for references nothing matches, and the first missing
        description.
        """
        import re

        if '@"' not in line and "@'" not in line:
            return line, None
        rows = self.elements() if self.elements is not None else ax.element_table()

        def best(needle: str) -> ax.Element | None:
            wanted = needle.strip().casefold()
            if not wanted:
                return None
            for element in rows:
                if wanted in element.title.casefold():
                    return element
            words = {word for word in wanted.split() if len(word) > 2}

            def score(element: ax.Element) -> int:
                text = f"{element.title} {element.role}".casefold()
                return sum(1 for word in words if word in text)

            ranked = sorted(rows, key=score, reverse=True)
            if ranked and score(ranked[0]) > 0:
                return ranked[0]
            return None

        missing: list[str] = []
        pattern = re.compile(r"@[\"']([^\"']+)[\"']")
        parts: list[str] = []
        pos = 0
        for match in pattern.finditer(line):
            parts.append(line[pos : match.start()])
            description = match.group(1)
            element = best(description)
            if element is not None:
                parts.append(f"#{element.index}")
            else:
                point = await self._ground(description)
                if point is None:
                    missing.append(description)
                    parts.append(match.group(0))
                else:
                    parts.append(f"{point[0]} {point[1]}")
            pos = match.end()
        parts.append(line[pos:])
        resolved = "".join(parts)
        if missing:
            return line, f'could not find "{missing[0]}" on screen'
        return resolved, None

    def _raw_frame(self) -> tuple[bytes, FrameSize | None] | None:
        """The newest frame JPEG bytes and any size it carries, when one is available."""
        raw: Any = None
        if self.latest_frame is not None:
            try:
                raw = self.latest_frame()
            except Exception:
                raw = None
        if raw is None:
            raw = self._latest_jpeg
        if raw is None:
            return None
        if isinstance(raw, (bytes, bytearray, memoryview)):
            return bytes(raw), None
        jpeg_attr = getattr(raw, "jpeg", None)
        if not isinstance(jpeg_attr, (bytes, bytearray, memoryview)):
            return None
        jpeg = bytes(jpeg_attr)
        width = getattr(raw, "width", None)
        height = getattr(raw, "height", None)
        if isinstance(width, int) and isinstance(height, int) and width > 0 and height > 0:
            return jpeg, (width, height)
        return jpeg, None

    def _current_frame(self) -> tuple[bytes, FrameSize] | None:
        """The newest frame JPEG and its pixel size, when one is available."""
        raw = self._raw_frame()
        if raw is None:
            return None
        jpeg, size = raw
        if size is not None:
            return jpeg, size
        if self.frame_size is not None and self.frame_size[0] > 0 and self.frame_size[1] > 0:
            return jpeg, self.frame_size
        decoded = _jpeg_size(jpeg)
        return (jpeg, decoded) if decoded is not None else None

    async def _ground(self, description: str) -> tuple[int, int] | None:
        """Ask the configured grounder where `description` is on the newest frame."""
        if self.grounder is None or not description.strip():
            return None
        frame = self._current_frame()
        if frame is None:
            return None
        jpeg, size = frame
        locate = getattr(self.grounder, "locate", None)
        if not callable(locate):
            return None
        try:
            outcome: Any = locate(description, jpeg, size)
            if inspect.isawaitable(outcome):
                outcome = await outcome
        except Exception:
            return None
        if not isinstance(outcome, (tuple, list)) or len(outcome) != 2:
            return None
        try:
            x, y = int(outcome[0]), int(outcome[1])
        except (TypeError, ValueError):
            return None
        width, height = size
        if not (0 <= x < width and 0 <= y < height):
            return None
        return x, y

    async def _send_image(self, jpeg: bytes) -> bool:
        """Send one image to the model when its transport supports images."""
        send = getattr(self.model, "send_image", None)
        if not callable(send):
            return False
        outcome: Any = send(jpeg)
        if inspect.isawaitable(outcome):
            await outcome
        return True

    async def _frame_control(self, arguments: dict[str, Any]) -> str:
        """`frame`: crop a region of the newest frame, or hold/resume frames."""
        op = str(arguments.get("op", "crop")).strip().lower()
        if op in ("hold", "pause"):
            reason = (
                arguments.get("reason") or arguments.get("text") or "the model asked to hold frames"
            )
            if not isinstance(reason, str):
                reason = str(reason)
            reason = reason.strip()
            if not reason or len(reason) > 200 or not reason.isprintable():
                return "rejected: invalid hold reason"
            self.hold_frames(reason)
            return f"held: frames paused ({reason})"
        if op in ("resume", "release", "clear", "unhold"):
            self.release_frames()
            return "resumed: frames flow again after the next fresh frame"
        if op in ("crop", "zoom"):
            box = _box_argument(arguments)
            if box is None:
                return "rejected: frame crop needs x y w h"
            frame = self._current_frame()
            if frame is None:
                return "not found: no screen frame to crop"
            jpeg, _size = frame
            cropped, note, region = self._crop_pixels(jpeg, box)
            if not await self._send_image(cropped):
                return "error: this live model cannot receive images"
            x0, y0, width, height = region
            self._emit(
                "crop",
                {"x": x0, "y": y0, "w": width, "h": height, "note": note},
            )
            return note
        return "rejected: frame op must be crop, hold or resume"

    def _crop_image(
        self,
        img: Any,
        box: tuple[int, int, int, int],
        *,
        pad: int = 24,
        quality: int = 75,
    ) -> tuple[bytes, str, tuple[int, int, int, int]]:
        """Pad the region by 24 px, clamp and encode at JPEG quality 75."""
        x0, y0, x1, y1 = (int(value) for value in box)
        x0, y0 = max(0, x0 - pad), max(0, y0 - pad)
        x1, y1 = min(img.width, x1 + pad), min(img.height, y1 + pad)
        if x1 <= x0 or y1 <= y0:
            raise ValueError("crop region lies outside the frame")
        buffer = io.BytesIO()
        img.crop((x0, y0, x1, y1)).save(buffer, "JPEG", quality=quality)
        note = (
            f"Screen update: only the region x={x0} y={y0} w={x1 - x0} h={y1 - y0} "
            f"of the {img.width}x{img.height} screen changed; this image is that region."
        )
        return buffer.getvalue(), note, (x0, y0, x1 - x0, y1 - y0)

    def _crop_pixels(
        self, jpeg: bytes, box: tuple[int, int, int, int], *, pad: int = 24, quality: int = 75
    ) -> tuple[bytes, str, tuple[int, int, int, int]]:
        from PIL import Image

        with Image.open(io.BytesIO(jpeg)) as opened:
            image = opened.convert("RGB")
        return self._crop_image(image, box, pad=pad, quality=quality)

    def _crop(
        self,
        frame: Any,
        img: Any | None = None,
        box: tuple[int, int, int, int] | None = None,
        *,
        pad: int = 24,
        quality: int = 75,
    ) -> tuple[Frame, str]:
        """A cropped `Frame` for `box` plus the note that travels with it.

        Accepts `_crop(frame, box)` or `_crop(frame, image, box)`.
        The region is padded by 24 px and clamped to the frame; JPEG quality
        is 75, and the note names the region and the full screen size.
        """
        from ..capture import Frame

        if box is None:
            if img is None:
                raise ValueError("crop needs a box")
            box = img
            img = None
        if img is not None:
            cropped, note, region = self._crop_image(img, box, pad=pad, quality=quality)
        else:
            jpeg: Any = frame
            if not isinstance(jpeg, (bytes, bytearray, memoryview)):
                jpeg = getattr(frame, "jpeg", None)
            if not isinstance(jpeg, (bytes, bytearray, memoryview)):
                raise ValueError("crop needs a JPEG frame")
            cropped, note, region = self._crop_pixels(bytes(jpeg), box, pad=pad, quality=quality)
        width, height = region[2], region[3]
        captured_at = getattr(frame, "captured_at", None)
        if not isinstance(captured_at, (int, float)):
            captured_at = time.time()
        source = getattr(frame, "source", "screen")
        if not isinstance(source, str):
            source = "screen"
        return (
            Frame(
                jpeg=cropped,
                width=width,
                height=height,
                captured_at=float(captured_at),
                source=source,
            ),
            note,
        )

    def note_frames_held(self, reason: str | None) -> None:
        """Hold frames while `reason` is set, or clear the hold with None.

        A hold bumps the frame
        generation, and after it clears the previous generation stays held
        until a frame from the new generation is accepted (`send_frame`).
        """
        if reason is None:
            self.frames_held = None
            return
        if (
            not isinstance(reason, str)
            or not reason.strip()
            or len(reason) > 200
            or not reason.isprintable()
        ):
            raise ValueError("invalid frames_held")
        reason = reason.strip()
        if self.frames_held is None:
            self._frame_generation += 1
        started = self.frames_held[1] if self.frames_held else time.monotonic()
        self.frames_held = (reason, started)
        self._frame_hold = self.frames_held

    def hold_frames(self, reason: str = "held") -> None:
        """Pause frame sending until `release_frames`."""
        self.note_frames_held(reason)

    def release_frames(self) -> None:
        """Let frames flow again (the next fresh frame clears the recovery)."""
        self.note_frames_held(None)

    def frame_hold(self, frame: object | None = None) -> tuple[str, float] | None:
        """The active hold while frames are paused or still recovering."""
        if self.frames_held is not None:
            return self.frames_held
        if self._frame_hold is not None:
            if frame is not None and _hold_generation(frame) == self._frame_generation:
                self._frame_hold = None
                return None
            return self._frame_hold
        return None

    def frame_held(self, frame: object | None = None) -> bool:
        """True while frames are held (or a pre-hold frame is still stale)."""
        return self.frame_hold(frame) is not None

    async def send_frame(self, jpeg: bytes) -> bool:
        """Send a screen frame unless held; the first fresh frame ends recovery."""
        if self.frames_held is not None:
            return False
        if self._frame_hold is not None:
            self._frame_hold = None
        self._latest_jpeg = jpeg
        try:
            sent = await self._send_image(jpeg)
        except Exception:
            return False
        return sent

    def _element_click_command(self, index: int) -> _core.Command | None:
        """A click on element #index, resolved to frame pixels (None if unknown)."""
        parsed = _core.parse_line(f"click #{index}")
        if parsed.command is None:
            return None
        return self._resolve_element_click(parsed.command)

    def _type_element(self, command: _core.Command) -> str:
        """`type #N "text"`: click element #N (focus it), then type the text."""
        index = int(command.args["element"])
        click_cmd = self._element_click_command(index)
        if click_cmd is None:
            self._emit(
                "rejected", {"code": "unknown_element", "message": "no such accessibility element"}
            )
            return f"rejected: unknown_element no accessibility element #{index} on screen"
        first = self._run_act(click_cmd)
        if first != "ran" and not first.startswith("dry run"):
            return first
        parts = command.line.split(" ", 2)
        parsed = _core.parse_line(f"type {parts[2]}") if len(parts) == 3 else None
        type_cmd = parsed.command if parsed is not None else None
        if type_cmd is None:
            return "rejected: the typed text could not be read back"
        second = self._run_act(type_cmd)
        self._emit("command", {"line": command.line})
        if first.startswith("dry run") or second.startswith("dry run"):
            events = " ".join(click_cmd.events) + " " + " ".join(type_cmd.events)
            return "dry run: would post " + events.strip()
        return "ran" if second == "ran" else second

    def _resolve_element_click(self, command: _core.Command) -> _core.Command | None:
        """`click #N` -> `click X Y` at the element's centre in frame pixels."""
        if self.frame_size is None:
            return None
        rows = self.elements() if self.elements is not None else ax.element_table()
        index = int(command.args["element"])
        if index < 1 or index > len(rows):
            return None
        from ..ax import element_point
        from ..capture import display_size

        point = element_point(
            rows[index - 1], self.frame_size[0], self.frame_size[1], display_size()
        )
        if point is None:
            return None
        # The gate judges the click by what it hits (`Send` needs approval).
        self._target_name = rows[index - 1].title or ""
        args = command.args
        text = f"click {point[0]} {point[1]}"
        if args.get("button", "left") != "left":
            text += f" {args['button']}"
        count = int(args.get("count", 1))
        if count > 1:
            text += f" x{count}"
        return _core.parse_line(text).command

    async def _check(self, arguments: dict[str, Any]) -> str:
        question = _text(arguments, "question")
        ask = getattr(self.decider, "ask", None)
        if callable(ask):
            answer: object = ask(question)
            return answer if isinstance(answer, str) else str(answer)
        ask_async = getattr(self.decider, "ask_async", None)
        if callable(ask_async):
            answer = await ask_async(question)
            return answer if isinstance(answer, str) else str(answer)
        return "check is not configured"

    async def _task(self, arguments: dict[str, Any]) -> str:
        op = str(arguments.get("op", "")).strip().lower()
        if op == "stop":
            cancelled = self._cancel_delegates()
            return "stopped" if cancelled else "no delegated task is running"
        text = _text(arguments, "text")
        if op == "delegate":
            if not text.strip():
                return "rejected: delegate needs text"
            if self.runner is None:
                return "task hand-off is not configured"
            return self._delegate(text)
        if self.runner is None:
            return "task hand-off is not configured"
        return await self.runner(text)

    def _delegate(self, text: str) -> str:
        """Start the planner in the background and watch it (`_watch_delegate`)."""
        runner = self.runner
        if runner is None:
            return "task hand-off is not configured"
        self._next_task_id += 1
        task_id = self._next_task_id

        async def run_job() -> str:
            return await runner(text)

        job = asyncio.create_task(run_job())
        self._delegates[task_id] = job
        watcher = asyncio.create_task(self._watch_delegate(task_id))
        self._watchers.add(watcher)
        watcher.add_done_callback(self._watchers.discard)
        return (
            f"delegated task #{task_id}: the planner is working; you will get a note when it ends"
        )

    async def _watch_delegate(self, task_id: int) -> None:
        """Wait for a delegated job, then tell the live model how it ended."""
        job = self._delegates.get(task_id)
        if job is None:
            return
        state, note = "done", ""
        try:
            result = await job
            note = str(result)
        except asyncio.CancelledError:
            if not job.cancelled():
                raise
            state, note = "stopped", "cancelled"
        except Exception as exc:
            state, note = "failed", f"{type(exc).__name__}: {exc}"
        finally:
            self._delegates.pop(task_id, None)
        message = f"[OpenDive note] Delegated task #{task_id} ended ({state}): {note}"[:500]
        self._emit("delegate", {"task_id": task_id, "state": state, "note": note[:200]})
        audit("task", source="live", task_id=task_id, state=state, note=note[:200])
        send_text = getattr(self.model, "send_text", None)
        if callable(send_text):
            with contextlib.suppress(Exception):
                outcome: Any = send_text(message)
                if inspect.isawaitable(outcome):
                    await outcome

    def _cancel_delegates(self) -> int:
        """Cancel running delegated jobs; their watchers report them stopped."""
        cancelled = 0
        for job in list(self._delegates.values()):
            if not job.done():
                job.cancel()
                cancelled += 1
        return cancelled

    async def wait_delegates(self) -> None:
        """Wait until every running delegate watcher has reported back."""
        while self._watchers:
            await asyncio.gather(*list(self._watchers), return_exceptions=True)
