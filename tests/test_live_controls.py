"""Live session controls: frame crop/hold, grounding fallback, barge-in, delegates."""

from __future__ import annotations

import asyncio
import io

import pytest
from opendive import ax
from opendive.brain.prompt import fence_untrusted
from opendive.capture import Frame
from opendive.live import FakeLiveModel, InputTranscript, LiveSession, TextDelta, ToolCall
from opendive.live.core import BARGED_IN, HEARD_STOP, LiveEvent, result_payload
from PIL import Image


def _jpeg(width: int = 400, height: int = 300, color: str = "white") -> bytes:
    buffer = io.BytesIO()
    Image.new("RGB", (width, height), color).save(buffer, "JPEG", quality=90)
    return buffer.getvalue()


def _fenced(description: str) -> str:
    return fence_untrusted(description, label="Found element")


class ImageTransport(FakeLiveModel):
    """A fake live transport that also records images and text notes."""

    def __init__(self, events: list[LiveEvent]) -> None:
        super().__init__(events)
        self.images: list[bytes] = []
        self.texts: list[str] = []

    async def send_image(self, jpeg: bytes) -> None:
        self.images.append(jpeg)

    async def send_text(self, text: str) -> None:
        self.texts.append(text)


class FakeGrounder:
    """An offline grounder: records the call and returns a scripted point."""

    def __init__(self, point: tuple[int, int] | None = (150, 75), *, error: bool = False) -> None:
        self.point = point
        self.error = error
        self.calls: list[tuple[str, bytes, tuple[int, int]]] = []

    async def locate(
        self, description: str, jpeg: bytes, frame_size: tuple[int, int]
    ) -> tuple[int, int] | None:
        self.calls.append((description, jpeg, frame_size))
        if self.error:
            raise RuntimeError("grounder exploded")
        return self.point


@pytest.mark.asyncio
async def test_frame_crop_sends_a_padded_zoom_and_reports_the_region() -> None:
    jpeg = _jpeg()
    ui: list[tuple[str, dict[str, object]]] = []
    model = ImageTransport(
        [ToolCall("c1", "frame", {"op": "crop", "x": 100, "y": 100, "w": 50, "h": 40})]
    )
    session = LiveSession(
        model,
        out=lambda _: None,
        ui=lambda kind, data: ui.append((kind, data)),
        frame_size=(400, 300),
        latest_frame=lambda: jpeg,
    )
    await session.run()
    note = (
        "Screen update: only the region x=76 y=76 w=98 h=88 of the 400x300 screen "
        "changed; this image is that region."
    )
    assert model.results == [("c1", note)]
    assert len(model.images) == 1
    with Image.open(io.BytesIO(model.images[0])) as image:
        assert image.size == (98, 88)
    assert ui == [("crop", {"x": 76, "y": 76, "w": 98, "h": 88, "note": note})]


@pytest.mark.asyncio
async def test_frame_crop_clamps_to_the_frame_edges() -> None:
    jpeg = _jpeg(40, 30)
    model = ImageTransport([ToolCall("c1", "crop", {"x": 0, "y": 0, "w": 10, "h": 10})])
    session = LiveSession(model, out=lambda _: None, frame_size=(40, 30), latest_frame=lambda: jpeg)
    await session.run()
    assert model.results == [
        (
            "c1",
            "Screen update: only the region x=0 y=0 w=34 h=30 of the 40x30 screen "
            "changed; this image is that region.",
        )
    ]
    with Image.open(io.BytesIO(model.images[0])) as image:
        assert image.size == (34, 30)


@pytest.mark.asyncio
async def test_frame_crop_without_a_frame_is_not_found() -> None:
    model = ImageTransport(
        [ToolCall("c1", "frame", {"op": "crop", "x": 1, "y": 2, "w": 3, "h": 4})]
    )
    session = LiveSession(model, out=lambda _: None, frame_size=(400, 300))
    await session.run()
    assert model.results == [("c1", "not found: no screen frame to crop")]
    assert model.images == []


@pytest.mark.asyncio
async def test_frame_crop_rejects_a_missing_region() -> None:
    model = ImageTransport([ToolCall("c1", "frame", {"op": "crop", "x": 1, "y": 2})])
    session = LiveSession(
        model, out=lambda _: None, frame_size=(400, 300), latest_frame=lambda: _jpeg()
    )
    await session.run()
    assert model.results[0][1].startswith("rejected: frame crop needs x y w h")
    assert model.images == []


@pytest.mark.asyncio
async def test_frame_crop_needs_a_transport_that_takes_images() -> None:
    model = FakeLiveModel([ToolCall("c1", "frame", {"op": "crop", "x": 1, "y": 2, "w": 3, "h": 4})])
    session = LiveSession(
        model, out=lambda _: None, frame_size=(400, 300), latest_frame=lambda: _jpeg()
    )
    await session.run()
    assert model.results[0][1].startswith("error: this live model cannot receive images")


def test_crop_helper_pads_and_clamps_region() -> None:
    jpeg = _jpeg()
    frame = Frame(jpeg=jpeg, width=400, height=300, captured_at=12.5)
    session = LiveSession(FakeLiveModel([]))
    cropped, note = session._crop(frame, (100, 100, 150, 140))
    assert cropped.width == 98 and cropped.height == 88
    assert cropped.captured_at == 12.5
    assert note == (
        "Screen update: only the region x=76 y=76 w=98 h=88 of the 400x300 screen "
        "changed; this image is that region."
    )
    with Image.open(io.BytesIO(cropped.jpeg)) as image:
        assert image.size == (98, 88)
    with Image.open(io.BytesIO(jpeg)) as opened:
        rgb = opened.convert("RGB")
    cropped_again, same_note = session._crop(frame, rgb, (100, 100, 150, 140))
    assert cropped_again.width == 98 and cropped_again.height == 88
    assert same_note == note


@pytest.mark.asyncio
async def test_frame_hold_pauses_sends_until_a_fresh_frame_after_resume() -> None:
    old = _jpeg(400, 300, "black")
    fresh = _jpeg(400, 300, "white")
    model = ImageTransport([])
    session = LiveSession(model, out=lambda _: None, frame_size=(400, 300))
    assert session.frame_held() is False
    session.hold_frames("menu is open")
    assert session.frame_held() is True
    assert session.frames_held is not None and session.frames_held[0] == "menu is open"
    assert await session.send_frame(old) is False
    assert model.images == []
    session.release_frames()
    # A release keeps the recovery hold until a frame from the new generation arrives.
    assert session.frame_held() is True

    from types import SimpleNamespace

    assert session.frame_held(SimpleNamespace(meta={"hold_generation": 0})) is True
    assert await session.send_frame(fresh) is True
    assert model.images == [fresh]
    assert session.frame_held() is False


@pytest.mark.asyncio
async def test_frame_tool_holds_and_resumes() -> None:
    model = ImageTransport(
        [
            ToolCall("c1", "frame", {"op": "hold", "reason": "menu is open"}),
            ToolCall("c2", "frame", {"op": "resume"}),
        ]
    )
    session = LiveSession(model, out=lambda _: None)
    await session.run()
    assert model.results[0][1] == "held: frames paused (menu is open)"
    assert model.results[1][1].startswith("resumed:")
    assert session.frames_held is None
    assert session.frame_held() is True  # waiting for the first post-hold frame


@pytest.mark.asyncio
async def test_hold_and_resume_tool_aliases_match_the_frame_ops() -> None:
    model = ImageTransport(
        [
            ToolCall("c1", "hold", {"reason": "menu is open"}),
            ToolCall("c2", "resume", {}),
        ]
    )
    session = LiveSession(model, out=lambda _: None)
    await session.run()
    assert model.results[0][1] == "held: frames paused (menu is open)"
    assert model.results[1][1].startswith("resumed:")
    assert session.frames_held is None


@pytest.mark.asyncio
async def test_find_falls_back_to_the_grounder_when_ax_has_no_match() -> None:
    jpeg = _jpeg()
    grounder = FakeGrounder((150, 75))
    model = FakeLiveModel([ToolCall("c1", "find", {"target": "Send button"})])
    session = LiveSession(
        model,
        out=lambda _: None,
        elements=lambda: [],
        frame_size=(400, 300),
        latest_frame=lambda: jpeg,
        grounder=grounder,
    )
    await session.run()
    assert model.results == [("c1", '"Send button" at 150,75')]
    assert grounder.calls == [("Send button", jpeg, (400, 300))]


@pytest.mark.asyncio
async def test_find_does_not_call_the_grounder_when_ax_matches() -> None:
    grounder = FakeGrounder((150, 75))
    model = FakeLiveModel([ToolCall("c1", "find", {"target": "Send"})])
    session = LiveSession(
        model,
        out=lambda _: None,
        elements=lambda: [ax.Element(1, "AXButton", "Send", 10, 20, 30, 40)],
        latest_frame=lambda: _jpeg(),
        grounder=grounder,
    )
    await session.run()
    assert model.results == [("c1", _fenced('#1 AXButton "Send" at 25,40'))]
    assert grounder.calls == []


@pytest.mark.asyncio
async def test_find_without_a_frame_does_not_call_the_grounder() -> None:
    grounder = FakeGrounder((150, 75))
    model = FakeLiveModel([ToolCall("c1", "find", {"target": "Send"})])
    session = LiveSession(
        model, out=lambda _: None, elements=lambda: [], grounder=grounder, frame_size=(400, 300)
    )
    await session.run()
    assert model.results == [("c1", "not found")]
    assert grounder.calls == []


@pytest.mark.asyncio
@pytest.mark.parametrize(("point", "error"), [((9999, 10), False), ((150, 75), True)])
async def test_find_ignores_a_grounder_point_outside_the_frame_or_an_error(
    point: tuple[int, int], error: bool
) -> None:
    model = FakeLiveModel([ToolCall("c1", "find", {"target": "Send"})])
    session = LiveSession(
        model,
        out=lambda _: None,
        elements=lambda: [],
        frame_size=(400, 300),
        latest_frame=lambda: _jpeg(),
        grounder=FakeGrounder(point, error=error),
    )
    await session.run()
    assert model.results == [("c1", "not found")]


@pytest.mark.asyncio
async def test_act_description_reference_falls_back_to_the_grounder() -> None:
    jpeg = _jpeg()
    grounder = FakeGrounder((150, 75))
    model = FakeLiveModel([ToolCall("c1", "act", {"command": 'click @"Search icon"'})])
    session = LiveSession(
        model,
        out=lambda _: None,
        elements=lambda: [],
        frame_size=(400, 300),
        latest_frame=lambda: jpeg,
        grounder=grounder,
    )
    await session.run()
    result = model.results[0][1]
    assert result.startswith("dry run: would post")
    assert "mouse.move 150 75" in result
    assert grounder.calls == [("Search icon", jpeg, (400, 300))]


@pytest.mark.asyncio
async def test_spoken_stop_refuses_tool_calls_until_the_user_speaks_again() -> None:
    ui: list[tuple[str, dict[str, object]]] = []
    out: list[str] = []
    model = FakeLiveModel(
        [
            InputTranscript("Stop."),
            ToolCall("c1", "say", {"text": "late words"}),
            ToolCall("c2", "act", {"command": "click 10 20"}),
            InputTranscript("open music"),
            ToolCall("c3", "say", {"text": "hello"}),
        ]
    )
    session = LiveSession(model, out=out.append, ui=lambda kind, data: ui.append((kind, data)))
    await session.run()
    assert model.results == [
        ("c1", HEARD_STOP),
        ("c2", HEARD_STOP),
        ("c3", "said"),
    ]
    assert out == ["hello"]
    assert ("interrupted", {}) in ui
    assert ("transcript", {"text": "Stop."}) in ui
    assert result_payload(HEARD_STOP)["ok"] is False


@pytest.mark.asyncio
async def test_a_request_that_only_starts_with_stop_still_runs() -> None:
    out: list[str] = []
    model = FakeLiveModel(
        [
            InputTranscript("Stop the timer"),
            ToolCall("c1", "say", {"text": "stopping the timer"}),
        ]
    )
    await LiveSession(model, out=out.append).run()
    assert model.results == [("c1", "said")]
    assert out == ["stopping the timer"]


@pytest.mark.asyncio
async def test_spoken_stop_drops_the_rest_of_the_turns_text() -> None:
    out: list[str] = []
    model = FakeLiveModel(
        [
            InputTranscript("stop"),
            TextDelta("still talking"),
            InputTranscript("hello"),
            TextDelta("hi"),
        ]
    )
    await LiveSession(model, out=out.append).run()
    assert out == ["hi"]


@pytest.mark.asyncio
async def test_barge_in_stops_later_tool_calls_like_interrupted() -> None:
    ui: list[tuple[str, dict[str, object]]] = []
    session = LiveSession(
        FakeLiveModel([]), out=lambda _: None, ui=lambda kind, data: ui.append((kind, data))
    )
    await session._barge_in()
    assert session._interrupted is True
    assert session._stopped_result() == BARGED_IN
    assert ui == [("interrupted", {})]


@pytest.mark.asyncio
async def test_task_delegate_returns_immediately_and_sends_a_note_when_it_ends() -> None:
    started = asyncio.Event()
    release = asyncio.Event()

    async def runner(text: str) -> str:
        started.set()
        await release.wait()
        return "finished: " + text

    ui: list[tuple[str, dict[str, object]]] = []
    model = ImageTransport([ToolCall("c1", "task", {"op": "delegate", "text": "write an email"})])
    session = LiveSession(
        model, out=lambda _: None, runner=runner, ui=lambda k, d: ui.append((k, d))
    )
    await session.run()
    assert model.results == [
        (
            "c1",
            "delegated task #1: the planner is working; you will get a note when it ends",
        )
    ]
    assert model.texts == []
    await asyncio.wait_for(started.wait(), 1)
    release.set()
    await asyncio.wait_for(session.wait_delegates(), 1)
    assert model.texts == [
        "[OpenDive note] Delegated task #1 ended (done): finished: write an email"
    ]
    assert ("delegate", {"task_id": 1, "state": "done", "note": "finished: write an email"}) in ui


@pytest.mark.asyncio
async def test_task_delegate_reports_a_failure_to_the_model() -> None:
    async def runner(text: str) -> str:
        raise RuntimeError("planner exploded")

    model = ImageTransport([ToolCall("c1", "task", {"op": "delegate", "text": "write an email"})])
    session = LiveSession(model, out=lambda _: None, runner=runner)
    await session.run()
    await asyncio.wait_for(session.wait_delegates(), 1)
    assert model.texts == [
        "[OpenDive note] Delegated task #1 ended (failed): RuntimeError: planner exploded"
    ]


@pytest.mark.asyncio
async def test_spoken_stop_cancels_a_delegated_job_and_notes_it_stopped() -> None:
    never = asyncio.Event()

    async def runner(text: str) -> str:
        await never.wait()
        return "never"

    model = ImageTransport(
        [
            ToolCall("c1", "task", {"op": "delegate", "text": "long job"}),
            InputTranscript("Stop."),
        ]
    )
    session = LiveSession(model, out=lambda _: None, runner=runner)
    await session.run()
    await asyncio.wait_for(session.wait_delegates(), 1)
    assert model.texts == ["[OpenDive note] Delegated task #1 ended (stopped): cancelled"]
    assert session._delegates == {}


@pytest.mark.asyncio
async def test_task_stop_cancels_running_delegates() -> None:
    never = asyncio.Event()

    async def runner(text: str) -> str:
        await never.wait()
        return "never"

    model = ImageTransport(
        [
            ToolCall("c1", "task", {"op": "delegate", "text": "long job"}),
            ToolCall("c2", "task", {"op": "stop"}),
        ]
    )
    session = LiveSession(model, out=lambda _: None, runner=runner)
    await session.run()
    assert model.results[1] == ("c2", "stopped")
    await asyncio.wait_for(session.wait_delegates(), 1)
    assert model.texts == ["[OpenDive note] Delegated task #1 ended (stopped): cancelled"]
