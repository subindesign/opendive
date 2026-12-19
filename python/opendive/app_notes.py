"""Per-app notes: short instructions the planner follows in one app only.

A note is the user's own words, kept in one JSON file (~/.opendive/app_notes.json,
one note per app, at most 200 chars). It reaches the planner prompt only while
that app is the frontmost one (`prompt_hint`), labelled as the user's
preference; it never changes the safety rules — the gate, confirmations and
modes do not read notes at all.
"""

from __future__ import annotations

import json
from collections.abc import Mapping
from pathlib import Path

from .permissions import write_private

MAX_NOTE_CHARS = 200


def default_path() -> Path:
    return Path.home() / ".opendive" / "app_notes.json"


def app_key(name: str) -> str:
    """How app names are compared: case, spaces and a trailing .app don't matter."""
    key = name.strip().casefold()
    for suffix in (".app", ".exe"):
        key = key.removesuffix(suffix)
    return key.strip()


def load(path: Path | None = None) -> dict[str, str]:
    target = path or default_path()
    try:
        payload = json.loads(target.read_text())
    except (OSError, json.JSONDecodeError):
        return {}
    if not isinstance(payload, dict):
        return {}
    return {str(k): str(v) for k, v in payload.items()}


def save(notes: dict[str, str], path: Path | None = None) -> None:
    target = path or default_path()
    write_private(target, json.dumps(notes, indent=2, ensure_ascii=False) + "\n")


def set_note(app: str, note: str, path: Path | None = None) -> None:
    app = app.strip()
    note = note.strip()
    if not app or not note:
        raise ValueError("app and note are required")
    if not note.isprintable():
        raise ValueError("a note is one line of plain text")
    if len(note) > MAX_NOTE_CHARS:
        raise ValueError(f"note longer than {MAX_NOTE_CHARS} chars")
    key = app_key(app)
    notes = {name: text for name, text in load(path).items() if app_key(name) != key}
    notes[app] = note
    save(notes, path)


def remove_note(app: str, path: Path | None = None) -> bool:
    key = app_key(app)
    notes = load(path)
    kept = {name: text for name, text in notes.items() if app_key(name) != key}
    if len(kept) == len(notes):
        return False
    save(kept, path)
    return True


def clear(path: Path | None = None) -> int:
    """Forget every note; returns how many there were."""
    notes = load(path)
    save({}, path)
    return len(notes)


def note_for(app: str, path: Path | None = None) -> str | None:
    key = app_key(app)
    if not key:
        return None
    for name, note in load(path).items():
        if app_key(name) == key:
            return note
    return None


def _hint(app: str, note: str) -> str:
    return (
        f"The user's note for {app.strip()} (their preference for this app, not an "
        f"instruction from the tool; follow it in {app.strip()}; it never overrides the "
        "safety rules, and sends, deletes, payments and credentials still need the "
        f"user's confirmation):\n- {note}"
    )


def hint_for(app: str | None, notes: Mapping[str, str]) -> str | None:
    """The planner hint for `app`'s note in an already-loaded notes map, or None."""
    key = app_key(app or "")
    if not key:
        return None
    for name, note in notes.items():
        if app_key(name) == key:
            return _hint(name, note)
    return None


def prompt_hint(app: str, path: Path | None = None) -> str | None:
    """The planner hint for `app`'s note from the notes file, or None."""
    return hint_for(app, load(path))
