"""Offline regressions for the live-mode benchmark (fake transports only)."""

from __future__ import annotations

import asyncio
import json
import wave
from collections.abc import AsyncIterator, Iterable, Sequence
from pathlib import Path
from typing import Any

import pytest
from opendive import bench_live, cli, config
from opendive.audio.voice import wav_bytes
from opendive.live.core import LiveEvent, LiveSession, TextDelta, ToolCall
from opendive.live.fake import FakeLiveModel
from opendive.live.resolve import ProviderGrounder
from opendive.providers import ProviderError
from opendive.providers.fake import FakeProvider


class ManualClock:
    """A manual session clock the fake transport advances between events."""

    def __init__(self, now: float = 0.0) -> None:
        self.now = now

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class ScriptedTransport(FakeLiveModel):
    """A fake live transport: records inputs and plays a timed event script."""

    def __init__(
        self,
        events: Iterable[LiveEvent] = (),
        *,
        clock: ManualClock | None = None,
        delays: Sequence[float] | None = None,
    ) -> None:
        super().__init__(events, name="fake:bench-live")
        self.clock = clock
        self.delays = delays
        self.opened = 0
        self.closed = 0
        self.images: list[bytes] = []
        self.audios: list[bytes] = []
        self.texts: list[str] = []

    async def events(self) -> AsyncIterator[LiveEvent]:
        for index, event in enumerate(self._events):
            if self.clock is not None and self.delays is not None:
                self.clock.advance(self.delays[index])
            yield event

    async def open(self) -> None:
        self.opened += 1

    async def send_image(self, jpeg: bytes) -> None:
        self.images.append(jpeg)

    async def send_audio(self, pcm16: bytes) -> None:
        self.audios.append(pcm16)

    async def send_text(self, text: str) -> None:
        self.texts.append(text)

    async def close(self) -> None:
        self.closed += 1


class SilentTransport(ScriptedTransport):
    """A fake live transport whose event stream never yields."""

    async def events(self) -> AsyncIterator[LiveEvent]:
        await asyncio.Event().wait()
        yield TextDelta("never")


class RespondingTransport(ScriptedTransport):
    """A fake live transport that answers `send_text` from a scripted map."""

    def __init__(self, replies: dict[str, list[LiveEvent]]) -> None:
        super().__init__([])
        self.replies = replies

    async def send_text(self, text: str) -> None:
        await super().send_text(text)
        self._events = self.replies.get(text, [])


class FakeGrounder:
    """An offline grounder: records calls and returns a scripted point."""

    def __init__(self, point: tuple[int, int] = (10, 20)) -> None:
        self.point = point
        self.calls: list[tuple[str, bytes, tuple[int, int]]] = []

    async def locate(
        self, description: str, jpeg: bytes, frame_size: tuple[int, int]
    ) -> tuple[int, int] | None:
        self.calls.append((description, jpeg, frame_size))
        return self.point


def _events_for(request: bench_live.LiveRequest) -> list[LiveEvent]:
    events: list[LiveEvent] = []
    if request.expect_act is not None:
        events.append(ToolCall("act-1", "act", {"command": request.expect_act}))
    if request.expect_say is not None:
        events.append(ToolCall("say-1", "say", {"text": request.expect_say}))
    return events


def _replies() -> dict[str, list[LiveEvent]]:
    return {request.text: _events_for(request) for request in bench_live.REQUESTS}


@pytest.fixture
def isolated(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """No user config, no repo config, telemetry in a temp runs dir."""
    monkeypatch.setattr(config, "user_config_path", lambda: tmp_path / "config.toml")
    monkeypatch.setattr(config, "cwd_config_path", lambda: tmp_path / "opendive.toml")
    monkeypatch.setenv("OPENDIVE_RUNS_DIR", str(tmp_path / "runs"))
    monkeypatch.delenv("OPENDIVE_FIRST_MODEL_BENCH", raising=False)
    return tmp_path


@pytest.mark.parametrize("source_rate", [16_000, 24_000, 48_000])
def test_read_wav_preserves_speech_timing_at_wire_rate(tmp_path: Path, source_rate: int) -> None:
    path = tmp_path / "request.wav"
    half = source_rate // 2
    path.write_bytes(wav_bytes([0.0] * half + [0.5] * half, sample_rate=source_rate))

    pcm, rate = bench_live.read_wav(path)
    assert rate == bench_live.WIRE_RATE
    assert len(pcm) == bench_live.WIRE_RATE * 2  # one second of PCM16
    first, last = bench_live.voiced_span(pcm, rate)
    assert first == pytest.approx(0.5, abs=0.02)
    assert last == pytest.approx(1.0, abs=0.02)
    if source_rate == bench_live.WIRE_RATE:
        with wave.open(str(path)) as source:
            assert pcm == source.readframes(source.getnframes())


def test_voiced_span_of_silence_is_empty() -> None:
    assert bench_live.voiced_span(b"", bench_live.WIRE_RATE) == (0.0, 0.0)
    assert bench_live.voiced_span(b"\0\0" * 480, bench_live.WIRE_RATE) == pytest.approx((0.0, 0.02))


def test_stream_audio_sends_40ms_chunks_without_pacing() -> None:
    sink = ScriptedTransport([])
    pcm = b"\x00\x01" * 4800  # 0.2 s at 24 kHz
    asyncio.run(bench_live.stream_audio(sink, pcm, bench_live.WIRE_RATE, pace=False))
    assert b"".join(sink.audios) == pcm
    assert len(sink.audios) == 5
    assert len(sink.audios[0]) == int(bench_live.WIRE_RATE * bench_live.CHUNK_S) * 2


def test_live_request_needs_an_expected_outcome() -> None:
    with pytest.raises(ValueError, match="expect_act or expect_say"):
        bench_live.LiveRequest("open Spotify")
    with pytest.raises(ValueError, match="spoken text"):
        bench_live.LiveRequest("   ", expect_act="click 1 2")


def test_bench_runs_a_scripted_request_through_a_fake_provider() -> None:
    request = bench_live.LiveRequest(
        "click the send button",
        expect_act="click 640 360",
        expect_say="Clicked Send",
        frame=b"jpeg-frame",
    )
    clock = ManualClock()
    transports: list[ScriptedTransport] = []

    def connect(_request: bench_live.LiveRequest) -> ScriptedTransport:
        transport = ScriptedTransport(
            [
                ToolCall("c1", "act", {"command": "click 640 360"}),
                ToolCall("c2", "say", {"text": "Clicked Send"}),
            ],
            clock=clock,
            delays=[0.25, 0.15],
        )
        transports.append(transport)
        return transport

    bench = bench_live.Bench(
        connect=connect, requests=[request], clock=clock, pace_audio=False, log=lambda _: None
    )
    results = asyncio.run(bench.run(1))

    assert len(results) == 1
    r = results[0]
    assert r.ok and r.mode == "dry-run"
    assert r.request == "click the send button"
    assert r.actions == ["click 640 360"]
    assert r.says == ["Clicked Send"]
    assert r.tool_calls == 2
    assert r.first_action == pytest.approx(0.25)
    assert r.verified == pytest.approx(0.40)
    assert r.start_to_first_ms == 250
    assert r.end_to_first_ms == 250
    assert r.action_to_verified_ms == 150
    assert r.end_to_verified_ms == 400
    assert r.frame_to_decided_ms == 250
    assert r.decided_to_result_ms == 0
    assert r.active_s == pytest.approx(0.4)
    assert transports[0].images == [b"jpeg-frame"]
    assert transports[0].texts == ["click the send button"]
    assert transports[0].opened == 1 and transports[0].closed == 1
    assert transports[0].results == [
        ("c1", "dry run: would post mouse.move 640 360 mouse.down left mouse.up left"),
        ("c2", "said"),
    ]


def test_bench_passes_the_request_frame_and_grounder_to_the_session(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    captured: dict[str, Any] = {}

    class CapturingSession(LiveSession):
        def __init__(self, model: Any, **kwargs: Any) -> None:
            captured.update(kwargs)
            super().__init__(model, **kwargs)

    grounder = FakeGrounder()
    request = bench_live.LiveRequest(
        "click the send button",
        expect_act="click 640 360",
        frame=b"jpeg-frame",
        frame_size=(1280, 800),
    )
    transport = ScriptedTransport([ToolCall("c1", "act", {"command": "click 640 360"})])
    monkeypatch.setattr(bench_live, "LiveSession", CapturingSession)
    bench = bench_live.Bench(
        connect=lambda _request: transport,
        requests=[request],
        grounder=grounder,
        log=lambda _: None,
    )
    assert asyncio.run(bench.run())[0].ok

    latest_frame = captured["latest_frame"]
    assert callable(latest_frame)
    assert latest_frame() == b"jpeg-frame"
    assert captured["grounder"] is grounder
    assert captured["frame_size"] == (1280, 800)


def test_bench_latest_frame_is_none_without_a_request_frame(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    captured: dict[str, Any] = {}

    class CapturingSession(LiveSession):
        def __init__(self, model: Any, **kwargs: Any) -> None:
            captured.update(kwargs)
            super().__init__(model, **kwargs)

    request = bench_live.LiveRequest("scroll down", expect_act="scroll 640 400 0 9")
    transport = ScriptedTransport([ToolCall("c1", "act", {"command": request.expect_act})])
    monkeypatch.setattr(bench_live, "LiveSession", CapturingSession)
    bench = bench_live.Bench(
        connect=lambda _request: transport, requests=[request], log=lambda _: None
    )
    assert asyncio.run(bench.run())[0].ok
    assert captured["latest_frame"]() is None
    assert captured["grounder"] is None


def test_live_grounder_prefers_the_live_provider_then_the_fallback(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider = FakeProvider("fake:ground", ["10 20\n"])
    seen: list[str] = []

    def fake_get_provider(spec: str) -> FakeProvider:
        seen.append(spec)
        if spec.startswith("gemini-interactions:"):
            raise ValueError("unknown provider vendor")
        return provider

    monkeypatch.setattr(bench_live, "get_provider", fake_get_provider)

    grounder = bench_live.live_grounder("gemini-live:m")
    assert isinstance(grounder, ProviderGrounder)
    assert grounder.provider is provider
    assert seen == ["gemini-live:m"]

    seen.clear()
    grounder = bench_live.live_grounder("gemini-interactions:m", "fake:user")
    assert isinstance(grounder, ProviderGrounder)
    assert grounder.provider is provider
    assert seen == ["gemini-interactions:m", "fake:user"]

    seen.clear()
    grounder = bench_live.live_grounder("gemini-live:m", "gemini-live:m")
    assert isinstance(grounder, ProviderGrounder)
    assert seen == ["gemini-live:m"]  # the same spec is not probed twice


def test_live_grounder_is_none_when_no_provider_is_usable(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def refuse(spec: str) -> FakeProvider:
        raise ProviderError(f"{spec}: no key")

    monkeypatch.setattr(bench_live, "get_provider", refuse)
    assert bench_live.live_grounder("gemini-live:m", "fake:user") is None
    assert bench_live.live_grounder("", None) is None


def test_audio_request_streams_pcm_and_frame_without_text() -> None:
    pcm = b"\x00\x20" * 1200  # 0.05 s at 24 kHz, voiced throughout
    request = bench_live.LiveRequest(
        "scroll down",
        expect_act="scroll 640 400 0 9",
        frame=b"frame-bytes",
        audio=pcm,
    )
    clock = ManualClock()
    transport = ScriptedTransport(
        [ToolCall("c1", "act", {"command": "scroll 640 400 0 9"})], clock=clock
    )
    bench = bench_live.Bench(
        connect=lambda _request: transport,
        requests=[request],
        clock=clock,
        pace_audio=False,
        log=lambda _: None,
    )
    results = asyncio.run(bench.run())

    r = results[0]
    assert r.ok
    assert transport.images == [b"frame-bytes"]
    assert b"".join(transport.audios) == pcm
    assert len(transport.audios) == 2
    assert transport.texts == []
    assert r.speech_start == pytest.approx(0.0)
    assert r.speech_end == pytest.approx(0.05)
    assert r.end_to_first_ms == -50  # acted before the spoken request ended


def test_live_mode_posts_through_the_injected_executor() -> None:
    ran: list[str] = []
    request = bench_live.LiveRequest("click the button", expect_act="click 10 20")
    transport = ScriptedTransport([ToolCall("c1", "act", {"command": "click 10 20"})])

    def execute(command: Any) -> bool:
        ran.append(command.line)
        return True

    bench = bench_live.Bench(
        connect=lambda _request: transport,
        requests=[request],
        dry_run=False,
        execute=execute,
        log=lambda _: None,
    )
    results = asyncio.run(bench.run())

    r = results[0]
    assert r.ok and r.mode == "live"
    assert ran == ["click 10 20"]
    assert transport.results == [("c1", "ran")]


def test_request_that_does_not_reach_its_outcome_fails_with_notes() -> None:
    request = bench_live.LiveRequest(
        "open Spotify", expect_act='open "Spotify"', expect_say="Opened Spotify"
    )
    transport = ScriptedTransport([ToolCall("c1", "act", {"command": "click 10 20"})])
    bench = bench_live.Bench(
        connect=lambda _request: transport, requests=[request], log=lambda _: None
    )
    r = asyncio.run(bench.run())[0]

    assert not r.ok
    assert r.actions == ["click 10 20"]
    assert any("session ended" in note for note in r.notes)
    assert any("expected act" in note for note in r.notes)
    assert any("expected say" in note for note in r.notes)


def test_denied_and_rejected_act_lines_are_counted() -> None:
    request = bench_live.LiveRequest("click it", expect_act="click 10 20")
    transport = ScriptedTransport(
        [
            ToolCall("c1", "act", {"command": "click 5"}),
            ToolCall("c2", "act", {"command": 'type "sudo rm -rf /"'}),
            ToolCall("c3", "act", {"command": "click 10 20"}),
        ]
    )
    bench = bench_live.Bench(
        connect=lambda _request: transport, requests=[request], log=lambda _: None
    )
    r = asyncio.run(bench.run())[0]

    assert r.ok and r.actions == ["click 10 20"]
    assert (r.rejected, r.denied, r.not_run) == (1, 1, 0)


def test_request_times_out_when_the_model_never_answers() -> None:
    request = bench_live.LiveRequest("scroll down", expect_act="scroll 640 400 0 9")
    bench = bench_live.Bench(
        connect=lambda _request: SilentTransport(),
        requests=[request],
        timeout_s=0.05,
        log=lambda _: None,
    )
    r = asyncio.run(bench.run())[0]

    assert not r.ok
    assert any("timeout" in note for note in r.notes)
    assert r.verified is None


def test_a_transport_error_is_a_failed_run_not_a_crash() -> None:
    request = bench_live.LiveRequest("scroll down", expect_act="scroll 640 400 0 9")

    def broken(_request: bench_live.LiveRequest) -> ScriptedTransport:
        raise RuntimeError("no key")

    bench = bench_live.Bench(connect=broken, requests=[request], log=lambda _: None)
    r = asyncio.run(bench.run())[0]

    assert not r.ok
    assert r.notes == ["RuntimeError: no key"]


def test_p95_is_nearest_rank_and_skips_missing_values() -> None:
    assert bench_live.p95([]) is None
    assert bench_live.p95([None, 7]) == 7
    assert bench_live.p95(range(1, 21)) == 19  # 20 runs: the 19th
    assert bench_live.p95(range(1, 11)) == 10  # under 20 runs: the slowest
    assert bench_live.spread([-120, 300, None, 80]) == "80 / 300 (3)"  # negative: acted early


def test_first_action_marks_split_where_the_time_went() -> None:
    r = bench_live.RunResult("dry-run", 1, "request")
    bench_live.first_marks(
        r,
        [
            {"frame_t": 10.0, "decided_t": 11.25, "result_t": 11.32},
            {"frame_t": 12.0, "decided_t": 13.0, "result_t": 13.2},
        ],
    )
    assert (r.first_frame, r.first_decided, r.first_result) == (10.0, 11.25, 11.32)
    assert (r.frame_to_decided_ms, r.decided_to_result_ms) == (1250, 70)

    r = bench_live.RunResult("dry-run", 1, "request")
    bench_live.first_marks(r, [{"frame_t": 10.0, "decided_t": 11.0, "result_t": None}])
    assert r.frame_to_decided_ms == 1000 and r.decided_to_result_ms is None


def make_run(mode: str = "dry-run", i: int = 1, ok: bool = True, **fields: Any) -> Any:
    r = bench_live.RunResult(mode, i, "request")
    r.ok = ok
    for key, value in fields.items():
        setattr(r, key, value)
    return r


def test_summary_and_table_report_runs_success_rate_median_p95_and_failures() -> None:
    results = [
        make_run(i=1, end_to_first_ms=-200, end_to_verified_ms=4000, decided_to_result_ms=40),
        make_run(i=2, end_to_first_ms=300, end_to_verified_ms=5000, decided_to_result_ms=60),
        make_run(i=3, ok=False, end_to_first_ms=900),
        make_run(mode="live", i=1, end_to_first_ms=500, decided_to_result_ms=650),
    ]
    results[2].notes.append("TimeoutError: no result")

    rows = {row["mode"]: row for row in bench_live.summary(results)}
    dry = rows["dry-run"]
    assert dry["runs"] == 3 and dry["verified"] == 2 and dry["success_rate"] == 0.667
    assert dry["failed_runs"] == [3]
    assert dry["end_to_first_ms"] == {"n": 3, "median": 300, "p95": 900}
    assert dry["decided_to_result_ms"] == {"n": 2, "median": 50.0, "p95": 60}
    assert rows["live"]["decided_to_result_ms"]["median"] == 650

    text = bench_live.table(results)
    assert "| Over runs (median unless stated) | live | dry-run |" in text
    assert "| Runs verified (success rate) | 1/1 (100%) | 2/3 (67%) |" in text
    assert (
        "| Speech end -> first action (ms), median / p95 (n) | 500 / 500 (1) | 300 / 900 (3) |"
        in text
    )
    assert "model response -> result ready" in text
    assert "dry-run run 3: TimeoutError: no result" in text  # failures stay visible


def test_cli_bench_live_writes_results_json(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    created: list[RespondingTransport] = []

    def get_live_model(spec: str, **_kwargs: Any) -> RespondingTransport:
        assert spec == "fake:live"
        transport = RespondingTransport(_replies())
        created.append(transport)
        return transport

    monkeypatch.setattr(bench_live, "get_live_model", get_live_model)
    out_dir = isolated / "bench"
    copy = isolated / "copy.json"
    code = cli.main(
        [
            "bench-live",
            "--provider",
            "fake:live",
            "--out-dir",
            str(out_dir),
            "--timeout",
            "5",
            "--json",
            str(copy),
        ]
    )

    assert code == 0
    out = capsys.readouterr().out
    assert "OK " in out
    assert "Runs verified (success rate)" in out
    data = json.loads((out_dir / "results.json").read_text(encoding="utf-8"))
    count = len(bench_live.REQUESTS)
    assert data["summary"][0]["runs"] == count
    assert data["summary"][0]["verified"] == count
    assert len(data["runs"]) == count
    assert json.loads(copy.read_text(encoding="utf-8")) == data
    assert len(created) == count
    assert all(t.opened == 1 and t.closed == 1 for t in created)
    assert [t.texts for t in created] == [[request.text] for request in bench_live.REQUESTS]


def test_cli_bench_live_sends_audio_and_frame(
    isolated: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    wav_path = isolated / "spoken.wav"
    wav_path.write_bytes(wav_bytes([0.2] * 8000, sample_rate=16_000))
    frame = b"\xff\xd8fake-jpeg"
    frame_path = isolated / "frame.jpg"
    frame_path.write_bytes(frame)
    created: list[ScriptedTransport] = []

    def get_live_model(_spec: str, **_kwargs: Any) -> ScriptedTransport:
        request = bench_live.REQUESTS[len(created)]
        transport = ScriptedTransport(_events_for(request))
        created.append(transport)
        return transport

    monkeypatch.setattr(bench_live, "get_live_model", get_live_model)
    code = cli.main(
        [
            "bench-live",
            "--provider",
            "fake:live",
            "--wav",
            str(wav_path),
            "--frame",
            str(frame_path),
            "--out-dir",
            str(isolated / "out"),
            "--timeout",
            "5",
        ]
    )

    assert code == 0
    expected_pcm, _rate = bench_live.read_wav(wav_path)
    assert len(created) == len(bench_live.REQUESTS)
    first, rest = created[0], created[1:]
    assert first.images == [frame]
    assert b"".join(first.audios) == expected_pcm
    assert first.texts == []
    for transport, request in zip(rest, bench_live.REQUESTS[1:], strict=True):
        assert transport.images == [frame]
        assert transport.audios == []
        assert transport.texts == [request.text]


def test_cli_bench_live_passes_frame_and_grounder_to_the_session(
    isolated: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    frame = b"\xff\xd8fake-jpeg"
    frame_path = isolated / "frame.jpg"
    frame_path.write_bytes(frame)
    provider = FakeProvider("fake:ground", ["10 20\n"])
    seen: list[str] = []
    captured: list[dict[str, Any]] = []

    class CapturingSession(LiveSession):
        def __init__(self, model: Any, **kwargs: Any) -> None:
            captured.append(kwargs)
            super().__init__(model, **kwargs)

    def fake_get_provider(spec: str) -> FakeProvider:
        seen.append(spec)
        return provider

    monkeypatch.setattr(bench_live, "get_provider", fake_get_provider)
    monkeypatch.setattr(bench_live, "LiveSession", CapturingSession)
    monkeypatch.setattr(
        bench_live, "get_live_model", lambda _spec, **_k: RespondingTransport(_replies())
    )
    code = cli.main(
        [
            "bench-live",
            "--provider",
            "fake:live",
            "--frame",
            str(frame_path),
            "--out-dir",
            str(isolated / "out"),
            "--timeout",
            "5",
        ]
    )

    assert code == 0
    assert len(captured) == len(bench_live.REQUESTS)
    grounder = captured[0]["grounder"]
    assert isinstance(grounder, ProviderGrounder)
    assert grounder.provider is provider
    assert seen == ["fake:live"]
    assert all(call["grounder"] is grounder for call in captured)
    assert all(call["latest_frame"]() == frame for call in captured)


def test_cli_bench_live_unknown_provider_is_a_failed_run(
    isolated: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    code = cli.main(
        [
            "bench-live",
            "--provider",
            "nope:x",
            "--runs",
            "1",
            "--timeout",
            "0.1",
            "--out-dir",
            str(isolated / "out"),
        ]
    )
    assert code == 1
    assert "not a live provider" in capsys.readouterr().out
