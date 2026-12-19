"""The brain's in-memory task list for `task add|activate|done`.

Task state is held in memory: ids count from 1, one task
is active at a time, a new task starts active when none is (otherwise queued),
`activate` switches the active task and `done` marks a task finished without
promoting another one.
"""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class Task:
    id: int
    title: str
    status: str  # "active" | "queued" | "done"


class TaskList:
    """Tasks in id order: add, activate, done, summary."""

    def __init__(self) -> None:
        self._tasks: dict[int, Task] = {}
        self._next = 1

    def add(self, title: str, *, activate: bool = False) -> Task:
        """Add a task; it is active when `activate` is set or none is active."""
        text = " ".join(title.split())
        status = "queued"
        if activate or self.active() is None:
            self._deactivate()
            status = "active"
        task = Task(self._next, text, status)
        self._next += 1
        self._tasks[task.id] = task
        return task

    def _deactivate(self) -> None:
        for task_id, task in list(self._tasks.items()):
            if task.status == "active":
                self._tasks[task_id] = Task(task.id, task.title, "queued")

    def activate(self, task_id: int) -> Task | None:
        """Make task `task_id` the active one; None when there is no such task."""
        task = self._tasks.get(task_id)
        if task is None:
            return None
        self._deactivate()
        updated = Task(task.id, task.title, "active")
        self._tasks[task_id] = updated
        return updated

    def done(self, task_id: int) -> Task | None:
        """Mark task `task_id` finished; None when there is no such task."""
        task = self._tasks.get(task_id)
        if task is None:
            return None
        updated = Task(task.id, task.title, "done")
        self._tasks[task_id] = updated
        return updated

    def get(self, task_id: int) -> Task | None:
        return self._tasks.get(task_id)

    def active(self) -> Task | None:
        for task in self._tasks.values():
            if task.status == "active":
                return task
        return None

    def list(self) -> list[Task]:
        return [self._tasks[task_id] for task_id in sorted(self._tasks)]

    def summary(self) -> str:
        live = [task for task in self.list() if task.status != "done"]
        return "\n".join(f"#{t.id} [{t.status}] {t.title}" for t in live) or "none"
