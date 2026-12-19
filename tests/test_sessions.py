"""V2.5: session resume (`session.create {resume}`) and `session.list` → `sessions`.

A disconnected session is parked (for `RESUME_TTL_S` by default) and can be
resumed by id: its mode, provider, consent, executor, memory, routines,
privacy box and newest streamed frame come back. A run in flight is stopped
when its connection drops and the session is never parked running.
"""

from __future__ import annotations

import asyncio
import json
import threading
import time
from io import BytesIO
from types import SimpleNamespace
from typing import Any

import pytest
from opendive.brain.loop import RunResult
from opendive.server import SESSION_PATH, port_of, start_server
from PIL import Image
from websockets.asyncio.client import ClientConnection, connect


def _msg(kind: str, data: dict[str, Any]) -> str:
    return json.dumps({"v": 1, "type": kind, "data": data})


def _jpeg(box: tuple[int, int, int, int] | None = None) -> bytes:
    image = Image.new("RGB", (64, 64), "black")
    if box is not None:
        image.paste("white", box)
    out = BytesIO()
    image.save(out, format="JPEG", quality=95)
    return out.getvalue()


async def _recv(ws: ClientConnection, timeout: float = 5.0) -> dict[str, Any]:
    payload: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=timeout))
    return payload


async def _resume(ws: ClientConnection, session_id: str, timeout: float = 5.0) -> dict[str, Any]:
    """`session.create {resume}`; retried while the closed connection is still parking."""
    deadline = time.monotonic() + timeout
    while True:
        await ws.send(_msg("session.create", {"resume": session_id}))
        reply = await _recv(ws)
        if reply["type"] == "session.created":
            return reply
        assert reply["type"] == "error" and reply["data"]["code"] == "unknown_session", reply
        if time.monotonic() >= deadline:
            raise AssertionError(f"session {session_id} never parked: {reply}")
        await asyncio.sleep(0.05)


async def _parked_row(
    port: int, session_id: str, timeout: float = 5.0, *, token: str | None = None
) -> dict[str, Any]:
    """Poll `session.list` on its own attached session until `session_id` is parked."""
    suffix = f"?token={token}" if token else ""
    deadline = time.monotonic() + timeout
    async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}{suffix}") as ws:
        # `session.list` needs an attached session: attach a lister session.
        await ws.send(_msg("session.create", {"app": "tests-lister", "mode": "dry-run"}))
        created = await _recv(ws)
        assert created["type"] == "session.created", created
        while True:
            await ws.send(_msg("session.list", {}))
            listing = await _recv(ws)
            assert listing["type"] == "sessions", listing
            for row in listing["data"]["sessions"]:
                if row["id"] == session_id and row["connected"] is False:
                    return dict(row)
            if time.monotonic() >= deadline:
                raise AssertionError(f"session {session_id} was never parked: {listing}")
            await asyncio.sleep(0.05)
    raise AssertionError("unreachable")


def test_session_list_shows_an_attached_session() -> None:
    async def scenario() -> tuple[dict[str, Any], dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_msg("session.create", {"app": "tests", "mode": "guide"}))
                created = await _recv(ws)
                await ws.send(_msg("session.list", {}))
                listing = await _recv(ws)
                return created, listing
        finally:
            server.close()

    created, listing = asyncio.run(scenario())
    assert created["type"] == "session.created"
    assert "resumed" not in created["data"]
    assert listing["type"] == "sessions"
    rows = listing["data"]["sessions"]
    assert len(rows) == 1
    row = rows[0]
    assert row["id"] == created["data"]["session"]
    assert row["app"] == "tests"
    assert row["mode"] == "guide"
    assert row["provider"] == "fake:script"
    assert row["connected"] is True
    assert row["running"] is False
    assert isinstance(row["created"], float)
    assert isinstance(row["last_seen"], float)


def test_a_resumed_session_keeps_its_config_memory_routines_privacy_box_and_frame(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import opendive.server as server_module

    seen: dict[str, Any] = {}

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        frame = kwargs["capturer"].grab()
        seen["memory"] = kwargs["memory"]
        seen["routine"] = kwargs["routine"]
        seen["mode"] = kwargs["mode"]
        seen["privacy_app"] = kwargs["privacy_app"]
        seen["frame"] = frame
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)
    monkeypatch.setattr(server_module, "screen_recording_trusted", lambda: False)
    plan = {"request": "check my inbox", "target": "Mail", "steps": [{"action": "plan"}]}
    header = server_module.HEADER.pack(server_module.FRAME_KIND, 0.0, 1)

    async def scenario() -> tuple[dict[str, Any], dict[str, Any], dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {
                            "app": "tests",
                            "mode": "guide",
                            "privacy_box": [16, 16, 48, 48],
                            "privacy_app": "com.example.App",
                        },
                    )
                )
                created = await _recv(ws)
                assert created["type"] == "session.created"
                sid = created["data"]["session"]
                await ws.send(_msg("memory.set", {"text": "prefers short emails"}))
                await ws.send(
                    _msg("routines.set", {"routines": [{"name": "Check Mail", "plan": plan}]})
                )
                await ws.send(_msg("media.frame.meta", {"width": 64, "height": 64, "ts": 5.0}))
                await ws.send(header + _jpeg((16, 16, 47, 47)))
                await ws.send(_msg("ping", {}))
                assert (await _recv(ws))["type"] == "pong"

            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws2:
                created2 = await _resume(ws2, sid)
                await ws2.send(_msg("input.text.append", {"text": "run check mail"}))
                while True:
                    event = await _recv(ws2)
                    if event["type"] == "run.finished":
                        break
                # The restored privacy box still guards the frame stream.
                await ws2.send(_msg("media.frame.meta", {"width": 64, "height": 64, "ts": 6.0}))
                await ws2.send(header + _jpeg((0, 0, 63, 63)))
                leak = await _recv(ws2)
                await ws2.send(_msg("input.text.append", {"text": "hello"}))
                blocked = await _recv(ws2)
                return created, created2, {"leak": leak, "blocked": blocked}
        finally:
            server.close()

    created, created2, after = asyncio.run(scenario())
    sid = created["data"]["session"]
    assert created2["data"] == {"session": sid, "protocol": 1, "mode": "guide", "resumed": True}
    assert seen["memory"] == "prefers short emails"
    assert seen["routine"] is not None
    assert seen["routine"].request == "check my inbox"
    assert seen["mode"] == "guide"
    assert seen["privacy_app"] == "com.example.App"
    assert seen["frame"].width == 64
    assert seen["frame"].height == 64
    assert seen["frame"].captured_at == 5.0
    assert seen["frame"].source == "client"
    assert after["leak"]["type"] == "error"
    assert after["leak"]["data"]["code"] == "privacy"
    assert after["blocked"]["data"]["code"] == "privacy_blocked"


def test_unknown_active_and_malformed_resumes_are_refused() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            replies: list[dict[str, Any]] = []
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws1:
                await ws1.send(_msg("session.create", {"app": "one"}))
                created = await _recv(ws1)
                sid = created["data"]["session"]
                # A resume on a connection that already has a session is refused.
                await ws1.send(_msg("session.create", {"resume": sid}))
                replies.append(await _recv(ws1))

                async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws2:
                    await ws2.send(_msg("session.create", {"resume": "ffffffffffff"}))
                    replies.append(await _recv(ws2))
                    await ws2.send(_msg("session.create", {"resume": ""}))
                    replies.append(await _recv(ws2))
                    await ws2.send(_msg("session.create", {"resume": 5}))
                    replies.append(await _recv(ws2))
                    await ws2.send(_msg("session.create", {"resume": sid}))
                    replies.append(await _recv(ws2))
            return replies
        finally:
            server.close()

    replies = asyncio.run(scenario())
    assert [(reply["type"], reply["data"]["code"]) for reply in replies] == [
        ("error", "session_active"),
        ("error", "unknown_session"),
        ("error", "invalid_resume"),
        ("error", "invalid_resume"),
        ("error", "session_active"),
    ]


def test_a_parked_session_expires_after_the_ttl() -> None:
    async def scenario() -> tuple[dict[str, Any], dict[str, Any], str]:
        server = await start_server(port=0, provider="fake:script", resume_ttl=0.05)
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_msg("session.create", {"app": "tests"}))
                sid = (await _recv(ws))["data"]["session"]

            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws2:
                await ws2.send(_msg("session.create", {"app": "tests-lister", "mode": "dry-run"}))
                own = (await _recv(ws2))["data"]["session"]
                await asyncio.sleep(0.15)
                # Resume is sent on a fresh, unattached connection.
                async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws3:
                    await ws3.send(_msg("session.create", {"resume": sid}))
                    refused = await _recv(ws3)
                await ws2.send(_msg("session.list", {}))
                listing = await _recv(ws2)
                return refused, listing, own
        finally:
            server.close()

    refused, listing, own = asyncio.run(scenario())
    assert refused["type"] == "error"
    assert refused["data"]["code"] == "unknown_session"
    # Only the listing session itself remains attached; the parked one expired.
    assert [row for row in listing["data"]["sessions"] if row["id"] != own] == []


def test_a_disconnect_mid_run_stops_it_and_parks_a_not_running_session(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """The connection drops during a live run: `should_stop` turns true, the
    run finishes stopped, and the parked session is not running (resumable)."""
    import opendive.server as server_module

    seen: dict[str, Any] = {}

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        live = kwargs["live"]
        assert live is not None
        reporter = kwargs["reporter"]
        reporter.start(task=task, provider="fake", live=True)
        for _ in range(500):
            if live.should_stop():
                break
            await asyncio.sleep(0.01)
        seen["stopped"] = live.should_stop()
        reporter.finish(stop="stopped", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="stopped", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)

    async def scenario() -> tuple[str, dict[str, Any], dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", allow_live=True)
        try:
            port = port_of(server)
            token = getattr(server, "token", None)
            suffix = f"?token={token}" if token else ""
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}{suffix}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {
                            "app": "tests",
                            "mode": "background",
                            "consent": True,
                            "consent_recipients": [],
                            "executor": "client",
                        },
                    )
                )
                created = await _recv(ws)
                sid = created["data"]["session"]
                await ws.send(_msg("input.text.append", {"text": "keep going"}))
                while True:
                    event = await _recv(ws)
                    if event["type"] == "run.started":
                        break
            row = await _parked_row(port, sid, token=token)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}{suffix}") as ws2:
                resumed = await _resume(ws2, sid)
                return sid, row, resumed
        finally:
            server.close()

    sid, row, resumed = asyncio.run(scenario())
    assert seen["stopped"] is True
    assert row["running"] is False
    assert row["mode"] == "background"
    assert resumed["data"]["session"] == sid
    assert resumed["data"]["mode"] == "background"
    assert resumed["data"]["resumed"] is True


def test_a_disconnect_answers_a_pending_confirm_no_at_once(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """A run waiting on a confirmation does not sit out the 180 s timeout when
    its connection drops: the box is cancelled and the session parks."""
    import opendive.server as server_module

    seen: dict[str, Any] = {}

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        reporter = kwargs["reporter"]
        reporter.start(task=task, provider="fake", live=False)
        command = SimpleNamespace(line="press cmd+q")
        verdict = SimpleNamespace(code="quit", reason="cmd+q quits the app")
        answer = reporter.confirm(1, command, verdict)
        seen["answer"] = answer
        reporter.finish(stop="stopped", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="stopped", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)

    async def scenario() -> tuple[str, float]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_msg("session.create", {"app": "tests"}))
                sid = (await _recv(ws))["data"]["session"]
                await ws.send(_msg("input.text.append", {"text": "quit"}))
                while (await _recv(ws))["type"] != "confirm.request":
                    pass
                closed_at = time.monotonic()
            await _parked_row(port, sid, timeout=2.0)
            parked_at = time.monotonic() - closed_at
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws2:
                resumed = await _resume(ws2, sid)
                assert resumed["data"]["resumed"] is True
                return sid, parked_at
        finally:
            server.close()

    _sid, parked_at = asyncio.run(scenario())
    assert seen["answer"] is False
    assert parked_at < 3.0, "the confirm was cancelled, not timed out (180 s)"


def test_confirm_box_cancel_fails_closed() -> None:
    from opendive.server import ConfirmBox

    sent: list[tuple[str, dict[str, Any]]] = []
    box = ConfirmBox(lambda kind, data: sent.append((kind, data)))
    results: list[bool] = []
    request_id = box.open({"line": 'type "x"'})
    thread = threading.Thread(target=lambda: results.append(box.wait(request_id, timeout=30)))
    thread.start()
    deadline = time.monotonic() + 2
    while not sent and time.monotonic() < deadline:
        time.sleep(0.01)
    assert sent and sent[0][0] == "confirm.request"
    box.cancel()
    thread.join(2)
    assert results == [False]
    # A confirm opened after the cancel never sends and never waits.
    later = box.open({"line": "click 1 1"})
    assert box.wait(later, timeout=5) is False
    assert len(sent) == 1


def test_session_url_normalises_brain_urls() -> None:
    from opendive.server.client import session_url

    assert session_url("ws://127.0.0.1:8765") == "ws://127.0.0.1:8765/v1/session"
    assert (
        session_url("wss://brain.example.ts.net:8765", token="t")
        == "wss://brain.example.ts.net:8765/v1/session?token=t"
    )
    assert (
        session_url("ws://host:1/v1/session?token=z", token="t") == "ws://host:1/v1/session?token=z"
    )
    with pytest.raises(ValueError):
        session_url("http://host:1")


def test_list_sessions_reads_the_brain_list() -> None:
    from opendive.server.client import list_sessions

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", token="cli-token")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}?token=cli-token") as ws:
                await ws.send(_msg("session.create", {"app": "cli-test", "mode": "guide"}))
                await _recv(ws)
                return await list_sessions(f"ws://127.0.0.1:{port}", token="cli-token")
        finally:
            server.close()

    rows = asyncio.run(scenario())
    assert len(rows) == 1
    assert rows[0]["app"] == "cli-test"
    assert rows[0]["mode"] == "guide"
    assert rows[0]["connected"] is True


def test_the_sessions_command_prints_a_row(capsys: pytest.CaptureFixture[str]) -> None:
    async def scenario() -> int:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_msg("session.create", {"app": "cli-test", "mode": "guide"}))
                await _recv(ws)
                from opendive.cli import main

                return await asyncio.to_thread(
                    main, ["sessions", "--url", f"ws://127.0.0.1:{port}"]
                )
        finally:
            server.close()

    code = asyncio.run(scenario())
    out = capsys.readouterr().out
    assert code == 0
    assert "connected" in out
    assert "guide" in out
    assert "cli-test" in out
