"""The `opendive.live` package docstring matches the declared live tools."""

from __future__ import annotations

import opendive.live as live
from opendive.live.core import LIVE_TOOL_SPECS


def test_package_docstring_lists_every_live_tool() -> None:
    doc = live.__doc__ or ""
    for spec in LIVE_TOOL_SPECS:
        name = spec["name"]
        assert f"`{name}`" in doc, f"live/__init__.py docstring omits the {name!r} tool"
    assert len(LIVE_TOOL_SPECS) == 10
