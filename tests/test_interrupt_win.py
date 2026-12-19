"""Windows low-level input hooks: parsing, off-Windows start(), fake Win32 API.

No real hooks and no OS input: the hook procedures are exercised with
structures built in memory and a scripted user32/kernel32.
"""

from __future__ import annotations

import ctypes
import sys
from ctypes import wintypes
from typing import Any

import pytest
from opendive.act import interrupt_win as hooks
from opendive.act.interrupt import UserInputMonitor
from opendive.act.interrupt_win import (
    KBDLLHOOKSTRUCT,
    MSLLHOOKSTRUCT,
    OUR_TAG,
    VK_ESCAPE,
    WH_KEYBOARD_LL,
    WH_MOUSE_LL,
    WM_KEYDOWN,
    WM_KEYUP,
    WM_LBUTTONDOWN,
    WM_MBUTTONDOWN,
    WM_MOUSEHWHEEL,
    WM_MOUSEMOVE,
    WM_MOUSEWHEEL,
    WM_QUIT,
    WM_RBUTTONDOWN,
    WM_SYSKEYDOWN,
    WindowsHookFeed,
    key_event,
    mouse_event,
)
from opendive.safety.killswitch import ESCAPE_KEYCODE, KillSwitch

NEXT_RESULT = 42


class FakeUser32:
    """Records hook install/unhook and hands GetMessageW scripted results."""

    def __init__(
        self, *, keyboard: int = 1, mouse: int = 2, messages: list[int] | None = None
    ) -> None:
        self.keyboard = keyboard
        self.mouse = mouse
        self.messages = [0] if messages is None else list(messages)
        self.hooks: list[tuple[int, Any]] = []
        self.unhooked: list[int] = []
        self.next_calls: list[tuple[Any, int, int, int]] = []
        self.posted: list[tuple[int, int, int, int]] = []
        self.peeked = 0

    def PeekMessageW(self, msg: Any, hwnd: Any, lo: Any, hi: Any, remove: Any) -> int:
        del msg, hwnd, lo, hi, remove
        self.peeked += 1
        return 0

    def SetWindowsHookExW(self, hook_id: int, proc: Any, hmod: Any, thread_id: int) -> int:
        del hmod, thread_id
        self.hooks.append((hook_id, proc))
        return self.keyboard if hook_id == WH_KEYBOARD_LL else self.mouse

    def UnhookWindowsHookEx(self, handle: int) -> int:
        self.unhooked.append(handle)
        return 1

    def CallNextHookEx(self, handle: Any, n_code: int, wparam: int, lparam: int) -> int:
        self.next_calls.append((handle, n_code, wparam, lparam))
        return NEXT_RESULT

    def GetMessageW(self, msg: Any, hwnd: Any, lo: Any, hi: Any) -> int:
        del msg, hwnd, lo, hi
        return self.messages.pop(0) if self.messages else 0

    def PostThreadMessageW(self, thread_id: int, msg: int, wparam: int, lparam: int) -> int:
        self.posted.append((thread_id, msg, wparam, lparam))
        return 1


class FakeKernel32:
    """Returns a fixed hook-thread id and module handle."""

    def __init__(self, thread_id: int = 1234) -> None:
        self.thread_id = thread_id

    def GetCurrentThreadId(self) -> int:
        return self.thread_id

    def GetModuleHandleW(self, name: Any) -> int:
        del name
        return 99


def _identity(fn: Any) -> Any:
    return fn


def _install_fakes(
    monkeypatch: pytest.MonkeyPatch, user32: FakeUser32, kernel32: FakeKernel32
) -> None:
    def fake_api() -> tuple[Any, Any]:
        return user32, kernel32

    monkeypatch.setattr(hooks, "_api", fake_api)
    monkeypatch.setattr(hooks, "HOOKPROC", _identity)


def _key_info(vk: int = VK_ESCAPE, extra: int = 0) -> KBDLLHOOKSTRUCT:
    return KBDLLHOOKSTRUCT(vk, 1, 0, 0, extra)


def _mouse_info(extra: int = 0) -> MSLLHOOKSTRUCT:
    return MSLLHOOKSTRUCT(wintypes.POINT(10, 20), 0, 0, 0, extra)


def test_keyboard_event_filtering() -> None:
    info = _key_info()
    assert key_event(WM_KEYDOWN, info) == ("key_down", VK_ESCAPE, False)
    assert key_event(WM_SYSKEYDOWN, info) == ("key_down", VK_ESCAPE, False)
    assert key_event(WM_KEYUP, info) is None
    tagged = _key_info(0x41, OUR_TAG)
    assert key_event(WM_KEYDOWN, tagged) == ("key_down", 0x41, True)
    other = _key_info(0x41, OUR_TAG ^ 1)
    assert key_event(WM_KEYDOWN, other) == ("key_down", 0x41, False)


def test_mouse_event_filtering() -> None:
    info = _mouse_info()
    assert mouse_event(WM_MOUSEMOVE, info) == ("mouse_move", False)
    assert mouse_event(WM_LBUTTONDOWN, info) == ("mouse_down", False)
    assert mouse_event(WM_RBUTTONDOWN, info) == ("mouse_down", False)
    assert mouse_event(WM_MBUTTONDOWN, info) == ("mouse_down", False)
    assert mouse_event(0x020B, info) == ("mouse_down", False)  # WM_XBUTTONDOWN
    assert mouse_event(WM_MOUSEWHEEL, info) == ("scroll", False)
    assert mouse_event(WM_MOUSEHWHEEL, info) == ("scroll", False)
    assert mouse_event(0x0202, info) is None  # button up: not part of the tap
    tagged = _mouse_info(OUR_TAG)
    assert mouse_event(WM_MOUSEMOVE, tagged) == ("mouse_move", True)


def test_start_returns_false_off_windows(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(hooks, "_IS_WINDOWS", False)
    monitor = UserInputMonitor(KillSwitch())
    feed = WindowsHookFeed(monitor)
    assert feed.start() is False
    assert feed._thread is None
    feed.stop()
    assert hooks.start(monitor) is False


@pytest.mark.skipif(sys.platform == "win32", reason="Windows has ctypes.WinDLL")
def test_api_raises_off_windows() -> None:
    with pytest.raises(OSError, match="only available on Windows"):
        hooks._api()


@pytest.mark.skipif(sys.platform == "win32", reason="Windows has ctypes.WINFUNCTYPE")
def test_hookproc_is_none_off_windows() -> None:
    assert hooks.HOOKPROC is None


def test_vk_escape_is_mapped_for_the_shared_monitor() -> None:
    kills: list[int] = []
    monitor = UserInputMonitor(KillSwitch(window_s=10.0), on_kill=lambda: kills.append(1))
    feed = WindowsHookFeed(monitor)
    feed.handle("key_down", VK_ESCAPE, tagged=False)
    assert monitor.killed is False
    feed.handle("key_down", VK_ESCAPE, tagged=False)
    assert monitor.killed is True
    assert kills == [1]
    assert hooks.monitor_keycode(VK_ESCAPE) == ESCAPE_KEYCODE
    assert hooks.monitor_keycode(0x0D) == 0x0D


def test_tagged_injected_events_are_ignored_by_the_monitor() -> None:
    monitor = UserInputMonitor(KillSwitch())
    feed = WindowsHookFeed(monitor)
    feed.handle("key_down", 0x41, tagged=True)
    feed.handle("mouse_down", None, tagged=True)
    assert monitor.user_events == 0
    assert monitor.last_user_input is None
    feed.handle("mouse_move", None, tagged=False)
    assert monitor.user_events == 1


def test_run_hook_installs_and_unhooks_both_hooks(monkeypatch: pytest.MonkeyPatch) -> None:
    user32, kernel32 = FakeUser32(), FakeKernel32(thread_id=77)
    _install_fakes(monkeypatch, user32, kernel32)
    feed = WindowsHookFeed(UserInputMonitor(KillSwitch()))
    hooks.run_hook(feed)
    assert [hook_id for hook_id, _ in user32.hooks] == [WH_KEYBOARD_LL, WH_MOUSE_LL]
    assert user32.peeked == 1  # message queue created before WM_QUIT can arrive
    assert user32.unhooked == [1, 2]
    assert feed.error is None
    assert feed._ready.is_set()
    assert feed._hook_thread_id is None


def test_run_hook_reports_a_keyboard_hook_failure(monkeypatch: pytest.MonkeyPatch) -> None:
    user32, kernel32 = FakeUser32(keyboard=0), FakeKernel32()
    _install_fakes(monkeypatch, user32, kernel32)
    feed = WindowsHookFeed(UserInputMonitor(KillSwitch()))
    hooks.run_hook(feed)
    assert feed.error is not None
    assert feed.error.startswith("could not install keyboard hook (Windows error ")
    assert [hook_id for hook_id, _ in user32.hooks] == [WH_KEYBOARD_LL]
    assert user32.unhooked == []
    assert feed._ready.is_set()


def test_run_hook_reports_a_mouse_hook_failure_and_unhooks_the_keyboard(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    user32, kernel32 = FakeUser32(mouse=0), FakeKernel32()
    _install_fakes(monkeypatch, user32, kernel32)
    feed = WindowsHookFeed(UserInputMonitor(KillSwitch()))
    hooks.run_hook(feed)
    assert feed.error is not None
    assert feed.error.startswith("could not install mouse hook (Windows error ")
    assert user32.unhooked == [1]
    assert feed._ready.is_set()


def test_hook_callbacks_report_events_and_always_call_next_hook(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    user32, kernel32 = FakeUser32(), FakeKernel32()
    _install_fakes(monkeypatch, user32, kernel32)
    monitor = UserInputMonitor(KillSwitch(window_s=10.0))
    feed = WindowsHookFeed(monitor)
    hooks.run_hook(feed)
    keyboard_proc: Any = user32.hooks[0][1]
    mouse_proc: Any = user32.hooks[1][1]
    user32.next_calls.clear()

    info = KBDLLHOOKSTRUCT(0x41, 1, 0, 0, 0)
    lparam = ctypes.addressof(info)
    assert keyboard_proc(0, WM_KEYDOWN, lparam) == NEXT_RESULT
    assert monitor.user_events == 1
    assert user32.next_calls[-1] == (None, 0, WM_KEYDOWN, lparam)

    # A negative n_code is passed straight on without decoding lparam.
    assert keyboard_proc(-1, WM_KEYDOWN, 0) == NEXT_RESULT
    assert user32.next_calls[-1] == (None, -1, WM_KEYDOWN, 0)
    assert monitor.user_events == 1

    mouse_info = MSLLHOOKSTRUCT(wintypes.POINT(10, 20), 0, 0, 0, 0)
    mouse_lparam = ctypes.addressof(mouse_info)
    assert mouse_proc(0, WM_MOUSEMOVE, mouse_lparam) == NEXT_RESULT
    assert monitor.user_events == 2
    assert user32.next_calls[-1] == (None, 0, WM_MOUSEMOVE, mouse_lparam)

    # Tagged injected events are still passed on, but not counted by the monitor.
    tagged = KBDLLHOOKSTRUCT(0x41, 1, 0, 0, OUR_TAG)
    assert keyboard_proc(0, WM_KEYDOWN, ctypes.addressof(tagged)) == NEXT_RESULT
    assert monitor.user_events == 2


def test_keyboard_hook_feeds_vk_escape_to_the_kill_switch(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    user32, kernel32 = FakeUser32(), FakeKernel32()
    _install_fakes(monkeypatch, user32, kernel32)
    kills: list[int] = []
    monitor = UserInputMonitor(KillSwitch(window_s=10.0), on_kill=lambda: kills.append(1))
    feed = WindowsHookFeed(monitor)
    hooks.run_hook(feed)
    keyboard_proc: Any = user32.hooks[0][1]
    info = _key_info(VK_ESCAPE)
    address = ctypes.addressof(info)
    keyboard_proc(0, WM_KEYDOWN, address)
    assert monitor.killed is False
    keyboard_proc(0, WM_KEYDOWN, address)
    assert monitor.killed is True
    assert kills == [1]


def test_stop_hook_posts_wm_quit_to_the_hook_thread(monkeypatch: pytest.MonkeyPatch) -> None:
    user32, kernel32 = FakeUser32(), FakeKernel32(thread_id=77)
    _install_fakes(monkeypatch, user32, kernel32)
    feed = WindowsHookFeed(UserInputMonitor(KillSwitch()))
    feed._hook_thread_id = 77
    hooks.stop_hook(feed)
    assert user32.posted == [(77, WM_QUIT, 0, 0)]
    assert feed._hook_thread_id is None


def test_stop_hook_without_a_hook_thread_does_nothing(monkeypatch: pytest.MonkeyPatch) -> None:
    def fail() -> tuple[Any, Any]:
        raise AssertionError("_api must not be called")

    monkeypatch.setattr(hooks, "_api", fail)
    feed = WindowsHookFeed(UserInputMonitor(KillSwitch()))
    hooks.stop_hook(feed)
    assert feed._hook_thread_id is None
