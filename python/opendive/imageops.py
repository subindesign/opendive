"""Crop regions of a screenshot frame: zoom for `inspect`, PNG for `copy`.

Both work on a frame's JPEG bytes (the screenshot the model saw) and clip the
region to the frame.
"""

from __future__ import annotations

import io

from PIL import Image

from .capture import Frame

INSPECT_MAX_SIDE = 640
INSPECT_MAX_SCALE = 4.0
INSPECT_QUALITY = 80


def _region(frame: Frame, x: int, y: int, w: int, h: int) -> tuple[int, int, int, int] | None:
    """The region clipped to the frame as (left, top, right, bottom), exclusive ends."""
    left = max(0, x)
    top = max(0, y)
    right = min(frame.width, x + w)
    bottom = min(frame.height, y + h)
    if right <= left or bottom <= top:
        return None
    return left, top, right, bottom


def inspect_zoom(frame: Frame, x: int, y: int, w: int, h: int) -> tuple[bytes, int, int] | None:
    """`inspect X Y W H`: the region as a JPEG zoomed up to 4x (max 640 px a side).

    Returns `(jpeg, width, height)` of the crop; None when the region is
    outside the frame or the frame cannot be decoded.
    """
    region = _region(frame, x, y, w, h)
    if region is None:
        return None
    try:
        image = Image.open(io.BytesIO(frame.jpeg))
        crop = image.crop(region)
        scale = min(INSPECT_MAX_SCALE, INSPECT_MAX_SIDE / max(crop.width, crop.height, 1))
        if scale > 1:
            crop = crop.resize((int(crop.width * scale), int(crop.height * scale)))
        buffer = io.BytesIO()
        crop.convert("RGB").save(buffer, "JPEG", quality=INSPECT_QUALITY)
    except Exception:
        return None
    return buffer.getvalue(), crop.width, crop.height


def copy_png(frame: Frame, x: int, y: int, w: int, h: int) -> tuple[bytes, int, int] | None:
    """`copy X Y W H`: the region as PNG bytes with its size, clipped to the frame.

    None when less than 2 px of the region is inside the frame or the frame
    cannot be decoded.
    """
    region = _region(frame, x, y, w, h)
    if region is None:
        return None
    left, top, right, bottom = region
    if right - left < 2 or bottom - top < 2:
        return None
    try:
        image = Image.open(io.BytesIO(frame.jpeg))
        crop = image.crop(region).convert("RGB")
        buffer = io.BytesIO()
        crop.save(buffer, "PNG")
    except Exception:
        return None
    return buffer.getvalue(), crop.width, crop.height
