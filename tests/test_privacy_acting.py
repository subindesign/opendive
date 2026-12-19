"""PRIV-2 acting focus: a private session is pinned to the target app (offline).

In a private session (`privacy_app` + `privacy_box`, both in frame pixels):

- keyboard and mouse events are posted to the target app's process, in drive
  as well as background mode (never the HID stream, never the frontmost app);
- the target pid is re-resolved from the bundle id before every command: an
  app that restarted gets its new pid and an app that is gone refuses the
  command (nothing is posted to a stale pid);
- a target app that cannot be resolved (not running) refuses the session;
- the focus guard is satisfied by the target app: the terminal in front after
  a confirmation cannot make it refuse or activate anything;
- the gate's AX context (focused element) is read from the target app; the
  element table / `click #N` resolution (already `app=`-scoped) never falls
  back to the frontmost app;
- a click whose point is outside the privacy box is refused before any event
  is posted;
- `open` may only name the private app (bundle id or display name) and is a
  no-op (the app is already the pinned target); another app, a URL or a path
  is refused instead of running `/usr/bin/open` globally;
- the client executor is refused in private mode (it cannot be pinned).

Everything is faked: no Quartz call reaches the OS and no input is posted.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass, field
from types import SimpleNamespace
from typing import Any, cast

import pytest
from opendive import _core, ax, wiring
from opendive.act import quartz
from opendive.act.focus import FocusGuard
from opendive.act.mapping import Mapping
from opendive.capture import Frame

PRIVACY_APP = "com.example.App"
PRIVACY_BOX = (100, 80, 300, 220)


# --------------------------------------------------------------------- fakes


class FakeKill:
    def __init__(self) -> None:
        self.started = False
        self.stopped = False
        self.triggered = False

    def start(self) -> bool:
        self.started = True
        return True

    def stop(self) -> None:
        self.stopped = True


class FakeFront:
    def __init__(self, pid: int) -> None:
        self.pid = pid
        self.activated: list[int] = []

    def front_pid(self) -> int | None:
        return self.pid

    def activate(self, pid: int) -> bool:
        self.activated.append(pid)
        self.pid = pid
        return True

    def open_app(self, pid: int) -> bool:
        return False

    def bundle_id(self, pid: int) -> str | None:
        return PRIVACY_APP


class FakeExecutor:
    """Records the constructor and the commands instead of posting input."""

    def __init__(
        self,
        mapping: Mapping,
        pid: int | None = None,
        *,
        privacy_box: tuple[int, int, int, int] | None = None,
        privacy_app: str | None = None,
        resolve_pid: Callable[[], int | None] | None = None,
    ) -> None:
        self.mapping = mapping
        self.pid = pid
        self.privacy_box = privacy_box
        self.privacy_app = privacy_app
        self.resolve_pid = resolve_pid
        self.commands: list[str] = []

    def run(self, command: _core.Command, *, should_stop: Callable[[], bool] | None = None) -> bool:
        del should_stop
        self.commands.append(command.line)
        return True


@dataclass
class _Fakes:
    built: list[FakeExecutor] = field(default_factory=list)
    kills: list[FakeKill] = field(default_factory=list)
    fronts: list[FakeFront] = field(default_factory=list)
    contexts: list[str | None] = field(default_factory=list)
    pid: int | None = 4242
    app_name: str | None = "Test App"
    quartz: _FakeQuartz | None = None


def _install_fakes(
    monkeypatch: pytest.MonkeyPatch, *, pid: int | None = 4242, real_executor: bool = False
) -> _Fakes:
    fakes = _Fakes(pid=pid)

    def make_kill() -> FakeKill:
        kill = FakeKill()
        fakes.kills.append(kill)
        return kill

    def make_front() -> FakeFront:
        front = FakeFront(7)  # the terminal is in front
        fakes.fronts.append(front)
        return front

    def fake_background(
        mapping: Mapping,
        target: int,
        *,
        privacy_box: tuple[int, int, int, int] | None = None,
        privacy_app: str | None = None,
        resolve_pid: Callable[[], int | None] | None = None,
    ) -> FakeExecutor:
        fake = FakeExecutor(
            mapping,
            target,
            privacy_box=privacy_box,
            privacy_app=privacy_app,
            resolve_pid=resolve_pid,
        )
        fakes.built.append(fake)
        return fake

    def fake_executor(
        mapping: Mapping, *, privacy_box: tuple[int, int, int, int] | None = None
    ) -> FakeExecutor:
        fake = FakeExecutor(mapping, None, privacy_box=privacy_box)
        fakes.built.append(fake)
        return fake

    def fake_context(app: str | None = None) -> str | None:
        fakes.contexts.append(app)
        return "AXTextArea Message" if app else "AXButton Front"

    def fake_app_pid(app: str) -> int | None:
        return fakes.pid if app == PRIVACY_APP else None

    def fake_app_name(app: str) -> str | None:
        return fakes.app_name if app == PRIVACY_APP else None

    monkeypatch.setattr("opendive.wiring.KillSwitch", make_kill)
    monkeypatch.setattr("opendive.act.quartz.accessibility_trusted", lambda: True)
    if real_executor:
        fake_quartz = _FakeQuartz()
        fakes.quartz = fake_quartz
        monkeypatch.setattr(quartz, "Quartz", fake_quartz)
    else:
        monkeypatch.setattr("opendive.act.quartz.BackgroundExecutor", fake_background)
        monkeypatch.setattr("opendive.act.quartz.Executor", fake_executor)
    monkeypatch.setattr("opendive.act.quartz.frontmost_pid", lambda: 99)
    monkeypatch.setattr("opendive.ax.app_pid", fake_app_pid)
    monkeypatch.setattr("opendive.ax.app_name", fake_app_name)
    monkeypatch.setattr("opendive.ax.focused_context", fake_context)
    monkeypatch.setattr("opendive.act.focus.make_front_app", make_front)
    return fakes


def _command(line: str) -> _core.Command:
    parsed = _core.parse_line(line, width=1280, height=720)
    assert parsed.command is not None
    return parsed.command


# ----------------------------------------------------------- make_live wiring


def test_private_drive_posts_to_the_target_app_pid(monkeypatch: pytest.MonkeyPatch) -> None:
    fakes = _install_fakes(monkeypatch, pid=4242)
    prepared = wiring.make_live("drive", privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert not isinstance(prepared, str)
    live, kill = prepared
    assert isinstance(kill, FakeKill) and kill.started
    assert len(fakes.built) == 1
    built = fakes.built[0]
    assert built.pid == 4242  # the target app's process, not the HID stream
    assert built.privacy_box == PRIVACY_BOX
    assert built.privacy_app == PRIVACY_APP

    monkeypatch.setattr("opendive.wiring.display_size", lambda: (3840, 2160))
    frame = Frame(jpeg=b"jpg", width=1280, height=720, captured_at=0.0)
    assert live.execute(_command("click 150 120"), frame, lambda: False) is True
    assert built.commands == ["click 150 120"]
    assert built.mapping.frame_width == 1280
    assert built.mapping.screen_width == 3840.0


def test_private_pid_is_reresolved_from_the_bundle_id(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fakes = _install_fakes(monkeypatch, pid=4242)
    prepared = wiring.make_live("drive", privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert not isinstance(prepared, str)
    built = fakes.built[0]
    assert built.resolve_pid is not None
    assert built.resolve_pid() == 4242
    fakes.pid = 5151  # the target app quit and restarted with a new pid
    assert built.resolve_pid() == 5151
    fakes.pid = None  # the target app quit and did not come back
    assert built.resolve_pid() is None


def test_private_live_follows_a_restart_and_refuses_a_gone_target(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fakes = _install_fakes(monkeypatch, pid=4242, real_executor=True)
    fake = fakes.quartz
    assert fake is not None
    monkeypatch.setattr("opendive.wiring.display_size", lambda: (3840, 2160))
    prepared = wiring.make_live("drive", privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert not isinstance(prepared, str)
    live, _ = prepared
    frame = Frame(jpeg=b"jpg", width=1280, height=720, captured_at=0.0)

    assert live.execute(_command("click 150 120"), frame, lambda: False) is True
    assert fake.to_pid and all(pid == 4242 for pid, _ in fake.to_pid)
    assert fake.hid == []

    fake.to_pid.clear()
    fakes.pid = 5555  # restarted: the next command goes to the new pid
    assert live.execute(_command("click 150 120"), frame, lambda: False) is True
    assert fake.to_pid and all(pid == 5555 for pid, _ in fake.to_pid)
    assert fake.hid == []

    fake.to_pid.clear()
    fakes.pid = None  # gone: refused before anything is posted
    with pytest.raises(quartz.PrivacyTargetRefused, match="no longer running"):
        live.execute(_command("click 150 120"), frame, lambda: False)
    assert fake.to_pid == [] and fake.hid == []


def test_private_background_never_reads_the_frontmost_app(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fakes = _install_fakes(monkeypatch, pid=4242)

    def frontmost_must_not_be_read() -> int | None:
        raise AssertionError("a private session must not resolve the frontmost app")

    monkeypatch.setattr("opendive.act.quartz.frontmost_pid", frontmost_must_not_be_read)
    prepared = wiring.make_live("background", privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert not isinstance(prepared, str)
    assert fakes.built[0].pid == 4242
    assert fakes.built[0].privacy_box == PRIVACY_BOX


@pytest.mark.parametrize("mode", ["drive", "background"])
def test_private_session_refuses_an_unresolvable_target_app(
    monkeypatch: pytest.MonkeyPatch, mode: str
) -> None:
    fakes = _install_fakes(monkeypatch, pid=None)
    result = wiring.make_live(mode, privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert isinstance(result, str)
    assert PRIVACY_APP in result
    assert "refusing to act" in result
    assert fakes.built == []
    assert all(not kill.started for kill in fakes.kills)


def test_private_session_without_a_box_or_an_app_is_refused(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fakes = _install_fakes(monkeypatch, pid=4242)
    no_box = wiring.make_live("drive", privacy_app=PRIVACY_APP)
    assert isinstance(no_box, str) and "privacy_box" in no_box
    no_app = wiring.make_live("background", privacy_box=PRIVACY_BOX)
    assert isinstance(no_app, str) and "privacy_app" in no_app
    assert fakes.built == []
    assert all(not kill.started for kill in fakes.kills)


def test_private_focus_guard_is_satisfied_by_the_target_app(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fakes = _install_fakes(monkeypatch, pid=4242)
    prepared = wiring.make_live("drive", privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert not isinstance(prepared, str)
    live, _ = prepared
    guard = live.focus_guard
    assert isinstance(guard, FocusGuard)
    assert guard.pinned == 4242
    front = fakes.fronts[0]
    assert front.pid == 7
    guard.note_prompt()
    guard.note_answered()  # the terminal was in front while the prompt was answered
    assert guard.due is False
    assert guard.refocus() is None
    assert guard.still_in_front() is None
    assert front.activated == []


def test_private_context_reads_the_target_app(monkeypatch: pytest.MonkeyPatch) -> None:
    fakes = _install_fakes(monkeypatch, pid=4242)
    prepared = wiring.make_live("background", privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert not isinstance(prepared, str)
    live, _ = prepared
    assert live.context is not None
    assert live.context() == "AXTextArea Message"
    assert fakes.contexts == [PRIVACY_APP]


def test_make_live_gate_forwards_target_name_and_context(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """B1: the wrapper gate no longer drops target_name/context on a signature mismatch."""
    from opendive.safety import gate as gate_module

    _install_fakes(monkeypatch, pid=4242)
    prepared = wiring.make_live("drive", privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert not isinstance(prepared, str)
    live, _ = prepared

    click = gate_module.call_gate(
        live.gate, _command("click 150 120"), target_name='button "Send"', context=""
    )
    assert (click.action, click.code) == ("confirm", "name_floor")
    enter = gate_module.call_gate(
        live.gate,
        _command("press return"),
        target_name='button "Cancel"',
        context="AXTextArea Message",
    )
    assert (enter.action, enter.code) == ("confirm", "confirm_return_send")


def test_make_live_gate_passes_context_to_gate_check(monkeypatch: pytest.MonkeyPatch) -> None:
    """P4-B3: the wiring gate forwards the context kwarg on both gate calls."""
    _install_fakes(monkeypatch, pid=4242)
    seen: list[tuple[str | None, float | None, str | None]] = []

    def fake_check(
        command: _core.Command,
        *,
        target_name: str | None = None,
        risk_score: float | None = None,
        context: str | None = None,
    ) -> SimpleNamespace:
        del command
        seen.append((target_name, risk_score, context))
        return SimpleNamespace(wants_risk=risk_score is None)

    monkeypatch.setattr(wiring, "gate_check", fake_check)
    prepared = wiring.make_live("drive", privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert not isinstance(prepared, str)
    live, _ = prepared
    verdict = cast(Any, live.gate)(
        _command("press return"),
        target_name='button "Send"',
        context="AXTextArea Message in Terminal",
    )
    assert verdict.wants_risk is False
    assert [entry[0] for entry in seen] == ['button "Send"', 'button "Send"']
    assert [entry[2] for entry in seen] == [
        "AXTextArea Message in Terminal",
        "AXTextArea Message in Terminal",
    ]
    assert seen[0][1] is None and seen[1][1] is not None


def test_non_private_live_is_unchanged(monkeypatch: pytest.MonkeyPatch) -> None:
    fakes = _install_fakes(monkeypatch, pid=4242)
    prepared = wiring.make_live("drive")
    assert not isinstance(prepared, str)
    live, _ = prepared
    assert fakes.built[0].pid is None and fakes.built[0].privacy_box is None
    assert isinstance(live.focus_guard, FocusGuard) and live.focus_guard.pinned is None
    assert live.context is not None
    live.context()
    assert fakes.contexts == [None]

    prepared_bg = wiring.make_live("background")
    assert not isinstance(prepared_bg, str)
    assert fakes.built[1].pid == 99  # the frontmost app


def test_background_without_a_frontmost_app_refuses_and_stops_the_kill_switch(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fakes = _install_fakes(monkeypatch)
    monkeypatch.setattr("opendive.act.quartz.frontmost_pid", lambda: None)
    result = wiring.make_live("background")
    assert isinstance(result, str) and "frontmost" in result
    assert fakes.built == []
    assert fakes.kills and fakes.kills[0].stopped is True


# ------------------------------------------------------ CLI privacy parsing


def test_parse_privacy_box_accepts_frame_pixels() -> None:
    assert wiring.parse_privacy_box("10,20,300,220") == (10, 20, 300, 220)
    assert wiring.parse_privacy_box(" 0 , 0 , 1280 , 720 ") == (0, 0, 1280, 720)


@pytest.mark.parametrize(
    "text",
    [
        "",
        "10,20,300",
        "10,20,300,220,1",
        "a,20,300,220",
        "10.5,20,300,220",
        "10,20,300,",
        "-1,0,10,10",
        "10,-1,300,220",
        "300,20,300,220",  # x1 == x0
        "10,220,300,220",  # y1 == y0
        "300,20,10,220",  # x1 < x0
        "10,220,300,20",  # y1 < y0
    ],
)
def test_parse_privacy_box_refuses_bad_values(text: str) -> None:
    with pytest.raises(ValueError, match="privacy box"):
        wiring.parse_privacy_box(text)


def test_parse_privacy_app_strips_and_caps_the_bundle_id() -> None:
    assert wiring.parse_privacy_app("  com.example.App  ") == "com.example.App"
    assert wiring.parse_privacy_app("x" * wiring.MAX_PRIVACY_APP_CHARS) == "x" * 200
    with pytest.raises(ValueError, match="privacy app"):
        wiring.parse_privacy_app("   ")
    with pytest.raises(ValueError, match="at most"):
        wiring.parse_privacy_app("x" * (wiring.MAX_PRIVACY_APP_CHARS + 1))


# ------------------------------------------------------------- FocusGuard pin


def test_focus_guard_pinned_to_a_target_is_never_refused() -> None:
    front = FakeFront(7)
    guard = FocusGuard(front, pinned=42)
    assert guard.target == 42
    guard.note_prompt()
    guard.note_answered()
    assert guard.due is False
    assert guard.refocus() is None
    assert guard.still_in_front() is None
    guard.due = True
    guard.retarget()
    assert guard.target == 42
    assert front.activated == []


def test_focus_guard_without_a_pin_still_refuses_the_terminal() -> None:
    front = FakeFront(7)
    guard = FocusGuard(front)
    guard.note_prompt()
    guard.note_answered()
    assert "terminal" in (guard.refocus() or "")


# ----------------------------------------------------------- AX reads (ax.py)


class _Node:
    def __init__(self, **attrs: object) -> None:
        self.attrs = attrs


class _FakeAS:
    def __init__(self) -> None:
        self.created: list[int] = []
        self.focused: _Node | None = None

    def AXUIElementCreateApplication(self, pid: int) -> object:
        self.created.append(pid)
        return _Node(AXFocusedUIElement=self.focused)

    def AXUIElementCopyAttributeValue(
        self, element: object, name: str, _: object
    ) -> tuple[int, object | None]:
        attrs: dict[str, object] = getattr(element, "attrs", {})
        return 0, attrs.get(name)


def test_focused_context_with_app_reads_that_app_not_the_frontmost(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeAS()
    fake.focused = _Node(AXRole="AXTextArea", AXTitle="Message")
    monkeypatch.setattr(ax, "AS", fake)
    monkeypatch.setattr(ax, "_app_pid", lambda app: 4242 if app == PRIVACY_APP else None)
    monkeypatch.setattr(ax, "AppKit", _FakeAppKit([_FakeRunningApp(PRIVACY_APP, 4242, "Test App")]))

    def frontmost_must_not_be_read() -> int | None:
        raise AssertionError("an explicit app must not fall back to the frontmost app")

    monkeypatch.setattr(ax, "_frontmost_pid", frontmost_must_not_be_read)
    assert ax.focused_context(app=f" {PRIVACY_APP} ") == "AXTextArea Message in Test App"
    assert fake.created == [4242]


def test_focused_context_appends_the_frontmost_apps_name(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeAS()
    fake.focused = _Node(
        AXRole="AXTextArea",
        AXTitle="Message",
        AXDescription="Terminal",
        AXPlaceholderValue="shell",
    )
    monkeypatch.setattr(ax, "AS", fake)
    monkeypatch.setattr(ax, "_frontmost_pid", lambda: 4242)
    monkeypatch.setattr(ax, "AppKit", _FakeAppKit([_FakeRunningApp(PRIVACY_APP, 4242, "Terminal")]))
    assert ax.focused_context() == "AXTextArea Message Terminal shell in Terminal"
    assert fake.created == [4242]


def test_focused_context_keeps_parts_then_app_name(monkeypatch: pytest.MonkeyPatch) -> None:
    fake = _FakeAS()
    fake.focused = _Node(AXRole="AXTextArea", AXTitle="Message")
    monkeypatch.setattr(ax, "AS", fake)
    monkeypatch.setattr(ax, "_app_pid", lambda app: 4242 if app == PRIVACY_APP else None)
    monkeypatch.setattr(ax, "AppKit", _FakeAppKit([_FakeRunningApp(PRIVACY_APP, 4242, "Terminal")]))
    assert ax.focused_context(app=PRIVACY_APP) == "AXTextArea Message in Terminal"


def test_focused_context_without_a_resolvable_app_name_keeps_the_parts(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeAS()
    fake.focused = _Node(AXRole="AXTextArea", AXTitle="Message")
    monkeypatch.setattr(ax, "AS", fake)
    monkeypatch.setattr(ax, "_frontmost_pid", lambda: 4242)
    monkeypatch.setattr(ax, "AppKit", _FakeAppKit([_FakeRunningApp(PRIVACY_APP, 99, "Other")]))
    assert ax.focused_context() == "AXTextArea Message"
    monkeypatch.setattr(ax, "AppKit", None)
    assert ax.focused_context() == "AXTextArea Message"


def test_focused_context_is_none_without_a_focused_element(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeAS()  # no AXFocusedUIElement
    monkeypatch.setattr(ax, "AS", fake)
    monkeypatch.setattr(ax, "_frontmost_pid", lambda: 4242)
    monkeypatch.setattr(ax, "AppKit", _FakeAppKit([_FakeRunningApp(PRIVACY_APP, 4242, "Terminal")]))
    assert ax.focused_context() is None


def test_focused_context_with_a_missing_app_is_none_not_frontmost(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeAS()
    monkeypatch.setattr(ax, "AS", fake)
    monkeypatch.setattr(ax, "_app_pid", lambda app: None)
    monkeypatch.setattr(
        ax, "_frontmost_pid", lambda: pytest.fail("the frontmost app must not be read")
    )
    assert ax.focused_context(app="com.example.Missing") is None
    assert ax.focused_context(app="  ") is None
    assert fake.created == []


def test_element_table_with_an_explicit_app_never_falls_back_to_frontmost(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeAS()
    monkeypatch.setattr(ax, "AS", fake)
    monkeypatch.setattr(
        ax, "_frontmost_pid", lambda: pytest.fail("the frontmost app must not be read")
    )
    assert ax.element_table(app="  ") == []


class _FakeRunningApp:
    def __init__(self, bundle: str, pid: int, name: str) -> None:
        self._bundle = bundle
        self._pid = pid
        self._name = name

    def bundleIdentifier(self) -> str:
        return self._bundle

    def processIdentifier(self) -> int:
        return self._pid

    def localizedName(self) -> str:
        return self._name


class _FakeAppKit:
    def __init__(self, apps: list[_FakeRunningApp]) -> None:
        workspace = SimpleNamespace(runningApplications=lambda: apps)
        self.NSWorkspace = SimpleNamespace(sharedWorkspace=lambda: workspace)


def test_app_name_reads_the_running_apps_display_name(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeAppKit([_FakeRunningApp(PRIVACY_APP, 4242, "Test App")])
    monkeypatch.setattr(ax, "AppKit", fake)
    assert ax.app_pid(f" {PRIVACY_APP} ") == 4242
    assert ax.app_name(f" {PRIVACY_APP} ") == "Test App"
    assert ax.app_name("com.example.Missing") is None
    assert ax.app_name("  ") is None


# ------------------------------------------------ privacy box click refusal


class _FakeQuartz:
    """A stand-in for the pyobjc Quartz module; records every post."""

    kCGEventLeftMouseDown = 1
    kCGEventLeftMouseUp = 2
    kCGEventRightMouseDown = 3
    kCGEventRightMouseUp = 4
    kCGEventOtherMouseDown = 5
    kCGEventOtherMouseUp = 6
    kCGMouseButtonLeft = 0
    kCGMouseButtonRight = 1
    kCGEventMouseMoved = 7
    kCGHIDEventTap = 0
    kCGEventSourceUserData = 51

    def __init__(self) -> None:
        self.to_pid: list[tuple[int, object]] = []
        self.hid: list[tuple[int, object]] = []

    def CGEventCreateMouseEvent(
        self, source: object, event_type: int, point: tuple[float, float], button: int
    ) -> object:
        del source, point, button
        return ("mouse", event_type)

    def CGEventCreateKeyboardEvent(self, source: object, keycode: int, is_down: bool) -> object:
        del source
        return ("key", keycode, is_down)

    def CGEventSetFlags(self, event: object, flags: int) -> None:
        del event, flags

    def CGEventSetIntegerValueField(self, event: object, field: int, value: int) -> None:
        del event, field, value

    def CGEventPostToPid(self, pid: int, event: object) -> None:
        self.to_pid.append((pid, event))

    def CGEventPost(self, tap: int, event: object) -> None:
        self.hid.append((tap, event))

    def CGEventCreate(self, source: object) -> object:
        del source
        return object()

    def CGEventGetLocation(self, event: object) -> Any:
        del event
        return SimpleNamespace(x=0.0, y=0.0)


def _boxed_background(
    monkeypatch: pytest.MonkeyPatch, box: tuple[int, int, int, int] = PRIVACY_BOX
) -> tuple[quartz.BackgroundExecutor, _FakeQuartz]:
    fake = _FakeQuartz()
    monkeypatch.setattr(quartz, "Quartz", fake)
    mapping = Mapping(1280, 720, 3840.0, 2160.0)
    return quartz.BackgroundExecutor(mapping, 4242, privacy_box=box), fake


@pytest.mark.parametrize("line", ["click 400 300", "double 400 300", "drag 150 120 400 300"])
def test_clicks_outside_the_privacy_box_are_refused(
    monkeypatch: pytest.MonkeyPatch, line: str
) -> None:
    executor, fake = _boxed_background(monkeypatch)
    with pytest.raises(quartz.PrivacyBoxRefused, match="outside the private app"):
        executor.run(_command(line))
    assert fake.to_pid == [] and fake.hid == []


def test_click_inside_the_privacy_box_goes_to_the_target_pid(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    executor, fake = _boxed_background(monkeypatch)
    assert executor.run(_command("click 150 120")) is True
    assert fake.to_pid and all(pid == 4242 for pid, _ in fake.to_pid)
    assert fake.hid == []


def test_release_all_goes_to_the_target_pid_not_the_hid_stream(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    executor, fake = _boxed_background(monkeypatch)
    assert executor.run(_command("release all")) is True
    assert len(fake.to_pid) == 7  # five modifier key-ups, two mouse-ups
    assert all(pid == 4242 for pid, _ in fake.to_pid)
    assert fake.hid == []


def test_hold_mouse_without_a_mappable_position_is_refused(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeQuartz()
    monkeypatch.setattr(quartz, "Quartz", fake)
    executor = quartz.BackgroundExecutor(Mapping(0, 0), 4242, privacy_box=PRIVACY_BOX)
    with pytest.raises(quartz.PrivacyBoxRefused, match="position is unknown"):
        executor.run(_command("hold mouse"))
    assert fake.to_pid == [] and fake.hid == []


def test_drive_executor_with_a_privacy_box_also_refuses_outside_clicks(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeQuartz()
    monkeypatch.setattr(quartz, "Quartz", fake)
    monkeypatch.setattr(quartz, "window_at", lambda px, py: True)
    mapping = Mapping(1280, 720, 3840.0, 2160.0)
    executor = quartz.Executor(mapping, privacy_box=PRIVACY_BOX)
    with pytest.raises(quartz.PrivacyBoxRefused):
        executor.run(_command("click 400 300"))
    assert fake.hid == []
    assert executor.run(_command("click 150 120")) is True
    assert fake.hid and all(tap == 0 for tap, _ in fake.hid)


# ------------------------------------------------ pid re-resolution (stale pid)


def test_background_executor_reresolves_the_pid_for_every_command(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeQuartz()
    monkeypatch.setattr(quartz, "Quartz", fake)
    current: list[int | None] = [4242]
    mapping = Mapping(1280, 720, 3840.0, 2160.0)
    executor = quartz.BackgroundExecutor(
        mapping,
        4242,
        privacy_box=PRIVACY_BOX,
        privacy_app=PRIVACY_APP,
        resolve_pid=lambda: current[0],
    )
    assert executor.run(_command("click 150 120")) is True
    assert fake.to_pid and all(pid == 4242 for pid, _ in fake.to_pid)

    fake.to_pid.clear()
    current[0] = 5555  # the target app restarted with a new pid
    assert executor.run(_command("click 150 120")) is True
    assert executor.pid == 5555
    assert fake.to_pid and all(pid == 5555 for pid, _ in fake.to_pid)

    fake.to_pid.clear()
    current[0] = None  # the target app quit: refused, nothing posted
    with pytest.raises(quartz.PrivacyTargetRefused, match="no longer running"):
        executor.run(_command("click 150 120"))
    assert fake.to_pid == [] and fake.hid == []


# --------------------------------------------------- private `open` gating


def _no_open_binary(monkeypatch: pytest.MonkeyPatch) -> list[list[str]]:
    calls: list[list[str]] = []

    def must_not_run(args: list[str], **kwargs: object) -> object:
        del kwargs
        calls.append(list(args))
        raise AssertionError("/usr/bin/open must not run in a private session")

    monkeypatch.setattr(quartz, "subprocess", SimpleNamespace(run=must_not_run))
    return calls


def _private_open_executor(
    monkeypatch: pytest.MonkeyPatch, *, app_name: str | None = "Test App"
) -> tuple[quartz.BackgroundExecutor, _FakeQuartz, list[list[str]]]:
    fake = _FakeQuartz()
    monkeypatch.setattr(quartz, "Quartz", fake)
    calls = _no_open_binary(monkeypatch)
    monkeypatch.setattr(
        "opendive.ax.app_name", lambda app: app_name if app == PRIVACY_APP else None
    )
    mapping = Mapping(1280, 720, 3840.0, 2160.0)
    executor = quartz.BackgroundExecutor(
        mapping, 4242, privacy_box=PRIVACY_BOX, privacy_app=PRIVACY_APP
    )
    return executor, fake, calls


@pytest.mark.parametrize(
    "line",
    ['open "Safari"', 'open "https://example.com"', 'open "/Applications/Safari.app"'],
)
def test_private_open_of_anything_but_the_target_is_refused(
    monkeypatch: pytest.MonkeyPatch, line: str
) -> None:
    executor, fake, calls = _private_open_executor(monkeypatch)
    with pytest.raises(quartz.PrivateOpenRefused, match="private mode"):
        executor.run(_command(line))
    assert calls == []
    assert fake.to_pid == [] and fake.hid == []


@pytest.mark.parametrize(
    "text", ["Test App", "test app", "Test App.app", PRIVACY_APP, "com.example.app"]
)
def test_private_open_of_the_target_app_is_a_noop(
    monkeypatch: pytest.MonkeyPatch, text: str
) -> None:
    executor, fake, calls = _private_open_executor(monkeypatch)
    assert executor.run(_command(f'open "{text}"')) is True
    assert calls == []
    assert fake.to_pid == [] and fake.hid == []


def test_private_open_needs_the_display_name_when_only_the_bundle_id_is_known(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    executor, _, calls = _private_open_executor(monkeypatch, app_name=None)
    assert executor.run(_command(f'open "{PRIVACY_APP}"')) is True
    assert calls == []
    with pytest.raises(quartz.PrivateOpenRefused):
        executor.run(_command('open "Test App"'))


def test_private_box_without_a_private_app_refuses_open(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake = _FakeQuartz()
    monkeypatch.setattr(quartz, "Quartz", fake)
    calls = _no_open_binary(monkeypatch)
    executor = quartz.Executor(Mapping(1280, 720, 3840.0, 2160.0), privacy_box=PRIVACY_BOX)
    with pytest.raises(quartz.PrivateOpenRefused, match="private target app"):
        executor.run(_command('open "Safari"'))
    assert calls == []


def test_non_private_open_still_runs_usr_bin_open(monkeypatch: pytest.MonkeyPatch) -> None:
    fake = _FakeQuartz()
    monkeypatch.setattr(quartz, "Quartz", fake)
    calls: list[list[str]] = []

    def fake_run(args: list[str], **kwargs: object) -> SimpleNamespace:
        del kwargs
        calls.append(list(args))
        return SimpleNamespace(returncode=0, stderr=b"", stdout=b"")

    monkeypatch.setattr(quartz, "subprocess", SimpleNamespace(run=fake_run))
    executor = quartz.Executor(Mapping(1280, 720, 3840.0, 2160.0))
    assert executor.run(_command('open "Safari"')) is True
    assert calls == [["open", "-a", "Safari"]]
    assert executor.run(_command('open "https://example.com"')) is True
    assert calls[-1] == ["open", "https://example.com"]


# --------------------------------------------- client executor (fail closed)


def test_private_mode_refuses_the_client_executor() -> None:
    from opendive.server.executor import ClientExecutor, make_client_live

    sent: list[tuple[str, dict[str, object]]] = []
    executor = ClientExecutor(lambda kind, data: sent.append((kind, data)))
    refused = make_client_live(executor, privacy_app=PRIVACY_APP, privacy_box=PRIVACY_BOX)
    assert isinstance(refused, str)
    assert "private" in refused and "client" in refused
    box_only = make_client_live(executor, privacy_box=PRIVACY_BOX)
    assert isinstance(box_only, str)
    assert sent == []


def test_non_private_client_executor_still_builds() -> None:
    from opendive.server.executor import ClientExecutor, make_client_live

    executor = ClientExecutor(lambda kind, data: None)
    prepared = make_client_live(executor)
    assert not isinstance(prepared, str)
    assert prepared.gate is not None
