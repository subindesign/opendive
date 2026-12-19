"""Accessibility element tables from the client (`ax.elements`, PROTOCOL.md).

The client reads the
target app's accessibility tree into a numbered table (id, role, name, value,
enabled, rect in the frame's pixels) and pushes it when it changes. The
planner gets it next to the screenshot and may act on an element by id
(`press #12`, `type #7 "Jev"`) instead of guessing pixels.

This module is the wire side: it validates `ax.elements` payloads, keeps only
elements whose centre is inside the frame, renders the prompt lines and waits
for a table that matches a frame. The local macOS AX walk lives in
``opendive.ax``. Privacy: elements whose centre is outside the frame are
dropped here, so nothing the screenshot does not show reaches a model through
the table.
"""

from __future__ import annotations

import asyncio
import time
import unicodedata
from collections.abc import Iterator, Mapping
from dataclasses import dataclass, field
from typing import Any

MAX_ELEMENTS = 150  # what the prompt may carry; the client sends at most this many
MAX_WIRE_ELEMENTS = 300  # a table longer than this is refused outright
MAX_TEXT = 200
PROMPT_VALUE_CHARS = 60
# help: the AX help text (tooltip); ancestor: the nearest named ancestor of an
# element without a name of its own; dialog: the title and text of the dialog,
# sheet or alert around it. The safety gate reads all three.
TEXT_KEYS = ("title", "label", "placeholder", "id", "value", "help", "ancestor", "dialog")
# layer: the open menu, popover, sheet or dialog an element sits in. The
# client lists those elements first; the prompt marks them, so the model
# targets what is on top instead of a control behind it with the same name.
LAYERS = ("menu", "popover", "sheet", "dialog")
ACTIONABLE = {
    "AXButton",
    "AXCheckBox",
    "AXRadioButton",
    "AXMenuItem",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXDisclosureTriangle",
    "AXTab",
    "AXTextField",
    "AXTextArea",
    "AXSearchField",
    "AXComboBox",
    "AXCell",
    "AXRow",
    "AXSlider",
    "AXIncrementor",
    "AXColorWell",
}

Element = dict[str, Any]
Payload = Mapping[str, Any]

NAME_KEYS = ("title", "label", "placeholder", "help", "id")


def quote(text: str) -> str:
    """Double-quoted, with the escapes the grammar's quoted text reads."""
    s = text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")
    return f'"{s}"'


def element_name(el: Element) -> str:
    """The element's visible name: title, label, placeholder, help (tooltip), then id."""
    for k in NAME_KEYS:
        v = el.get(k)
        if isinstance(v, str) and v.strip():
            return v.strip()
    return ""


def element_role(el: Element) -> str:
    """AXButton -> button, AXTextField -> textfield."""
    r = str(el.get("role") or "")
    return (r[2:] if r.startswith("AX") else r).lower() or "element"


def _printable_chars(text: str) -> Iterator[str]:
    for ch in text:
        if ch.isprintable():
            yield ch
        elif unicodedata.category(ch) != "Cf":
            yield " "


def _clean_text(v: Any) -> str | None:
    """One line of printable text, capped; None when empty or not a string.

    Format characters (zero-width space and joiners, soft hyphen, direction
    marks) are dropped rather than spaced, so "Send" with a zero-width space
    in it reads as Send for the safety gate instead of "Se nd".
    """
    if not isinstance(v, str):
        return None
    # Format characters are never printable. A printable label still needs
    # its spaces collapsed before applying the length cap.
    if not v.isprintable():
        v = "".join(_printable_chars(v))
    return " ".join(v.split())[:MAX_TEXT] or None


def _int(v: Any) -> int | None:
    """A plain 32-bit int (bools are not ints here), else None."""
    if type(v) is int and -(2**31) <= v < 2**31:
        return int(v)
    return None


def _frame_size(frame: Any) -> tuple[int, int]:
    if not isinstance(frame, list) or len(frame) != 2:
        raise ValueError("invalid element table frame size")
    w, h = _int(frame[0]), _int(frame[1])
    if w is None or h is None or w <= 0 or h <= 0:
        raise ValueError("invalid element table frame size")
    return w, h


@dataclass
class ElementTable:
    """One validated `ax.elements` table, with its elements by number."""

    table: str  # the client's id for this table; element commands carry it back
    frame_seq: int
    width: int  # the frame size the rects are in
    height: int
    elements: dict[int, Element]
    truncated: bool = False
    t: float = field(default_factory=time.monotonic)

    def get(self, n: int) -> Element | None:
        """Element `n`, or None when this table does not hold it."""
        return self.elements.get(n)

    def __len__(self) -> int:
        return len(self.elements)

    def fits(self, width: int, height: int) -> bool:
        """Whether the rects are in a frame of this size."""
        return (self.width, self.height) == (width, height)

    def lines(self, space: str = "pixels", limit: int = MAX_ELEMENTS) -> list[str]:
        """Compact prompt lines: `#2 button "Search" @734,144`.

        The point is the element's centre in the coordinate space the model
        writes (pixels or the 0-1000 grid), so it can match ids to the image.
        """
        out: list[str] = []
        for n, el in list(self.elements.items())[:limit]:
            cx = int(el["x"]) + int(el["w"]) // 2
            cy = int(el["y"]) + int(el["h"]) // 2
            if space == "norm1000":
                cx = round(cx * 1000 / max(1, self.width))
                cy = round(cy * 1000 / max(1, self.height))
            name = element_name(el)
            line = f"#{n} {element_role(el)}"
            if name:
                line += " " + quote(name[:PROMPT_VALUE_CHARS])
            value = el.get("value")
            if isinstance(value, str) and value and value != name:
                line += " = " + quote(value[:PROMPT_VALUE_CHARS])
            if el.get("enabled") is False:
                line += " (disabled)"
            layer = el.get("layer")
            if isinstance(layer, str) and layer:
                line += f" (in open {layer})"
            out.append(f"{line} @{cx},{cy}")
        return out

    def state_text(self, limit: int = 40) -> str:
        """Names and values for a decision question ("App state ...")."""
        parts: list[str] = []
        for el in list(self.elements.values())[:limit]:
            name = element_name(el)
            value = el.get("value")
            if not (name or value):
                continue
            s = f"{element_role(el)} {quote(name[:40])}" if name else element_role(el)
            if isinstance(value, str) and value and value != name:
                s += f" = {quote(value[:PROMPT_VALUE_CHARS])}"
            parts.append(s)
        return "; ".join(parts)


def parse_table(data: Payload) -> ElementTable:
    """Validate an `ax.elements` payload. Raises ValueError when malformed.

    Keeps elements whose centre lies inside the frame and caps the table at
    MAX_ELEMENTS in the client's order (actionable and enabled first).
    """
    table = data.get("table")
    seq = _int(data.get("frame_seq"))
    els = data.get("elements")
    if not (isinstance(table, str) and 0 < len(table) <= 64 and table.isprintable()):
        raise ValueError("invalid element table id")
    if seq is None or seq < 0:
        raise ValueError("invalid element table frame_seq")
    w, h = _frame_size(data.get("frame"))
    if not isinstance(els, list) or len(els) > MAX_WIRE_ELEMENTS:
        raise ValueError("invalid or oversized element list")
    out: dict[int, Element] = {}
    seen: set[int] = set()
    for e in els:
        if not isinstance(e, dict):
            raise ValueError("invalid element")
        n = _int(e.get("n"))
        role = _clean_text(e.get("role"))
        bx, by, bw, bh = (_int(e.get(k)) for k in ("x", "y", "w", "h"))
        if (
            n is None
            or n < 1
            or role is None
            or bx is None
            or by is None
            or bw is None
            or bh is None
            or n in seen
        ):
            raise ValueError("invalid element")
        seen.add(n)
        x, y, ew, eh = bx, by, bw, bh
        if ew <= 0 or eh <= 0 or not (0 <= x + ew // 2 < w and 0 <= y + eh // 2 < h):
            continue  # not on the frame: the model cannot see it, so it does not get it
        el: Element = {"role": role[:64], "x": x, "y": y, "w": ew, "h": eh}
        for k in TEXT_KEYS:
            v = _clean_text(e.get(k))
            if v:
                el[k] = v
        if e.get("enabled") is False:
            el["enabled"] = False
        layer = e.get("layer")
        if isinstance(layer, str) and layer in LAYERS:
            el["layer"] = layer
        out[n] = el
        if len(out) >= MAX_ELEMENTS:
            break
    capped = len(out) >= MAX_ELEMENTS and len(els) > len(out)
    return ElementTable(table, seq, w, h, out, truncated=data.get("truncated") is True or capped)


class ElementStore:
    """The newest table from the client, and a way to wait for one that
    matches a frame (the client reads AX right after it sends the frame)."""

    def __init__(self) -> None:
        self.latest: ElementTable | None = None
        self._changed = asyncio.Event()  # frame updates, including unchanged tables
        self._replaced = asyncio.Event()  # Live lookups wait for new contents only
        self.received = 0

    def put(self, table: ElementTable) -> None:
        """Store a new table and wake every waiter."""
        self.latest = table
        self.received += 1
        self._changed.set()
        self._replaced.set()

    def receive(self, data: Payload) -> None:
        """An `ax.elements` payload: a full table, or `unchanged: true` saying
        the table it names still holds for a newer frame."""
        if data.get("unchanged") is True:
            t, seq, frame = self.latest, _int(data.get("frame_seq")), data.get("frame")
            if (
                t is not None
                and data.get("table") == t.table
                and seq is not None
                and frame == [t.width, t.height]
            ):
                t.frame_seq = max(t.frame_seq, seq)
                self.received += 1
                self._changed.set()
            return
        self.put(parse_table(data))

    def clear(self) -> None:
        """Drop the newest table (the next frame has none yet)."""
        self.latest = None

    def for_frame(self, width: int, height: int) -> ElementTable | None:
        """The newest table when its rects are in this frame size, else None."""
        t = self.latest
        return t if t is not None and t.fits(width, height) else None

    async def next_table(self, previous: ElementTable | None) -> ElementTable:
        """Wait for new contents. An `unchanged` update only advances frame_seq."""
        while True:
            t = self.latest
            if t is not None and t is not previous:
                return t
            self._replaced.clear()
            await self._replaced.wait()

    async def wait_for(
        self, seq: int, width: int, height: int, timeout: float = 0.3
    ) -> ElementTable | None:
        """The newest table for this frame size, waiting (bounded) for one
        read at or after frame `seq` when the newest is older."""
        loop = asyncio.get_running_loop()
        end = loop.time() + timeout
        while True:
            t = self.latest
            if t is not None and t.frame_seq >= seq:
                break
            left = end - loop.time()
            if left <= 0 or self.received == 0:
                break
            self._changed.clear()
            try:
                async with asyncio.timeout(left):
                    await self._changed.wait()
            except TimeoutError:
                break
        return self.for_frame(width, height)
