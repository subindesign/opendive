"""M2: the planner loop — stop reasons, feedback to the model, telemetry."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator, Callable
from pathlib import Path

import pytest
from opendive import _core
from opendive.brain.loop import Dispatched, Live, run_task
from opendive.brain.report import TextReporter
from opendive.capture import CaptureTimeout, Frame
from opendive.providers.base import Message
from opendive.providers.fake import FakeProvider
from opendive.safety.gate import GateUnavailable
from opendive.safety.gate import check as gate_check
from opendive.telemetry import (
    Telemetry,
    format_history,
    format_replay,
    latest_run,
    list_runs,
    new_run_path,
    read_run,
)


class Recorder:
    def __init__(self) -> None:
        self.lines: list[str] = []
        self.seen: list[list[Message]] = []

    def emit(self, line: str) -> None:
        self.lines.append(line)


class WatchingProvider:
    """Wraps a provider and remembers the messages every stream call saw."""

    name = "watching"

    def __init__(self, provider: FakeProvider, recorder: Recorder) -> None:
        self._provider = provider
        self._recorder = recorder

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        self._recorder.seen.append(list(messages))
        return self._provider.stream(messages, max_tokens=max_tokens)


@pytest.mark.asyncio
async def test_done_stops_and_feedback_lists_results() -> None:
    recorder = Recorder()
    provider = WatchingProvider(
        FakeProvider("fake:x", ["click 10 20\nclick 5\n", 'done "ok"\n']), recorder
    )
    result = await run_task("t", provider=provider, emit=recorder.emit)

    assert result.stop == "done"
    assert result.turns == 2
    assert [item.kind for item in result.dispatched] == ["command", "rejected", "command"]
    assert result.dispatched[0].events == [
        "mouse.move 10 20",
        "mouse.down left",
        "mouse.up left",
    ]
    assert result.dispatched[1].code == "needs_coords"

    second = recorder.seen[1]
    assert [m.role for m in second] == ["system", "user", "assistant", "user"]
    feedback = second[3].content
    assert "click 10 20 → NOT executed (dry run); would post: mouse.move 10 20" in feedback
    assert "click 5 → rejected (needs_coords)" in feedback


@pytest.mark.asyncio
async def test_empty_reply_stops() -> None:
    result = await run_task("t", provider=FakeProvider("fake:empty", []), emit=lambda _: None)
    assert result.stop == "empty_reply"
    assert result.turns == 2  # one nudge, then give up


@pytest.mark.asyncio
async def test_prose_only_reply_is_nudged_once_then_stops_with_no_commands() -> None:
    recorder = Recorder()
    provider = WatchingProvider(
        FakeProvider("fake:prose", ["just some thoughts here\n", "still just prose\n"]),
        recorder,
    )
    result = await run_task("t", provider=provider, emit=recorder.emit)
    assert result.stop == "no_commands"
    assert result.turns == 2
    assert [item.kind for item in result.dispatched] == ["ignored", "ignored"]
    assert "no valid command lines" in recorder.seen[1][-1].content


@pytest.mark.asyncio
async def test_max_turns_is_the_backstop() -> None:
    result = await run_task(
        "t",
        provider=FakeProvider("fake:loop", endless="wait 100\n"),
        max_turns=3,
        emit=lambda _: None,
    )
    assert result.stop == "max_turns"
    assert result.turns == 3
    assert len(result.dispatched) == 3


@pytest.mark.asyncio
async def test_telemetry_records_every_turn(tmp_path: Path) -> None:
    path = new_run_path(tmp_path)
    telemetry = Telemetry(path, run=path.stem, task="t")
    provider = FakeProvider("fake:script", ["click 10 20\nwait 5\n", 'done "ok"\n'])

    await run_task("t", provider=provider, emit=lambda _: None, telemetry=telemetry)

    log = read_run(path)
    assert log.stop == "done"
    assert log.turns == 2
    assert [row.turn for row in log.rows] == [1, 2]
    assert log.rows[0].command == 2
    assert log.rows[1].command == 1
    assert set(log.rows[0].clocks) == {
        "observe_ms",
        "transport_ms",
        "inference_ms",
        "dispatch_ms",
        "app_ms",
        "feedback_ms",
    }
    table = format_replay(log)
    assert "stop done" in table
    assert "transport" in table
    assert latest_run(tmp_path) == path
    run_record = json.loads(path.read_text(encoding="utf-8").splitlines()[-1])
    assert run_record["type"] == "run"
    assert run_record["task"] == "t"
    summary = list_runs(tmp_path)[0]
    assert summary["id"] == path.stem
    assert summary["task"] == "t"
    assert summary["turns"] == 2
    assert summary["commands"] == 3
    assert summary["rejected"] == 0
    assert summary["stop"] == "done"


def test_list_runs_orders_newest_first_and_sums_turns(tmp_path: Path) -> None:
    older = tmp_path / "run-20200101-000000.jsonl"
    older.write_text(
        "\n".join(
            [
                json.dumps(
                    {
                        "type": "turn",
                        "run": older.stem,
                        "ts": "2020-01-01T00:00:00+00:00",
                        "turn": 1,
                        "command": 2,
                        "rejected": 1,
                        "ignored": 0,
                    }
                ),
                json.dumps(
                    {
                        "type": "run",
                        "run": older.stem,
                        "ts": "2020-01-01T00:00:00+00:00",
                        "turns": 1,
                        "stop": "max_turns",
                    }
                ),
            ]
        )
        + "\n",
        encoding="utf-8",
    )
    newer_path = new_run_path(tmp_path)
    telemetry = Telemetry(newer_path, run=newer_path.stem, task="scroll down")
    telemetry.turn(
        turn=1, clocks={}, lines=[{"kind": "command"}, {"kind": "rejected"}, {"kind": "rejected"}]
    )
    telemetry.turn(turn=2, clocks={}, lines=[{"kind": "command"}])
    telemetry.finish(turns=2, stop="done")

    runs = list_runs(tmp_path)
    assert [run["id"] for run in runs] == [newer_path.stem, older.stem]
    newest, old = runs
    assert newest["task"] == "scroll down"
    assert newest["turns"] == 2
    assert newest["commands"] == 2
    assert newest["rejected"] == 2
    assert newest["stop"] == "done"
    assert isinstance(newest["ts"], float)
    assert old["task"] == ""
    assert old["turns"] == 1
    assert old["commands"] == 2
    assert old["rejected"] == 1
    assert old["stop"] == "max_turns"
    assert old["ts"] == 1577836800.0
    assert list_runs(tmp_path, limit=1) == [newest]
    assert list_runs(tmp_path / "missing") == []
    table = format_history(runs)
    assert newer_path.stem in table
    assert "scroll down" in table
    assert "max_turns" in table


# --- M4: live dispatch through the gate -------------------------------------


class ScriptedReporter(TextReporter):
    """TextReporter with silent output, recording what it was asked."""

    def __init__(self, answers: dict[str, bool] | None = None) -> None:
        super().__init__(lambda _: None)
        self.asked: list[str] = []
        self._answers = answers or {}

    def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool:
        del turn, verdict
        self.asked.append(command.line)
        return self._answers.get(command.line, False)


def _executor(ran: list[str]) -> Callable[[_core.Command, Frame | None, Callable[[], bool]], bool]:
    def execute(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        del frame, should_stop
        ran.append(command.line)
        return True

    return execute


@pytest.mark.asyncio
async def test_live_gates_each_command() -> None:
    ran: list[str] = []
    reporter = ScriptedReporter()
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = FakeProvider(
        "fake:live",
        [
            'click 10 20\ntype "sudo rm -rf /"\n',
            "press cmd+q\n",
            'done "ok"\n',
        ],
    )
    result = await run_task("t", provider=provider, reporter=reporter, live=live)

    assert result.stop == "done"
    by_line = {item.line: item for item in result.dispatched if item.kind == "command"}
    assert by_line["click 10 20"].ran
    assert by_line["click 10 20"].verdict == "allow"
    assert reporter.asked == ["press cmd+q"]
    assert not by_line["press cmd+q"].ran
    assert by_line["press cmd+q"].verdict == "confirm"
    assert "declined" in by_line["press cmd+q"].note
    assert by_line['type "sudo rm -rf /"'].verdict == "deny"
    assert not by_line['type "sudo rm -rf /"'].ran
    assert ran == ["click 10 20", 'done "ok"']


@pytest.mark.asyncio
async def test_live_confirmed_command_runs() -> None:
    ran: list[str] = []
    reporter = ScriptedReporter({"press cmd+q": True})
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = FakeProvider("fake:yes", ["press cmd+q\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, reporter=reporter, live=live)
    assert ran == ["press cmd+q", 'done "ok"']
    assert result.stop == "done"


@pytest.mark.asyncio
async def test_kill_switch_stops_before_the_next_command() -> None:
    ran: list[str] = []
    flag = {"stop": False}

    class StoppingReporter(ScriptedReporter):
        def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool:
            del turn, command, verdict
            flag["stop"] = True
            return True

    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: flag["stop"])
    provider = FakeProvider("fake:kill", ["press cmd+q\nclick 10 20\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, reporter=StoppingReporter(), live=live)
    assert result.stop == "stopped"
    assert ran == []


@pytest.mark.asyncio
async def test_a_broken_gate_denies_and_does_not_run() -> None:
    ran: list[str] = []

    def broken(command: _core.Command) -> _core.Verdict:
        del command
        raise GateUnavailable("boom")

    live = Live(gate=broken, execute=_executor(ran), should_stop=lambda: False)
    provider = FakeProvider("fake:broken", ["click 10 20\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, emit=lambda _: None, live=live)
    first = result.dispatched[0]
    assert first.verdict == "deny"
    assert not first.ran
    assert "click 10 20" not in ran


class _HangingCapturer:
    def grab(self) -> Frame:
        raise CaptureTimeout("screen grab took longer than 4.0s")


@pytest.mark.asyncio
async def test_a_hanging_capture_is_skipped_not_fatal() -> None:
    provider = FakeProvider("fake:hang", ["wait 5\n", 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        capturer=_HangingCapturer(),  # type: ignore[arg-type]
    )
    assert result.stop == "done"
    assert [item.line for item in result.dispatched] == ["wait 5", 'done "ok"']


@pytest.mark.asyncio
async def test_an_empty_reply_gets_one_nudge() -> None:
    provider = FakeProvider("fake:empty", ["", 'done "ok"\n'])
    result = await run_task("t", provider=provider, emit=lambda _: None)
    assert result.stop == "done"
    assert [item.verb for item in result.dispatched if item.kind == "command"] == ["done"]


@pytest.mark.asyncio
async def test_two_empty_replies_stop_the_run() -> None:
    provider = FakeProvider("fake:empty2", ["", "", ""])
    result = await run_task("t", provider=provider, emit=lambda _: None)
    assert result.stop == "empty_reply"


def test_dry_run_feedback_says_nothing_was_executed() -> None:
    from opendive.brain.prompt import feedback_message

    item = Dispatched(kind="command", line="click 1 2", verb="click", events=["mouse.move 1 2"])
    text = feedback_message([item], dry_run=True)
    assert "NOT executed (dry run)" in text
    assert "do not retry" in text
    live_text = feedback_message([item])
    assert "ran: mouse.move 1 2" in live_text


# --- A3: the app-response clock ---------------------------------------------


class _FrameCapturer:
    """A capturer that always returns the same frame (no screen needed)."""

    def grab(self) -> Frame:
        return Frame(jpeg=b"x", width=100, height=100, captured_at=0.0)

    def close(self) -> None:
        return None


@pytest.mark.asyncio
async def test_dry_run_leaves_the_app_clock_at_zero(tmp_path: Path) -> None:
    path = new_run_path(tmp_path)
    telemetry = Telemetry(path, run=path.stem)
    provider = FakeProvider("fake:dryn", ["click 10 20\n", 'done "ok"\n'])
    await run_task("t", provider=provider, emit=lambda _: None, telemetry=telemetry)
    log = read_run(path)
    assert log.rows[0].clocks["app_ms"] == 0.0


@pytest.mark.asyncio
async def test_app_ms_is_the_time_the_executor_waited(tmp_path: Path) -> None:
    import time as _time

    path = new_run_path(tmp_path)
    telemetry = Telemetry(path, run=path.stem)

    def slow_execute(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        del command, frame, should_stop
        _time.sleep(0.02)
        return True

    live = Live(gate=gate_check, execute=slow_execute, should_stop=lambda: False)
    provider = FakeProvider("fake:app", ["click 10 20\n", 'done "ok"\n'])
    await run_task("t", provider=provider, emit=lambda _: None, live=live, telemetry=telemetry)

    log = read_run(path)
    assert log.rows[0].clocks["app_ms"] >= 15.0


@pytest.mark.asyncio
async def test_app_ms_for_an_observing_executor_ends_at_the_next_frame(tmp_path: Path) -> None:
    import time as _time

    path = new_run_path(tmp_path)
    telemetry = Telemetry(path, run=path.stem)

    def slow_post(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        del command, frame, should_stop
        _time.sleep(0.02)
        return True

    live = Live(
        gate=gate_check, execute=slow_post, should_stop=lambda: False, app_response="observe"
    )
    provider = FakeProvider("fake:obs", ["wait 5\n", 'done "ok"\n'])
    await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        live=live,
        telemetry=telemetry,
        capturer=_FrameCapturer(),
    )

    log = read_run(path)
    assert log.rows[0].clocks["app_ms"] == 0.0
    assert log.rows[1].clocks["app_ms"] >= 15.0


@pytest.mark.asyncio
async def test_instant_command_skips_the_model() -> None:
    provider = FakeProvider("fake:unused", [])
    result = await run_task("scroll down", provider=provider, emit=lambda _: None)
    assert result.stop == "done"
    assert result.turns == 1
    assert result.dispatched[0].verb == "scroll"
    assert result.dispatched[0].line == "scroll 0 0 0 9"


@pytest.mark.asyncio
async def test_a_non_instant_task_still_calls_the_model() -> None:
    provider = FakeProvider("fake:none", ['done "ok"\n'])
    result = await run_task("make some coffee", provider=provider, emit=lambda _: None)
    assert result.stop == "done"
    assert result.dispatched[0].verb == "done"


# --- C2/C5: verification (settle, checked done) and guards -----------------


class _ConstantCapturer:
    """Always the same frame: the screen never changes."""

    def grab(self) -> Frame:
        return Frame(jpeg=b"same", width=100, height=100, captured_at=0.0)

    def close(self) -> None:
        return None


class _ThenChangedCapturer:
    """The first grab is the before-frame; every later grab is a new screen."""

    def __init__(self) -> None:
        self.grabs = 0

    def grab(self) -> Frame:
        self.grabs += 1
        return Frame(
            jpeg=b"first" if self.grabs == 1 else b"second",
            width=100,
            height=100,
            captured_at=float(self.grabs),
        )

    def close(self) -> None:
        return None


@pytest.mark.asyncio
async def test_done_is_refused_when_the_screen_did_not_change() -> None:
    ran: list[str] = []
    recorder = Recorder()
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = WatchingProvider(
        FakeProvider(
            "fake:nochange",
            ["click 10 20\n", 'done "ok"\n', 'done "ok"\n', 'done "ok"\n'],
        ),
        recorder,
    )
    result = await run_task(
        "t", provider=provider, emit=recorder.emit, live=live, capturer=_ConstantCapturer()
    )
    assert result.stop == "done"
    assert result.turns == 4  # two refusals, the third done is taken
    assert "No visible screen change after `click 10 20`" in recorder.seen[2][-1].content


@pytest.mark.asyncio
async def test_done_is_taken_when_the_screen_changed() -> None:
    ran: list[str] = []
    recorder = Recorder()
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = WatchingProvider(
        FakeProvider("fake:changed", ["click 10 20\n", 'done "ok"\n']), recorder
    )
    result = await run_task(
        "t", provider=provider, emit=recorder.emit, live=live, capturer=_ThenChangedCapturer()
    )
    assert result.stop == "done"
    assert result.turns == 2


@pytest.mark.asyncio
async def test_a_rejected_line_skips_the_rest_of_the_reply() -> None:
    provider = FakeProvider("fake:skip", ["click 5\nclick 10 20\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, emit=lambda _: None)
    assert result.stop == "done"
    assert [item.kind for item in result.dispatched] == ["rejected", "command"]
    assert [item.line for item in result.dispatched] == ["click 5", 'done "ok"']
    assert all(item.line != "click 10 20" for item in result.dispatched)


@pytest.mark.asyncio
async def test_the_third_identical_line_is_skipped_with_a_note() -> None:
    provider = FakeProvider(
        "fake:repeat",
        ["click 10 20\n", "click 10 20\n", "click 10 20\n", 'done "ok"\n'],
    )
    result = await run_task("t", provider=provider, emit=lambda _: None)
    assert result.stop == "done"
    skipped = [item for item in result.dispatched if item.note.startswith("skipped:")]
    assert len(skipped) == 1
    assert skipped[0].line == "click 10 20"


@pytest.mark.asyncio
async def test_three_all_refused_turns_stop_as_stuck() -> None:
    live = Live(gate=gate_check, execute=lambda c, f, s: False, should_stop=lambda: False)
    provider = FakeProvider("fake:stuck", ["move 1 2\n", "move 3 4\n", "move 5 6\n", "move 7 8\n"])
    result = await run_task("t", provider=provider, emit=lambda _: None, live=live)
    assert result.stop == "stuck"
    assert result.turns == 3


@pytest.mark.asyncio
async def test_instant_scroll_without_a_change_is_not_taken_as_done() -> None:
    ran: list[str] = []
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = FakeProvider("fake:scroll", ['done "a"\n', 'done "b"\n', 'done "c"\n'])
    result = await run_task(
        "scroll down",
        provider=provider,
        emit=lambda _: None,
        live=live,
        capturer=_ConstantCapturer(),
    )
    assert ran  # the scroll ran
    assert result.turns > 1  # the instant answer alone did not end the run


class _StepDoneDecider:
    """A decider that answers the loop's `step_done` judge from a script."""

    name = "judge"

    def __init__(self, answers: list[bool]) -> None:
        self._answers = answers
        self.calls: list[str] = []

    async def judge(self, kind: str, context: str) -> bool | None:
        self.calls.append(kind)
        return self._answers.pop(0) if self._answers else None


@pytest.mark.asyncio
async def test_a_step_done_no_refuses_done_and_keeps_going() -> None:
    ran: list[str] = []
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    # turn 1: needs_replan no; turn 2: step_done no; turn 3: step_done yes
    decider = _StepDoneDecider([False, False, True])
    provider = FakeProvider("fake:judge", ["click 10 20\n", 'done "ok"\n', 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        live=live,
        capturer=_ThenChangedCapturer(),
        decider=decider,
    )
    assert result.stop == "done"
    assert result.turns == 3
    assert decider.calls == ["needs_replan", "step_done", "step_done"]


@pytest.mark.asyncio
async def test_type_element_resolves_to_click_and_type(monkeypatch: pytest.MonkeyPatch) -> None:
    from opendive import ax

    monkeypatch.setattr(ax, "resolve_element", lambda *a, **k: (640, 360))
    provider = FakeProvider("fake:typeel", ['type #4 "hello"\n', 'done "ok"\n'])
    result = await run_task(
        "t", provider=provider, emit=lambda _: None, capturer=_ConstantCapturer()
    )
    assert result.stop == "done"
    lines = [item.line for item in result.dispatched if item.kind == "command"]
    assert "click 640 360" in lines
    assert 'type "hello"' in lines


@pytest.mark.asyncio
async def test_a_held_key_is_released_when_the_run_ends() -> None:
    ran: list[str] = []
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = FakeProvider("fake:hold", ["hold shift\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, live=live)
    assert result.stop == "done"
    assert "release all" in ran


@pytest.mark.asyncio
async def test_a_needs_replan_yes_asks_the_model_to_look_again() -> None:
    ran: list[str] = []
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    decider = _StepDoneDecider([True, True])
    provider = FakeProvider("fake:replan", ["click 10 20\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, emit=lambda _: None, live=live, decider=decider)
    assert result.stop == "done"
    assert decider.calls == ["needs_replan", "step_done"]


class _FakeGuard:
    """Records what the loop tells the focus guard; can refuse keyboard lines."""

    def __init__(self, refuse: str | None = None) -> None:
        self.refuse = refuse
        self.prompts = 0
        self.answered = 0
        self.refocus_calls = 0
        self.retargets = 0

    def note_prompt(self) -> None:
        self.prompts += 1

    def note_answered(self) -> None:
        self.answered += 1

    def refocus(self) -> str | None:
        self.refocus_calls += 1
        return self.refuse

    def still_in_front(self) -> str | None:
        return None

    def retarget(self) -> None:
        self.retargets += 1


@pytest.mark.asyncio
async def test_a_confirmed_keypress_is_refocused_to_the_task_app() -> None:
    guard = _FakeGuard()
    ran: list[str] = []
    reporter = ScriptedReporter({"press cmd+q": True})
    live = Live(
        gate=gate_check, execute=_executor(ran), should_stop=lambda: False, focus_guard=guard
    )
    provider = FakeProvider("fake:guard", ["press cmd+q\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, reporter=reporter, live=live)
    assert ran == ["press cmd+q", 'done "ok"']
    assert result.stop == "done"
    assert (guard.prompts, guard.answered, guard.refocus_calls, guard.retargets) == (1, 1, 1, 1)


@pytest.mark.asyncio
async def test_the_focus_guard_can_refuse_the_refocused_keypress() -> None:
    guard = _FakeGuard(refuse="refused (not in front): the app could not be brought back")
    ran: list[str] = []
    reporter = ScriptedReporter({"press cmd+q": True})
    live = Live(
        gate=gate_check, execute=_executor(ran), should_stop=lambda: False, focus_guard=guard
    )
    provider = FakeProvider("fake:guard2", ["press cmd+q\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, reporter=reporter, live=live)
    assert ran == ['done "ok"']
    press = next(i for i in result.dispatched if i.line == "press cmd+q")
    assert not press.ran and "not in front" in press.note
