"""M1 grammar through the Python binding: the shared case table and the stream."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest
from opendive import _core

CASES_PATH = (
    Path(__file__).resolve().parent.parent
    / "crates"
    / "opendive-core"
    / "tests"
    / "cases"
    / "parse_cases.json"
)
DOC: dict[str, Any] = json.loads(CASES_PATH.read_text(encoding="utf-8"))
DEFAULTS: dict[str, Any] = DOC["defaults"]
CASES: list[dict[str, Any]] = DOC["cases"]


def _options(case: dict[str, Any]) -> dict[str, Any]:
    width = case.get("width", DEFAULTS["width"])
    height = case.get("height", DEFAULTS["height"])
    space: str = case.get("space", DEFAULTS["space"])
    options: dict[str, Any] = {"space": space}
    if width is not None and height is not None:
        options["width"] = width
        options["height"] = height
    return options


@pytest.mark.parametrize("case", CASES, ids=[case["line"][:40] or "<blank>" for case in CASES])
def test_shared_table(case: dict[str, Any]) -> None:
    line = _core.parse_line(case["line"], **_options(case))
    outcome: str = case["outcome"]
    if outcome == "command":
        assert line.command is not None, line
        assert line.command.verb == case["verb"]
        assert line.command.line == case["canonical"]
        assert line.command.args == case["args"]
        assert line.rejected is None
        assert not line.ignored
    elif outcome == "rejected":
        assert line.rejected is not None, line
        assert line.rejected.code == case["code"]
        assert line.command is None
        assert not line.ignored
    else:
        assert line.ignored, line
        assert line.command is None
        assert line.rejected is None


SCRIPT = (
    'I\'ll take a look.\n\n```text\nclick 40 60\nsay "Clicking the button"\n```\n'
    'type "hello"\nnot a command\nwait 500\n```\n'
)


def _outcomes(lines: list[_core.Line]) -> list[tuple[str, str]]:
    rows: list[tuple[str, str]] = []
    for line in lines:
        if line.command is not None:
            rows.append(("command", line.command.line))
        elif line.rejected is not None:
            rows.append(("rejected", line.rejected.code))
        else:
            rows.append(("ignored", line.raw))
    return rows


def test_stream_char_by_char_matches_whole() -> None:
    options: dict[str, Any] = {"width": 1000, "height": 1000}

    whole_parser = _core.LineParser(**options)
    whole = whole_parser.feed(SCRIPT) + whole_parser.flush()

    streamed_parser = _core.LineParser(**options)
    streamed: list[_core.Line] = []
    for ch in SCRIPT:
        streamed.extend(streamed_parser.feed(ch))
    streamed.extend(streamed_parser.flush())

    assert _outcomes(whole) == _outcomes(streamed)
    kinds = [kind for kind, _ in _outcomes(whole)]
    assert kinds.count("command") == 4
    assert kinds.count("ignored") == 2


def test_norm1000_needs_the_frame() -> None:
    with pytest.raises(ValueError):
        _core.LineParser(space="norm1000")
    with pytest.raises(ValueError):
        _core.parse_line("click 10 20", space="norm1000")


def test_limits_are_exposed() -> None:
    assert _core.MAX_TYPE_CHARS == 2_000
    assert _core.MAX_WAIT_MS == 10_000
    assert _core.MAX_LABEL_CHARS == 120
    assert _core.MAX_OPEN_CHARS == 200
    assert _core.MAX_SAY_CHARS == 600


def test_command_events_expand() -> None:
    line = _core.parse_line("press cmd+t")
    assert line.command is not None
    assert line.command.events == ["key.down cmd", "key.down t", "key.up t", "key.up cmd"]
    click = _core.parse_line("click 10 20")
    assert click.command is not None
    assert click.command.events == ["mouse.move 10 20", "mouse.down left", "mouse.up left"]
