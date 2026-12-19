"""Builds the live (input-posting) context shared by the CLI and the brain server."""

from __future__ import annotations

import sys
from collections.abc import Callable

from . import _core
from .act.mapping import Mapping
from .brain.loop import Live
from .capture import Frame, display_size
from .decide.base import Decider
from .decide.heuristic import HeuristicDecider
from .macos import host_app
from .safety.gate import available as gate_available
from .safety.gate import check as gate_check
from .safety.killswitch import KillSwitch

PrivacyBox = tuple[int, int, int, int]

MAX_PRIVACY_APP_CHARS = 200


def parse_privacy_app(text: str) -> str:
    """A private-mode bundle id: stripped, non-empty, capped like the server."""
    app = text.strip()
    if not app:
        raise ValueError("privacy app must be a bundle identifier (got an empty value)")
    if len(app) > MAX_PRIVACY_APP_CHARS:
        raise ValueError(f"privacy app must be at most {MAX_PRIVACY_APP_CHARS} characters")
    return app


def parse_privacy_box(text: str) -> PrivacyBox:
    """`X0,Y0,X1,Y1` in frame pixels, validated like the server's privacy_box."""
    parts = text.split(",")
    if len(parts) != 4:
        raise ValueError("privacy box must be X0,Y0,X1,Y1 in frame pixels")
    try:
        values = [int(part.strip()) for part in parts]
    except ValueError:
        raise ValueError("privacy box must be four integers X0,Y0,X1,Y1 in frame pixels") from None
    x0, y0, x1, y1 = values
    if x0 < 0 or y0 < 0 or x1 <= x0 or y1 <= y0:
        raise ValueError("privacy box must be four non-negative integers with X1 > X0 and Y1 > Y0")
    return x0, y0, x1, y1


def make_live(
    mode: str = "drive",
    decider: Decider | None = None,
    *,
    privacy_app: str | None = None,
    privacy_box: PrivacyBox | None = None,
) -> tuple[Live, KillSwitch] | str:
    """Build the live dispatch context for drive or background, or say why not.

    `decider` answers the gate's risk question (wants_risk); the offline
    heuristic is the default.

    A private session (`privacy_app`, a bundle id, with the target's window
    `privacy_box` in frame pixels) is pinned to that app: every event is
    posted to its process whatever is frontmost, its focused element is read
    for the gate's context rules, the focus guard is satisfied by the target
    target app (keys posted to its pid cannot land in the terminal), and a click
    outside the box is refused. The target pid is re-resolved before every
    command (a restarted app gets its new pid; a gone app refuses the command).
    A private session missing either half, or a target app that cannot be
    resolved (not running), refuses to act.
    """
    if decider is None:
        decider = HeuristicDecider()
    if not gate_available():
        return "the safety gate extension is unavailable; refusing to run live"

    from .act.quartz import BackgroundExecutor, Executor, accessibility_trusted, frontmost_pid
    from .ax import app_pid, focused_context

    if not accessibility_trusted():
        return (
            f"Accessibility permission is missing for {host_app()}. Enable it in System Settings > "
            "Privacy & Security > Accessibility, quit and reopen the app, then retry "
            "(see `opendive doctor`)"
        )

    target_app = privacy_app.strip() if privacy_app else ""
    if target_app and privacy_box is None:
        return (
            "private mode needs the target app's window box (privacy_box) to check clicks "
            "against; refusing to act"
        )
    if privacy_box is not None and not target_app:
        return (
            "private mode needs the target app's bundle id (privacy_app) to pin input to "
            "its process; refusing to act"
        )
    target_pid: int | None = None
    if target_app:
        target_pid = app_pid(target_app)
        if target_pid is None:
            return (
                f"private mode needs the target app {target_app} to be running; its process "
                "could not be resolved — refusing to act"
            )

    kill = KillSwitch()
    if not kill.start():
        print(
            "kill switch: could not listen for Escape — Ctrl+C still stops between commands",
            file=sys.stderr,
        )

    executor: Executor
    if target_pid is not None:
        # Private session: post straight to the target app's process in every
        # live mode (drive included — never the HID stream). The pid is
        # re-resolved from the bundle id before every command: an app that
        # quits or restarts mid-run must not keep receiving events at a stale
        # pid, and a target that is gone is refused (the resolver returns None).

        def resolve_target_pid() -> int | None:
            return app_pid(target_app)

        executor = BackgroundExecutor(
            Mapping(frame_width=0, frame_height=0),
            target_pid,
            privacy_box=privacy_box,
            privacy_app=target_app,
            resolve_pid=resolve_target_pid,
        )
    elif mode == "background":
        pid = frontmost_pid()
        if pid is None:
            kill.stop()
            return "background mode needs a frontmost app to act in"
        executor = BackgroundExecutor(
            Mapping(frame_width=0, frame_height=0), pid, privacy_box=privacy_box
        )
    else:
        executor = Executor(Mapping(frame_width=0, frame_height=0), privacy_box=privacy_box)

    def execute(
        command: _core.Command, frame: Frame | None, should_stop: Callable[[], bool]
    ) -> bool:
        if frame is not None:
            width, height = display_size()
            executor.mapping = Mapping(
                frame_width=frame.width,
                frame_height=frame.height,
                screen_width=float(width),
                screen_height=float(height),
            )
        return executor.run(command, should_stop=should_stop)

    def gate(
        command: _core.Command,
        *,
        target_name: str | None = None,
        context: str | None = None,
    ) -> _core.Verdict:
        verdict = gate_check(command, target_name=target_name, context=context)
        if verdict.wants_risk:
            verdict = gate_check(
                command,
                target_name=target_name,
                risk_score=decider.risk(command),
                context=context,
            )
        return verdict

    from .act.focus import FocusGuard, make_front_app

    context: Callable[[], str | None]
    if target_app:

        def context() -> str | None:
            return focused_context(app=target_app)

        focus_guard = FocusGuard(make_front_app(), pinned=target_pid)
    else:
        context = focused_context
        focus_guard = FocusGuard(make_front_app())

    live = Live(
        gate=gate,
        execute=execute,
        should_stop=lambda: kill.triggered,
        app_response="observe",
        context=context,
        focus_guard=focus_guard,
    )
    return live, kill
