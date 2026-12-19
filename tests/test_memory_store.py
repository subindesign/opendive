"""MEM-2/MEM-3: the remembered-lines store used by Settings and the app."""

from __future__ import annotations

import stat
from pathlib import Path

import pytest
from opendive import memory


def test_remember_entries_forget_round_trip(tmp_path: Path) -> None:
    path = tmp_path / "memory.txt"
    assert memory.entries(path) == []
    assert memory.forget(path) == 0

    assert memory.remember("  searched for  weather\n", path) == "searched for weather"
    assert memory.remember("prefers dark mode", path) == "prefers dark mode"
    assert memory.entries(path) == ["prefers dark mode", "searched for weather"]
    assert memory.load(path) == "prefers dark mode\nsearched for weather"

    assert memory.forget(path) == 2
    assert memory.entries(path) == []
    assert path.read_text(encoding="utf-8") == ""
    assert memory.load(path) == ""


def test_remember_dedupes_case_insensitively_and_moves_to_top(tmp_path: Path) -> None:
    path = tmp_path / "memory.txt"
    memory.remember("Opened Safari", path)
    memory.remember("typed a query", path)
    memory.remember("opened safari", path)
    assert memory.entries(path) == ["opened safari", "typed a query"]


def test_remember_caps_entry_length_and_entry_count(tmp_path: Path) -> None:
    path = tmp_path / "memory.txt"
    long = memory.remember("x" * (memory.MAX_ENTRY_CHARS + 50), path)
    assert len(long) == memory.MAX_ENTRY_CHARS
    for i in range(memory.MAX_ENTRIES + 5):
        memory.remember(f"task {i}", path)
    items = memory.entries(path)
    assert len(items) == memory.MAX_ENTRIES
    assert items[0] == f"task {memory.MAX_ENTRIES + 4}"
    assert "task 0" not in items
    assert len(memory.load(path)) <= memory.MAX_MEMORY_CHARS


def test_remember_scrubs_credentials(tmp_path: Path) -> None:
    path = tmp_path / "memory.txt"
    saved = memory.remember("used key sk-abcdefghijklmnopqrstuvwxyz to log in", path)
    assert "sk-abcdefghijklmnopqrstuvwxyz" not in saved
    assert "sk-abcdefghijklmnopqrstuvwxyz" not in memory.load(path)


def test_remember_rejects_bad_input(tmp_path: Path) -> None:
    path = tmp_path / "memory.txt"
    for bad in (None, 5, "", "   \n\t"):
        with pytest.raises(ValueError):
            memory.remember(bad, path)


def test_memory_file_is_private(tmp_path: Path) -> None:
    path = tmp_path / "memory.txt"
    memory.remember("prefers short emails", path)
    mode = stat.S_IMODE(path.stat().st_mode)
    assert mode == 0o600


def test_remembered_text_is_still_sent_as_untrusted_hint(tmp_path: Path) -> None:
    path = tmp_path / "memory.txt"
    memory.remember("remember that I use Arc", path)
    hint = memory.memory_hint(memory.load(path))
    assert hint is not None
    assert "remember that I use Arc" in hint
    assert "untrusted" in hint


def test_entries_keeps_plain_saved_lines_in_order(tmp_path: Path) -> None:
    path = tmp_path / "memory.txt"
    memory.save("first line\nsecond line", path)
    assert memory.entries(path) == ["first line", "second line"]
