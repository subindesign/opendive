"""Protocol v1 server: a WebSocket session drives runs (loopback only)."""

from __future__ import annotations

import asyncio
import json
import threading
import time
from io import BytesIO
from typing import Any

import pytest
from opendive.brain.loop import RunResult
from opendive.server import (
    CONFIRM_TIMEOUT_S,
    PROTOCOL_VERSION,
    SESSION_PATH,
    ConfirmBox,
    LastFrameCapturer,
    port_of,
    start_server,
)
from opendive.telemetry import Telemetry, new_run_path
from PIL import Image, ImageDraw
from websockets.asyncio.client import connect
from websockets.asyncio.server import Server
from websockets.exceptions import ConnectionClosed


async def _run_scenario(server: Server) -> list[dict[str, Any]]:
    events: list[dict[str, Any]] = []
    port = port_of(server)
    async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
        await ws.send(
            json.dumps(
                {"v": 1, "type": "session.create", "data": {"app": "tests", "mode": "dry-run"}}
            )
        )
        events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
        await ws.send(
            json.dumps({"v": 1, "type": "input.text.append", "data": {"text": "scroll down"}})
        )
        while True:
            event = json.loads(await asyncio.wait_for(ws.recv(), timeout=10))
            events.append(event)
            if event["type"] == "run.finished":
                break
    return events


def test_server_creates_a_session_and_runs_an_instant_command() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            return await _run_scenario(server)
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["type"] == "session.created"
    assert events[0]["data"]["protocol"] == PROTOCOL_VERSION
    assert events[0]["data"]["mode"] == "dry-run"
    kinds = [event["type"] for event in events]
    assert "run.started" in kinds
    assert kinds[-1] == "run.finished"
    command = next(event for event in events if event["type"] == "computer.commands")
    assert command["data"]["verb"] == "scroll"
    finished = events[-1]["data"]
    assert finished["stop"] == "done"
    assert finished["turns"] == 1


def test_wrong_path_or_token_is_refused() -> None:
    async def scenario() -> None:
        server = await start_server(port=0, provider="fake:script", token="s3cret")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}/nope") as ws:
                with pytest.raises(ConnectionClosed):
                    await asyncio.wait_for(ws.recv(), timeout=5)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                with pytest.raises(ConnectionClosed):
                    await asyncio.wait_for(ws.recv(), timeout=5)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}?token=s3cret") as ws:
                await ws.send(json.dumps({"v": 1, "type": "ping", "data": {}}))
                reply = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                assert reply["type"] == "pong"
        finally:
            server.close()

    asyncio.run(scenario())


def test_confirm_box_waits_for_the_reply() -> None:
    sent: list[tuple[str, dict[str, Any]]] = []
    box = ConfirmBox(lambda kind, data: sent.append((kind, data)))
    results: list[bool] = []
    thread = threading.Thread(
        target=lambda: results.append(box.wait(box.open({"line": 'type "x"'}), timeout=5))
    )
    thread.start()
    deadline = time.time() + 2
    while not sent and time.time() < deadline:
        time.sleep(0.01)
    assert sent[0][0] == "confirm.request"
    request_id = sent[0][1]["id"]
    assert box.answer(request_id, False) is True
    thread.join(5)
    assert results == [False]
    assert box.answer(999, True) is False


def test_last_frame_capturer_raises_before_the_first_frame() -> None:
    from opendive.capture import CaptureTimeout, Frame

    capturer = LastFrameCapturer()
    assert not capturer.has_frame()
    with pytest.raises(CaptureTimeout):
        capturer.grab()
    capturer.set(Frame(jpeg=b"jpeg", width=4, height=3, captured_at=1.0))
    assert capturer.has_frame()
    assert capturer.grab().width == 4


def _session_message(kind: str, data: dict[str, Any]) -> str:
    return json.dumps({"v": 1, "type": kind, "data": data})


def _jpeg(box: tuple[int, int, int, int] | None) -> bytes:
    image = Image.new("RGB", (64, 64), "black")
    if box is not None:
        ImageDraw.Draw(image).rectangle(box, fill="white")
    out = BytesIO()
    image.save(out, format="JPEG", quality=95)
    return out.getvalue()


def test_memory_and_routines_supplied_by_the_client_reach_the_run(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import opendive.server as server_module

    seen: list[tuple[str, dict[str, Any]]] = []

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        seen.append((task, kwargs))
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)
    plan = {"request": "check my inbox", "target": "Mail", "steps": [{"action": "plan"}]}

    async def scenario() -> None:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_session_message("session.create", {}))
                await asyncio.wait_for(ws.recv(), timeout=5)
                await ws.send(_session_message("memory.set", {"text": "prefers short emails"}))
                await ws.send(
                    _session_message(
                        "routines.set", {"routines": [{"name": "Check Mail", "plan": plan}]}
                    )
                )
                for text in ("run check mail", "hello"):
                    await ws.send(_session_message("input.text.append", {"text": text}))
                    while True:
                        event = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                        if event["type"] == "run.finished":
                            break
        finally:
            server.close()

    asyncio.run(scenario())
    assert [task for task, _ in seen] == ["run check mail", "hello"]
    first = seen[0][1]
    assert first["memory"] == "prefers short emails"
    assert first["routine"] is not None
    assert first["routine"].request == "check my inbox"
    assert first["routine"].steps[0].action == "plan"
    assert seen[1][1]["routine"] is None


def test_invalid_memory_and_routines_are_refused() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            events: list[dict[str, Any]] = []
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_session_message("session.create", {}))
                await asyncio.wait_for(ws.recv(), timeout=5)
                await ws.send(_session_message("memory.set", {"text": "x" * 2001}))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                await ws.send(_session_message("routines.set", {"routines": "nope"}))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                await ws.send(
                    _session_message(
                        "routines.set",
                        {"routines": [{"name": "a", "plan": {"request": "x"}}]},
                    )
                )
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert [event["data"]["code"] for event in events] == [
        "invalid_memory",
        "invalid_routines",
        "invalid_routines",
    ]


def test_private_session_drops_a_frame_that_leaks_and_refuses_runs() -> None:
    import opendive.server as server_module

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            events: list[dict[str, Any]] = []
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_session_message("session.create", {"privacy_box": [16, 16, 48, 48]}))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                good = _jpeg((16, 16, 47, 47))
                header = server_module.HEADER.pack(server_module.FRAME_KIND, 0.0, 1)
                await ws.send(header + good)
                await ws.send(_session_message("ping", {}))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                bad = _jpeg((0, 0, 63, 63))
                await ws.send(server_module.HEADER.pack(server_module.FRAME_KIND, 0.0, 2) + bad)
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                await ws.send(_session_message("input.text.append", {"text": "hello"}))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert [event["type"] for event in events] == ["session.created", "pong", "error", "error"]
    assert events[2]["data"]["code"] == "privacy"
    assert events[3]["data"]["code"] == "privacy_blocked"


def test_session_create_refuses_a_malformed_privacy_box() -> None:
    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_session_message("session.create", {"privacy_box": [10, 10, 5, 5]}))
                payload: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                return payload
        finally:
            server.close()

    event = asyncio.run(scenario())
    assert event["type"] == "error"
    assert event["data"]["code"] == "invalid_privacy_box"


def test_session_create_privacy_app_reaches_the_run(monkeypatch: pytest.MonkeyPatch) -> None:
    import opendive.server as server_module

    seen: list[dict[str, Any]] = []

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        seen.append(kwargs)
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)

    async def scenario() -> None:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(
                    _session_message("session.create", {"privacy_app": "  com.example.App  "})
                )
                created = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                assert created["type"] == "session.created"
                # A private session runs on the client's own frame (never the
                # brain's full-screen grab): send one first.
                await ws.send(
                    _session_message("media.frame.meta", {"width": 64, "height": 64, "ts": 1.0})
                )
                await ws.send(
                    server_module.HEADER.pack(server_module.FRAME_KIND, 0.0, 1) + _jpeg(None)
                )
                await ws.send(_session_message("input.text.append", {"text": "hello"}))
                while True:
                    event = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                    if event["type"] == "run.finished":
                        break
        finally:
            server.close()

    asyncio.run(scenario())
    assert seen[0]["privacy_app"] == "com.example.App"


def test_session_create_refuses_an_invalid_privacy_app() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            events: list[dict[str, Any]] = []
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                for value in (5, "x" * 201):
                    await ws.send(_session_message("session.create", {"privacy_app": value}))
                    events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert [event["type"] for event in events] == ["error", "error"]
    assert [event["data"]["code"] for event in events] == [
        "invalid_privacy_app",
        "invalid_privacy_app",
    ]


def test_streamed_frames_use_the_meta_size_and_win_over_local_capture(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """P4: the app's ScreenCaptureKit frames arrive as meta + binary; the brain
    keeps their size and uses them instead of grabbing its own screen."""
    import opendive.server as server_module

    seen: dict[str, Any] = {}
    jpeg = _jpeg(None)

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        frame = kwargs["capturer"].grab()
        seen["frame"] = frame
        kwargs["reporter"].frame(1, frame)
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)
    monkeypatch.setattr(server_module, "screen_recording_trusted", lambda: True)

    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_session_message("session.create", {}))
                await asyncio.wait_for(ws.recv(), timeout=5)
                await ws.send(
                    _session_message("media.frame.meta", {"width": 320, "height": 200, "ts": 111.5})
                )
                await ws.send(server_module.HEADER.pack(server_module.FRAME_KIND, 0.0, 1) + jpeg)
                await ws.send(_session_message("input.text.append", {"text": "hello"}))
                frame_event: dict[str, Any] = {}
                while True:
                    event = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                    if event["type"] == "frame":
                        frame_event = event["data"]
                    if event["type"] == "run.finished":
                        return frame_event
        finally:
            server.close()
        raise AssertionError("no frame event")

    frame_event = asyncio.run(scenario())
    frame = seen["frame"]
    assert frame.width == 320
    assert frame.height == 200
    assert frame.captured_at == 111.5
    assert frame.jpeg == jpeg
    assert frame.source == "client"
    assert frame_event == {"turn": 1, "width": 320, "height": 200, "source": "client"}


def test_without_a_client_frame_the_brain_grabs_its_own_screen(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """P4 fallback: a session that has streamed nothing uses the brain's grab
    (`source: screen`), and the grab is closed after the run."""
    import opendive.capture as capture_module
    import opendive.server as server_module

    seen: dict[str, Any] = {}
    jpeg = _jpeg(None)

    class FakeScreenCapturer:
        def __init__(self, **kwargs: Any) -> None:
            seen["capturer_args"] = kwargs

        def grab(self) -> capture_module.Frame:
            return capture_module.Frame(jpeg=jpeg, width=64, height=48, captured_at=1.0)

        def close(self) -> None:
            seen["closed"] = True

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        seen["frame"] = kwargs["capturer"].grab()
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)
    monkeypatch.setattr(server_module, "screen_recording_trusted", lambda: True)
    monkeypatch.setattr(server_module, "ScreenCapturer", FakeScreenCapturer)

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            return await _run_scenario(server)
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[-1]["type"] == "run.finished"
    assert seen["frame"].source == "screen"
    assert seen["closed"] is True


def test_frame_meta_with_non_integer_dimensions_is_refused() -> None:
    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_session_message("session.create", {}))
                await asyncio.wait_for(ws.recv(), timeout=5)
                await ws.send(_session_message("media.frame.meta", {"width": "big", "height": 10}))
                payload: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                return payload
        finally:
            server.close()

    event = asyncio.run(scenario())
    assert event["type"] == "error"
    assert event["data"]["code"] == "invalid_frame_meta"


# -- V2.1: client-side execution (`session.create {executor: "client"}`) -------


async def _client_executor_session(
    *,
    mode: str = "drive",
    consent: bool = True,
    executor: str | None = "client",
    allow_live: bool = True,
    provider: str = "fake:script",
    answer: str = "ran",
) -> list[dict[str, Any]]:
    """One live client-executor session: the test plays the client.

    `answer`: "ran" (command.result ran=true), "refused" (ran=false with a
    note), "stop" (stop.request, then nothing), "stop-late" (stop.request,
    then the aborted plan's own command.result — the kill-switch race) or
    "confirm-no".
    """
    import opendive.server as server_module

    events: list[dict[str, Any]] = []
    server = await start_server(port=0, provider=provider, allow_live=allow_live)
    try:
        port = port_of(server)
        token = getattr(server, "token", None)
        suffix = f"?token={token}" if token else ""
        async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}{suffix}") as ws:
            create: dict[str, Any] = {
                "app": "tests",
                "mode": mode,
                "consent": consent,
                "consent_recipients": [],
            }
            if executor is not None:
                create["executor"] = executor
            await ws.send(_session_message("session.create", create))
            events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
            await ws.send(
                _session_message("media.frame.meta", {"width": 64, "height": 64, "ts": 1.0})
            )
            await ws.send(server_module.HEADER.pack(server_module.FRAME_KIND, 0.0, 1) + _jpeg(None))
            await ws.send(_session_message("input.text.append", {"text": "write an email"}))
            while True:
                event = json.loads(await asyncio.wait_for(ws.recv(), timeout=10))
                events.append(event)
                kind = event["type"]
                if kind == "computer.execute":
                    if answer in ("ran", "confirm-no"):
                        await ws.send(
                            _session_message(
                                "command.result",
                                {"id": event["data"]["id"], "ran": True, "note": ""},
                            )
                        )
                        # The screen reacts: a changed frame arrives (the loop
                        # waits up to 1.5 s for it before accepting `done`).
                        await ws.send(
                            _session_message(
                                "media.frame.meta", {"width": 64, "height": 64, "ts": 2.0}
                            )
                        )
                        await ws.send(
                            server_module.HEADER.pack(server_module.FRAME_KIND, 2.0, 2)
                            + _jpeg((0, 0, 32, 32))
                        )
                    elif answer == "refused":
                        await ws.send(
                            _session_message(
                                "command.result",
                                {
                                    "id": event["data"]["id"],
                                    "ran": False,
                                    "note": "no X11 display on this client",
                                },
                            )
                        )
                    elif answer == "stop":
                        await ws.send(_session_message("stop.request", {}))
                    elif answer == "stop-late":
                        await ws.send(_session_message("stop.request", {}))
                        await ws.send(
                            _session_message(
                                "command.result",
                                {
                                    "id": event["data"]["id"],
                                    "ran": False,
                                    "note": "stopped (Esc twice)",
                                },
                            )
                        )
                elif kind == "confirm.request":
                    if answer == "confirm-no":
                        await ws.send(
                            _session_message(
                                "confirm.reply", {"id": event["data"]["id"], "answer": False}
                            )
                        )
                elif kind in ("run.finished", "error"):
                    break
    finally:
        server.close()
    return events


def _live_env(monkeypatch: pytest.MonkeyPatch, tmp_path: Any) -> None:
    monkeypatch.setenv("OPENDIVE_DATA_DIR", str(tmp_path))
    monkeypatch.setenv("OPENDIVE_RUNS_DIR", str(tmp_path / "runs"))
    # Offline/deterministic: the focused element of this Mac's real frontmost
    # app (e.g. a message field) must not turn a test command into a confirm.
    monkeypatch.setattr("opendive.ax.focused_context", lambda: None)


def test_a_client_executor_live_run_asks_the_client_to_post_each_plan(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    """The brain gates, the client posts: computer.execute -> command.result."""
    _live_env(monkeypatch, tmp_path)
    events = asyncio.run(_client_executor_session(answer="ran"))

    kinds = [event["type"] for event in events]
    assert events[0]["type"] == "session.created"
    started = next(event for event in events if event["type"] == "run.started")
    assert started["data"]["live"] is True
    assert kinds[-1] == "run.finished"
    assert events[-1]["data"]["stop"] == "done"

    executes = [event["data"] for event in events if event["type"] == "computer.execute"]
    commands = [event["data"] for event in events if event["type"] == "computer.commands"]
    assert [execute["line"] for execute in executes] == [command["line"] for command in commands]
    assert executes[0]["line"] == "click 40 60"
    assert executes[0]["events"] == ["mouse.move 40 60", "mouse.down left", "mouse.up left"]
    assert [execute["id"] for execute in executes] == list(range(1, len(executes) + 1))
    assert "click 40 60" in [execute["line"] for execute in executes]
    assert 'type "hello world"' in [execute["line"] for execute in executes]

    outcomes = [event["data"] for event in events if event["type"] == "outcome"]
    assert outcomes and all(outcome["ran"] for outcome in outcomes)
    assert all(outcome["verdict"] == "allow" for outcome in outcomes)
    # the streamed client frame was used: the brain never grabbed its own screen
    frame = next(event["data"] for event in events if event["type"] == "frame")
    assert frame["source"] == "client"


def test_a_client_refusal_becomes_the_outcome_note_and_the_model_hears_it(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    _live_env(monkeypatch, tmp_path)
    events = asyncio.run(_client_executor_session(answer="refused"))
    outcomes = [event["data"] for event in events if event["type"] == "outcome"]
    click = next(outcome for outcome in outcomes if outcome["line"] == "click 40 60")
    assert click["ran"] is False
    assert click["note"] == "no X11 display on this client"
    assert events[-1]["data"]["stop"] == "done"


def test_a_stop_request_ends_the_run_at_once(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    _live_env(monkeypatch, tmp_path)
    events = asyncio.run(_client_executor_session(answer="stop"))
    executes = [event["data"] for event in events if event["type"] == "computer.execute"]
    assert len(executes) == 1, "the run stops before the next command"
    outcome = next(event["data"] for event in events if event["type"] == "outcome")
    assert outcome["ran"] is False
    assert outcome["note"] == "stopped (Esc twice)"
    assert events[-1]["type"] == "run.finished"
    assert events[-1]["data"]["stop"] == "stopped"


def test_a_late_command_result_after_a_stop_is_not_an_error(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    """The kill switch races the in-flight plan: stop.request resolves the
    execute, then the client's own command.result for that same id arrives —
    stale, not an unknown execution, and the run still finishes stopped."""
    _live_env(monkeypatch, tmp_path)
    events = asyncio.run(_client_executor_session(answer="stop-late"))
    assert not any(event["type"] == "error" for event in events), events
    assert events[-1]["type"] == "run.finished"
    assert events[-1]["data"]["stop"] == "stopped"


def test_a_risky_command_still_needs_the_confirmation_before_the_client_posts(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    _live_env(monkeypatch, tmp_path)
    script = tmp_path / "risky.json"
    script.write_text(json.dumps(['type "please send the money"\n', 'done "ok"\n']))
    events = asyncio.run(_client_executor_session(answer="confirm-no", provider=f"fake:{script}"))
    confirm = next(event for event in events if event["type"] == "confirm.request")
    assert confirm["data"]["timeout_s"] == int(CONFIRM_TIMEOUT_S)
    executes = [event["data"]["line"] for event in events if event["type"] == "computer.execute"]
    assert 'type "please send the money"' not in executes
    outcome = next(
        event["data"]
        for event in events
        if event["type"] == "outcome" and event["data"]["line"] == 'type "please send the money"'
    )
    assert outcome["verdict"] == "confirm"
    assert outcome["ran"] is False
    assert "declined the confirmation" in outcome["note"]


def test_an_unknown_executor_is_refused() -> None:
    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, provider="fake:script", allow_live=True)
        try:
            port = port_of(server)
            token = getattr(server, "token", None)
            suffix = f"?token={token}" if token else ""
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}{suffix}") as ws:
                await ws.send(_session_message("session.create", {"executor": "remote"}))
                payload: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                return payload
        finally:
            server.close()

    event = asyncio.run(scenario())
    assert event["type"] == "error"
    assert event["data"]["code"] == "invalid_executor"


def test_a_client_executor_still_needs_allow_live_and_consent(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    _live_env(monkeypatch, tmp_path)
    events = asyncio.run(_client_executor_session(answer="ran", allow_live=False))
    assert events[-1]["type"] == "error"
    assert events[-1]["data"]["code"] == "live_refused"
    assert not any(event["type"] == "computer.execute" for event in events)
    events = asyncio.run(_client_executor_session(answer="ran", consent=False))
    assert events[-1]["type"] == "error"
    assert events[-1]["data"]["code"] == "live_refused"


def test_a_command_result_for_an_unknown_id_is_an_error() -> None:
    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_session_message("session.create", {}))
                await asyncio.wait_for(ws.recv(), timeout=5)
                await ws.send(
                    _session_message("command.result", {"id": 99, "ran": True, "note": ""})
                )
                payload: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                return payload
        finally:
            server.close()

    event = asyncio.run(scenario())
    assert event["type"] == "error"
    assert event["data"]["code"] == "unknown_execution"


def test_client_executor_wait_reports_a_timeout_and_a_stop() -> None:
    from opendive.server.executor import Answer, ClientExecutor

    sent: list[tuple[str, dict[str, object]]] = []
    executor = ClientExecutor(lambda kind, data: sent.append((kind, data)), timeout=0.05)
    request_id = executor.open("click 40 60", ["mouse.move 40 60"])
    assert sent[0][0] == "computer.execute"
    assert sent[0][1]["id"] == request_id
    assert executor.wait(request_id) is False
    assert "did not answer" in executor.explain()

    request_id = executor.open("click 40 60", [])
    assert executor.answer(request_id, True, "") is Answer.ANSWERED
    assert executor.answer(request_id, True, "") is Answer.UNKNOWN, "an answer is taken once"
    assert executor.wait(request_id) is True

    request_id = executor.open("click 40 60", [])
    executor.stop()
    assert executor.wait(request_id) is False
    assert executor.stopped() is True
    assert executor.explain() == "stopped (Esc twice)"
    # The client's own result for the plan stop() already resolved is stale.
    assert executor.answer(request_id, False, "stopped (Esc twice)") is Answer.STALE
    assert executor.answer(999, True, "") is Answer.UNKNOWN
    executor.reset()
    assert executor.stopped() is False
    assert executor.answer(request_id, False, "") is Answer.UNKNOWN, "a new run starts clean"


def test_run_finished_clears_busy_before_the_event_is_sent() -> None:
    """A client that sends the next task right after `run.finished` is not `busy`."""
    from opendive.server import ConfirmBox, WsReporter

    order: list[str] = []

    def send(kind: str, data: dict[str, object]) -> None:
        order.append(kind)

    reporter = WsReporter(send, ConfirmBox(send), on_finish=lambda: order.append("cleared"))
    reporter.finish(stop="done", turns=1, commands=0, rejected=0)
    assert order == ["cleared", "run.finished"]


def test_history_list_returns_the_runs_in_the_runs_dir(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    _live_env(monkeypatch, tmp_path)
    runs_dir = tmp_path / "runs"
    runs_dir.mkdir(parents=True)
    older = runs_dir / "run-20200101-000000.jsonl"
    older.write_text(
        json.dumps(
            {
                "type": "run",
                "run": older.stem,
                "ts": "2020-01-01T00:00:00+00:00",
                "task": "old task",
                "turns": 0,
                "stop": "stopped",
            }
        )
        + "\n",
        encoding="utf-8",
    )
    path = new_run_path(runs_dir)
    telemetry = Telemetry(path, run=path.stem, task="scroll down")
    telemetry.turn(
        turn=1,
        clocks={},
        lines=[{"kind": "command"}, {"kind": "command"}, {"kind": "rejected"}],
    )
    telemetry.finish(turns=1, stop="done")

    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_session_message("session.create", {}))
                await asyncio.wait_for(ws.recv(), timeout=5)
                await ws.send(_session_message("history.list", {"limit": 5}))
                payload: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                return payload
        finally:
            server.close()

    event = asyncio.run(scenario())
    assert event["type"] == "history"
    runs = event["data"]["runs"]
    assert [run["id"] for run in runs] == [path.stem, older.stem]
    newest = runs[0]
    assert set(newest) == {"id", "ts", "task", "turns", "commands", "rejected", "stop"}
    assert newest["task"] == "scroll down"
    assert newest["turns"] == 1
    assert newest["commands"] == 2
    assert newest["rejected"] == 1
    assert newest["stop"] == "done"
    assert isinstance(newest["ts"], float)
    assert runs[1]["task"] == "old task"

    async def limited(limit: Any) -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_session_message("session.create", {}))
                await asyncio.wait_for(ws.recv(), timeout=5)
                await ws.send(_session_message("history.list", {"limit": limit}))
                reply: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                return list(reply["data"]["runs"])
        finally:
            server.close()

    assert [run["id"] for run in asyncio.run(limited(1))] == [path.stem]
    assert [run["id"] for run in asyncio.run(limited(0))] == [path.stem]
