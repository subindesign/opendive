"""The planner loop: stream the model, parse each line as it lands, dispatch it.

Dry-run reports each command and its event plan and posts nothing. Live mode
(same loop, a `Live` injected) puts every command through the safety gate and
posts the events with the executor. What the user sees goes through a
`Reporter` (text for the terminal, JSON lines for the app).
"""

from __future__ import annotations

import sys
import time
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, field
from functools import partial
from typing import Any, cast

from .. import _core, imageops, privacy
from ..act import clipboard
from ..audit import audit
from ..capture import Capturer, CaptureTimeout, Frame, PrivacyBlocked
from ..clock import TurnClocks
from ..decide.base import judge
from ..history import describe_command
from ..point import FixedFrames, FrameSource, Pointer, pointer_source
from ..providers.base import Message, Provider, ProviderError
from ..routines import Routine, handoff, plan_step
from ..safety.gate import GateUnavailable, call_gate
from ..telemetry import Telemetry
from . import anchors
from .prompt import feedback_message, system_prompt, user_message
from .report import Reporter, TextReporter
from .stream_guard import StreamGuard
from .tasklist import TaskList

Emit = Callable[[str], None]

#: What the model (and the note) is told after `copy X Y W H` replaced the clipboard.
COPY_NOTICE = "copied a picture of the region to the clipboard (it replaced what was copied before)"


@dataclass
class Dispatched:
    """What one line of model output turned out to be."""

    kind: str  # "command" | "rejected" | "ignored"
    line: str
    verb: str | None = None
    events: list[str] = field(default_factory=list)
    code: str | None = None
    message: str | None = None
    # Live mode only: the gate's verdict ("allow" | "confirm" | "deny"), whether
    # the command actually ran, and a note for the model when it did not.
    verdict: str = ""
    ran: bool = False
    note: str = ""
    # The app-response clock (clocks.app_ms) for a live command: for a client
    # executor the wait for `command.result` (app_ms); for a brain executor the
    # post time that the next observed frame closes (app_pending).
    app_ms: float = 0.0
    app_pending: float | None = None
    # History telemetry: this line's dispatch time (Act), the time spent inside
    # a confirmation prompt (the wait hatch), and the say/done text (a note).
    dispatch_ms: float = 0.0
    waited_ms: float = 0.0
    said: str = ""


def _audit_item(item: Dispatched) -> None:
    """One line of the planner's reply, as the audit log sees it."""
    audit(
        "command",
        source="plan",
        kind=item.kind,
        line=item.line,
        verb=item.verb,
        verdict=item.verdict,
        ran=item.ran,
        note=item.note,
        code=item.code,
        message=item.message,
    )


@dataclass
class Live:
    """What live dispatch needs, injected so the loop stays testable without input."""

    gate: Callable[[_core.Command], _core.Verdict]
    execute: Callable[[_core.Command, Frame | None, Callable[[], bool]], bool]
    should_stop: Callable[[], bool]
    # Why the last execute() returned False, when the executor knows (a client
    # executor's note). None: the loop's own wording ("stopped mid-command").
    explain: Callable[[], str] | None = None
    # "execute": execute() waits for the app (client executor: command.result)
    # and its duration is the app response. "observe": execute() only posts the
    # input (brain executor); the app response runs from the post to the next
    # observed frame.
    app_response: str = "execute"
    # What the focused element is (the gate's context rules: a Return in a
    # message field, a URL typed in the address bar). None: no context read.
    context: Callable[[], str | None] | None = None
    # Focus drift after a terminal confirmation (`act.focus.FocusGuard`).
    # None: no guard (tests, dry-run, no front-app reader).
    focus_guard: Any = None


@dataclass
class RunResult:
    task: str
    provider: str
    turns: int
    stop: str
    dispatched: list[Dispatched]


def _client_table(elements_store: Any | None, frame: Frame | None) -> Any | None:
    """The client's element table for this frame, or None when it has none.

    `elements_store` is an `opendive.elstore.ElementStore` (a table also
    works); None = the local accessibility reader only, as before.
    """
    if elements_store is None or frame is None:
        return None
    try:
        for_frame = getattr(elements_store, "for_frame", None)
        if callable(for_frame):
            return for_frame(frame.width, frame.height)
        fits = getattr(elements_store, "fits", None)
        if callable(fits) and fits(frame.width, frame.height):
            return elements_store
    except Exception:
        return None
    return None


def _client_row(index: int, table: Any | None) -> Any | None:
    """The client row for element #index, or None."""
    if table is None:
        return None
    try:
        from ..elstore import row_of

        return row_of(table, index)
    except Exception:
        return None


def _client_centre(row: Any, frame: Frame) -> tuple[int, int] | None:
    """A client row's centre in frame pixels (client rects are frame pixels)."""
    if frame.width <= 0 or frame.height <= 0:
        return None
    try:
        x, y = int(row.x), int(row.y)
        width, height = int(row.width), int(row.height)
    except (AttributeError, TypeError, ValueError):
        return None
    if width <= 0 or height <= 0:
        return None
    return (
        min(max(0, x + width // 2), frame.width - 1),
        min(max(0, y + height // 2), frame.height - 1),
    )


def _row_name(row: Any) -> str:
    """The visible name of a loop row (title, label, placeholder, help, id)."""
    for key in ("title", "label", "placeholder", "help", "id"):
        value = row.get(key) if isinstance(row, dict) else getattr(row, key, "")
        if isinstance(value, str) and value.strip():
            return value.strip()
    return ""


def _element_centre(
    index: int,
    frame: Frame | None,
    app: str | None,
    elements_store: Any | None = None,
) -> tuple[int, int] | None:
    """The centre of accessibility element #index in frame pixels, or None."""
    if frame is None:
        return None
    table = _client_table(elements_store, frame)
    if table is not None:
        row = _client_row(index, table)
        return _client_centre(row, frame) if row is not None else None
    from ..ax import resolve_element

    return resolve_element(index, frame.width, frame.height, app=app)


def _element_row(
    index: int,
    app: str | None = None,
    *,
    frame: Frame | None = None,
    elements_store: Any | None = None,
) -> Any | None:
    """The accessibility table row for element #index, or None."""
    table = _client_table(elements_store, frame)
    if table is not None:
        return _client_row(index, table)
    try:
        from ..ax import element_table

        rows = element_table(app=app)
    except Exception:
        return None
    for row in rows:
        if getattr(row, "index", None) == index:
            return row
    if 1 <= index <= len(rows):
        return rows[index - 1]
    return None


def _element_frame(
    index: int,
    frame: Frame | None,
    app: str | None = None,
    elements_store: Any | None = None,
) -> tuple[int, int, int, int] | None:
    """Element #index's rectangle in frame pixels, or None when it is not on screen."""
    if frame is None:
        return None
    table = _client_table(elements_store, frame)
    if table is not None:
        row = _client_row(index, table)
        if row is None:
            return None
        # Client rects are already frame pixels: scale by the frame itself.
        return anchors.element_rect(row, frame.width, frame.height, (frame.width, frame.height))
    row = _element_row(index, app)
    if row is None:
        return None
    from ..capture import display_size

    return anchors.element_rect(row, frame.width, frame.height, display_size())


def _resolve_element_draw(
    command: _core.Command,
    frame: Frame | None,
    app: str | None = None,
    elements_store: Any | None = None,
) -> _core.Command | None:
    """`box #N` -> `box X Y W H` on element #N's frame (None when unknown)."""
    if frame is None:
        return None
    index = int(command.args["element"])
    rect = _element_frame(index, frame, app, elements_store)
    if rect is None:
        return None
    line = anchors.anchored_line(command, rect, frame.width, frame.height)
    if line is None:
        return None
    return _core.parse_line(line, width=frame.width, height=frame.height).command


def _resolve_element_point(
    command: _core.Command,
    frame: Frame | None,
    app: str | None = None,
    elements_store: Any | None = None,
) -> _core.Command | None:
    """`point #N ["label"]` -> `label X Y "..."` at element #N's centre."""
    if frame is None:
        return None
    index = int(command.args["element"])
    centre = _element_centre(index, frame, app, elements_store)
    if centre is None:
        return None
    label = str(command.args.get("label") or "")
    if not label:
        row = _element_row(index, app, frame=frame, elements_store=elements_store)
        label = anchors.element_label(row) if row is not None else "here"
    line = anchors.point_line(centre, label)
    return _core.parse_line(line, width=frame.width, height=frame.height).command


def _task_feedback(command: _core.Command, tasks: TaskList) -> str:
    """Apply one `task` line to the brain's task list; the note for the model."""
    args = command.args
    op = str(args.get("op", ""))
    if op == "add":
        task = tasks.add(str(args.get("text", "")))
        return f"task #{task.id} added ({task.status})"
    task_id = int(args.get("id", 0))
    if op == "activate":
        ok = tasks.activate(task_id)
        return f"task #{task_id} {'activated' if ok is not None else 'not found'}"
    ok = tasks.done(task_id)
    return f"task #{task_id} {'done' if ok is not None else 'not found'}"


def _frame_to_screen(frame: Frame, x: float, y: float) -> tuple[float, float] | None:
    """Map frame pixels to global screen points."""
    if frame.width <= 0 or frame.height <= 0:
        return None
    from ..act.mapping import Mapping
    from ..capture import display_size

    screen_width, screen_height = display_size()
    if screen_width <= 0 or screen_height <= 0:
        return None
    mapping = Mapping(
        frame_width=frame.width,
        frame_height=frame.height,
        screen_width=float(screen_width),
        screen_height=float(screen_height),
    )
    cx = min(max(x, 0.0), float(frame.width - 1))
    cy = min(max(y, 0.0), float(frame.height - 1))
    gx = mapping.origin_x + (cx + 0.5) * mapping.screen_width / mapping.frame_width
    gy = mapping.origin_y + (cy + 0.5) * mapping.screen_height / mapping.frame_height
    return round(gx, 1), round(gy, 1)


def _ax_chain_at(rows: Sequence[Any], gx: float, gy: float) -> list[Any]:
    """The AX table rows containing a screen point, innermost (smallest) first."""
    hits: list[tuple[float, Any]] = []
    for row in rows:
        try:
            x, y = float(row.x), float(row.y)
            width, height = float(row.width), float(row.height)
        except (AttributeError, TypeError, ValueError):
            continue
        if width <= 0 or height <= 0:
            continue
        if x <= gx <= x + width and y <= gy <= y + height:
            hits.append((width * height, row))
    hits.sort(key=lambda pair: pair[0])
    return [row for _, row in hits[:3]]


def _ax_label(row: Any) -> str:
    """Format an accessibility row as a role and label."""
    role = str(getattr(row, "role", "") or "")
    name = str(getattr(row, "title", "") or "").replace("\n", " ")[:60]
    return f"{role.removeprefix('AX') or 'element'} {name!r}".strip()


def _inspect_ax_line(
    frame: Frame,
    x: int,
    y: int,
    w: int,
    h: int,
    privacy_app: str | None,
    elements_store: Any | None = None,
) -> str:
    """Format the inspected region and its accessibility hierarchy."""
    left, top = max(0, x), max(0, y)
    right, bottom = min(frame.width, x + w), min(frame.height, y + h)
    if right <= left or bottom <= top:
        return ""
    # The right and bottom edges are exclusive; mapping uses pixel centres.
    centre_x = (left + right - 1) / 2
    centre_y = (top + bottom - 1) / 2
    table = _client_table(elements_store, frame)
    if table is not None:
        from ..elstore import table_rows

        rows: list[Any] = table_rows(table)
        gx, gy = centre_x, centre_y  # client rows are frame pixels already
    else:
        screen = _frame_to_screen(frame, centre_x, centre_y)
        if screen is None:
            return ""
        gx, gy = screen
        try:
            from ..ax import element_table

            rows = list(element_table(app=privacy_app))
        except Exception:
            return ""
    chain = _ax_chain_at(rows, gx, gy)
    if not chain:
        return ""
    box = (left, top, right, bottom)
    return f"AX at inspect {box} center: " + " < ".join(_ax_label(row) for row in chain)


def _inspect_region(
    command: _core.Command,
    frame: Frame | None,
    extras: list[Frame] | None,
    privacy_app: str | None = None,
    elements_store: Any | None = None,
) -> str:
    """Crop the region from this turn's frame for the model's next look."""
    if frame is None:
        return "inspect needs a screenshot; none was observed this turn"
    args = command.args
    x, y, w, h = (int(args[k]) for k in ("x", "y", "w", "h"))
    zoomed = imageops.inspect_zoom(frame, x, y, w, h)
    if zoomed is None:
        return "inspect failed: the region is outside the screenshot or could not be read"
    jpeg, width, height = zoomed
    if extras is not None:
        extras.append(Frame(jpeg=jpeg, width=width, height=height, captured_at=frame.captured_at))
    note = (
        f"inspected {x},{y} {w}x{h}: a zoomed crop ({width}x{height}) "
        "is attached for your next look"
    )
    ax_line = _inspect_ax_line(frame, x, y, w, h, privacy_app, elements_store)
    return f"{note}\n{ax_line}" if ax_line else note


def _copy_to_clipboard(command: _core.Command, frame: Frame | None) -> str:
    """`copy X Y W H`: put the region on the clipboard. "" on success, else why not."""
    if frame is None:
        return "copy failed: no screenshot this turn"
    args = command.args
    cropped = imageops.copy_png(
        frame, int(args["x"]), int(args["y"]), int(args["w"]), int(args["h"])
    )
    if cropped is None:
        return "copy failed: nothing to copy in that region"
    png, _, _ = cropped
    if not clipboard.set_clipboard_png(png):
        return "copy failed: the clipboard is unavailable"
    return ""


def _done_context(
    task: str, done_line: str, frame: Frame | None, results: Sequence[Dispatched]
) -> str:
    """What the `step_done` judge is told: the task, the claim, what ran."""
    lines = [f"Task: {task}", f"The assistant wrote: {done_line}"]
    if frame is not None:
        lines.append(
            f"The screenshot after the last action is {frame.width}x{frame.height} pixels."
        )
    ran = [
        r.line for r in results if r.kind == "command" and r.ran and r.verb not in ("say", "done")
    ]
    if ran:
        lines.append("Commands that ran this turn: " + "; ".join(ran))
    return "\n".join(lines)


def _ms(seconds: float) -> float:
    return seconds * 1000.0


def _lit_outside(jpeg: bytes, box: tuple[int, int, int, int]) -> float:
    """Share of lit pixels outside the private box; an unreadable frame counts as all lit."""
    try:
        return privacy.lit_outside(jpeg, box)
    except Exception:
        return 1.0


#: Command verbs that change what is on screen: a click that missed leaves the
# screenshot identical, which is how the loop notices.
MUTATING_VERBS = frozenset(
    {"click", "double", "drag", "press", "type", "scroll", "open", "hold", "release", "point"}
)


def _wait_for_change(
    capturer: Capturer | None,
    before: Frame | None,
    *,
    timeout_s: float = 1.5,
    interval_s: float = 0.15,
) -> Frame | None:
    """Poll the screen for a frame that differs from `before` (≤1.5 s).

    Returns the new frame, or None when nothing changed within the budget.
    """
    if capturer is None or before is None:
        return None
    reference = before.jpeg
    deadline = time.perf_counter() + timeout_s
    while time.perf_counter() < deadline:
        time.sleep(interval_s)
        try:
            frame = capturer.grab()
        except CaptureTimeout:
            continue
        if frame is not None and frame.jpeg != reference:
            return frame
    return None


def _gate_and_run(
    turn: int,
    item: Dispatched,
    command: _core.Command,
    reporter: Reporter,
    live: Live,
    frame: Frame | None,
    confirmations: bool = True,
    target_name: str = "",
) -> None:
    """Gate one command, maybe ask, then run it — never guesses."""
    context: str | None = None
    if live.context is not None:
        try:
            context = live.context()
        except Exception:
            context = None
    try:
        verdict = call_gate(live.gate, command, target_name=target_name, context=context)
    except GateUnavailable as exc:
        item.verdict = "deny"
        item.note = f"denied: the safety gate is unavailable ({exc})"
        reporter.outcome(turn, command, "deny", False, item.note)
        return
    item.verdict = verdict.action
    if verdict.action == "deny":
        item.note = f"denied ({verdict.code}): {verdict.reason}"
        reporter.outcome(turn, command, "deny", False, item.note)
        return
    if verdict.action == "confirm":
        if not confirmations:
            item.note = "not run: a confirmation is needed and --no-confirm is on"
            reporter.outcome(turn, command, "confirm", False, item.note)
            return
        guard = live.focus_guard
        if guard is not None:
            guard.note_prompt()  # the app in front before the prompt opens
        wait_started = time.perf_counter()
        ok = reporter.confirm(turn, command, verdict)
        item.waited_ms = _ms(time.perf_counter() - wait_started)
        if guard is not None:
            guard.note_answered()  # the terminal was in front while answering
        if not ok:
            item.note = "not run: you declined the confirmation"
            reporter.outcome(turn, command, "confirm", False, item.note)
            return
    if live.should_stop():
        item.note = "stopped before running (Esc twice)"
        reporter.outcome(turn, command, verdict.action, False, item.note)
        return
    if command.verb == "copy" and live.app_response != "observe":
        # The picture is cut from the brain's frame; a client executor has no
        # clipboard the brain can put it on, so refuse instead of pretending.
        item.note = (
            "copy is unavailable with the client executor: the region picture "
            "cannot reach the client's clipboard"
        )
        reporter.outcome(turn, command, verdict.action, False, item.note)
        return
    guard = live.focus_guard
    if guard is not None and sends_keys(command):
        # The first keyboard line after a prompt goes to the app the task was
        # working in, not to the terminal: bring it back and read it again.
        why = guard.refocus() or guard.still_in_front()
        if why is not None:
            item.note = why
            reporter.outcome(turn, command, verdict.action, False, item.note)
            return
    started = time.perf_counter()
    try:
        ran = live.execute(command, frame, live.should_stop)
    except Exception as exc:  # refused (e.g. bare desktop): tell the planner why
        item.note = str(exc)
        reporter.outcome(turn, command, verdict.action, False, item.note)
        return
    elapsed = _ms(time.perf_counter() - started)
    if ran and command.verb == "copy":
        why_copy = _copy_to_clipboard(command, frame)
        if why_copy:
            item.note = why_copy
            reporter.outcome(turn, command, verdict.action, False, why_copy)
            return
        item.note = COPY_NOTICE
    if ran:
        item.ran = True
        if guard is not None and _moves_focus(command):
            guard.retarget()  # a click/open may have brought another app forward
        if live.app_response == "observe":
            item.app_pending = started  # closed by the next observed frame
        else:
            item.app_ms = elapsed  # the executor waited for the app to answer
        reporter.outcome(turn, command, verdict.action, True, "")
    else:
        item.note = (
            live.explain() if live.explain is not None else "stopped mid-command (Esc twice)"
        )
        reporter.outcome(turn, command, verdict.action, False, item.note)


@dataclass
class _PseudoRejected:
    """A rejection the loop decides on its own (no Rust Rejected to hand)."""

    raw: str
    code: str
    message: str


def _unknown_element(
    turn: int, command: _core.Command, reporter: Reporter, started: float
) -> tuple[Dispatched, float]:
    """An element `#N` line that names an element the accessibility table lacks."""
    message = f"no accessibility element #{command.args['element']} on screen"
    pseudo = cast("_core.Rejected", _PseudoRejected(command.line, "unknown_element", message))
    reporter.command(turn, command, [])
    reporter.rejected(turn, pseudo)
    item = Dispatched(kind="rejected", line=command.line, code="unknown_element", message=message)
    _audit_item(item)
    return item, _ms(time.perf_counter() - started)


def _resolve_element_click(
    command: _core.Command,
    frame: Frame | None,
    app: str | None = None,
    elements_store: Any | None = None,
) -> tuple[_core.Command, str] | None:
    """`click #N` -> `(click X Y, element title)` (None when unknown).

    The title travels with the resolved click so the gate judges what the
    click hits (a `Send` button needs approval, a random label does not).
    """
    if frame is None:
        return None
    index = int(command.args["element"])
    table = _client_table(elements_store, frame)
    if table is not None:
        row = _client_row(index, table)
        if row is None:
            return None
        point = _client_centre(row, frame)
        if point is None:
            return None
        name = _row_name(row)
    else:
        from ..ax import element_table, resolve_element

        point = resolve_element(index, frame.width, frame.height, app=app)
        if point is None:
            return None
        name = ""
        try:
            rows = element_table(app=app)
        except Exception:
            rows = []
        if 1 <= index <= len(rows):
            name = rows[index - 1].title or ""
    args = command.args
    text = f"click {point[0]} {point[1]}"
    if args.get("button", "left") != "left":
        text += f" {args['button']}"
    count = int(args.get("count", 1))
    if count > 1:
        text += f" x{count}"
    parsed = _core.parse_line(text).command
    if parsed is None:
        return None
    return parsed, name


async def _consume_line(
    line: _core.Line,
    *,
    turn: int,
    reporter: Reporter,
    live: Live | None,
    frame: Frame | None,
    confirmations: bool,
    pointer: Pointer | None,
    frames_source: FrameSource | None,
    results: list[Dispatched],
    clocks: TurnClocks,
    privacy_app: str | None,
    line_attempts: dict[str, int],
    skip: list[bool],
    record: Callable[[Dispatched, float], None],
    extras: list[Frame] | None = None,
    tasks: TaskList | None = None,
    elements_store: Any | None = None,
) -> None:
    """Dispatch one parsed line of a reply.

    `skip[0]` becomes True after a rejected line or a `done` line: the rest of
    that reply is ignored (its later lines assumed the earlier one ran). A
    line written for the third time is skipped with a note — repeating the
    same action after two attempts is how a run gets stuck.

    `extras`: cropped frames (`inspect`) to attach to the next model turn.
    `tasks`: the run's task list for `task add|activate|done`.
    `elements_store`: the client's element tables (`None`: local AX only).
    """
    if skip[0]:
        return
    cmd = line.command
    if cmd is not None and cmd.verb == "type" and cmd.args.get("element") is not None:
        # `type #N "text"`: focus element #N with a click, then type the text.
        index = int(cmd.args["element"])
        point = _element_centre(index, frame, privacy_app, elements_store)
        if point is None:
            item = Dispatched(
                kind="rejected",
                line=cmd.line,
                code="unknown_element",
                message=f"no accessibility element #{index} on screen",
            )
            results.append(item)
            _audit_item(item)
            skip[0] = True
            return
        parts = cmd.line.split(" ", 2)
        type_text = f"type {parts[2]}" if len(parts) == 3 else ""
        click_line = _core.parse_line(f"click {point[0]} {point[1]}")
        type_line = _core.parse_line(type_text)
        for sub in (click_line, type_line):
            await _consume_line(
                sub,
                turn=turn,
                reporter=reporter,
                live=live,
                frame=frame,
                confirmations=confirmations,
                pointer=pointer,
                frames_source=frames_source,
                results=results,
                clocks=clocks,
                privacy_app=privacy_app,
                line_attempts=line_attempts,
                skip=skip,
                record=record,
                extras=extras,
                tasks=tasks,
                elements_store=elements_store,
            )
        return
    verb = cmd.verb if cmd is not None else None
    if verb is not None and verb not in ("say", "wait", "clear", "done"):
        seen = line_attempts.get(line.raw, 0) + 1
        line_attempts[line.raw] = seen
        if seen >= 3:
            item = Dispatched(
                kind="command",
                line=line.raw,
                verb=verb,
                note=(
                    "skipped: this exact line was already tried twice without "
                    "a change — use a different control or check the target"
                ),
            )
            results.append(item)
            _audit_item(item)
            return
    item, ms = await _dispatch(
        turn,
        line,
        reporter,
        live,
        frame,
        confirmations,
        pointer=pointer,
        source=frames_source,
        sink=results,
        privacy_app=privacy_app,
        extras=extras,
        tasks=tasks,
        elements_store=elements_store,
    )
    record(item, ms)
    if item.kind == "rejected" or item.verb == "done":
        skip[0] = True
    elif live is not None and item.kind == "command" and not item.ran:
        # A command that did not run (denied, confirmed and declined, failed,
        # stopped) ends the reply: the lines after it assume it happened.
        skip[0] = True


async def _dispatch(
    turn: int,
    line: _core.Line,
    reporter: Reporter,
    live: Live | None,
    frame: Frame | None,
    confirmations: bool = True,
    *,
    pointer: Pointer | None = None,
    source: FrameSource | None = None,
    sink: list[Dispatched] | None = None,
    privacy_app: str | None = None,
    extras: list[Frame] | None = None,
    tasks: TaskList | None = None,
    elements_store: Any | None = None,
) -> tuple[Dispatched, float]:
    """Turn one parsed line into a `Dispatched` (dry-run: report the event plan).

    `pointer`: the configured pointer lane. A `point "..."` line hands its
    instruction to the lane; every line the lane returns is dispatched through
    this same function, so it is gated, confirmed and executed like any other.
    `source`: a streaming frame source for the lane (None: the turn's
    screenshot). `sink`: where the lane's sub-line items go (they are commands
    of their own); the caller records the `point` item itself.
    `extras`: `inspect` appends its zoomed crop here for the next turn.
    `tasks`: the run's task list for `task add|activate|done`.
    `elements_store`: the client's element tables (`None`: local AX only).
    """
    started = time.perf_counter()
    if line.command is not None:
        command = line.command
        if command.verb in anchors.ELEMENT_DRAW_VERBS and command.args.get("element") is not None:
            # `box #4`, `circle #4`, `step 2 #4`, `answer #4 "..."`: anchored to
            # element #4 of the accessibility table, like `click #N`.
            resolved_draw = _resolve_element_draw(command, frame, privacy_app, elements_store)
            if resolved_draw is None:
                return _unknown_element(turn, command, reporter, started)
            command = resolved_draw
        elif command.verb == "point" and command.args.get("element") is not None:
            # `point #4 ["label"]`: show element #4 as a `label` on its centre.
            resolved_point = _resolve_element_point(command, frame, privacy_app, elements_store)
            if resolved_point is None:
                return _unknown_element(turn, command, reporter, started)
            command = resolved_point
        if command.verb == "point":
            events = list(command.events)
            reporter.command(turn, command, events)
            item = Dispatched(kind="command", line=command.line, verb="point", events=events)
            if pointer is None:
                item.note = (
                    "point is unavailable here: no pointer lane is configured — "
                    "use click/move/scroll lines instead"
                )
            elif frame is None:
                item.note = "point is unavailable here: no screenshot to show the pointer lane"
            else:
                await _point(
                    turn,
                    command,
                    item,
                    reporter,
                    live,
                    frame,
                    pointer,
                    confirmations,
                    source if source is not None else FixedFrames(frame),
                    sink if sink is not None else [],
                    privacy_app=privacy_app,
                    elements_store=elements_store,
                )
            if live is not None:
                reporter.outcome(turn, command, item.verdict or "allow", item.ran, item.note)
            _audit_item(item)
            return item, _ms(time.perf_counter() - started)
        target_name = ""
        if command.verb == "click" and command.args.get("element") is not None:
            resolved = _resolve_element_click(
                command, frame, app=privacy_app, elements_store=elements_store
            )
            if resolved is None:
                return _unknown_element(turn, command, reporter, started)
            command, target_name = resolved
        events = list(command.events)
        reporter.command(turn, command, events)
        item = Dispatched(kind="command", line=command.line, verb=command.verb, events=events)
        if command.verb in ("say", "done"):
            item.said = str(command.args.get("text", ""))
        if command.verb == "task" and tasks is not None:
            item.note = _task_feedback(command, tasks)
        if command.verb == "inspect":
            item.note = _inspect_region(command, frame, extras, privacy_app, elements_store)
        if command.verb == "copy" and live is None:
            args = command.args
            item.note = (
                f"dry run: nothing was copied (would copy {args['w']}x{args['h']} at "
                f"{args['x']},{args['y']} to the clipboard)"
            )
        if live is not None:
            _gate_and_run(turn, item, command, reporter, live, frame, confirmations, target_name)
    elif line.rejected is not None:
        rejected = line.rejected
        reporter.rejected(turn, rejected)
        item = Dispatched(
            kind="rejected",
            line=rejected.raw,
            code=rejected.code,
            message=rejected.message,
        )
    else:
        item = Dispatched(kind="ignored", line=line.raw)
    _audit_item(item)
    return item, _ms(time.perf_counter() - started)


async def _point(
    turn: int,
    command: _core.Command,
    item: Dispatched,
    reporter: Reporter,
    live: Live | None,
    frame: Frame,
    pointer: Pointer,
    confirmations: bool,
    source: FrameSource,
    sink: list[Dispatched],
    privacy_app: str | None = None,
    elements_store: Any | None = None,
) -> None:
    """Hand one instruction to the pointer lane; gate and run each line it returns."""
    instruction = str(command.args["text"])
    sub_index = 0

    async def dispatch(line: str) -> bool:
        nonlocal sub_index
        if live is not None and live.should_stop():
            return False
        parsed = _core.parse_line(line, width=frame.width, height=frame.height)
        # A pointer line is an ordinary command; it can never nest a `point`.
        if parsed.command is None or parsed.command.verb == "point":
            return False
        sub_index += 1
        sub, _ = await _dispatch(
            turn,
            parsed,
            reporter,
            live,
            frame,
            confirmations,
            sink=None,
            privacy_app=privacy_app,
            elements_store=elements_store,
        )
        sink.append(sub)
        if sub.kind != "command":
            return False
        if live is not None:
            return sub.verdict in ("allow", "confirm") and sub.ran
        return True

    result = await pointer.point(
        instruction,
        frames=source,
        dispatch=dispatch,
        should_stop=(live.should_stop if live is not None else (lambda: False)),
        # Dry-run: nothing changes on screen, so the lane stops at the first press.
        stop_after_press=live is None,
    )
    summary = result.summary()
    item.note = summary
    if live is not None:
        item.verdict = "allow"
        item.ran = result.status in ("done", "pressed")


async def _replay_routine(
    routine: Routine,
    *,
    turn: int,
    reporter: Reporter,
    live: Live | None,
    frame: Frame | None,
    capturer: Capturer | None,
    confirmations: bool,
    privacy_app: str | None = None,
    tasks: TaskList | None = None,
    elements_store: Any | None = None,
) -> tuple[str, int, list[Dispatched], float]:
    """Walk a saved routine's steps against the current screen.

    Returns ``(status, completed, items, dispatch_ms)``: ``"done"`` when every
    step was dispatched, ``"blocked"`` when a step no longer resolves (hand
    off to the planner), ``"refused"`` when a rejection, a gate refusal, a
    declined confirmation or the kill switch ended the run.
    """
    items: list[Dispatched] = []
    elapsed = 0.0
    current = frame
    for index, step in enumerate(routine.steps):
        if index > 0 and live is not None and capturer is not None:
            # Live: let the UI settle, then resolve the next step on a fresh frame.
            time.sleep(0.35)
            try:
                fresh = capturer.grab()
            except CaptureTimeout:
                fresh = None
            if fresh is not None:
                current = fresh
                reporter.frame(turn, current)
        if current is None:
            return "blocked", index, items, elapsed
        table = _client_table(elements_store, current)
        rows: list[Any]
        screen: tuple[int, int]
        if table is not None:
            from ..elstore import table_rows

            rows = list(table_rows(table))
            screen = (current.width, current.height)
        else:
            from ..ax import element_table
            from ..capture import display_size

            rows = list(element_table(app=privacy_app))
            screen = display_size()
        lines = plan_step(
            step,
            routine.request,
            rows,
            current.width,
            current.height,
            screen,
        )
        if lines is None:
            return "blocked", index, items, elapsed
        for text_line in lines:
            line = _core.parse_line(text_line, width=current.width, height=current.height)
            item, ms = await _dispatch(
                turn,
                line,
                reporter,
                live,
                current,
                confirmations,
                privacy_app=privacy_app,
                tasks=tasks,
                elements_store=elements_store,
            )
            item.dispatch_ms = ms
            elapsed += ms
            items.append(item)
            if item.kind != "command":
                return "refused", index + 1, items, elapsed
            if live is not None and (item.verdict not in ("allow", "confirm") or not item.ran):
                return "refused", index + 1, items, elapsed
        if live is not None and live.should_stop():
            return "refused", index + 1, items, elapsed
    return "done", len(routine.steps), items, elapsed


def _line_record(item: Dispatched) -> dict[str, Any]:
    record: dict[str, Any] = {"kind": item.kind, "line": item.line}
    if item.verb is not None:
        record["verb"] = item.verb
    if item.code is not None:
        record["code"] = item.code
    if item.verdict:
        record["verdict"] = item.verdict
    if item.kind == "command":
        record["ran"] = "true" if item.ran else "false"
    # History fields: plain text, success, and this line's share of the clocks.
    record["text"] = describe_command(item.line)
    record["ok"] = item.kind == "command" and (not item.verdict or item.ran)
    record["act_ms"] = round(item.dispatch_ms, 3)
    record["app_ms"] = round(item.app_ms, 3)
    if item.waited_ms > 0:
        record["waited_ms"] = round(item.waited_ms, 3)
    if item.note:
        record["note"] = item.note
    if item.said:
        record["said"] = item.said
    return record


def sends_keys(command: _core.Command) -> bool:
    """A line whose input goes to the app with keyboard focus: type, press
    and holding a key (`release` is left out — letting go must always work)."""
    if command.verb in ("type", "press"):
        return True
    return command.verb == "hold" and command.args.get("key") != "mouse"


def _moves_focus(command: _core.Command) -> bool:
    """A line after which keyboard focus may be somewhere else."""
    return command.verb in ("click", "double", "drag", "open", "type", "press")


def _held_inputs(results: Sequence[Dispatched]) -> list[str]:
    """Keys or the mouse a run left held: a `hold X` with no `release X`/`all`."""
    held: set[str] = set()
    for item in results:
        if item.kind != "command" or not item.ran:
            continue
        parts = item.line.strip().split()
        if len(parts) < 2:
            continue
        if parts[0] == "hold":
            held.add(parts[1])
        elif parts[0] == "release":
            if parts[1] == "all":
                held.clear()
            else:
                held.discard(parts[1])
    return sorted(held)


def _let_go(dispatched: Sequence[Dispatched], live: Live | None) -> None:
    """Release whatever the run left held (a key, a mouse button) when it ends — also
    after a stop: a held key would keep typing into whatever comes next."""
    if live is None:
        return
    held = _held_inputs(dispatched)
    if not held:
        return
    release = _core.parse_line("release all").command
    if release is None:
        return
    try:
        live.execute(release, None, live.should_stop)
    except Exception:
        return
    audit("release", source="plan", held=held)


async def run_task(
    task: str,
    *,
    provider: Provider,
    max_turns: int = 8,
    max_tokens: int = 600,
    emit: Emit | None = None,
    reporter: Reporter | None = None,
    telemetry: Telemetry | None = None,
    capturer: Capturer | None = None,
    live: Live | None = None,
    mode: str = "dry-run",
    confirmations: bool = True,
    routine: Routine | None = None,
    memory: str = "",
    notes: Mapping[str, str] | None = None,
    pointer: Pointer | None = None,
    elements: bool = False,
    privacy_app: str | None = None,
    privacy_box: tuple[int, int, int, int] | None = None,
    elements_store: Any | None = None,
    max_seconds: float = 120.0,
    decider: object | None = None,
) -> RunResult:
    """Plan one task until the model writes `done` (or a stop).

    `memory` (the user's recent tasks/preferences) and `notes` (per-app notes,
    matched to the frontmost app when the task starts) reach the planner prompt
    as labelled, untrusted context only — never the run log, never the gate.

    `pointer` (a configured pointer lane, e.g. dexter): the planner may write
    `point "..."`; every line the lane returns goes through the gate like any
    other command. Without one, `point` lines report that the lane is off and
    the planner falls back to click/move lines.

    `privacy_app` pins accessibility reads (the element table, `#N` resolution)
    to that bundle id. `privacy_box` (frame pixels) is the frame guard: a
    screenshot with content lit outside the target's box is never shown to the
    model and ends the run (`stop="privacy"`).

    `elements_store` (an `opendive.elstore.ElementStore`): the client's own
    accessibility tables (`ax.elements`), in frame pixels. When it holds a
    table for the turn's frame, `#N` resolution, the prompt table, `inspect`
    and saved routines use it and never the local reader in `opendive.ax`;
    otherwise the local reader is used unchanged (None = local only).
    """
    if reporter is None:
        reporter = TextReporter(emit or print)
    audit("task", source="plan", task=task, provider=provider.name, mode=mode)
    history: list[Message] = []
    dispatched: list[Dispatched] = []
    stop = "max_turns"
    turns = 0
    empty_retries = 0
    prose_retries = 0
    done_refusals = 0
    refused_streak = 0
    started_at = time.perf_counter()
    line_attempts: dict[str, int] = {}
    confirmed_lines: list[str] = []
    next_frame: Frame | None = None
    #: The run's task list: the task itself is #1 (active); `task add|activate|done`
    #: lines edit it and report back what happened.
    task_list = TaskList()
    if task.strip():
        task_list.add(task, activate=True)
    #: Zoomed crops from `inspect` lines, attached to the next model turn.
    pending_images: list[Frame] = []
    #: Whether the last screen-changing command visibly changed the screen
    #: (None: no such command has been checked yet), and which line it was.
    last_change: bool | None = None
    last_mutating_line = ""
    frames_source = pointer_source(capturer) if pointer is not None else None
    # Brain-executor app response: set when a live command is posted, closed by
    # the next observed frame (`Live.app_response == "observe"`).
    app_pending: float | None = None

    def _record(item: Dispatched, ms: float, results: list[Dispatched], clocks: TurnClocks) -> None:
        nonlocal app_pending
        item.dispatch_ms = ms
        results.append(item)
        clocks.dispatch_ms += ms
        if item.app_pending is not None:
            app_pending = item.app_pending

    hints: list[str] = []
    if pointer is not None:
        from ..brain.prompt import pointer_hint

        hints.append(pointer_hint())
    else:
        hints.append(
            "The pointer lane is off here: never write `point` lines — "
            "use click, move, scroll or press lines."
        )
    if memory:
        from ..memory import memory_hint

        memory_text = memory_hint(memory)
        if memory_text:
            hints.append(memory_text)
    if notes:
        from ..app_notes import hint_for
        from ..ax import frontmost_app

        note_hint = hint_for(frontmost_app(), notes)
        if note_hint:
            hints.append(note_hint)

    reporter.start(task=task, provider=provider.name, live=live is not None)

    for turn in range(1, max_turns + 1):
        turns = turn
        clocks = TurnClocks()
        chunks: list[str] = []
        results: list[Dispatched] = []

        reporter.turn(turn)

        frame: Frame | None = None
        grabbed = False
        if next_frame is not None:
            frame, next_frame = next_frame, None
        if frame is None and capturer is not None:
            observe_started = time.perf_counter()
            try:
                frame = capturer.grab()
            except CaptureTimeout as exc:
                print(f"screen: {exc} — continuing without a screenshot", file=sys.stderr)
                frame = None
            except PrivacyBlocked:
                stop = "privacy"
                break
            clocks.observe_ms = _ms(time.perf_counter() - observe_started)
            if app_pending is not None:
                # The app had until this observation to react (brain executor).
                clocks.app_ms += _ms(time.perf_counter() - app_pending)
                app_pending = None
            grabbed = frame is not None
        if frame is not None and privacy_box is not None:
            frac = _lit_outside(frame.jpeg, privacy_box)
            if frac > privacy.MAX_LIT_OUTSIDE:
                print(
                    f"screen: frame shows content outside the private app ({frac:.1%} lit); "
                    "refusing to continue",
                    file=sys.stderr,
                )
                stop = "privacy"
                break
        if grabbed and frame is not None:
            reporter.frame(turn, frame)
        if time.perf_counter() - started_at > max_seconds:
            stop = "timeout"
            break
        if turn == 1:
            turn_hints = list(hints)
            if elements:
                table = _client_table(elements_store, frame)
                if table is not None:
                    table_lines = "\n".join(table.lines())
                else:
                    from ..ax import table_text

                    size = (frame.width, frame.height) if frame is not None else None
                    table_lines = table_text(app=privacy_app, frame_size=size)
                if table_lines:
                    from ..brain.prompt import fence_untrusted

                    turn_hints.append(
                        fence_untrusted(
                            table_lines,
                            label=(
                                "Accessibility elements of the front window "
                                '(refer with `click #N`, type #N "text")'
                            ),
                        )
                    )
            history.append(
                Message(
                    "user",
                    user_message(task, frame, dry_run=live is None, mode=mode, hints=turn_hints)
                    + f"\n\nTurn 1 of {max_turns}.",
                )
            )

        parser = (
            _core.LineParser(width=frame.width, height=frame.height)
            if frame is not None
            else _core.LineParser()
        )

        skip = [False]  # set after a rejected line or after `done`
        record = partial(_record, results=results, clocks=clocks)
        turn_images: list[Frame] = []  # `inspect` crops for the next turn's request

        # Saved routine (`run <name>`): replay the element-addressed steps
        # without a model call. A step that no longer resolves hands the task
        # to the planner; a rejection, refusal or stop ends the run.
        routine_refused: str | None = None
        routine_finished = False
        if turn == 1 and routine is not None:
            status, completed, replay_items, replay_ms = await _replay_routine(
                routine,
                turn=turn,
                reporter=reporter,
                live=live,
                frame=frame,
                capturer=capturer,
                confirmations=confirmations,
                privacy_app=privacy_app,
                tasks=task_list,
                elements_store=elements_store,
            )
            results.extend(replay_items)
            clocks.dispatch_ms += replay_ms
            if status == "blocked":
                history.append(Message("user", handoff(routine, completed)))
            elif status == "refused":
                routine_refused = (
                    "stopped" if live is not None and live.should_stop() else "routine_refused"
                )
            else:
                done_line = _core.parse_line(
                    'done "saved routine finished"',
                    width=frame.width if frame is not None else None,
                    height=frame.height if frame is not None else None,
                )
                item, ms = await _dispatch(
                    turn,
                    done_line,
                    reporter,
                    live,
                    frame,
                    confirmations,
                    pointer=pointer,
                    source=frames_source,
                    sink=results,
                    privacy_app=privacy_app,
                    tasks=task_list,
                    elements_store=elements_store,
                )
                _record(item, ms, results, clocks)
                routine_finished = True

        # Instant commands (scroll down, next tab, zoom in, press …, type …,
        # open …) run without a model call; everything else goes to the model.
        instant_line: _core.Line | None = None
        instant_item: Dispatched | None = None
        if turn == 1 and routine is None:
            phrase = _core.parse_phrase(
                task,
                width=frame.width if frame is not None else 0,
                height=frame.height if frame is not None else 0,
            )
            if phrase is not None:
                for line in parser.feed(phrase.line + "\n"):
                    instant_line = line

        request: list[Message] = [Message("system", system_prompt()), *history]
        if frame is not None:
            last = request[-1]
            crops = tuple(extra.jpeg for extra in pending_images)
            request[-1] = Message(
                last.role,
                last.content,
                images=(frame.jpeg, *crops),
                size=(frame.width, frame.height),
            )
            pending_images.clear()
        elif pending_images:
            last = request[-1]
            request[-1] = Message(
                last.role,
                last.content,
                images=tuple(extra.jpeg for extra in pending_images),
            )
            pending_images.clear()

        guard = StreamGuard()
        if routine_finished:
            reply = ""
        elif instant_line is not None:
            item, ms = await _dispatch(
                turn,
                instant_line,
                reporter,
                live,
                frame,
                confirmations,
                pointer=pointer,
                source=frames_source,
                sink=results,
                privacy_app=privacy_app,
                tasks=task_list,
                elements_store=elements_store,
            )
            _record(item, ms, results, clocks)
            instant_item = item
            reply = instant_line.raw
        else:
            for attempt in range(2):
                started = time.perf_counter()
                first_token_at: float | None = None
                last_token_at: float | None = None
                chunks.clear()
                guard = StreamGuard()
                try:
                    async for raw in provider.stream(request, max_tokens=max_tokens):
                        delta = guard.feed(raw)
                        if not delta:
                            continue
                        now = time.perf_counter()
                        if first_token_at is None:
                            first_token_at = now
                            clocks.transport_ms = _ms(now - started)
                        last_token_at = now
                        chunks.append(delta)
                        for line in parser.feed(delta):
                            await _consume_line(
                                line,
                                turn=turn,
                                reporter=reporter,
                                live=live,
                                frame=frame,
                                confirmations=confirmations,
                                pointer=pointer,
                                frames_source=frames_source,
                                results=results,
                                clocks=clocks,
                                privacy_app=privacy_app,
                                line_attempts=line_attempts,
                                skip=skip,
                                record=record,
                                extras=turn_images,
                                tasks=task_list,
                                elements_store=elements_store,
                            )
                    for line in parser.flush() if guard.diverged is None else []:
                        await _consume_line(
                            line,
                            turn=turn,
                            reporter=reporter,
                            live=live,
                            frame=frame,
                            confirmations=confirmations,
                            pointer=pointer,
                            frames_source=frames_source,
                            results=results,
                            clocks=clocks,
                            privacy_app=privacy_app,
                            line_attempts=line_attempts,
                            skip=skip,
                            record=record,
                            extras=turn_images,
                            tasks=task_list,
                            elements_store=elements_store,
                        )
                except ProviderError:
                    # One blip retry, only when nothing from this turn ran yet,
                    # so a retried stream can never execute a line twice.
                    if attempt == 1 or results:
                        raise
                    time.sleep(0.5)
                    parser = (
                        _core.LineParser(width=frame.width, height=frame.height)
                        if frame is not None
                        else _core.LineParser()
                    )
                    continue
                if first_token_at is not None and last_token_at is not None:
                    clocks.inference_ms = _ms(last_token_at - first_token_at)
                reply = "".join(chunks)
                break

        if turn_images:
            pending_images.extend(turn_images)

        commands = [r for r in results if r.kind == "command"]
        rejected = [r for r in results if r.kind == "rejected"]
        done_item = next((r for r in commands if r.verb == "done"), None)
        mutating_lines = [r.line for r in commands if r.verb in MUTATING_VERBS and r.ran]
        # Settle: after an action that changes the screen, give the screen up
        # to 1.5 s to change and carry that frame into the next turn. A `done`
        # written after an action that visibly changed nothing is refused —
        # the action probably missed its target.
        changed_frame: Frame | None = None
        privacy_stop = False
        if capturer is not None and mutating_lines and live is not None:
            try:
                changed_frame = _wait_for_change(capturer, frame)
            except PrivacyBlocked:
                privacy_stop = True
            else:
                last_change = changed_frame is not None
                last_mutating_line = mutating_lines[-1]
        instant_failed = (
            instant_line is not None
            and live is not None
            and (instant_item is None or instant_item.kind != "command" or not instant_item.ran)
        )
        finished = (done_item is not None or instant_line is not None) and not instant_failed
        done_refused = ""
        if (
            finished
            and live is not None
            and capturer is not None
            and last_change is False
            and done_refusals < 2
        ):
            done_refusals += 1
            finished = False
            done_refused = (
                f"No visible screen change after `{last_mutating_line}` — the action "
                "probably missed its target. Look at the screenshot, check where it "
                "landed (find is available) and try another control, or write "
                'done "..." only when the screen really shows the result.'
            )
        if finished and live is not None and done_item is not None and decider is not None:
            verdict = await judge(
                decider, "step_done", _done_context(task, done_item.line, frame, results)
            )
            if verdict is False and done_refusals < 2:
                done_refusals += 1
                finished = False
                done_refused = (
                    "The done check did not accept that the task is finished yet: look "
                    "at the screenshot, finish what is still missing, then write done again."
                )
        if changed_frame is not None:
            next_frame = changed_frame
        stream_note = (
            f"The model's reply stream restarted with different lines ({guard.diverged}) — "
            "this turn was cut short. Look at the screenshot and plan again."
            if guard.diverged is not None
            else ""
        )

        feedback = ""
        if not finished and reply.strip() and (commands or rejected):
            started = time.perf_counter()
            feedback = feedback_message(results, dry_run=live is None)
            clocks.feedback_ms = _ms(time.perf_counter() - started)
        if (
            decider is not None
            and live is not None
            and not finished
            and commands
            and done_item is None
        ):
            replan = await judge(
                decider, "needs_replan", _done_context(task, commands[-1].line, frame, results)
            )
            if replan:
                feedback = (
                    feedback + "\n\nThe screen may not show what the plan expected — look at the "
                    "screenshot and plan again from here."
                ).strip()
        if done_refused:
            feedback = (feedback + "\n\n" + done_refused).strip()
        if stream_note:
            feedback = (feedback + "\n\n" + stream_note).strip()
        if live is not None:
            confirmed_lines.extend(
                r.line for r in commands if r.verb not in ("say", "done") and r.ran
            )
            if feedback and confirmed_lines:
                feedback += "\n\nAlready ran (do not repeat unless needed): " + "; ".join(
                    confirmed_lines[-12:]
                )
        if feedback and notes:
            from ..app_notes import hint_for
            from ..ax import frontmost_app

            note_hint = hint_for(frontmost_app(), notes)
            if note_hint:
                feedback += "\n\n" + note_hint
        if feedback and turn < max_turns:
            feedback += f"\n\nTurn {turn + 1} of {max_turns}."

        # Three turns whose commands were all refused, denied or failed in a
        # row: the run is stuck — stop instead of burning the rest of max_turns.
        command_items = [r for r in commands if r.verb not in ("say", "done", "wait", "clear")]
        if live is not None and (command_items or rejected) and not finished:
            if any(r.ran for r in command_items):
                refused_streak = 0
            else:
                refused_streak += 1

        if telemetry is not None:
            clocks.app_ms += sum(r.app_ms for r in results)
            telemetry.turn(
                turn=turn,
                clocks=clocks.as_dict(),
                lines=[_line_record(r) for r in results],
            )

        dispatched.extend(results)

        if privacy_stop:
            stop = "privacy"
            break
        if routine_refused is not None:
            stop = routine_refused
            break
        if live is not None and live.should_stop():
            stop = "stopped"
            break
        if instant_failed:
            # An instant command that was refused, declined or failed is not a
            # finished task.
            stop = "failed"
            break
        if finished:
            stop = "done"
            break
        if refused_streak >= 3:
            stop = "stuck"
            break
        if not reply.strip():
            # Providers occasionally return an empty reply mid-plan; nudge once.
            if empty_retries == 0 and turn < max_turns:
                empty_retries += 1
                history.append(
                    Message(
                        "user",
                        "Your last reply was empty. Continue: write the next command line, "
                        'or done "..." if the task is finished.',
                    )
                )
                continue
            stop = "empty_reply"
            break
        if not commands and not rejected:
            # A prose-only reply: nudge the model back to command lines once.
            if prose_retries == 0 and turn < max_turns:
                prose_retries += 1
                history.append(Message("assistant", reply))
                history.append(
                    Message(
                        "user",
                        "Your last reply had no valid command lines. Reply with command "
                        'lines only (one per line), or done "..." if the task is finished.',
                    )
                )
                continue
            stop = "no_commands"
            break
        history.append(Message("assistant", reply))
        history.append(Message("user", feedback))

    _let_go(dispatched, live)

    if telemetry is not None:
        telemetry.finish(
            turns=turns,
            stop=stop,
            mode=mode,
            provider=provider.name,
            duration_ms=_ms(time.perf_counter() - started_at),
        )

    command_count = sum(1 for item in dispatched if item.kind == "command")
    rejected_count = sum(1 for item in dispatched if item.kind == "rejected")
    reporter.finish(stop=stop, turns=turns, commands=command_count, rejected=rejected_count)
    audit(
        "run",
        source="plan",
        task=task,
        provider=provider.name,
        stop=stop,
        turns=turns,
        commands=command_count,
        rejected=rejected_count,
    )

    return RunResult(
        task=task, provider=provider.name, turns=turns, stop=stop, dispatched=dispatched
    )
