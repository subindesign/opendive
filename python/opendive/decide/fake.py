"""Scripted decider for tests: answers come from a dict, calls are recorded."""

from __future__ import annotations

from .. import _core


class FakeDecider:
    name = "fake"

    def __init__(self, answers: dict[str, float] | None = None, default: float = 0.0) -> None:
        self.answers = answers or {}
        self.default = default
        self.calls: list[str] = []

    def risk(self, command: _core.Command) -> float:
        self.calls.append(command.line)
        return self.answers.get(command.verb, self.default)
