"""P4 continuous capture: background thread, change gate, ring buffer (offline)."""

from __future__ import annotations

import io
import threading
import time

from opendive.capture import CaptureTimeout, ContinuousCapturer, Frame, changed
from PIL import Image


def _frame(colour: tuple[int, int, int]) -> Frame:
    image = Image.new("RGB", (32, 32), colour)
    buffer = io.BytesIO()
    image.save(buffer, format="JPEG", quality=80)
    return Frame(jpeg=buffer.getvalue(), width=32, height=32, captured_at=time.time())


class ScriptedGrabber:
    def __init__(self, frames: list[Frame]) -> None:
        self.frames = list(frames)
        self.lock = threading.Lock()
        self.closed = False

    def grab(self) -> Frame:
        with self.lock:
            if not self.frames:
                raise CaptureTimeout("no more frames")
            return self.frames.pop(0)

    def close(self) -> None:
        self.closed = True


def test_change_gate_drops_static_frames() -> None:
    a = _frame((0, 0, 0))
    b = _frame((0, 0, 0))
    c = _frame((255, 255, 255))
    assert changed(None, a)
    assert not changed(a, b)
    assert changed(a, c)


def test_continuous_capturer_keeps_only_changed_frames() -> None:
    a = _frame((10, 10, 10))
    b = _frame((10, 10, 10))
    c = _frame((250, 250, 250))
    grabber = ScriptedGrabber([a, b, c])
    capturer = ContinuousCapturer(grabber, fps=50.0)
    capturer.start()
    deadline = time.time() + 3
    while capturer.stats["captured"] < 3 and time.time() < deadline:
        time.sleep(0.01)
    capturer.close()
    assert capturer.stats["captured"] == 3
    assert capturer.stats["changed"] == 2
    assert len(capturer.ring) == 2
    assert capturer.grab().jpeg == c.jpeg
    assert grabber.closed


def test_wait_newer_returns_the_newest_frame() -> None:
    grabber = ScriptedGrabber([_frame((1, 2, 3))])
    capturer = ContinuousCapturer(grabber, fps=50.0)
    capturer.start()
    frame = capturer.wait_newer(None, timeout_s=2.0)
    capturer.close()
    assert frame is not None
    assert frame.width == 32
