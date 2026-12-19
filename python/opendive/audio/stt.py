"""Speech-to-text: local OpenAI-compatible servers plus OpenAI, Gemini and DeepSeek.

`SttClient` prefers the Qwen3-ASR server (127.0.0.1:8001, stronger Korean) and
falls back to the whisper server (127.0.0.1:8014); `OPENDIVE_STT_URL` overrides.
`CloudStt` speaks the cloud APIs over httpx only: OpenAI `/audio/transcriptions`,
Gemini `generateContent` with inline audio, DeepSeek `/v1/tools/asr`.
"""

from __future__ import annotations

import base64
import io
import math
import os
import wave
from dataclasses import dataclass
from typing import Protocol

import httpx

DEFAULT_ENDPOINTS = (
    "http://127.0.0.1:8001/v1/audio/transcriptions",
    "http://127.0.0.1:8014/v1/audio/transcriptions",
)
QWEN3_PORT = 8001


class SttError(RuntimeError):
    """No STT server answered, or none returned text."""


class SttLike(Protocol):
    """What the voice path needs: WAV bytes in, text out."""

    def transcribe(self, wav: bytes) -> str: ...


def resolve_endpoints(spec: str | None) -> tuple[str, ...]:
    """`--stt` specs: qwen3 (8001), whisper (8014), whisper-local, or a URL."""
    name = (spec or "").strip()
    if not name:
        return ()
    if name in ("qwen3", "qwen", "qwen3-asr"):
        return (DEFAULT_ENDPOINTS[0],)
    if name in ("whisper", "whisper-local"):
        return (DEFAULT_ENDPOINTS[1],)
    if name.startswith("http://") or name.startswith("https://"):
        return (name,)
    raise ValueError(f"unknown STT spec {name!r} (use qwen3, whisper or a URL)")


def candidate_endpoints() -> list[str]:
    endpoints: list[str] = []
    custom = os.environ.get("OPENDIVE_STT_URL", "").strip()
    if custom:
        endpoints.append(custom)
    for endpoint in DEFAULT_ENDPOINTS:
        if endpoint not in endpoints:
            endpoints.append(endpoint)
    return endpoints


@dataclass
class SttClient:
    """Posts WAV bytes to /v1/audio/transcriptions, trying endpoints in order."""

    endpoints: tuple[str, ...] = ()
    timeout_s: float = 30.0
    language: str | None = None
    transport: httpx.BaseTransport | None = None  # tests inject a MockTransport

    def transcribe(self, wav: bytes) -> str:
        failures: list[str] = []
        endpoints = list(self.endpoints) or candidate_endpoints()
        for endpoint in endpoints:
            try:
                return self._transcribe_one(endpoint, wav)
            except (httpx.HTTPError, SttError, ValueError) as exc:
                failures.append(f"{endpoint}: {exc}")
        raise SttError("no STT server answered (" + "; ".join(failures) + ")")

    def _transcribe_one(self, endpoint: str, wav: bytes) -> str:
        model = "qwen3-asr" if _port(endpoint) == QWEN3_PORT else "whisper-small"
        files = {"file": ("audio.wav", wav, "audio/wav")}
        data = {"model": model}
        if self.language:
            data["language"] = self.language
        with httpx.Client(timeout=self.timeout_s, transport=self.transport) as client:
            response = client.post(endpoint, files=files, data=data)
            response.raise_for_status()
            payload = response.json()
        text = payload.get("text") if isinstance(payload, dict) else None
        if not isinstance(text, str):
            raise ValueError("no text in STT response")
        return text.strip()


def _port(endpoint: str) -> int | None:
    try:
        port = httpx.URL(endpoint).port
    except httpx.InvalidURL:
        return None
    return port


OPENAI_STT_URL = "https://api.openai.com/v1/audio/transcriptions"
GEMINI_STT_URL = "https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent"
DEEPSEEK_BASE_URL = "https://api.deepseek.com/v1"
DEEPSEEK_MAX_SECONDS = 120.0  # DeepSeek's per-request audio cap
DEFAULT_CLOUD_MODELS = {"openai": "whisper-1", "gemini": "gemini-2.5-flash", "deepseek": "asr"}


def wav_seconds(wav: bytes) -> float | None:
    """Duration of a WAV recording, or None when the bytes are not a parsable WAV."""
    try:
        with wave.open(io.BytesIO(wav), "rb") as handle:
            rate = handle.getframerate()
            frames = handle.getnframes()
    except (wave.Error, EOFError, ValueError):
        return None
    return frames / rate if rate > 0 else None


class CloudStt:
    """Cloud STT through httpx only (no SDK): an OpenAI-compatible
    `/audio/transcriptions`, Gemini `generateContent` with inline audio or
    DeepSeek `/v1/tools/asr`."""

    def __init__(
        self,
        vendor: str,
        *,
        api_key: str,
        model: str = "",
        base_url: str = "",
        language: str | None = None,
        timeout_s: float = 30.0,
        transport: httpx.BaseTransport | None = None,
    ) -> None:
        self.vendor = vendor
        self.api_key = api_key
        self.model = model or DEFAULT_CLOUD_MODELS.get(vendor, "gemini-2.5-flash")
        self.base_url = base_url.rstrip("/")
        self.language = language
        self.timeout_s = timeout_s
        self.transport = transport

    def transcribe(self, wav: bytes) -> str:
        if self.vendor == "openai":
            return self._openai(wav)
        if self.vendor == "deepseek":
            return self._deepseek(wav)
        return self._gemini(wav)

    def _openai(self, wav: bytes) -> str:
        url = f"{self.base_url}/audio/transcriptions" if self.base_url else OPENAI_STT_URL
        files = {"file": ("audio.wav", wav, "audio/wav")}
        data = {"model": self.model}
        if self.language:
            data["language"] = self.language
        with httpx.Client(timeout=self.timeout_s, transport=self.transport) as client:
            response = client.post(
                url, files=files, data=data, headers={"Authorization": f"Bearer {self.api_key}"}
            )
            response.raise_for_status()
            payload = response.json()
        text = payload.get("text") if isinstance(payload, dict) else None
        if not isinstance(text, str):
            raise ValueError("no text in STT response")
        return text.strip()

    def _gemini(self, wav: bytes) -> str:
        base = self.base_url or "https://generativelanguage.googleapis.com/v1beta"
        url = f"{base}/models/{self.model}:generateContent"
        body = {
            "contents": [
                {
                    "parts": [
                        {"text": "Transcribe the speech in this audio in its own language."},
                        {
                            "inline_data": {
                                "mime_type": "audio/wav",
                                "data": base64.b64encode(wav).decode("ascii"),
                            }
                        },
                    ]
                }
            ]
        }
        with httpx.Client(timeout=self.timeout_s, transport=self.transport) as client:
            response = client.post(url, json=body, headers={"x-goog-api-key": self.api_key})
            response.raise_for_status()
            payload = response.json()
        try:
            parts = payload["candidates"][0]["content"]["parts"]
            text = "".join(str(part.get("text", "")) for part in parts)
        except (KeyError, IndexError, TypeError):
            raise ValueError("no text in Gemini STT response") from None
        return text.strip()

    def _deepseek(self, wav: bytes) -> str:
        """DeepSeek `/tools/asr`: no model field and the service detects the language."""
        seconds = wav_seconds(wav)
        if seconds is not None and seconds > DEEPSEEK_MAX_SECONDS:
            raise SttError(
                f"deepseek-stt takes at most {DEEPSEEK_MAX_SECONDS:.0f} s at a time; "
                f"this was {math.ceil(seconds)} s, so nothing was sent"
            )
        base = self.base_url or DEEPSEEK_BASE_URL
        files = {"file": ("audio.wav", wav, "audio/wav")}
        with httpx.Client(timeout=self.timeout_s, transport=self.transport) as client:
            response = client.post(
                f"{base}/tools/asr",
                files=files,
                headers={"Authorization": f"Bearer {self.api_key}"},
            )
            response.raise_for_status()
            payload = response.json()
        text = payload.get("text") if isinstance(payload, dict) else None
        if not isinstance(text, str):
            raise ValueError("no text in STT response")
        return text.strip()


def _pcm16_mono(wav: bytes) -> tuple[bytes, int]:
    """Mono 16-bit PCM and its sample rate from WAV bytes."""
    try:
        with wave.open(io.BytesIO(wav), "rb") as handle:
            channels = handle.getnchannels()
            width = handle.getsampwidth()
            rate = handle.getframerate()
            frames = handle.readframes(handle.getnframes())
    except (wave.Error, EOFError, ValueError) as exc:
        raise SttError(f"the recording is not a readable WAV file ({exc})") from None
    if width != 2:
        raise SttError("on-device speech needs 16-bit audio")
    if channels == 1:
        return frames, rate
    if channels <= 0:
        raise SttError("the recording has no audio channels")
    # Keep the first channel: every recording the app makes is mono, but a
    # stereo WAV passed by hand should still transcribe.
    pcm = bytearray()
    step = channels * 2
    for offset in range(0, len(frames) - step + 1, step):
        pcm += frames[offset : offset + 2]
    return bytes(pcm), rate


@dataclass
class LocalSpeechClient:
    """Speech-to-text with a model downloaded on this computer
    (`audio/local_speech.py`): no server, no key, nothing sent anywhere.
    WAV bytes in, text out, the same shape as `SttClient`."""

    spec: str
    language: str | None = None

    @property
    def name(self) -> str:
        return self.spec

    def transcribe(self, wav: bytes) -> str:
        from . import local_speech

        if not local_speech.is_local(self.spec):
            raise SttError(f"unknown on-device speech model {self.spec!r}")
        why = local_speech.problem(self.spec)
        if why:
            raise SttError(why)
        pcm, rate = _pcm16_mono(wav)
        try:
            return local_speech.transcribe(self.spec, pcm, rate, self.language or "")
        except local_speech.LocalSpeechError as exc:
            raise SttError(str(exc)) from exc


@dataclass
class FallbackStt:
    """Tries each speech-to-text client in order (configured, then a model
    downloaded on this Mac). The last error is raised when none answered."""

    clients: tuple[SttLike, ...]

    def transcribe(self, wav: bytes) -> str:
        failures: list[str] = []
        for client in self.clients:
            try:
                return client.transcribe(wav)
            except (httpx.HTTPError, SttError, ValueError) as exc:
                failures.append(str(exc))
        raise SttError("no speech-to-text answered (" + "; ".join(failures) + ")")


def stt_for(
    spec: str | None, *, language: str | None = None
) -> SttClient | CloudStt | LocalSpeechClient | FallbackStt:
    """A client from an `--stt` spec.

    - a local model spec (`parakeet:v3`, `canary:180m-flash`, `whisper:small`,
      `whisper:turbo`) runs on this computer through `local_speech`;
    - no spec at all uses the chosen on-device model when one is downloaded
      and ready (`local_speech.selected()`), else the local servers;
    - `openai-stt[:model]`, `gemini-stt[:model]` or `deepseek-stt[:model]`
      use that cloud service;
    - a local spec (`qwen3`, `whisper`, `whisper-local`) or URL posts to that
      OpenAI-compatible server, falling back to a model downloaded on this Mac
      when one is ready.
    """
    name = (spec or "").strip()
    from . import local_speech

    if local_speech.is_local(name):
        return LocalSpeechClient(name, language)
    for vendor, env, default_model in (
        ("openai", "OPENAI_API_KEY", "whisper-1"),
        ("gemini", "GEMINI_API_KEY", "gemini-2.5-flash"),
        ("deepseek", "DEEPSEEK_API_KEY", "asr"),
    ):
        if name.startswith(vendor + "-stt"):
            model = name.split(":", 1)[1].strip() if ":" in name else default_model
            key = os.environ.get(env)
            if not key:
                raise SttError(f"{vendor}-stt needs {env}")
            return CloudStt(vendor, api_key=key, model=model, language=language)
    if not name:
        ready = local_speech.selected()
        if ready:
            return LocalSpeechClient(ready, language)
    client = SttClient(endpoints=resolve_endpoints(spec), language=language)
    other = local_speech.downloaded()
    if other:
        return FallbackStt((client, LocalSpeechClient(other, language)))
    return client
