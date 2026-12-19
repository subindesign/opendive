"""P6 rest: realtime provider adapters — OpenAI Realtime, Gemini Live, Qwen Omni (offline)."""

from __future__ import annotations

import asyncio
import base64
import json
from collections.abc import Awaitable, Callable
from typing import Any

import pytest
from opendive.providers import ProviderError, get_provider
from opendive.providers.base import Message
from opendive.providers.gemini_live import GeminiLiveProvider, build_ws_url
from opendive.providers.openai_realtime import OpenAIRealtimeProvider, QwenOmniProvider

ConnectFn = Callable[[str, dict[str, str]], Awaitable[Any]]
JPEG = b"\xff\xd8jpeg"


class ScriptedSocket:
    """A websocket double: records sent JSON, replays scripted server frames."""

    def __init__(self, incoming: list[str | bytes]) -> None:
        self.incoming = list(incoming)
        self.sent: list[dict[str, Any]] = []
        self.closed = False

    async def send(self, data: str) -> None:
        self.sent.append(json.loads(data))

    async def recv(self) -> str | bytes:
        if not self.incoming:
            raise AssertionError("scripted socket is empty")
        return self.incoming.pop(0)

    async def close(self) -> None:
        self.closed = True


class SilentSocket(ScriptedSocket):
    async def recv(self) -> str | bytes:
        await asyncio.sleep(1.0)
        return "{}"


def _connector(socket: ScriptedSocket) -> tuple[ConnectFn, list[tuple[str, dict[str, str]]]]:
    opened: list[tuple[str, dict[str, str]]] = []

    async def connect(url: str, headers: dict[str, str]) -> ScriptedSocket:
        opened.append((url, headers))
        return socket

    return connect, opened


@pytest.mark.asyncio
async def test_openai_realtime_streams_one_text_turn() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"type": "session.created"}),
            json.dumps({"type": "response.output_text.delta", "delta": "hel"}),
            json.dumps({"type": "response.output_text.delta", "delta": "lo"}),
            json.dumps({"type": "response.done", "response": {"status": "completed"}}),
        ]
    )
    connect, opened = _connector(sock)
    provider = OpenAIRealtimeProvider(
        name="openai-realtime:gpt-realtime-test",
        model="gpt-realtime-test",
        api_key="sk-rt-secret",
        connect=connect,
    )
    chunks = [
        chunk
        async for chunk in provider.stream(
            [Message("system", "be brief"), Message("user", "hi", images=(JPEG,))],
            max_tokens=50,
        )
    ]
    assert "".join(chunks) == "hello"
    assert sock.closed

    url, headers = opened[0]
    assert url == "wss://api.openai.com/v1/realtime?model=gpt-realtime-test"
    assert headers == {"Authorization": "Bearer sk-rt-secret"}

    events = sock.sent
    assert events[0]["type"] == "session.update"
    session = events[0]["session"]
    assert session["type"] == "realtime"
    assert session["output_modalities"] == ["text"]
    assert session["max_output_tokens"] == 50
    assert session["instructions"] == "be brief"

    text_item = events[1]
    assert text_item["type"] == "conversation.item.create"
    assert text_item["item"]["role"] == "user"
    assert text_item["item"]["content"] == [{"type": "input_text", "text": "hi"}]

    image_part = events[2]["item"]["content"][0]
    assert image_part["type"] == "input_image"
    assert image_part["image_url"].startswith("data:image/jpeg;base64,")
    assert events[-1] == {"type": "response.create"}


@pytest.mark.asyncio
async def test_openai_realtime_error_event_is_scrubbed() -> None:
    sock = ScriptedSocket(
        [
            json.dumps(
                {
                    "type": "error",
                    "error": {"code": "invalid_api_key", "message": "bad key sk-rt-secret"},
                }
            )
        ]
    )
    connect, _ = _connector(sock)
    provider = OpenAIRealtimeProvider(
        name="openai-realtime:m", model="m", api_key="sk-rt-secret", connect=connect
    )
    with pytest.raises(ProviderError) as info:
        async for _chunk in provider.stream([Message("user", "hi")]):
            pass
    text = str(info.value)
    assert "invalid_api_key" in text
    assert "sk-rt-secret" not in text


@pytest.mark.asyncio
async def test_openai_realtime_non_completed_response_raises() -> None:
    sock = ScriptedSocket([json.dumps({"type": "response.done", "response": {"status": "failed"}})])
    connect, _ = _connector(sock)
    provider = OpenAIRealtimeProvider(
        name="openai-realtime:m", model="m", api_key="sk-rt-secret", connect=connect
    )
    with pytest.raises(ProviderError, match="failed"):
        async for _chunk in provider.stream([Message("user", "hi")]):
            pass


@pytest.mark.asyncio
async def test_realtime_connection_failure_is_a_provider_error() -> None:
    async def refuse(url: str, headers: dict[str, str]) -> Any:
        raise OSError(f"refused {url} {headers.get('Authorization', '')}")

    provider = OpenAIRealtimeProvider(
        name="openai-realtime:m", model="m", api_key="sk-rt-secret", connect=refuse
    )
    with pytest.raises(ProviderError) as info:
        async for _chunk in provider.stream([Message("user", "hi")]):
            pass
    assert "refused" in str(info.value)
    assert "sk-rt-secret" not in str(info.value)


@pytest.mark.asyncio
async def test_openai_realtime_receive_timeout_is_a_provider_error() -> None:
    connect, _ = _connector(SilentSocket([]))
    provider = OpenAIRealtimeProvider(
        name="openai-realtime:m",
        model="m",
        api_key="sk-rt-secret",
        timeout_s=0.05,
        connect=connect,
    )
    with pytest.raises(ProviderError, match="timed out"):
        async for _chunk in provider.stream([Message("user", "hi")]):
            pass


@pytest.mark.asyncio
async def test_gemini_live_streams_one_text_turn() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"setupComplete": {}}),
            json.dumps(
                {
                    "serverContent": {
                        "modelTurn": {
                            "parts": [{"text": "hel"}, {"thought": True, "text": "hidden"}]
                        }
                    }
                }
            ),
            json.dumps(
                {
                    "serverContent": {
                        "modelTurn": {"parts": [{"text": "lo"}]},
                        "turnComplete": True,
                    }
                }
            ),
        ]
    )
    connect, opened = _connector(sock)
    provider = GeminiLiveProvider(
        name="gemini-live:gemini-4-live",
        model="gemini-4-live",
        api_key="g-live-secret",
        connect=connect,
    )
    chunks = [
        chunk
        async for chunk in provider.stream(
            [
                Message("system", "be brief"),
                Message("user", "what is this?", images=(JPEG,)),
                Message("assistant", "earlier answer"),
            ],
            max_tokens=64,
        )
    ]
    assert "".join(chunks) == "hello"
    assert sock.closed

    url, headers = opened[0]
    assert url == build_ws_url("https://generativelanguage.googleapis.com/v1beta")
    assert url == (
        "wss://generativelanguage.googleapis.com/ws/"
        "google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )
    assert headers == {"x-goog-api-key": "g-live-secret"}

    setup = sock.sent[0]["setup"]
    assert setup["model"] == "models/gemini-4-live"
    assert setup["generationConfig"] == {"responseModalities": ["TEXT"], "maxOutputTokens": 64}
    assert setup["systemInstruction"] == {"parts": [{"text": "be brief"}]}

    content = sock.sent[1]["clientContent"]
    assert content["turnComplete"] is True
    turns = content["turns"]
    assert [turn["role"] for turn in turns] == ["user", "model"]
    assert turns[0]["parts"][0] == {"text": "what is this?"}
    inline = turns[0]["parts"][1]["inlineData"]
    assert inline["mimeType"] == "image/jpeg"
    assert inline["data"] == base64.b64encode(JPEG).decode("ascii")
    assert turns[1]["parts"] == [{"text": "earlier answer"}]


@pytest.mark.asyncio
async def test_gemini_live_error_is_scrubbed() -> None:
    sock = ScriptedSocket(
        [json.dumps({"error": {"status": "UNAUTHENTICATED", "message": "bad key g-live-secret"}})]
    )
    connect, _ = _connector(sock)
    provider = GeminiLiveProvider(
        name="gemini-live:gemini-4-live",
        model="gemini-4-live",
        api_key="g-live-secret",
        connect=connect,
    )
    with pytest.raises(ProviderError) as info:
        async for _chunk in provider.stream([Message("user", "hi")]):
            pass
    text = str(info.value)
    assert "UNAUTHENTICATED" in text
    assert "g-live-secret" not in text


def _sequence_connector(
    sockets: list[ScriptedSocket],
) -> tuple[ConnectFn, list[tuple[str, dict[str, str]]]]:
    opened: list[tuple[str, dict[str, str]]] = []
    remaining = iter(sockets)

    async def connect(url: str, headers: dict[str, str]) -> ScriptedSocket:
        opened.append((url, headers))
        return next(remaining)

    return connect, opened


@pytest.mark.asyncio
async def test_gemini_live_falls_back_to_audio_transcription() -> None:
    refused = ScriptedSocket(
        [
            json.dumps(
                {
                    "error": {
                        "status": "INVALID_ARGUMENT",
                        "message": "The requested combination of response modalities (TEXT) "
                        "is not supported by the model.",
                    }
                }
            )
        ]
    )
    audio = ScriptedSocket(
        [
            json.dumps({"setupComplete": {}}),
            json.dumps(
                {
                    "serverContent": {
                        "modelTurn": {
                            "parts": [
                                {
                                    "inlineData": {
                                        "mimeType": "audio/pcm;rate=24000",
                                        "data": "AAAA",
                                    }
                                }
                            ]
                        }
                    }
                }
            ),
            json.dumps({"serverContent": {"outputTranscription": {"text": "Pong."}}}),
            json.dumps({"serverContent": {"turnComplete": True}}),
        ]
    )
    connect, opened = _sequence_connector([refused, audio])
    provider = GeminiLiveProvider(
        name="gemini-live:gemini-4-live",
        model="gemini-4-live",
        api_key="g-live-secret",
        connect=connect,
    )
    chunks = [c async for c in provider.stream([Message("user", "pong?")], max_tokens=8)]
    assert "".join(chunks) == "Pong."
    assert len(opened) == 2
    assert refused.sent[0]["setup"]["generationConfig"] == {
        "responseModalities": ["TEXT"],
        "maxOutputTokens": 8,
    }
    setup = audio.sent[0]["setup"]
    assert setup["generationConfig"] == {"responseModalities": ["AUDIO"]}
    assert setup["outputAudioTranscription"] == {}
    assert "maxOutputTokens" not in setup["generationConfig"]
    assert audio.closed and refused.closed


@pytest.mark.asyncio
async def test_gemini_live_other_setup_errors_do_not_retry() -> None:
    sock = ScriptedSocket(
        [json.dumps({"error": {"status": "UNAUTHENTICATED", "message": "bad key g-live-secret"}})]
    )
    calls = 0

    async def connect(url: str, headers: dict[str, str]) -> ScriptedSocket:
        nonlocal calls
        del url, headers
        calls += 1
        return sock

    provider = GeminiLiveProvider(
        name="gemini-live:gemini-4-live",
        model="gemini-4-live",
        api_key="g-live-secret",
        connect=connect,
    )
    with pytest.raises(ProviderError):
        async for _chunk in provider.stream([Message("user", "hi")]):
            pass
    assert calls == 1


def test_gemini_live_build_ws_url() -> None:
    assert build_ws_url("https://example.invalid/v1beta") == (
        "wss://example.invalid/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )
    already = "ws://127.0.0.1:1/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    assert build_ws_url(already) == already


@pytest.mark.asyncio
async def test_qwen_omni_uses_dashscope_shape() -> None:
    sock = ScriptedSocket(
        [
            json.dumps({"type": "response.output_text.delta", "delta": "ok"}),
            json.dumps({"type": "response.done", "response": {"status": "completed"}}),
        ]
    )
    connect, opened = _connector(sock)
    provider = QwenOmniProvider(
        name="qwen:qwen3.8-omni-flash-realtime",
        model="qwen3.8-omni-flash-realtime",
        api_key="ds-secret",
        connect=connect,
    )
    chunks = [chunk async for chunk in provider.stream([Message("user", "look", images=(JPEG,))])]
    assert "".join(chunks) == "ok"

    url, headers = opened[0]
    assert url == (
        "wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime"
    )
    assert headers == {"Authorization": "Bearer ds-secret"}

    session_event = sock.sent[0]
    assert session_event["type"] == "session.update"
    session = session_event["session"]
    assert session["modalities"] == ["text"]
    assert "output_modalities" not in session

    images = [event for event in sock.sent if event["type"] == "input_image_buffer.append"]
    assert len(images) == 1
    assert images[0]["image"] == base64.b64encode(JPEG).decode("ascii")
    assert sock.sent[-1] == {"type": "response.create"}


def test_realtime_vendors_need_their_keys(monkeypatch: pytest.MonkeyPatch) -> None:
    for env in ("OPENAI_API_KEY", "GEMINI_API_KEY", "DASHSCOPE_API_KEY"):
        monkeypatch.delenv(env, raising=False)
    with pytest.raises(ProviderError):
        get_provider("openai-realtime:gpt-realtime-test")
    with pytest.raises(ProviderError):
        get_provider("gemini-live:gemini-4-live")
    with pytest.raises(ProviderError):
        get_provider("qwen:qwen3.8-omni-flash-realtime")
    with pytest.raises(ValueError):
        get_provider("openai-realtime:")

    monkeypatch.setenv("OPENAI_API_KEY", "sk-rt")
    monkeypatch.setenv("GEMINI_API_KEY", "g-key")
    monkeypatch.setenv("DASHSCOPE_API_KEY", "ds-key")
    assert isinstance(get_provider("openai-realtime:gpt-realtime-test"), OpenAIRealtimeProvider)
    assert isinstance(get_provider("gemini-live:gemini-4-live"), GeminiLiveProvider)
    assert isinstance(get_provider("qwen:qwen3.8-omni-flash-realtime"), QwenOmniProvider)
