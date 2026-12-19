"""Security fixes B2/B5 + Phase 3: server auth, malformed envelopes, provider specs.

An `--allow-live` server always has a token (generated when none was given,
kept on `server.token` and printed in the URL); browser Origin headers are
refused; a session must exist before input / list / history; malformed
envelopes answer a protocol error without dropping the connection; and a
client-chosen provider spec is validated.
"""

from __future__ import annotations

import asyncio
import json
import threading
import time
from typing import Any, cast

import pytest
from opendive import cli
from opendive.server import (
    SESSION_PATH,
    ConfirmBox,
    WsReporter,
    port_of,
    server_url,
    start_server,
)
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed


def _msg(kind: str, data: dict[str, Any]) -> str:
    return json.dumps({"v": 1, "type": kind, "data": data})


def _url(server: Any, *, path: str = SESSION_PATH) -> str:
    token = getattr(server, "token", None)
    suffix = f"?token={token}" if token else ""
    return f"ws://127.0.0.1:{port_of(server)}{path}{suffix}"


async def _recv(ws: Any, timeout: float = 5.0) -> dict[str, Any]:
    payload: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=timeout))
    return payload


def test_allow_live_server_generates_a_token_and_refuses_without_it() -> None:
    async def scenario() -> tuple[str | None, bool]:
        server = await start_server(port=0, provider="fake:script", allow_live=True)
        try:
            token = getattr(server, "token", None)
            assert isinstance(token, str) and len(token) >= 32
            async with connect(_url(server, path=SESSION_PATH).split("?")[0]) as ws:
                try:
                    await asyncio.wait_for(ws.recv(), timeout=2)
                    refused = False
                except ConnectionClosed:
                    refused = True
            async with connect(_url(server)) as ws:
                await ws.send(_msg("ping", {}))
                assert (await _recv(ws))["type"] == "pong"
            return token, refused
        finally:
            server.close()

    token, refused = asyncio.run(scenario())
    assert token and refused


def test_origin_header_is_refused_even_with_a_valid_token() -> None:
    async def scenario() -> bool:
        server = await start_server(port=0, provider="fake:script", allow_live=True, token="tok")
        try:
            async with connect(
                _url(server), additional_headers={"Origin": "https://evil.example"}
            ) as ws:
                try:
                    await asyncio.wait_for(ws.recv(), timeout=2)
                    return False
                except ConnectionClosed:
                    return True
        finally:
            server.close()

    assert asyncio.run(scenario()) is True


def test_cli_serve_allow_live_generates_a_token_and_prints_the_url(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    from opendive import server

    seen: dict[str, Any] = {}
    monkeypatch.setattr(server, "serve_forever", lambda **kwargs: seen.update(kwargs))

    assert cli.main(["serve", "--port", "0", "--provider", "fake:script", "--allow-live"]) == 0
    generated = seen["token"]
    assert isinstance(generated, str) and len(generated) >= 32
    assert "token=" in server_url("127.0.0.1", 8765, token=generated)

    # A dry-run server keeps its old (no-token) behaviour; an explicit token wins.
    seen.clear()
    assert cli.main(["serve", "--port", "0", "--provider", "fake:script"]) == 0
    assert seen["token"] is None
    seen.clear()
    assert cli.main(["serve", "--port", "0", "--token", "abc"]) == 0
    assert seen["token"] == "abc"
    capsys.readouterr()


def test_input_list_and_history_need_an_attached_session() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            events: list[dict[str, Any]] = []
            async with connect(_url(server)) as ws:
                await ws.send(_msg("input.text.append", {"text": "hello"}))
                events.append(await _recv(ws))
                await ws.send(_msg("session.list", {}))
                events.append(await _recv(ws))
                await ws.send(_msg("history.list", {}))
                events.append(await _recv(ws))
                # The connection is still alive: attach, then the same queries work.
                await ws.send(_msg("session.create", {"app": "tests"}))
                assert (await _recv(ws))["type"] == "session.created"
                await ws.send(_msg("session.list", {}))
                events.append(await _recv(ws))
                await ws.send(_msg("history.list", {}))
                events.append(await _recv(ws))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert [event["data"]["code"] for event in events[:3]] == [
        "no_session",
        "no_session",
        "no_session",
    ]
    assert events[3]["type"] == "sessions"
    assert events[4]["type"] == "history"


def test_malformed_envelopes_answer_protocol_error_and_keep_the_connection() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script")
        try:
            events: list[dict[str, Any]] = []
            async with connect(_url(server)) as ws:
                await ws.send("not json at all")
                events.append(await _recv(ws))
                await ws.send("[1, 2, 3]")
                events.append(await _recv(ws))
                await ws.send(json.dumps({"v": 1, "type": "ping", "data": []}))
                events.append(await _recv(ws))
                await ws.send(json.dumps({"v": 1, "data": {}}))
                events.append(await _recv(ws))
                await ws.send(_msg("ping", {}))
                events.append(await _recv(ws))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert [event["type"] for event in events] == [
        "error",
        "error",
        "error",
        "error",
        "pong",
    ]
    assert events[0]["data"]["code"] == "bad_json"
    assert events[1]["data"]["code"] == "protocol_error"
    assert events[2]["data"]["code"] == "protocol_error"
    assert events[3]["data"]["code"] == "protocol_error"


def test_client_chosen_provider_spec_is_validated(tmp_path: Any) -> None:
    script = tmp_path / "script.json"
    script.write_text(json.dumps(['done "ok"\n']), encoding="utf-8")

    async def create(spec: Any) -> dict[str, Any]:
        server = await start_server(port=0, provider="fake:script")
        try:
            async with connect(_url(server)) as ws:
                await ws.send(_msg("session.create", {"provider": spec, "mode": "dry-run"}))
                return await _recv(ws)
        finally:
            server.close()

    async def scenario() -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for bad in (
            "fake:/etc/passwd",
            f"fake:{script}",
            "unknown:model",
            "openai:",
            5,
            {"vendor": "openai"},
            "openai:gpt-6 with space",
        ):
            out.append(await create(bad))
        out.append(await create("fake:script"))
        out.append(await create("fake:bad"))
        out.append(await create("openai:gpt-6"))
        out.append(await create("demo"))
        return out

    events = asyncio.run(scenario())
    bad_events, good_events = events[:7], events[7:]
    assert all(
        event["type"] == "error" and event["data"]["code"] == "invalid_provider"
        for event in bad_events
    ), bad_events
    assert all(event["type"] == "session.created" for event in good_events), good_events
    assert good_events[3]["data"]["mode"] == "dry-run"  # demo is scripted dry-run


def test_client_live_gate_forwards_target_name_and_context() -> None:
    """B1: the client-executor gate wrapper forwards context to gate_check."""
    from opendive import _core
    from opendive.safety.gate import call_gate
    from opendive.server.executor import ClientExecutor, make_client_live

    prepared = make_client_live(ClientExecutor(lambda kind, data: None))
    assert not isinstance(prepared, str)
    command = _core.parse_line("press return").command
    assert command is not None
    verdict = call_gate(prepared.gate, command, context="AXTextArea Message")
    assert (verdict.action, verdict.code) == ("confirm", "confirm_return_send")


def test_client_live_gate_passes_context_to_gate_check(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """P4-B3: the client-executor gate forwards context on both gate calls."""
    from types import SimpleNamespace

    from opendive import _core
    from opendive.server import executor as executor_module
    from opendive.server.executor import ClientExecutor, make_client_live

    monkeypatch.setattr(executor_module, "gate_available", lambda: True)
    seen: list[tuple[str | None, float | None, str | None]] = []

    def fake_check(
        command: _core.Command,
        *,
        target_name: str | None = None,
        risk_score: float | None = None,
        context: str | None = None,
    ) -> SimpleNamespace:
        del command
        seen.append((target_name, risk_score, context))
        return SimpleNamespace(wants_risk=risk_score is None)

    monkeypatch.setattr(executor_module, "gate_check", fake_check)
    prepared = make_client_live(ClientExecutor(lambda kind, data: None))
    assert not isinstance(prepared, str)
    command = _core.parse_line("press return").command
    assert command is not None
    verdict = cast(Any, prepared.gate)(
        command, target_name='button "Send"', context="AXTextArea Message in Terminal"
    )
    assert verdict.wants_risk is False
    assert [entry[0] for entry in seen] == ['button "Send"', 'button "Send"']
    assert [entry[2] for entry in seen] == [
        "AXTextArea Message in Terminal",
        "AXTextArea Message in Terminal",
    ]
    assert seen[0][1] is None and seen[1][1] is not None


def test_ws_reporter_confirm_is_refused_once_the_session_was_stopped() -> None:
    sent: list[tuple[str, dict[str, Any]]] = []
    box = ConfirmBox(lambda kind, data: sent.append((kind, data)))
    reporter = WsReporter(
        lambda kind, data: sent.append((kind, data)), box, should_stop=lambda: True
    )
    results: list[bool] = []
    command = _FakeCommand()
    verdict = _FakeVerdict()

    def answer_after_request() -> None:
        deadline = time.monotonic() + 2
        while not sent and time.monotonic() < deadline:
            time.sleep(0.01)
        box.answer(sent[0][1]["id"], True)

    thread = threading.Thread(target=answer_after_request)
    thread.start()
    results.append(reporter.confirm(1, cast(Any, command), cast(Any, verdict)))
    thread.join(2)
    assert results == [False]  # a yes that raced a stop is still a No


class _FakeCommand:
    line = "click 10 20"


class _FakeVerdict:
    code = "risk_score"
    reason = "risky"


def test_confirm_cancel_pending_is_immediate_and_does_not_break_later_confirms() -> None:
    sent: list[tuple[str, dict[str, Any]]] = []
    box = ConfirmBox(lambda kind, data: sent.append((kind, data)))
    request_id = box.open({"line": 'type "x"'})
    results: list[bool] = []
    thread = threading.Thread(target=lambda: results.append(box.wait(request_id, timeout=30)))
    thread.start()
    deadline = time.monotonic() + 2
    while not sent and time.monotonic() < deadline:
        time.sleep(0.01)
    assert sent and sent[0][0] == "confirm.request"
    started = time.monotonic()
    box.cancel_pending()
    thread.join(2)
    assert results == [False]
    assert time.monotonic() - started < 1.0, "stop.request must not wait for the 180 s timeout"
    # A later confirm on the same (still open) connection works.
    later = box.open({"line": "click 1 1"})
    box.answer(later, True)
    assert box.wait(later, timeout=1) is True


def test_confirm_timeout_race_never_turns_a_no_into_a_yes() -> None:
    sent: list[tuple[str, dict[str, Any]]] = []
    box = ConfirmBox(lambda kind, data: sent.append((kind, data)))
    request_id = box.open({"line": 'type "x"'})
    assert box.wait(request_id, timeout=0.01) is False
    # A reply arriving after the timeout lost the race: refused as unknown.
    assert box.answer(request_id, True) is False


def test_stop_request_cancels_a_pending_confirm_immediately(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import opendive.server as server_module
    from opendive.brain.loop import RunResult

    seen: dict[str, Any] = {}

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        reporter = kwargs["reporter"]
        reporter.start(task=task, provider="fake", live=False)
        command = _FakeCommand()
        verdict = _FakeVerdict()
        started = time.monotonic()
        answer = reporter.confirm(1, cast(Any, command), cast(Any, verdict))
        seen["answer"] = answer
        seen["elapsed"] = time.monotonic() - started
        reporter.finish(stop="stopped", turns=1, commands=0, rejected=0)
        return RunResult(task=task, provider="fake", turns=1, stop="stopped", dispatched=[])

    monkeypatch.setattr(server_module, "run_task", fake_run_task)

    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, provider="fake:script")
        try:
            async with connect(_url(server)) as ws:
                await ws.send(_msg("session.create", {"app": "tests"}))
                await _recv(ws)
                await ws.send(_msg("input.text.append", {"text": "quit"}))
                while (await _recv(ws))["type"] != "confirm.request":
                    pass
                await ws.send(_msg("stop.request", {}))
                finished = await _recv(ws, timeout=5)
                return finished
        finally:
            server.close()

    finished = asyncio.run(scenario())
    assert finished["type"] == "run.finished"
    assert seen["answer"] is False
    assert seen["elapsed"] < 3.0, "stop.request answered the pending confirm, not the 180 s timeout"


def test_resume_rechecks_consent_and_needs_consent_recipients() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", allow_live=True)
        try:
            events: list[dict[str, Any]] = []
            async with connect(_url(server)) as ws:
                await ws.send(_msg("session.create", {"app": "tests", "mode": "dry-run"}))
                created = await _recv(ws)
                assert created["type"] == "session.created"
                sid = created["data"]["session"]
            deadline = time.monotonic() + 5
            async with connect(_url(server)) as ws2:
                while True:
                    await ws2.send(
                        _msg(
                            "session.create",
                            {
                                "resume": sid,
                                "mode": "background",
                                "consent": True,
                            },
                        )
                    )
                    reply = await _recv(ws2)
                    if reply["type"] != "error" or reply["data"]["code"] != "unknown_session":
                        break
                    if time.monotonic() >= deadline:
                        raise AssertionError(f"session never parked: {reply}")
                    await asyncio.sleep(0.05)
                events.append(reply)
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["type"] == "error"
    assert events[0]["data"]["code"] == "live_refused"
    assert "consent_recipients" in events[0]["data"]["message"]
