"""The executor: posts a command's event plan to the machine with Quartz.

This is the only module that posts real input. Everything it posts is an
event from the Rust plan (`command.plan`), mapped from screenshot pixels to
screen points.
"""

from __future__ import annotations

import subprocess
import time
from collections.abc import Callable
from typing import Any

from .. import _core
from ..macos import AppKit, ApplicationServices, Quartz
from .interrupt import AGENT_EVENT_TAG
from .mapping import Mapping

# macOS (ANSI) virtual key codes.
KEYCODES: dict[str, int] = {
    "a": 0,
    "s": 1,
    "d": 2,
    "f": 3,
    "h": 4,
    "g": 5,
    "z": 6,
    "x": 7,
    "c": 8,
    "v": 9,
    "b": 11,
    "q": 12,
    "w": 13,
    "e": 14,
    "r": 15,
    "y": 16,
    "t": 17,
    "o": 31,
    "u": 32,
    "i": 34,
    "p": 35,
    "l": 37,
    "j": 38,
    "k": 40,
    "n": 45,
    "m": 46,
    "1": 18,
    "2": 19,
    "3": 20,
    "4": 21,
    "5": 23,
    "6": 22,
    "7": 26,
    "8": 28,
    "9": 25,
    "0": 29,
    "=": 24,
    "+": 24,
    "-": 27,
    "]": 30,
    "[": 33,
    "'": 39,
    ";": 41,
    "\\": 42,
    ",": 43,
    "/": 44,
    ".": 47,
    "`": 50,
    "return": 36,
    "tab": 48,
    "space": 49,
    "delete": 51,
    "escape": 53,
    "forwarddelete": 117,
    "home": 115,
    "end": 119,
    "pageup": 116,
    "pagedown": 121,
    "left": 123,
    "right": 124,
    "down": 125,
    "up": 126,
    "help": 114,
    "capslock": 57,
    "f1": 122,
    "f2": 120,
    "f3": 99,
    "f4": 118,
    "f5": 96,
    "f6": 97,
    "f7": 98,
    "f8": 100,
    "f9": 101,
    "f10": 109,
    "f11": 103,
    "f12": 111,
    "volumeup": 72,
    "volumedown": 73,
    "mute": 74,
    "cmd": 55,
    "shift": 56,
    "option": 58,
    "control": 59,
    "fn": 63,
    "rightcmd": 54,
    "rightshift": 60,
    "rightoption": 61,
    "rightcontrol": 62,
}

MODIFIER_FLAGS: dict[str, int] = {
    "shift": 0x00020000,
    "control": 0x00040000,
    "option": 0x00080000,
    "cmd": 0x00100000,
    "fn": 0x00800000,
    "rightshift": 0x00020000,
    "rightcontrol": 0x00040000,
    "rightoption": 0x00080000,
    "rightcmd": 0x00100000,
}

# button name → (mouse-down event type, mouse-up event type, CGMouseButton)
# filled by _init_buttons() once Quartz is available.

# How many characters go into one unicode keyboard event (UTF-16 units ≤ 20).
TEXT_CHUNK = 10


def accessibility_trusted() -> bool:
    """True when this process may post input (macOS Accessibility permission)."""
    if ApplicationServices is None:
        return True
    return bool(ApplicationServices.AXIsProcessTrusted())


class DesktopClickRefused(RuntimeError):
    """The click would land on bare desktop (macOS would reveal the desktop)."""


class PrivacyBoxRefused(RuntimeError):
    """The click would land outside the private app's window box."""


class PrivacyTargetRefused(RuntimeError):
    """The private session's target app is no longer running."""


class PrivateOpenRefused(RuntimeError):
    """`open` in a private session would switch apps outside the target."""


PrivacyBox = tuple[int, int, int, int]


def _app_token(text: str) -> str:
    """Normalise an app name / bundle id / `Name.app` for comparison."""
    token = text.strip().casefold()
    if token.endswith(".app"):
        token = token[: -len(".app")].strip()
    return token


def menu_bar_height() -> float:
    """Height of the menu bar in points (0 off macOS or when unknown)."""
    if AppKit is None:
        return 0.0
    try:
        screen = AppKit.NSScreen.mainScreen()
        if screen is None:
            return 0.0
        frame, visible = screen.frame(), screen.visibleFrame()
        return max(
            0.0, (frame.origin.y + frame.size.height) - (visible.origin.y + visible.size.height)
        )
    except Exception:  # pragma: no cover - platform dependent
        return 0.0


def window_at(px: float, py: float) -> bool:
    """True when some on-screen window covers screen point (px, py).

    A click on bare desktop is not a click on a window: with macOS's "click
    wallpaper to reveal desktop" (on by default) it slides every window away.
    The menu bar strip is not bare desktop — the menu bar is a Window Server
    window (never in the layer-0 list), and a click there opens the app menu
    (the Window menu's Move & Resize tiles the front window).
    """
    if Quartz is None:
        return True
    if 0 <= py < menu_bar_height():
        return True
    try:
        infos = Quartz.CGWindowListCopyWindowInfo(
            Quartz.kCGWindowListOptionOnScreenOnly | Quartz.kCGWindowListExcludeDesktopElements,
            Quartz.kCGNullWindowID,
        )
    except Exception:
        return True
    for info in infos or []:
        if int(info.get("kCGWindowLayer") or 0) != 0:
            continue
        bounds = info.get("kCGWindowBounds") or {}
        bx = float(bounds.get("X") or 0.0)
        by = float(bounds.get("Y") or 0.0)
        bw = float(bounds.get("Width") or 0.0)
        bh = float(bounds.get("Height") or 0.0)
        if bx <= px <= bx + bw and by <= py <= by + bh:
            return True
    return False


def _init_buttons() -> dict[str, tuple[int, int, int]]:
    if Quartz is None:
        return {}
    return {
        "left": (
            Quartz.kCGEventLeftMouseDown,
            Quartz.kCGEventLeftMouseUp,
            Quartz.kCGMouseButtonLeft,
        ),
        "right": (
            Quartz.kCGEventRightMouseDown,
            Quartz.kCGEventRightMouseUp,
            Quartz.kCGMouseButtonRight,
        ),
        "middle": (Quartz.kCGEventOtherMouseDown, Quartz.kCGEventOtherMouseUp, 2),
    }


class Executor:
    """Posts a command's event plan. Live only — the caller gates first."""

    def __init__(
        self,
        mapping: Mapping,
        *,
        privacy_box: PrivacyBox | None = None,
        privacy_app: str | None = None,
    ) -> None:
        if Quartz is None:
            raise RuntimeError("Quartz is unavailable: the executor is macOS only")
        self.mapping = mapping
        # Private mode: the target app's window box in frame pixels. Clicks
        # whose point is outside it are refused before anything is posted.
        self.privacy_box = privacy_box
        # Private mode: the target app's bundle id. `open` may only name that
        # app and is a no-op: `/usr/bin/open` switches the user's frontmost
        # app globally, outside the private session's target.
        self.privacy_app = privacy_app.strip() if privacy_app and privacy_app.strip() else None
        self._buttons = _init_buttons()
        self._flags = 0

    def run(self, command: _core.Command, *, should_stop: Callable[[], bool] | None = None) -> bool:
        """Post every event of the plan; returns False when asked to stop early."""
        self._refuse(command)
        for event in command.plan:
            if should_stop is not None and should_stop():
                return False
            self.post(event, should_stop=should_stop)
        return True

    def _refuse(self, command: _core.Command) -> None:
        """Refuse a command that would act outside what it is allowed to touch."""
        self._refuse_outside_privacy_box(command)
        self._refuse_desktop_click(command)

    def _refuse_outside_privacy_box(self, command: _core.Command) -> None:
        """Refuse a click whose point is outside the private app's window box.

        The box is in frame pixels, like the `mouse_move` event's x/y, so the
        check needs no screen mapping. A plan with a mouse down but no move
        (`hold mouse`) is located from the current pointer; when that cannot
        be placed in the frame the click is refused (fail closed).
        """
        box = self.privacy_box
        if box is None:
            return
        if "mouse_down" not in [event.kind for event in command.plan]:
            return
        points: list[tuple[int, int] | None] = [
            (int(event.args["x"]), int(event.args["y"]))
            for event in command.plan
            if event.kind == "mouse_move"
        ]
        if not points:
            points = [self._frame_cursor()]
        for point in points:
            if point is None:
                raise PrivacyBoxRefused(
                    "not run: the click's position is unknown, so it cannot be checked "
                    f"against the private app's window box {list(box)}"
                )
            x, y = point
            if not (box[0] <= x <= box[2] and box[1] <= y <= box[3]):
                raise PrivacyBoxRefused(
                    f"not run: the click at ({x}, {y}) is outside the private app's window box "
                    f"{list(box)} — look at the screenshot again and click inside the app"
                )

    def _frame_cursor(self) -> tuple[int, int] | None:
        """The current pointer position in frame pixels, None when unmappable."""
        mapping = self.mapping
        if (
            mapping.frame_width <= 0
            or mapping.frame_height <= 0
            or mapping.screen_width <= 0
            or mapping.screen_height <= 0
        ):
            return None
        x, y = self._cursor()
        return (
            int((x - mapping.origin_x) * mapping.frame_width / mapping.screen_width),
            int((y - mapping.origin_y) * mapping.frame_height / mapping.screen_height),
        )

    def _refuse_desktop_click(self, command: _core.Command) -> None:
        """Refuse a click that would hit bare desktop, telling the planner why."""
        if "mouse_down" not in [event.kind for event in command.plan]:
            return
        if self.mapping.frame_width <= 0 or self.mapping.frame_height <= 0:
            return
        point: tuple[float, float] | None = None
        for event in command.plan:
            if event.kind == "mouse_move":
                point = self.mapping.to_point(int(event.args["x"]), int(event.args["y"]))
                break
        if point is None:
            point = self._cursor()
        if not window_at(*point):
            raise DesktopClickRefused(
                f"not run: ({round(point[0])}, {round(point[1])}) is bare desktop — no window "
                "there. Look at the screenshot again and pick a point inside a window"
            )

    def post(self, event: _core.Event, *, should_stop: Callable[[], bool] | None = None) -> None:
        kind = event.kind
        args: dict[str, Any] = event.args
        if kind == "mouse_move":
            px, py = self.mapping.to_point(int(args["x"]), int(args["y"]))
            self._mouse(Quartz.kCGEventMouseMoved, px, py, Quartz.kCGMouseButtonLeft)
        elif kind == "mouse_down":
            down, _, button = self._buttons[args["button"]]
            self._mouse(down, *self._cursor(), button)
        elif kind == "mouse_up":
            _, up, button = self._buttons[args["button"]]
            self._mouse(up, *self._cursor(), button)
        elif kind == "scroll":
            self._scroll(int(args["dx"]), int(args["dy"]))
        elif kind == "key_down":
            self._key(args["key"], True)
        elif kind == "key_up":
            self._key(args["key"], False)
        elif kind == "type_text":
            self._type_text(str(args["text"]))
        elif kind == "wait":
            self._sleep(int(args["ms"]) / 1000.0, should_stop)
        elif kind == "open":
            self._open(str(args["text"]))
        elif kind == "say":
            print(f"say: {args['text']}")
        elif kind == "done":
            pass
        elif kind == "release_all":
            self._release_all()

    # -- primitives ---------------------------------------------------------

    def _send(self, event: Any) -> None:
        # Tag our own events so a listen-only tap can tell them from the
        # user's input (act.interrupt.AGENT_EVENT_TAG).
        Quartz.CGEventSetIntegerValueField(event, Quartz.kCGEventSourceUserData, AGENT_EVENT_TAG)
        Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)

    def _mouse(self, event_type: int, x: float, y: float, button: int) -> None:
        event = Quartz.CGEventCreateMouseEvent(None, event_type, (x, y), button)
        self._send(event)

    def _cursor(self) -> tuple[float, float]:
        location = Quartz.CGEventGetLocation(Quartz.CGEventCreate(None))
        return float(location.x), float(location.y)

    def _scroll(self, dx: int, dy: int) -> None:
        # Positive dy scrolls down, positive dx scrolls right; CGEvent's sign is the opposite.
        event = Quartz.CGEventCreateScrollWheelEvent(
            None, Quartz.kCGScrollEventUnitLine, 2, -dy, -dx
        )
        self._send(event)

    def _key(self, key: str, is_down: bool) -> None:
        keycode = KEYCODES.get(key)
        if keycode is None:
            raise ValueError(f"no keycode for {key!r}")
        flag = MODIFIER_FLAGS.get(key, 0)
        if is_down and flag:
            self._flags |= flag
        event = Quartz.CGEventCreateKeyboardEvent(None, keycode, is_down)
        Quartz.CGEventSetFlags(event, self._flags)
        self._send(event)
        if not is_down and flag:
            self._flags &= ~flag

    def _type_text(self, text: str) -> None:
        for start in range(0, len(text), TEXT_CHUNK):
            chunk = text[start : start + TEXT_CHUNK]
            for is_down in (True, False):
                event = Quartz.CGEventCreateKeyboardEvent(None, 0, is_down)
                Quartz.CGEventKeyboardSetUnicodeString(event, len(chunk), chunk)
                self._send(event)

    def _sleep(self, seconds: float, should_stop: Callable[[], bool] | None) -> None:
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if should_stop is not None and should_stop():
                return
            time.sleep(min(0.05, max(0.0, deadline - time.monotonic())))

    def _release_all(self) -> None:
        for key in ("cmd", "shift", "option", "control", "fn"):
            event = Quartz.CGEventCreateKeyboardEvent(None, KEYCODES[key], False)
            Quartz.CGEventSetFlags(event, 0)
            self._send(event)
        self._flags = 0
        x, y = self._cursor()
        self._mouse(Quartz.kCGEventLeftMouseUp, x, y, Quartz.kCGMouseButtonLeft)
        self._mouse(Quartz.kCGEventRightMouseUp, x, y, Quartz.kCGMouseButtonRight)

    def _open(self, text: str) -> None:
        if self.privacy_box is not None or self.privacy_app is not None:
            self._open_private(text)
            return
        if "://" in text or text.startswith(("~", "/", ".")):
            args = ["open", text]
        else:
            done = subprocess.run(["open", "-a", text], check=False, capture_output=True)
            if done.returncode == 0:
                return
            args = ["open", text]
        done = subprocess.run(args, check=False, capture_output=True)
        if done.returncode != 0:
            # Fail loud to the model: a silent "ran" makes it retry the same
            # `open "YouTube"` forever — say it failed and point at the URL form.
            note = (done.stderr or b"").decode("utf-8", "replace").strip().replace("\n", " ")
            hint = "" if "://" in text else ' — not an app: for a website write open "https://…"'
            raise RuntimeError(f"open failed: {text!r}: {note[:120]}{hint}")

    def _names_private_app(self, text: str) -> bool:
        """True when the `open` target names the private app (id or display name)."""
        app = self.privacy_app
        if not app:
            return False
        raw = text.strip().casefold()
        if not raw:
            return False
        # Compare the raw text to the bundle id first: a bundle id like
        # `com.example.App` ends in `.app` and must not lose that suffix.
        if raw == app.strip().casefold():
            return True
        wanted = _app_token(text)
        if not wanted:
            return False
        from ..ax import app_name

        name = app_name(app)
        return name is not None and wanted == _app_token(name)

    def _open_private(self, text: str) -> None:
        """`open` in a private session: only the private app, as a no-op.

        The target app is already running and every event goes straight to its
        process, so naming it changes nothing and `open` is skipped (it would
        bring the app to the front for no reason). Any other name, URL or
        path would launch or switch another app globally — refused.
        """
        if self._names_private_app(text):
            return
        target = self.privacy_app or "the private target app"
        raise PrivateOpenRefused(
            f"not run: private mode only acts on {target}; open {text!r} would switch "
            "apps — refusing"
        )


class BackgroundExecutor(Executor):
    """Posts into one app's process (CGEventPostToPid) — no pointer moves.

    The planner's `move X Y` only remembers where the next click lands; the
    global cursor stays where the user left it. A private session uses this
    executor in every live mode with the target app's pid and its window box,
    so keys and clicks go to that process whatever is frontmost.
    """

    def __init__(
        self,
        mapping: Mapping,
        pid: int,
        *,
        privacy_box: PrivacyBox | None = None,
        privacy_app: str | None = None,
        resolve_pid: Callable[[], int | None] | None = None,
    ) -> None:
        super().__init__(mapping, privacy_box=privacy_box, privacy_app=privacy_app)
        self.pid = pid
        # Private sessions pass a resolver: the target app's pid is looked up
        # again before every command so a quit/restart mid-run cannot leave
        # events going to a stale process (and a gone target is refused).
        self._resolve_pid = resolve_pid
        self._last: tuple[float, float] | None = None

    def run(self, command: _core.Command, *, should_stop: Callable[[], bool] | None = None) -> bool:
        if should_stop is not None and should_stop():
            return False
        self._refresh_pid()
        return super().run(command, should_stop=should_stop)

    def _refresh_pid(self) -> None:
        """Re-resolve the private target's pid, refusing when it is gone."""
        if self._resolve_pid is None:
            return
        pid = self._resolve_pid()
        if pid is None:
            target = self.privacy_app or "the private target app"
            raise PrivacyTargetRefused(
                f"not run: the private target app {target} is no longer running; "
                "its process could not be resolved — refusing to act"
            )
        self.pid = pid

    def _refuse_desktop_click(self, command: _core.Command) -> None:
        # The target is another app's window, not whatever is on screen there.
        return

    def _send(self, event: Any) -> None:
        Quartz.CGEventPostToPid(self.pid, event)

    def _mouse(self, event_type: int, x: float, y: float, button: int) -> None:
        if event_type == Quartz.kCGEventMouseMoved:
            self._last = (x, y)
            return
        event = Quartz.CGEventCreateMouseEvent(None, event_type, (x, y), button)
        self._send(event)

    def _cursor(self) -> tuple[float, float]:
        if self._last is not None:
            return self._last
        return super()._cursor()


def frontmost_pid() -> int | None:
    """The pid of the app that owns the frontmost normal window, if any."""
    if Quartz is None:
        return None
    options = Quartz.kCGWindowListOptionOnScreenOnly | Quartz.kCGWindowListExcludeDesktopElements
    windows = Quartz.CGWindowListCopyWindowInfo(options, Quartz.kCGNullWindowID) or []
    for window in windows:
        layer = window.get("kCGWindowLayer")
        owner = window.get("kCGWindowOwnerPID")
        if layer == 0 and owner is not None:
            return int(owner)
    return None
