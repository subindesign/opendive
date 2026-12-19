"""OpenAI Realtime API (`openai-realtime:<model>`) — one explicit turn per WebSocket.

The rest of the brain speaks `Provider.stream(messages) -> text deltas`; this
adapter maps that onto the Realtime WebSocket protocol: `session.update`
(text-only output), one `conversation.item.create` per message (images as
`input_image` parts), `response.create`, then yields
`response.output_text.delta` events until `response.done`.

`qwen:` (Qwen Omni realtime on DashScope) uses the same event shape with a
different session payload, auth env (`DASHSCOPE_API_KEY`) and image event
(`input_image_buffer.append`) — see `QwenOmniProvider` below.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import json
from collections.abc import AsyncIterator, Awaitable, Callable
from typing import Any
from urllib.parse import urlencode

from .base import Message, ProviderError

OPENAI_REALTIME_BASE = "https://api.openai.com/v1"
DASHSCOPE_BASE = "https://dashscope-intl.aliyuncs.com/api-ws/v1"

ConnectFn = Callable[[str, dict[str, str]], Awaitable[Any]]


def _scrub(text: str, secret: str | None) -> str:
    return text.replace(secret, "***") if secret else text


async def _websocket_connect(url: str, headers: dict[str, str], timeout_s: float) -> Any:
    # Lazy import: realtime providers are websocket-heavy; the rest of the
    # providers work without ever loading websockets.
    from websockets.asyncio.client import connect

    return await connect(
        url,
        additional_headers=headers,
        open_timeout=timeout_s,
        compression=None,
        max_size=8 << 20,
        proxy=None,
    )


def _content(message: Message) -> list[dict[str, Any]]:
    kind = "output_text" if message.role == "assistant" else "input_text"
    return [{"type": kind, "text": message.content}]


def _image_part(image: bytes) -> dict[str, Any]:
    return {
        "type": "input_image",
        "image_url": "data:image/jpeg;base64," + base64.b64encode(image).decode("ascii"),
    }


class OpenAIRealtimeProvider:
    """Streams one Realtime API turn and yields `response.output_text.delta` text."""

    def __init__(
        self,
        *,
        name: str,
        model: str,
        api_key: str,
        timeout_s: float = 60.0,
        base_url: str = OPENAI_REALTIME_BASE,
        connect: ConnectFn | None = None,
    ) -> None:
        self.name = name
        self.model = model
        self._api_key = api_key
        self.timeout_s = timeout_s
        self.base_url = base_url.rstrip("/")
        self._connect = connect

    def url(self) -> str:
        base = self.base_url
        if base.startswith("https://"):
            base = "wss://" + base[len("https://") :]
        elif base.startswith("http://"):
            base = "ws://" + base[len("http://") :]
        return f"{base}/realtime?{urlencode({'model': self.model})}"

    async def _open(self) -> Any:
        headers = {"Authorization": f"Bearer {self._api_key}"}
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
                f"{self.name}: realtime receive timed out after {self.timeout_s:.0f} s"
            ) from None
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None
        if isinstance(raw, (bytes, bytearray)):
            raw = raw.decode("utf-8", "replace")
        try:
            event = json.loads(raw)
        except json.JSONDecodeError:
            raise ProviderError(f"{self.name}: realtime sent non-JSON") from None
        if not isinstance(event, dict):
            raise ProviderError(f"{self.name}: realtime sent a non-object payload")
        return event

    def _session(self, instructions: str, max_tokens: int) -> dict[str, Any]:
        session: dict[str, Any] = {
            "type": "realtime",
            "output_modalities": ["text"],
            "max_output_tokens": max_tokens,
            "audio": {
                "input": {
                    "turn_detection": None,
                    "format": {"type": "audio/pcm", "rate": 24000},
                }
            },
        }
        if instructions:
            session["instructions"] = instructions
        return session

    def _image_events(self, image: bytes) -> list[dict[str, Any]]:
        return [
            {
                "type": "conversation.item.create",
                "item": {"type": "message", "role": "user", "content": [_image_part(image)]},
            }
        ]

    def _error_message(self, event: dict[str, Any]) -> str:
        error = event.get("error")
        code: Any = None
        detail: Any = None
        if isinstance(error, dict):
            code = error.get("code")
            detail = error.get("message")
        text = _scrub(str(detail), self._api_key) if detail else ""
        base = f"{self.name}: realtime error {code}"
        return f"{base}: {text}" if text else base

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        instructions = "\n".join(m.content for m in messages if m.role == "system")
        ws = await self._open()
        try:
            await self._send(
                ws,
                {"type": "session.update", "session": self._session(instructions, max_tokens)},
            )
            for message in messages:
                if message.role == "system":
                    continue
                await self._send(
                    ws,
                    {
                        "type": "conversation.item.create",
                        "item": {
                            "type": "message",
                            "role": message.role,
                            "content": _content(message),
                        },
                    },
                )
                for image in message.images:
                    for payload in self._image_events(image):
                        await self._send(ws, payload)
            await self._send(ws, {"type": "response.create"})

            while True:
                event = await self._recv(ws)
                kind = event.get("type")
                if kind == "response.output_text.delta":
                    delta = event.get("delta")
                    if isinstance(delta, str) and delta:
                        yield delta
                elif kind == "error":
                    raise ProviderError(self._error_message(event))
                elif kind == "response.done":
                    response = event.get("response")
                    status = response.get("status") if isinstance(response, dict) else None
                    if status != "completed":
                        raise ProviderError(f"{self.name}: realtime response {status}")
                    return
        finally:
            with contextlib.suppress(Exception):
                await ws.close()


class QwenOmniProvider(OpenAIRealtimeProvider):
    """Qwen Omni realtime on DashScope (Singapore) — experimental.

    The DashScope realtime endpoint follows the OpenAI Realtime event shape
    with two documented differences handled here: the session payload uses
    `modalities` / `input_audio_format` / `turn_detection`, and images go in
    with `input_image_buffer.append` (raw base64 JPEG) rather than as
    conversation items. Function calling was not confirmed in the docs; this
    adapter sends text and images only. Untested against the live API — no
    DashScope key was available when this was written.
    """

    def __init__(
        self,
        *,
        name: str,
        model: str,
        api_key: str,
        timeout_s: float = 60.0,
        base_url: str = DASHSCOPE_BASE,
        connect: ConnectFn | None = None,
    ) -> None:
        super().__init__(
            name=name,
            model=model,
            api_key=api_key,
            timeout_s=timeout_s,
            base_url=base_url,
            connect=connect,
        )

    def _session(self, instructions: str, max_tokens: int) -> dict[str, Any]:
        session: dict[str, Any] = {
            "modalities": ["text"],
            "input_audio_format": "pcm16",
            "turn_detection": None,
            "input_audio_transcription": {"model": "gummy-realtime-v1"},
        }
        if instructions:
            session["instructions"] = instructions
        return session

    def _image_events(self, image: bytes) -> list[dict[str, Any]]:
        return [
            {"type": "input_image_buffer.append", "image": base64.b64encode(image).decode("ascii")}
        ]
