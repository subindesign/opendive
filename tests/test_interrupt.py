"""Listen-only user-input monitor: real input interrupts, Esc x2 kills, own events ignored."""

from __future__ import annotations

import pytest
from opendive.act.interrupt import UserInputMonitor
from opendive.safety.killswitch import ESCAPE_KEYCODE, KillSwitch


def test_our_own_injected_events_are_ignored() -> None:
    monitor = UserInputMonitor(KillSwitch())
    monitor.handle("key_down", 5, tagged=True, now=10.0)
    assert monitor.last_user_input is None
    assert monitor.user_events == 0
    assert monitor.idle_for() == float("inf")


def test_real_input_updates_the_clock_and_is_reported() -> None:
    seen: list[tuple[str, int | None, float]] = []
    monitor = UserInputMonitor(KillSwitch(), on_user_input=lambda k, c, t: seen.append((k, c, t)))
    monitor.handle("key_down", 5, now=10.0)
    assert monitor.last_user_input == 10.0
    assert monitor.user_events == 1
    assert seen == [("key_down", 5, 10.0)]


def test_escape_twice_kills_once() -> None:
    kills: list[int] = []
    monitor = UserInputMonitor(KillSwitch(), on_kill=lambda: kills.append(1))
    monitor.handle("key_down", ESCAPE_KEYCODE, now=10.0)
    assert monitor.killed is False
    monitor.handle("key_down", ESCAPE_KEYCODE, now=10.4)
    assert monitor.killed is True
    monitor.handle("key_down", ESCAPE_KEYCODE, now=10.6)
    assert kills == [1]


def test_event_tap_feed_is_unavailable_without_quartz(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from opendive.act import interrupt

    monkeypatch.setattr(interrupt, "Quartz", None)
    feed = interrupt.EventTapFeed(UserInputMonitor(KillSwitch()))
    assert feed.start() is False
    feed.stop()
