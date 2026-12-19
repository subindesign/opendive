"""A2 vendor: Gemini Live live-session adapter — setup, events, tools, media (offline)."""

from __future__ import annotations

import base64
import json
from collections.abc import Awaitable, Callable
from typing import Any

import pytest
from opendive.live import (
    InputTranscript,
    Interrupted,
    LiveModel,
    LiveSession,
    TextDelta,
    ToolCall,
    ToolCallCancelled,
)
from opendive.live.gemini_live_adapter import GeminiLive
from opendive.providers import ProviderError
from opendive.providers.gemini_live import DEFAULT_BASE_URL, build_ws_url
from websockets.exceptions import ConnectionClosed

ConnectFn = Callable[[str, dict[str, str]], Awaitable[Any]]
JPEG = b"\xff\xd8jpeg"
PCM = b"\x01\x00\x02\x00"
SECRET = "g-live-secret"


class ScriptedSocket:
    """A websocket double: records sent JSON, replays frames, then closes."""

    def __init__(self, incoming: list[str | bytes]) -> None:
        self.incoming = list(incoming)
        self.sent: list[dict[str, Any]] = []
        self.closed = False

    async def send(self, data: str) -> None:
        if self.closed:
            raise ConnectionClosed(None, None)
        self.sent.append(json.loads(data))

    async def recv(self) -> str | bytes:
        if self.closed or not self.incoming:
            raise ConnectionClosed(None, None)
        return self.incoming.pop(0)

    async def close(self) -> None:
        self.closed = True


def _connector(sock: ScriptedSocket) -> tuple[ConnectFn, list[tuple[str, dict[str, str]]]]:
    opened: list[tuple[str, dict[str, str]]] = []

    async def connect(url: str, headers: dict[str, str]) -> ScriptedSocket:
        opened.append((url, headers))
        return sock

    return connect, opened


def _model(
    sock: ScriptedSocket,
    *,
    instructions: str = "",
) -> tuple[GeminiLive, list[tuple[str, dict[str, str]]]]:
    connect, opened = _connector(sock)
    model = GeminiLive(
        name="gemini-live:gemini-4-live",
        model="gemini-4-live",
        api_key=SECRET,
        instructions=instructions,
        connect=connect,
    )
    return model, opened


@pytest.mark.asyncio
async def test_setup_declares_the_five_live_tools_on_the_model_path() -> None:
    sock = ScriptedSocket([json.dumps({"setupComplete": {}})])
    model, opened = _model(sock, instructions="be brief")
    await model.open()
    assert sock.incoming == []

    url, headers = opened[0]
    assert url == build_ws_url(DEFAULT_BASE_URL)
    assert headers == {"x-goog-api-key": SECRET}

    setup = sock.sent[0]["setup"]
    assert setup["model"] == "models/gemini-4-live"
    assert setup["generationConfig"] == {
        "responseModalities": ["AUDIO"],
        "mediaResolution": "MEDIA_RESOLUTION_LOW",
    }
    assert setup["inputAudioTranscription"] == {}
    assert setup["outputAudioTranscription"] == {}
    assert setup["realtimeInputConfig"] == {
        "activityHandling": "START_OF_ACTIVITY_INTERRUPTS",
        "automaticActivityDetection": {"silenceDurationMs": 300},
    }
    assert setup["contextWindowCompression"] == {"slidingWindow": {}}
    assert setup["sessionResumption"] == {}
    assert setup["systemInstruction"] == {"parts": [{"text": "be brief"}]}

    declarations = setup["tools"][0]["functionDeclarations"]
    assert [declaration["name"] for declaration in declarations] == [
        "act",
        "say",
        "find",
        "check",
        "task",
        "draw",
        "frame",
        "crop",
        "hold",
        "resume",
    ]
    required = {
        "act": "command",
        "say": "text",
        "find": "target",
        "check": "question",
        "task": "text",
    }
    for declaration in declarations:
        if declaration["name"] not in required:
            continue
        key = required[declaration["name"]]
        assert declaration["parameters"]["required"] == [key]
        assert declaration["parameters"]["properties"][key]["type"] == "STRING"
    by_name = {declaration["name"]: declaration for declaration in declarations}
    frame_schema = by_name["frame"]["parameters"]
    assert frame_schema["type"] == "OBJECT"
    assert frame_schema["required"] == ["op"]
    assert frame_schema["properties"]["op"]["type"] == "STRING"
    assert frame_schema["properties"]["op"]["enum"] == ["crop", "hold", "resume"]
    draw_schema = by_name["draw"]["parameters"]
    assert draw_schema["type"] == "OBJECT"
    assert draw_schema["properties"]["shape"]["type"] == "STRING"
    assert draw_schema["properties"]["lines"]["type"] == "ARRAY"
    assert draw_schema["properties"]["lines"]["items"]["type"] == "STRING"
    assert by_name["crop"]["parameters"]["required"] == ["x", "y", "w", "h"]
    assert "parameters" not in by_name["resume"]


@pytest.mark.asyncio
async def test_setup_omits_system_instruction_without_instructions() -> None:
    sock = ScriptedSocket([json.dumps({"setupComplete": {}})])
    connect, _ = _connector(sock)
    model = GeminiLive(
        name="gemini-live:gemini-4-live",
        model="models/gemini-4-live",
        api_key=SECRET,
        connect=connect,
    )
    await model.open()
    setup = sock.sent[0]["setup"]
    assert setup["model"] == "models/gemini-4-live"
    assert "systemInstruction" not in setup


@pytest.mark.asyncio
async def test_events_yields_text_deltas_and_tool_calls() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"setupComplete": {}}),
            json.dumps(
                {
                    "serverContent": {
                        "modelTurn": {
                            "parts": [
                                {"text": "hel"},
                                {"thought": True, "text": "hidden"},
                                {"inlineData": {"mimeType": "audio/pcm", "data": "AAAA"}},
                                {"text": "lo"},
                            ]
                        }
                    }
                }
            ),
            json.dumps({"serverContent": {"outputTranscription": {"text": " audio"}}}),
            json.dumps({"serverContent": {"turnComplete": True}}),
            json.dumps({"goAway": {"timeLeft": "1s"}}),
            json.dumps(
                {
                    "toolCall": {
                        "functionCalls": [
                            {"id": "call-1", "name": "act", "args": {"command": "click 10 20"}},
                            {"id": "call-2", "name": "say", "args": {}},
                        ]
                    }
                }
            ),
        ]
    )
    model, _ = _model(sock)
    await model.open()
    events = [event async for event in model.events()]
    assert events == [
        TextDelta("hel"),
        TextDelta("lo"),
        TextDelta(" audio"),
        ToolCall("call-1", "act", {"command": "click 10 20"}),
        ToolCall("call-2", "say", {}),
    ]


@pytest.mark.asyncio
async def test_send_tool_result_uses_remembered_call_name() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"setupComplete": {}}),
            json.dumps(
                {
                    "toolCall": {
                        "functionCalls": [
                            {"id": "call-1", "name": "find", "args": {"target": "search"}}
                        ]
                    }
                }
            ),
        ]
    )
    model, _ = _model(sock)
    await model.open()
    events = [event async for event in model.events()]
    assert events == [ToolCall("call-1", "find", {"target": "search"})]

    await model.send_tool_result("call-1", "found it")
    await model.send_tool_result("missing", "nope")
    first = sock.sent[1]["toolResponse"]["functionResponses"]
    assert first == [
        {"id": "call-1", "name": "find", "response": {"ok": True, "result": "found it"}}
    ]
    unknown = sock.sent[2]["toolResponse"]["functionResponses"]
    assert unknown == [{"id": "missing", "name": "", "response": {"ok": True, "result": "nope"}}]


@pytest.mark.asyncio
async def test_send_image_audio_and_text_frames() -> None:
    sock = ScriptedSocket([json.dumps({"setupComplete": {}})])
    model, _ = _model(sock)
    await model.open()
    await model.send_image(JPEG)
    await model.send_audio(PCM)
    await model.send_text("what is this?")

    assert sock.sent[1] == {
        "realtimeInput": {
            "video": {
                "mimeType": "image/jpeg",
                "data": base64.b64encode(JPEG).decode("ascii"),
            }
        }
    }
    assert sock.sent[2] == {
        "realtimeInput": {
            "audio": {
                "mimeType": "audio/pcm;rate=16000",
                "data": base64.b64encode(PCM).decode("ascii"),
            }
        }
    }
    assert sock.sent[3] == {
        "clientContent": {
            "turns": [{"role": "user", "parts": [{"text": "what is this?"}]}],
            "turnComplete": True,
        }
    }


@pytest.mark.asyncio
async def test_closed_socket_ends_events_and_close_marks_the_socket() -> None:
    sock = ScriptedSocket([json.dumps({"setupComplete": {}})])
    model, _ = _model(sock)
    await model.open()
    assert [event async for event in model.events()] == []
    await model.close()
    assert sock.closed
    assert [event async for event in model.events()] == []
    await model.close()


@pytest.mark.asyncio
async def test_error_payload_during_open_raises_provider_error() -> None:
    sock = ScriptedSocket(
        [json.dumps({"error": {"status": "UNAUTHENTICATED", "message": f"bad key {SECRET}"}})]
    )
    model, _ = _model(sock)
    with pytest.raises(ProviderError) as info:
        await model.open()
    text = str(info.value)
    assert "UNAUTHENTICATED" in text
    assert SECRET not in text
    assert sock.closed


@pytest.mark.asyncio
async def test_error_payload_during_events_raises_provider_error() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"setupComplete": {}}),
            json.dumps({"error": {"status": "INTERNAL", "message": "boom"}}),
        ]
    )
    model, _ = _model(sock)
    await model.open()
    with pytest.raises(ProviderError, match="INTERNAL"):
        async for _event in model.events():
            pass


@pytest.mark.asyncio
async def test_connection_failure_is_a_scrubbed_provider_error() -> None:
    async def refuse(url: str, headers: dict[str, str]) -> Any:
        raise OSError(f"refused {url} {headers.get('x-goog-api-key', '')}")

    model = GeminiLive(
        name="gemini-live:gemini-4-live",
        model="gemini-4-live",
        api_key=SECRET,
        connect=refuse,
    )
    with pytest.raises(ProviderError) as info:
        await model.open()
    assert "refused" in str(info.value)
    assert SECRET not in str(info.value)


@pytest.mark.asyncio
async def test_close_before_setup_surfaces_close_code_and_scrubs_reason() -> None:
    from websockets.frames import Close

    class ClosingSocket(ScriptedSocket):
        async def recv(self) -> str | bytes:
            raise ConnectionClosed(Close(1007, f"invalid schema for {SECRET}"), None)

    sock = ClosingSocket([])
    model, _ = _model(sock)
    with pytest.raises(ProviderError) as info:
        await model.open()
    text = str(info.value)
    assert "code 1007" in text
    assert "invalid schema" in text
    assert SECRET not in text


@pytest.mark.asyncio
async def test_live_session_smoke_over_the_adapter() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"setupComplete": {}}),
            json.dumps({"serverContent": {"outputTranscription": {"text": "On it."}}}),
            json.dumps(
                {
                    "toolCall": {
                        "functionCalls": [
                            {"id": "call-1", "name": "say", "args": {"text": "on it"}},
                            {"id": "call-2", "name": "act", "args": {"command": "click 10 20"}},
                        ]
                    }
                }
            ),
        ]
    )
    adapter = GeminiLive(
        name="gemini-live:gemini-4-live",
        model="gemini-4-live",
        api_key=SECRET,
        connect=_connector(sock)[0],
    )
    model: LiveModel = adapter
    await adapter.open()
    out: list[str] = []
    await LiveSession(model, out=out.append).run()
    await adapter.close()
    assert out == ["On it.", "on it"]
    assert sock.closed
    assert sock.sent[1] == {
        "toolResponse": {
            "functionResponses": [
                {"id": "call-1", "name": "say", "response": {"ok": True, "result": "said"}}
            ]
        }
    }
    assert sock.sent[2] == {
        "toolResponse": {
            "functionResponses": [
                {
                    "id": "call-2",
                    "name": "act",
                    "response": {
                        "ok": True,
                        "dry_run": True,
                        "result": (
                            "dry run: would post mouse.move 10 20 mouse.down left mouse.up left"
                        ),
                    },
                }
            ]
        }
    }


@pytest.mark.asyncio
async def test_events_yield_the_input_transcription_as_a_transcript() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"setupComplete": {}}),
            json.dumps({"serverContent": {"inputTranscription": {"text": "open music"}}}),
            json.dumps({"serverContent": {"turnComplete": True}}),
        ]
    )
    model, _ = _model(sock)
    await model.open()
    events = [event async for event in model.events()]
    assert events == [InputTranscript("open music")]


def test_live_instructions_add_a_language_line_and_name_gmail() -> None:
    from opendive.live.registry import LIVE_INSTRUCTIONS, live_instructions

    assert "지메일" in LIVE_INSTRUCTIONS and "Gmail" in LIVE_INSTRUCTIONS
    assert live_instructions("") == LIVE_INSTRUCTIONS
    korean = live_instructions("ko")
    assert korean.startswith(LIVE_INSTRUCTIONS)
    assert "The user speaks Korean" in korean
    assert "keep say() lines in Korean" in korean


@pytest.mark.asyncio
async def test_events_yield_interrupted_and_tool_call_cancellation() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"setupComplete": {}}),
            json.dumps({"serverContent": {"interrupted": True}}),
            json.dumps({"toolCallCancellation": {"ids": ["c1"]}}),
        ]
    )
    model, _ = _model(sock)
    await model.open()
    events = [event async for event in model.events()]
    assert events == [Interrupted(), ToolCallCancelled(("c1",))]
