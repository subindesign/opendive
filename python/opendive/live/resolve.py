"""Vision grounding fallback: when the accessibility table has no match (a
canvas, a game, a remote desktop, a web app with no AX names) ask a model
that can see the screenshot where the described control is.

The answer is parsed as one `X Y` pair in frame pixels and must lie inside
the frame; anything else is "not found" (the caller keeps its own answer).
"""

from __future__ import annotations

import re
from collections.abc import AsyncIterator
from typing import Protocol

from ..providers.base import Message

_POINT = re.compile(r"(-?\d+)\s*[, ]\s*(-?\d+)")


class VisionProvider(Protocol):
    """Anything that streams replies to a prompt (our Provider protocol)."""

    name: str

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]: ...


class ProviderGrounder:
    """Ask the model with the screenshot where a described control is."""

    def __init__(self, provider: VisionProvider, *, max_tokens: int = 32) -> None:
        self.provider = provider
        self.max_tokens = max_tokens

    async def locate(
        self, description: str, jpeg: bytes, frame_size: tuple[int, int]
    ) -> tuple[int, int] | None:
        width, height = frame_size
        if width <= 0 or height <= 0:
            return None
        prompt = (
            f"The screenshot is {width}x{height} pixels. Find the control described as "
            f"{description!r} and reply with its centre as two numbers `X Y` in screenshot "
            "pixels (top-left is 0 0). Reply with the two numbers only, or `none`."
        )
        message = Message("user", prompt, images=(jpeg,), size=(width, height))
        chunks: list[str] = []
        async for delta in self.provider.stream([message], max_tokens=self.max_tokens):
            chunks.append(str(delta))
        return parse_point("".join(chunks), width, height)


def parse_point(text: str, width: int, height: int) -> tuple[int, int] | None:
    """The first `X Y` pair in the reply, when it is inside the frame."""
    match = _POINT.search(text)
    if match is None:
        return None
    x, y = int(match.group(1)), int(match.group(2))
    if 0 <= x < width and 0 <= y < height:
        return (x, y)
    return None
