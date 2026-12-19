"""Task store (SQLite): active and done tasks with timestamps."""

from __future__ import annotations

import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path

from ..permissions import ensure_file, open_private

SCHEMA = """
CREATE TABLE IF NOT EXISTS tasks (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    text TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'active',
    created_at REAL NOT NULL,
    done_at REAL
)
"""


def default_path() -> Path:
    return Path.home() / ".opendive" / "tasks.db"


@dataclass(frozen=True)
class Task:
    id: int
    text: str
    status: str


class TaskStore:
    """One small SQLite file: add, list, complete, remove, clear."""

    def __init__(self, path: Path | None = None) -> None:
        self.path = path or default_path()
        open_private(self.path)
        self._conn = sqlite3.connect(self.path)
        self._conn.executescript(SCHEMA)
        self._conn.commit()
        ensure_file(self.path)

    def add(self, text: str) -> Task:
        text = text.strip()
        if not text:
            raise ValueError("task text is empty")
        cursor = self._conn.execute(
            "INSERT INTO tasks (text, status, created_at) VALUES (?, 'active', ?)",
            (text, time.time()),
        )
        self._conn.commit()
        return Task(id=int(cursor.lastrowid or 0), text=text, status="active")

    def list(self, *, include_done: bool = False) -> list[Task]:
        query = "SELECT id, text, status FROM tasks"
        if not include_done:
            query += " WHERE status = 'active'"
        query += " ORDER BY id"
        return [Task(int(r[0]), str(r[1]), str(r[2])) for r in self._conn.execute(query)]

    def complete(self, task_id: int) -> bool:
        cursor = self._conn.execute(
            "UPDATE tasks SET status = 'done', done_at = ? WHERE id = ? AND status = 'active'",
            (time.time(), task_id),
        )
        self._conn.commit()
        return cursor.rowcount > 0

    def remove(self, task_id: int) -> bool:
        cursor = self._conn.execute("DELETE FROM tasks WHERE id = ?", (task_id,))
        self._conn.commit()
        return cursor.rowcount > 0

    def clear(self) -> int:
        cursor = self._conn.execute("DELETE FROM tasks")
        self._conn.commit()
        return int(cursor.rowcount)

    def close(self) -> None:
        self._conn.close()
