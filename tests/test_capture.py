"""M3: capture — downscale, JPEG encode, the change gate, the ring buffer."""

from __future__ import annotations

from typing import ClassVar

import pytest
from opendive.capture import Frame, RingBuffer, changed, downscale, encode_jpeg
from PIL import Image


def _frame(colour: int, size: tuple[int, int] = (80, 60)) -> Frame:
    image = Image.new("RGB", size, (colour, colour, colour))
    return Frame(jpeg=encode_jpeg(image), width=size[0], height=size[1], captured_at=0.0)


def test_downscale_keeps_aspect_ratio() -> None:
    image = Image.new("RGB", (2000, 1000), (10, 20, 30))
    assert downscale(image, 1280).size == (1280, 640)
    assert downscale(image, 5000).size == (2000, 1000)


def test_encode_jpeg_produces_jpeg_bytes() -> None:
    frame = _frame(10)
    assert frame.jpeg[:2] == b"\xff\xd8"
    assert len(frame.jpeg) > 10


def test_change_gate_ignores_identical_frames() -> None:
    assert changed(None, _frame(10)) is True
    assert changed(_frame(10), _frame(10)) is False
    assert changed(_frame(10), _frame(200)) is True


def test_ring_buffer_keeps_the_newest_frames() -> None:
    ring = RingBuffer(size=3)
    assert ring.latest() is None
    for i in range(5):
        ring.push(_frame(i * 40))
    latest = ring.latest()
    assert latest is not None
    assert len(ring) == 3


def test_screen_capturer_without_an_active_display_raises_capture_timeout(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """A sleeping display is 'no frame', not a crash: the run keeps going."""
    import mss
    import opendive.capture as capture

    class FakeMss:
        monitors: ClassVar[list[dict[str, int]]] = [{"left": 0, "top": 0, "width": 0, "height": 0}]

        def __enter__(self) -> FakeMss:
            return self

        def __exit__(self, *exc: object) -> None:
            return None

        def grab(self, monitor: object) -> object:
            raise AssertionError(f"grab called without a display: {monitor!r}")

    monkeypatch.setattr(mss, "MSS", FakeMss)
    import shutil

    monkeypatch.setattr(shutil, "which", lambda name: None)  # no screencapture CLI
    capturer = capture.ScreenCapturer()
    with pytest.raises(capture.CaptureTimeout, match="no active display"):
        capturer.grab()
