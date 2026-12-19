"""A2: the `opendive live` command drives a fake live transport end to end."""

from __future__ import annotations

import asyncio
import contextlib
import io
import struct
import sys
import time
import types
from collections.abc import AsyncIterator
from types import SimpleNamespace
from typing import Any, Literal, cast

import pytest
from opendive import ax, cli
from opendive.live.core import LiveModel, LiveSession, TextDelta, ToolCall
from opendive.live.fake import FakeLiveModel
from opendive.live.resolve import ProviderGrounder
from opendive.providers import ProviderError
from opendive.providers.fake import FakeProvider
from PIL import Image, ImageDraw

PRIVACY_APP = "com.example.App"
PRIVACY_BOX = "10,20,300,200"


class FakeTransport(FakeLiveModel):
    def __init__(self) -> None:
        super().__init__([TextDelta("hello"), ToolCall("c1", "say", {"text": "hi"})])
        self.opened = 0
        self.closed = 0
        self.images: list[bytes] = []
        self.texts: list[str] = []

    async def open(self) -> None:
        self.opened += 1

    async def send_image(self, jpeg: bytes) -> None:
        self.images.append(jpeg)

    async def send_audio(self, pcm16: bytes) -> None:
        del pcm16

    async def send_text(self, text: str) -> None:
        self.texts.append(text)

    async def close(self) -> None:
        self.closed += 1


def test_live_cli_runs_a_fake_transport(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    transport = FakeTransport()
    monkeypatch.setattr("opendive.live.get_live_model", lambda spec, **_: transport)
    code = cli.main(
        [
            "live",
            "--provider",
            "gemini-live:fake",
            "--prompt",
            "what is on screen?",
            "--no-screen",
            "--seconds",
            "5",
        ]
    )
    out = capsys.readouterr().out
    assert code == 0
    assert "hello" in out
    assert "hi" in out
    assert transport.opened == 1
    assert transport.closed == 1
    assert transport.texts == ["what is on screen?"]
    assert transport.results == [("c1", "said")]


def test_live_cli_needs_a_live_provider(capsys: pytest.CaptureFixture[str]) -> None:
    code = cli.main(["live", "--provider", "nope:x", "--no-screen", "--seconds", "1"])
    assert code == 2
    assert "not a live provider" in capsys.readouterr().err


def test_live_cli_passes_the_latest_frame_and_a_grounder(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    transport = FakeTransport()
    captured: dict[str, Any] = {}
    provider = FakeProvider("fake:ground", ["10 20\n"])

    class CapturingSession(LiveSession):
        def __init__(self, model: LiveModel, **kwargs: Any) -> None:
            captured.update(kwargs)
            super().__init__(model, **kwargs)

    def fake_get_provider(spec: str, **kwargs: Any) -> FakeProvider:
        del spec, kwargs
        return provider

    monkeypatch.setattr("opendive.live.get_live_model", lambda spec, **_: transport)
    monkeypatch.setattr("opendive.live.LiveSession", CapturingSession)
    monkeypatch.setattr(cli, "get_provider", fake_get_provider)
    code = cli.main(["live", "--provider", "gemini-live:fake", "--no-screen", "--seconds", "5"])
    assert code == 0
    latest_frame = captured["latest_frame"]
    assert callable(latest_frame)
    assert latest_frame() is None  # no frames with --no-screen
    grounder = captured["grounder"]
    assert isinstance(grounder, ProviderGrounder)
    assert grounder.provider is provider


def test_live_grounder_falls_back_to_the_users_provider(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider = FakeProvider("fake:user", [])
    seen: list[str] = []

    def fake_get_provider(spec: str, **kwargs: Any) -> FakeProvider:
        del kwargs
        seen.append(spec)
        if spec.startswith("gemini-interactions:"):
            raise ValueError("unknown provider vendor")
        return provider

    monkeypatch.setattr(cli, "get_provider", fake_get_provider)
    monkeypatch.setattr(cli, "_explicit_provider", lambda args=None: "fake:user")
    grounder = cli._live_grounder("gemini-interactions:m")
    assert isinstance(grounder, ProviderGrounder)
    assert grounder.provider is provider
    assert seen == ["gemini-interactions:m", "fake:user"]


def test_live_grounder_is_none_when_no_provider_is_usable(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def refuse(spec: str, **kwargs: Any) -> FakeProvider:
        del spec, kwargs
        raise ProviderError("no key")

    monkeypatch.setattr(cli, "get_provider", refuse)
    monkeypatch.setattr(cli, "_explicit_provider", lambda args=None: None)
    assert cli._live_grounder("gemini-live:m") is None


# ------------------------------------------------------------ private mode


@pytest.mark.parametrize(
    "flags",
    [
        ["--privacy-app", PRIVACY_APP],
        ["--privacy-box", PRIVACY_BOX],
        ["--privacy-app", PRIVACY_APP, "--privacy-box", "10,20,300"],
        ["--privacy-app", PRIVACY_APP, "--privacy-box", "a,20,300,200"],
        ["--privacy-app", PRIVACY_APP, "--privacy-box", "10.5,20,300,200"],
        ["--privacy-app", PRIVACY_APP, "--privacy-box=-1,20,300,200"],
        ["--privacy-app", PRIVACY_APP, "--privacy-box", "300,20,300,200"],
        ["--privacy-app", PRIVACY_APP, "--privacy-box", "10,200,300,200"],
        ["--privacy-app", "", "--privacy-box", PRIVACY_BOX],
        ["--privacy-app", "x" * 201, "--privacy-box", PRIVACY_BOX],
    ],
)
def test_private_flags_are_validated_and_refused(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], flags: list[str]
) -> None:
    calls: list[str] = []

    def fake_live_model(spec: str, **_: Any) -> FakeTransport:
        calls.append(spec)
        return FakeTransport()

    monkeypatch.setattr("opendive.live.get_live_model", fake_live_model)
    code = cli.main(
        ["live", "--provider", "gemini-live:fake", "--no-screen", "--seconds", "1", *flags]
    )
    assert code == 2
    assert capsys.readouterr().err.startswith("live: ")
    assert calls == []


def test_private_live_without_stdin_frames_refuses_whole_screen_capture(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    calls: list[str] = []

    def fake_live_model(spec: str, **_: Any) -> FakeTransport:
        calls.append(spec)
        return FakeTransport()

    monkeypatch.setattr("opendive.live.get_live_model", fake_live_model)
    code = cli.main(
        [
            "live",
            "--provider",
            "gemini-live:fake",
            "--seconds",
            "1",
            "--privacy-app",
            PRIVACY_APP,
            "--privacy-box",
            PRIVACY_BOX,
        ]
    )
    assert code == 2
    err = capsys.readouterr().err
    assert "frames-stdin" in err and "whole screen" in err
    assert calls == []


def test_private_live_reads_context_and_elements_from_the_target_app(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    transport = FakeTransport()
    captured: dict[str, Any] = {}
    seen: dict[str, list[str | None]] = {"context": [], "elements": []}

    class CapturingSession(LiveSession):
        def __init__(self, model: LiveModel, **kwargs: Any) -> None:
            captured.update(kwargs)
            super().__init__(model, **kwargs)

    def fake_context(app: str | None = None) -> str | None:
        seen["context"].append(app)
        return "AXTextArea Message" if app else "AXButton Front"

    def fake_elements(limit: int = 40, app: str | None = None) -> list[Any]:
        del limit
        seen["elements"].append(app)
        return []

    monkeypatch.setattr("opendive.live.get_live_model", lambda spec, **_: transport)
    monkeypatch.setattr("opendive.live.LiveSession", CapturingSession)
    monkeypatch.setattr(cli, "focused_context", fake_context)
    monkeypatch.setattr(cli, "element_table", fake_elements)
    code = cli.main(
        [
            "live",
            "--provider",
            "gemini-live:fake",
            "--no-screen",
            "--seconds",
            "5",
            "--privacy-app",
            PRIVACY_APP,
            "--privacy-box",
            PRIVACY_BOX,
        ]
    )
    assert code == 0
    assert captured["context"]() == "AXTextArea Message"
    assert seen["context"] == [PRIVACY_APP]
    assert captured["elements"]() == []
    assert seen["elements"] == [PRIVACY_APP]


def test_non_private_live_keeps_the_frontmost_context_and_no_element_override(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    transport = FakeTransport()
    captured: dict[str, Any] = {}

    class CapturingSession(LiveSession):
        def __init__(self, model: LiveModel, **kwargs: Any) -> None:
            captured.update(kwargs)
            super().__init__(model, **kwargs)

    monkeypatch.setattr("opendive.live.get_live_model", lambda spec, **_: transport)
    monkeypatch.setattr("opendive.live.LiveSession", CapturingSession)
    code = cli.main(["live", "--provider", "gemini-live:fake", "--no-screen", "--seconds", "5"])
    assert code == 0
    assert captured["context"] is ax.focused_context
    assert captured["elements"] is None


def test_private_live_passes_privacy_to_make_live_and_uses_its_context(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    transport = FakeTransport()
    captured: dict[str, Any] = {}
    calls: list[tuple[str, str | None, tuple[int, int, int, int] | None]] = []

    def app_context() -> str:
        return "AXTextArea Message"

    class CapturingSession(LiveSession):
        def __init__(self, model: LiveModel, **kwargs: Any) -> None:
            captured.update(kwargs)
            super().__init__(model, **kwargs)

    class FakeLive:
        context = staticmethod(app_context)
        should_stop = staticmethod(lambda: False)

        def execute(self, command: Any, frame: Any, should_stop: Any) -> bool:
            del command, frame, should_stop
            return True

    class FakeKill:
        def stop(self) -> None:
            pass

    def fake_make_live(
        mode: str,
        decider: Any = None,
        *,
        privacy_app: str | None = None,
        privacy_box: tuple[int, int, int, int] | None = None,
    ) -> tuple[FakeLive, FakeKill]:
        del decider
        calls.append((mode, privacy_app, privacy_box))
        return FakeLive(), FakeKill()

    monkeypatch.setattr("opendive.live.get_live_model", lambda spec, **_: transport)
    monkeypatch.setattr("opendive.live.LiveSession", CapturingSession)
    monkeypatch.setattr(cli, "make_live", fake_make_live)
    monkeypatch.setattr(cli, "acting", lambda *a, **k: contextlib.nullcontext())
    monkeypatch.setattr(cli, "load_config", lambda *a, **k: SimpleNamespace(data_dir=str(tmp_path)))
    code = cli.main(
        [
            "live",
            "--provider",
            "gemini-live:fake",
            "--no-screen",
            "--seconds",
            "5",
            "--live",
            "--privacy-app",
            PRIVACY_APP,
            "--privacy-box",
            PRIVACY_BOX,
        ]
    )
    assert code == 0
    assert calls == [("drive", PRIVACY_APP, (10, 20, 300, 200))]
    assert captured["context"] is not None
    assert captured["context"]() == "AXTextArea Message"
    assert captured["elements"] is not None


def _jpeg(rect: tuple[int, int, int, int] | None) -> bytes:
    image = Image.new("RGB", (64, 40), (0, 0, 0))
    if rect is not None:
        ImageDraw.Draw(image).rectangle(rect, fill=(255, 255, 255))
    out = io.BytesIO()
    image.save(out, format="JPEG", quality=95)
    return out.getvalue()


class _FrameModel:
    def __init__(self) -> None:
        self.images: list[bytes] = []

    async def send_image(self, jpeg: bytes) -> None:
        self.images.append(jpeg)


@pytest.mark.asyncio
async def test_private_stdin_frames_outside_the_box_are_never_sent(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    jpeg = _jpeg((0, 0, 63, 39))  # the whole frame is lit
    payload = struct.pack(">I", len(jpeg)) + jpeg
    monkeypatch.setattr(sys, "stdin", io.TextIOWrapper(io.BytesIO(payload)))
    model = _FrameModel()
    session = SimpleNamespace(frame_size=None)
    latest: list[Any] = [None]
    await asyncio.wait_for(
        cli._pump_stdin_frames(model, latest, session, privacy_box=(40, 20, 60, 38)), 2
    )
    assert model.images == []
    assert latest[0] is None
    assert "outside the private app" in capsys.readouterr().err


@pytest.mark.asyncio
async def test_private_stdin_frames_inside_the_box_are_sent(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    jpeg = _jpeg((44, 24, 56, 34))  # lit only inside the target box
    payload = struct.pack(">I", len(jpeg)) + jpeg
    monkeypatch.setattr(sys, "stdin", io.TextIOWrapper(io.BytesIO(payload)))
    model = _FrameModel()
    session = SimpleNamespace(frame_size=None)
    latest: list[Any] = [None]
    task = asyncio.create_task(
        cli._pump_stdin_frames(model, latest, session, privacy_box=(40, 20, 60, 38))
    )
    for _ in range(100):
        if model.images:
            break
        await asyncio.sleep(0.02)
    task.cancel()
    assert model.images == [jpeg]
    assert session.frame_size == (64, 40)
    assert latest[0] is not None


@pytest.mark.asyncio
async def test_pump_frames_stops_sending_when_kill_switches_on() -> None:
    from opendive.capture import Frame

    stop = {"flag": False}

    class CountingCapturer:
        grabs = 0

        def grab(self) -> Frame:
            self.grabs += 1
            return Frame(jpeg=b"jpeg", width=8, height=8, captured_at=0.0)

        def close(self) -> None:
            return None

    class Model:
        def __init__(self) -> None:
            self.images: list[bytes] = []

        async def send_image(self, jpeg: bytes) -> None:
            self.images.append(jpeg)
            if len(self.images) >= 2:
                stop["flag"] = True

    model = Model()
    await asyncio.wait_for(
        cli._pump_frames(
            model,
            CountingCapturer(),
            1000.0,
            None,
            should_stop=lambda: stop["flag"],
        ),
        2,
    )
    await asyncio.sleep(0.05)
    assert len(model.images) == 2
    assert stop["flag"] is True


@pytest.mark.asyncio
async def test_pump_audio_stops_when_kill_switches_on(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    stop = {"flag": False}
    fake = types.ModuleType("sounddevice")

    class RawInputStream:
        def __init__(self, **kwargs: Any) -> None:
            self._callback = kwargs["callback"]

        def __enter__(self) -> RawInputStream:
            self._callback(b"\x01\x02", 1, None, None)
            return self

        def __exit__(self, *args: Any) -> Literal[False]:
            return False

    cast(Any, fake).RawInputStream = RawInputStream
    monkeypatch.setitem(sys.modules, "sounddevice", fake)

    class Model:
        def __init__(self) -> None:
            self.audio: list[bytes] = []

        async def send_audio(self, pcm16: bytes) -> None:
            self.audio.append(pcm16)
            stop["flag"] = True

    model = Model()
    await asyncio.wait_for(cli._pump_audio(model, 16000, should_stop=lambda: stop["flag"]), 2)
    assert model.audio == [b"\x01\x02"]


class _BlockingTransport(FakeTransport):
    def __init__(self) -> None:
        super().__init__()
        self.closed_count = 0

    async def events(self) -> AsyncIterator[Any]:
        while True:
            await asyncio.sleep(1.0)
            yield TextDelta("tick")

    async def close(self) -> None:
        self.closed_count += 1
        await super().close()


def test_live_kill_switch_ends_the_session_without_waiting_for_seconds(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Any
) -> None:
    transport = _BlockingTransport()

    class FakeLive:
        context = None

        def should_stop(self) -> bool:
            return False

        def execute(self, command: Any, frame: Any, should_stop: Any) -> bool:
            del command, frame, should_stop
            return True

    class TriggeredKill:
        triggered = True

        def stop(self) -> None:
            pass

    def fake_make_live(
        mode: str,
        decider: Any = None,
        *,
        privacy_app: str | None = None,
        privacy_box: tuple[int, int, int, int] | None = None,
    ) -> tuple[FakeLive, TriggeredKill]:
        del mode, decider, privacy_app, privacy_box
        return FakeLive(), TriggeredKill()

    monkeypatch.setattr("opendive.live.get_live_model", lambda spec, **_: transport)
    monkeypatch.setattr(cli, "make_live", fake_make_live)
    monkeypatch.setattr(cli, "acting", lambda *a, **k: contextlib.nullcontext())
    monkeypatch.setattr(cli, "load_config", lambda *a, **k: SimpleNamespace(data_dir=str(tmp_path)))
    started = time.monotonic()
    code = cli.main(
        [
            "live",
            "--provider",
            "gemini-live:fake",
            "--no-screen",
            "--seconds",
            "30",
            "--live",
        ]
    )
    elapsed = time.monotonic() - started
    assert code == 0
    assert elapsed < 3.0, "Esc x2 must end the session, not wait out --seconds"
    assert transport.closed_count == 1
