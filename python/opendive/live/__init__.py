"""Live mode (preview): a realtime session loop over a vendor-agnostic model.

`LiveSession` drains `LiveModel.events()` and dispatches each `ToolCall` to
the live tools (`act`, `say`, `find`, `check`, `task`, `draw`, `frame`,
`crop`, `hold`, `resume` — see `LIVE_TOOL_SPECS`). `act` goes through the
Rust grammar and safety gate; dry-run is the default. `draw` only touches the
overlay ink and `frame`/`crop`/`hold`/`resume` control the frame stream;
neither posts OS input.
"""

from .core import (
    InputTranscript,
    Interrupted,
    LiveEvent,
    LiveModel,
    LiveSession,
    TextDelta,
    ToolCall,
    ToolCallCancelled,
    result_payload,
)
from .fake import FakeLiveModel
from .gemini_live_adapter import GeminiLive
from .openai_live import OpenAIRealtimeLive
from .registry import LIVE_INSTRUCTIONS, LiveTransport, get_live_model

__all__ = [
    "LIVE_INSTRUCTIONS",
    "FakeLiveModel",
    "GeminiLive",
    "InputTranscript",
    "Interrupted",
    "LiveEvent",
    "LiveModel",
    "LiveSession",
    "LiveTransport",
    "OpenAIRealtimeLive",
    "TextDelta",
    "ToolCall",
    "ToolCallCancelled",
    "get_live_model",
    "result_payload",
]
