"""One live run at a time: an exclusive lock in the data directory."""

from __future__ import annotations

import fcntl
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path


class ActingLocked(RuntimeError):
    """Another live run already holds the acting lock."""


@contextmanager
def acting(data_dir: Path) -> Iterator[None]:
    from ..permissions import ensure_dir, ensure_file

    path = data_dir / "acting.lock"
    ensure_dir(path.parent)
    handle = path.open("w")
    ensure_file(path)
    try:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ActingLocked(f"another live run holds {path}") from None
        yield
    finally:
        handle.close()
