"""P9: the frame privacy guard (lit_outside / FrameGuard) on synthetic frames."""

from __future__ import annotations

import time
from io import BytesIO

import pytest
from opendive import privacy
from PIL import Image, ImageDraw

BOX = (16, 16, 48, 48)
RECT = [16, 16, 32, 32]


def frame(draw: object = None) -> bytes:
    """A 64x64 JPEG, black unless `draw(ImageDraw)` paints on it."""
    image = Image.new("RGB", (64, 64), "black")
    if draw is not None:
        assert callable(draw)
        draw(ImageDraw.Draw(image))
    out = BytesIO()
    image.save(out, format="JPEG", quality=95)
    return out.getvalue()


def paint_box_white(d: ImageDraw.ImageDraw) -> None:
    d.rectangle((16, 16, 47, 47), fill="white")


def paint_all_white(d: ImageDraw.ImageDraw) -> None:
    d.rectangle((0, 0, 63, 63), fill="white")


def test_lit_outside_measures_lit_pixels_outside_the_box() -> None:
    assert privacy.lit_outside(frame(), BOX) == 0.0
    contained = privacy.lit_outside(frame(paint_box_white), BOX)
    assert contained < privacy.MAX_LIT_OUTSIDE
    leaked = privacy.lit_outside(frame(paint_all_white), BOX)
    assert leaked > 0.5


def test_check_refuses_a_frame_that_leaks_outside_the_box() -> None:
    privacy.check(frame(paint_box_white), BOX)
    with pytest.raises(RuntimeError):
        privacy.check(frame(paint_all_white), BOX)


def test_box_around_adds_window_chrome_margins() -> None:
    assert privacy.box_around([(10, 20, 30, 40)]) == (-50, -60, 100, 140)
    assert privacy.box_around([(0, 0, 10, 10), (50, 50, 10, 10)], 5, 5) == (-5, -5, 65, 65)


def test_lit_outside_rects_matches_inside_the_union() -> None:
    assert privacy.lit_outside_rects(frame(), [RECT]) == 0.0
    assert privacy.lit_outside_rects(frame(paint_box_white), [RECT]) < 0.01
    assert privacy.lit_outside_rects(frame(paint_all_white), [RECT]) > 0.5


def test_frame_guard_fails_closed_without_rects() -> None:
    guard = privacy.FrameGuard()
    assert guard(frame(paint_box_white)) is False
    assert guard.unknown == (64, 64)
    assert guard.held == 1
    assert guard.tripped is None


def test_frame_guard_passes_the_target_and_trips_on_a_leak() -> None:
    guard = privacy.FrameGuard(rects=[RECT], size=(64, 64))
    assert guard(frame(paint_box_white)) is True
    assert guard.passed == 1 and guard.tripped is None
    assert guard(frame(paint_all_white)) is False
    assert guard.tripped is not None and "lit outside" in guard.tripped
    assert guard.blocked == 1
    # Every later frame is refused, even a good one: the guard stays tripped.
    assert guard(frame(paint_box_white)) is False
    assert guard.blocked == 2


def test_frame_guard_learns_rects_for_a_new_frame_size() -> None:
    guard = privacy.FrameGuard()
    good = frame(paint_box_white)
    assert guard(frame(paint_box_white)) is False
    guard.learn([64, 64], [RECT])
    assert guard.unknown is None
    assert guard(good) is True


def test_frame_guard_held_frames_trip_after_the_limit() -> None:
    guard = privacy.FrameGuard()
    guard(frame(paint_box_white))
    guard.held_since = time.monotonic() - 10
    assert guard.held_too_long() is True
    assert guard.tripped is not None and "held" in guard.tripped
    assert guard(frame(paint_box_white)) is False


def test_frame_guard_ignores_malformed_rects() -> None:
    guard = privacy.FrameGuard(rects=[[1, 2, 3], "x", [0, 0, 0, 5], [4, 4, 5, 5]])
    assert guard.any_size == [[4, 4, 5, 5]]
