"""Gemini Live Interactions backend (`gemini-interactions:<model>`).

`gemini-live-duplex-1` listens while it talks: it takes the user's voice and
the screen at the same time as it speaks, yields when the user talks over it,
and calls tools from a background reasoning model while the voice keeps going.
It runs only on the Live Interactions API, not on BidiGenerateContent:

    wss://generativelanguage.googleapis.com/v1beta/interactions/live
    -> interaction.create {model, store: false, system_instruction, tools, generation_config}
    <- interaction.created {interaction_id}
    -> input.audio.append {data}            16 kHz PCM16, without a break
    -> input.video.append {data, mime_type} JPEG, at most 1 fps
    <- output.audio.append {data}           24 kHz PCM16 (dropped: text transcript only)
    <- output.transcript.start/delta/stop   {source: user|model, text}
    <- function_call {call_id, name, arguments}
    -> function_result {call_id, name, result, is_error}
    <- interaction.requires_reconnection    -> reconnect with interaction.connect {id}

Facts from the model's docs that shape this file:
- The audio stream must never stop: silence is sent as zero PCM (every 100 ms
  here) whenever the mic sends nothing, or inference stalls and the session
  ends after 60 s idle.
- There is no `interrupted` event and no tool-call cancellation. The user's
  transcript starting is the barge-in: it is yielded as `Interrupted` so the
  session stops answering tool calls from the interrupted turn.
- No mid-session text turns: `send_text` cannot reach the model on duplex
  models; `gemini-live-1` uses the same protocol and does accept text turns
  and emit `output.interrupted`.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import json
import time
from collections.abc import AsyncIterator, Awaitable, Callable, Mapping, Sequence
from io import BytesIO
from typing import Any

from websockets.exceptions import ConnectionClosed

from ..providers.base import ProviderError
from ..providers.gemini_live import _scrub, _websocket_connect
from .core import (
    LIVE_TOOL_SPECS,
    InputTranscript,
    Interrupted,
    LiveEvent,
    TextDelta,
    ToolCall,
    result_payload,
)

ConnectFn = Callable[[str, dict[str, str]], Awaitable[Any]]

DEFAULT_MODEL = "gemini-live-duplex-1"
DEFAULT_BASE_URL = "https://generativelanguage.googleapis.com/v1beta"
IN_RATE = 16_000
OUT_RATE = 24_000
KEEPALIVE_S = 0.1  # zero PCM every 100 ms while the mic sends nothing
MAX_EDGE = 1280  # screen frames: at most 1280 px on the longest edge
TEXT_TURN_MODELS = ("gemini-live-1",)  # duplex models take no text turns

#: The shared live tools in the Interactions `type: function` shape.
LIVE_TOOLS: list[dict[str, Any]] = [{"type": "function", **spec} for spec in LIVE_TOOL_SPECS]


def ws_url(base_url: str = DEFAULT_BASE_URL) -> str:
    """The Live Interactions WebSocket URL for a Gemini REST/WebSocket base URL."""
    base = (base_url or DEFAULT_BASE_URL).rstrip("/")
    if base.startswith(("ws://", "wss://")) and base.endswith("/interactions/live"):
        return base
    scheme, rest = base.split("://", 1) if "://" in base else ("https", base)
    host, _, path = rest.partition("/")
    version = next((part for part in path.split("/") if part.startswith("v")), "v1beta")
    return f"{'ws' if scheme in ('http', 'ws') else 'wss'}://{host}/{version}/interactions/live"


def create_event(
    model: str,
    system: str,
    tools: Sequence[Mapping[str, Any]] = (),
    *,
    thinking: str | None = None,
    voice: str | None = None,
) -> dict[str, Any]:
    """The `interaction.create` event: an unstored session declaring the live tools."""
    generation: dict[str, Any] = {"audio_config": {"input_stream": f"audio/pcm;rate={IN_RATE}"}}
    if thinking:
        generation["thinking_level"] = thinking
    if voice:
        generation["speech_config"] = [{"voice": voice}]
    event: dict[str, Any] = {
        "event_type": "interaction.create",
        "model": model.removeprefix("models/"),
        "store": False,  # required: nothing is kept after the session
        "generation_config": generation,
    }
    if system:
        event["system_instruction"] = system
    if tools:
        event["tools"] = [dict(tool) for tool in tools]
    return event


def _jpeg_size(data: bytes) -> tuple[int, int] | None:
    """(width, height) from a JPEG's SOF marker, or None when it is not a JPEG."""
    i, n = 2, len(data)
    while i + 9 < n:
        if data[i] != 0xFF:
            i += 1
            continue
        marker = data[i + 1]
        if marker in (0xD8, 0xD9, 0xFF) or 0xD0 <= marker <= 0xD7:
            i += 2
            continue
        length = int.from_bytes(data[i + 2 : i + 4], "big")
        if marker in (
            0xC0,
            0xC1,
            0xC2,
            0xC3,
            0xC5,
            0xC6,
            0xC7,
            0xC9,
            0xCA,
            0xCB,
            0xCD,
            0xCE,
            0xCF,
        ):
            if i + 9 >= n:
                return None
            height = int.from_bytes(data[i + 5 : i + 7], "big")
            width = int.from_bytes(data[i + 7 : i + 9], "big")
            return (width, height) if width and height else None
        if length < 2:
            return None
        i += 2 + length
    return None


def fit_jpeg(jpeg: bytes, max_edge: int = MAX_EDGE) -> bytes:
    """The frame's JPEG, scaled down when its longest edge passes `max_edge`.

    Frames that already fit are returned untouched; bytes that do not parse
    as a JPEG are passed through unchanged rather than failing the session.
    """
    size = _jpeg_size(jpeg)
    if size is None:
        return jpeg
    width, height = size
    if max(width, height) <= max_edge:
        return jpeg
    from PIL import Image

    try:
        with Image.open(BytesIO(jpeg)) as image:
            scaled = image.convert("RGB")
            scaled.thumbnail((max_edge, max_edge))
            buffer = BytesIO()
            scaled.save(buffer, "JPEG", quality=80)
    except (OSError, ValueError):
        return jpeg
    return buffer.getvalue()


def _arguments(raw: Any) -> dict[str, Any]:
    """Function-call arguments: an object, or a JSON string some models send."""
    if isinstance(raw, Mapping):
        return {str(key): value for key, value in raw.items()}
    if isinstance(raw, str) and raw:
        try:
            parsed: Any = json.loads(raw)
        except json.JSONDecodeError:
            return {"_raw": raw}
        if isinstance(parsed, Mapping):
            return {str(key): value for key, value in parsed.items()}
        return {"_raw": raw}
    return {}


class GeminiInteractionsLive:
    """A full-duplex Gemini Live Interactions session implementing `LiveModel`."""

    max_fps = 1.0
    audio_rate = IN_RATE
    prefers_crops = False  # frames are a video stream: keep them whole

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
        thinking: str | None = "low",
        voice: str | None = None,
        keepalive_s: float = KEEPALIVE_S,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        if not api_key:
            raise ProviderError("no Gemini API key (set GEMINI_API_KEY)")
        self.name = name
        self.model = (model or DEFAULT_MODEL).removeprefix("models/")
        self._api_key = api_key
        self.instructions = instructions
        self.timeout_s = timeout_s
        self.base_url = (base_url or DEFAULT_BASE_URL).rstrip("/")
        self._connect = connect
        self.thinking = thinking
        self.voice = voice
        self.keepalive_s = keepalive_s
        self._clock = clock
        self._ws: Any = None
        self._lock = asyncio.Lock()
        self._keepalive_task: asyncio.Task[None] | None = None
        self._last_audio = -1e9
        self._closed = False
        self._pending: list[dict[str, Any]] = []
        self._call_names: dict[str, str] = {}
        self.interaction_id: str | None = None
        self.reconnects = 0
        self.frames_sent = 0
        self.dropped_text = 0

    @property
    def text_turns(self) -> bool:
        """Duplex models take no text turns; `gemini-live-1` on this protocol does."""
        return self.model.startswith(TEXT_TURN_MODELS)

    @property
    def full_duplex(self) -> bool:
        return not self.text_turns

    def url(self) -> str:
        return ws_url(self.base_url)

    async def open(self) -> None:
        """Connect, send `interaction.create`, and wait for `interaction.created`."""
        if self._ws is not None:
            return
        self._closed = False
        self._pending.clear()
        self._call_names.clear()
        await self._open_socket()
        try:
            await self._send(self._create())
            await self._await_created()
        except BaseException:
            await self.close()
            raise
        self._keepalive_task = asyncio.create_task(self._keep_alive())

    async def events(self) -> AsyncIterator[LiveEvent]:
        """Yield transcript, tool-call and interruption events until the interaction ends."""
        sources: dict[str, str] = {}
        while True:
            if self._pending:
                batch, self._pending = self._pending, []
            else:
                if self._ws is None:
                    return
                try:
                    raw = await self._recv_raw()
                except ConnectionClosed:
                    if not self._closed and await self._reconnect():
                        continue
                    return
                batch = self._decode(raw)
            for event in batch:
                kind = event.get("event_type")
                if kind == "error":
                    raise ProviderError(
                        f"{self.name}: Gemini Live error: {self._error_text(event)}"
                    )
                if kind in (
                    "interaction.completed",
                    "interaction.cancelled",
                    "interaction.canceled",
                ):
                    return
                for out in self._map(event, sources):
                    yield out

    async def send_tool_result(self, call_id: str, result: str) -> None:
        """Send one `function_result`, named from the call we saw earlier."""
        payload = result_payload(result)
        event: dict[str, Any] = {
            "event_type": "function_result",
            "call_id": call_id,
            "name": self._call_names.get(call_id, ""),
            "result": payload,
        }
        if payload.get("ok") is False:
            event["is_error"] = True
        await self._send(event)

    async def send_image(self, jpeg: bytes) -> None:
        """Append one JPEG screen frame to the session's video stream."""
        if not jpeg:
            return
        frame = fit_jpeg(jpeg)
        await self._send(
            {
                "event_type": "input.video.append",
                "mime_type": "image/jpeg",
                "stream_id": "screen",
                "data": base64.b64encode(frame).decode("ascii"),
            }
        )
        self.frames_sent += 1

    async def send_audio(self, pcm16: bytes) -> None:
        """Append one 16 kHz PCM16 mono chunk; the duplex audio stream never stops."""
        if not pcm16:
            return
        self._last_audio = self._clock()
        await self._send(
            {
                "event_type": "input.audio.append",
                "data": base64.b64encode(pcm16).decode("ascii"),
            }
        )

    async def send_text(self, text: str) -> None:
        """Send a text turn when the model takes one; duplex models drop it."""
        if not text:
            return
        if not self.text_turns:
            # The duplex model takes no mid-session text turns.
            self.dropped_text += 1
            return
        await self._send({"event_type": "input", "content": [{"type": "text", "text": text}]})

    async def close(self) -> None:
        """Send `interaction.complete`, stop the keepalive, and close the socket."""
        self._closed = True
        task, self._keepalive_task = self._keepalive_task, None
        if task is not None:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        ws, self._ws = self._ws, None
        if ws is None:
            return
        with contextlib.suppress(Exception):
            async with asyncio.timeout(2):
                await ws.send(json.dumps({"event_type": "interaction.complete"}))
        with contextlib.suppress(Exception):
            await ws.close()

    def _create(self) -> dict[str, Any]:
        return create_event(
            self.model,
            self.instructions,
            LIVE_TOOLS,
            thinking=self.thinking,
            voice=self.voice,
        )

    async def _open_socket(self) -> None:
        headers = {"x-goog-api-key": self._api_key}
        try:
            if self._connect is not None:
                ws = await self._connect(self.url(), headers)
            else:
                ws = await _websocket_connect(self.url(), headers, self.timeout_s)
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None
        self._ws = ws

    async def _await_created(self) -> None:
        try:
            async with asyncio.timeout(self.timeout_s):
                while True:
                    raw = await self._recv_raw()
                    for event in self._decode(raw):
                        kind = event.get("event_type")
                        if kind == "error":
                            raise ProviderError(
                                f"{self.name}: Gemini Live setup error: {self._error_text(event)}"
                            )
                        if kind in ("interaction.created", "interaction.connected"):
                            raw_id = event.get("interaction_id")
                            if isinstance(raw_id, str) and raw_id:
                                self.interaction_id = raw_id
                            return
                        self._pending.append(event)  # early output, delivered by events()
        except TimeoutError:
            raise ProviderError(
                f"{self.name}: Gemini Live setup timed out after {self.timeout_s:.0f} s"
            ) from None
        except ConnectionClosed:
            raise ProviderError(
                f"{self.name}: Gemini Live closed before the interaction was created"
            ) from None

    async def _reconnect(self) -> bool:
        """Server drained the stream leg: attach again to the same interaction."""
        if not self.interaction_id or self._closed:
            return False
        old = self._ws
        self._ws = None
        if old is not None:
            with contextlib.suppress(Exception):
                await old.close()
        try:
            await self._open_socket()
            await self._send({"event_type": "interaction.connect", "id": self.interaction_id})
            await self._await_created()
        except Exception:
            failed, self._ws = self._ws, None
            if failed is not None:
                with contextlib.suppress(Exception):
                    await failed.close()
            return False
        self.reconnects += 1
        return True

    async def _keep_alive(self) -> None:
        silence = base64.b64encode(bytes(int(IN_RATE * self.keepalive_s) * 2)).decode("ascii")
        while not self._closed:
            await asyncio.sleep(self.keepalive_s)
            if self._closed:
                return
            if self._clock() - self._last_audio >= self.keepalive_s and self._ws is not None:
                with contextlib.suppress(Exception):
                    await self._send({"event_type": "input.audio.append", "data": silence})

    async def _send(self, payload: dict[str, Any]) -> None:
        ws = self._ws
        if ws is None:
            raise ProviderError(f"{self.name}: Gemini Live is not connected")
        try:
            async with self._lock:
                await ws.send(json.dumps(payload, separators=(",", ":")))
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None

    async def _recv_raw(self) -> Any:
        ws = self._ws
        if ws is None:
            raise ProviderError(f"{self.name}: Gemini Live is not connected")
        try:
            return await ws.recv()
        except ConnectionClosed:
            raise
        except Exception as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None

    def _decode(self, raw: Any) -> list[dict[str, Any]]:
        if isinstance(raw, (bytes, bytearray)):
            raw = raw.decode("utf-8", "replace")
        if not isinstance(raw, str):
            raise ProviderError(f"{self.name}: Gemini Live sent a non-text frame")
        try:
            data: Any = json.loads(raw)
        except json.JSONDecodeError:
            raise ProviderError(f"{self.name}: Gemini Live sent non-JSON") from None
        if not isinstance(data, Mapping):
            raise ProviderError(f"{self.name}: Gemini Live sent a non-object payload")
        events = data.get("events")
        if isinstance(events, list):
            return [
                {str(key): value for key, value in item.items()}
                for item in events
                if isinstance(item, Mapping)
            ]
        return [{str(key): value for key, value in data.items()}]

    def _error_text(self, event: Mapping[str, Any]) -> str:
        error = event.get("error")
        code = ""
        message = ""
        if isinstance(error, Mapping):
            raw_code = error.get("code") or error.get("status")
            raw_message = error.get("message")
            code = str(raw_code) if raw_code is not None else ""
            message = str(raw_message) if raw_message is not None else ""
        elif error is not None:
            message = str(error)
        text = f"{code}: {message}" if code and message else (message or code)
        return _scrub(text.strip(": ") or "error", self._api_key)[:300]

    def _map(self, event: Mapping[str, Any], sources: dict[str, str]) -> list[LiveEvent]:
        kind = event.get("event_type", "")
        if kind == "function_call":
            return [self._tool_call(event)]
        if kind == "step.start":
            step = event.get("step")
            if isinstance(step, Mapping) and step.get("type") == "function_call":
                return [self._tool_call(step)]
            return []
        if kind == "output.transcript.start":
            transcript_id = str(event.get("transcript_id") or "")
            source = event.get("source")
            sources[transcript_id] = source if isinstance(source, str) else ""
            # The user's transcript starting is the barge-in on this protocol.
            return [Interrupted()] if source == "user" else []
        if kind == "output.transcript.delta":
            if event.get("transcription_type") == "interim":
                return []
            transcript_id = str(event.get("transcript_id") or "")
            source = event.get("source")
            if not isinstance(source, str) or not source:
                source = sources.get(transcript_id, "")
            text = event.get("text")
            if not isinstance(text, str) or not text:
                return []
            if source == "user":
                return [InputTranscript(text)]
            return [TextDelta(text)]
        if kind == "output.transcript.stop":
            transcript_id = str(event.get("transcript_id") or "")
            sources.pop(transcript_id, None)
            return []
        if kind == "output.interrupted":  # gemini-live-1 on this protocol
            return [Interrupted()]
        return []

    def _tool_call(self, event: Mapping[str, Any]) -> ToolCall:
        call_id = str(event.get("call_id") or event.get("id") or "")
        raw_name = event.get("name")
        name = raw_name if isinstance(raw_name, str) else ""
        if call_id:
            self._call_names[call_id] = name
        return ToolCall(id=call_id, name=name, arguments=_arguments(event.get("arguments")))


# Compatibility alias for the same backend.
GeminiInteractionsBackend = GeminiInteractionsLive
