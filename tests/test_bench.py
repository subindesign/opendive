"""V2.6: the bench suite — grammar/loop run offline; provider via fake or a stub."""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator
from pathlib import Path

import pytest
from opendive import bench, config
from opendive.capture import Frame
from opendive.cli import main
from opendive.providers.base import Message


class SlowProvider:
    """A provider with a fixed delay before each delta (no network)."""

    def __init__(self, delays: list[float], *, empty: bool = False) -> None:
        self.name = "slow"
        self.delays = delays
        self.empty = empty
        self.calls = 0

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        del messages, max_tokens
        self.calls += 1
        if self.empty:
            return
        for index, delay in enumerate(self.delays):
            await asyncio.sleep(delay)
            yield "pong" if index == 0 else "!"


class FakeCapturer:
    def __init__(self) -> None:
        self.grabs = 0
        self.closed = False

    def grab(self) -> Frame:
        self.grabs += 1
        return Frame(jpeg=b"x" * 64, width=64, height=48, captured_at=0.0)

    def close(self) -> None:
        self.closed = True


@pytest.fixture
def isolated(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """No user config, no repo config; capture is stubbed out in CLI tests."""
    monkeypatch.setattr(config, "user_config_path", lambda: tmp_path / "config.toml")
    monkeypatch.setattr(config, "cwd_config_path", lambda: tmp_path / "opendive.toml")
    return tmp_path


def test_stats_of() -> None:
    stats = bench.Stats.of([10.0, 20.0, 30.0])
    assert stats.mean_ms == 20.0
    assert stats.min_ms == 10.0
    assert stats.max_ms == 30.0
    assert stats.n == 3
    with pytest.raises(bench.BenchError):
        bench.Stats.of([])


def test_format_stats_uses_microseconds_below_a_millisecond() -> None:
    fast = bench.format_stats("loop", bench.Stats(0.03, 0.02, 0.2, 4), "note")
    assert fast == "loop      mean 30.0 µs  min 20.0  max 200.0  n=4  note"
    slow = bench.format_stats("capture", bench.Stats(66.8, 52.1, 135.6, 10), "frame")
    assert slow == "capture   mean 66.8 ms  min 52.1  max 135.6  n=10  frame"


def test_measure_capture_times_a_capturer() -> None:
    capturer = FakeCapturer()
    result = bench.measure_capture(3, capturer)
    assert result.stats.n == 3
    assert result.width == 64 and result.height == 48
    assert result.jpeg_bytes == 64
    assert capturer.grabs == 3


def test_measure_capture_without_permission_raises(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(bench, "screen_recording_trusted", lambda: False)
    with pytest.raises(bench.BenchError, match="Screen Recording"):
        bench.measure_capture(1)


def test_measure_grammar_times_parse_and_gate() -> None:
    grammar = bench.measure_grammar(1, 1280, 800)
    assert grammar.loops == 200
    assert grammar.phrase_us > 0 and grammar.parse_us > 0
    assert grammar.gate_us is not None and grammar.gate_us > 0


def test_measure_loop_runs_dry_run_turns() -> None:
    stats = asyncio.run(bench.measure_loop(3))
    assert stats.n == 3
    assert 0 < stats.min_ms <= stats.mean_ms <= stats.max_ms


def test_measure_provider_times_ttft_and_total() -> None:
    provider = SlowProvider([0.02, 0.02])
    timing = asyncio.run(bench.measure_provider(provider, 2))
    assert timing.n == 2
    assert provider.calls == 2
    assert timing.ttft.mean_ms >= 15.0
    assert timing.total.mean_ms >= timing.ttft.mean_ms + 10.0


def test_measure_provider_refuses_an_empty_reply() -> None:
    with pytest.raises(bench.BenchError, match="no text"):
        asyncio.run(bench.measure_provider(SlowProvider([], empty=True), 1))


def test_bench_cli_without_screen_reports_the_offline_rows(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    del isolated
    monkeypatch.setattr(bench, "screen_recording_trusted", lambda: False)
    assert main(["bench", "--n", "1"]) == 0
    captured = capsys.readouterr()
    assert "capture   skipped" in captured.err
    assert "instant   mean" in captured.out and 'parse_phrase("scroll down")' in captured.out
    assert "loop      mean" in captured.out and "dry-run turn" in captured.out
    assert "provider" not in captured.out


def test_bench_cli_times_a_provider_from_a_fake_script(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(bench, "screen_recording_trusted", lambda: False)
    script = isolated / "replies.json"
    script.write_text(json.dumps(["pong\n", "pong\n"]), encoding="utf-8")
    code = main(["bench", "--n", "1", "--provider", f"fake:{script}", "--provider-n", "2"])
    assert code == 0
    out = capsys.readouterr().out
    line = next(row for row in out.splitlines() if row.startswith("provider"))
    assert "ttft mean" in line and "total mean" in line
    assert "n=2" in line and f"fake:{script}" in line


def test_bench_cli_provider_error_exits_nonzero(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    del isolated
    monkeypatch.setattr(bench, "screen_recording_trusted", lambda: False)
    assert main(["bench", "--n", "1", "--provider", "fake:no-such-script"]) == 1
    err = capsys.readouterr().err
    assert "bench: provider fake:no-such-script" in err


def test_bench_cli_provider_without_a_key_exits_nonzero(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    del isolated
    monkeypatch.setattr(bench, "screen_recording_trusted", lambda: False)
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    assert main(["bench", "--n", "1", "--provider", "openai:gpt-4o-mini"]) == 1
    assert "OPENAI_API_KEY is not set" in capsys.readouterr().err
