"""Phase 6: History records, six-clock steps, notes, waits and old-file reading."""

from __future__ import annotations

import json
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any

import pytest
from opendive import _core, history
from opendive.brain.loop import Live, run_task
from opendive.brain.report import TextReporter
from opendive.providers.fake import FakeProvider
from opendive.safety.gate import check as gate_check
from opendive.telemetry import Telemetry, new_run_path


def test_describe_command_plain_words() -> None:
    assert history.describe_command("click 10 20") == "Clicked at (10, 20)"
    assert history.describe_command("click 10 20 right") == "Clicked right at (10, 20)"
    assert history.describe_command("click #3") == "Clicked element #3"
    assert history.describe_command("double 5 6") == "Double-clicked at (5, 6)"
    assert history.describe_command("drag 1 2 3 4") == "Dragged from (1, 2) to (3, 4)"
    assert history.describe_command("move 7 8") == "Moved to (7, 8)"
    assert history.describe_command("scroll down") == "Scrolled down"
    assert history.describe_command('type "hello world"') == 'Typed "hello world"'
    assert history.describe_command('type #2 "abc"') == 'Typed "abc" into element #2'
    assert history.describe_command("press cmd+s") == "Pressed cmd+s"
    assert history.describe_command('open "Safari"') == "Opened Safari"
    assert history.describe_command("wait 500") == "Waited 500 ms"
    assert history.describe_command('say "hi"') == 'Said "hi"'
    assert history.describe_command('done "all done"') == "Done: all done"
    assert history.describe_command('point "click the button"') == "Pointed: click the button"
    assert history.describe_command('circle 100 100 60 "here"') == "Drew a circle"
    assert history.describe_command("clear") == "Cleared the drawings"
    assert history.describe_command("nonsense here") == "nonsense here"
    assert history.describe_command("") == ""


def test_build_steps_six_clocks_and_wait_hatch() -> None:
    clocks = {
        "observe_ms": 10.0,
        "transport_ms": 20.0,
        "inference_ms": 30.0,
        "dispatch_ms": 5.0,
        "app_ms": 4.0,
        "feedback_ms": 6.0,
    }
    lines: list[dict[str, Any]] = [
        {
            "kind": "command",
            "line": "click 10 20",
            "ok": True,
            "act_ms": 5.0,
            "app_ms": 0.0,
            "waited_ms": 0.0,
        },
        {
            "kind": "command",
            "line": "press cmd+q",
            "ok": False,
            "act_ms": 2.0,
            "app_ms": 4.0,
            "waited_ms": 2500.0,
        },
        {"kind": "ignored", "line": ""},
    ]
    steps = history.build_steps(lines, clocks)
    assert [s["line"] for s in steps] == ["click 10 20", "press cmd+q"]
    first, second = steps
    # See/Send/Think land on the first action, Check on the last; Act/App per action.
    assert (first["see"], first["send"], first["think"]) == (10.0, 20.0, 30.0)
    assert first["check"] == 0.0
    assert (first["act"], first["app"]) == (5.0, 0.0)
    assert second["see"] == second["send"] == second["think"] == 0.0
    assert second["check"] == 6.0
    assert (second["act"], second["app"]) == (2.0, 4.0)
    assert second["waitedMs"] == 2500.0
    assert second["ok"] is False
    assert first["text"] == "Clicked at (10, 20)"
    assert first["totalMs"] == 65.0
    assert second["totalMs"] == 12.0


def test_build_steps_from_old_lines_uses_turn_clocks() -> None:
    clocks = {
        "observe_ms": 1.0,
        "transport_ms": 2.0,
        "inference_ms": 3.0,
        "dispatch_ms": 4.0,
        "app_ms": 5.0,
        "feedback_ms": 6.0,
    }
    steps = history.build_steps(
        [{"kind": "command", "line": "wait 5", "verdict": "", "ran": "false"}], clocks
    )
    assert len(steps) == 1
    step = steps[0]
    assert step["ok"] is True
    assert (step["see"], step["send"], step["think"]) == (1.0, 2.0, 3.0)
    assert step["act"] == 4.0
    assert step["app"] == 5.0
    assert step["check"] == 6.0
    assert step["totalMs"] == 21.0


def test_build_steps_marks_rejected_and_live_denied_failed() -> None:
    steps = history.build_steps(
        [
            {"kind": "rejected", "line": "clicko 1 2", "code": "unknown"},
            {"kind": "command", "line": "click 1 2", "verdict": "deny", "ran": "false"},
        ],
        {},
    )
    assert [step["ok"] for step in steps] == [False, False]


def test_copy_log_is_line_tab_seconds(tmp_path: Path) -> None:
    steps = [{"line": "click 10 20", "totalMs": 1234.0}, {"line": "wait 5", "totalMs": 500.0}]
    assert history.format_copy_log(steps) == "click 10 20\t1.23 s\nwait 5\t0.50 s"


def test_telemetry_scrubs_task_lines_said_text_and_note(tmp_path: Path) -> None:
    path = tmp_path / "run-20261219-101010.jsonl"
    secret = "sk-test1234567890abcdef"  # gitleaks:allow (fake test token)
    telemetry = Telemetry(path, run=path.stem, task=f"task with {secret}")
    telemetry.turn(
        turn=1,
        clocks={},
        lines=[
            {
                "kind": "command",
                "line": f'type "{secret}"',
                "verb": "type",
                "text": f"Typed {secret}",
                "said": f"said {secret}",
                "note": f"note {secret}",
            },
            {"kind": "rejected", "line": f"wat {secret}", "note": f"bad {secret}"},
        ],
    )
    telemetry.finish(turns=1, stop="done")
    raw = path.read_text(encoding="utf-8")
    assert secret not in raw
    turn_record = json.loads(raw.splitlines()[0])
    line = turn_record["lines"][0]
    assert line["line"].endswith('"***"')
    assert "***" in line["text"] and "***" in line["said"] and "***" in line["note"]
    run_record = json.loads(raw.splitlines()[-1])
    assert "***" in run_record["task"]
    assert all(secret not in step["line"] for step in run_record["steps"])


def test_telemetry_run_record_has_rich_fields(tmp_path: Path) -> None:
    path = tmp_path / "run-20261219-101010.jsonl"
    telemetry = Telemetry(path, run=path.stem, task="find weather")
    telemetry.turn(
        turn=1,
        clocks={
            "observe_ms": 10.0,
            "transport_ms": 20.0,
            "inference_ms": 30.0,
            "dispatch_ms": 5.0,
            "app_ms": 0.0,
            "feedback_ms": 6.0,
        },
        lines=[
            {
                "kind": "command",
                "line": "click 10 20",
                "verb": "click",
                "ran": "false",
                "ok": True,
                "text": "Clicked at (10, 20)",
                "act_ms": 5.0,
                "app_ms": 0.0,
                "said": "searching",
            },
            {
                "kind": "rejected",
                "line": "wat",
                "code": "unknown_verb",
                "ok": False,
                "text": "wat",
                "act_ms": 0.0,
                "app_ms": 0.0,
                "note": "unknown command",
            },
        ],
    )
    telemetry.finish(turns=1, stop="done", mode="dry-run", provider="fake:script")
    run_record = json.loads(path.read_text(encoding="utf-8").splitlines()[-1])
    assert run_record["type"] == "run"
    assert run_record["task"] == "find weather"
    assert run_record["mode"] == "dry-run"
    assert run_record["provider"] == "fake:script"
    assert run_record["duration_ms"] >= 0
    assert run_record["clocks"]["inference_ms"] == 30.0
    assert run_record["notes"] == ["searching", "unknown command"]
    assert [step["line"] for step in run_record["steps"]] == ["click 10 20", "wat"]
    assert [step["ok"] for step in run_record["steps"]] == [True, False]


@pytest.mark.asyncio
async def test_run_task_records_mode_provider_notes_and_steps(tmp_path: Path) -> None:
    path = new_run_path(tmp_path)
    telemetry = Telemetry(path, run=path.stem, task="search for X")
    provider = FakeProvider("fake:rich", ['click 10 20\ntype "hello"\n', 'done "All done"\n'])
    result = await run_task(
        "search for X",
        provider=provider,
        emit=lambda _: None,
        telemetry=telemetry,
        mode="dry-run",
    )
    assert result.stop == "done"
    run_record = json.loads(path.read_text(encoding="utf-8").splitlines()[-1])
    assert run_record["mode"] == "dry-run"
    assert run_record["provider"] == "fake:rich"
    assert run_record["duration_ms"] >= 0
    assert set(run_record["clocks"]) == {
        "observe_ms",
        "transport_ms",
        "inference_ms",
        "dispatch_ms",
        "app_ms",
        "feedback_ms",
    }
    assert "All done" in run_record["notes"]
    lines = [step["line"] for step in run_record["steps"]]
    assert lines == ["click 10 20", 'type "hello"', 'done "All done"']
    assert all(step["ok"] for step in run_record["steps"])
    for step in run_record["steps"]:
        assert set(history.STEP_CLOCKS) <= set(step)
        assert step["totalMs"] == pytest.approx(
            sum(step[name] for name in history.STEP_CLOCKS), abs=0.01
        )
        assert step["text"]
    # The turn clocks are attributed once: the first action sees the observe
    # clock and the last one carries the feedback clock.
    assert run_record["steps"][0]["see"] >= 0
    assert run_record["steps"][-1]["check"] >= 0
    assert run_record["steps"][1]["think"] >= 0


@pytest.mark.asyncio
async def test_a_confirmation_wait_is_recorded_in_waited_ms(tmp_path: Path) -> None:
    path = new_run_path(tmp_path)
    telemetry = Telemetry(path, run=path.stem, task="quit the app")

    class SlowConfirm(TextReporter):
        def __init__(self) -> None:
            super().__init__(lambda _: None)

        def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool:
            del turn, command, verdict
            time.sleep(0.02)
            return True

    ran: list[str] = []

    def execute(command: _core.Command, frame: Any, should_stop: Callable[[], bool]) -> bool:
        del frame, should_stop
        ran.append(command.line)
        return True

    live = Live(gate=gate_check, execute=execute, should_stop=lambda: False)
    provider = FakeProvider("fake:wait", ["press cmd+q\n", 'done "ok"\n'])
    await run_task(
        "quit the app",
        provider=provider,
        reporter=SlowConfirm(),
        live=live,
        telemetry=telemetry,
        mode="drive",
    )
    record = json.loads(path.read_text(encoding="utf-8").splitlines()[-1])
    assert record["mode"] == "drive"
    waited = [step for step in record["steps"] if step["line"] == "press cmd+q"]
    assert waited and waited[0]["waitedMs"] >= 15.0
    assert waited[0]["ok"] is True


def test_old_run_file_stays_readable(tmp_path: Path) -> None:
    old = tmp_path / "run-20200101-000000.jsonl"
    old.write_text(
        "\n".join(
            [
                json.dumps(
                    {
                        "type": "turn",
                        "run": old.stem,
                        "ts": "2020-01-01T00:00:00+00:00",
                        "turn": 1,
                        "observe_ms": 10.0,
                        "transport_ms": 20.0,
                        "inference_ms": 30.0,
                        "dispatch_ms": 5.0,
                        "app_ms": 0.0,
                        "feedback_ms": 6.0,
                        "command": 1,
                        "rejected": 0,
                        "ignored": 0,
                        "lines": [{"kind": "command", "line": "click 10 20", "verb": "click"}],
                    }
                ),
                json.dumps(
                    {
                        "type": "run",
                        "run": old.stem,
                        "ts": "2020-01-01T00:00:00+00:00",
                        "turns": 1,
                        "stop": "done",
                    }
                ),
            ]
        )
        + "\n",
        encoding="utf-8",
    )
    record = history.read_history_run(old)
    assert record["task"] == ""
    assert record["mode"] == ""
    assert record["state"] == "done"
    assert record["duration_ms"] == pytest.approx(71.0)
    assert record["notes"] == []
    assert len(record["steps"]) == 1
    step = record["steps"][0]
    assert step["line"] == "click 10 20"
    assert step["text"] == "Clicked at (10, 20)"
    assert step["ok"] is True
    assert step["see"] == 10.0
    assert step["act"] == 5.0
    assert step["check"] == 6.0


def test_a_file_without_a_run_record_is_active(tmp_path: Path) -> None:
    path = tmp_path / "run-20261219-120000.jsonl"
    path.write_text(
        json.dumps({"type": "turn", "turn": 1, "lines": [{"kind": "command", "line": "wait 5"}]})
        + "\n",
        encoding="utf-8",
    )
    record = history.read_history_run(path)
    assert record["state"] == "active"
    assert record["stop"] == ""


def test_load_runs_orders_newest_first_and_keeps_200(tmp_path: Path) -> None:
    from datetime import UTC, datetime, timedelta

    base = datetime(2026, 1, 1, tzinfo=UTC)
    for i in range(205):
        when = base + timedelta(seconds=i)
        path = tmp_path / f"run-{when.strftime('%Y%m%d-%H%M%S')}.jsonl"
        path.write_text(
            json.dumps(
                {
                    "type": "run",
                    "run": path.stem,
                    "ts": when.isoformat(),
                    "task": f"task {i}",
                    "turns": 0,
                    "stop": "done",
                    "mode": "dry-run",
                }
            )
            + "\n",
            encoding="utf-8",
        )
    runs = history.load_runs(tmp_path)
    assert len(runs) == history.RUN_KEEP == 200
    assert runs[0]["task"] == "task 204"
    assert "task 4" not in {run["task"] for run in runs}
    assert history.load_runs(tmp_path / "missing") == []
    assert history.load_runs(tmp_path, limit=2)[0]["task"] == "task 204"


def test_load_runs_orders_same_second_suffix_numerically(tmp_path: Path) -> None:
    for suffix in ("", "-2", "-4"):
        path = tmp_path / f"run-20261219-101010{suffix}.jsonl"
        path.write_text(
            json.dumps(
                {
                    "type": "run",
                    "ts": "2026-12-19T10:10:10+00:00",
                    "task": suffix or "base",
                    "turns": 0,
                    "stop": "done",
                }
            )
            + "\n",
            encoding="utf-8",
        )
    tasks = [run["task"] for run in history.load_runs(tmp_path)]
    assert tasks == ["-4", "-2", "base"]
