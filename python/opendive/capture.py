"""Screen capture: grab the main display, downscale, encode JPEG, change-gate."""

from __future__ import annotations

import contextlib
import io
import os
import shutil
import subprocess
import tempfile
import threading
import time
from collections import deque
from dataclasses import dataclass
from typing import Protocol

import mss
from PIL import Image

from .macos import Quartz

THUMB = (64, 64)
GRAB_TIMEOUT_S = 4.0


class CaptureTimeout(RuntimeError):
    """The screen grab did not finish in time (usually a permission prompt)."""


class PrivacyBlocked(RuntimeError):
    """A private run's frame source showed content outside the target app."""


class Capturer(Protocol):
    """What the loop needs from a screen source: the newest frame, or raise."""

    def grab(self) -> Frame: ...

    def close(self) -> None: ...


@dataclass(frozen=True)
class Frame:
    """One screenshot: JPEG bytes, size in pixels, and when it was taken.

    `source` says where it came from: `"screen"` (the brain's own grab) or
    `"client"` (a frame the app streamed over the protocol).
    """

    jpeg: bytes
    width: int
    height: int
    captured_at: float
    source: str = "screen"


def screen_recording_trusted() -> bool:
    """True when this process may read the screen (macOS Screen Recording)."""
    if Quartz is None:
        return False
    return bool(Quartz.CGPreflightScreenCaptureAccess())


def display_size() -> tuple[int, int]:
    """Main display size in points (the coordinate space of mouse events)."""
    if Quartz is None:
        return (0, 0)
    bounds = Quartz.CGDisplayBounds(Quartz.CGMainDisplayID())
    return int(bounds.size.width), int(bounds.size.height)


def encode_jpeg(image: Image.Image, quality: int = 70) -> bytes:
    buffer = io.BytesIO()
    image.save(buffer, format="JPEG", quality=quality)
    return buffer.getvalue()


def downscale(image: Image.Image, max_edge: int) -> Image.Image:
    width, height = image.size
    longest = max(width, height)
    if max_edge <= 0 or longest <= max_edge:
        return image
    scale = max_edge / longest
    size = (max(1, round(width * scale)), max(1, round(height * scale)))
    return image.resize(size)


class ScreenCapturer:
    """Grabs the main display: downscaled to `max_edge`, JPEG at `jpeg_quality`."""

    def __init__(
        self, *, max_edge: int = 1280, jpeg_quality: int = 70, timeout_s: float = GRAB_TIMEOUT_S
    ) -> None:
        self.max_edge = max_edge
        self.jpeg_quality = jpeg_quality
        self.timeout_s = timeout_s

    def grab(self) -> Frame:
        """Grab on a worker thread: a missing Screen Recording grant makes the
        macOS call block (ScreenCaptureKit waits on a permission prompt), so a
        grab never gets to hang the loop."""
        result: list[Frame] = []
        failure: list[BaseException] = []

        def work() -> None:
            try:
                result.append(self._grab_once())
            except BaseException as exc:
                failure.append(exc)

        worker = threading.Thread(target=work, name="opendive-grab", daemon=True)
        worker.start()
        worker.join(self.timeout_s)
        if worker.is_alive():
            raise CaptureTimeout(f"screen grab took longer than {self.timeout_s}s")
        if failure:
            raise failure[0]
        if not result:
            raise CaptureTimeout("screen grab returned nothing")
        return result[0]

    def _grab_once(self) -> Frame:
        """One grab: the `screencapture` CLI when it exists, else mss.

        mss can take tens of seconds on a big display (a full-screen video,
        a 4K panel) — longer than the grab timeout — while `screencapture`
        returns in a fraction of a second; so the CLI goes first.
        """
        tool = shutil.which("screencapture")
        if tool is not None:
            frame = self._grab_with_cli(tool)
            if frame is not None:
                return frame
        return self._grab_with_mss()

    def _grab_with_cli(self, tool: str) -> Frame | None:
        """`screencapture -x -m -t jpg <file>`; None when it did not produce a picture."""
        handle, path = tempfile.mkstemp(prefix="opendive-shot-", suffix=".jpg")
        os.close(handle)
        try:
            done = subprocess.run(
                [tool, "-x", "-m", "-t", "jpg", path],
                capture_output=True,
                timeout=max(1.0, self.timeout_s - 0.5),
                check=False,
            )
            if done.returncode != 0 or os.path.getsize(path) == 0:
                return None
            with Image.open(path) as shot:
                image = downscale(shot.convert("RGB"), self.max_edge)
            return Frame(
                jpeg=encode_jpeg(image, self.jpeg_quality),
                width=image.width,
                height=image.height,
                captured_at=time.time(),
            )
        except (OSError, subprocess.SubprocessError):
            return None
        finally:
            with contextlib.suppress(OSError):
                os.unlink(path)

    def _grab_with_mss(self) -> Frame:
        with mss.MSS() as sct:
            monitors = sct.monitors
            # No active display (a Mac with its display asleep):
            # there is no frame to grab — the loop's `CaptureTimeout`
            # path lets the run continue without a screenshot.
            if len(monitors) < 2 or monitors[1].get("width", 0) <= 0:
                raise CaptureTimeout("no active display to capture")
            shot = sct.grab(monitors[1])
        image = Image.frombytes("RGB", shot.size, shot.rgb)
        image = downscale(image, self.max_edge)
        return Frame(
            jpeg=encode_jpeg(image, self.jpeg_quality),
            width=image.width,
            height=image.height,
            captured_at=time.time(),
        )

    def close(self) -> None:
        return None


def thumbnail(frame: Frame, size: tuple[int, int] = THUMB) -> bytes:
    """A tiny greyscale thumbnail, for the change gate."""
    with Image.open(io.BytesIO(frame.jpeg)) as image:
        return image.convert("L").resize(size).tobytes()


def changed(prev: Frame | None, cur: Frame, *, threshold: float = 1.5) -> bool:
    """True when the frames differ by at least `threshold` (mean abs diff, 0-255)."""
    if prev is None:
        return True
    a = thumbnail(prev)
    b = thumbnail(cur)
    diff = sum(abs(x - y) for x, y in zip(a, b, strict=True)) / len(a)
    return diff >= threshold


class RingBuffer:
    """The newest frames, a few of them, for the loop to pick from."""

    def __init__(self, size: int = 8) -> None:
        self._frames: deque[Frame] = deque(maxlen=size)

    def push(self, frame: Frame) -> None:
        self._frames.append(frame)

    def latest(self) -> Frame | None:
        return self._frames[-1] if self._frames else None

    def __len__(self) -> int:
        return len(self._frames)


class ContinuousCapturer:
    """Background capture thread: grab at `fps`, keep only changed frames.

    The loop's `grab()` returns the newest frame in the ring (the same one
    until the screen changes); `stats` counts captured and changed frames so
    tests and `--fps` runs can see the change gate at work.
    """

    def __init__(
        self,
        grabber: Capturer,
        *,
        fps: float = 2.0,
        threshold: float = 1.5,
        ring_size: int = 8,
    ) -> None:
        self.grabber = grabber
        self.fps = max(0.5, fps)
        self.threshold = threshold
        self.ring = RingBuffer(ring_size)
        self.stats = {"captured": 0, "changed": 0, "errors": 0}
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._thread = threading.Thread(target=self._loop, name="opendive-capture", daemon=True)

    def start(self) -> None:
        self._thread.start()

    def _loop(self) -> None:
        period = 1.0 / self.fps
        previous: Frame | None = None
        while not self._stop.is_set():
            started = time.monotonic()
            try:
                frame = self.grabber.grab()
            except Exception:
                with self._lock:
                    self.stats["errors"] += 1
                self._stop.wait(period)
                continue
            with self._lock:
                self.stats["captured"] += 1
            if changed(previous, frame, threshold=self.threshold):
                with self._lock:
                    self.ring.push(frame)
                    self.stats["changed"] += 1
                previous = frame
            delay = period - (time.monotonic() - started)
            self._stop.wait(max(0.0, delay))

    def grab(self) -> Frame:
        with self._lock:
            frame = self.ring.latest()
        if frame is None:  # the first grab arrives a beat after start()
            frame = self.wait_newer(None, timeout_s=3.0)
        if frame is None:
            raise CaptureTimeout("no changed frame captured yet")
        return frame

    def newest(self) -> Frame | None:
        """The newest changed frame from the background thread (None before the first).

        The pointer lane reads this each tick: non-blocking and never raises.
        """
        with self._lock:
            return self.ring.latest()

    def wait_newer(self, after: float | None, timeout_s: float = 2.0) -> Frame | None:
        """Wait for a frame captured after `after` (or any frame if None)."""
        deadline = time.monotonic() + timeout_s
        while True:
            with self._lock:
                frame = self.ring.latest()
            if frame is not None and (after is None or frame.captured_at > after):
                return frame
            if time.monotonic() >= deadline:
                return frame
            time.sleep(0.05)

    def close(self) -> None:
        self._stop.set()
        self._thread.join(timeout=2.0)
        self.grabber.close()
