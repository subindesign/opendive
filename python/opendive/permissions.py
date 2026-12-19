"""Private file permissions: the data directory 0700, its sensitive files 0600.

One shared helper so every writer of local state — the audit log, telemetry
runs and frames, the task database, notes, routines and memory — keeps the
same permissions even when a directory or file already existed with looser
modes (a pre-existing ``~/.opendive`` used to stay 0755 and its files 0644).
"""

from __future__ import annotations

import contextlib
import os
from pathlib import Path

DIR_MODE = 0o700
FILE_MODE = 0o600


def ensure_dir(path: Path) -> Path:
    """Create `path` when missing and restrict it to 0700 (also when it existed)."""
    path.mkdir(parents=True, exist_ok=True, mode=DIR_MODE)
    with contextlib.suppress(OSError):
        path.chmod(DIR_MODE)
    return path


def ensure_file(path: Path) -> Path:
    """Restrict an existing file to 0600."""
    with contextlib.suppress(OSError):
        path.chmod(FILE_MODE)
    return path


def open_private(path: Path) -> None:
    """Create an empty sensitive file at 0600 before a library (SQLite) opens it."""
    ensure_dir(path.parent)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT, FILE_MODE)
    os.close(fd)
    ensure_file(path)


def write_private(path: Path, data: str | bytes) -> None:
    """Write a sensitive file: directory 0700, file 0600."""
    ensure_dir(path.parent)
    if isinstance(data, str):
        path.write_text(data, encoding="utf-8")
    else:
        path.write_bytes(data)
    ensure_file(path)


def append_private(path: Path, text: str) -> None:
    """Append text to a sensitive file, keeping directory 0700 and file 0600."""
    ensure_dir(path.parent)
    with open(path, "a", encoding="utf-8") as fh:
        fh.write(text)
    ensure_file(path)
