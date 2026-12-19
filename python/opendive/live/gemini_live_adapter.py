"""Gemini Live session adapter for live mode (`gemini-live:<model>`).

Wires the vendor-agnostic `LiveModel` protocol onto Gemini's
`BidiGenerateContent` WebSocket: an audio-output setup that declares the live
tools, continuous `realtimeInput` image/audio frames, and tool results sent
back as `toolResponse.functionResponses`.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import json
from collections.abc import AsyncIterator, Awaitable, Callable, Mapping
from typing import Any

from websockets.exceptions import ConnectionClosed

from ..providers.base import ProviderError
from ..providers.gemini_live import (
    DEFAULT_BASE_URL,
    DEFAULT_MODEL,
    _websocket_connect,
    build_ws_url,
)
from .core import (
    LIVE_TOOL_SPECS,
    InputTranscript,
    Interrupted,
    LiveEvent,
    TextDelta,
    ToolCall,
    ToolCallCancelled,
    result_payload,
)

ConnectFn = Callable[[str, dict[str, str]], Awaitable[Any]]


def _gemini_schema(schema: Any) -> Any:
    """The same schema with Gemini's upper-case type names (OBJECT, STRING, ...)."""
    if isinstance(schema, Mapping):
        out: dict[str, Any] = {}
        for key, value in schema.items():
            if key == "type" and isinstance(value, str):
                out[key] = value.upper()
            elif key == "properties" and isinstance(value, Mapping):
                out[key] = {name: _gemini_schema(item) for name, item in value.items()}
            elif key == "items":
                out[key] = _gemini_schema(value)
            else:
                out[key] = value
        return out
    if isinstance(schema, list):
        return [_gemini_schema(item) for item in schema]
    return schema


def _gemini_declarations() -> list[dict[str, Any]]:
    """The shared live tools in BidiGenerateContent's declaration shape."""
    declarations: list[dict[str, Any]] = []
    for spec in LIVE_TOOL_SPECS:
        decl: dict[str, Any] = {
            "name": spec["name"],
            "description": spec["description"],
        }
        params = _gemini_schema(spec["parameters"])
        # Gemini's Schema proto rejects OBJECT with empty `properties: {}`
        # (e.g. `resume`) by closing the WebSocket (1007) before setupComplete.
        if isinstance(params, Mapping) and (
            params.get("type") != "OBJECT" or params.get("properties")
        ):
            decl["parameters"] = params
        declarations.append(decl)
    return declarations


_FUNCTION_DECLARATIONS: list[dict[str, Any]] = _gemini_declarations()


def _scrub(text: str, secret: str | None) -> str:
    return text.replace(secret, "***") if secret else text


class GeminiLive:
    """A live Gemini session: streams events and sends frames back."""

    def __init__(
        self,
        *,
        name: str,
        model: str,
        api_key: str,
        instructions: str = "",
        timeout_s: float = 60.0,
        base_url: str = DEFAULT_BASE_URL,
        connect: ConnectFn | None = None,
    ) -> None:
        self.name = name
        self.model = (model or DEFAULT_MODEL).removeprefix("models/")
        self._api_key = api_key
        self.instructions = instructions
        self.timeout_s = timeout_s
        self.base_url = (base_url or DEFAULT_BASE_URL).rstrip("/")
        self._connect = connect
        self._ws: Any = None
        self._call_names: dict[str, str] = {}

    def url(self) -> str:
        return build_ws_url(self.base_url)

    async def open(self) -> None:
        """Connect, send the setup payload, and wait for `setupComplete`."""
        headers = {"x-goog-api-key": self._api_key}
        try:
            if self._connect is not None:
                ws = await self._connect(self.url(), headers)
            else:
                ws = await _websocket_connect(self.url(), headers, self.timeout_s)
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None
        self._ws = ws
        try:
            await self._send(self._setup())
            while True:
                msg = await self._recv(ws, self.timeout_s)
                if "error" in msg:
                    raise ProviderError(self._error_message(msg))
                if "setupComplete" in msg or "setup_complete" in msg:
                    return
        except ConnectionClosed as exc:
            await self._discard()
            rcvd = getattr(exc, "rcvd", None)
            code = getattr(rcvd, "code", None)
            reason = getattr(rcvd, "reason", "") or ""
            if code is not None and reason:
                detail = f" (code {code}: {_scrub(reason, self._api_key)})"
            elif code is not None:
                detail = f" (code {code})"
            else:
                detail = ""
            raise ProviderError(
                f"{self.name}: Gemini Live closed before setup complete{detail}"
            ) from None
        except ProviderError:
            await self._discard()
            raise

    async def events(self) -> AsyncIterator[LiveEvent]:
        """Yield text deltas and tool calls until the socket closes."""
        ws = self._ws
        if ws is None:
            return
        while True:
            try:
                msg = await self._recv(ws)
            except ConnectionClosed:
                return
            if "error" in msg:
                raise ProviderError(self._error_message(msg))
            content = msg.get("serverContent") or msg.get("server_content")
            if isinstance(content, Mapping):
                model_turn = content.get("modelTurn") or content.get("model_turn")
                if isinstance(model_turn, Mapping):
                    for part in model_turn.get("parts", ()):
                        if not isinstance(part, Mapping) or part.get("thought"):
                            continue
                        text = part.get("text")
                        if isinstance(text, str) and text:
                            yield TextDelta(text)
                out_tx = content.get("outputTranscription") or content.get("output_transcription")
                if isinstance(out_tx, Mapping):
                    tx_text = out_tx.get("text")
                    if isinstance(tx_text, str) and tx_text:
                        yield TextDelta(tx_text)
                in_tx = content.get("inputTranscription") or content.get("input_transcription")
                if isinstance(in_tx, Mapping):
                    heard = in_tx.get("text")
                    if isinstance(heard, str) and heard:
                        yield InputTranscript(heard)
                if content.get("interrupted"):
                    yield Interrupted()
            tool_call = msg.get("toolCall") or msg.get("tool_call")
            if isinstance(tool_call, Mapping):
                for call in self._function_calls(tool_call):
                    yield call
            cancellation = msg.get("toolCallCancellation") or msg.get("tool_call_cancellation")
            if isinstance(cancellation, Mapping):
                raw_ids = cancellation.get("ids") or cancellation.get("id")
                if isinstance(raw_ids, str):
                    raw_ids = [raw_ids]
                if isinstance(raw_ids, (list, tuple)) and raw_ids:
                    yield ToolCallCancelled(tuple(str(item) for item in raw_ids))

    async def send_tool_result(self, call_id: str, result: str) -> None:
        """Send one tool result back, named from the remembered call."""
        await self._send(
            {
                "toolResponse": {
                    "functionResponses": [
                        {
                            "id": call_id,
                            "name": self._call_names.get(call_id, ""),
                            "response": result_payload(result),
                        }
                    ]
                }
            }
        )

    async def send_image(self, jpeg: bytes) -> None:
        # Gemini Live v1beta takes frames in `realtimeInput.video` (the older
        # `mediaChunks` list is ignored by the server).
        await self._media("video", "image/jpeg", jpeg)

    async def send_audio(self, pcm16: bytes) -> None:
        # `realtimeInput.audio` — with `mediaChunks` the server accepts the
        # bytes but never runs its voice-activity detection, so it never
        # answers a spoken turn.
        await self._media("audio", "audio/pcm;rate=16000", pcm16)

    async def send_text(self, text: str) -> None:
        await self._send(
            {
                "clientContent": {
                    "turns": [{"role": "user", "parts": [{"text": text}]}],
                    "turnComplete": True,
                }
            }
        )

    async def close(self) -> None:
        """Close the socket; safe to call more than once."""
        await self._discard()

    def _setup(self) -> dict[str, Any]:
        # Request
        # the user's transcript, 300 ms endpointing with barge-in, low media
        # resolution (a 1 fps video), context compression, resumptions.
        setup: dict[str, Any] = {
            "model": f"models/{self.model}",
            "generationConfig": {
                "responseModalities": ["AUDIO"],
                "mediaResolution": "MEDIA_RESOLUTION_LOW",
            },
            "inputAudioTranscription": {},
            "outputAudioTranscription": {},
            "realtimeInputConfig": {
                "activityHandling": "START_OF_ACTIVITY_INTERRUPTS",
                "automaticActivityDetection": {"silenceDurationMs": 300},
            },
            "contextWindowCompression": {"slidingWindow": {}},
            "sessionResumption": {},
            "tools": [{"functionDeclarations": _FUNCTION_DECLARATIONS}],
        }
        if self.instructions:
            setup["systemInstruction"] = {"parts": [{"text": self.instructions}]}
        return {"setup": setup}

    def _function_calls(self, tool_call: Mapping[str, Any]) -> list[ToolCall]:
        calls: list[ToolCall] = []
        raw_calls = tool_call.get("functionCalls") or tool_call.get("function_calls")
        if not isinstance(raw_calls, list):
            return calls
        for raw in raw_calls:
            if not isinstance(raw, Mapping):
                continue
            raw_id = raw.get("id")
            raw_name = raw.get("name")
            call_id = raw_id if isinstance(raw_id, str) else ""
            name = raw_name if isinstance(raw_name, str) else ""
            args = raw.get("args")
            arguments: dict[str, Any] = dict(args) if isinstance(args, Mapping) else {}
            self._call_names[call_id] = name
            calls.append(ToolCall(id=call_id, name=name, arguments=arguments))
        return calls

    async def _media(self, field: str, mime_type: str, data: bytes) -> None:
        await self._send(
            {
                "realtimeInput": {
                    field: {
                        "mimeType": mime_type,
                        "data": base64.b64encode(data).decode("ascii"),
                    }
                }
            }
        )

    async def _send(self, payload: dict[str, Any]) -> None:
        ws = self._ws
        if ws is None:
            raise ProviderError(f"{self.name}: Gemini Live is not connected")
        try:
            await ws.send(json.dumps(payload))
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None

    async def _recv(self, ws: Any, timeout_s: float | None = None) -> dict[str, Any]:
        """Read one server message. `timeout_s` is None in `events()`: a live
        session is silent between turns, and a quiet socket is not an error."""
        try:
            if timeout_s is None:
                raw = await ws.recv()
            else:
                async with asyncio.timeout(timeout_s):
                    raw = await ws.recv()
        except TimeoutError:
            raise ProviderError(
                f"{self.name}: Gemini Live receive timed out after {timeout_s or 0:.0f} s"
            ) from None
        except ConnectionClosed:
            raise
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

    async def _discard(self) -> None:
        ws = self._ws
        self._ws = None
        if ws is not None:
            with contextlib.suppress(Exception):
                await ws.close()
