"""Live frames pushed from the app over stdin (length-prefixed JPEG)."""

from __future__ import annotations

import asyncio
import io
import struct
import sys

import pytest
from opendive import cli
from opendive.capture import CaptureTimeout, Frame

# SOI, SOF0 (length 0x11), precision 8, height 0x0048, width 0x0080, 3 components
SOF = b"\xff\xc0\x00\x11\x08\x00\x48\x00\x80\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01"
JPEG = b"\xff\xd8" + SOF + b"\x00" * 20


def test_jpeg_size_reads_the_sof_marker() -> None:
    assert cli.jpeg_size(JPEG) == (128, 72)
    assert cli.jpeg_size(b"not a jpeg") is None


class FakeModel:
    def __init__(self) -> None:
        self.images: list[bytes] = []

    async def send_image(self, jpeg: bytes) -> None:
        self.images.append(jpeg)


class FakeSession:
    frame_size: tuple[int, int] | None = None


@pytest.mark.asyncio
async def test_stdin_frames_are_sent_and_set_the_frame_size(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    payload = struct.pack(">I", len(JPEG)) + JPEG
    monkeypatch.setattr(sys, "stdin", io.TextIOWrapper(io.BytesIO(payload)))
    model = FakeModel()
    session = FakeSession()
    latest: list[object] = [None]
    task = asyncio.create_task(cli._pump_stdin_frames(model, latest, session))
    for _ in range(50):
        if model.images:
            break
        await asyncio.sleep(0.02)
    task.cancel()
    assert model.images == [JPEG]
    assert session.frame_size == (128, 72)
    assert isinstance(latest[0], Frame) and latest[0].width == 128


def test_a_stdin_frame_length_over_the_bound_is_refused(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    payload = struct.pack(">I", cli.MAX_FRAME_BYTES + 1)
    monkeypatch.setattr(sys, "stdin", io.TextIOWrapper(io.BytesIO(payload)))
    capturer = cli.StdinFrameCapturer(first_frame_timeout_s=6.0)
    with pytest.raises(CaptureTimeout, match="no frame from stdin"):
        capturer.grab()
    assert "larger than" in capsys.readouterr().err


@pytest.mark.asyncio
async def test_the_live_stdin_pump_refuses_an_over_bound_frame(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    payload = struct.pack(">I", cli.MAX_FRAME_BYTES + 1)
    monkeypatch.setattr(sys, "stdin", io.TextIOWrapper(io.BytesIO(payload)))
    model = FakeModel()
    session = FakeSession()
    await asyncio.wait_for(cli._pump_stdin_frames(model, None, session), 2)
    assert model.images == []
    assert "larger than" in capsys.readouterr().err
