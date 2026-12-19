"""Protocol v1 server: client accessibility tables (`ax.elements`, `ax.query`, `ax.result`)."""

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
    SESSION_PATH,
    AxQueries,
    port_of,
    start_server,
)
from PIL import Image
from websockets.asyncio.client import connect

W, H = 128, 96
PRIVACY_APP = "com.example.App"

FIELD: dict[str, Any] = dict(
    n=1, role="AXTextField", placeholder="Search", id="search-field", x=4, y=10, w=80, h=16
)
SEARCH: dict[str, Any] = dict(
    n=2, role="AXButton", title="Search", id="search-button", x=90, y=10, w=30, h=16
)
SEND: dict[str, Any] = dict(
    n=3, role="AXButton", title="Send", id="send-button", x=4, y=60, w=30, h=16
)


def _msg(kind: str, data: dict[str, Any]) -> str:
    return json.dumps({"v": 1, "type": kind, "data": data})


def _payload(*els: dict[str, Any], table_id: str = "t1", seq: int = 17) -> dict[str, Any]:
    return {
        "table": table_id,
        "frame_seq": seq,
        "frame": [W, H],
        "elements": [dict(e) for e in els] or [dict(FIELD), dict(SEARCH), dict(SEND)],
    }


def _jpeg() -> bytes:
    image = Image.new("RGB", (W, H), "black")
    out = BytesIO()
    image.save(out, format="JPEG", quality=90)
    return out.getvalue()


async def _recv(ws: Any, timeout: float = 5) -> dict[str, Any]:
    raw = await asyncio.wait_for(ws.recv(), timeout=timeout)
    return dict(json.loads(raw))


async def _send_frame(ws: Any, ts: float = 1.0) -> None:
    import opendive.server as server_module

    await ws.send(_msg("media.frame.meta", {"width": W, "height": H, "ts": ts}))
    await ws.send(server_module.HEADER.pack(server_module.FRAME_KIND, ts, 1) + _jpeg())


def test_ax_elements_is_refused_without_a_target_app() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            events: list[dict[str, Any]] = []
            url = f"ws://127.0.0.1:{port}{SESSION_PATH}"
            async with connect(url) as ws:
                await ws.send(_msg("session.create", {}))
                events.append(await _recv(ws))
                await ws.send(_msg("ax.elements", _payload()))
                events.append(await _recv(ws))
            async with connect(url) as ws:
                await ws.send(_msg("session.create", {"privacy_box": [0, 0, 64, 64]}))
                events.append(await _recv(ws))
                await ws.send(_msg("ax.elements", _payload()))
                events.append(await _recv(ws))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert [event["type"] for event in events] == [
        "session.created",
        "error",
        "session.created",
        "error",
    ]
    assert [event["data"]["code"] for event in (events[1], events[3])] == [
        "ax_elements_refused",
        "ax_elements_refused",
    ]


def test_ax_elements_malformed_is_refused_and_valid_is_quiet() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_msg("session.create", {"privacy_app": PRIVACY_APP}))
                events = [await _recv(ws)]
                await ws.send(
                    _msg(
                        "ax.elements",
                        {"table": "t1", "frame_seq": 1, "frame": [W, H], "elements": "nope"},
                    )
                )
                events.append(await _recv(ws))
                await ws.send(_msg("ax.elements", _payload()))
                await ws.send(_msg("ping", {}))
                events.append(await _recv(ws))
                return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["type"] == "session.created"
    assert events[1]["type"] == "error"
    assert events[1]["data"]["code"] == "invalid_ax_elements"
    assert events[2]["type"] == "pong", "a valid ax.elements has no error reply"


def test_pushed_ax_elements_table_is_stored_and_skips_ax_query(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import opendive.server as server_module

    seen: dict[str, Any] = {}

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        store = kwargs["elements_store"]
        table = store.for_frame(W, H)
        seen["table"] = None if table is None else (table.table, table.frame_seq, len(table))
        seen["row"] = store.row(2, W, H)
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)

    async def scenario() -> tuple[dict[str, Any], list[dict[str, Any]]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {"privacy_app": PRIVACY_APP, "capabilities": ["ax.query", "ax.elements"]},
                    )
                )
                created = await _recv(ws)
                await _send_frame(ws)
                await ws.send(_msg("ax.elements", _payload()))
                await ws.send(
                    _msg(
                        "ax.elements",
                        {"table": "t1", "frame_seq": 20, "frame": [W, H], "unchanged": True},
                    )
                )
                await ws.send(_msg("input.text.append", {"text": "hello"}))
                events: list[dict[str, Any]] = []
                while True:
                    event = await _recv(ws, timeout=10)
                    events.append(event)
                    if event["type"] == "run.finished":
                        return created, events
        finally:
            server.close()

    created, events = asyncio.run(scenario())
    assert created["type"] == "session.created"
    assert "ax.query" not in [event["type"] for event in events]
    assert not [event for event in events if event["type"] == "error"]
    assert seen["table"] == ("t1", 20, 3), "unchanged advanced frame_seq"
    row = seen["row"]
    assert row is not None and row.title == "Search"
    assert (row.width, row.height) == (30, 16)


def test_ax_query_is_sent_and_ax_result_populates_the_store(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import opendive.server as server_module

    seen: dict[str, Any] = {}

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        store = kwargs["elements_store"]
        seen["latest"] = store.latest
        seen["row"] = store.row(1, W, H)
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)

    async def scenario() -> tuple[list[dict[str, Any]], dict[str, Any] | None]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {"privacy_app": PRIVACY_APP, "capabilities": ["ax.query", "ax.elements"]},
                    )
                )
                await _recv(ws)
                await _send_frame(ws)
                await ws.send(_msg("input.text.append", {"text": "hello"}))
                events: list[dict[str, Any]] = []
                query: dict[str, Any] | None = None
                while True:
                    event = await _recv(ws, timeout=10)
                    events.append(event)
                    if event["type"] == "ax.query":
                        query = event["data"]
                        await ws.send(
                            _msg(
                                "ax.result",
                                {
                                    "query_id": query["query_id"],
                                    "app": PRIVACY_APP,
                                    "elements": [
                                        {
                                            "n": 1,
                                            "role": "AXButton",
                                            "title": "Send",
                                            "x": 2,
                                            "y": 3,
                                            "w": 40,
                                            "h": 20,
                                        }
                                    ],
                                    "frame": [W, H],
                                },
                            )
                        )
                    if event["type"] == "run.finished":
                        return events, query
        finally:
            server.close()

    events, query = asyncio.run(scenario())
    assert query is not None
    assert set(query) == {"query_id", "app"}
    assert isinstance(query["query_id"], str) and query["query_id"]
    assert query["app"] == PRIVACY_APP
    assert events[0]["type"] == "ax.query", "the query is sent before the run starts"
    assert events[-1]["type"] == "run.finished"
    assert not [event for event in events if event["type"] == "error"]
    assert seen["latest"] is not None and len(seen["latest"]) == 1
    row = seen["row"]
    assert row is not None and row.title == "Send"
    assert (row.x, row.y, row.width, row.height) == (2, 3, 40, 20)


@pytest.mark.parametrize(
    ("create_extra", "expect_query"),
    [
        ({}, True),
        ({"capabilities": []}, False),
        ({"capabilities": ["ax.query"]}, True),
        ({"capabilities": ["ax.elements"]}, False),
    ],
)
def test_ax_query_is_gated_by_advertised_capabilities(
    monkeypatch: pytest.MonkeyPatch,
    create_extra: dict[str, Any],
    expect_query: bool,
) -> None:
    import opendive.server as server_module

    monkeypatch.setattr(server_module, "AX_QUERY_TIMEOUT_S", 0.05)
    seen: dict[str, Any] = {}

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        seen["latest"] = kwargs["elements_store"].latest
        kwargs["reporter"].finish(stop="done", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                create = {"privacy_app": PRIVACY_APP, **create_extra}
                await ws.send(_msg("session.create", create))
                await _recv(ws)
                await _send_frame(ws)
                await ws.send(_msg("input.text.append", {"text": "hello"}))
                events: list[dict[str, Any]] = []
                while True:
                    event = await _recv(ws, timeout=10)
                    events.append(event)
                    if event["type"] == "run.finished":
                        return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    kinds = [event["type"] for event in events]
    assert ("ax.query" in kinds) is expect_query
    assert kinds[-1] == "run.finished"
    assert not [event for event in events if event["type"] == "error"]
    assert seen["latest"] is None, "no reply (or no query): the store stays empty"


def test_ax_result_for_an_unknown_query_and_invalid_capabilities_are_errors() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(_msg("session.create", {"capabilities": "ax.query"}))
                events = [await _recv(ws)]
                await ws.send(_msg("session.create", {}))
                events.append(await _recv(ws))
                await ws.send(_msg("ax.result", {"query_id": "nope", "app": None, "elements": []}))
                events.append(await _recv(ws))
                await ws.send(_msg("ax.result", {"query_id": 5, "app": None, "elements": []}))
                events.append(await _recv(ws))
                return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["type"] == "error"
    assert events[0]["data"]["code"] == "invalid_capabilities"
    assert events[1]["type"] == "session.created"
    assert [event["data"]["code"] for event in (events[2], events[3])] == [
        "unknown_ax_query",
        "unknown_ax_query",
    ]


def test_server_run_resolves_click_from_the_client_table(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    """End to end: a pushed table resolves `click #2` to the client's pixels."""
    monkeypatch.setenv("OPENDIVE_DATA_DIR", str(tmp_path))
    monkeypatch.setenv("OPENDIVE_RUNS_DIR", str(tmp_path / "runs"))
    script = tmp_path / "clienttable.json"
    script.write_text(json.dumps(["click #2\n", 'done "ok"\n']), encoding="utf-8")

    async def scenario() -> tuple[dict[str, Any], list[dict[str, Any]]]:
        server = await start_server(port=0, provider=f"fake:{script}")
        try:
            port = port_of(server)
            async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {
                            "app": "tests",
                            "mode": "dry-run",
                            "privacy_app": PRIVACY_APP,
                            "capabilities": ["ax.query", "ax.elements"],
                        },
                    )
                )
                created = await _recv(ws)
                await _send_frame(ws)
                await ws.send(_msg("ax.elements", _payload()))
                await ws.send(_msg("input.text.append", {"text": "click the search button"}))
                events: list[dict[str, Any]] = []
                while True:
                    event = await _recv(ws, timeout=10)
                    events.append(event)
                    if event["type"] == "run.finished":
                        return created, events
        finally:
            server.close()

    created, events = asyncio.run(scenario())
    assert created["type"] == "session.created"
    assert not [event for event in events if event["type"] == "error"]
    assert "ax.query" not in [event["type"] for event in events]
    commands = [event["data"] for event in events if event["type"] == "computer.commands"]
    assert commands[0]["line"] == "click 105 18"
    assert events[-1]["type"] == "run.finished"
    assert events[-1]["data"]["stop"] == "done"


def test_ax_queries_answer_timeout_and_cancel() -> None:
    sent: list[tuple[str, dict[str, Any]]] = []
    queries = AxQueries(lambda kind, data: sent.append((kind, data)), timeout=1.0)
    results: list[dict[str, Any] | None] = []
    thread = threading.Thread(target=lambda: results.append(queries.query(app=PRIVACY_APP)))
    thread.start()
    deadline = time.time() + 2
    while not sent and time.time() < deadline:
        time.sleep(0.01)
    assert sent and sent[0][0] == "ax.query"
    request = sent[0][1]
    assert set(request) == {"query_id", "app"}
    assert request["app"] == PRIVACY_APP
    reply = {"query_id": request["query_id"], "app": PRIVACY_APP, "elements": []}
    assert queries.answer(request["query_id"], reply) is True
    thread.join(2)
    assert results == [reply]
    assert queries.answer(request["query_id"], reply) is False, "an answer is taken once"
    assert queries.answer("nope", reply) is False
    assert queries.answer(5, reply) is False

    timed_out = AxQueries(lambda kind, data: sent.append((kind, data)), timeout=0.05)
    assert timed_out.query(app=PRIVACY_APP) is None

    slow_sent: list[tuple[str, dict[str, Any]]] = []
    slow = AxQueries(lambda kind, data: slow_sent.append((kind, data)), timeout=5.0)
    cancelled: list[dict[str, Any] | None] = []
    waiter = threading.Thread(target=lambda: cancelled.append(slow.query()))
    waiter.start()
    deadline = time.time() + 2
    while not slow_sent and time.time() < deadline:
        time.sleep(0.01)
    slow.cancel()
    waiter.join(2)
    assert cancelled == [None]
