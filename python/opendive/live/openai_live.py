"""OpenAI Realtime live session adapter (`LiveModel` over one long-lived WebSocket).

Unlike `OpenAIRealtimeProvider` (one explicit user turn per WebSocket), this
adapter keeps a single Realtime session open for the whole live loop:
`open()` sends a `session.update` that declares the live tools (grammar, lookup,
annotation and frame controls) with `tool_choice: auto` and server VAD, then
`events()` streams `response.output_text.delta` text and function calls until
the socket closes. Tool results go back as `function_call_output` items
followed by `response.create`; images, audio and text enter the conversation
through `conversation.item.create` / `input_audio_buffer.append`.

Function calls: the Realtime API finishes a call with
`response.output_item.done` whose `item` is a dict with
`type == "function_call"`, `call_id`, `name` and a JSON-string `arguments`.
Some compatible endpoints put the same fields directly on
`response.function_call_arguments.done`; this adapter accepts that event too
when both `call_id` and `name` are present (OpenAI's own
`response.function_call_arguments.done` only carries `item_id` and
`arguments`, so it is ignored there).
"""

from __future__ import annotations

import base64
import contextlib
import json
from collections.abc import AsyncIterator
from typing import Any
from urllib.parse import urlencode

from websockets.exceptions import ConnectionClosed

from ..providers.base import ProviderError
from ..providers.openai_realtime import (
    OPENAI_REALTIME_BASE,
    ConnectFn,
    _image_part,
    _scrub,
    _websocket_connect,
)
from .core import (
    LIVE_TOOL_SPECS,
    InputTranscript,
    Interrupted,
    LiveEvent,
    TextDelta,
    ToolCall,
    result_payload,
)

#: The shared live tools in the Realtime `type: function` shape.
LIVE_TOOLS: list[dict[str, Any]] = [{"type": "function", **spec} for spec in LIVE_TOOL_SPECS]


class OpenAIRealtimeLive:
    """A long-lived OpenAI Realtime session implementing the `LiveModel` protocol."""

    def __init__(
        self,
        *,
        name: str,
        model: str,
        api_key: str,
        instructions: str = "",
        timeout_s: float = 60.0,
        base_url: str = OPENAI_REALTIME_BASE,
        connect: ConnectFn | None = None,
        vad: bool = True,
    ) -> None:
        self.name = name
        self.model = model
        self._api_key = api_key
        self.instructions = instructions
        self.timeout_s = timeout_s
        self.base_url = base_url.rstrip("/")
        self._connect = connect
        self.vad = vad
        self._ws: Any = None

    def url(self) -> str:
        base = self.base_url
        if base.startswith("https://"):
            base = "wss://" + base[len("https://") :]
        elif base.startswith("http://"):
            base = "ws://" + base[len("http://") :]
        return f"{base}/realtime?{urlencode({'model': self.model})}"

    def _session(self) -> dict[str, Any]:
        session: dict[str, Any] = {
            "type": "realtime",
            "output_modalities": ["text"],
            "tools": list(LIVE_TOOLS),
            "tool_choice": "auto",
            "audio": {
                "input": {
                    "turn_detection": {"type": "server_vad"} if self.vad else None,
                    "format": {"type": "audio/pcm", "rate": 24000},
                }
            },
        }
        if self.instructions:
            session["instructions"] = self.instructions
        return session

    async def open(self) -> None:
        """Connect the WebSocket and declare the session and its live tools."""
        if self._ws is not None:
            return
        headers = {"Authorization": f"Bearer {self._api_key}"}
        try:
            if self._connect is not None:
                ws = await self._connect(self.url(), headers)
            else:
                ws = await _websocket_connect(self.url(), headers, self.timeout_s)
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None
        self._ws = ws
        try:
            await self._send({"type": "session.update", "session": self._session()})
        except ProviderError:
            await self.close()
            raise

    async def _send(self, payload: dict[str, Any]) -> None:
        ws = self._ws
        if ws is None:
            raise ProviderError(f"{self.name}: live session is not open")
        try:
            await ws.send(json.dumps(payload))
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None

    async def _recv(self) -> dict[str, Any]:
        ws = self._ws
        if ws is None:
            raise ProviderError(f"{self.name}: live session is not open")
        try:
            # No timeout: an idle live session sends nothing for minutes.
            raw = await ws.recv()
        except ConnectionClosed:
            raise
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

    def _tool_call(self, item: dict[str, Any]) -> ToolCall | None:
        call_id = item.get("call_id")
        name = item.get("name")
        if not isinstance(call_id, str) or not isinstance(name, str):
            return None
        raw = item.get("arguments")
        arguments: dict[str, Any] = {}
        if isinstance(raw, dict):
            arguments = raw
        elif isinstance(raw, str) and raw:
            try:
                parsed = json.loads(raw)
            except json.JSONDecodeError:
                raise ProviderError(
                    f"{self.name}: realtime function call arguments are not JSON"
                ) from None
            if isinstance(parsed, dict):
                arguments = parsed
        return ToolCall(id=call_id, name=name, arguments=arguments)

    async def events(self) -> AsyncIterator[LiveEvent]:
        """Yield text deltas and tool calls until the socket closes."""
        while True:
            try:
                event = await self._recv()
            except ConnectionClosed:
                return
            kind = event.get("type")
            if kind == "response.output_text.delta":
                delta = event.get("delta")
                if isinstance(delta, str):
                    yield TextDelta(delta)
            elif kind == "response.output_item.done":
                item = event.get("item")
                if isinstance(item, dict) and item.get("type") == "function_call":
                    call = self._tool_call(item)
                    if call is not None:
                        yield call
            elif (
                kind == "response.function_call_arguments.done"
                and "call_id" in event
                and "name" in event
            ):
                call = self._tool_call(event)
                if call is not None:
                    yield call
            elif kind == "conversation.item.input_audio_transcription.completed":
                heard = event.get("transcript")
                if isinstance(heard, str) and heard:
                    yield InputTranscript(heard)
            elif kind == "input_audio_buffer.speech_started":
                yield Interrupted()
            elif kind == "error":
                raise ProviderError(self._error_message(event))

    async def send_tool_result(self, call_id: str, result: str) -> None:
        """Return one tool result and ask the server for the next response."""
        await self._send(
            {
                "type": "conversation.item.create",
                "item": {
                    "type": "function_call_output",
                    "call_id": call_id,
                    "output": json.dumps(result_payload(result), ensure_ascii=False),
                },
            }
        )
        await self._send({"type": "response.create"})

    async def send_image(self, jpeg: bytes) -> None:
        """Add one JPEG screenshot as a user `input_image` item."""
        await self._send(
            {
                "type": "conversation.item.create",
                "item": {
                    "type": "message",
                    "role": "user",
                    "content": [_image_part(jpeg)],
                },
            }
        )

    async def send_audio(self, pcm16: bytes) -> None:
        """Append one PCM16 audio chunk to the input buffer."""
        await self._send(
            {
                "type": "input_audio_buffer.append",
                "audio": base64.b64encode(pcm16).decode("ascii"),
            }
        )

    async def send_text(self, text: str) -> None:
        """Add one user text message and ask for a response."""
        await self._send(
            {
                "type": "conversation.item.create",
                "item": {
                    "type": "message",
                    "role": "user",
                    "content": [{"type": "input_text", "text": text}],
                },
            }
        )
        await self._send({"type": "response.create"})

    async def close(self) -> None:
        """Close the WebSocket, if one is open."""
        ws = self._ws
        self._ws = None
        if ws is not None:
            with contextlib.suppress(Exception):
                await ws.close()
