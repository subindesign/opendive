"""Kill switch: Escape pressed twice within a second stops a live run."""

from __future__ import annotations

import contextlib
import threading
import time
from typing import Any

from ..macos import Quartz

ESCAPE_KEYCODE = 53
WINDOW_S = 1.0


class KillSwitch:
    """Two Escape presses within `window_s` set the flag.

    The listening tap is a background CGEventTap: it needs Accessibility (the
    same permission live posting needs) and never swallows the key.
    """

    def __init__(self, *, window_s: float = WINDOW_S) -> None:
        self._window_s = window_s
        self._last_escape = 0.0
        self._triggered = threading.Event()
        self._tap: Any = None
        self._source: Any = None
        self._thread: threading.Thread | None = None

    @property
    def triggered(self) -> bool:
        return self._triggered.is_set()

    def press_escape(self, now: float | None = None) -> bool:
        """Record one Escape press; True when this press triggers the switch."""
        moment = time.monotonic() if now is None else now
        if moment - self._last_escape <= self._window_s:
            self._triggered.set()
        self._last_escape = moment
        return self._triggered.is_set()

    def _on_event(self, proxy: Any, event_type: int, event: Any, refcon: Any) -> Any:
        del proxy, event_type, refcon
        with contextlib.suppress(Exception):  # pragma: no cover - never let the tap die
            keycode = Quartz.CGEventGetIntegerValueField(event, Quartz.kCGKeyboardEventKeycode)
            if keycode == ESCAPE_KEYCODE:
                self.press_escape()
        return event

    def start(self) -> bool:
        """Start listening for Escape in the background; False when unavailable."""
        if self._thread is not None:
            return True
        if Quartz is None:
            return False
        try:
            mask = Quartz.CGEventMaskBit(Quartz.kCGEventKeyDown)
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
        self._tap = tap
        self._source = source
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
