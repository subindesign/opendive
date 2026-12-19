"""Element-anchored commands: resolve `#N` to pixels once the AX table is read.

`box #4`, `circle #4`, `step 2 #4`, `answer #4 "..."` and `point #4 "label"`
arrive from the grammar with an element id instead of coordinates (the
`el_*` commands). Once the loop has read the element's rectangle from the
accessibility table, the line is rewritten into the pixel form the overlay and
the grammar already understand.
"""

from __future__ import annotations

from typing import Any

from .. import _core

#: Shapes that take `#N` instead of coordinates.
ELEMENT_DRAW_VERBS = frozenset(
    {"circle", "arrow", "box", "highlight", "ellipse", "step", "label", "card", "answer"}
)
MAX_LABEL_CHARS = 120
#: How far outside an element an anchored arrow starts.
ARROW_PAD = 40


def quote(text: str) -> str:
    """Double-quoted, with the escapes the core's `quote` reads."""
    s = text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")
    return f'"{s}"'


def clean_label(text: Any, limit: int = MAX_LABEL_CHARS) -> str:
    """One line of printable text, whitespace collapsed, capped at `limit`."""
    if not isinstance(text, str):
        return ""
    cleaned = "".join(ch if ch.isprintable() else " " for ch in text)
    return " ".join(cleaned.split())[:limit]


def element_label(row: Any) -> str:
    """The label for a `point #N` without one: the element's title, else its role."""
    if isinstance(row, dict):
        title = row.get("title") or row.get("label")
        role = str(row.get("role") or "")
    else:
        title = getattr(row, "title", "")
        role = str(getattr(row, "role", "") or "")
    name = clean_label(title)
    if name:
        return name
    role = role[2:] if role.startswith("AX") else role
    return clean_label(role.lower()) or "element"


def element_rect(
    row: Any, frame_width: int, frame_height: int, screen: tuple[int, int]
) -> tuple[int, int, int, int] | None:
    """The element's rectangle (x, y, w, h) in frame pixels, clipped to the frame.

    `row` is an `opendive.ax.Element` (screen points, `x/y/width/height`).
    None when the frame or screen size is unknown, the row has no rectangle,
    or the element is not inside the frame at all.
    """
    screen_width, screen_height = screen
    if frame_width <= 0 or frame_height <= 0 or screen_width <= 0 or screen_height <= 0:
        return None
    try:
        rx = float(row.x)
        ry = float(row.y)
        rw = float(row.width)
        rh = float(row.height)
    except (AttributeError, TypeError, ValueError):
        return None
    if rw <= 0 or rh <= 0:
        return None
    left = round(rx * frame_width / screen_width)
    top = round(ry * frame_height / screen_height)
    right = round((rx + rw) * frame_width / screen_width)
    bottom = round((ry + rh) * frame_height / screen_height)
    if right <= 0 or bottom <= 0 or left >= frame_width or top >= frame_height:
        return None  # not on the screenshot at all
    left = max(0, min(left, frame_width - 1))
    top = max(0, min(top, frame_height - 1))
    right = max(left + 1, min(right, frame_width))
    bottom = max(top + 1, min(bottom, frame_height))
    return left, top, right - left, bottom - top


def _arrow(x: int, y: int, w: int, h: int, frame_width: int, frame_height: int) -> str | None:
    """`arrow #N`: from a point just outside the element to its centre."""
    cx = min(max(0, x + w // 2), frame_width - 1)
    cy = min(max(0, y + h // 2), frame_height - 1)
    for x1, y1 in (
        (cx - w // 2 - ARROW_PAD, cy),
        (cx + w // 2 + ARROW_PAD, cy),
        (cx, cy - h // 2 - ARROW_PAD),
        (cx, cy + h // 2 + ARROW_PAD),
    ):
        if 0 <= x1 < frame_width and 0 <= y1 < frame_height and (x1, y1) != (cx, cy):
            return f"{x1} {y1} {cx} {cy}"
    if frame_width * frame_height > 1:
        # A frame with no room outside the element (tiny or a full-frame
        # element): one pixel beside the centre still makes a valid arrow.
        x1 = cx - 1 if cx > 0 else cx + 1
        return f"{x1} {cy} {cx} {cy}"
    return None


def anchored_line(
    command: _core.Command,
    rect: tuple[int, int, int, int],
    frame_width: int,
    frame_height: int,
) -> str | None:
    """The pixel line for an element-anchored draw command, else None.

    The canonical line is the core's (`box #4 "Save" color=red`); only the
    `#N` token is replaced with the geometry for the shape, so labels, quoting
    and options stay exactly as the grammar wrote them.
    """
    verb = command.verb
    if verb not in ELEMENT_DRAW_VERBS:
        return None
    element = command.args.get("element")
    if element is None:
        return None
    x, y, w, h = rect
    if w <= 0 or h <= 0:
        return None
    cx = min(max(0, x + w // 2), frame_width - 1)
    cy = min(max(0, y + h // 2), frame_height - 1)
    geometry: str | None
    if verb in ("box", "highlight", "ellipse"):
        geometry = f"{x} {y} {w} {h}"
    elif verb == "circle":
        geometry = f"{cx} {cy} {max(1, (max(w, h) + 1) // 2)}"
    elif verb == "arrow":
        geometry = _arrow(x, y, w, h, frame_width, frame_height)
    else:  # step, label, card, answer: a point at the element's centre
        geometry = f"{cx} {cy}"
    if geometry is None:
        return None
    token = f"#{int(element)}"
    line = command.line
    if token not in line:
        return None
    return line.replace(token, geometry, 1)


def point_line(centre: tuple[int, int], label: str) -> str:
    """`point #N "label"` as the `label` drawing on the element's centre."""
    return f"label {centre[0]} {centre[1]} {quote(clean_label(label) or 'here')}"
