"""Google Gemini Live API (`gemini-live:<model>`) — one explicit turn per WebSocket.

Maps `Provider.stream(messages)` onto `BidiGenerateContent`: connect, send
`setup` (system instruction, max output tokens), wait for `setupComplete`,
send the conversation as one `clientContent` turn (images as `inlineData`
parts), then yield text parts from `serverContent.modelTurn` (plus any
`outputTranscription` text) until `turnComplete`.

Newer live models are audio-only (they reject `responseModalities: ["TEXT"]`),
so a setup refused for its response modalities retries once on a fresh socket
with `responseModalities: ["AUDIO"]` + `outputAudioTranscription` and yields
the transcript text instead.

Text-only: this adapter does not stream mic audio or live screen frames; the
brain still captures one screenshot per turn and hands it over as a message
image.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import json
from collections.abc import AsyncIterator, Awaitable, Callable, Mapping
from typing import Any
from urllib.parse import urlparse

from .base import Message, ProviderError

DEFAULT_MODEL = "gemini-4-live"
DEFAULT_BASE_URL = "https://generativelanguage.googleapis.com/v1beta"

ConnectFn = Callable[[str, dict[str, str]], Awaitable[Any]]


def _scrub(text: str, secret: str | None) -> str:
    return text.replace(secret, "***") if secret else text


def _audio_only(error: str) -> bool:
    """True when the setup was refused because the model only takes AUDIO output."""
    lowered = error.lower()
    return "modalit" in lowered and "not supported" in lowered


def build_ws_url(base_url: str = DEFAULT_BASE_URL) -> str:
    """Build the BidiGenerateContent WebSocket URL from a Gemini REST base URL."""
    parsed = urlparse(base_url or DEFAULT_BASE_URL)
    if parsed.scheme in {"ws", "wss"} and "BidiGenerateContent" in parsed.path:
        return base_url
    scheme = "ws" if parsed.scheme in {"http", "ws"} else "wss"
    host = parsed.netloc or "generativelanguage.googleapis.com"
    segments = [s for s in parsed.path.split("/") if s]
    version = segments[0] if segments and segments[0].startswith("v") else "v1beta"
    return (
        f"{scheme}://{host}/ws/google.ai.generativelanguage.{version}"
        ".GenerativeService.BidiGenerateContent"
    )


async def _websocket_connect(url: str, headers: dict[str, str], timeout_s: float) -> Any:
    from websockets.asyncio.client import connect

    return await connect(
        url,
        additional_headers=headers,
        open_timeout=timeout_s,
        compression=None,
        max_size=8 << 20,
        proxy=None,
    )


def _parts(message: Message) -> list[dict[str, Any]]:
    parts: list[dict[str, Any]] = []
    if message.content:
        parts.append({"text": message.content})
    for image in message.images:
        parts.append(
            {
                "inlineData": {
                    "mimeType": "image/jpeg",
                    "data": base64.b64encode(image).decode("ascii"),
                }
            }
        )
    return parts


class GeminiLiveProvider:
    """Streams one Gemini Live turn and yields text deltas."""

    def __init__(
        self,
        *,
        name: str,
        model: str,
        api_key: str,
        timeout_s: float = 60.0,
        base_url: str = DEFAULT_BASE_URL,
        connect: ConnectFn | None = None,
    ) -> None:
        self.name = name
        self.model = model.removeprefix("models/")
        self._api_key = api_key
        self.timeout_s = timeout_s
        self.base_url = (base_url or DEFAULT_BASE_URL).rstrip("/")
        self._connect = connect

    def url(self) -> str:
        return build_ws_url(self.base_url)

    async def _open(self) -> Any:
        headers = {"x-goog-api-key": self._api_key}
        try:
            if self._connect is not None:
                return await self._connect(self.url(), headers)
            return await _websocket_connect(self.url(), headers, self.timeout_s)
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None

    async def _send(self, ws: Any, payload: dict[str, Any]) -> None:
        try:
            await ws.send(json.dumps(payload))
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None

    async def _recv(self, ws: Any) -> dict[str, Any]:
        try:
            async with asyncio.timeout(self.timeout_s):
                raw = await ws.recv()
        except TimeoutError:
            raise ProviderError(
                f"{self.name}: Gemini Live receive timed out after {self.timeout_s:.0f} s"
            ) from None
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None
        if isinstance(raw, (bytes, bytearray)):
            raw = raw.decode("utf-8", "replace")
        try:
            msg = json.loads(raw)
        except json.JSONDecodeError:
            raise ProviderError(f"{self.name}: Gemini Live sent non-JSON") from None
        if not isinstance(msg, dict):
            raise ProviderError(f"{self.name}: Gemini Live sent a non-object payload")
        return msg

    def _error_message(self, msg: Mapping[str, Any]) -> str:
        error = msg.get("error")
        status: Any = None
        detail: Any = None
        if isinstance(error, Mapping):
            status = error.get("status") or error.get("code") or "unknown"
            detail = error.get("message")
        text = _scrub(str(detail), self._api_key) if detail else ""
        base = f"{self.name}: Gemini Live error {status}"
        return f"{base}: {text}" if text else base

    def _setup(self, instructions: str, max_tokens: int, *, audio: bool = False) -> dict[str, Any]:
        setup: dict[str, Any] = {
            "model": f"models/{self.model}",
            "generationConfig": self._generation_config(max_tokens, audio=audio),
        }
        if audio:
            # Audio-only models stream audio; ask for its transcript so the
            # provider still yields text.
            setup["outputAudioTranscription"] = {}
        if instructions:
            setup["systemInstruction"] = {"parts": [{"text": instructions}]}
        return {"setup": setup}

    @staticmethod
    def _generation_config(max_tokens: int, *, audio: bool) -> dict[str, Any]:
        if audio:
            # No maxOutputTokens: audio tokens are counted per chunk and a
            # text-sized cap (the doctor ping sends 8) starves the turn
            # before the model emits anything.
            return {"responseModalities": ["AUDIO"]}
        generation: dict[str, Any] = {"responseModalities": ["TEXT"]}
        if max_tokens > 0:
            generation["maxOutputTokens"] = max_tokens
        return generation

    @staticmethod
    def _turns(messages: list[Message]) -> list[dict[str, Any]]:
        turns: list[dict[str, Any]] = []
        for message in messages:
            if message.role == "system":
                continue
            parts = _parts(message)
            if not parts:
                continue
            role = "model" if message.role == "assistant" else "user"
            turns.append({"role": role, "parts": parts})
        return turns

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        """One turn: TEXT setup first; an audio-only model gets an AUDIO retry."""
        try:
            async for delta in self._stream_once(messages, max_tokens, audio=False):
                yield delta
        except ProviderError as exc:
            if not _audio_only(str(exc)):
                raise
            async for delta in self._stream_once(messages, max_tokens, audio=True):
                yield delta

    async def _stream_once(
        self, messages: list[Message], max_tokens: int, *, audio: bool
    ) -> AsyncIterator[str]:
        instructions = "\n".join(m.content for m in messages if m.role == "system")
        ws = await self._open()
        try:
            await self._send(ws, self._setup(instructions, max_tokens, audio=audio))
            while True:
                msg = await self._recv(ws)
                if "error" in msg:
                    raise ProviderError(self._error_message(msg))
                if "setupComplete" in msg or "setup_complete" in msg:
                    break

            await self._send(
                ws, {"clientContent": {"turns": self._turns(messages), "turnComplete": True}}
            )

            while True:
                msg = await self._recv(ws)
                if "error" in msg:
                    raise ProviderError(self._error_message(msg))
                content = msg.get("serverContent") or msg.get("server_content")
                if not isinstance(content, Mapping):
                    continue
                if content.get("interrupted"):
                    return
                model_turn = content.get("modelTurn") or content.get("model_turn")
                if isinstance(model_turn, Mapping):
                    for part in model_turn.get("parts", ()):
                        if not isinstance(part, Mapping) or part.get("thought"):
                            continue
                        text = part.get("text")
                        if isinstance(text, str) and text:
                            yield text
                out_tx = content.get("outputTranscription") or content.get("output_transcription")
                if isinstance(out_tx, Mapping):
                    tx_text = out_tx.get("text")
                    if isinstance(tx_text, str) and tx_text:
                        yield tx_text
                turn_complete = bool(content.get("turnComplete") or content.get("turn_complete"))
                interaction = content.get("interactionStatus") or content.get("interaction_status")
                if turn_complete and interaction != "IN_PROGRESS":
                    return
        finally:
            with contextlib.suppress(Exception):
                await ws.close()
