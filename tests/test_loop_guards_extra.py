"""Extra loop-guard coverage: refused streaks, repeat guard, held inputs, focus guard, judges."""

from __future__ import annotations

import json
import os
from collections.abc import AsyncIterator, Callable
from pathlib import Path

import pytest
from opendive import _core
from opendive.brain.loop import (
    Dispatched,
    Live,
    _held_inputs,
    _let_go,
    _moves_focus,
    run_task,
    sends_keys,
)
from opendive.brain.report import TextReporter
from opendive.capture import Frame
from opendive.providers.base import Message
from opendive.providers.fake import FakeProvider
from opendive.safety.gate import check as gate_check

Execute = Callable[[_core.Command, Frame | None, Callable[[], bool]], bool]


class _Recorder:
    def __init__(self) -> None:
        self.lines: list[str] = []
        self.seen: list[list[Message]] = []

    def emit(self, line: str) -> None:
        self.lines.append(line)


class _WatchingProvider:
    """Wraps a provider and remembers the messages every stream call saw."""

    name = "watching"

    def __init__(self, provider: FakeProvider, recorder: _Recorder) -> None:
        self._provider = provider
        self._recorder = recorder

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        self._recorder.seen.append(list(messages))
        return self._provider.stream(messages, max_tokens=max_tokens)


class _Reporter(TextReporter):
    """TextReporter with silent output; answers confirms from a callable."""

    def __init__(self, answer: Callable[[_core.Command], bool] | None = None) -> None:
        super().__init__(lambda _: None)
        self.asked: list[str] = []
        self._answer = answer

    def confirm(self, turn: int, command: _core.Command, verdict: _core.Verdict) -> bool:
        del turn, verdict
        self.asked.append(command.line)
        return True if self._answer is None else self._answer(command)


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


class _Guard:
    """Records what the loop tells a focus guard; can refuse a keyboard line."""

    def __init__(self, *, refuse: str | None = None, moved: str | None = None) -> None:
        self.refuse = refuse
        self.moved = moved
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
        return self.moved

    def retarget(self) -> None:
        self.retargets += 1


class _RecordingJudge:
    """A decider that answers the loop's judges from a table and records the context."""

    name = "recording"

    def __init__(self, answers: dict[str, bool] | None = None, default: bool = True) -> None:
        self.answers = answers or {}
        self.default = default
        self.calls: list[tuple[str, str]] = []

    async def judge(self, kind: str, context: str) -> bool | None:
        self.calls.append((kind, context))
        return self.answers.get(kind, self.default)


class _NoneJudge:
    name = "none"

    async def judge(self, kind: str, context: str) -> bool | None:
        del kind, context
        return None


class _RaisingJudge:
    name = "raising"

    async def judge(self, kind: str, context: str) -> bool | None:
        del kind, context
        raise RuntimeError("judge exploded")


def _command(line: str) -> _core.Command:
    parsed = _core.parse_line(line)
    assert parsed.command is not None, line
    return parsed.command


def _executor(ran: list[str], *, result: Callable[[_core.Command], bool] | None = None) -> Execute:
    def execute(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        del frame, should_stop
        ran.append(command.line)
        return True if result is None else result(command)

    return execute


def _confirming_gate(command: _core.Command, **kwargs: object) -> _core.Verdict:
    """Confirm click/press/release; allow everything else (done, say, ...)."""
    del kwargs
    if command.verb in ("click", "press", "release"):
        return _core.gate_check(command, risk_score=0.9)
    return _core.gate_check(command)


def _audit_records() -> list[dict[str, object]]:
    path = Path(os.environ["OPENDIVE_AUDIT_LOG"])
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line]


def test_held_inputs_tracks_holds_releases_and_ignores_unrun_items() -> None:
    items = [
        Dispatched(kind="command", line="hold shift", verb="hold", ran=True),
        Dispatched(kind="command", line="hold cmd", verb="hold", ran=True),
        Dispatched(kind="command", line="release shift", verb="release", ran=True),
        Dispatched(kind="command", line="hold alt", verb="hold", ran=False),
        Dispatched(kind="rejected", line="hold ctrl"),
        Dispatched(kind="command", line="hold", verb="hold", ran=True),
    ]
    assert _held_inputs(items) == ["cmd"]
    assert _held_inputs([*items, Dispatched("command", "release all", "release", ran=True)]) == []
    assert _held_inputs([Dispatched("command", "hold", "hold", ran=True)]) == []
    mouse = [
        Dispatched("command", "hold mouse", "hold", ran=True),
        Dispatched("command", "release mouse", "release", ran=True),
    ]
    assert _held_inputs(mouse) == []
    assert _held_inputs([]) == []


@pytest.mark.parametrize(
    ("line", "sends", "moves"),
    [
        ('type "x"', True, True),
        ("press a", True, True),
        ("hold shift", True, False),
        ("hold return", True, False),
        ("hold mouse", False, False),
        ("release shift", False, False),
        ("release all", False, False),
        ("click 1 2", False, True),
        ("double 1 2", False, True),
        ("drag 1 2 3 4", False, True),
        ('open "Safari"', False, True),
        ("scroll 0 0 0 3", False, False),
        ("wait 100", False, False),
        ('say "hi"', False, False),
        ("clear", False, False),
    ],
)
def test_sends_keys_and_moves_focus_tables(line: str, sends: bool, moves: bool) -> None:
    command = _command(line)
    assert sends_keys(command) is sends, line
    assert _moves_focus(command) is moves, line


def test_let_go_releases_held_keys_and_audits() -> None:
    ran: list[str] = []
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    _let_go([Dispatched(kind="command", line="hold shift", verb="hold", ran=True)], live)
    assert ran == ["release all"]
    releases = [record for record in _audit_records() if record.get("event") == "release"]
    assert any(record.get("held") == ["shift"] for record in releases)


def test_let_go_does_nothing_without_live_or_holds() -> None:
    ran: list[str] = []
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    held = [Dispatched(kind="command", line="hold shift", verb="hold", ran=True)]
    _let_go(held, None)
    _let_go([], live)
    unran = [Dispatched(kind="command", line="hold shift", verb="hold", ran=False)]
    _let_go(unran, live)
    assert ran == []


def test_let_go_swallows_an_executor_error() -> None:
    def broken(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        del command, frame, should_stop
        raise RuntimeError("executor gone")

    live = Live(gate=gate_check, execute=broken, should_stop=lambda: False)
    _let_go([Dispatched(kind="command", line="hold shift", verb="hold", ran=True)], live)


@pytest.mark.asyncio
async def test_a_held_key_is_released_after_a_stopped_run() -> None:
    state = {"stop": False}
    ran: list[str] = []

    def execute(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        del frame, should_stop
        ran.append(command.line)
        if command.verb == "hold":
            state["stop"] = True
        return True

    live = Live(gate=gate_check, execute=execute, should_stop=lambda: state["stop"])
    provider = FakeProvider("fake:holdstop", ["hold shift\n"])
    result = await run_task("t", provider=provider, emit=lambda _: None, live=live)
    assert result.stop == "stopped"
    assert ran == ["hold shift", "release all"]


@pytest.mark.asyncio
async def test_a_successful_command_resets_the_refused_streak() -> None:
    ran: list[str] = []
    provider = FakeProvider(
        "fake:streak-reset",
        ["move 1 2\n", "move 3 4\n", "click 10 20\n", "move 5 6\n", "move 7 8\n", 'done "ok"\n'],
    )
    live = Live(
        gate=gate_check,
        execute=_executor(ran, result=lambda command: command.verb in ("click", "done")),
        should_stop=lambda: False,
    )
    result = await run_task("t", provider=provider, emit=lambda _: None, live=live)
    assert result.stop == "done"
    assert result.turns == 6
    assert "click 10 20" in ran


@pytest.mark.asyncio
async def test_wait_and_say_turns_neither_reset_nor_extend_the_refused_streak() -> None:
    ran: list[str] = []
    provider = FakeProvider(
        "fake:streak-neutral",
        [
            "click 10 20\n",
            "wait 5\n",
            "click 30 40\n",
            'say "hi"\n',
            "click 50 60\n",
            'done "ok"\n',
        ],
    )
    live = Live(
        gate=gate_check,
        execute=_executor(ran, result=lambda command: command.verb != "click"),
        should_stop=lambda: False,
    )
    result = await run_task("t", provider=provider, emit=lambda _: None, live=live)
    assert result.stop == "stuck"
    assert result.turns == 5


@pytest.mark.asyncio
async def test_rejected_lines_count_toward_the_stuck_streak() -> None:
    provider = FakeProvider(
        "fake:stuck-rejected", ["click 5\n", "click 5\n", "click 5\n", 'done "ok"\n']
    )
    live = Live(gate=gate_check, execute=_executor([]), should_stop=lambda: False)
    result = await run_task("t", provider=provider, emit=lambda _: None, live=live)
    assert result.stop == "stuck"
    assert result.turns == 3
    assert [item.code for item in result.dispatched] == [
        "needs_coords",
        "needs_coords",
        "needs_coords",
    ]


@pytest.mark.asyncio
async def test_repeating_say_lines_is_never_skipped() -> None:
    provider = FakeProvider("fake:say-repeat", ['say "hi"\n'] * 4 + ['done "ok"\n'])
    result = await run_task("t", provider=provider, emit=lambda _: None)
    assert result.stop == "done"
    assert result.turns == 5
    says = [item for item in result.dispatched if item.verb == "say"]
    assert [item.line for item in says] == ['say "hi"'] * 4
    assert all(not item.note.startswith("skipped:") for item in says)


@pytest.mark.asyncio
async def test_a_skipped_repeat_does_not_skip_the_rest_of_the_reply() -> None:
    provider = FakeProvider(
        "fake:repeat-rest",
        ["click 10 20\n", "click 10 20\n", "click 10 20\nclick 30 40\n", 'done "ok"\n'],
    )
    result = await run_task("t", provider=provider, emit=lambda _: None)
    assert result.stop == "done"
    assert result.turns == 4
    skipped = [item for item in result.dispatched if item.note.startswith("skipped:")]
    assert [item.line for item in skipped] == ["click 10 20"]
    assert "click 30 40" in [item.line for item in result.dispatched]


@pytest.mark.asyncio
async def test_the_focus_guard_is_only_consulted_for_confirms_and_keyboard_lines() -> None:
    guard = _Guard()
    ran: list[str] = []
    live = Live(
        gate=_confirming_gate,
        execute=_executor(ran),
        should_stop=lambda: False,
        focus_guard=guard,
    )
    provider = FakeProvider("fake:guard-select", ["click 10 20\n", "press a\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, reporter=_Reporter(), live=live)
    assert result.stop == "done"
    assert ran == ["click 10 20", "press a", 'done "ok"']
    assert (guard.prompts, guard.answered, guard.refocus_calls, guard.retargets) == (2, 2, 1, 2)


@pytest.mark.asyncio
async def test_release_is_never_refocused() -> None:
    guard = _Guard()
    ran: list[str] = []
    live = Live(
        gate=_confirming_gate,
        execute=_executor(ran),
        should_stop=lambda: False,
        focus_guard=guard,
    )
    provider = FakeProvider("fake:guard-release", ["release shift\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, reporter=_Reporter(), live=live)
    assert result.stop == "done"
    assert ran == ["release shift", 'done "ok"']
    assert (guard.prompts, guard.answered, guard.refocus_calls, guard.retargets) == (1, 1, 0, 0)


@pytest.mark.asyncio
async def test_the_still_in_front_check_can_refuse_a_keyboard_line() -> None:
    guard = _Guard(moved="refused (moved before send): the app left the front")
    ran: list[str] = []
    live = Live(
        gate=_confirming_gate,
        execute=_executor(ran),
        should_stop=lambda: False,
        focus_guard=guard,
    )
    provider = FakeProvider("fake:guard-moved", ["press a\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, reporter=_Reporter(), live=live)
    assert result.stop == "done"
    assert ran == ['done "ok"']
    press = next(item for item in result.dispatched if item.line == "press a")
    assert not press.ran and "moved before send" in press.note
    assert (guard.prompts, guard.answered, guard.refocus_calls) == (1, 1, 1)


@pytest.mark.asyncio
async def test_a_failing_context_reader_is_ignored() -> None:
    seen: list[dict[str, object]] = []

    def spy(command: _core.Command, **kwargs: object) -> _core.Verdict:
        seen.append(kwargs)
        return _core.gate_check(command)

    def broken_context() -> str | None:
        raise RuntimeError("ax read failed")

    ran: list[str] = []
    live = Live(
        gate=spy,
        execute=_executor(ran),
        should_stop=lambda: False,
        context=broken_context,
    )
    provider = FakeProvider("fake:context-broken", ["click 10 20\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, emit=lambda _: None, live=live)
    assert result.stop == "done"
    assert ran == ["click 10 20", 'done "ok"']
    assert seen == [{}, {}]


@pytest.mark.asyncio
async def test_context_from_the_focus_reader_reaches_the_gate() -> None:
    ran: list[str] = []
    reporter = _Reporter(answer=lambda _: False)
    live = Live(
        gate=gate_check,
        execute=_executor(ran),
        should_stop=lambda: False,
        context=lambda: "AXTextArea Message",
    )
    provider = FakeProvider("fake:context-send", ["press return\n", 'done "ok"\n'])
    result = await run_task("t", provider=provider, reporter=reporter, live=live)
    assert result.stop == "done"
    assert reporter.asked == ["press return"]
    assert ran == ['done "ok"']
    press = next(item for item in result.dispatched if item.line == "press return")
    assert press.verdict == "confirm" and not press.ran
    assert "declined" in press.note


@pytest.mark.asyncio
async def test_the_step_done_judge_sees_the_task_claim_screenshot_and_ran_commands() -> None:
    ran: list[str] = []
    decider = _RecordingJudge({"needs_replan": False, "step_done": True})
    live = Live(gate=gate_check, execute=_executor(ran), should_stop=lambda: False)
    provider = FakeProvider("fake:judge-context", ["click 10 20\n", 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        live=live,
        capturer=_ThenChangedCapturer(),
        decider=decider,
    )
    assert result.stop == "done"
    assert [kind for kind, _ in decider.calls] == ["needs_replan", "step_done"]
    replan_context = decider.calls[0][1]
    assert "Task: t" in replan_context
    assert "The assistant wrote: click 10 20" in replan_context
    assert "The screenshot after the last action is 100x100 pixels." in replan_context
    assert "Commands that ran this turn: click 10 20" in replan_context
    done_context = decider.calls[1][1]
    assert "Task: t" in done_context
    assert 'The assistant wrote: done "ok"' in done_context
    assert "100x100" in done_context
    assert "Commands that ran this turn" not in done_context


@pytest.mark.asyncio
async def test_needs_replan_adds_a_hint_only_when_the_judge_says_yes() -> None:
    for replan in (False, True):
        recorder = _Recorder()
        provider = _WatchingProvider(
            FakeProvider("fake:replan-hint", ["click 10 20\n", 'done "ok"\n']), recorder
        )
        live = Live(gate=gate_check, execute=_executor([]), should_stop=lambda: False)
        decider = _RecordingJudge({"needs_replan": replan, "step_done": True})
        result = await run_task(
            "t", provider=provider, emit=recorder.emit, live=live, decider=decider
        )
        assert result.stop == "done"
        feedback = recorder.seen[1][-1].content
        if replan:
            assert "may not show what the plan expected" in feedback
        else:
            assert "may not show what the plan expected" not in feedback


@pytest.mark.asyncio
async def test_done_refusals_are_capped_at_two_even_when_the_judge_keeps_saying_no() -> None:
    decider = _RecordingJudge(default=False)
    provider = FakeProvider(
        "fake:done-cap", ["click 10 20\n", 'done "ok"\n', 'done "ok"\n', 'done "ok"\n']
    )
    live = Live(gate=gate_check, execute=_executor([]), should_stop=lambda: False)
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        live=live,
        capturer=_ThenChangedCapturer(),
        decider=decider,
    )
    assert result.stop == "done"
    assert result.turns == 4
    assert [kind for kind, _ in decider.calls] == [
        "needs_replan",
        "step_done",
        "step_done",
        "step_done",
    ]


@pytest.mark.asyncio
@pytest.mark.parametrize("decider", [_NoneJudge(), _RaisingJudge()])
async def test_a_decider_that_cannot_judge_does_not_block_done(decider: object) -> None:
    provider = FakeProvider("fake:judge-none", ["click 10 20\n", 'done "ok"\n'])
    live = Live(gate=gate_check, execute=_executor([]), should_stop=lambda: False)
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        live=live,
        capturer=_ThenChangedCapturer(),
        decider=decider,
    )
    assert result.stop == "done"
    assert result.turns == 2
