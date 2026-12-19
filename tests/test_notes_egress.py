"""P9: per-app notes store, the notes CLI and the egress policy."""

from __future__ import annotations

from pathlib import Path

import pytest
from opendive import app_notes, cli
from opendive.safety.egress import check_stt_url, is_loopback


def test_app_notes_round_trip(tmp_path: Path) -> None:
    path = tmp_path / "notes.json"
    app_notes.set_note("Safari", "always open links in a new tab", path)
    assert app_notes.note_for("Safari", path) == "always open links in a new tab"
    assert app_notes.note_for("Notes", path) is None
    assert app_notes.remove_note("Safari", path)
    assert app_notes.load(path) == {}
    assert not app_notes.remove_note("Safari", path)


def test_app_notes_refuses_empty_and_too_long(tmp_path: Path) -> None:
    path = tmp_path / "notes.json"
    for bad in ("", "x" * (app_notes.MAX_NOTE_CHARS + 1)):
        try:
            app_notes.set_note("Safari", bad, path)
        except ValueError:
            pass
        else:
            raise AssertionError("expected ValueError")


def test_app_notes_refuses_a_note_that_is_not_one_line(tmp_path: Path) -> None:
    with pytest.raises(ValueError):
        app_notes.set_note("Mail", "line one\nline two", tmp_path / "notes.json")


def test_app_notes_match_app_names_by_key_and_replace(tmp_path: Path) -> None:
    path = tmp_path / "notes.json"
    assert app_notes.app_key(" Mail.app ") == "mail"
    app_notes.set_note("Mail.app", "sign as Sam", path)
    assert app_notes.note_for("Mail", path) == "sign as Sam"
    app_notes.set_note("mail", "sign as Sam P", path)
    assert list(app_notes.load(path)) == ["mail"]
    assert app_notes.note_for("MAIL.APP", path) == "sign as Sam P"
    assert app_notes.remove_note("Mail", path)
    assert app_notes.load(path) == {}


def test_app_notes_hint_names_one_app_and_never_changes_the_rules(tmp_path: Path) -> None:
    path = tmp_path / "notes.json"
    app_notes.set_note("Mail", "sign as Sam", path)
    hint = app_notes.prompt_hint("Mail", path)
    assert hint is not None
    assert "sign as Sam" in hint and "never overrides the safety rules" in hint
    assert app_notes.prompt_hint("Notes", path) is None
    assert app_notes.hint_for(None, {"Mail": "x"}) is None
    assert app_notes.hint_for("Mail", {"Notes": "x"}) is None


def test_cli_notes_add_list_remove_clear(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(app_notes, "default_path", lambda: tmp_path / "notes.json")
    assert cli.main(["notes"]) == 0
    assert "no notes" in capsys.readouterr().out
    assert cli.main(["notes", "add", "Mail", "sign as Sam"]) == 0
    assert "note saved for Mail" in capsys.readouterr().out
    assert cli.main(["notes", "list"]) == 0
    listed = capsys.readouterr().out
    assert "Mail: sign as Sam" in listed
    assert cli.main(["notes", "remove", "Mail"]) == 0
    assert "removed" in capsys.readouterr().out
    assert cli.main(["notes", "remove", "Mail"]) == 0
    assert "no note for 'Mail'" in capsys.readouterr().out
    assert cli.main(["notes", "add", "Mail", "sign as Sam"]) == 0
    capsys.readouterr()
    assert cli.main(["notes", "clear"]) == 0
    assert "cleared 1 notes" in capsys.readouterr().out


def test_cli_notes_add_refuses_a_too_long_note(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(app_notes, "default_path", lambda: tmp_path / "notes.json")
    long_note = "x" * (app_notes.MAX_NOTE_CHARS + 1)
    assert cli.main(["notes", "add", "Mail", long_note]) == 2
    assert "notes:" in capsys.readouterr().err


def test_egress_loopback_only() -> None:
    assert is_loopback("http://127.0.0.1:8001/v1/audio/transcriptions")
    assert is_loopback("http://localhost:8014/x")
    assert not is_loopback("https://api.example.com/stt")
    assert check_stt_url("http://127.0.0.1:8001/x", local_only=True) is None
    assert check_stt_url("https://api.example.com/stt", local_only=True) is not None
    assert check_stt_url("https://api.example.com/stt", local_only=False) is None
