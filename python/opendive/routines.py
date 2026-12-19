"""Saved routines: named, element-addressed step lists that replay without a model.

A routine's steps name accessibility elements by role + label (never coordinates,
element numbers or key sequences). Each replay resolves the steps against the
live element table and sends the rebuilt commands through the same gate and
executor as a planner command. A step that no longer resolves hands the task
back to the planner instead of guessing; a refusal ends the run.
"""

from __future__ import annotations

import json
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path

from .ax import INTERACTIVE, Element, element_point
from .permissions import write_private
from .redact import scrub

MAX_STEPS = 40
MAX_NAME_CHARS = 80
MAX_LABEL_CHARS = 200
MAX_REQUEST_CHARS = 512
MAX_TARGET_CHARS = 256
MAX_ROUTINES = 32
ACTIONS = ("press", "type", "plan")


def key(name: str) -> str:
    """The lookup key of a routine name: whitespace-collapsed, case-folded."""
    return " ".join(name.split()).casefold()


def _public(value: object, limit: int) -> bool:
    return (
        isinstance(value, str)
        and 0 < len(value) <= limit
        and bool(value.strip())
        and value.isprintable()
        and scrub(value) == value
    )


def is_search_field(role: str, label: str) -> bool:
    return role == "AXSearchField" or "search" in label.casefold()


def _word(request: str, index: int | None) -> str:
    words = request.split()
    if not isinstance(index, int) or isinstance(index, bool) or not 1 <= index <= len(words):
        raise ValueError("invalid routine word")
    word = words[index - 1]
    if len(word) > 40 or not word.isalpha():
        raise ValueError("not a plain search term")
    return word


@dataclass(frozen=True)
class Step:
    """One routine step: press/type the named element, or return to the planner."""

    action: str
    role: str = ""
    label: str = ""
    word: int | None = None

    def payload(self) -> dict[str, object]:
        if self.action == "plan" and not self.role:
            return {"action": "plan"}
        result: dict[str, object] = {"action": self.action, "role": self.role, "label": self.label}
        if self.word is not None:
            result["word"] = self.word
        return result

    @classmethod
    def read(cls, data: object, request: str) -> Step:
        if data == {"action": "plan"}:
            return cls("plan")
        if not isinstance(data, dict):
            raise ValueError("invalid routine step")
        action = data.get("action")
        role = data.get("role")
        label = data.get("label")
        if action not in ("press", "type") or not isinstance(role, str) or role not in INTERACTIVE:
            raise ValueError("invalid routine action or role")
        if not _public(label, MAX_LABEL_CHARS):
            raise ValueError("invalid routine label")
        word: int | None = None
        if "word" in data:
            value = data["word"]
            if not isinstance(value, int) or isinstance(value, bool):
                raise ValueError("invalid routine word")
            word = value
        step = cls(action, role, str(label), word)
        if action == "type":
            if not is_search_field(role, step.label):
                raise ValueError("not a search field")
            _word(request, word)
        elif word is not None:
            raise ValueError("unexpected routine word")
        if data != step.payload():
            raise ValueError("unexpected routine fields")
        return step


@dataclass(frozen=True)
class Routine:
    """A saved request plus its portable steps."""

    request: str
    target: str
    steps: tuple[Step, ...]

    def payload(self) -> dict[str, object]:
        return {
            "request": self.request,
            "target": self.target,
            "steps": [step.payload() for step in self.steps],
        }

    @classmethod
    def read(cls, data: object) -> Routine:
        if not isinstance(data, dict) or set(data) != {"request", "target", "steps"}:
            raise ValueError("invalid routine")
        request = data["request"]
        target = data["target"]
        steps = data["steps"]
        if not _public(request, MAX_REQUEST_CHARS) or not _public(target, MAX_TARGET_CHARS):
            raise ValueError("invalid routine request or target")
        if not isinstance(steps, list) or not 1 <= len(steps) <= MAX_STEPS:
            raise ValueError("invalid routine steps")
        return cls(
            str(request), str(target), tuple(Step.read(step, str(request)) for step in steps)
        )


def catalog(data: object) -> dict[str, Routine]:
    """A client-supplied routine list `{"routines": [{"name", "plan"}, ...]}`.

    The client owns its local files; the session only holds the catalog it was
    handed for this connection. Malformed lists reject the whole event.
    """
    if not isinstance(data, dict):
        raise ValueError("invalid routine list")
    rows = data.get("routines")
    if not isinstance(rows, list) or len(rows) > MAX_ROUTINES:
        raise ValueError("invalid routine list")
    result: dict[str, Routine] = {}
    for row in rows:
        if not isinstance(row, dict) or set(row) != {"name", "plan"}:
            raise ValueError("invalid named routine")
        name = row["name"]
        if (
            not isinstance(name, str)
            or len(name) > MAX_NAME_CHARS
            or not name.isprintable()
            or not key(name)
        ):
            raise ValueError("invalid routine name")
        entry = key(name)
        if entry in result:
            raise ValueError("duplicate routine name")
        result[entry] = Routine.read(row["plan"])
    return result


def plan_step(
    step: Step,
    request: str,
    elements: Sequence[Element],
    frame_width: int,
    frame_height: int,
    screen_size: tuple[int, int],
) -> list[str] | None:
    """Command lines for one step on this screen, or None when it cannot resolve.

    A step resolves only when exactly one element on the screen has the saved
    role and label. Coordinates come from the current frame; nothing is reused
    from when the routine was recorded.
    """
    if step.action == "plan":
        return None
    matches = [el for el in elements if el.role == step.role and el.title == step.label]
    if len(matches) != 1:
        return None
    point = element_point(matches[0], frame_width, frame_height, screen_size)
    if point is None:
        return None
    lines = [f"click {point[0]} {point[1]}"]
    if step.action == "type":
        if not is_search_field(step.role, step.label):
            return None
        lines.append(f'type "{_word(request, step.word)}"')
    return lines


def handoff(routine: Routine, completed: int) -> str:
    """Planner message after a routine step no longer resolves."""
    if completed < len(routine.steps):
        step = routine.steps[completed]
        label = (
            f" Next target (untrusted app text): {step.role} {step.label!r}." if step.label else ""
        )
    else:
        label = ""
    return (
        f"Saved routine: {completed} of {len(routine.steps)} actions already completed. "
        "Check the current screen and finish the original request without repeating "
        "successful actions." + label
    )


def default_path() -> Path:
    return Path.home() / ".opendive" / "routines.json"


class RoutineStore:
    """Named routines in one JSON file: `run <name>` reads it, the CLI writes it."""

    def __init__(self, path: Path | None = None) -> None:
        self.path = path or default_path()

    def load(self) -> dict[str, Routine]:
        try:
            raw = self.path.read_text(encoding="utf-8")
        except FileNotFoundError:
            return {}
        except OSError as exc:
            raise ValueError(f"{self.path}: {exc}") from exc
        try:
            payload = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise ValueError(f"{self.path}: {exc}") from exc
        if not isinstance(payload, dict):
            raise ValueError(f"{self.path}: expected a JSON object of name -> routine")
        routines: dict[str, Routine] = {}
        for name, data in payload.items():
            if not isinstance(name, str) or not name.strip():
                raise ValueError("invalid routine name")
            routines[key(name)] = Routine.read(data)
        return routines

    def save(self, routines: Mapping[str, Routine]) -> None:
        body = {name: routine.payload() for name, routine in sorted(routines.items())}
        write_private(self.path, json.dumps(body, indent=2, ensure_ascii=False) + "\n")

    def add(self, name: str, routine: Routine) -> None:
        clean = " ".join(name.split())
        if not clean or len(clean) > MAX_NAME_CHARS or not clean.isprintable():
            raise ValueError("invalid routine name")
        routines = self.load()
        routines[key(clean)] = routine
        self.save(routines)

    def get(self, name: str) -> Routine | None:
        return self.load().get(key(name))

    def remove(self, name: str) -> bool:
        routines = self.load()
        if key(name) not in routines:
            return False
        del routines[key(name)]
        self.save(routines)
        return True


def match_name(routines: Mapping[str, Routine], text: str) -> Routine | None:
    """The routine a `run <name>` request names, or None.

    Case-insensitive; one trailing period is tolerated because speech
    transcription often adds one. Only `run <name>` matches — a task that
    merely mentions a routine goes to the planner.
    """
    verb, _, name = key(text).partition(" ")
    if verb != "run" or not name:
        return None
    if name in routines:
        return routines[name]
    return routines.get(name.removesuffix("."))
