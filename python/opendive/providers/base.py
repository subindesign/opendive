"""Provider contract: a provider streams text deltas and nothing else."""

from __future__ import annotations

from collections.abc import AsyncIterator
from dataclasses import dataclass
from typing import Protocol, runtime_checkable


@dataclass(frozen=True)
class Message:
    role: str  # "system" | "user" | "assistant"
    content: str
    images: tuple[bytes, ...] = ()  # JPEG bytes, attached with the message
    # Pixel size (width, height) of the attached screenshots. Providers that
    # write normalised coordinates (Gemini Computer Use: a 0-999 grid) need
    # it to translate them into the grammar's pixels.
    size: tuple[int, int] | None = None


class ProviderError(RuntimeError):
    """A provider could not answer. Its message never carries an API key."""


class Delta(str):
    """A streamed chunk with its position in the reply.

    `offset` is the chunk's character offset in the reply text, `attempt` the
    stream attempt it belongs to (0 for the first). Providers that know the
    position yield `Delta`; the others keep yielding plain `str`, and the
    stream guard passes those through unchanged (a model may legitimately
    write the same line twice).
    """

    offset: int
    attempt: int

    def __new__(cls, text: str, offset: int = 0, attempt: int = 0) -> Delta:
        delta = super().__new__(cls, text)
        delta.offset = offset
        delta.attempt = attempt
        return delta


@runtime_checkable
class Provider(Protocol):
    """Streams text deltas; never buffers the whole reply."""

    name: str

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        """Yield text deltas as they arrive."""
        ...
