"""A2: OpenAI Realtime live session adapter — offline tests."""

from __future__ import annotations

import base64
import json
from collections.abc import Awaitable, Callable
from typing import Any

import pytest
from opendive.live import LiveModel, LiveSession, TextDelta, ToolCall
from opendive.live.openai_live import OpenAIRealtimeLive
from opendive.providers import ProviderError
from websockets.exceptions import ConnectionClosed

ConnectFn = Callable[[str, dict[str, str]], Awaitable[Any]]
JPEG = b"\xff\xd8jpeg"


class ScriptedSocket:
    """A websocket double: records sent JSON, replays frames, closes when drained."""

    def __init__(self, incoming: list[str | bytes]) -> None:
        self.incoming = list(incoming)
        self.sent: list[dict[str, Any]] = []
        self.closed = False

    async def send(self, data: str) -> None:
        self.sent.append(json.loads(data))

    async def recv(self) -> str | bytes:
        if not self.incoming:
            raise ConnectionClosed(None, None)
        return self.incoming.pop(0)

    async def close(self) -> None:
        self.closed = True


def _connector(socket: ScriptedSocket) -> tuple[ConnectFn, list[tuple[str, dict[str, str]]]]:
    opened: list[tuple[str, dict[str, str]]] = []

    async def connect(url: str, headers: dict[str, str]) -> ScriptedSocket:
        opened.append((url, headers))
        return socket

    return connect, opened


def _adapter(socket: ScriptedSocket, **kwargs: Any) -> tuple[OpenAIRealtimeLive, list[Any]]:
    connect, opened = _connector(socket)
    adapter = OpenAIRealtimeLive(
        name="openai-live:gpt-realtime-test",
        model="gpt-realtime-test",
        api_key="sk-live-secret",
        connect=connect,
        **kwargs,
    )
    return adapter, opened


@pytest.mark.asyncio
async def test_open_sends_session_update_with_tools_and_instructions() -> None:
    sock = ScriptedSocket([])
    adapter, opened = _adapter(sock, instructions="be brief and safe")
    model: LiveModel = adapter
    assert model.name == "openai-live:gpt-realtime-test"

    await adapter.open()

    url, headers = opened[0]
    assert url == "wss://api.openai.com/v1/realtime?model=gpt-realtime-test"
    assert headers == {"Authorization": "Bearer sk-live-secret"}

    assert sock.sent[0]["type"] == "session.update"
    session = sock.sent[0]["session"]
    assert session["type"] == "realtime"
    assert session["instructions"] == "be brief and safe"
    assert session["tool_choice"] == "auto"
    assert session["output_modalities"] == ["text"]
    assert session["audio"]["input"]["turn_detection"] == {"type": "server_vad"}
    assert session["audio"]["input"]["format"] == {"type": "audio/pcm", "rate": 24000}

    tools = session["tools"]
    names = ["act", "say", "find", "check", "task", "draw", "frame", "crop", "hold", "resume"]
    assert [tool["name"] for tool in tools] == names
    expected = {
        "act": "command",
        "say": "text",
        "find": "target",
        "check": "question",
        "task": "text",
    }
    for tool in tools:
        assert tool["type"] == "function"
        assert isinstance(tool["description"], str) and tool["description"]
        parameters = tool["parameters"]
        assert parameters["type"] == "object"
        if tool["name"] in expected:
            key = expected[tool["name"]]
            assert list(parameters["properties"]) == [key]
            assert parameters["properties"][key]["type"] == "string"
            assert parameters["required"] == [key]
    by_name = {tool["name"]: tool for tool in tools}
    frame_params = by_name["frame"]["parameters"]
    assert frame_params["required"] == ["op"]
    assert frame_params["properties"]["op"]["enum"] == ["crop", "hold", "resume"]
    assert by_name["crop"]["parameters"]["required"] == ["x", "y", "w", "h"]
    assert "shape" in by_name["draw"]["parameters"]["properties"]
    assert "lines" in by_name["draw"]["parameters"]["properties"]

    await adapter.close()
    assert sock.closed


@pytest.mark.asyncio
async def test_open_without_vad_or_instructions() -> None:
    sock = ScriptedSocket([])
    adapter, _ = _adapter(sock, vad=False)
    await adapter.open()
    session = sock.sent[0]["session"]
    assert "instructions" not in session
    assert session["audio"]["input"]["turn_detection"] is None


@pytest.mark.asyncio
async def test_events_yields_text_and_parsed_tool_calls_then_stops() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"type": "session.created"}),
            json.dumps({"type": "response.output_text.delta", "delta": "hel"}),
            json.dumps({"type": "response.output_text.delta", "delta": "lo"}),
            json.dumps(
                {
                    "type": "response.output_item.done",
                    "item": {
                        "type": "function_call",
                        "call_id": "call_1",
                        "name": "act",
                        "arguments": '{"command": "click 10 20"}',
                    },
                }
            ),
            json.dumps(
                {
                    "type": "response.function_call_arguments.done",
                    "call_id": "call_2",
                    "name": "say",
                    "arguments": '{"text": "hi"}',
                }
            ),
            json.dumps(
                {
                    "type": "response.output_item.done",
                    "item": {
                        "type": "function_call",
                        "call_id": "call_3",
                        "name": "find",
                        "arguments": "",
                    },
                }
            ),
        ]
    )
    adapter, _ = _adapter(sock)
    await adapter.open()

    events = [event async for event in adapter.events()]
    assert events == [
        TextDelta("hel"),
        TextDelta("lo"),
        ToolCall("call_1", "act", {"command": "click 10 20"}),
        ToolCall("call_2", "say", {"text": "hi"}),
        ToolCall("call_3", "find", {}),
    ]


@pytest.mark.asyncio
async def test_send_tool_result_sends_output_then_response_create() -> None:
    sock = ScriptedSocket([])
    adapter, _ = _adapter(sock)
    await adapter.open()
    sock.sent.clear()

    await adapter.send_tool_result("call_1", "said")

    assert sock.sent == [
        {
            "type": "conversation.item.create",
            "item": {
                "type": "function_call_output",
                "call_id": "call_1",
                "output": '{"ok": true, "result": "said"}',
            },
        },
        {"type": "response.create"},
    ]


@pytest.mark.asyncio
async def test_send_audio_appends_base64_pcm() -> None:
    sock = ScriptedSocket([])
    adapter, _ = _adapter(sock)
    await adapter.open()
    sock.sent.clear()

    pcm = b"\x01\x02\x03\x04"
    await adapter.send_audio(pcm)

    assert sock.sent == [
        {
            "type": "input_audio_buffer.append",
            "audio": base64.b64encode(pcm).decode("ascii"),
        }
    ]


@pytest.mark.asyncio
async def test_send_image_uses_a_data_url() -> None:
    sock = ScriptedSocket([])
    adapter, _ = _adapter(sock)
    await adapter.open()
    sock.sent.clear()

    await adapter.send_image(JPEG)

    assert sock.sent == [
        {
            "type": "conversation.item.create",
            "item": {
                "type": "message",
                "role": "user",
                "content": [
                    {
                        "type": "input_image",
                        "image_url": "data:image/jpeg;base64,"
                        + base64.b64encode(JPEG).decode("ascii"),
                    }
                ],
            },
        }
    ]


@pytest.mark.asyncio
async def test_send_text_adds_user_message_and_response_create() -> None:
    sock = ScriptedSocket([])
    adapter, _ = _adapter(sock)
    await adapter.open()
    sock.sent.clear()

    await adapter.send_text("what is on screen?")

    assert sock.sent == [
        {
            "type": "conversation.item.create",
            "item": {
                "type": "message",
                "role": "user",
                "content": [{"type": "input_text", "text": "what is on screen?"}],
            },
        },
        {"type": "response.create"},
    ]


@pytest.mark.asyncio
async def test_error_event_raises_scrubbed_provider_error() -> None:
    sock = ScriptedSocket(
        [
            json.dumps(
                {
                    "type": "error",
                    "error": {"code": "invalid_api_key", "message": "bad key sk-live-secret"},
                }
            )
        ]
    )
    adapter, _ = _adapter(sock)
    await adapter.open()

    with pytest.raises(ProviderError) as info:
        async for _event in adapter.events():
            pass
    text = str(info.value)
    assert "invalid_api_key" in text
    assert "sk-live-secret" not in text


@pytest.mark.asyncio
async def test_live_session_runs_over_the_realtime_adapter() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"type": "session.created"}),
            json.dumps(
                {
                    "type": "response.output_item.done",
                    "item": {
                        "type": "function_call",
                        "call_id": "call_say",
                        "name": "say",
                        "arguments": '{"text": "on it"}',
                    },
                }
            ),
        ]
    )
    adapter, _ = _adapter(sock)
    await adapter.open()
    out: list[str] = []

    await LiveSession(adapter, out=out.append).run()

    assert out == ["on it"]
    tool_result = sock.sent[-2]
    assert tool_result == {
        "type": "conversation.item.create",
        "item": {
            "type": "function_call_output",
            "call_id": "call_say",
            "output": '{"ok": true, "result": "said"}',
        },
    }
    assert sock.sent[-1] == {"type": "response.create"}
