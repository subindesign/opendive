"""Focus drift: the target app is brought back to the front before typing."""

from __future__ import annotations

from opendive.act.focus import bring_to_front, parse_pid


class FakeFront:
    def __init__(
        self, front: int, *, activates: bool = False, opens: bool = False, becomes: int = 42
    ) -> None:
        self.front = front
        self.activates = activates
        self.opens = opens
        self.becomes = becomes
        self.activated: list[int] = []
        self.opened: list[int] = []

    def front_pid(self) -> int | None:
        return self.front

    def activate(self, pid: int) -> bool:
        self.activated.append(pid)
        if self.activates:
            self.front = self.becomes
        return self.activates

    def open_app(self, pid: int) -> bool:
        self.opened.append(pid)
        if self.opens:
            self.front = self.becomes
        return self.opens

    def bundle_id(self, pid: int) -> str | None:
        return "com.example.App"


def test_already_front_is_left_alone() -> None:
    front = FakeFront(42)
    assert bring_to_front(front, 42, sleep=lambda _: None) == "already"
    assert front.activated == []


def test_activate_brings_the_app_back_to_the_front() -> None:
    front = FakeFront(7, activates=True, becomes=42)
    assert bring_to_front(front, 42, sleep=lambda _: None) == "activate"
    assert front.front_pid() == 42


def test_open_is_the_fallback_when_activate_is_declined() -> None:
    front = FakeFront(7, activates=False, opens=True, becomes=42)
    assert bring_to_front(front, 42, sleep=lambda _: None) == "open"
    assert front.opened == [42]


def test_none_when_the_app_never_comes_front() -> None:
    front = FakeFront(7)
    assert bring_to_front(front, 42, timeout_s=0.1, poll_s=0.05, sleep=lambda _: None) is None


def test_parse_pid() -> None:
    assert parse_pid('"pid"=1234') == 1234
    assert parse_pid("no pid here") is None


class _ScriptedFront:
    """A front app the test sets (`front`) and that remembers activations."""

    def __init__(self, front: int, *, activates: bool = True) -> None:
        self.front = front
        self.activates = activates
        self.activated: list[int] = []

    def front_pid(self) -> int | None:
        return self.front

    def activate(self, pid: int) -> bool:
        self.activated.append(pid)
        if self.activates:
            self.front = pid
        return self.activates

    def open_app(self, pid: int) -> bool:
        return False

    def bundle_id(self, pid: int) -> str | None:
        return None


def test_focus_guard_refocuses_the_target_after_a_prompt() -> None:
    from opendive.act.focus import FocusGuard

    front = _ScriptedFront(42)
    guard = FocusGuard(front)
    guard.note_prompt()  # target 42
    front.front = 7  # the terminal is in front for the prompt
    guard.note_answered()
    assert guard.refocus() is None
    assert front.activated == [42]
    assert guard.send_to == 42 and guard.due is False


def test_focus_guard_refuses_when_the_target_cannot_come_back() -> None:
    from opendive.act.focus import FocusGuard

    front = _ScriptedFront(42, activates=False)
    guard = FocusGuard(front)
    guard.note_prompt()
    front.front = 7
    guard.note_answered()
    assert "not in front" in (guard.refocus() or "")


def test_focus_guard_refuses_typing_into_the_terminal_or_a_third_app() -> None:
    from opendive.act.focus import FocusGuard

    same = _ScriptedFront(7)
    guard = FocusGuard(same)
    guard.note_prompt()  # target == answered_in == 7
    guard.note_answered()
    assert "terminal" in (guard.refocus() or "")

    other = _ScriptedFront(42)
    guard = FocusGuard(other)
    guard.note_prompt()
    other.front = 7
    guard.note_answered()
    other.front = 99
    assert "another app" in (guard.refocus() or "")


def test_focus_guard_notices_a_move_before_send_and_retargets() -> None:
    from opendive.act.focus import FocusGuard

    front = _ScriptedFront(42)
    guard = FocusGuard(front)
    guard.note_prompt()
    front.front = 7
    guard.note_answered()
    assert guard.refocus() is None
    assert guard.still_in_front() is None
    front.front = 99  # the user moves to another app
    assert "moved before send" in (guard.still_in_front() or "")
    guard.due = True
    guard.retarget()  # a click brought 99 forward
    assert guard.target == 99
