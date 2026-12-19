"""V2.6: latency measurements behind `opendive bench`.

Capture needs Screen Recording permission and provider timing needs a provider
that can answer (a key and the network for a real vendor; `fake:` works
offline). Grammar and loop timing are always offline: they exercise the Rust
core and a scripted dry-run turn.
"""

from __future__ import annotations

import time
from collections.abc import Sequence
from dataclasses import dataclass

from . import _core
from .brain.loop import run_task
from .brain.report import TextReporter
from .capture import Capturer, Frame, ScreenCapturer, screen_recording_trusted
from .providers.base import Message, Provider
from .providers.fake import FakeProvider

PING_PROMPT = "Reply with the single word: pong"
LOOP_TASK = "click the left button"
LOOP_REPLY = 'click 40 60\ndone "bench loop"\n'
DEFAULT_FRAME = (1280, 800)


class BenchError(RuntimeError):
    """A measurement could not be taken."""


@dataclass(frozen=True)
class Stats:
    """Mean / min / max of n samples in milliseconds."""

    mean_ms: float
    min_ms: float
    max_ms: float
    n: int

    @classmethod
    def of(cls, samples: Sequence[float]) -> Stats:
        if not samples:
            raise BenchError("no samples")
        return cls(
            mean_ms=sum(samples) / len(samples),
            min_ms=min(samples),
            max_ms=max(samples),
            n=len(samples),
        )


def format_stats(label: str, stats: Stats, note: str = "") -> str:
    """One bench row; sub-millisecond timings are printed in microseconds."""
    scale, unit = (1000.0, "µs") if stats.mean_ms < 1.0 else (1.0, "ms")
    row = (
        f"{label:<10}mean {stats.mean_ms * scale:.1f} {unit}"
        f"  min {stats.min_ms * scale:.1f}  max {stats.max_ms * scale:.1f}  n={stats.n}"
    )
    return f"{row}  {note}" if note else row


@dataclass(frozen=True)
class Capture:
    stats: Stats
    width: int
    height: int
    jpeg_bytes: int


@dataclass(frozen=True)
class Grammar:
    phrase_us: float
    parse_us: float
    gate_us: float | None
    loops: int


@dataclass(frozen=True)
class ProviderTiming:
    ttft: Stats
    total: Stats
    spec: str

    @property
    def n(self) -> int:
        return self.total.n


def format_provider(timing: ProviderTiming) -> str:
    """One provider bench row: time to first delta and total wall time."""
    scale, unit = (1000.0, "µs") if timing.total.mean_ms < 1.0 else (1.0, "ms")
    return (
        f"provider  ttft mean {timing.ttft.mean_ms * scale:.1f} {unit}"
        f"  min {timing.ttft.min_ms * scale:.1f}  max {timing.ttft.max_ms * scale:.1f}"
        f"  total mean {timing.total.mean_ms * scale:.1f} {unit}"
        f"  min {timing.total.min_ms * scale:.1f}  max {timing.total.max_ms * scale:.1f}"
        f"  n={timing.n}  {timing.spec}"
    )


def measure_capture(n: int, capturer: Capturer | None = None) -> Capture:
    """Time `n` screen grabs (downscale + JPEG included)."""
    own = capturer is None
    if capturer is None:
        if not screen_recording_trusted():
            raise BenchError("no Screen Recording permission")
        capturer = ScreenCapturer()
    samples: list[float] = []
    frame: Frame | None = None
    try:
        for _ in range(max(1, n)):
            started = time.perf_counter()
            frame = capturer.grab()
            samples.append((time.perf_counter() - started) * 1000.0)
    finally:
        if own:
            capturer.close()
    if frame is None:
        raise BenchError("no frame captured")
    return Capture(
        stats=Stats.of(samples),
        width=frame.width,
        height=frame.height,
        jpeg_bytes=len(frame.jpeg),
    )


def measure_grammar(n: int, width: int, height: int) -> Grammar:
    """Time the Rust grammar (`parse_phrase`, `parse_line`) and the safety gate."""
    loops = max(1, n) * 200
    started = time.perf_counter()
    for _ in range(loops):
        _core.parse_phrase("scroll down", width=width, height=height)
    phrase_us = (time.perf_counter() - started) * 1e6 / loops

    started = time.perf_counter()
    line = None
    for _ in range(loops):
        line = _core.parse_line("click 40 60", width=width, height=height)
    parse_us = (time.perf_counter() - started) * 1e6 / loops

    gate_us: float | None = None
    command = line.command if line is not None else None
    if command is not None:
        started = time.perf_counter()
        for _ in range(loops):
            _core.gate_check(command, risk_score=0.2)
        gate_us = (time.perf_counter() - started) * 1e6 / loops
    return Grammar(phrase_us=phrase_us, parse_us=parse_us, gate_us=gate_us, loops=loops)


async def measure_loop(n: int) -> Stats:
    """Time a full dry-run loop turn (parse + dispatch + report, fake model, no capture)."""
    reporter = TextReporter(lambda _text: None)
    samples: list[float] = []
    for _ in range(max(1, n)):
        provider = FakeProvider("fake:bench", [LOOP_REPLY])
        started = time.perf_counter()
        result = await run_task(LOOP_TASK, provider=provider, max_turns=2, reporter=reporter)
        samples.append((time.perf_counter() - started) * 1000.0)
        if result.stop != "done":
            raise BenchError(f"loop bench run stopped early: {result.stop}")
    return Stats.of(samples)


async def measure_provider(
    provider: Provider,
    n: int,
    *,
    prompt: str = PING_PROMPT,
    max_tokens: int = 8,
) -> ProviderTiming:
    """Time `n` tiny requests: time to the first delta and the total wall time."""
    ttft: list[float] = []
    total: list[float] = []
    for _ in range(max(1, n)):
        started = time.perf_counter()
        first: float | None = None
        async for delta in provider.stream([Message("user", prompt)], max_tokens=max_tokens):
            if delta and first is None:
                first = time.perf_counter()
        elapsed = time.perf_counter() - started
        if first is None:
            raise BenchError(f"{provider.name} returned no text")
        ttft.append((first - started) * 1000.0)
        total.append(elapsed * 1000.0)
    return ProviderTiming(ttft=Stats.of(ttft), total=Stats.of(total), spec=provider.name)
