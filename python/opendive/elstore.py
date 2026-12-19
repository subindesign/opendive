"""Client accessibility element tables for the loop and server (`ax.elements`).

The wire side (validation, `unchanged`, frame matching, `ElementTable.lines`)
lives in `opendive.act.elements`. This
module adds what the brain loop needs on top of it:

- `ElementStore`: the newest table per session, plus `rows` / `row` / `lookup`
  returning `Row` objects in the shape the loop already reads from
  `opendive.ax.element_table()` (`index`, `role`, `title`, `x`, `y`, `width`,
  `height`), with the protocol's extra fields (`label`, `placeholder`, `value`,
  `enabled`, `help`, `ancestor`, `dialog`, `id`, `layer`, `n`, `w`, `h`).
- `table_from_result`: an `ax.result` reply (whose elements may omit `n`)
  turned into a validated table.

Coordinates: client rects are frame pixels (the client's screenshot space);
`opendive.ax.Element` rows are screen points. The loop resolves client rows
with the frame size as the screen size, i.e. without rescaling.
"""

from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass
from typing import Any

from .act.elements import (
    ElementStore as _WireElementStore,
)
from .act.elements import (
    ElementTable,
    element_name,
    parse_table,
)

__all__ = ["ElementStore", "Row", "row_of", "table_from_result", "table_rows"]


@dataclass(frozen=True)
class Row:
    """One element of a client table, readable with the loop's row fields.

    `width` / `height` and `index` match `opendive.ax.Element`; `w` / `h` and
    `n` match the protocol's AXElement. `title` is the element's visible name
    (`title`, else `label`, `placeholder`, `help`, `id`), like the prompt
    table. Coordinates are frame pixels.
    """

    index: int
    n: int
    role: str
    title: str
    label: str
    placeholder: str
    value: str
    enabled: bool
    help: str
    ancestor: str
    dialog: str
    id: str
    layer: str
    x: int
    y: int
    width: int
    height: int

    @property
    def w(self) -> int:
        """Element width (the protocol's name for `width`)."""
        return self.width

    @property
    def h(self) -> int:
        """Element height (the protocol's name for `height`)."""
        return self.height

    def centre(self) -> tuple[float, float]:
        """The element's centre in frame pixels."""
        return self.x + self.width / 2, self.y + self.height / 2


def _text(el: Mapping[str, Any], key: str) -> str:
    value = el.get(key)
    return value if isinstance(value, str) else ""


def _row(n: int, el: Mapping[str, Any]) -> Row | None:
    try:
        x, y, w, h = int(el["x"]), int(el["y"]), int(el["w"]), int(el["h"])
    except (KeyError, TypeError, ValueError):
        return None
    return Row(
        index=n,
        n=n,
        role=_text(el, "role"),
        title=element_name(dict(el)),
        label=_text(el, "label"),
        placeholder=_text(el, "placeholder"),
        value=_text(el, "value"),
        enabled=el.get("enabled") is not False,
        help=_text(el, "help"),
        ancestor=_text(el, "ancestor"),
        dialog=_text(el, "dialog"),
        id=_text(el, "id"),
        layer=_text(el, "layer"),
        x=x,
        y=y,
        width=w,
        height=h,
    )


def table_rows(table: Any) -> list[Row]:
    """Rows of a validated client table in table order (empty without one)."""
    elements = getattr(table, "elements", None)
    if not isinstance(elements, Mapping):
        return []
    rows: list[Row] = []
    for n, el in elements.items():
        if isinstance(n, int) and isinstance(el, Mapping):
            row = _row(n, el)
            if row is not None:
                rows.append(row)
    return rows


def row_of(table: Any, index: int) -> Row | None:
    """Row #index of a client table, or None when the table lacks it."""
    if table is None:
        return None
    elements = getattr(table, "elements", None)
    if not isinstance(elements, Mapping):
        return None
    el = elements.get(index)
    if not isinstance(el, Mapping):
        return None
    return _row(index, el)


class ElementStore(_WireElementStore):
    """The newest client table, with row lookups for the loop."""

    def rows(self, width: int, height: int) -> list[Row]:
        """Rows of the newest table when its rects fit this frame size, else []."""
        table = self.for_frame(width, height)
        return table_rows(table) if table is not None else []

    def row(self, index: int, width: int, height: int) -> Row | None:
        """Row #index of the newest table for this frame size, or None."""
        return row_of(self.for_frame(width, height), index)

    def lookup(self, index: int, width: int, height: int) -> Row | None:
        """Alias of `row` (lookup by the table's #N)."""
        return self.row(index, width, height)


def table_from_result(
    data: Mapping[str, Any],
    *,
    frame: tuple[int, int] | None = None,
    table: str = "ax.result",
    frame_seq: int = 0,
) -> ElementTable | None:
    """Build a validated table from an `ax.result` payload, or None.

    `ax.result.elements` uses the AXElement shape; `n` is optional there and is
    numbered 1..N in order when absent. `w` / `h` are accepted in place of
    `width` / `height`. The frame size comes from `data["frame"]`, else `frame`.
    """
    raw = data.get("elements")
    if not isinstance(raw, list):
        return None
    fixed: list[dict[str, Any]] = []
    next_n = 1
    for item in raw:
        if not isinstance(item, Mapping):
            return None
        el: dict[str, Any] = dict(item)
        if el.get("n") is None:
            el["n"] = next_n
        n_value = el.get("n")
        if not isinstance(n_value, int) or isinstance(n_value, bool) or n_value < 1:
            return None
        next_n = max(next_n, n_value + 1)
        if "w" not in el and "width" in el:
            el["w"] = el["width"]
        if "h" not in el and "height" in el:
            el["h"] = el["height"]
        fixed.append(el)
    size: Any = data.get("frame")
    if size is None:
        if frame is None:
            return None
        size = [frame[0], frame[1]]
    try:
        return parse_table(
            {
                "table": table,
                "frame_seq": frame_seq,
                "frame": size,
                "elements": fixed,
            }
        )
    except ValueError:
        return None
