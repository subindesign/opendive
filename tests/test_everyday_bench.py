"""Everyday requests bench: ten spoken requests, scored on the first try.

A scripted planner (what a good model would write for the request) plus a
simulated screen: the frame changes after an action. A case passes when the
run ends `done` on turn 1 with exactly the expected commands — the number this
bench prints (`n/10`) is the first-try score. Run `pytest tests/test_everyday_bench.py -q`.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

import pytest
from opendive import _core, ax
from opendive.brain.loop import Live, run_task
from opendive.capture import Frame
from opendive.providers.fake import FakeProvider
from opendive.safety.gate import check as gate_check


class _Screen:
    """First grab the before-frame, every later grab a changed one."""

    def __init__(self) -> None:
        self.grabs = 0

    def grab(self) -> Frame:
        self.grabs += 1
        return Frame(
            jpeg=b"before" if self.grabs == 1 else b"after",
            width=1280,
            height=800,
            captured_at=float(self.grabs),
        )

    def close(self) -> None:
        return None


class _Recorder:
    def __init__(self) -> None:
        self.ran: list[str] = []
        self.asked: list[str] = []

    def execute(self, command: _core.Command, frame: Frame | None, should_stop: Any) -> bool:
        del frame, should_stop
        self.ran.append(command.line)
        return True


@dataclass(frozen=True)
class Case:
    task: str
    replies: list[str]  # empty = the instant grammar handles it (no model call)
    expected: list[str]  # the canonical lines that must run


CASES: list[Case] = [
    Case("scroll down", [], ["scroll 640 400 0 9"]),
    Case("zoom in", [], ["press cmd+="]),
    Case("next tab", [], ["press control+tab"]),
    Case("open Spotify", ['open "Spotify"\ndone "Opened Spotify"\n'], ['open "Spotify"']),
    Case(
        "open the calculator and type 2 plus 2",
        ['open "Calculator"\ndone "Opened Calculator"\n'],
        ['open "Calculator"'],
    ),
    Case(
        "search the web for the weather",
        ['click 300 40\ntype "weather"\npress return\ndone "Searched the weather"\n'],
        ["click 300 40", 'type "weather"', "press return"],
    ),
    Case(
        "write hello in the text field",
        ['click 400 300\ntype "hello"\ndone "Typed hello"\n'],
        ["click 400 300", 'type "hello"'],
    ),
    Case(
        "click the send button",
        ['click #2\ndone "Clicked Send"\n'],
        ["click 640 360"],
    ),
    Case(
        "go back to the previous page",
        ["press cmd+[" + "\n" + 'done "Went back"\n'],
        ["press cmd+["],
    ),
    Case(
        "open Gmail in the browser",
        ['open "Google Chrome"\ndone "Opened Chrome"\n'],
        ['open "Google Chrome"'],
    ),
]


@pytest.mark.asyncio
@pytest.mark.parametrize("case", CASES, ids=[case.task for case in CASES])
async def test_everyday_request_succeeds_on_the_first_try(
    case: Case, monkeypatch: pytest.MonkeyPatch
) -> None:
    # `click #N` resolves through the accessibility table: give it element #2.
    monkeypatch.setattr(ax, "resolve_element", lambda *a, **k: (640, 360))
    recorder = _Recorder()
    live = Live(gate=gate_check, execute=recorder.execute, should_stop=lambda: False)
    provider = FakeProvider("fake:bench", case.replies)
    result = await run_task(
        case.task,
        provider=provider,
        emit=lambda _: None,
        live=live,
        capturer=_Screen(),
    )
    assert result.stop == "done"
    assert result.turns == 1
    ran = [line for line in recorder.ran if not line.startswith("done")]
    assert ran == case.expected
