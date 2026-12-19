"""The app-vs-terminal permission report used by `opendive doctor`."""

from __future__ import annotations

import json
from pathlib import Path

from opendive import app_status


def test_no_status_file_is_reported_as_none(tmp_path: Path) -> None:
    assert app_status.read_status(tmp_path / "missing.json") is None


def test_status_file_is_parsed(tmp_path: Path) -> None:
    path = tmp_path / "app_status.json"
    path.write_text(json.dumps({"screen": True, "accessibility": False, "checked_at": 1000.0}))
    status = app_status.read_status(path)
    assert status == {"screen": True, "accessibility": False, "checked_at": 1000.0}


def test_report_shows_the_app_permissions_and_warns_on_a_mismatch() -> None:
    status = {"screen": True, "accessibility": False, "checked_at": 1000.0}
    lines, notes = app_status.report(status, terminal_screen=True, terminal_ax=True, now=1090.0)
    assert lines == ["app (OpenDive.app): screen recording ✓ · accessibility ✗ (1m ago)"]
    assert len(notes) == 1 and "differ" in notes[0]

    same_lines, same_notes = app_status.report(
        {"screen": True, "accessibility": True}, terminal_screen=True, terminal_ax=True
    )
    assert same_notes == []
    assert "screen recording ✓" in same_lines[0]


def test_report_without_a_status_file_says_so() -> None:
    lines, notes = app_status.report(None, terminal_screen=True, terminal_ax=True)
    assert "no status" in lines[0] and notes == []
