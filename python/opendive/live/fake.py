"""Scripted live model for offline tests."""

from __future__ import annotations

from collections.abc import AsyncIterator, Iterable

from .core import LiveEvent


class FakeLiveModel:
    """Yields the given events in order and records every tool result sent.

    `results` is a list of `(call_id, result)` tuples in the order
    `send_tool_result` was called, so tests can assert what went back.
    """

    def __init__(self, events: Iterable[LiveEvent], *, name: str = "fake:live") -> None:
        self.name = name
        self._events = list(events)
        self.results: list[tuple[str, str]] = []

    async def events(self) -> AsyncIterator[LiveEvent]:
        for event in self._events:
            yield event

    async def send_tool_result(self, call_id: str, result: str) -> None:
        self.results.append((call_id, result))
