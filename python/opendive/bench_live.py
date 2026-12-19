"""`opendive bench-live`: live mode over scripted spoken and visual requests.

Each run opens a fresh live transport, sends the request's screen frame (when
it has one) and either its spoken audio or its text, then drains the model's
events through the product's own `LiveSession` (Rust grammar + safety gate).
A request passes when its scripted expected outcome is observed — an accepted
`act` command (`dry run:` by default, `ran` with `--live`) and/or the expected
`say` line — not when the model claims success.

Clocks (all on the injected session clock, `time.perf_counter` by default):
  speech start / end   first and last voiced 20 ms frame of the request audio
  first action         first accepted `act` result (grammar + gate passed)
  verified             the scripted expected outcome was observed
  frame / decided / result  the first action's time split: request sent ->
                       model's tool call -> tool result ready

Dry run stays the default: nothing is posted unless `--live` asks for the
live executor. Tests pass a fake live transport; no network or real input.
"""

from __future__ import annotations

import array
import asyncio
import json
import math
import shutil
import statistics
import subprocess
import tempfile
import time
import wave
from collections.abc import AsyncIterator, Awaitable, Callable, Sequence
from contextlib import ExitStack, suppress
from dataclasses import asdict, dataclass, field, replace
from pathlib import Path
from typing import Any

from . import _core
from .config import Config
from .live.core import Grounder, LiveEvent, LiveSession, ToolCall
from .live.registry import LiveTransport, get_live_model, live_instructions
from .providers import ProviderError, get_provider

WIRE_RATE = 24_000
CHUNK_S = 0.04


@dataclass(frozen=True)
class LiveRequest:
    """One scripted spoken/visual request and the outcome that verifies it.

    `frame` is the visual frame (JPEG) sent before the request, `audio` is the
    spoken request as 16-bit mono PCM at `WIRE_RATE` (when empty the text is
    sent instead), and `expect_act` / `expect_say` are the scripted outcome: an
    accepted `act` line and/or a `say` line the session must produce.
    """

    text: str
    expect_act: str | None = None
    expect_say: str | None = None
    frame: bytes = b""
    audio: bytes = b""
    frame_size: tuple[int, int] | None = None

    def __post_init__(self) -> None:
        if not self.text.strip():
            raise ValueError("a live request needs spoken text")
        if self.expect_act is None and self.expect_say is None:
            raise ValueError("a live request needs expect_act or expect_say")


#: The scripted benchmark set: everyday spoken requests with their canonical
#: first-try lines (same wording as tests/test_everyday_bench.py).
REQUESTS: tuple[LiveRequest, ...] = (
    LiveRequest("scroll down", expect_act="scroll 640 400 0 9"),
    LiveRequest("open Spotify", expect_act='open "Spotify"', expect_say="Opened Spotify"),
    LiveRequest("click the send button", expect_act="click 640 360", expect_say="Clicked Send"),
)


@dataclass
class RunResult:
    mode: str
    run: int
    request: str = ""
    ok: bool = False
    speech_start: float | None = None
    speech_end: float | None = None
    first_action: float | None = None
    verified: float | None = None
    end_to_first_ms: float | None = None  # speech end -> first action (negative: before you finish)
    start_to_first_ms: float | None = None
    action_to_verified_ms: float | None = None
    end_to_verified_ms: float | None = None
    first_frame: float | None = None  # where the first action's time went (see the module doc)
    first_decided: float | None = None
    first_result: float | None = None
    frame_to_decided_ms: float | None = None  # request sent -> model's tool call
    decided_to_result_ms: float | None = None  # tool call -> tool result ready
    tool_calls: int = 0
    rejected: int = 0
    denied: int = 0
    not_run: int = 0
    active_s: float = 0.0
    actions: list[str] = field(default_factory=list)
    says: list[str] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)


# ------------------------------------------------------------------ audio
def make_wav(text: str, out: Path) -> Path:
    """Speak `text` to a 24 kHz 16-bit mono WAV with macOS `say` (live runs only)."""
    aiff = out.with_suffix(".aiff")
    subprocess.run(["say", "-o", str(aiff), text], check=True)
    subprocess.run(
        ["afconvert", "-f", "WAVE", "-d", f"LEI16@{WIRE_RATE}", "-c", "1", str(aiff), str(out)],
        check=True,
    )
    aiff.unlink(missing_ok=True)
    return out


def resample(pcm: bytes, source_rate: int, target_rate: int) -> bytes:
    """Linear-interpolation resample of 16-bit mono PCM (offline, no numpy)."""
    if source_rate == target_rate:
        return pcm
    samples = array.array("h")
    samples.frombytes(pcm[: len(pcm) - len(pcm) % 2])
    if not samples:
        return b""
    count = max(1, round(len(samples) * target_rate / source_rate))
    out = array.array("h")
    last = len(samples) - 1
    step = source_rate / target_rate
    for i in range(count):
        position = i * step
        low = min(int(position), last)
        high = min(low + 1, last)
        fraction = position - int(position)
        value = samples[low] * (1 - fraction) + samples[high] * fraction
        out.append(round(value))
    return out.tobytes()


def read_wav(path: Path) -> tuple[bytes, int]:
    """(PCM16 at WIRE_RATE, WIRE_RATE): use the wire rate for timing and playback."""
    with wave.open(str(path)) as w:
        if w.getsampwidth() != 2 or w.getnchannels() != 1:
            raise ValueError("need 16-bit mono WAV")
        return resample(w.readframes(w.getnframes()), w.getframerate(), WIRE_RATE), WIRE_RATE


def voiced_span(pcm: bytes, rate: int, threshold_db: float = -40.0) -> tuple[float, float]:
    """(first, last) voiced second, from 20 ms RMS frames."""
    samples = array.array("h")
    samples.frombytes(pcm[: len(pcm) - len(pcm) % 2])
    if not samples:
        return 0.0, 0.0
    step = max(1, rate // 50)
    first, end = None, 0
    for i in range(0, len(samples), step):
        segment = samples[i : i + step]
        rms = math.sqrt(sum(x * x for x in segment) / len(segment)) / 32768
        if rms > 0 and 20 * math.log10(rms) > threshold_db:
            if first is None:
                first = i
            end = i + len(segment)
    if first is None:
        return 0.0, len(samples) / rate
    return first / rate, end / rate


async def stream_audio(
    model: LiveTransport,
    pcm: bytes,
    rate: int,
    *,
    tail_s: float = 0.0,
    stop: asyncio.Event | None = None,
    pace: bool = True,
    sleep: Callable[[float], Awaitable[object]] = asyncio.sleep,
) -> None:
    """Send PCM16 in 40 ms chunks, optionally at real-time pace with silence after."""
    step = max(1, int(rate * CHUNK_S) * 2)
    chunks = [pcm[i : i + step] for i in range(0, len(pcm), step)]
    if tail_s > 0:
        chunks += [b"\0" * step] * int(tail_s / CHUNK_S)
    started = time.monotonic()
    for i, chunk in enumerate(chunks):
        if stop is not None and stop.is_set() and i * step >= len(pcm):
            return
        await model.send_audio(chunk)
        if pace:
            delay = started + (i + 1) * CHUNK_S - time.monotonic()
            if delay > 0:
                await sleep(delay)


# ------------------------------------------------------------- accounting
@dataclass(frozen=True)
class _Mark:
    """One timestamped moment on the session clock: an event or a tool result."""

    at: float
    kind: str  # "event" | "result"
    event: LiveEvent | None = None
    call_id: str = ""
    result: str = ""


class TimedModel:
    """Wraps a live model: timestamps every event and tool result on the clock."""

    def __init__(self, inner: LiveTransport, clock: Callable[[], float]) -> None:
        self.inner = inner
        self.clock = clock
        self.name = inner.name
        self.marks: list[_Mark] = []
        self.on_mark: Callable[[], None] | None = None

    async def events(self) -> AsyncIterator[LiveEvent]:
        async for event in self.inner.events():
            self.marks.append(_Mark(self.clock(), "event", event=event))
            if self.on_mark is not None:
                self.on_mark()
            yield event

    async def send_tool_result(self, call_id: str, result: str) -> None:
        self.marks.append(_Mark(self.clock(), "result", call_id=call_id, result=result))
        if self.on_mark is not None:
            self.on_mark()
        await self.inner.send_tool_result(call_id, result)


def _norm(text: str) -> str:
    return " ".join(text.split())


def _accepted(result: str) -> bool:
    """`act` was accepted by the grammar and gate (dry-run) or actually ran."""
    return result == "ran" or result.startswith("dry run:")


@dataclass
class Observation:
    """What the session's marks show: accepted lines, spoken lines, outcome."""

    actions: list[tuple[float, str]] = field(default_factory=list)
    says: list[tuple[float, str]] = field(default_factory=list)
    first_call_at: float | None = None
    first_action_at: float | None = None
    first_decided_at: float | None = None
    verified_at: float | None = None
    tool_calls: int = 0
    rejected: int = 0
    denied: int = 0
    not_run: int = 0


def _verified_at(obs: Observation, request: LiveRequest) -> float | None:
    hits: list[float] = []
    if request.expect_act is not None:
        want = _norm(request.expect_act)
        found = [at for at, line in obs.actions if _norm(line) == want]
        if not found:
            return None
        hits.append(found[0])
    if request.expect_say is not None:
        want = _norm(request.expect_say)
        found = [at for at, text in obs.says if _norm(text) == want]
        if not found:
            return None
        hits.append(found[0])
    return max(hits) if hits else None


def observe(marks: Sequence[_Mark], request: LiveRequest) -> Observation:
    """Fold the session's marks into accepted actions, says and verification."""
    obs = Observation()
    pending: dict[str, tuple[ToolCall, float]] = {}
    for mark in marks:
        if mark.kind == "event" and isinstance(mark.event, ToolCall):
            obs.tool_calls += 1
            pending[mark.event.id] = (mark.event, mark.at)
            if mark.event.name == "act" and obs.first_call_at is None:
                obs.first_call_at = mark.at
        elif mark.kind == "result":
            info = pending.pop(mark.call_id, None)
            if info is None:
                continue
            call, call_at = info
            if call.name == "act":
                line = str(call.arguments.get("command", "")).strip()
                if _accepted(mark.result):
                    obs.actions.append((mark.at, line))
                    if obs.first_action_at is None:
                        obs.first_action_at = mark.at
                        obs.first_decided_at = call_at
                elif mark.result.startswith("rejected:"):
                    obs.rejected += 1
                elif mark.result.startswith("denied:"):
                    obs.denied += 1
                else:
                    obs.not_run += 1
            elif call.name == "say" and mark.result == "said":
                obs.says.append((mark.at, str(call.arguments.get("text", ""))))
    obs.verified_at = _verified_at(obs, request)
    return obs


def _missing(obs: Observation, request: LiveRequest) -> list[str]:
    notes: list[str] = []
    if request.expect_act is not None:
        want = _norm(request.expect_act)
        if not any(_norm(line) == want for _, line in obs.actions):
            notes.append(f"expected act {request.expect_act!r} was not accepted")
    if request.expect_say is not None:
        want = _norm(request.expect_say)
        if not any(_norm(text) == want for _, text in obs.says):
            notes.append(f"expected say {request.expect_say!r} was not said")
    return notes


# ------------------------------------------------------------------ bench
def live_grounder(spec: str, fallback: str | None = None) -> Grounder | None:
    """A vision grounder for a live session, or None when no provider is usable.

    `spec` (the live provider) is tried first when it is also a one-turn
    provider (`gemini-live`, `openai-realtime`, `qwen`), then `fallback` (the
    configured provider) - the same order as `opendive live`. A missing key or
    unknown vendor leaves the accessibility-only lookup in place; the session
    still runs.
    """
    from .live.resolve import ProviderGrounder

    candidates: list[str] = []
    for candidate in (spec, fallback):
        if candidate and candidate not in candidates:
            candidates.append(candidate)
    for candidate in candidates:
        try:
            provider = get_provider(candidate)
        except (ProviderError, ValueError, OSError):
            continue
        return ProviderGrounder(provider)
    return None


class Bench:
    """Runs scripted live requests through `LiveSession` and measures each."""

    def __init__(
        self,
        *,
        connect: Callable[[LiveRequest], LiveTransport],
        requests: Sequence[LiveRequest] = REQUESTS,
        dry_run: bool = True,
        execute: Callable[[_core.Command], bool] | None = None,
        confirm: Callable[[_core.Command, _core.Verdict], bool] | None = None,
        grounder: Grounder | None = None,
        timeout_s: float = 15.0,
        clock: Callable[[], float] = time.perf_counter,
        pace_audio: bool = True,
        sleep: Callable[[float], Awaitable[object]] = asyncio.sleep,
        log: Callable[[str], None] = print,
    ) -> None:
        self.connect = connect
        self.requests = tuple(requests)
        self.dry_run = dry_run
        self.mode = "dry-run" if dry_run else "live"
        self.execute = execute
        self.confirm = confirm
        self.grounder = grounder
        self.timeout_s = timeout_s
        self.clock = clock
        self.pace_audio = pace_audio
        self.sleep = sleep
        self.log = log

    async def run_one(self, request: LiveRequest, run: int) -> RunResult:
        """Run one request on a fresh transport; never raises for a model mistake."""
        r = RunResult(self.mode, run, request.text)
        model: LiveTransport | None = None
        audio_task: asyncio.Task[None] | None = None
        try:
            model = self.connect(request)
            await model.open()
            timed = TimedModel(model, self.clock)
            verified = asyncio.Event()

            def check() -> None:
                if observe(timed.marks, request).verified_at is not None:
                    verified.set()

            timed.on_mark = check
            t0 = self.clock()
            r.speech_start = t0
            r.speech_end = t0
            r.first_frame = t0
            if request.frame:
                await model.send_image(request.frame)
                r.notes.append(f"frame {len(request.frame)} bytes")
            if request.audio:
                span = voiced_span(request.audio, WIRE_RATE)
                r.speech_start = t0 + span[0]
                r.speech_end = t0 + span[1]
                r.notes.append(
                    f"audio {len(request.audio) / 2 / WIRE_RATE:.2f}s "
                    f"voiced {span[0]:.2f}-{span[1]:.2f}s"
                )
                if self.pace_audio:
                    audio_task = asyncio.create_task(
                        stream_audio(model, request.audio, WIRE_RATE, sleep=self.sleep)
                    )
                else:
                    await stream_audio(model, request.audio, WIRE_RATE, pace=False)
            else:
                await model.send_text(request.text)

            session = LiveSession(
                timed,
                out=lambda _text: None,
                confirm=self.confirm,
                execute=self.execute,
                dry_run=self.dry_run,
                frame_size=request.frame_size,
                latest_frame=lambda: request.frame or None,
                grounder=self.grounder,
            )
            session_task = asyncio.create_task(session.run())
            verify_task = asyncio.create_task(verified.wait())
            timed_out = False
            error: BaseException | None = None
            try:
                done, _ = await asyncio.wait(
                    {session_task, verify_task},
                    timeout=self.timeout_s if self.timeout_s > 0 else None,
                    return_when=asyncio.FIRST_COMPLETED,
                )
                timed_out = not done
                if session_task in done and not session_task.cancelled():
                    error = session_task.exception()
            finally:
                for task in (session_task, verify_task):
                    if not task.done():
                        task.cancel()
                await asyncio.gather(session_task, verify_task, return_exceptions=True)
            if error is not None:
                raise error

            obs = observe(timed.marks, request)
            r.tool_calls = obs.tool_calls
            r.actions = [line for _, line in obs.actions]
            r.says = [text for _, text in obs.says]
            r.rejected = obs.rejected
            r.denied = obs.denied
            r.not_run = obs.not_run
            r.first_action = obs.first_action_at
            r.verified = obs.verified_at
            r.ok = obs.verified_at is not None
            if r.first_action is not None:
                first_marks(
                    r,
                    [
                        {
                            "frame_t": r.first_frame,
                            "decided_t": obs.first_decided_at,
                            "result_t": r.first_action,
                        }
                    ],
                )
            if timed_out:
                r.notes.append(f"timeout after {self.timeout_s:g}s")
            elif not r.ok:
                r.notes.append("session ended before the expected outcome")
            if not r.ok:
                r.notes.extend(_missing(obs, request))
            speech_end = r.speech_end if r.speech_end is not None else t0
            speech_start = r.speech_start if r.speech_start is not None else t0
            if r.first_action is not None:
                r.end_to_first_ms = round((r.first_action - speech_end) * 1000)
                r.start_to_first_ms = round((r.first_action - speech_start) * 1000)
                if r.verified is not None:
                    r.action_to_verified_ms = round((r.verified - r.first_action) * 1000)
            if r.verified is not None:
                r.end_to_verified_ms = round((r.verified - speech_end) * 1000)
            end = r.verified if r.verified is not None else self.clock()
            r.active_s = round(end - speech_start, 2)
        finally:
            if audio_task is not None:
                if not audio_task.done() and r.ok:
                    # The model answered early: let the rest of the spoken request
                    # finish streaming so the run sent the whole utterance.
                    with suppress(Exception):
                        await asyncio.wait_for(audio_task, timeout=max(1.0, self.timeout_s))
                if not audio_task.done():
                    audio_task.cancel()
                await asyncio.gather(audio_task, return_exceptions=True)
            if model is not None:
                with suppress(Exception):
                    await model.close()
        return r

    async def run(self, runs: int = 1, *, pause: float = 0.0) -> list[RunResult]:
        """Run every request `runs` times, one line per run; failures stay in results."""
        results: list[RunResult] = []
        for i in range(1, max(1, runs) + 1):
            for request in self.requests:
                try:
                    result = await self.run_one(request, i)
                except Exception as exc:  # a broken transport is a failed run, not a crash
                    result = RunResult(
                        self.mode, i, request.text, notes=[f"{type(exc).__name__}: {exc}"[:300]]
                    )
                results.append(result)
                self.log(_progress(result, i))
                for note in result.notes:
                    if not result.ok or "error" in note.lower():
                        self.log(f"           {note[:200]}")
                if pause > 0:
                    await asyncio.sleep(pause)
        return results


def first_marks(r: RunResult, times: list[dict[str, float | None]]) -> None:
    """Fill where the first action's time went from the session's marks."""
    if not times:
        return
    a = times[0]
    r.first_frame, r.first_decided, r.first_result = (
        a.get("frame_t"),
        a.get("decided_t"),
        a.get("result_t"),
    )

    def gap(x: float | None, y: float | None) -> int | None:
        return round((y - x) * 1000) if x is not None and y is not None else None

    r.frame_to_decided_ms = gap(r.first_frame, r.first_decided)
    r.decided_to_result_ms = gap(r.first_decided, r.first_result)


def median(xs: Sequence[float | None]) -> float | None:
    values = [x for x in xs if x is not None]
    return statistics.median(values) if values else None


def p95(xs: Sequence[float | None]) -> float | None:
    """Nearest-rank 95th percentile (with under 20 runs: the slowest)."""
    values = sorted(x for x in xs if x is not None)
    return values[max(0, math.ceil(0.95 * len(values)) - 1)] if values else None


def spread(values: Sequence[float | None]) -> str:
    """'median / p95 (n)' over the runs that have the value."""
    vs = [v for v in values if v is not None]
    return f"{_fmt(median(vs))} / {_fmt(p95(vs))} ({len(vs)})" if vs else "-"


def success_rate(rs: Sequence[RunResult]) -> str:
    ok = sum(r.ok for r in rs)
    return f"{ok}/{len(rs)} ({100 * ok / len(rs):.0f}%)" if rs else "-"


def summary(results: list[RunResult]) -> list[dict[str, Any]]:
    """Per mode: runs, success rate, median and p95 of each latency."""
    out = []
    keys = (
        "end_to_first_ms",
        "start_to_first_ms",
        "action_to_verified_ms",
        "end_to_verified_ms",
        "frame_to_decided_ms",
        "decided_to_result_ms",
    )
    for col in _columns(results):
        rs = [r for r in results if _col(r) == col]
        ok = sum(r.ok for r in rs)
        row: dict[str, Any] = {
            "mode": rs[0].mode,
            "runs": len(rs),
            "verified": ok,
            "success_rate": round(ok / len(rs), 3),
            "failed_runs": [r.run for r in rs if not r.ok],
        }
        for key in keys:
            vs = [getattr(r, key) for r in rs if getattr(r, key) is not None]
            row[key] = {"n": len(vs), "median": median(vs), "p95": p95(vs)}
        out.append(row)
    return out


def _col(r: RunResult) -> str:
    return r.mode


def _progress(r: RunResult, i: int) -> str:
    """One line per run."""
    return (
        f"{_col(r):<8} run {i:>2}: {'OK ' if r.ok else 'FAIL'} "
        f"{r.request[:30]:<30} start->act {_fmt(r.start_to_first_ms)} ms, "
        f"end->act {_fmt(r.end_to_first_ms)} ms, "
        f"act->verified {_fmt(r.action_to_verified_ms)} ms, "
        f"end->verified {_fmt(r.end_to_verified_ms)} ms | {'; '.join(r.actions)[:120]}"
    )


def _columns(results: list[RunResult]) -> list[str]:
    seen = list(dict.fromkeys(_col(r) for r in results))
    return sorted(seen, key=lambda c: (not c.startswith("live"), c))


def table(results: list[RunResult]) -> str:
    rows: list[tuple[str, Callable[[list[RunResult]], str]]] = [
        ("Runs verified (success rate)", success_rate),
        (
            "Speech end -> first action (ms), median / p95 (n)",
            lambda rs: spread([r.end_to_first_ms for r in rs]),
        ),
        (
            "Speech start -> first action (ms), median / p95 (n)",
            lambda rs: spread([r.start_to_first_ms for r in rs]),
        ),
        (
            "First action -> verified (ms), median / p95 (n)",
            lambda rs: spread([r.action_to_verified_ms for r in rs]),
        ),
        (
            "Speech end -> verified (ms), median / p95 (n)",
            lambda rs: spread([r.end_to_verified_ms for r in rs]),
        ),
        (
            "First action: request -> model response (ms)",
            lambda rs: spread([r.frame_to_decided_ms for r in rs]),
        ),
        (
            "First action: model response -> result ready (ms)",
            lambda rs: spread([r.decided_to_result_ms for r in rs]),
        ),
        ("Tool calls per run", lambda rs: _fmt(median([float(r.tool_calls) for r in rs]), 1)),
        ("Act lines rejected (total)", lambda rs: str(sum(r.rejected for r in rs))),
        ("Act lines denied (total)", lambda rs: str(sum(r.denied for r in rs))),
        ("Act lines not run (total)", lambda rs: str(sum(r.not_run for r in rs))),
    ]
    cols = _columns(results)
    head = "| Over runs (median unless stated) | " + " | ".join(cols) + " |"
    sep = "|---|" + "---:|" * len(cols)
    lines = [head, sep]
    for name, fn in rows:
        values = [fn([r for r in results if _col(r) == c]) for c in cols]
        lines.append(f"| {name} | " + " | ".join(values) + " |")
    failed = [
        f"{_col(r)} run {r.run}: {'; '.join(r.notes)[:160] or 'not verified'}"
        for r in results
        if not r.ok
    ]
    if failed:
        lines += ["", "Failed runs (all kept in results.json):"] + [f"  {f}" for f in failed]
    return "\n".join(lines)


def _fmt(v: float | None, nd: int = 0) -> str:
    if v is None:
        return "-"
    return f"{v:.{nd}f}" if nd else f"{v:.0f}"


async def bench_live(args: Any, cfg: Config) -> int:
    """`opendive bench-live`: scripted live requests through a live transport."""
    provider = str(getattr(args, "provider", "") or "").strip()
    if not provider:
        print("bench-live: --provider is required")
        return 2
    out_dir = Path(
        getattr(args, "out_dir", None) or tempfile.mkdtemp(prefix="opendive-bench-live-")
    )
    out_dir.mkdir(parents=True, exist_ok=True)
    requests = list(REQUESTS)
    frame = Path(args.frame).read_bytes() if getattr(args, "frame", None) else b""
    if frame:
        requests = [replace(request, frame=frame) for request in requests]
    if getattr(args, "wav", None):
        pcm, _rate = read_wav(Path(args.wav))
        requests[0] = replace(requests[0], audio=pcm)
    elif getattr(args, "audio", False):
        spoken: list[LiveRequest] = []
        for index, request in enumerate(requests, 1):
            wav = make_wav(request.text, out_dir / f"request-{index}.wav")
            pcm, _rate = read_wav(wav)
            spoken.append(replace(request, audio=pcm))
        requests = spoken

    dry_run = not bool(getattr(args, "live", False))
    execute: Callable[[_core.Command], bool] | None = None
    kill: Any = None
    stack = ExitStack()
    try:
        if not dry_run:
            from .config import load_config
            from .safety.acting import ActingLocked, acting
            from .wiring import make_live

            prepared = make_live(str(getattr(args, "mode", "drive") or "drive"))
            if isinstance(prepared, str):
                print(f"bench-live: {prepared}")
                return 2
            live_ctx, kill = prepared
            try:
                stack.enter_context(acting(load_config({}).data_dir))
            except ActingLocked as exc:
                print(f"bench-live: {exc}")
                kill.stop()
                return 2
            execute_live = live_ctx.execute

            def execute(command: _core.Command) -> bool:
                return bool(execute_live(command, None, live_ctx.should_stop))

        instructions = live_instructions(str(getattr(args, "stt_language", "") or ""))
        bench = Bench(
            connect=lambda _request: get_live_model(provider, instructions=instructions),
            requests=requests,
            dry_run=dry_run,
            execute=execute,
            grounder=live_grounder(provider, cfg.provider),
            timeout_s=float(getattr(args, "timeout", 15.0) or 15.0),
            log=print,
        )
        results = await bench.run(
            int(getattr(args, "runs", 1) or 1),
            pause=float(getattr(args, "pause", 0.0) or 0.0),
        )
    finally:
        stack.close()
        if kill is not None:
            kill.stop()
    print()
    print(table(results))
    out = out_dir / "results.json"
    out.write_text(
        json.dumps({"summary": summary(results), "runs": [asdict(r) for r in results]}, indent=1),
        encoding="utf-8",
    )
    print(f"\nraw results: {out}")
    json_copy = getattr(args, "json", None)
    if json_copy:
        shutil.copy(out, json_copy)
    return 0 if results and all(r.ok for r in results) else 1
