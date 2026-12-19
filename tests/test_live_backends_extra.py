"""Extra live backends: Gemini Live Interactions and Qwen Omni realtime (offline)."""

from __future__ import annotations

import asyncio
import base64
import json
from collections.abc import Awaitable, Callable
from io import BytesIO
from typing import Any

import pytest
from opendive.live import (
    InputTranscript,
    Interrupted,
    LiveModel,
    LiveSession,
    TextDelta,
    ToolCall,
)
from opendive.live.interactions import (
    DEFAULT_BASE_URL as INTERACTIONS_BASE_URL,
)
from opendive.live.interactions import (
    GeminiInteractionsLive,
    create_event,
    fit_jpeg,
    ws_url,
)
from opendive.live.qwen import DEFAULT_MODEL as QWEN_DEFAULT_MODEL
from opendive.live.qwen import QwenLive, resample_pcm16
from opendive.live.registry import get_live_model
from opendive.providers import ProviderError
from PIL import Image
from websockets.exceptions import ConnectionClosed

ConnectFn = Callable[[str, dict[str, str]], Awaitable[Any]]

KEY = "g-live-interactions-secret"
QWEN_KEY = "dashscope-live-secret"
JPEG = b"\xff\xd8jpeg"
PCM = b"\x01\x00\x02\x00"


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


def _connector(*sockets: ScriptedSocket) -> tuple[ConnectFn, list[tuple[str, dict[str, str]]]]:
    opened: list[tuple[str, dict[str, str]]] = []
    queue = list(sockets)

    async def connect(url: str, headers: dict[str, str]) -> ScriptedSocket:
        opened.append((url, headers))
        return queue.pop(0)

    return connect, opened


def _interactions(
    sock: ScriptedSocket,
    *,
    model: str = "gemini-live-duplex-1",
    instructions: str = "",
    **kwargs: Any,
) -> tuple[GeminiInteractionsLive, list[tuple[str, dict[str, str]]]]:
    connect, opened = _connector(sock)
    adapter = GeminiInteractionsLive(
        name=f"gemini-interactions:{model}",
        model=model,
        api_key=KEY,
        instructions=instructions,
        connect=connect,
        **kwargs,
    )
    return adapter, opened


def _qwen(
    sock: ScriptedSocket,
    *,
    model: str = "qwen3.8-omni-flash-realtime",
    **kwargs: Any,
) -> tuple[QwenLive, list[tuple[str, dict[str, str]]]]:
    connect, opened = _connector(sock)
    adapter = QwenLive(
        name=f"qwen:{model}",
        model=model,
        api_key=QWEN_KEY,
        connect=connect,
        **kwargs,
    )
    return adapter, opened


def _jpeg(width: int, height: int) -> bytes:
    buffer = BytesIO()
    Image.new("RGB", (width, height), (10, 20, 30)).save(buffer, "JPEG")
    return buffer.getvalue()


# ---- Gemini Live Interactions --------------------------------------------------


def test_registry_builds_the_interactions_backend_and_needs_a_key(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("GEMINI_API_KEY", KEY)
    model = get_live_model("gemini-interactions:gemini-live-duplex-1")
    assert isinstance(model, GeminiInteractionsLive)
    assert model.name == "gemini-interactions:gemini-live-duplex-1"
    assert model.model == "gemini-live-duplex-1"
    assert model.url() == "wss://generativelanguage.googleapis.com/v1beta/interactions/live"
    assert isinstance(get_live_model("gemini-duplex:gemini-live-duplex-1"), GeminiInteractionsLive)
    monkeypatch.delenv("GEMINI_API_KEY")
    with pytest.raises(ProviderError, match="GEMINI_API_KEY"):
        get_live_model("gemini-interactions:gemini-live-duplex-1")


def test_interactions_url_accepts_rest_and_websocket_base_urls() -> None:
    assert ws_url(INTERACTIONS_BASE_URL) == (
        "wss://generativelanguage.googleapis.com/v1beta/interactions/live"
    )
    assert ws_url("http://127.0.0.1:9/v1beta") == "ws://127.0.0.1:9/v1beta/interactions/live"
    assert ws_url("wss://example.test/v1beta/interactions/live") == (
        "wss://example.test/v1beta/interactions/live"
    )


def test_interactions_constructor_refuses_a_missing_key() -> None:
    with pytest.raises(ProviderError, match="GEMINI_API_KEY"):
        GeminiInteractionsLive(name="gemini-interactions:m", model="m", api_key="")


def test_interactions_create_event_accepts_thinking_and_voice() -> None:
    event = create_event("models/gemini-live-1", "", [], thinking=None, voice="Kore")
    assert event["model"] == "gemini-live-1"
    assert "system_instruction" not in event
    assert "tools" not in event
    assert event["generation_config"] == {
        "audio_config": {"input_stream": "audio/pcm;rate=16000"},
        "speech_config": [{"voice": "Kore"}],
    }


@pytest.mark.asyncio
async def test_interactions_open_creates_an_unstored_interaction_with_the_tools() -> None:
    sock = ScriptedSocket(
        [json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"})]
    )
    adapter, opened = _interactions(sock, instructions="be brief")
    model: LiveModel = adapter
    assert model.name == "gemini-interactions:gemini-live-duplex-1"

    await adapter.open()
    assert sock.incoming == []
    url, headers = opened[0]
    assert url == "wss://generativelanguage.googleapis.com/v1beta/interactions/live"
    assert headers == {"x-goog-api-key": KEY}

    create = sock.sent[0]
    assert create["event_type"] == "interaction.create"
    assert create["model"] == "gemini-live-duplex-1"
    assert create["store"] is False
    assert create["system_instruction"] == "be brief"
    assert create["generation_config"] == {
        "audio_config": {"input_stream": "audio/pcm;rate=16000"},
        "thinking_level": "low",
    }
    tools = create["tools"]
    assert [tool["name"] for tool in tools] == [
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
    assert all(tool["type"] == "function" for tool in tools)
    required = {
        "act": "command",
        "say": "text",
        "find": "target",
        "check": "question",
        "task": "text",
    }
    for tool in tools:
        assert isinstance(tool["description"], str) and tool["description"]
        assert tool["parameters"]["type"] == "object"
        if tool["name"] in required:
            key = required[tool["name"]]
            assert tool["parameters"]["properties"][key]["type"] == "string"
            assert tool["parameters"]["required"] == [key]
    by_name = {tool["name"]: tool for tool in tools}
    assert by_name["frame"]["parameters"]["required"] == ["op"]
    assert by_name["crop"]["parameters"]["required"] == ["x", "y", "w", "h"]
    assert KEY not in json.dumps(sock.sent)
    assert adapter.interaction_id == "int_1"

    await adapter.close()
    assert sock.closed
    assert sock.sent[-1] == {"event_type": "interaction.complete"}


@pytest.mark.asyncio
async def test_interactions_defaults_the_model_and_omits_empty_instruction() -> None:
    sock = ScriptedSocket(
        [json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"})]
    )
    adapter, _ = _interactions(sock, model="")
    await adapter.open()
    assert adapter.model == "gemini-live-duplex-1"
    create = sock.sent[0]
    assert create["model"] == "gemini-live-duplex-1"
    assert "system_instruction" not in create
    await adapter.close()


@pytest.mark.asyncio
async def test_interactions_setup_error_is_scrubbed_and_closes() -> None:
    sock = ScriptedSocket(
        [
            json.dumps(
                {
                    "event_type": "error",
                    "error": {"code": "PERMISSION_DENIED", "message": f"bad {KEY}"},
                }
            )
        ]
    )
    adapter, _ = _interactions(sock)
    with pytest.raises(ProviderError) as info:
        await adapter.open()
    assert "PERMISSION_DENIED" in str(info.value)
    assert KEY not in str(info.value)
    assert sock.closed


@pytest.mark.asyncio
async def test_interactions_connection_failure_is_a_scrubbed_provider_error() -> None:
    async def refuse(url: str, headers: dict[str, str]) -> Any:
        raise OSError(f"refused {url} {headers.get('x-goog-api-key', '')}")

    adapter = GeminiInteractionsLive(
        name="gemini-interactions:m", model="m", api_key=KEY, connect=refuse
    )
    with pytest.raises(ProviderError) as info:
        await adapter.open()
    assert "refused" in str(info.value)
    assert KEY not in str(info.value)


@pytest.mark.asyncio
async def test_interactions_events_map_transcripts_tool_calls_and_interrupts() -> None:
    script = [
        {"event_type": "interaction.created", "interaction_id": "int_1"},
        {"event_type": "output.transcript.start", "transcript_id": "u1", "source": "user"},
        {
            "event_type": "output.transcript.delta",
            "transcript_id": "u1",
            "transcription_type": "interim",
            "text": "Op",
        },
        {"event_type": "output.transcript.delta", "transcript_id": "u1", "text": " Open"},
        {"event_type": "output.transcript.delta", "transcript_id": "u1", "text": " Safari"},
        {"event_type": "output.transcript.stop", "transcript_id": "u1"},
        {"event_type": "output.transcript.start", "transcript_id": "m1", "source": "model"},
        {"event_type": "output.transcript.delta", "transcript_id": "m1", "text": "Opening"},
        {"event_type": "output.transcript.stop", "transcript_id": "m1"},
        {"event_type": "output.audio.append", "data": base64.b64encode(b"\x00\x01").decode()},
        {
            "event_type": "function_call",
            "call_id": "c1",
            "name": "act",
            "arguments": {"command": "click 10 20"},
        },
        {
            "event_type": "function_call",
            "call_id": "c2",
            "name": "find",
            "arguments": '{"target": "field"}',
        },
        {
            "event_type": "step.start",
            "step": {
                "type": "function_call",
                "id": "c3",
                "name": "say",
                "arguments": {"text": "hi"},
            },
        },
        {"event_type": "output.interrupted"},
        {"event_type": "interaction.completed"},
    ]
    sock = ScriptedSocket([json.dumps(event) for event in script])
    adapter, _ = _interactions(sock)
    await adapter.open()

    events = [event async for event in adapter.events()]
    await adapter.close()

    assert events == [
        Interrupted(),
        InputTranscript(" Open"),
        InputTranscript(" Safari"),
        TextDelta("Opening"),
        ToolCall("c1", "act", {"command": "click 10 20"}),
        ToolCall("c2", "find", {"target": "field"}),
        ToolCall("c3", "say", {"text": "hi"}),
        Interrupted(),
    ]


@pytest.mark.asyncio
async def test_interactions_events_raise_scrubbed_errors() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"}),
            json.dumps(
                {
                    "event_type": "error",
                    "error": {"code": "RESOURCE_EXHAUSTED", "message": f"quota for {KEY}"},
                }
            ),
        ]
    )
    adapter, _ = _interactions(sock)
    await adapter.open()
    with pytest.raises(ProviderError) as info:
        async for _event in adapter.events():
            pass
    assert "RESOURCE_EXHAUSTED" in str(info.value)
    assert KEY not in str(info.value)
    await adapter.close()


@pytest.mark.asyncio
async def test_interactions_tool_result_uses_the_remembered_call_name_and_error_flag() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"}),
            json.dumps(
                {
                    "event_type": "function_call",
                    "call_id": "c1",
                    "name": "say",
                    "arguments": {"text": "hi"},
                }
            ),
            json.dumps({"event_type": "interaction.completed"}),
        ]
    )
    adapter, _ = _interactions(sock)
    await adapter.open()
    stream = adapter.events()
    assert await anext(stream) == ToolCall("c1", "say", {"text": "hi"})
    sock.sent.clear()

    await adapter.send_tool_result("c1", "said")
    await adapter.send_tool_result("c2", "denied: risk")
    await adapter.send_tool_result("c3", "dry run: would post click 10 20")

    assert sock.sent == [
        {
            "event_type": "function_result",
            "call_id": "c1",
            "name": "say",
            "result": {"ok": True, "result": "said"},
        },
        {
            "event_type": "function_result",
            "call_id": "c2",
            "name": "",
            "result": {"ok": False, "error": "denied: risk"},
            "is_error": True,
        },
        {
            "event_type": "function_result",
            "call_id": "c3",
            "name": "",
            "result": {
                "ok": True,
                "dry_run": True,
                "result": "dry run: would post click 10 20",
            },
        },
    ]
    assert [event async for event in stream] == []
    await adapter.close()


@pytest.mark.asyncio
async def test_interactions_sends_video_audio_and_drops_text_turns() -> None:
    sock = ScriptedSocket(
        [json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"})]
    )
    adapter, _ = _interactions(sock)
    await adapter.open()

    await adapter.send_image(JPEG)
    await adapter.send_audio(PCM)
    await adapter.send_text("what is on this screen?")
    await adapter.send_text("")

    assert sock.sent[1] == {
        "event_type": "input.video.append",
        "mime_type": "image/jpeg",
        "stream_id": "screen",
        "data": base64.b64encode(JPEG).decode("ascii"),
    }
    assert sock.sent[2] == {
        "event_type": "input.audio.append",
        "data": base64.b64encode(PCM).decode("ascii"),
    }
    assert len(sock.sent) == 3  # the duplex model takes no text turns
    assert adapter.dropped_text == 1
    await adapter.close()


@pytest.mark.asyncio
async def test_interactions_text_turn_on_gemini_live_1() -> None:
    sock = ScriptedSocket(
        [json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"})]
    )
    adapter, _ = _interactions(sock, model="gemini-live-1")
    await adapter.open()
    assert adapter.text_turns and not adapter.full_duplex

    await adapter.send_text("what is on screen?")

    assert sock.sent[1] == {
        "event_type": "input",
        "content": [{"type": "text", "text": "what is on screen?"}],
    }
    await adapter.close()


@pytest.mark.asyncio
async def test_interactions_scales_large_frames_to_1280_px() -> None:
    big, small = _jpeg(2560, 1600), _jpeg(640, 400)
    sock = ScriptedSocket(
        [json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"})]
    )
    adapter, _ = _interactions(sock)
    await adapter.open()
    assert fit_jpeg(small) == small

    await adapter.send_image(big)
    await adapter.send_image(small)
    await adapter.close()

    video = [event for event in sock.sent if event["event_type"] == "input.video.append"]
    assert len(video) == 2
    with Image.open(BytesIO(base64.b64decode(video[0]["data"]))) as image:
        assert image.size == (1280, 800)
    assert base64.b64decode(video[1]["data"]) == small
    assert adapter.frames_sent == 2


@pytest.mark.asyncio
async def test_interactions_keepalive_sends_zero_pcm_while_the_mic_is_quiet() -> None:
    sock = ScriptedSocket(
        [json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"})]
    )
    adapter, _ = _interactions(sock, keepalive_s=0.02)
    await adapter.open()

    loop = asyncio.get_running_loop()
    deadline = loop.time() + 1.0
    while len(sock.sent) < 3 and loop.time() < deadline:
        await asyncio.sleep(0.01)
    audio = [event for event in sock.sent if event["event_type"] == "input.audio.append"]
    assert len(audio) >= 2
    expected = bytes(int(16_000 * 0.02) * 2)
    assert base64.b64decode(audio[0]["data"]) == expected
    assert set(base64.b64decode(audio[0]["data"])) == {0}

    await adapter.send_audio(PCM)
    assert sock.sent[-1] == {
        "event_type": "input.audio.append",
        "data": base64.b64encode(PCM).decode("ascii"),
    }
    await adapter.close()
    assert sock.closed


@pytest.mark.asyncio
async def test_interactions_send_audio_postpones_the_keepalive() -> None:
    now = [0.0]
    sock = ScriptedSocket(
        [json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"})]
    )
    adapter, _ = _interactions(sock, keepalive_s=0.02, clock=lambda: now[0])
    await adapter.open()

    await adapter.send_audio(PCM)
    now[0] = 0.01
    await asyncio.sleep(0.05)

    audio = [event for event in sock.sent if event["event_type"] == "input.audio.append"]
    assert audio == [
        {"event_type": "input.audio.append", "data": base64.b64encode(PCM).decode("ascii")}
    ]
    await adapter.close()


@pytest.mark.asyncio
async def test_interactions_reattach_to_the_same_interaction_after_a_drain() -> None:
    first = ScriptedSocket(
        [json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"})]
    )
    second = ScriptedSocket(
        [
            json.dumps({"event_type": "interaction.connected"}),
            json.dumps(
                {
                    "event_type": "function_call",
                    "call_id": "c9",
                    "name": "say",
                    "arguments": {"text": "hi"},
                }
            ),
            json.dumps({"event_type": "interaction.completed"}),
        ]
    )
    connect, opened = _connector(first, second)
    adapter = GeminiInteractionsLive(
        name="gemini-interactions:gemini-live-duplex-1",
        model="gemini-live-duplex-1",
        api_key=KEY,
        connect=connect,
    )
    await adapter.open()

    events = [event async for event in adapter.events()]
    await adapter.close()

    assert second.sent[0] == {"event_type": "interaction.connect", "id": "int_1"}
    assert adapter.reconnects == 1
    assert len(opened) == 2
    assert events == [ToolCall("c9", "say", {"text": "hi"})]


@pytest.mark.asyncio
async def test_interactions_closed_socket_ends_events_and_close_is_idempotent() -> None:
    sock = ScriptedSocket(
        [json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"})]
    )
    adapter, _ = _interactions(sock)
    await adapter.open()
    assert [event async for event in adapter.events()] == []
    await adapter.close()
    assert sock.closed
    assert [event async for event in adapter.events()] == []
    await adapter.close()


@pytest.mark.asyncio
async def test_live_session_runs_over_the_interactions_adapter() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"event_type": "interaction.created", "interaction_id": "int_1"}),
            json.dumps(
                {
                    "event_type": "output.transcript.delta",
                    "transcript_id": "m1",
                    "source": "model",
                    "text": "On it.",
                }
            ),
            json.dumps(
                {
                    "event_type": "function_call",
                    "call_id": "c1",
                    "name": "say",
                    "arguments": {"text": "on it"},
                }
            ),
            json.dumps({"event_type": "interaction.completed"}),
        ]
    )
    adapter, _ = _interactions(sock)
    model: LiveModel = adapter
    await adapter.open()
    out: list[str] = []

    await LiveSession(model, out=out.append).run()
    await adapter.close()

    assert out == ["On it.", "on it"]
    result = [event for event in sock.sent if event["event_type"] == "function_result"]
    assert result == [
        {
            "event_type": "function_result",
            "call_id": "c1",
            "name": "say",
            "result": {"ok": True, "result": "said"},
        }
    ]
    assert sock.sent[-1] == {"event_type": "interaction.complete"}
    assert sock.closed


# ---- Qwen Omni realtime --------------------------------------------------------


def test_registry_builds_the_qwen_backend_and_needs_a_key(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("DASHSCOPE_API_KEY", QWEN_KEY)
    model = get_live_model("qwen:qwen3.8-omni-flash-realtime")
    assert isinstance(model, QwenLive)
    assert model.name == "qwen:qwen3.8-omni-flash-realtime"
    assert model.model == "qwen3.8-omni-flash-realtime"
    assert model.url() == (
        "wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime"
    )
    assert model.input_rate == 24_000  # `opendive live` pumps 24 kHz for `qwen:`
    live = get_live_model("qwen-live:")
    assert isinstance(live, QwenLive)
    assert live.model == QWEN_DEFAULT_MODEL
    assert live.input_rate == 16_000
    assert isinstance(get_live_model("dashscope:m"), QwenLive)
    monkeypatch.delenv("DASHSCOPE_API_KEY")
    with pytest.raises(ProviderError, match="DASHSCOPE_API_KEY"):
        get_live_model("qwen:qwen3.8-omni-flash-realtime")


def test_qwen_constructor_refuses_a_missing_key() -> None:
    with pytest.raises(ProviderError, match="DASHSCOPE_API_KEY"):
        QwenLive(name="qwen:m", model="m", api_key="")


@pytest.mark.asyncio
async def test_qwen_open_sends_the_dashscope_session_with_tools_and_instructions() -> None:
    sock = ScriptedSocket([])
    adapter, opened = _qwen(sock, instructions="be brief and safe")
    model: LiveModel = adapter
    assert model.name == "qwen:qwen3.8-omni-flash-realtime"

    await adapter.open()

    url, headers = opened[0]
    assert url == (
        "wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime"
    )
    assert headers == {"Authorization": f"Bearer {QWEN_KEY}"}
    assert sock.sent[0]["type"] == "session.update"
    session = sock.sent[0]["session"]
    assert session["modalities"] == ["text"]
    assert session["instructions"] == "be brief and safe"
    assert session["input_audio_format"] == "pcm16"
    assert session["input_audio_transcription"] == {"model": "gummy-realtime-v1"}
    assert session["turn_detection"] == {"type": "server_vad"}
    assert session["tool_choice"] == "auto"
    tools = session["tools"]
    assert [tool["name"] for tool in tools] == [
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
    assert all(tool["type"] == "function" for tool in tools)

    await adapter.close()
    assert sock.closed


@pytest.mark.asyncio
async def test_qwen_session_without_vad_or_instructions() -> None:
    sock = ScriptedSocket([])
    adapter, _ = _qwen(sock, vad=False)
    await adapter.open()
    session = sock.sent[0]["session"]
    assert "instructions" not in session
    assert session["turn_detection"] is None
    await adapter.close()


@pytest.mark.asyncio
async def test_qwen_sends_images_as_raw_base64_and_resamples_audio() -> None:
    sock = ScriptedSocket([])
    adapter, _ = _qwen(sock, input_rate=24_000)
    await adapter.open()
    sock.sent.clear()

    await adapter.send_image(JPEG)
    assert sock.sent == [
        {"type": "input_image_buffer.append", "image": base64.b64encode(JPEG).decode("ascii")}
    ]

    sock.sent.clear()
    pcm = bytes(range(256)) * 4  # 512 samples at 24 kHz
    await adapter.send_audio(pcm)
    assert len(sock.sent) == 1
    assert sock.sent[0]["type"] == "input_audio_buffer.append"
    sent = base64.b64decode(sock.sent[0]["audio"])
    expected = max(1, int(512 * 16_000 / 24_000))
    assert len(sent) == expected * 2
    assert resample_pcm16(pcm, 16_000, 16_000) == pcm
    await adapter.close()


@pytest.mark.asyncio
async def test_qwen_16k_input_passes_through() -> None:
    sock = ScriptedSocket([])
    adapter, _ = _qwen(sock)  # input_rate defaults to 16 kHz
    assert adapter.input_rate == 16_000
    await adapter.open()
    sock.sent.clear()

    await adapter.send_audio(PCM)

    assert sock.sent == [
        {"type": "input_audio_buffer.append", "audio": base64.b64encode(PCM).decode("ascii")}
    ]
    await adapter.close()


@pytest.mark.asyncio
async def test_qwen_events_dispatch_function_call_arguments_and_transcripts() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"type": "session.created"}),
            json.dumps({"type": "response.output_text.delta", "delta": "hel"}),
            json.dumps({"type": "response.audio_transcript.delta", "delta": "lo"}),
            json.dumps(
                {
                    "type": "response.function_call_arguments.done",
                    "call_id": "c1",
                    "name": "say",
                    "arguments": '{"text": "hi"}',
                }
            ),
            json.dumps(
                {
                    "type": "response.output_item.done",
                    "item": {
                        "type": "function_call",
                        "call_id": "c2",
                        "name": "find",
                        "arguments": '{"target": "search"}',
                    },
                }
            ),
            json.dumps(
                {
                    "type": "conversation.item.input_audio_transcription.completed",
                    "transcript": "open music",
                }
            ),
            json.dumps({"type": "input_audio_buffer.speech_started"}),
        ]
    )
    adapter, _ = _qwen(sock)
    await adapter.open()

    events = [event async for event in adapter.events()]
    await adapter.close()

    assert events == [
        TextDelta("hel"),
        TextDelta("lo"),
        ToolCall("c1", "say", {"text": "hi"}),
        ToolCall("c2", "find", {"target": "search"}),
        InputTranscript("open music"),
        Interrupted(),
    ]


@pytest.mark.asyncio
async def test_qwen_error_event_raises_a_scrubbed_provider_error() -> None:
    sock = ScriptedSocket(
        [
            json.dumps(
                {
                    "type": "error",
                    "error": {"code": "invalid_api_key", "message": f"bad key {QWEN_KEY}"},
                }
            )
        ]
    )
    adapter, _ = _qwen(sock)
    await adapter.open()
    with pytest.raises(ProviderError) as info:
        async for _event in adapter.events():
            pass
    text = str(info.value)
    assert "invalid_api_key" in text
    assert QWEN_KEY not in text
    await adapter.close()


@pytest.mark.asyncio
async def test_live_session_runs_over_the_qwen_adapter() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"type": "session.created"}),
            json.dumps(
                {
                    "type": "response.function_call_arguments.done",
                    "call_id": "call_say",
                    "name": "say",
                    "arguments": '{"text": "on it"}',
                }
            ),
        ]
    )
    adapter, _ = _qwen(sock)
    await adapter.open()
    out: list[str] = []

    await LiveSession(adapter, out=out.append).run()

    assert out == ["on it"]
    assert sock.sent[-2] == {
        "type": "conversation.item.create",
        "item": {
            "type": "function_call_output",
            "call_id": "call_say",
            "output": '{"ok": true, "result": "said"}',
        },
    }
    assert sock.sent[-1] == {"type": "response.create"}
    await adapter.close()
