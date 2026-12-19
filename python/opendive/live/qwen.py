"""Qwen Omni realtime live backend (Alibaba Model Studio, `qwen:<model>`).

EXPERIMENTAL and UNTESTED against the live API: no DashScope key was
available when this was written.

The DashScope realtime endpoint follows the OpenAI Realtime event shape
(`session.update`, `input_audio_buffer.append`, `response.*`), with two
documented differences handled here:

- images go in with `input_image_buffer.append` (raw base64 JPEG, at most
  2 per second, only after some audio has been appended), not as
  conversation items;
- auth is `Authorization: Bearer $DASHSCOPE_API_KEY` against
  wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime (Singapore; use
  dashscope.aliyuncs.com for mainland China via `base_url`).

The session payload uses the DashScope names (`modalities`,
`input_audio_format`, `turn_detection`, `input_audio_transcription`) and
function calls arrive on `response.function_call_arguments.done` with
`call_id` and `name` on the event itself; `_recv` normalizes that event to
the OpenAI Realtime shape `OpenAIRealtimeLive.events()` already handles.
Function calling on the realtime Omni models was not confirmed in the docs we
read: if the model never calls tools, use Gemini Live or OpenAI Realtime.
"""

from __future__ import annotations

import base64
from array import array
from typing import Any

from ..providers.base import ProviderError
from ..providers.openai_realtime import DASHSCOPE_BASE, ConnectFn
from .openai_live import LIVE_TOOLS, OpenAIRealtimeLive

DEFAULT_MODEL = "qwen3.8-omni-flash-realtime"
DEFAULT_BASE_URL = DASHSCOPE_BASE
AUDIO_RATE = 16_000  # `input_audio_format: pcm16` on DashScope is 16 kHz


def resample_pcm16(pcm: bytes, src: int, dst: int) -> bytes:
    """Linear resample of mono PCM16LE. Cheap and good enough for speech."""
    if src == dst or not pcm:
        return pcm
    samples = array("h")
    samples.frombytes(pcm[: len(pcm) // 2 * 2])
    count = len(samples)
    if count == 0:
        return b""
    out_count = max(1, int(count * dst / src))
    out = array("h", bytes(2 * out_count))
    ratio = src / dst
    for i in range(out_count):
        position = i * ratio
        j = int(position)
        fraction = position - j
        first = samples[j] if j < count else samples[-1]
        second = samples[j + 1] if j + 1 < count else first
        out[i] = int(first + (second - first) * fraction)
    return out.tobytes()


class QwenLive(OpenAIRealtimeLive):
    """A long-lived DashScope Qwen Omni realtime session implementing `LiveModel`."""

    max_fps = 1.0
    audio_rate = AUDIO_RATE
    prefers_crops = False
    vendor = "qwen"
    function_call_event = "response.function_call_arguments.done"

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
        vad: bool = True,
        input_rate: int = AUDIO_RATE,
    ) -> None:
        if not api_key:
            raise ProviderError("no DashScope API key (set DASHSCOPE_API_KEY)")
        super().__init__(
            name=name,
            model=model or DEFAULT_MODEL,
            api_key=api_key,
            instructions=instructions,
            timeout_s=timeout_s,
            base_url=(base_url or DEFAULT_BASE_URL).rstrip("/"),
            connect=connect,
            vad=vad,
        )
        #: Sample rate of the PCM the caller feeds `send_audio` (DashScope wants 16 kHz).
        self.input_rate = input_rate

    def _session(self) -> dict[str, Any]:
        session: dict[str, Any] = {
            "modalities": ["text"],
            "input_audio_format": "pcm16",
            "turn_detection": {"type": "server_vad"} if self.vad else None,
            "input_audio_transcription": {"model": "gummy-realtime-v1"},
            "tools": [dict(tool) for tool in LIVE_TOOLS],
            "tool_choice": "auto",
        }
        if self.instructions:
            session["instructions"] = self.instructions
        return session

    def _normalize(self, event: dict[str, Any]) -> dict[str, Any]:
        """Map the DashScope-only event names onto the OpenAI Realtime shapes."""
        kind = event.get("type")
        if kind in ("response.output_audio_transcript.delta", "response.audio_transcript.delta"):
            delta = event.get("delta")
            if isinstance(delta, str):
                return {"type": "response.output_text.delta", "delta": delta}
        if kind == "response.function_call_arguments.done":
            call_id = event.get("call_id")
            name = event.get("name")
            if isinstance(call_id, str) and isinstance(name, str):
                return {
                    "type": "response.output_item.done",
                    "item": {
                        "type": "function_call",
                        "call_id": call_id,
                        "name": name,
                        "arguments": event.get("arguments"),
                    },
                }
        return event

    async def _recv(self) -> dict[str, Any]:
        return self._normalize(await super()._recv())

    async def send_image(self, jpeg: bytes) -> None:
        """Add one JPEG through `input_image_buffer.append` (raw base64, at most 2 fps)."""
        if not jpeg:
            return
        await self._send(
            {
                "type": "input_image_buffer.append",
                "image": base64.b64encode(jpeg).decode("ascii"),
            }
        )

    async def send_audio(self, pcm16: bytes) -> None:
        """Append one PCM16 chunk, resampled to the 16 kHz DashScope input format."""
        if not pcm16:
            return
        data = resample_pcm16(pcm16, self.input_rate, AUDIO_RATE)
        await self._send(
            {
                "type": "input_audio_buffer.append",
                "audio": base64.b64encode(data).decode("ascii"),
            }
        )


# Compatibility aliases for the same backend.
QwenOmniLive = QwenLive
QwenOmniBackend = QwenLive
