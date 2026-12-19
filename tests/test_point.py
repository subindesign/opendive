"""Pointer lane (Dexter): wire format, gesture mapping, a fake dexter-server,
frame guard, config rules, and the loop wiring. Loopback only, no model."""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator, Awaitable, Callable, Sequence
from contextlib import asynccontextmanager
from dataclasses import replace
from io import BytesIO
from pathlib import Path
from typing import Any

import msgpack
import pytest
from opendive import _core, config
from opendive.brain.loop import Live, run_task
from opendive.brain.prompt import pointer_hint, system_prompt
from opendive.brain.report import TextReporter
from opendive.capture import Frame
from opendive.cli import main, pointer_check
from opendive.config import Config, ConfigError, load_config
from opendive.point import (
    DexterPointer,
    FixedFrames,
    FrameSource,
    PointerError,
    PointResult,
    cleartext_remote,
    get_pointer,
    guard_for,
    pointer_url,
)
from opendive.point.dexter import check_url, probe
from opendive.point.gestures import Gesture, Lane, classify
from opendive.point.wire import Rect, WireError, decode
from opendive.privacy import box_around
from opendive.providers.base import Message
from opendive.providers.fake import FakeProvider
from opendive.safety.gate import check as gate_check
from PIL import Image
from websockets.asyncio.server import serve as ws_serve

W, H = 400, 300
APP = (100, 80, 300, 220)  # the target app's window in frame px; black elsewhere


def masked_jpeg(outside: bool = False) -> bytes:
    im = Image.new("RGB", (W, H), "black")
    im.paste((200, 200, 200), APP)
    if outside:
        im.paste((255, 255, 255), (0, 0, 60, 60))  # something that is not the app
    buf = BytesIO()
    im.save(buf, "JPEG", quality=90)
    return buf.getvalue()


def frame_with(jpeg: bytes, t: float = 0.0) -> Frame:
    return Frame(jpeg=jpeg, width=W, height=H, captured_at=t)


def pack(kind: str, **fields: Any) -> bytes:
    return bytes(msgpack.packb({"type": kind, **fields}, use_bin_type=True))


SERVER_CONFIG: dict[str, Any] = dict(
    protocol_version=106,
    control_hz=30,
    image_schedule=dict(
        request_stride=4, images_per_request=1, image_stride=1, image_on_every_capture=True
    ),
    play=dict(button_threshold=0.5, cursor_deadzone=0.0, scroll_threshold=0.5, scroll_gain=1.0),
    combine=dict(name="play_steps", numbers={}),
    model="dexter-1-0.8b",
    allowed_features=[],
)


def rows(
    x: float,
    y: float,
    left: tuple[int, int, int, int] = (0, 0, 0, 0),
    right: int = 0,
    scroll: int = 0,
) -> list[list[float]]:
    return [
        [
            x,
            y,
            float(left[i]),
            float(right if i == 0 else 0),
            float(scroll if i == 0 else 0),
        ]
        for i in range(4)
    ]


class FakeDexter:
    """Speaks protocol 106. Answers each requested obs with the next scripted step."""

    def __init__(
        self, steps: Sequence[tuple[list[list[float]], str | None]], capture: Rect | None = None
    ) -> None:
        self.steps: list[tuple[list[list[float]], str | None]] = list(steps)
        self.capture = capture if capture is not None else Rect(50, 40, 300, 220)
        self.seen: list[tuple[str, dict[str, Any]]] = []
        self.obs_sizes: set[tuple[int, int]] = set()

    async def handler(self, ws: Any) -> None:
        async for data in ws:
            raw = msgpack.unpackb(data, raw=False)
            kind = raw["type"]
            self.seen.append((kind, {k: v for k, v in raw.items() if k != "frame"}))
            if kind == "config":
                await ws.send(pack("server_config", **SERVER_CONFIG))
            elif kind == "view":
                await ws.send(pack("view_set", capture=self.capture.to_map()))
            elif kind == "warmup":
                self.obs_sizes.add(Image.open(BytesIO(raw["frame"])).size)
                await ws.send(pack("warmup_done"))
            elif kind == "session_begin":
                await ws.send(pack("session_ready", session_id=raw["session_id"]))
            elif kind == "session_end":
                await ws.send(pack("session_ended", session_id=raw["session_id"]))
            elif kind == "obs":
                self.obs_sizes.add(Image.open(BytesIO(raw["frame"])).size)
                await ws.send(
                    pack("obs_ack", session_id=raw["session_id"], frame_id=raw["frame_id"])
                )
                if raw["request"] and self.steps:
                    step_rows, status = self.steps.pop(0)
                    msg: dict[str, Any] = dict(
                        session_id=raw["session_id"],
                        rows=step_rows,
                        first_frame_id=raw["frame_id"] + 2,
                        read_frame_id=raw["frame_id"],
                        inference_ms=12.5,
                    )
                    if status:
                        msg["step_status"] = status
                    await ws.send(pack("actions", **msg))


@asynccontextmanager
async def dexter_server(
    steps: Sequence[tuple[list[list[float]], str | None]], **kw: Any
) -> AsyncIterator[tuple[FakeDexter, str]]:
    fake = FakeDexter(steps, **kw)
    async with ws_serve(fake.handler, "127.0.0.1", 0) as server:
        port = next(iter(server.sockets)).getsockname()[1]
        yield fake, f"ws://127.0.0.1:{port}/ws"


async def run_pointer(
    steps: Sequence[tuple[list[list[float]], str | None]],
    *,
    guard: Callable[[bytes], None] | None = None,
    jpeg: bytes | None = None,
    dispatch_ok: bool = True,
    **kw: Any,
) -> tuple[PointResult, list[str], FakeDexter]:
    lines: list[str] = []

    async def dispatch(line: str) -> bool:
        lines.append(line)
        return dispatch_ok

    async with dexter_server(steps) as (fake, url):
        pointer = DexterPointer(url, guard=guard, max_seconds=3)
        result = await pointer.point(
            'Click the "Search" button',
            frames=FixedFrames(frame_with(jpeg or masked_jpeg())),
            dispatch=dispatch,
            **kw,
        )
    return result, lines, fake


# ------------------------------------------------------------------ wire
def test_decode_rejects_malformed_server_messages() -> None:
    kind, cfg = decode(pack("server_config", **SERVER_CONFIG))
    assert kind == "server_config" and cfg.control_hz == 30 and cfg.request_stride == 4
    with pytest.raises(WireError):
        decode(pack("server_config", **{**SERVER_CONFIG, "protocol_version": 105}))
    good = dict(
        session_id="s1",
        rows=rows(0.5, 0.5),
        first_frame_id=3,
        read_frame_id=1,
        inference_ms=9.0,
    )
    assert decode(pack("actions", **good))[1].rows[0][:2] == (0.5, 0.5)
    for bad in (
        {**good, "rows": [[0.5, 0.5, 0, 0]]},
        {**good, "rows": [[float("nan"), 0.5, 0, 0, 0]]},
        {**good, "first_frame_id": 1},
        {**good, "step_status": "maybe"},
        {**good, "step_status": ["complete"]},
        {**good, "step_status": {"complete": True}},
        {**good, "session_id": "../x"},
        {**good, "rows": [[True, 0.5, 0, 0, 0]]},
    ):
        with pytest.raises(WireError):
            decode(pack("actions", **bad))
    with pytest.raises(WireError):
        decode(b"\xc1not msgpack")
    with pytest.raises(WireError):
        decode(pack("shell", cmd="rm"))


# -------------------------------------------------------------- gestures
def test_classify_reads_each_dexter_gesture() -> None:
    assert classify(rows(0.2, 0.3), held=False).kind == "move"
    assert classify(rows(0.2, 0.3, left=(1, 0, 0, 0)), held=False).kind == "click"
    assert classify(rows(0.2, 0.3, left=(1, 0, 1, 0)), held=False).kind == "double"
    assert classify(rows(0.2, 0.3, right=1), held=False).kind == "right"
    up = classify(rows(0.2, 0.3, scroll=1), held=False)
    down = classify(rows(0.2, 0.3, scroll=-1), held=False)
    assert (up.kind, up.ticks, down.ticks) == ("scroll", 1, -1)
    assert classify(rows(0.2, 0.3, left=(1, 1, 1, 1)), held=False).kind == "hold"
    assert classify(rows(0.2, 0.3, left=(1, 1, 1, 1)), held=True).kind == "hold"
    assert classify(rows(0.2, 0.3, left=(1, 0, 0, 0)), held=True).kind == "release"


def test_lane_maps_gestures_to_gated_lines() -> None:
    cap = Rect(50, 40, 300, 200)
    lane = Lane(cap)

    assert lane.lines(Gesture("move", 0.5, 0.5)) == ["move 200 140"]
    assert lane.lines(Gesture("move", 0.501, 0.5)) == []  # under 3 px
    assert lane.lines(Gesture("click", 0.0, 0.0)) == ["click 50 40"]
    assert lane.lines(Gesture("double", 1.0, 1.0)) == ["double 349 239"]  # clamped inside
    assert lane.lines(Gesture("right", 0.5, 0.5)) == ["click 200 140 right"]
    assert lane.lines(Gesture("scroll", 0.5, 0.5, ticks=2)) == ["scroll 200 140 0 -80"]  # up
    assert lane.lines(Gesture("scroll", 0.5, 0.5, ticks=-1)) == ["scroll 200 140 0 40"]  # down
    # A hold presses nothing; the release sends one drag (or a click if it did not move).
    assert lane.lines(Gesture("hold", 0.1, 0.1)) == []
    assert lane.lines(Gesture("hold", 0.5, 0.1)) == []
    assert lane.lines(Gesture("release", 0.9, 0.1)) == ["drag 80 60 320 60"]
    assert lane.lines(Gesture("hold", 0.1, 0.1)) == []
    assert lane.lines(Gesture("release", 0.1, 0.1)) == ["click 80 60"]
    for line in lane.sent:
        parsed = _core.parse_line(line, width=W, height=H)
        assert parsed.command is not None, line


def test_point_line_grammar_and_prompt() -> None:
    line = _core.parse_line('point "Click the \\"Apply\\" button"')
    assert line.command is not None
    assert line.command.verb == "point"
    assert line.command.args["text"] == 'Click the "Apply" button'
    assert line.command.line == 'point "Click the \\"Apply\\" button"'
    assert line.command.events == []
    assert _core.parse_line('point ""').rejected is not None
    assert _core.parse_line('point "' + "x" * 201 + '"').rejected is not None
    assert _core.parse_line("Point the mouse at the button").ignored
    assert _core.MAX_POINT_CHARS == 200
    assert 'point "one short mouse step"' in system_prompt()
    assert "Pointer lane: available" in pointer_hint()


# ------------------------------------------------------------ end to end
def test_pointer_streams_capture_and_maps_steps_to_lines() -> None:
    steps = [
        (rows(0.5, 0.5), None),  # move toward the button (it is already there)
        (rows(0.5, 0.5, left=(1, 0, 0, 0)), None),  # click it
        (rows(0.5, 0.5), "complete"),
    ]
    result, lines, fake = asyncio.run(run_pointer(steps))
    assert result.status == "done", result
    assert lines == ["click 200 150"]  # the move is under 3 px from the start point
    assert result.steps == 3 and len(result.step_ms) == 3 and result.inference_ms == [12.5] * 3
    kinds = [k for k, _ in fake.seen]
    assert kinds[:5] == ["config", "view", "warmup", "session_begin", "instruction"]
    assert kinds[-1] == "session_end"
    view = dict(fake.seen)["view"]
    assert view["display"] == {"x": 0, "y": 0, "w": W, "h": H}
    # The view asks for the lit (unmasked) app region only.
    assert abs(view["wanted"]["x"] - APP[0]) <= 2
    assert abs(view["wanted"]["w"] - (APP[2] - APP[0])) <= 3
    assert fake.obs_sizes == {(300, 220)}  # every frame cropped to the capture
    instruction = next(d for k, d in fake.seen if k == "instruction")
    assert instruction["text"] == 'Click the "Search" button'
    obs = [d for k, d in fake.seen if k == "obs"]
    assert all(len(o["state"]) == 5 for o in obs)
    assert [o["frame_id"] for o in obs] == sorted({o["frame_id"] for o in obs})


def test_dry_run_stops_after_the_first_press() -> None:
    steps: list[tuple[list[list[float]], str | None]] = [
        (rows(0.2, 0.2), None),
        (rows(0.2, 0.2, left=(1, 0, 1, 0)), None),
    ]
    steps.extend([(rows(0.2, 0.2), None)] * 20)
    result, lines, _ = asyncio.run(run_pointer(steps, stop_after_press=True))
    assert result.status == "pressed" and lines == ["move 110 84", "double 110 84"]
    assert result.first_press_ms is not None


def test_frame_guard_refuses_before_anything_is_sent(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    cfg = _isolated_config(tmp_path, monkeypatch)
    box = box_around([(APP[0], APP[1], APP[2] - APP[0], APP[3] - APP[1])], 0, 0)
    guard = guard_for(replace(cfg, pointer_guard_box=",".join(map(str, box))))
    result, lines, fake = asyncio.run(
        run_pointer([(rows(0.5, 0.5), "complete")], guard=guard, jpeg=masked_jpeg(outside=True))
    )
    assert result.status == "error" and "frame guard" in result.detail
    assert fake.seen == [] and lines == []  # no connection, no frame
    ok, _, fake = asyncio.run(run_pointer([(rows(0.5, 0.5), "complete")], guard=guard))
    assert ok.status == "done" and fake.obs_sizes


class MutableFrames:
    def __init__(self, frame: Frame) -> None:
        self._frame = frame

    def set(self, frame: Frame) -> None:
        self._frame = frame

    def newest(self) -> Frame | None:
        return self._frame


def test_guard_failure_mid_run_has_its_own_error_and_drops_queued_lines(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    cfg = _isolated_config(tmp_path, monkeypatch)
    box = box_around([(APP[0], APP[1], APP[2] - APP[0], APP[3] - APP[1])], 0, 0)
    guard = guard_for(replace(cfg, pointer_guard_box=",".join(map(str, box))))
    frames = MutableFrames(frame_with(masked_jpeg()))
    lines: list[str] = []

    async def dispatch(line: str) -> bool:
        lines.append(line)
        if len(lines) == 1:
            await asyncio.sleep(0.4)  # the second click gets queued meanwhile
            frames.set(frame_with(masked_jpeg(outside=True), t=1.0))
            await asyncio.sleep(0.2)
        return True

    steps = [(rows(0.3, 0.3, left=(1, 0, 0, 0)), None), (rows(0.6, 0.6, left=(1, 0, 0, 0)), None)]
    steps += [(rows(0.6, 0.6), None)] * 30

    async def go() -> PointResult:
        async with dexter_server(steps) as (_fake, url):
            pointer = DexterPointer(url, guard=guard, max_seconds=3)
            return await pointer.point("Click OK", frames=frames, dispatch=dispatch)

    result = asyncio.run(go())
    assert result.status == "error"
    assert result.detail.startswith("frame guard refused a frame mid-run")
    assert lines == ["click 140 106"]  # the queued second click was dropped


def test_a_denied_line_stops_the_pointer() -> None:
    steps = [(rows(0.3, 0.3, left=(1, 0, 0, 0)), None)] + [(rows(0.3, 0.3), None)] * 20
    result, lines, _ = asyncio.run(run_pointer(steps, dispatch_ok=False))
    assert result.status == "stopped" and lines == ["click 140 106"]


def test_repeated_presses_stop_at_the_limit() -> None:
    # The app shows no effect (locked screen, slow app): Dexter keeps clicking.
    steps = [(rows(0.3, 0.3, left=(1, 0, 0, 0)), None)] * 20
    result, lines, _ = asyncio.run(run_pointer(steps))
    assert result.status == "stopped" and "press limit" in result.detail
    assert lines == ["click 140 106", "click 140 106"]


def test_unreachable_server_is_an_error_not_a_crash() -> None:
    async def refuse(url: str) -> Any:
        raise ConnectionRefusedError()

    pointer = DexterPointer("ws://127.0.0.1:9/ws", connect=refuse)

    async def dispatch(line: str) -> bool:
        return True

    async def go() -> PointResult:
        return await pointer.point(
            "Click OK", frames=FixedFrames(frame_with(masked_jpeg())), dispatch=dispatch
        )

    result = asyncio.run(go())
    assert result.status == "error" and "cannot reach" in result.detail


def test_probe_handshake_sends_no_frames() -> None:
    async def go() -> tuple[str, FakeDexter]:
        async with dexter_server([]) as (fake, url):
            status = await probe(url)
            return status, fake

    status, fake = asyncio.run(go())
    assert "dexter-1-0.8b" in status and "30 Hz" in status
    assert [k for k, _ in fake.seen] == ["config"]


# ---------------------------------------------------------------- loop
class ScriptedPointer:
    name = "scripted"

    def __init__(self, lines: list[str], status: str = "done") -> None:
        self.lines = lines
        self.status = status
        self.calls: list[tuple[str, bool]] = []

    async def point(
        self,
        instruction: str,
        *,
        frames: FrameSource,
        dispatch: Callable[[str], Awaitable[bool]],
        should_stop: Callable[[], bool] = lambda: False,
        stop_after_press: bool = False,
    ) -> PointResult:
        del frames, should_stop
        self.calls.append((instruction, stop_after_press))
        for line in self.lines:
            if not await dispatch(line):
                return PointResult("stopped", "denied", lines=self.lines)
        return PointResult(self.status, lines=self.lines)


class StillCapturer:
    def __init__(self, frame: Frame) -> None:
        self._frame = frame

    def grab(self) -> Frame:
        return self._frame

    def close(self) -> None:
        return None


class ChangingCapturer:
    """Still screen on the first grab, a changed frame after (the screen reacted)."""

    def __init__(self, frame: Frame) -> None:
        self._frame = frame
        self._grabs = 0

    def grab(self) -> Frame:
        self._grabs += 1
        if self._grabs == 1:
            return self._frame
        return Frame(
            jpeg=self._frame.jpeg + b"!",
            width=self._frame.width,
            height=self._frame.height,
            captured_at=1.0,
        )

    def close(self) -> None:
        return None


class WatchingProvider:
    name = "watching"

    def __init__(self, provider: FakeProvider, seen: list[list[Message]]) -> None:
        self._provider = provider
        self._seen = seen

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        self._seen.append(list(messages))
        return self._provider.stream(messages, max_tokens=max_tokens)


class SilentReporter(TextReporter):
    def __init__(self, answers: dict[str, bool] | None = None) -> None:
        super().__init__(lambda _: None)
        self.asked: list[str] = []
        self._answers = answers or {}

    def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool:
        del turn, verdict
        self.asked.append(command.line)
        return self._answers.get(command.line, False)


def _executor(ran: list[str]) -> Callable[[_core.Command, Frame | None, Callable[[], bool]], bool]:
    def execute(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        del frame, should_stop
        ran.append(command.line)
        return True

    return execute


def test_planner_point_line_runs_pointer_lines_through_the_gate() -> None:
    pointer = ScriptedPointer(["move 150 100", "click 200 150"])
    ran: list[str] = []
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = FakeProvider("fake:point", ['point "Click the Search button"\ndone "ok"\n'])
    result = asyncio.run(
        run_task(
            "search",
            provider=provider,
            reporter=SilentReporter(),
            capturer=ChangingCapturer(frame_with(masked_jpeg())),
            live=live,
            pointer=pointer,
        )
    )
    assert result.stop == "done"
    assert pointer.calls == [("Click the Search button", False)]  # live: no stop after press
    assert ran == ["move 150 100", "click 200 150", 'done "ok"']
    point_item = next(item for item in result.dispatched if item.verb == "point")
    assert point_item.verdict == "allow" and point_item.ran
    assert point_item.note.startswith("pointer done")
    # The pointer lines are recorded as commands of their own.
    assert [item.line for item in result.dispatched if item.kind == "command"][:2] == [
        "move 150 100",
        "click 200 150",
    ]


def test_dry_run_point_line_uses_stop_after_press_and_reports_the_summary() -> None:
    pointer = ScriptedPointer(["click 200 150"])
    provider = FakeProvider("fake:point-dry", ['point "Click the Search button"\ndone "ok"\n'])
    result = asyncio.run(
        run_task(
            "search",
            provider=provider,
            emit=lambda _: None,
            capturer=StillCapturer(frame_with(masked_jpeg())),
            pointer=pointer,
        )
    )
    assert result.stop == "done"
    assert pointer.calls == [("Click the Search button", True)]
    point_item = next(item for item in result.dispatched if item.verb == "point")
    assert point_item.note.startswith("pointer done")
    assert not point_item.ran  # dry-run: nothing was posted


def test_point_without_a_pointer_feeds_back_and_runs_nothing() -> None:
    seen: list[list[Message]] = []
    provider = WatchingProvider(
        FakeProvider("fake:point-off", ['point "Click OK"\n', 'done "ok"\n']), seen
    )
    result = asyncio.run(
        run_task(
            "t",
            provider=provider,
            emit=lambda _: None,
            capturer=StillCapturer(frame_with(masked_jpeg())),
        )
    )
    assert result.stop == "done"
    item = result.dispatched[0]
    assert item.verb == "point" and not item.ran
    assert "point is unavailable" in item.note
    assert "point is unavailable" in seen[1][3].content  # feedback to the planner
    assert "Pointer lane: available" not in seen[0][1].content


def test_pointer_hint_is_in_the_prompt_only_when_a_lane_is_configured() -> None:
    seen: list[list[Message]] = []
    provider = WatchingProvider(FakeProvider("fake:hint", ['done "ok"\n']), seen)
    asyncio.run(
        run_task(
            "t",
            provider=provider,
            emit=lambda _: None,
            capturer=StillCapturer(frame_with(masked_jpeg())),
            pointer=ScriptedPointer([]),
        )
    )
    assert "Pointer lane: available" in seen[0][1].content


def test_pointer_lines_cannot_nest_a_point() -> None:
    pointer = ScriptedPointer(['point "again"'])
    provider = FakeProvider("fake:nest", ['point "Click OK"\ndone "ok"\n'])
    result = asyncio.run(
        run_task(
            "t",
            provider=provider,
            emit=lambda _: None,
            capturer=StillCapturer(frame_with(masked_jpeg())),
            pointer=pointer,
        )
    )
    assert len(pointer.calls) == 1
    sub = [item for item in result.dispatched if item.verb == "point"]
    assert len(sub) == 1  # only the planner's own point line


def test_a_declined_confirm_inside_the_lane_stops_it() -> None:
    ran: list[str] = []
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    reporter = SilentReporter()  # declines every confirmation
    pointer = ScriptedPointer(["press cmd+q"])
    provider = FakeProvider("fake:confirm", ['point "Quit the app"\ndone "ok"\n', 'done "ok"\n'])
    result = asyncio.run(
        run_task(
            "quit",
            provider=provider,
            reporter=reporter,
            capturer=StillCapturer(frame_with(masked_jpeg())),
            live=live,
            pointer=pointer,
        )
    )
    assert reporter.asked == ["press cmd+q"]
    assert ran == ['done "ok"']
    point_item = next(item for item in result.dispatched if item.verb == "point")
    assert not point_item.ran
    assert point_item.note.startswith("pointer stopped")


# ------------------------------------------------------ config and rules
def _isolated_config(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Config:
    monkeypatch.setattr(config, "user_config_path", lambda: tmp_path / "config.toml")
    monkeypatch.setattr(config, "cwd_config_path", lambda: tmp_path / "opendive.toml")
    for name in (
        "OPENDIVE_POINTER",
        "OPENDIVE_DEXTER_URL",
        "OPENDIVE_POINTER_GUARD_BOX",
        "OPENDIVE_DEXTER_ALLOW_CLEARTEXT",
        "OPENDIVE_DEXTER_KEY",
    ):
        monkeypatch.delenv(name, raising=False)
    return load_config()


def test_pointer_config_and_url_rules(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    cfg = _isolated_config(tmp_path, monkeypatch)
    assert cfg.pointer == "" and get_pointer("", cfg) is None and get_pointer("off", cfg) is None
    monkeypatch.setenv("OPENDIVE_POINTER", "dexter")
    monkeypatch.setenv("OPENDIVE_DEXTER_URL", "ws://127.0.0.1:8770/ws")
    cfg = load_config()
    assert pointer_url(cfg.pointer, cfg) == "ws://127.0.0.1:8770/ws"
    assert pointer_url("dexter:wss://gpu.example:443/ws", cfg) == "wss://gpu.example:443/ws"
    pointer = get_pointer(cfg.pointer, cfg)
    assert isinstance(pointer, DexterPointer)
    for bad in ("dexter:http://x/ws", "dexter:ws://x/other", "dexter:ws://x/ws?a=1", "other"):
        with pytest.raises(PointerError):
            pointer_url(bad, cfg)
    with pytest.raises(PointerError):
        pointer_url("dexter", replace(cfg, dexter_url=""))
    assert cleartext_remote("ws://10.0.0.5:8765/ws")
    assert not cleartext_remote("ws://127.0.0.1:8770/ws")
    assert not cleartext_remote("wss://gpu.example/ws")
    for local in ("ws://127.0.0.2:8770/ws", "ws://localhost:8770/ws", "ws://[::1]:8770/ws"):
        assert not cleartext_remote(local) and pointer_url("dexter:" + local, cfg)
    assert cleartext_remote("ws://gpu.local:8765/ws")  # a name may resolve anywhere
    with pytest.raises(PointerError, match=r"userinfo|user or password"):
        pointer_url("dexter:wss://" + "me:secret" + chr(64) + "gpu.example/ws", cfg)


def test_url_errors_never_print_a_secret(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    cfg = _isolated_config(tmp_path, monkeypatch)
    at = chr(64)
    bad = [
        "http://user:hunter2" + at + "gpu.example/ws",
        "wss://user:hunter2" + at + "gpu.example/ws",
        "user:hunter2" + at + "gpu.example/ws",
        "ftp://hunter2" + at + "gpu.example",
        "ws://hunter2" + at + "gpu.example:99999/ws",
        "ws://[hunter2/ws",
        "http://hunter2.example/ws",
    ]
    for url in bad:
        with pytest.raises(PointerError) as caught:
            check_url(url)
        assert "hunter2" not in str(caught.value), (url, str(caught.value))
        with pytest.raises(PointerError) as caught2:
            pointer_url("dexter:" + url, cfg)
        assert "hunter2" not in str(caught2.value)
        line, fix = pointer_check(replace(cfg, pointer="dexter:" + url))
        assert "hunter2" not in line and "hunter2" not in (fix or "")


def test_remote_cleartext_needs_an_explicit_opt_in(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    cfg = _isolated_config(tmp_path, monkeypatch)
    with pytest.raises(PointerError, match="unencrypted"):
        pointer_url("dexter:ws://10.0.0.5:8765/ws", cfg)
    with pytest.raises(PointerError, match="unencrypted"):
        pointer_url("dexter:ws://gpu.example:8765/ws", cfg)
    monkeypatch.setenv("OPENDIVE_DEXTER_ALLOW_CLEARTEXT", "1")
    cfg = load_config()
    assert cfg.dexter_allow_cleartext is True
    assert pointer_url("dexter:ws://10.0.0.5:8765/ws", cfg) == "ws://10.0.0.5:8765/ws"


def test_cwd_config_cannot_turn_on_or_redirect_the_pointer(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _isolated_config(tmp_path, monkeypatch)
    for forbidden in ('pointer = "dexter"', 'dexter_url = "ws://10.0.0.5:8765/ws"'):
        (tmp_path / "opendive.toml").write_text(forbidden + "\n", encoding="utf-8")
        with pytest.raises(ConfigError):
            load_config()
    (tmp_path / "opendive.toml").unlink()


def test_doctor_pointer_check(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    cfg = _isolated_config(tmp_path, monkeypatch)
    line, fix = pointer_check(cfg)
    assert line.startswith("off") and fix is None
    line, fix = pointer_check(replace(cfg, pointer="dexter"))
    assert "MISCONFIGURED" in line and "OPENDIVE_DEXTER_URL" in (fix or "")

    async def up(url: str, key: str | None) -> str:
        return "model dexter-1-0.8b, 30 Hz, handshake 4 ms"

    async def down(url: str, key: str | None) -> str:
        raise PointerError("cannot reach it")

    line, fix = pointer_check(replace(cfg, pointer="dexter:ws://127.0.0.1:8770/ws"), probe=up)
    assert "ok, model dexter-1-0.8b" in line and fix is None
    line, fix = pointer_check(replace(cfg, pointer="dexter:ws://10.1.2.3:8765/ws"), probe=up)
    assert "MISCONFIGURED" in line and "unencrypted" in (fix or "")
    line, fix = pointer_check(
        replace(cfg, pointer="dexter:ws://10.1.2.3:8765/ws", dexter_allow_cleartext=True), probe=up
    )
    assert "WARNING" in line and "unencrypted" in line and fix is None
    line, fix = pointer_check(replace(cfg, pointer="dexter:ws://127.0.0.1:8770/ws"), probe=down)
    assert "NOT REACHABLE" in line and "dexter-server" in (fix or "")


def test_cli_run_refuses_a_bad_pointer_spec(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    _isolated_config(tmp_path, monkeypatch)
    monkeypatch.setenv("OPENDIVE_RUNS_DIR", str(tmp_path / "runs"))
    code = main(
        ["run", "--text", "x", "--provider", "fake:script", "--no-screen", "--pointer", "other"]
    )
    assert code == 2
    assert "pointer: unknown pointer" in capsys.readouterr().err


# ------------------------------------------------------------- server
def test_server_pointer_only_in_a_private_session(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import asyncio as aio
    import json

    import opendive.server as server_module
    from opendive.brain.loop import RunResult
    from opendive.server import SESSION_PATH, port_of, start_server
    from websockets.asyncio.client import connect

    monkeypatch.setattr(config, "user_config_path", lambda: tmp_path / "config.toml")
    monkeypatch.setattr(config, "cwd_config_path", lambda: tmp_path / "opendive.toml")
    monkeypatch.delenv("OPENDIVE_POINTER", raising=False)
    monkeypatch.delenv("OPENDIVE_DEXTER_URL", raising=False)

    seen: list[dict[str, Any]] = []

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        seen.append(kwargs)
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)

    async def scenario() -> None:
        server = await start_server(
            port=0,
            provider="fake:script",
            pointer="dexter:ws://127.0.0.1:8770/ws",
        )
        try:
            port = port_of(server)
            for extra in ({"privacy_box": [100, 80, 300, 220]}, {}):
                async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                    await ws.send(
                        json.dumps(
                            {"v": 1, "type": "session.create", "data": {"mode": "dry-run", **extra}}
                        )
                    )
                    await aio.wait_for(ws.recv(), timeout=5)
                    # A private session runs on the client's own frame: send it
                    # (lit only inside the app's window — the privacy box).
                    await ws.send(
                        json.dumps(
                            {
                                "v": 1,
                                "type": "media.frame.meta",
                                "data": {"width": W, "height": H, "ts": 1.0},
                            }
                        )
                    )
                    await ws.send(
                        server_module.HEADER.pack(server_module.FRAME_KIND, 0.0, 1) + masked_jpeg()
                    )
                    await ws.send(
                        json.dumps({"v": 1, "type": "input.text.append", "data": {"text": "hi"}})
                    )
                    while True:
                        event = json.loads(await aio.wait_for(ws.recv(), timeout=5))
                        if event["type"] == "run.finished":
                            break
        finally:
            server.close()

    aio.run(scenario())
    assert len(seen) == 2
    assert isinstance(seen[0]["pointer"], DexterPointer)  # private session: lane on
    assert seen[1]["pointer"] is None  # whole-screen session: never the pointer lane
