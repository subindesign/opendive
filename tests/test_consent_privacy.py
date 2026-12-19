"""PRIV-2: private-mode safeguards on the brain server (offline).

- a private acting session (background/drive) must carry the target app's
  window box (`privacy_box`) or it is refused (`privacy_no_window`) — there is
  no whole-screen fallback;
- a frame held from before the private box was known (or under an earlier
  box) is dropped, so a private run cannot use an unchecked full-screen frame;
- re-sending the same box keeps the checked frame.
"""

from __future__ import annotations

import asyncio
import json
from io import BytesIO
from typing import Any

import pytest
from opendive.brain.loop import RunResult
from opendive.capture import Frame
from opendive.server import (
    FRAME_KIND,
    HEADER,
    SESSION_PATH,
    LastFrameCapturer,
    port_of,
    start_server,
)
from PIL import Image, ImageDraw
from websockets.asyncio.client import connect


def _msg(kind: str, data: dict[str, Any]) -> str:
    return json.dumps({"v": 1, "type": kind, "data": data})


def _jpeg(rect: tuple[int, int, int, int] | None) -> bytes:
    """A 64x64 JPEG: black, with a white rectangle (none: all black)."""
    image = Image.new("RGB", (64, 64), (0, 0, 0))
    if rect is not None:
        ImageDraw.Draw(image).rectangle(rect, fill=(255, 255, 255))
    out = BytesIO()
    image.save(out, format="JPEG", quality=95)
    return out.getvalue()


def test_last_frame_capturer_clear_drops_the_frame() -> None:
    capturer = LastFrameCapturer()
    assert not capturer.has_frame()
    capturer.set(Frame(jpeg=b"x", width=64, height=64, captured_at=0.0, source="client"))
    assert capturer.has_frame()
    assert capturer.latest() is not None
    capturer.clear()
    assert not capturer.has_frame()
    assert capturer.latest() is None


def test_private_acting_session_without_a_window_box_is_refused() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", allow_live=True)
        try:
            port = port_of(server)
            token = getattr(server, "token", None)
            suffix = f"?token={token}" if token else ""
            events: list[dict[str, Any]] = []
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}{suffix}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {
                            "app": "tests",
                            "mode": "background",
                            "consent": True,
                            "consent_recipients": [],
                            "privacy_app": "com.example.App",
                        },
                    )
                )
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                # The client does stream a (black) frame: the run must still be
                # refused because no target window (privacy_box) was verified.
                await ws.send(_msg("media.frame.meta", {"width": 64, "height": 64, "ts": 1.0}))
                await ws.send(HEADER.pack(FRAME_KIND, 0.0, 1) + _jpeg(None))
                await ws.send(_msg("input.text.append", {"text": "hello"}))
                while True:
                    event = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                    events.append(event)
                    if event["type"] in ("error", "run.finished"):
                        break
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["type"] == "session.created"
    assert events[-1]["type"] == "error"
    assert events[-1]["data"]["code"] == "privacy_no_window"
    assert "on-screen window" in events[-1]["data"]["message"]


def test_private_frame_held_before_the_box_is_dropped() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", allow_live=True)
        try:
            port = port_of(server)
            token = getattr(server, "token", None)
            suffix = f"?token={token}" if token else ""
            events: list[dict[str, Any]] = []
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}{suffix}") as ws:
                await ws.send(_msg("session.create", {"app": "tests", "mode": "dry-run"}))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                # A whole-screen (all lit) frame arrives before private mode is set.
                await ws.send(_msg("media.frame.meta", {"width": 64, "height": 64, "ts": 1.0}))
                await ws.send(HEADER.pack(FRAME_KIND, 0.0, 1) + _jpeg((0, 0, 63, 63)))
                await ws.send(_msg("ping", {}))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                # Private mode is switched on with the target app's box: the
                # unchecked frame must not be reused for a run.
                await ws.send(
                    _msg(
                        "session.create",
                        {
                            "mode": "dry-run",
                            "privacy_app": "com.example.App",
                            "privacy_box": [16, 16, 48, 48],
                        },
                    )
                )
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                await ws.send(_msg("input.text.append", {"text": "hello"}))
                while True:
                    event = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                    events.append(event)
                    if event["type"] in ("error", "run.finished"):
                        break
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert [event["type"] for event in events[:3]] == ["session.created", "pong", "session.created"]
    assert events[-1]["type"] == "error"
    assert events[-1]["data"]["code"] == "privacy_no_frame"


def test_private_app_without_a_box_refuses_a_lit_frame() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            events: list[dict[str, Any]] = []
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {"app": "tests", "mode": "dry-run", "privacy_app": "com.example.App"},
                    )
                )
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                # No box was verified (the target has no on-screen window): a
                # black frame passes, a frame with content is refused and the
                # session is blocked.
                await ws.send(_msg("media.frame.meta", {"width": 64, "height": 64, "ts": 1.0}))
                await ws.send(HEADER.pack(FRAME_KIND, 0.0, 1) + _jpeg(None))
                await ws.send(_msg("ping", {}))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                await ws.send(HEADER.pack(FRAME_KIND, 0.0, 2) + _jpeg((16, 16, 47, 47)))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                await ws.send(_msg("input.text.append", {"text": "hello"}))
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert [event["type"] for event in events] == ["session.created", "pong", "error", "error"]
    assert events[2]["data"]["code"] == "privacy"
    assert "no verified window box" in events[2]["data"]["message"]
    assert events[3]["data"]["code"] == "privacy_blocked"


def test_private_same_box_keeps_the_checked_frame(monkeypatch: pytest.MonkeyPatch) -> None:
    import opendive.server as server_module

    seen: list[dict[str, Any]] = []

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        frame = kwargs["capturer"].grab()
        seen.append(
            {"width": frame.width, "height": frame.height, "privacy_app": kwargs["privacy_app"]}
        )
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)
    monkeypatch.setattr(server_module, "screen_recording_trusted", lambda: False)

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            events: list[dict[str, Any]] = []
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                create = {
                    "app": "tests",
                    "mode": "dry-run",
                    "privacy_app": "com.example.App",
                    "privacy_box": [16, 16, 48, 48],
                }
                await ws.send(_msg("session.create", create))
                await asyncio.wait_for(ws.recv(), timeout=5)
                await ws.send(_msg("media.frame.meta", {"width": 64, "height": 64, "ts": 1.0}))
                await ws.send(HEADER.pack(FRAME_KIND, 0.0, 1) + _jpeg((16, 16, 47, 47)))
                await ws.send(_msg("ping", {}))
                await asyncio.wait_for(ws.recv(), timeout=5)
                # Same app and box again (a reconnect/state update): the checked
                # frame is still valid.
                await ws.send(_msg("session.create", create))
                await asyncio.wait_for(ws.recv(), timeout=5)
                await ws.send(_msg("input.text.append", {"text": "hello"}))
                while True:
                    event = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                    events.append(event)
                    if event["type"] in ("error", "run.finished"):
                        break
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[-1]["type"] == "run.finished"
    assert seen == [{"width": 64, "height": 64, "privacy_app": "com.example.App"}]
