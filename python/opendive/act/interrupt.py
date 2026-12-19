"""Real user input interrupts the agent; Esc twice kills (listen-only monitor).

The monitor only reads events: it never modifies or blocks them, and events
the agent itself injected are ignored (they would otherwise interrupt the
agent's own typing). Esc pressed twice within the kill switch's window calls
`on_kill` once. The OS event tap (CGEventTap listen-only) is not started here:
`handle()` is the pure part (given an event description it updates the idle
clock), tested offline; the tap that feeds it is still to be wired.
"""

from __future__ import annotations

import contextlib
import threading
import time
from collections.abc import Callable
from typing import Any

from ..macos import Quartz
from ..safety.killswitch import ESCAPE_KEYCODE, KillSwitch

#: kCGEventSourceUserData of the events the agent posts itself (act/quartz.py
#: `_send`); a listen-only tap skips them — they are not user input.
AGENT_EVENT_TAG = 0x0D1D5


class UserInputMonitor:
    def __init__(
        self,
        killswitch: KillSwitch,
        on_user_input: Callable[[str, int | None, float], None] | None = None,
        on_kill: Callable[[], None] | None = None,
    ) -> None:
        self.killswitch = killswitch
        self.on_user_input = on_user_input
        self.on_kill = on_kill
        self.last_user_input: float | None = None  # time.monotonic
        self.user_events = 0
        self.killed = False

    def handle(
        self, kind: str, keycode: int | None, tagged: bool = False, now: float | None = None
    ) -> None:
        """Record one event: `tagged` events were injected by the agent itself."""
        if tagged:
            return
        moment = time.monotonic() if now is None else now
        if (
            kind == "key_down"
            and keycode == ESCAPE_KEYCODE
            and self.killswitch.press_escape(moment)
            and not self.killed
        ):
            self.killed = True
            if self.on_kill is not None:
                self.on_kill()
            return
        self.last_user_input = moment
        self.user_events += 1
        if self.on_user_input is not None:
            self.on_user_input(kind, keycode, moment)

    def idle_for(self) -> float:
        """Seconds since the last real user input (inf when there was none)."""
        if self.last_user_input is None:
            return float("inf")
        return time.monotonic() - self.last_user_input


class EventTapFeed:
    """The listen-only CGEventTap that feeds a `UserInputMonitor` (macOS).

    Like the kill switch's tap: it needs Accessibility, never swallows an
    event, and runs on its own thread's run loop. Key presses and mouse button
    presses are reported; events the agent posted itself (`AGENT_EVENT_TAG`)
    come through as `tagged` and are ignored by the monitor.
    """

    def __init__(self, monitor: UserInputMonitor) -> None:
        self.monitor = monitor
        self._tap: Any = None
        self._source: Any = None
        self._thread: threading.Thread | None = None

    def _on_event(self, proxy: Any, event_type: int, event: Any, refcon: Any) -> Any:
        del proxy, refcon
        with contextlib.suppress(Exception):  # pragma: no cover - never let the tap die
            tagged = (
                Quartz.CGEventGetIntegerValueField(event, Quartz.kCGEventSourceUserData)
                == AGENT_EVENT_TAG
            )
            key_types = (Quartz.kCGEventKeyDown, Quartz.kCGEventKeyUp)
            if event_type in key_types:
                keycode: int | None = Quartz.CGEventGetIntegerValueField(
                    event, Quartz.kCGKeyboardEventKeycode
                )
                kind = "key_down" if event_type == Quartz.kCGEventKeyDown else "key_up"
            elif event_type in (
                Quartz.kCGEventLeftMouseDown,
                Quartz.kCGEventRightMouseDown,
                Quartz.kCGEventOtherMouseDown,
            ):
                kind, keycode = "mouse_down", None
            else:
                return event
            self.monitor.handle(kind, keycode, tagged)
        return event

    def start(self) -> bool:
        """Start listening in the background; False when unavailable."""
        if self._thread is not None:
            return True
        if Quartz is None:
            return False
        try:
            mask = (
                Quartz.CGEventMaskBit(Quartz.kCGEventKeyDown)
                | Quartz.CGEventMaskBit(Quartz.kCGEventLeftMouseDown)
                | Quartz.CGEventMaskBit(Quartz.kCGEventRightMouseDown)
            )
            tap = Quartz.CGEventTapCreate(
                Quartz.kCGSessionEventTap,
                Quartz.kCGHeadInsertEventTap,
                Quartz.kCGEventTapOptionListenOnly,
                mask,
                self._on_event,
                None,
            )
        except Exception:  # pragma: no cover - platform dependent
            return False
        if tap is None:
            return False
        source = Quartz.CFMachPortCreateRunLoopSource(None, tap, 0)
        self._tap, self._source = tap, source
        thread = threading.Thread(target=self._run_loop, args=(source,), daemon=True)
        thread.start()
        self._thread = thread
        return True

    @staticmethod
    def _run_loop(source: Any) -> None:  # pragma: no cover - needs a live run loop
        run_loop = Quartz.CFRunLoopGetCurrent()
        Quartz.CFRunLoopAddSource(run_loop, source, Quartz.kCFRunLoopCommonModes)
        Quartz.CFRunLoopRun()

    def stop(self) -> None:
        if self._tap is not None:
            with contextlib.suppress(Exception):  # pragma: no cover
                Quartz.CGEventTapEnable(self._tap, False)
        self._tap = None
        self._source = None
        self._thread = None
