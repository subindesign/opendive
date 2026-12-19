"""Cloud STT through httpx (MockTransport): OpenAI-compatible, Gemini and DeepSeek."""

from __future__ import annotations

import io
import json
import wave

import httpx
import pytest
from opendive.audio.stt import CloudStt, SttError, stt_for, wav_seconds


def wav_of(seconds: float, rate: int = 16_000) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(rate)
        wav.writeframes(b"\x00\x00" * int(seconds * rate))
    return buf.getvalue()


def test_openai_cloud_stt_posts_audio_with_a_bearer_key() -> None:
    seen: dict[str, object] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        seen["url"] = str(request.url)
        seen["auth"] = request.headers.get("authorization")
        seen["has_audio"] = b"RIFF" in request.content
        return httpx.Response(200, json={"text": "  hello  "})

    client = CloudStt("openai", api_key="sk-x", transport=httpx.MockTransport(handler))
    assert client.transcribe(b"RIFF....WAVE") == "hello"
    assert str(seen["url"]).endswith("/audio/transcriptions")
    assert seen["auth"] == "Bearer sk-x"
    assert seen["has_audio"] is True


def test_gemini_cloud_stt_sends_inline_audio_and_reads_the_text() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        assert request.headers.get("x-goog-api-key") == "gk"
        body = json.loads(request.content)
        parts = body["contents"][0]["parts"]
        assert "inline_data" in parts[1]
        return httpx.Response(
            200, json={"candidates": [{"content": {"parts": [{"text": "안녕"}]}}]}
        )

    client = CloudStt("gemini", api_key="gk", transport=httpx.MockTransport(handler))
    assert client.transcribe(b"RIFF") == "안녕"


def test_deepseek_cloud_stt_posts_audio_to_tools_asr_without_a_model_field() -> None:
    seen: dict[str, object] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        seen["url"] = str(request.url)
        seen["auth"] = request.headers.get("authorization")
        seen["content_type"] = request.headers.get("content-type", "")
        seen["body"] = request.content
        return httpx.Response(200, json={"text": "  안녕  "})

    client = CloudStt("deepseek", api_key="ds-key", transport=httpx.MockTransport(handler))
    assert client.model == "asr"
    assert client.transcribe(b"RIFF....WAVE") == "안녕"
    assert seen["url"] == "https://api.deepseek.com/v1/tools/asr"
    assert seen["auth"] == "Bearer ds-key"
    assert "multipart/form-data" in str(seen["content_type"])
    body = seen["body"]
    assert isinstance(body, bytes)
    assert b"RIFF" in body
    assert b'name="model"' not in body  # DeepSeek's endpoint has no model field


def test_deepseek_cloud_stt_honours_a_base_url_override() -> None:
    seen: dict[str, object] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        seen["url"] = str(request.url)
        return httpx.Response(200, json={"text": "hi"})

    client = CloudStt(
        "deepseek",
        api_key="ds-key",
        base_url="https://asr.example.test/v1/",
        transport=httpx.MockTransport(handler),
    )
    assert client.transcribe(b"RIFF") == "hi"
    assert seen["url"] == "https://asr.example.test/v1/tools/asr"


def test_deepseek_stt_never_sends_audio_over_its_120_second_cap() -> None:
    calls: list[bytes] = []

    def handler(request: httpx.Request) -> httpx.Response:
        calls.append(request.content)
        return httpx.Response(200, json={"text": "late"})

    client = CloudStt("deepseek", api_key="ds-key", transport=httpx.MockTransport(handler))
    with pytest.raises(SttError, match="at most 120 s"):
        client.transcribe(wav_of(121))
    assert calls == []
    assert wav_seconds(b"RIFF....WAVE") is None


def test_stt_for_maps_deepseek_and_reads_the_key_from_the_env(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("DEEPSEEK_API_KEY", raising=False)
    with pytest.raises(SttError, match="DEEPSEEK_API_KEY"):
        stt_for("deepseek-stt")
    monkeypatch.setenv("DEEPSEEK_API_KEY", "ds-env")
    client = stt_for("deepseek-stt:ignored-model", language="ko")
    assert isinstance(client, CloudStt)
    assert client.vendor == "deepseek"
    assert client.api_key == "ds-env"
    assert client.model == "ignored-model"
    assert client.language == "ko"
    default = stt_for("deepseek-stt")
    assert isinstance(default, CloudStt)
    assert default.model == "asr"
