"""StreamGuard: a repeated, reordered or restarted chunk runs once (offline)."""

from __future__ import annotations

from collections.abc import AsyncIterator

import pytest
from opendive.brain.loop import run_task
from opendive.brain.stream_guard import StreamGuard
from opendive.providers.base import Delta, Message


def test_a_repeated_chunk_runs_once() -> None:
    guard = StreamGuard()
    out = "".join(
        guard.feed(chunk)
        for chunk in [
            Delta("click 10 20\n", 0),
            Delta("click 10 20\n", 0),
            Delta('done "ok"\n', 12),
        ]
    )
    assert out == 'click 10 20\ndone "ok"\n'
    assert guard.repeats == 1
    assert guard.diverged is None


def test_a_chunk_ahead_of_a_gap_waits_for_it() -> None:
    guard = StreamGuard()
    out = "".join([guard.feed(Delta('done "ok"\n', 12)), guard.feed(Delta("click 10 20\n", 0))])
    assert out == 'click 10 20\ndone "ok"\n'
    assert guard.reordered == 1


def test_a_different_restart_diverges_and_cuts_the_turn() -> None:
    guard = StreamGuard()
    assert guard.feed(Delta("click 10 20\n", 0)) == "click 10 20\n"
    assert guard.feed(Delta("click 30 40\n", 0, attempt=1)) == ""
    assert guard.diverged is not None
    assert guard.feed(Delta("more", 12, attempt=1)) == ""


def test_a_matching_restart_only_sends_the_new_text() -> None:
    guard = StreamGuard()
    assert guard.feed(Delta("click 10 20\n", 0)) == "click 10 20\n"
    assert guard.feed(Delta("click 10 20\n", 0, attempt=1)) == ""
    assert guard.feed(Delta('done "ok"\n', 12, attempt=1)) == 'done "ok"\n'
    assert guard.restarts == 1


def test_plain_str_deltas_pass_through_unchanged() -> None:
    guard = StreamGuard()
    assert guard.feed("scroll down\n") == "scroll down\n"
    assert guard.feed("scroll down\n") == "scroll down\n"


class _DuplicateProvider:
    """Streams the same reply twice: the repeated chunks must run once."""

    name = "dup"

    def __init__(self) -> None:
        self.calls = 0

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        del messages, max_tokens

        async def gen() -> AsyncIterator[str]:
            self.calls += 1
            if self.calls > 1:
                return
            yield Delta("click 10 20\n", 0)
            yield Delta("click 10 20\n", 0)  # the transport hands it over again
            yield Delta('done "ok"\n', 12)

        return gen()


@pytest.mark.asyncio
async def test_a_duplicated_chunk_executes_the_line_once() -> None:
    result = await run_task("t", provider=_DuplicateProvider(), emit=lambda _: None)
    assert result.stop == "done"
    clicks = [item for item in result.dispatched if item.verb == "click"]
    assert len(clicks) == 1
