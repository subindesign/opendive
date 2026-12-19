"""The JSON reporter: one JSON object per line, confirmations over stdin."""

from __future__ import annotations

import io
import json
import sys
from pathlib import Path

import pytest
from opendive import _core
from opendive.brain.loop import Live, run_task
from opendive.brain.report import JsonReporter
from opendive.capture import Frame
from opendive.providers.fake import FakeProvider
from opendive.safety.gate import check as gate_check


@pytest.mark.asyncio
async def test_json_reporter_emits_one_object_per_line() -> None:
    lines: list[str] = []
    reporter = JsonReporter(lines.append)
    provider = FakeProvider("fake:script", ["click 10 20\n", 'done "ok"\n'])
    await run_task("t", provider=provider, reporter=reporter)

    events = [json.loads(line) for line in lines]
    assert [event["type"] for event in events] == [
        "start",
        "turn",
        "command",
        "turn",
        "command",
        "end",
    ]
    assert events[0] == {
        "type": "start",
        "task": "t",
        "provider": "fake:script",
        "live": False,
    }
    assert events[2]["line"] == "click 10 20"
    assert events[2]["events"] == ["mouse.move 10 20", "mouse.down left", "mouse.up left"]
    assert events[-1] == {
        "type": "end",
        "stop": "done",
        "turns": 2,
        "commands": 2,
        "rejected": 0,
    }


@pytest.mark.asyncio
async def test_json_reporter_asks_confirmation_on_stdin(monkeypatch: pytest.MonkeyPatch) -> None:
    lines: list[str] = []
    reporter = JsonReporter(lines.append)
    monkeypatch.setattr(sys, "stdin", io.StringIO('{"id": 1, "answer": true}\n'))
    ran: list[str] = []

    def execute(command: _core.Command, frame: Frame | None, should_stop: object) -> bool:
        del frame, should_stop
        ran.append(command.line)
        return True

    live = Live(gate=gate_check, execute=execute, should_stop=lambda: False)
    provider = FakeProvider("fake:yes", ["press cmd+q\n", 'done "ok"\n'])
    await run_task("t", provider=provider, reporter=reporter, live=live)

    events = [json.loads(line) for line in lines]
    confirm = next(event for event in events if event["type"] == "confirm")
    assert confirm["id"] == 1
    assert confirm["line"] == "press cmd+q"
    assert confirm["code"] == "confirm_quit"
    assert ran == ["press cmd+q", 'done "ok"']
    outcomes = [event for event in events if event["type"] == "outcome"]
    assert outcomes[0]["ran"] is True
    assert outcomes[0]["verdict"] == "confirm"


@pytest.mark.asyncio
async def test_json_reporter_declined_confirmation_does_not_run(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    lines: list[str] = []
    reporter = JsonReporter(lines.append)
    monkeypatch.setattr(sys, "stdin", io.StringIO('{"id": 1, "answer": false}\n'))
    ran: list[str] = []

    def execute(command: _core.Command, frame: Frame | None, should_stop: object) -> bool:
        del frame, should_stop
        ran.append(command.line)
        return True

    live = Live(gate=gate_check, execute=execute, should_stop=lambda: False)
    provider = FakeProvider("fake:no", ["press cmd+q\n", 'done "ok"\n'])
    await run_task("t", provider=provider, reporter=reporter, live=live)

    assert ran == ['done "ok"']
    outcomes = [json.loads(line) for line in lines]
    declined = next(
        event for event in outcomes if event["type"] == "outcome" and event["ran"] is False
    )
    assert "declined" in declined["note"]


class _StubCapturer:
    def grab(self) -> Frame:
        return Frame(jpeg=b"\xff\xd8jpeg", width=10, height=8, captured_at=0.0)


@pytest.mark.asyncio
async def test_json_reporter_writes_the_frame_and_reports_it(tmp_path: Path) -> None:
    lines: list[str] = []
    reporter = JsonReporter(lines.append, frames_dir=tmp_path / "frames")
    provider = FakeProvider("fake:frame", ["wait 5\n", 'done "ok"\n'])
    await run_task(
        "t",
        provider=provider,
        reporter=reporter,
        capturer=_StubCapturer(),  # type: ignore[arg-type]
    )

    events = [json.loads(line) for line in lines]
    frame = next(event for event in events if event["type"] == "frame")
    assert frame["width"] == 10
    assert frame["height"] == 8
    assert Path(frame["path"]).read_bytes() == b"\xff\xd8jpeg"
