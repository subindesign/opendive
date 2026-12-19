"""P3.x: inspect / copy / task / point #N and element-anchored drawings."""

from __future__ import annotations

import io
from collections.abc import AsyncIterator, Callable

import pytest
from opendive import _core, ax, capture, imageops
from opendive.act import clipboard
from opendive.brain import anchors
from opendive.brain.loop import COPY_NOTICE, Live, run_task
from opendive.brain.report import TextReporter
from opendive.brain.tasklist import Task, TaskList
from opendive.capture import Frame
from opendive.providers.base import Message
from opendive.providers.fake import FakeProvider
from opendive.safety.gate import check as gate_check
from PIL import Image


def _frame(width: int = 200, height: int = 160) -> Frame:
    image = Image.new("RGB", (width, height), (20, 40, 80))
    for x in range(0, width, 10):
        for y in range(0, min(height, 10)):
            image.putpixel((x, y), (200, 100, 50))
    buffer = io.BytesIO()
    image.save(buffer, format="JPEG", quality=90)
    return Frame(jpeg=buffer.getvalue(), width=width, height=height, captured_at=0.0)


class _FixedCapturer:
    def __init__(self, frame: Frame) -> None:
        self.frame = frame

    def grab(self) -> Frame:
        return self.frame

    def close(self) -> None:
        return None


class _YesReporter(TextReporter):
    """Silent reporter that answers every confirmation yes."""

    def __init__(self) -> None:
        super().__init__(lambda _: None)

    def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool:
        del turn, command, verdict
        return True


class _Recorder:
    def __init__(self) -> None:
        self.lines: list[str] = []
        self.seen: list[list[Message]] = []

    def emit(self, line: str) -> None:
        self.lines.append(line)


class _WatchingProvider:
    """Wraps a provider and remembers the messages every stream call saw."""

    name = "watching"

    def __init__(self, provider: FakeProvider, recorder: _Recorder) -> None:
        self._provider = provider
        self._recorder = recorder

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        self._recorder.seen.append(list(messages))
        return self._provider.stream(messages, max_tokens=max_tokens)


def _executor(ran: list[str]) -> Callable[[_core.Command, Frame | None, Callable[[], bool]], bool]:
    def execute(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        del frame, should_stop
        ran.append(command.line)
        return True

    return execute


# --- the Rust grammar through the binding ------------------------------------


def test_new_verbs_parse_through_the_binding() -> None:
    parsed: dict[str, tuple[str, dict[str, object]]] = {
        "inspect 10 20 300 200": ("inspect", {"x": 10, "y": 20, "w": 300, "h": 200}),
        "copy 10 20 300 200": ("copy", {"x": 10, "y": 20, "w": 300, "h": 200}),
        'task add "write it"': ("task", {"op": "add", "text": "write it"}),
        "task activate 3": ("task", {"op": "activate", "id": 3}),
        "task done 3": ("task", {"op": "done", "id": 3}),
        'point #4 "here"': ("point", {"element": 4, "label": "here"}),
        'el_point #4 "here"': ("point", {"element": 4, "label": "here"}),
        'box #4 "Save" color=red': (
            "box",
            {"element": 4, "label": "Save", "color": "red"},
        ),
        'circle #4 "here"': ("circle", {"element": 4, "label": "here"}),
        'step 2 #4 "Then"': ("step", {"n": 2, "element": 4, "label": "Then"}),
        'label #4 "here"': ("label", {"element": 4, "text": "here"}),
        'answer #4 "done"': ("answer", {"element": 4, "text": "done"}),
    }
    for line, (verb, args) in parsed.items():
        result = _core.parse_line(line, width=1000, height=1000)
        assert result.command is not None, line
        assert result.command.verb == verb, line
        assert result.command.args == args, line
        # no OS input events: brain-side or overlay-only
        assert result.command.events == [], line
        again = _core.parse_line(result.command.line, width=1000, height=1000).command
        assert again is not None and again.line == result.command.line, line
    assert _core.MIN_COPY_PX == 8
    assert _core.MAX_TASK_CHARS == 2_000


def test_new_verbs_are_allowed_without_a_risk_question() -> None:
    """None of these is in CHECK_VERBS (copy confirms)."""
    lines = [
        "inspect 10 10 100 100",
        "copy 10 10 100 100",
        'task add "write the report"',
        "task activate 2",
        "task done 2",
        'point #4 "here"',
        'box #4 "Save"',
        "circle #4",
        'step 2 #4 "Then"',
        'answer #4 "done"',
    ]
    for line in lines:
        command = _core.parse_line(line, width=500, height=500).command
        assert command is not None, line
        verdict = gate_check(command)
        if line.startswith("copy"):
            # copy replaces the clipboard: a confirmation, never a risk question.
            assert verdict.action == "confirm" and verdict.code == "confirm_copy", line
            assert not verdict.wants_risk, line
        else:
            assert verdict.action == "allow", line
            assert verdict.code == "ok", line
            assert not verdict.wants_risk, line


# --- anchors: element-anchored lines -----------------------------------------


def _command(line: str, width: int = 200, height: int = 160) -> _core.Command:
    command = _core.parse_line(line, width=width, height=height).command
    assert command is not None, line
    return command


def test_anchored_draw_lines_use_the_elements_rectangle() -> None:
    rect = (30, 20, 80, 30)
    cases = {
        'box #4 "Save" color=red': 'box 30 20 80 30 "Save" color=red',
        "highlight #4": "highlight 30 20 80 30",
        'ellipse #4 "e"': 'ellipse 30 20 80 30 "e"',
        'circle #4 "c"': 'circle 70 35 40 "c"',
        'step 2 #4 "Then"': 'step 2 70 35 "Then"',
        'label #4 "here"': 'label 70 35 "here"',
        'card #4 "note"': 'card 70 35 "note"',
        'answer #4 "done"': 'answer 70 35 "done"',
    }
    for line, expected in cases.items():
        resolved = anchors.anchored_line(_command(line), rect, 200, 160)
        assert resolved == expected, line
        reparsed = _core.parse_line(resolved, width=200, height=160).command
        assert reparsed is not None and reparsed.line == expected, line


def test_anchored_arrow_points_from_outside_the_element_to_its_centre() -> None:
    resolved = anchors.anchored_line(_command('arrow #4 "go"'), (30, 20, 80, 30), 200, 160)
    # left of the element is off frame, so the arrow starts on its right
    assert resolved == 'arrow 150 35 70 35 "go"'
    reparsed = _core.parse_line(resolved, width=200, height=160).command
    assert reparsed is not None and reparsed.verb == "arrow"


def test_anchored_line_ignores_coordinate_commands_and_tiny_frames() -> None:
    assert anchors.anchored_line(_command('box 1 1 5 5 "x"'), (30, 20, 80, 30), 200, 160) is None
    assert anchors.anchored_line(_command("box #4"), (0, 0, 0, 0), 200, 160) is None
    # a full-frame element still has one pixel beside its centre for the arrow
    assert anchors.anchored_line(_command("arrow #4"), (0, 0, 200, 160), 200, 160) == (
        "arrow 99 80 100 80"
    )


def test_element_rect_maps_screen_points_into_the_frame_and_clips() -> None:
    row = ax.Element(4, "AXButton", "Save", 30, 20, 80, 30)
    assert anchors.element_rect(row, 200, 160, (200, 160)) == (30, 20, 80, 30)
    # 2x frame scale: screen points double
    assert anchors.element_rect(row, 400, 320, (200, 160)) == (60, 40, 160, 60)
    # partially off frame: clipped
    edge = ax.Element(5, "AXButton", "Edge", -10, -10, 50, 50)
    assert anchors.element_rect(edge, 200, 160, (200, 160)) == (0, 0, 40, 40)
    # entirely outside the frame: not on the screenshot
    away = ax.Element(6, "AXButton", "Away", 300, 300, 20, 20)
    assert anchors.element_rect(away, 200, 160, (200, 160)) is None
    assert anchors.element_rect(row, 0, 160, (200, 160)) is None
    assert anchors.element_rect(row, 200, 160, (0, 0)) is None


def test_element_labels_and_point_lines_fall_back_to_title_or_role() -> None:
    assert anchors.element_label(ax.Element(1, "AXButton", "Save", 0, 0, 1, 1)) == "Save"
    assert anchors.element_label(ax.Element(1, "AXButton", "  ", 0, 0, 1, 1)) == "button"
    assert anchors.element_label(ax.Element(1, "AXTextField", "", 0, 0, 1, 1)) == "textfield"
    line = anchors.point_line((70, 35), 'the "Apply" button')
    assert line == 'label 70 35 "the \\"Apply\\" button"'
    command = _core.parse_line(line, width=200, height=160).command
    assert command is not None and command.verb == "label"
    assert command.args["text"] == 'the "Apply" button'
    assert anchors.point_line((1, 2), "  ") == 'label 1 2 "here"'


# --- task list ----------------------------------------------------------------


def test_task_list_state_transitions() -> None:
    tasks = TaskList()
    first = tasks.add("open Safari")
    assert first == Task(1, "open Safari", "active")
    second = tasks.add("search the weather")
    assert second == Task(2, "search the weather", "queued")
    activated = tasks.activate(2)
    assert activated == Task(2, "search the weather", "active")
    assert tasks.get(1) == Task(1, "open Safari", "queued")
    done = tasks.done(1)
    assert done == Task(1, "open Safari", "done")
    assert tasks.active() == tasks.get(2)
    assert tasks.activate(99) is None
    assert tasks.done(99) is None
    assert [task.id for task in tasks.list()] == [1, 2]
    assert tasks.summary() == "#2 [active] search the weather"
    # the first task added when none is active becomes active
    fresh = TaskList()
    assert fresh.add("one").status == "active"
    assert fresh.done(1) == Task(1, "one", "done")
    assert fresh.add("two").status == "active"


# --- imageops: inspect zoom and copy PNG -------------------------------------


def test_inspect_zoom_crops_and_upscales_the_region() -> None:
    zoomed = imageops.inspect_zoom(_frame(200, 160), 10, 10, 60, 40)
    assert zoomed is not None
    jpeg, width, height = zoomed
    assert (width, height) == (240, 160)  # 4x, under the 640 px cap
    image = Image.open(io.BytesIO(jpeg))
    assert image.format == "JPEG" and image.size == (240, 160)


def test_inspect_zoom_clamps_and_refuses_empty_or_broken_frames() -> None:
    frame = _frame(200, 160)
    clamped = imageops.inspect_zoom(frame, 150, 120, 200, 200)
    assert clamped is not None
    jpeg, width, height = clamped
    assert Image.open(io.BytesIO(jpeg)).size == (width, height) == (200, 160)
    assert imageops.inspect_zoom(frame, 500, 500, 50, 50) is None
    bad = Frame(jpeg=b"not a jpeg", width=100, height=100, captured_at=0.0)
    assert imageops.inspect_zoom(bad, 0, 0, 10, 10) is None


def test_copy_png_returns_the_region_as_png() -> None:
    copied = imageops.copy_png(_frame(200, 160), 10, 20, 50, 40)
    assert copied is not None
    png, width, height = copied
    assert (width, height) == (50, 40)
    image = Image.open(io.BytesIO(png))
    assert image.format == "PNG" and image.size == (50, 40)
    assert imageops.copy_png(_frame(200, 160), 500, 500, 50, 40) is None
    # a one-pixel sliver clipped at the right edge is not a picture
    assert imageops.copy_png(_frame(200, 160), 199, 0, 50, 40) is None


# --- the loop: element-anchored draw and point #N -----------------------------


@pytest.mark.asyncio
async def test_element_anchored_draw_resolves_to_the_element_rectangle(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        ax,
        "element_table",
        lambda *a, **k: [
            ax.Element(1, "AXButton", "Cancel", 0, 0, 10, 10),
            ax.Element(2, "AXButton", "Save", 30, 20, 80, 30),
        ],
    )
    monkeypatch.setattr(capture, "display_size", lambda: (200, 160))
    provider = FakeProvider(
        "fake:drawel",
        ['box #2 "Save"\ncircle #2\nstep 3 #2 "Next"\nanswer #2 "done"\n', 'done "ok"\n'],
    )
    result = await run_task(
        "t", provider=provider, emit=lambda _: None, capturer=_FixedCapturer(_frame())
    )
    assert result.stop == "done"
    lines = [item.line for item in result.dispatched if item.kind == "command"]
    assert 'box 30 20 80 30 "Save"' in lines
    assert "circle 70 35 40" in lines
    assert 'step 3 70 35 "Next"' in lines
    assert 'answer 70 35 "done"' in lines


@pytest.mark.asyncio
async def test_element_anchored_draw_rejects_an_unknown_element(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(ax, "element_table", lambda *a, **k: [])
    provider = FakeProvider("fake:nodraw", ["box #4\n", 'done "ok"\n'])
    result = await run_task(
        "t", provider=provider, emit=lambda _: None, capturer=_FixedCapturer(_frame())
    )
    first = result.dispatched[0]
    assert first.kind == "rejected"
    assert first.code == "unknown_element"
    assert first.message is not None and "no accessibility element #4" in first.message


@pytest.mark.asyncio
async def test_element_anchored_draw_without_a_screenshot_is_rejected() -> None:
    provider = FakeProvider("fake:noframe", ["box #4\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, emit=lambda _: None)
    assert result.dispatched[0].kind == "rejected"
    assert result.dispatched[0].code == "unknown_element"


@pytest.mark.asyncio
async def test_point_element_becomes_a_label_on_the_element_centre(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(ax, "resolve_element", lambda *a, **k: (70, 35))
    monkeypatch.setattr(
        ax,
        "element_table",
        lambda *a, **k: [ax.Element(4, "AXButton", "Save", 30, 20, 80, 30)],
    )
    provider = FakeProvider("fake:elp", ['point #4\npoint #4 "click it"\n', 'done "ok"\n'])
    result = await run_task(
        "t", provider=provider, emit=lambda _: None, capturer=_FixedCapturer(_frame())
    )
    lines = [item.line for item in result.dispatched if item.kind == "command"]
    assert 'label 70 35 "Save"' in lines
    assert 'label 70 35 "click it"' in lines
    labels = [item for item in result.dispatched if item.kind == "command" and item.verb == "label"]
    assert len(labels) == 2
    assert all(item.events == [] for item in labels)


@pytest.mark.asyncio
async def test_point_element_with_no_table_is_rejected(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(ax, "resolve_element", lambda *a, **k: None)
    provider = FakeProvider("fake:elp2", ["point #9\n", 'done "ok"\n'])
    result = await run_task(
        "t", provider=provider, emit=lambda _: None, capturer=_FixedCapturer(_frame())
    )
    first = result.dispatched[0]
    assert first.kind == "rejected"
    assert first.code == "unknown_element"


# --- the loop: inspect ---------------------------------------------------------


@pytest.mark.asyncio
async def test_inspect_attaches_a_zoomed_crop_to_the_next_turn(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(ax, "element_table", lambda *a, **k: [])
    recorder = _Recorder()
    provider = _WatchingProvider(
        FakeProvider("fake:inspect", ["inspect 10 10 60 40\n", 'done "ok"\n']), recorder
    )
    result = await run_task(
        "t", provider=provider, emit=recorder.emit, capturer=_FixedCapturer(_frame())
    )
    assert result.stop == "done"
    first = result.dispatched[0]
    assert first.kind == "command" and first.verb == "inspect"
    assert first.events == []
    assert "zoomed crop (240x160)" in first.note
    assert "AX at inspect" not in first.note
    second_request = recorder.seen[1]
    assert len(second_request[-1].images) == 2  # the screenshot + the zoom
    zoom = Image.open(io.BytesIO(second_request[-1].images[1]))
    assert zoom.size == (240, 160)
    assert "inspect 10 10 60 40" in second_request[-1].content


@pytest.mark.asyncio
async def test_inspect_reports_the_ax_chain_at_the_box_centre(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    seen: list[str | None] = []

    def fake_table(limit: int = ax.MAX_ELEMENTS, app: str | None = None) -> list[ax.Element]:
        del limit
        seen.append(app)
        return [
            ax.Element(1, "AXTextField", "Outer", 0, 0, 200, 160),
            ax.Element(2, "AXButton", "Save", 20, 20, 60, 30),
            ax.Element(3, "AXButton", "Away", 150, 120, 40, 30),
        ]

    monkeypatch.setattr(ax, "element_table", fake_table)
    monkeypatch.setattr(capture, "display_size", lambda: (200, 160))
    provider = FakeProvider("fake:inspectax", ["inspect 10 10 60 40\n", 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        capturer=_FixedCapturer(_frame()),
        privacy_app="com.example.App",
    )
    assert result.stop == "done"
    first = result.dispatched[0]
    assert first.note == (
        "inspected 10,10 60x40: a zoomed crop (240x160) is attached for your next look\n"
        "AX at inspect (10, 10, 70, 50) center: Button 'Save' < TextField 'Outer'"
    )
    assert seen == ["com.example.App"]


@pytest.mark.asyncio
async def test_inspect_uses_the_clamped_box_and_skips_when_ax_is_unavailable(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(capture, "display_size", lambda: (200, 160))

    def fake_table(limit: int = ax.MAX_ELEMENTS, app: str | None = None) -> list[ax.Element]:
        del limit, app
        return [ax.Element(1, "AXButton", "Edge", 150, 120, 50, 40)]

    monkeypatch.setattr(ax, "element_table", fake_table)
    provider = FakeProvider("fake:inspectclamp", ["inspect 150 120 200 200\n", 'done "ok"\n'])
    result = await run_task(
        "t", provider=provider, emit=lambda _: None, capturer=_FixedCapturer(_frame())
    )
    first = result.dispatched[0]
    # right/bottom clip to the 200x160 frame; the box centre maps to frame px 175,140
    assert "AX at inspect (150, 120, 200, 160) center: Button 'Edge'" in first.note


@pytest.mark.asyncio
async def test_inspect_without_an_ax_table_or_a_display_skips_the_ax_line(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def broken(*args: object, **kwargs: object) -> list[ax.Element]:
        del args, kwargs
        raise RuntimeError("AX unavailable")

    monkeypatch.setattr(ax, "element_table", broken)
    provider = FakeProvider("fake:inspectnoax", ["inspect 10 10 60 40\n", 'done "ok"\n'])
    result = await run_task(
        "t", provider=provider, emit=lambda _: None, capturer=_FixedCapturer(_frame())
    )
    assert "AX at inspect" not in result.dispatched[0].note

    monkeypatch.setattr(capture, "display_size", lambda: (0, 0))
    monkeypatch.setattr(
        ax, "element_table", lambda *a, **k: [ax.Element(1, "AXButton", "Save", 0, 0, 200, 160)]
    )
    provider = FakeProvider("fake:inspectnodisplay", ["inspect 10 10 60 40\n", 'done "ok"\n'])
    result = await run_task(
        "t", provider=provider, emit=lambda _: None, capturer=_FixedCapturer(_frame())
    )
    assert "AX at inspect" not in result.dispatched[0].note


@pytest.mark.asyncio
async def test_inspect_without_a_screenshot_says_so() -> None:
    provider = FakeProvider("fake:noinspect", ["inspect 10 10 60 40\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, emit=lambda _: None)
    first = result.dispatched[0]
    assert first.kind == "command"
    assert first.note.startswith("inspect needs a screenshot")


# --- the loop: copy ------------------------------------------------------------


@pytest.mark.asyncio
async def test_copy_dry_run_copies_nothing(monkeypatch: pytest.MonkeyPatch) -> None:
    called: list[bytes] = []

    def keep(png: bytes) -> bool:
        called.append(png)
        return True

    monkeypatch.setattr(clipboard, "set_clipboard_png", keep)
    provider = FakeProvider("fake:copydry", ["copy 10 20 50 40\n", 'done "ok"\n'])
    result = await run_task(
        "t", provider=provider, emit=lambda _: None, capturer=_FixedCapturer(_frame())
    )
    first = result.dispatched[0]
    assert first.kind == "command" and first.verb == "copy"
    assert first.events == []
    assert "dry run: nothing was copied" in first.note
    assert called == []


@pytest.mark.asyncio
async def test_copy_live_puts_the_region_on_the_clipboard(monkeypatch: pytest.MonkeyPatch) -> None:
    got: list[bytes] = []

    def keep(png: bytes) -> bool:
        got.append(png)
        return True

    monkeypatch.setattr(clipboard, "set_clipboard_png", keep)
    ran: list[str] = []
    live = Live(
        gate=gate_check,
        execute=_executor(ran),
        should_stop=lambda: False,
        app_response="observe",
    )
    provider = FakeProvider("fake:copylive", ["copy 10 20 50 40\n", 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        reporter=_YesReporter(),
        emit=lambda _: None,
        capturer=_FixedCapturer(_frame()),
        live=live,
    )
    assert result.stop == "done"
    first = result.dispatched[0]
    assert first.verdict == "confirm" and first.ran and first.note == COPY_NOTICE
    assert len(got) == 1
    image = Image.open(io.BytesIO(got[0]))
    assert image.format == "PNG" and image.size == (50, 40)


@pytest.mark.asyncio
async def test_copy_refuses_with_a_client_executor(monkeypatch: pytest.MonkeyPatch) -> None:
    called: list[bytes] = []

    def keep(png: bytes) -> bool:
        called.append(png)
        return True

    monkeypatch.setattr(clipboard, "set_clipboard_png", keep)
    ran: list[str] = []
    # default app_response ("execute") is the client executor: no local clipboard
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = FakeProvider("fake:copyclient", ["copy 10 20 50 40\n", 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        reporter=_YesReporter(),
        emit=lambda _: None,
        capturer=_FixedCapturer(_frame()),
        live=live,
    )
    first = result.dispatched[0]
    assert not first.ran
    assert "client executor" in first.note
    assert called == []
    assert ran == ['done "ok"']  # the copy line was never executed


@pytest.mark.asyncio
async def test_copy_reports_an_unavailable_clipboard(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(clipboard, "set_clipboard_png", lambda png: False)
    ran: list[str] = []
    live = Live(
        gate=gate_check,
        execute=_executor(ran),
        should_stop=lambda: False,
        app_response="observe",
    )
    provider = FakeProvider("fake:copyfail", ["copy 10 20 50 40\n", 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        reporter=_YesReporter(),
        emit=lambda _: None,
        capturer=_FixedCapturer(_frame()),
        live=live,
    )
    first = result.dispatched[0]
    assert not first.ran
    assert "clipboard is unavailable" in first.note


# --- the loop: task -------------------------------------------------------------


@pytest.mark.asyncio
async def test_task_commands_update_the_task_list_and_report_back() -> None:
    provider = FakeProvider(
        "fake:tasks",
        [
            'task add "write the report"\ntask activate 2\ntask done 1\ntask done 99\n',
            'done "ok"\n',
        ],
    )
    result = await run_task("t", provider=provider, emit=lambda _: None)
    assert result.stop == "done"
    notes = [item.note for item in result.dispatched if item.kind == "command"]
    assert notes[:4] == [
        "task #2 added (queued)",
        "task #2 activated",
        "task #1 done",
        "task #99 not found",
    ]
    task_items = [
        item for item in result.dispatched if item.kind == "command" and item.verb == "task"
    ]
    assert len(task_items) == 4
    assert all(item.events == [] for item in task_items)


@pytest.mark.asyncio
async def test_task_commands_run_through_live_with_no_events() -> None:
    ran: list[str] = []
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = FakeProvider("fake:tasks2", ['task add "follow up"\n', 'done "ok"\n'])
    result = await run_task("t", provider=provider, emit=lambda _: None, live=live)
    first = result.dispatched[0]
    assert first.verdict == "allow" and first.ran
    assert first.note == "task #2 added (queued)"
    assert ran == ['task add "follow up"', 'done "ok"']
