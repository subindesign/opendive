"""P9 extras: credential scrubbing and --no-confirm."""

from __future__ import annotations

import pytest
from opendive import _core
from opendive.brain.loop import Live, run_task
from opendive.providers.fake import FakeProvider
from opendive.redact import scrub


def test_scrub_removes_credentials() -> None:
    assert scrub("key sk-ant-abcdefghijklmnop1234 here") == "key *** here"
    assert scrub("sk-ABCDEFGHIJKLMNOP12345678") == "***"
    assert scrub("ghp_abcdefghijklmnopqrstuvwxyz0123") == "***"
    assert scrub("AIza" + "x" * 35) == "***"
    assert "***" in scrub("Authorization: Bearer abcdefghijklmnop123456")
    assert "***" in scrub("api_key=supersecret")
    assert scrub("plain text with no secrets") == "plain text with no secrets"


@pytest.mark.asyncio
async def test_no_confirm_turns_a_confirm_verdict_into_a_refusal() -> None:
    executed: list[str] = []

    def execute(command: _core.Command, frame: object, should_stop: object) -> bool:
        executed.append(command.line)
        return True

    live = Live(
        gate=lambda command: _core.gate_check(command, risk_score=0.9),
        execute=execute,
        should_stop=lambda: False,
    )
    provider = FakeProvider("fake:x", ['type "hi"\n', 'done "ok"\n'])
    result = await run_task(
        "do the thing", provider=provider, emit=lambda _: None, live=live, confirmations=False
    )
    first = result.dispatched[0]
    assert first.ran is False
    assert "--no-confirm" in first.note
    assert executed == []
    assert result.stop == "done"
