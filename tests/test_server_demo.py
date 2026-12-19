"""FM-3: the Demo model on the brain server is always a demo session.

A provider of `demo` — or `fake:script` marked as demo (what `opendive serve
--provider demo` becomes) — is scripted and never live: every session created
with it is forced to dry-run/guide (even when the client asks for
background/drive or sends `client.state`), it stays locked after a resume, and
the server refuses `allow_live` for it.
"""

from __future__ import annotations

import asyncio
import json
import time
from io import BytesIO
from types import SimpleNamespace
from typing import Any, cast

from opendive.server import SESSION_PATH, port_of, start_server
from PIL import Image
from websockets.asyncio.client import ClientConnection, connect
from websockets.asyncio.server import ServerConnection


def _msg(kind: str, data: dict[str, Any]) -> str:
    return json.dumps({"v": 1, "type": kind, "data": data})


def _jpeg() -> bytes:
    image = Image.new("RGB", (64, 64), "black")
    out = BytesIO()
    image.save(out, format="JPEG", quality=95)
    return out.getvalue()


async def _recv(ws: ClientConnection, timeout: float = 10.0) -> dict[str, Any]:
    payload: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=timeout))
    return payload


async def _send_frame(ws: ClientConnection) -> None:
    import opendive.server as server_module

    await ws.send(_msg("media.frame.meta", {"width": 64, "height": 64, "ts": 1.0}))
    header = server_module.HEADER.pack(server_module.FRAME_KIND, 0.0, 1)
    await ws.send(header + _jpeg())


async def _run_until_finished(ws: ClientConnection) -> list[dict[str, Any]]:
    """Send one task and collect its events up to `run.finished`."""
    await ws.send(_msg("input.text.append", {"text": "write an email"}))
    events: list[dict[str, Any]] = []
    while True:
        event = await _recv(ws)
        events.append(event)
        if event["type"] == "run.finished":
            return events


def _drive_events(events: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [event for event in events if event["type"] == "computer.execute"]


def test_a_demo_provider_forces_dry_run_even_when_the_client_asks_for_drive() -> None:
    """Server provider `demo` + `--allow-live`: drive is forced to dry-run, never live."""

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="demo", allow_live=True)
        try:
            events: list[dict[str, Any]] = []
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {"app": "tests", "mode": "drive", "consent": True, "executor": "client"},
                    )
                )
                events.append(await _recv(ws))
                # `client.state` must not lift a demo session into a live mode.
                await ws.send(_msg("client.state", {"mode": "drive"}))
                await ws.send(_msg("ping", {}))
                assert (await _recv(ws))["type"] == "pong"
                await _send_frame(ws)
                events.extend(await _run_until_finished(ws))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    created = events[0]
    assert created["type"] == "session.created"
    assert created["data"]["mode"] == "dry-run"
    started = next(event for event in events if event["type"] == "run.started")
    assert started["data"]["live"] is False
    assert started["data"]["provider"] == "fake:script"
    assert events[-1]["type"] == "run.finished"
    assert events[-1]["data"]["stop"] == "done"
    assert _drive_events(events) == [], "a demo session never posts input"
    assert any(event["type"] == "computer.commands" for event in events)


def test_session_create_provider_demo_is_a_demo_session_on_a_live_server() -> None:
    """A client asking for provider `demo` is a demo session even on a live server."""

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", allow_live=True)
        try:
            events: list[dict[str, Any]] = []
            port = port_of(server)
            token = getattr(server, "token", None)
            suffix = f"?token={token}" if token else ""
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}{suffix}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {
                            "app": "tests",
                            "provider": "demo",
                            "mode": "drive",
                            "consent": True,
                            "executor": "client",
                        },
                    )
                )
                events.append(await _recv(ws))
                await _send_frame(ws)
                events.extend(await _run_until_finished(ws))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["type"] == "session.created"
    assert events[0]["data"]["mode"] == "dry-run"
    started = next(event for event in events if event["type"] == "run.started")
    assert started["data"]["live"] is False
    assert started["data"]["provider"] == "fake:script", "demo runs the scripted provider"
    assert events[-1]["data"]["stop"] == "done"
    assert _drive_events(events) == []


def test_a_demo_server_keeps_a_session_on_the_scripted_provider() -> None:
    """On a demo server even an explicit other provider stays the scripted Demo."""

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", allow_live=True, demo=True)
        try:
            events: list[dict[str, Any]] = []
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {
                            "app": "tests",
                            "provider": "openai:gpt-6-luna",
                            "mode": "drive",
                            "consent": True,
                            "executor": "client",
                        },
                    )
                )
                events.append(await _recv(ws))
                await _send_frame(ws)
                events.extend(await _run_until_finished(ws))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["data"]["mode"] == "dry-run"
    started = next(event for event in events if event["type"] == "run.started")
    assert started["data"]["provider"] == "fake:script"
    assert started["data"]["live"] is False
    assert events[-1]["data"]["stop"] == "done"
    assert _drive_events(events) == []


def test_fake_script_marked_as_demo_refuses_live_and_keeps_guide() -> None:
    """`opendive serve --provider demo` passes demo=True with `fake:script`."""

    async def scenario() -> tuple[dict[str, Any], dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", allow_live=True, demo=True)
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {"app": "tests", "mode": "drive", "consent": True, "executor": "client"},
                    )
                )
                drive = await _recv(ws)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_msg("session.create", {"app": "tests", "mode": "guide"}))
                guide = await _recv(ws)
            return drive, guide
        finally:
            server.close()

    drive, guide = asyncio.run(scenario())
    assert drive["type"] == "session.created"
    assert drive["data"]["mode"] == "dry-run"
    assert guide["type"] == "session.created"
    assert guide["data"]["mode"] == "guide", "guide is allowed in a demo session"


def test_a_parked_demo_session_stays_dry_run_after_resume() -> None:
    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, provider="demo", allow_live=True, resume_ttl=5.0)
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_msg("session.create", {"app": "tests", "mode": "drive"}))
                created = await _recv(ws)
                assert created["data"]["mode"] == "dry-run"
                session_id = str(created["data"]["session"])
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                deadline = time.monotonic() + 5.0
                while True:
                    await ws.send(_msg("session.create", {"resume": session_id, "mode": "drive"}))
                    reply = await _recv(ws)
                    if reply["type"] == "session.created":
                        return dict(reply["data"])
                    assert reply["data"]["code"] == "unknown_session", reply
                    if time.monotonic() >= deadline:
                        raise AssertionError(f"session never parked: {reply}")
                    await asyncio.sleep(0.05)
        finally:
            server.close()

    resumed = asyncio.run(scenario())
    assert resumed["resumed"] is True
    assert resumed["mode"] == "dry-run", "a resumed demo session never goes live"


def test_the_handler_refuses_allow_live_for_a_demo_provider_or_marked_fake_script() -> None:
    import opendive.server as server_module

    async def scenario() -> list[tuple[bool, bool]]:
        out: list[tuple[bool, bool]] = []
        for provider, demo in (
            ("demo", False),
            ("fake:script", True),
            ("fake:script", False),
        ):
            ws = cast(
                ServerConnection,
                SimpleNamespace(request=SimpleNamespace(path=SESSION_PATH)),
            )
            session = server_module._handler(
                ws, provider=provider, token=None, allow_live=True, demo=demo
            )
            assert session is not None
            out.append((session.allow_live, session.demo))
        return out

    assert asyncio.run(scenario()) == [
        (False, True),
        (False, True),
        (True, False),
    ]
