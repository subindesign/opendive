"""Modes: dry-run, guide (never acts), background (no pointer moves), drive."""

from __future__ import annotations

import pytest
from opendive.act.mapping import Mapping
from opendive.act.quartz import BackgroundExecutor
from opendive.brain.prompt import user_message
from opendive.macos import Quartz


def test_each_mode_gets_its_note_in_the_user_message() -> None:
    assert "DRY RUN" in user_message("t", mode="dry-run")
    assert "GUIDE" in user_message("t", mode="guide")
    assert "BACKGROUND" in user_message("t", mode="background")
    assert "DRIVE" in user_message("t", mode="drive")
    assert "DRY RUN" in user_message("t", dry_run=True)


@pytest.mark.skipif(Quartz is None, reason="Quartz is macOS only")
def test_background_executor_records_the_move_instead_of_posting_it() -> None:
    mapping = Mapping(frame_width=100, frame_height=100, screen_width=200, screen_height=200)
    executor = BackgroundExecutor(mapping, pid=1)
    executor._mouse(Quartz.kCGEventMouseMoved, 42.0, 24.0, 0)
    assert executor._cursor() == (42.0, 24.0)


def test_instant_phrases_through_the_binding() -> None:
    from opendive import _core

    down = _core.parse_phrase("scroll down a page", width=1280, height=800)
    assert down is not None and down.line == "scroll 640 400 0 17"
    polite = _core.parse_phrase("please scroll down", width=1280, height=800)
    assert polite is not None and polite.line == "scroll 640 400 0 9"
    assert _core.parse_phrase("undo") is not None
    assert _core.parse_phrase("open the settings and turn on dark mode") is None


@pytest.mark.skipif(Quartz is None, reason="Quartz is macOS only")
def test_executor_refuses_a_click_that_would_hit_bare_desktop(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import opendive.act.quartz as quartz
    from opendive import _core

    monkeypatch.setattr(quartz, "window_at", lambda px, py: False)
    mapping = Mapping(frame_width=1280, frame_height=720, screen_width=3840.0, screen_height=2160.0)
    executor = quartz.Executor(mapping)
    posted: list[object] = []
    monkeypatch.setattr(executor, "_mouse", lambda *a: posted.append(a))
    command = _core.parse_line("click 300 80", width=1280, height=720).command
    assert command is not None
    with pytest.raises(quartz.DesktopClickRefused, match="bare desktop"):
        executor.run(command)
    assert posted == []


@pytest.mark.skipif(Quartz is None, reason="Quartz is macOS only")
def test_window_at_allows_the_menu_bar_strip(monkeypatch: pytest.MonkeyPatch) -> None:
    """The menu bar is a Window Server window, not in the layer-0 list: a
    click on the Window menu must not be refused as bare desktop."""
    import opendive.act.quartz as quartz

    monkeypatch.setattr(quartz, "menu_bar_height", lambda: 38.0)
    monkeypatch.setattr(Quartz, "CGWindowListCopyWindowInfo", lambda *a: [])
    assert quartz.window_at(100, 20) is True  # in the menu bar
    assert quartz.window_at(100, 500) is False  # bare desktop
    assert quartz.window_at(100, 38) is False  # just below the bar


@pytest.mark.skipif(Quartz is None, reason="Quartz is macOS only")
def test_executor_clicks_when_a_window_is_under_the_point(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import opendive.act.quartz as quartz
    from opendive import _core

    monkeypatch.setattr(quartz, "window_at", lambda px, py: True)
    mapping = Mapping(frame_width=1280, frame_height=720, screen_width=3840.0, screen_height=2160.0)
    executor = quartz.Executor(mapping)
    posted: list[object] = []
    monkeypatch.setattr(executor, "_mouse", lambda *a: posted.append(a))
    monkeypatch.setattr(executor, "_sleep", lambda seconds, should_stop: None)
    command = _core.parse_line("click 300 80", width=1280, height=720).command
    assert command is not None
    assert executor.run(command) is True
    assert posted


def test_system_prompt_carries_the_platform_note() -> None:
    from opendive.brain.prompt import platform_prompt, system_prompt

    assert "cmd+l" in platform_prompt("darwin")
    assert "ctrl+l" in platform_prompt("win32")
    # Splitting two windows: the macOS note names the Window menu path (the
    # fn+control+arrow tiling keys are often off), Windows/Linux their own.
    mac = platform_prompt("darwin")
    assert "Move & Resize" in mac and "fn+control+arrow" in mac
    assert "New Document" in mac and "cmd+n" in mac
    assert "win+left" in platform_prompt("win32")
    assert "super+left" in platform_prompt("linux")
    assert "macOS" in system_prompt("darwin")


def test_background_mode_says_an_opened_app_stays_behind() -> None:
    assert "behind" in user_message("t", mode="background")
