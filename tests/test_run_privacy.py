"""`opendive run` private mode: flags, masked frames, and the run_task frame guard."""

from __future__ import annotations

import contextlib
import io
import struct
import sys
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

import pytest
from opendive import ax, cli, config
from opendive.brain.loop import RunResult, run_task
from opendive.capture import CaptureTimeout, Frame, PrivacyBlocked
from opendive.providers.base import Message
from opendive.providers.fake import FakeProvider
from PIL import Image, ImageDraw

PRIVACY_APP = "com.example.App"
PRIVACY_BOX = "10,20,300,200"
BOX = (40, 20, 60, 38)  # a small box inside the 64x40 synthetic frames below


@pytest.fixture
def isolated(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """No user config, telemetry in a temp runs dir."""
    monkeypatch.setattr(config, "user_config_path", lambda: tmp_path / "config.toml")
    monkeypatch.setattr(config, "cwd_config_path", lambda: tmp_path / "opendive.toml")
    monkeypatch.setenv("OPENDIVE_RUNS_DIR", str(tmp_path / "runs"))
    return tmp_path


def _jpeg(rect: tuple[int, int, int, int] | None = None) -> bytes:
    image = Image.new("RGB", (64, 40), (0, 0, 0))
    if rect is not None:
        ImageDraw.Draw(image).rectangle(rect, fill=(255, 255, 255))
    out = io.BytesIO()
    image.save(out, format="JPEG", quality=95)
    return out.getvalue()


def _payload(*frames: bytes) -> bytes:
    return b"".join(struct.pack(">I", len(frame)) + frame for frame in frames)


def _stdin(monkeypatch: pytest.MonkeyPatch, payload: bytes) -> None:
    monkeypatch.setattr(sys, "stdin", io.TextIOWrapper(io.BytesIO(payload)))


class _FixedCapturer:
    def __init__(self, frame: Frame) -> None:
        self.frame = frame

    def grab(self) -> Frame:
        return self.frame

    def close(self) -> None:
        return None


class _NoStreamProvider:
    """Fails the test if the planner is asked to stream at all."""

    name = "none"

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        del messages, max_tokens
        raise AssertionError("the model must not see a leaking frame")
        yield ""  # pragma: no cover - makes this an async generator


class _RecordingProvider:
    def __init__(self, provider: FakeProvider) -> None:
        self.name = provider.name
        self._provider = provider
        self.seen: list[list[Message]] = []

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        self.seen.append(list(messages))
        return self._provider.stream(messages, max_tokens=max_tokens)


class _FakeLive:
    context = None
    should_stop = staticmethod(lambda: False)

    def execute(self, command: Any, frame: Any, should_stop: Any) -> bool:
        del command, frame, should_stop
        return True


class _FakeKill:
    def stop(self) -> None:
        return None


# ---------------------------------------------------------------- CLI flags


@pytest.mark.parametrize(
    "flags",
    [
        ["--privacy-app", PRIVACY_APP],
        ["--privacy-box", PRIVACY_BOX],
        ["--privacy-app", PRIVACY_APP, "--privacy-box", "10,20,300"],
        ["--privacy-app", PRIVACY_APP, "--privacy-box", "a,20,300,200"],
        ["--privacy-app", PRIVACY_APP, "--privacy-box", "300,20,300,200"],
        ["--privacy-app", PRIVACY_APP, "--privacy-box", "10,200,300,200"],
        ["--privacy-app", "", "--privacy-box", PRIVACY_BOX],
        ["--privacy-app", "x" * 201, "--privacy-box", PRIVACY_BOX],
    ],
)
def test_run_private_flags_are_validated_and_refused(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    flags: list[str],
) -> None:
    code = cli.main(["run", "--text", "t", "--provider", "fake:script", "--no-screen", *flags])
    assert code == 2
    assert capsys.readouterr().err.startswith("run: ")
    assert list((isolated / "runs").glob("run-*.jsonl")) == []


def test_private_run_without_a_masked_frame_source_refuses_whole_screen_capture(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def must_not_capture(*args: Any, **kwargs: Any) -> Any:
        del args, kwargs
        raise AssertionError("a private run must not construct ScreenCapturer")

    monkeypatch.setattr(cli, "ScreenCapturer", must_not_capture)
    code = cli.main(
        [
            "run",
            "--text",
            "t",
            "--provider",
            "fake:script",
            "--privacy-app",
            PRIVACY_APP,
            "--privacy-box",
            PRIVACY_BOX,
        ]
    )
    assert code == 2
    err = capsys.readouterr().err
    assert err.startswith("run: ")
    assert "frames-stdin" in err and "whole screen" in err
    assert list((isolated / "runs").glob("run-*.jsonl")) == []


def test_private_dry_run_accepts_no_screen_and_pins_the_element_table(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    seen: list[str | None] = []

    def fake_table(limit: int = ax.MAX_ELEMENTS, app: str | None = None) -> list[ax.Element]:
        del limit
        seen.append(app)
        return [ax.Element(1, "AXButton", "Send", 0, 0, 10, 10)]

    provider = FakeProvider("fake:privatetable", ['done "ok"\n'])

    def fake_get_provider(spec: str, **kwargs: Any) -> FakeProvider:
        del spec, kwargs
        return provider

    monkeypatch.setattr(ax, "element_table", fake_table)
    monkeypatch.setattr(cli, "get_provider", fake_get_provider)
    code = cli.main(
        [
            "run",
            "--text",
            "plan it",
            "--provider",
            "fake:privatetable",
            "--no-screen",
            "--elements",
            "--privacy-app",
            PRIVACY_APP,
            "--privacy-box",
            PRIVACY_BOX,
        ]
    )
    assert code == 0
    assert seen == [PRIVACY_APP]
    assert "plan it" in capsys.readouterr().out


# ------------------------------------------------------- live mode plumbing


def test_private_live_run_threads_privacy_to_make_live_and_run_task(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    make_calls: list[tuple[str, str | None, tuple[int, int, int, int] | None]] = []
    run_calls: list[dict[str, Any]] = []

    def fake_make_live(
        mode: str,
        decider: Any = None,
        *,
        privacy_app: str | None = None,
        privacy_box: tuple[int, int, int, int] | None = None,
    ) -> tuple[_FakeLive, _FakeKill]:
        del decider
        make_calls.append((mode, privacy_app, privacy_box))
        return _FakeLive(), _FakeKill()

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        run_calls.append({"task": task, **kwargs})
        return RunResult(task=task, provider="fake:script", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(cli, "make_live", fake_make_live)
    monkeypatch.setattr(cli, "acting", lambda *a, **k: contextlib.nullcontext())
    monkeypatch.setattr(cli, "run_task", fake_run_task)
    code = cli.main(
        [
            "run",
            "--text",
            "plan it",
            "--provider",
            "fake:script",
            "--no-screen",
            "--live",
            "--consent",
            "--privacy-app",
            PRIVACY_APP,
            "--privacy-box",
            PRIVACY_BOX,
        ]
    )
    assert code == 0
    capsys.readouterr()
    assert make_calls == [("drive", PRIVACY_APP, (10, 20, 300, 200))]
    assert len(run_calls) == 1
    kwargs = run_calls[0]
    assert kwargs["privacy_app"] == PRIVACY_APP
    assert kwargs["privacy_box"] == (10, 20, 300, 200)
    assert kwargs["mode"] == "drive"
    assert kwargs["capturer"] is None


def test_non_private_live_run_passes_no_privacy(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    make_calls: list[tuple[str, str | None, tuple[int, int, int, int] | None]] = []
    run_calls: list[dict[str, Any]] = []

    def fake_make_live(
        mode: str,
        decider: Any = None,
        *,
        privacy_app: str | None = None,
        privacy_box: tuple[int, int, int, int] | None = None,
    ) -> tuple[_FakeLive, _FakeKill]:
        del decider
        make_calls.append((mode, privacy_app, privacy_box))
        return _FakeLive(), _FakeKill()

    async def fake_run_task(task: str, **kwargs: Any) -> RunResult:
        run_calls.append({"task": task, **kwargs})
        return RunResult(task=task, provider="fake:script", turns=1, stop="done", dispatched=[])

    monkeypatch.setattr(cli, "make_live", fake_make_live)
    monkeypatch.setattr(cli, "acting", lambda *a, **k: contextlib.nullcontext())
    monkeypatch.setattr(cli, "run_task", fake_run_task)
    code = cli.main(
        [
            "run",
            "--text",
            "plan it",
            "--provider",
            "fake:script",
            "--no-screen",
            "--live",
            "--consent",
        ]
    )
    assert code == 0
    capsys.readouterr()
    assert make_calls == [("drive", None, None)]
    assert run_calls[0]["privacy_app"] is None
    assert run_calls[0]["privacy_box"] is None


# --------------------------------------------------------------- frames-stdin


def test_stdin_frames_inside_the_private_box_are_accepted(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    jpeg = _jpeg((44, 24, 56, 34))  # lit only inside BOX
    _stdin(monkeypatch, _payload(jpeg))
    capturer = cli.StdinFrameCapturer(privacy_box=BOX, first_frame_timeout_s=1.0)
    try:
        frame = capturer.grab()
    finally:
        capturer.close()
    assert frame.jpeg == jpeg
    assert (frame.width, frame.height) == (64, 40)
    assert frame.source == "client"


def test_stdin_frames_outside_the_private_box_are_never_returned(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    jpeg = _jpeg((0, 0, 63, 39))  # the whole frame is lit
    _stdin(monkeypatch, _payload(jpeg))
    capturer = cli.StdinFrameCapturer(privacy_box=BOX, first_frame_timeout_s=1.0)
    try:
        with pytest.raises(PrivacyBlocked):
            capturer.grab()
    finally:
        capturer.close()
    err = capsys.readouterr().err
    assert "run: frame shows content outside the private app" in err
    assert "refusing further frames" in err


def test_stdin_frames_without_a_privacy_box_are_not_filtered(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    jpeg = _jpeg((0, 0, 63, 39))
    _stdin(monkeypatch, _payload(jpeg))
    capturer = cli.StdinFrameCapturer(first_frame_timeout_s=1.0)
    try:
        frame = capturer.grab()
    finally:
        capturer.close()
    assert frame.jpeg == jpeg


def test_stdin_frames_eof_before_a_frame_times_out(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _stdin(monkeypatch, b"")
    capturer = cli.StdinFrameCapturer(first_frame_timeout_s=0.5)
    try:
        with pytest.raises(CaptureTimeout):
            capturer.grab()
    finally:
        capturer.close()


def test_run_frames_stdin_feeds_the_masked_frame_to_the_planner(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    jpeg = _jpeg((44, 24, 56, 34))
    _stdin(monkeypatch, _payload(jpeg))
    recording = _RecordingProvider(FakeProvider("fake:privatestdin", ['done "ok"\n']))

    def fake_get_provider(spec: str, **kwargs: Any) -> _RecordingProvider:
        del spec, kwargs
        return recording

    monkeypatch.setattr(cli, "get_provider", fake_get_provider)
    code = cli.main(
        [
            "run",
            "--text",
            "plan it",
            "--provider",
            "fake:privatestdin",
            "--frames-stdin",
            "--privacy-app",
            PRIVACY_APP,
            "--privacy-box",
            "40,20,60,38",
        ]
    )
    assert code == 0
    assert "screen frames from the app (stdin)" in capsys.readouterr().err
    assert len(recording.seen) == 1
    assert recording.seen[0][-1].images == (jpeg,)


def test_run_frames_stdin_leak_stops_the_run_before_the_model(
    isolated: Path,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _stdin(monkeypatch, _payload(_jpeg((0, 0, 63, 39))))
    provider = _NoStreamProvider()

    def fake_get_provider(spec: str, **kwargs: Any) -> _NoStreamProvider:
        del spec, kwargs
        return provider

    monkeypatch.setattr(cli, "get_provider", fake_get_provider)
    code = cli.main(
        [
            "run",
            "--text",
            "plan it",
            "--provider",
            "fake:leak",
            "--frames-stdin",
            "--privacy-app",
            PRIVACY_APP,
            "--privacy-box",
            "40,20,60,38",
        ]
    )
    captured = capsys.readouterr()
    assert code == 1
    assert "stop: privacy" in captured.out
    assert "frame shows content outside the private app" in captured.err
    assert list((isolated / "runs").glob("run-*.jsonl"))  # telemetry still closed the run


# ------------------------------------------------------------- run_task guard


@pytest.mark.asyncio
async def test_run_task_refuses_a_leaking_frame_when_given_a_privacy_box(
    capsys: pytest.CaptureFixture[str],
) -> None:
    frame = Frame(jpeg=_jpeg((0, 0, 63, 39)), width=64, height=40, captured_at=0.0)
    result = await run_task(
        "t",
        provider=_NoStreamProvider(),
        emit=lambda _: None,
        capturer=_FixedCapturer(frame),
        privacy_box=BOX,
    )
    assert result.stop == "privacy"
    assert result.turns == 1
    assert result.dispatched == []
    assert "refusing to continue" in capsys.readouterr().err


@pytest.mark.asyncio
async def test_run_task_accepts_a_frame_lit_only_inside_the_privacy_box() -> None:
    frame = Frame(jpeg=_jpeg((44, 24, 56, 34)), width=64, height=40, captured_at=0.0)
    provider = FakeProvider("fake:privateok", ['done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        capturer=_FixedCapturer(frame),
        privacy_box=BOX,
    )
    assert result.stop == "done"
    assert result.turns == 1
