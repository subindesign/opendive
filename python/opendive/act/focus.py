"""Bring the target app back to the front before keyboard input (focus drift).

The CLI posts keys to whichever app has focus. To answer a terminal
confirmation the user brings the terminal forward, so after the prompt an
approved `type` or `press` would land in the terminal. The brain records the
app in front when a prompt opens and, before the next keyboard line, activates
it again and checks it is frontmost (`bring_to_front`); if it cannot, the line
is refused and nothing is typed.

macOS only: the frontmost app is read from LaunchServices (`lsappinfo`),
which is current even when the CLI runs no main run loop. Other platforms have
no reader (`make_front_app` returns None).
"""

from __future__ import annotations

import re
import subprocess
import sys
import time
from collections.abc import Callable
from typing import Protocol

LSAPPINFO = "/usr/bin/lsappinfo"
OPEN = "/usr/bin/open"
# NSApplicationActivateIgnoringOtherApps
ACTIVATE_IGNORING_OTHER_APPS = 1 << 1
REFOCUS_TIMEOUT_S = 1.0
REFOCUS_POLL_S = 0.05
_PID = re.compile(r'"pid"\s*=\s*(\d+)')


class FrontApp(Protocol):
    def front_pid(self) -> int | None:
        """The frontmost app's process id, None if it cannot be read."""

    def activate(self, pid: int) -> bool:
        """Ask for the app with this pid to come to the front."""

    def open_app(self, pid: int) -> bool:
        """Fallback: open the app with this pid by its bundle id."""

    def bundle_id(self, pid: int) -> str | None:
        """The app's bundle id, None if it cannot be read."""


def parse_pid(output: str) -> int | None:
    """The pid in an `lsappinfo info -only pid …` reply ("pid"=1234)."""
    match = _PID.search(output)
    return int(match.group(1)) if match else None


class MacFrontApp:
    def _run(self, *args: str) -> str:
        done = subprocess.run(
            [LSAPPINFO, *args], capture_output=True, text=True, timeout=2, check=False
        )
        return done.stdout.strip()

    def front_pid(self) -> int | None:
        try:
            asn = self._run("front")
            if not asn:
                return None
            return parse_pid(self._run("info", "-only", "pid", asn))
        except Exception:
            return None

    def activate(self, pid: int) -> bool:
        try:
            import importlib

            appkit = importlib.import_module("AppKit")
            cls = appkit.NSRunningApplication
            app = cls.runningApplicationWithProcessIdentifier_(pid)
            return bool(app is not None and app.activateWithOptions_(ACTIVATE_IGNORING_OTHER_APPS))
        except Exception:
            return False

    def bundle_id(self, pid: int) -> str | None:
        match = re.search(
            r'"CFBundleIdentifier"\s*=\s*"([A-Za-z0-9][A-Za-z0-9.\-]*)"',
            self._run("info", "-only", "bundleid", f"#{pid}") if pid else "",
        )
        return match.group(1) if match else None

    def open_app(self, pid: int) -> bool:
        """`/usr/bin/open -b <bundle id>`: a fixed argv, no shell."""
        bundle = self.bundle_id(pid)
        if bundle is None:
            return False
        try:
            done = subprocess.run(
                [OPEN, "-b", bundle], capture_output=True, text=True, timeout=5, check=False
            )
        except Exception:
            return False
        return done.returncode == 0


def bring_to_front(
    front: FrontApp,
    pid: int,
    timeout_s: float = REFOCUS_TIMEOUT_S,
    poll_s: float = REFOCUS_POLL_S,
    sleep: Callable[[float], None] = time.sleep,
) -> str | None:
    """Bring `pid` to the front and wait until it is frontmost.

    Returns how it got there ("already", "activate", "open") only once the
    frontmost app has been read back as `pid`; None if it never was.
    """
    if front.front_pid() == pid:
        return "already"

    def read_back() -> bool:
        for _ in range(max(1, round(timeout_s / poll_s))):
            sleep(poll_s)
            if front.front_pid() == pid:
                return True
        return False

    if front.activate(pid) and read_back():
        return "activate"
    if front.open_app(pid) and read_back():
        return "open"
    return None


def make_front_app() -> FrontApp | None:
    return MacFrontApp() if sys.platform == "darwin" else None


TARGET_NOT_IN_FRONT = "not in front — the app the task was working in could not be brought back"


class FocusGuard:
    """Focus drift after a terminal confirmation.

    A confirmation prompt puts the terminal in front; the next keyboard line
    would be typed into the terminal instead of the app the task was working
    in. The guard records the app in front when the prompt opens
    (`note_prompt`) and the app the user answered in (`note_answered`); before
    the first keyboard line it brings the target back (`refocus`) and re-reads
    the front app once more right before the line is sent (`still_in_front`).
    A line that moves focus (click, open) after a prompt may bring another app
    forward — `retarget` takes it as the new target.

    With `pinned` (the target app's process id in a private session, where
    every event is posted straight to that process) the guard is satisfied by
    the target app: it never reads the front app, never activates anything and
    never refuses a line, because the frontmost app cannot take the keys. The
    pin is a sentinel only — the executor re-resolves the target's pid before
    each command, so a restarted app does not need a new pin.
    """

    def __init__(self, front: FrontApp | None, *, pinned: int | None = None) -> None:
        self.front = front
        self.pinned = pinned
        self.target: int | None = pinned
        self.answered_in: int | None = None
        self.due = False
        self.send_to: int | None = None

    def _front_pid(self) -> int | None:
        return None if self.front is None else self.front.front_pid()

    def note_prompt(self) -> None:
        """A prompt is opening: remember the app in front as the target."""
        if self.pinned is not None:
            return
        front = self._front_pid()
        if front is not None and front != self.answered_in:
            self.target = front

    def note_answered(self) -> None:
        """The prompt closed: the next keyboard line needs a refocus."""
        if self.pinned is not None:
            return
        self.due = True
        self.answered_in = self._front_pid()

    def refocus(self) -> str | None:
        """Bring the target back and check it is frontmost (None: it is)."""
        if self.pinned is not None:
            return None
        if not self.due or self.front is None:
            return None
        target, answered_in = self.target, self.answered_in
        if target is None:
            return f"refused (no target): {TARGET_NOT_IN_FRONT}"
        if answered_in is None or target == answered_in:
            return f"refused (target is the terminal): {TARGET_NOT_IN_FRONT}"
        front = self._front_pid()
        if front != target and front != answered_in:
            return f"refused (another app is in front): {TARGET_NOT_IN_FRONT}"
        how = bring_to_front(self.front, target)
        if not how:
            return f"refused (not in front): {TARGET_NOT_IN_FRONT}"
        self.due = False
        self.send_to = target
        return None

    def still_in_front(self) -> str | None:
        """Read the front app once more right before a refocused line is sent."""
        if self.pinned is not None:
            return None
        if self.send_to is None or self.front is None:
            return None
        if self._front_pid() == self.send_to:
            return None
        self.due = True
        return f"refused (moved before send): {TARGET_NOT_IN_FRONT}"

    def retarget(self) -> None:
        """A click/open after a prompt may bring another app forward."""
        if self.pinned is not None:
            return
        if not self.due or self.front is None or self.answered_in is None:
            return
        front = self._front_pid()
        if front is not None and front != self.answered_in:
            self.target = front
