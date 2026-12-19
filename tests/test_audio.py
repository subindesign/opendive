"""M5 voice: energy VAD, WAV encoding, the STT client (offline, mocked HTTP)."""

from __future__ import annotations

import io
import wave

import httpx
import pytest
from opendive.audio.stt import SttClient, SttError, candidate_endpoints
from opendive.audio.vad import EndOfSpeech, rms
from opendive.audio.voice import wav_bytes

QWEN = "http://127.0.0.1:8001/v1/audio/transcriptions"
WHISPER = "http://127.0.0.1:8014/v1/audio/transcriptions"


def test_rms_of_silence_and_a_tone() -> None:
    assert rms([]) == 0.0
    assert rms([0.0] * 160) == 0.0
    level = rms([0.5] * 160)
    assert 0.45 < level < 0.55


def test_vad_reports_end_of_speech_after_the_hangover() -> None:
    detector = EndOfSpeech(threshold=0.01, hangover_s=0.1)
    assert detector.feed([0.0] * 100) is False  # silence before speech
    assert detector.started is False
    assert detector.feed([0.2] * 100) is False  # speech
    assert detector.started is True
    assert detector.feed([0.0] * 100) is False  # 6 ms of silence: not yet
    assert detector.feed([0.0] * 1600) is True  # 0.1 s of silence: done


def test_wav_bytes_is_a_valid_mono_wav() -> None:
    data = wav_bytes([0.0, 0.5, -0.5, 1.0], sample_rate=16000)
    with wave.open(io.BytesIO(data)) as wav:
        assert wav.getnchannels() == 1
        assert wav.getsampwidth() == 2
        assert wav.getframerate() == 16000
        assert wav.getnframes() == 4


def test_candidate_endpoints_puts_the_env_override_first(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("OPENDIVE_STT_URL", "http://127.0.0.1:9999/v1/audio/transcriptions")
    endpoints = candidate_endpoints()
    assert endpoints[0] == "http://127.0.0.1:9999/v1/audio/transcriptions"
    assert QWEN in endpoints
    assert WHISPER in endpoints


def test_stt_client_posts_the_wav_and_returns_the_text() -> None:
    seen: dict[str, str] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        seen["content_type"] = request.headers.get("content-type", "")
        seen["body"] = request.content.decode("latin-1")
        return httpx.Response(200, json={"text": "  hello world "})

    client = SttClient(endpoints=(QWEN,), transport=httpx.MockTransport(handler))
    assert client.transcribe(b"RIFF-test") == "hello world"
    assert "multipart/form-data" in seen["content_type"]
    assert "qwen3-asr" in seen["body"]


def test_stt_client_falls_back_to_the_next_endpoint() -> None:
    calls: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        calls.append(str(request.url))
        if "8001" in str(request.url):
            return httpx.Response(503)
        return httpx.Response(200, json={"text": "from whisper"})

    client = SttClient(endpoints=(QWEN, WHISPER), transport=httpx.MockTransport(handler))
    assert client.transcribe(b"wav") == "from whisper"
    assert calls == [QWEN, WHISPER]


def test_stt_client_raises_when_no_server_answers() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(503)

    client = SttClient(endpoints=(QWEN,), transport=httpx.MockTransport(handler))
    with pytest.raises(SttError):
        client.transcribe(b"wav")


def test_resolve_endpoints_understands_the_stt_specs() -> None:
    from opendive.audio.stt import resolve_endpoints

    assert resolve_endpoints(None) == ()
    assert resolve_endpoints("qwen3") == (QWEN,)
    assert resolve_endpoints("whisper") == (WHISPER,)
    assert resolve_endpoints("whisper-local") == (WHISPER,)
    assert resolve_endpoints("http://127.0.0.1:9999/stt") == ("http://127.0.0.1:9999/stt",)
    with pytest.raises(ValueError):
        resolve_endpoints("nope")


def test_stt_client_sends_the_language_when_given() -> None:
    seen: dict[str, str] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        seen["body"] = request.content.decode("latin-1")
        return httpx.Response(200, json={"text": "\uc548\ub155"})

    client = SttClient(endpoints=(QWEN,), language="ko", transport=httpx.MockTransport(handler))
    assert client.transcribe(b"wav") == "\uc548\ub155"
    assert "ko" in seen["body"]
    assert "language" in seen["body"]


def test_looks_complete_flags_trailing_speech() -> None:
    from opendive.audio.utterance import looks_complete

    assert looks_complete("open Safari")
    assert looks_complete("\uc0ac\ud30c\ub9ac\ub97c \uc5f4\uc5b4\uc918")
    assert not looks_complete("")
    assert not looks_complete("open Safari and")
    assert not looks_complete("scroll down,")
    assert not looks_complete("click the")


def test_adaptive_vad_raises_the_floor_on_noise() -> None:
    from opendive.audio.vad import EndOfSpeech

    detector = EndOfSpeech(threshold=0.01, hangover_s=0.1, adaptive=True)
    for _ in range(50):
        detector.feed([0.02] * 100)  # steady noise, below the adaptive limit
    assert detector.noise_floor > 0.015
    assert not detector.started
    assert detector.feed([0.5] * 100) is False
    assert detector.started
