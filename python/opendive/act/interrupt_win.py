"""Windows low-level input hooks: WH_KEYBOARD_LL + WH_MOUSE_LL (ctypes).

Listen-only: the hooks always call CallNextHookEx and never modify or block
events. Our own injected events carry OUR_TAG in dwExtraInfo and are ignored
by the shared UserInputMonitor.handle logic.

The module imports cleanly on
every platform: the Win32 DLLs are looked up only when a hook is installed,
and ``WindowsHookFeed.start()`` (as well as the module-level ``start()``)
returns False off Windows.

Escape: the shared ``UserInputMonitor`` compares Esc against
``safety.killswitch.ESCAPE_KEYCODE`` (the macOS CGKeyCode, 53), while Windows
reports VK_ESCAPE (0x1B). ``monitor_keycode()`` maps the Windows key code for
the monitor so the reused kill switch fires on Windows too.
"""

from __future__ import annotations

import contextlib
import ctypes
import sys
import threading
from ctypes import wintypes
from typing import TYPE_CHECKING, Any

from ..safety.killswitch import ESCAPE_KEYCODE

if TYPE_CHECKING:  # pragma: no cover - typing only
    from .interrupt import UserInputMonitor

WH_KEYBOARD_LL = 13
WH_MOUSE_LL = 14

WM_QUIT = 0x0012

WM_KEYDOWN = 0x0100
WM_KEYUP = 0x0101
WM_SYSKEYDOWN = 0x0104
WM_SYSKEYUP = 0x0105

WM_MOUSEMOVE = 0x0200
WM_LBUTTONDOWN = 0x0201
WM_RBUTTONDOWN = 0x0204
WM_MBUTTONDOWN = 0x0207
WM_MOUSEWHEEL = 0x020A
WM_XBUTTONDOWN = 0x020B
WM_MOUSEHWHEEL = 0x020E

VK_ESCAPE = 0x1B

#: Marks the agent's own injected events in dwExtraInfo (the Windows
#: counterpart of ``act.interrupt.AGENT_EVENT_TAG``).
OUR_TAG = 0x05C7D1FE

LRESULT = ctypes.c_ssize_t
ULONG_PTR = ctypes.c_size_t

MOUSE_KINDS: dict[int, str] = {
    WM_MOUSEMOVE: "mouse_move",
    WM_LBUTTONDOWN: "mouse_down",
    WM_RBUTTONDOWN: "mouse_down",
    WM_MBUTTONDOWN: "mouse_down",
    WM_XBUTTONDOWN: "mouse_down",
    WM_MOUSEWHEEL: "scroll",
    WM_MOUSEHWHEEL: "scroll",
}

#: False off Windows (and monkeypatchable in tests without touching sys).
_IS_WINDOWS = sys.platform == "win32"


class KBDLLHOOKSTRUCT(ctypes.Structure):
    """The lParam of a WH_KEYBOARD_LL hook (``KBDLLHOOKSTRUCT``)."""

    _fields_ = [
        ("vkCode", wintypes.DWORD),
        ("scanCode", wintypes.DWORD),
        ("flags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    ]


class MSLLHOOKSTRUCT(ctypes.Structure):
    """The lParam of a WH_MOUSE_LL hook (``MSLLHOOKSTRUCT``)."""

    _fields_ = [
        ("pt", wintypes.POINT),
        ("mouseData", wintypes.DWORD),
        ("flags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    ]


# ctypes.WINFUNCTYPE exists only on Windows; HOOKPROC stays None elsewhere so
# importing this module works on macOS and Linux.
_WINFUNCTYPE: Any = getattr(ctypes, "WINFUNCTYPE", None)
HOOKPROC: Any = (
    _WINFUNCTYPE(LRESULT, ctypes.c_int, wintypes.WPARAM, wintypes.LPARAM)
    if _WINFUNCTYPE is not None
    else None
)


def key_event(wparam: int, info: KBDLLHOOKSTRUCT) -> tuple[str, int, bool] | None:
    """(kind, virtual-key code, tagged) for key-down events, else None."""
    if wparam not in (WM_KEYDOWN, WM_SYSKEYDOWN):
        return None
    return "key_down", int(info.vkCode), int(info.dwExtraInfo) == OUR_TAG


def mouse_event(wparam: int, info: MSLLHOOKSTRUCT) -> tuple[str, bool] | None:
    """(kind, tagged) for the mouse messages the hook cares about, else None."""
    kind = MOUSE_KINDS.get(wparam)
    if kind is None:
        return None
    return kind, int(info.dwExtraInfo) == OUR_TAG


def monitor_keycode(vk: int) -> int:
    """Translate a Windows virtual-key code for `UserInputMonitor.handle`.

    Escape becomes `safety.killswitch.ESCAPE_KEYCODE` so the shared kill
    switch sees the same key on Windows as on macOS; every other key passes
    through unchanged.
    """
    return ESCAPE_KEYCODE if vk == VK_ESCAPE else vk


def _api() -> tuple[Any, Any]:
    """Configure and return the (user32, kernel32) WinDLL handles."""
    win_dll: Any = getattr(ctypes, "WinDLL", None)
    if win_dll is None:
        raise OSError("Windows low-level hooks are only available on Windows")
    user32 = win_dll("user32", use_last_error=True)
    kernel32 = win_dll("kernel32", use_last_error=True)
    user32.SetWindowsHookExW.argtypes = [
        ctypes.c_int,
        HOOKPROC,
        wintypes.HINSTANCE,
        wintypes.DWORD,
    ]
    user32.SetWindowsHookExW.restype = wintypes.HANDLE
    user32.UnhookWindowsHookEx.argtypes = [wintypes.HANDLE]
    user32.UnhookWindowsHookEx.restype = wintypes.BOOL
    user32.CallNextHookEx.argtypes = [
        wintypes.HANDLE,
        ctypes.c_int,
        wintypes.WPARAM,
        wintypes.LPARAM,
    ]
    user32.CallNextHookEx.restype = LRESULT
    user32.GetMessageW.argtypes = [
        ctypes.POINTER(wintypes.MSG),
        wintypes.HWND,
        wintypes.UINT,
        wintypes.UINT,
    ]
    user32.GetMessageW.restype = ctypes.c_int
    user32.PeekMessageW.argtypes = [
        ctypes.POINTER(wintypes.MSG),
        wintypes.HWND,
        wintypes.UINT,
        wintypes.UINT,
        wintypes.UINT,
    ]
    user32.PeekMessageW.restype = wintypes.BOOL
    user32.PostThreadMessageW.argtypes = [
        wintypes.DWORD,
        wintypes.UINT,
        wintypes.WPARAM,
        wintypes.LPARAM,
    ]
    user32.PostThreadMessageW.restype = wintypes.BOOL
    kernel32.GetCurrentThreadId.argtypes = []
    kernel32.GetCurrentThreadId.restype = wintypes.DWORD
    kernel32.GetModuleHandleW.argtypes = [wintypes.LPCWSTR]
    kernel32.GetModuleHandleW.restype = wintypes.HANDLE
    return user32, kernel32


def _last_error() -> int:
    """The calling thread's last Win32 error (0 where ctypes has no reader)."""
    getter: Any = getattr(ctypes, "get_last_error", None)
    return int(getter()) if getter is not None else 0


class WindowsHookFeed:
    """The listen-only low-level hooks that feed a `UserInputMonitor` (Windows).

    Like `act.interrupt.EventTapFeed` on macOS: the hooks run on a background
    thread with their own message loop, never swallow or rewrite an event,
    and report injected events (`OUR_TAG`) as `tagged` so the monitor ignores
    them. `start()` is False off Windows or when a hook cannot be installed.
    """

    def __init__(self, monitor: UserInputMonitor) -> None:
        self.monitor = monitor
        self.error: str | None = None
        self._ready = threading.Event()
        self._thread: threading.Thread | None = None
        self._hook_thread_id: int | None = None

    def handle(self, kind: str, keycode: int | None, tagged: bool) -> None:
        """Feed one parsed event to the shared monitor (Escape is mapped)."""
        mapped = None if keycode is None else monitor_keycode(keycode)
        self.monitor.handle(kind, mapped, tagged)

    def start(self) -> bool:
        """Start listening in the background; False when unavailable."""
        if not _IS_WINDOWS:
            return False
        if self._thread is not None and self._thread.is_alive():
            return True
        self.error = None
        self._ready.clear()
        thread = threading.Thread(
            target=run_hook,
            args=(self,),
            name="opendive-input-hook",
            daemon=True,
        )
        thread.start()
        self._thread = thread
        if not self._ready.wait(2.0):
            self.error = "input hook startup timed out"
            return False
        if self.error is not None:
            thread.join(timeout=1.0)
            self._thread = None
            return False
        return True

    def stop(self) -> None:
        """Remove the hooks and wait for the message loop to exit."""
        if not _IS_WINDOWS:
            self._thread = None
            return
        stop_hook(self)
        thread = self._thread
        if thread is not None and thread is not threading.current_thread():
            thread.join(timeout=2.0)
        self._thread = None
        self._hook_thread_id = None


def run_hook(feed: WindowsHookFeed) -> None:
    """Install both hooks on the calling thread and pump messages until stopped."""
    user32, kernel32 = _api()
    msg = wintypes.MSG()
    # Create this thread's message queue before another thread can post WM_QUIT.
    user32.PeekMessageW(ctypes.byref(msg), None, 0, 0, 0)

    def keyboard_proc(n_code: int, wparam: int, lparam: int) -> int:
        if n_code >= 0:
            with contextlib.suppress(Exception):
                parsed = key_event(int(wparam), KBDLLHOOKSTRUCT.from_address(int(lparam)))
                if parsed is not None:
                    kind, keycode, tagged = parsed
                    feed.handle(kind, keycode, tagged)
        return int(user32.CallNextHookEx(None, n_code, wparam, lparam))

    def mouse_proc(n_code: int, wparam: int, lparam: int) -> int:
        if n_code >= 0:
            with contextlib.suppress(Exception):
                parsed = mouse_event(int(wparam), MSLLHOOKSTRUCT.from_address(int(lparam)))
                if parsed is not None:
                    kind, tagged = parsed
                    feed.handle(kind, None, tagged)
        return int(user32.CallNextHookEx(None, n_code, wparam, lparam))

    kb_proc = HOOKPROC(keyboard_proc)
    mouse_proc_ref = HOOKPROC(mouse_proc)
    hmod = kernel32.GetModuleHandleW(None)
    h_keyboard = user32.SetWindowsHookExW(WH_KEYBOARD_LL, kb_proc, hmod, 0)
    if not h_keyboard:
        feed.error = f"could not install keyboard hook (Windows error {_last_error()})"
        feed._ready.set()
        return
    h_mouse = user32.SetWindowsHookExW(WH_MOUSE_LL, mouse_proc_ref, hmod, 0)
    if not h_mouse:
        err = _last_error()
        user32.UnhookWindowsHookEx(h_keyboard)
        feed.error = f"could not install mouse hook (Windows error {err})"
        feed._ready.set()
        return
    # Both callback objects stay in this stack frame until we unhook.
    feed._hook_thread_id = int(kernel32.GetCurrentThreadId())
    feed._ready.set()
    try:
        while not feed.error:
            ret = user32.GetMessageW(ctypes.byref(msg), None, 0, 0)
            if ret == -1:
                raise OSError(_last_error(), "GetMessageW failed")
            if ret == 0:
                break
    finally:
        user32.UnhookWindowsHookEx(h_keyboard)
        user32.UnhookWindowsHookEx(h_mouse)
        feed._hook_thread_id = None


def stop_hook(feed: WindowsHookFeed) -> None:
    """Post WM_QUIT to the hook thread so its message loop leaves."""
    thread_id = feed._hook_thread_id
    if not thread_id:
        return
    user32, _kernel32 = _api()
    user32.PostThreadMessageW(int(thread_id), WM_QUIT, 0, 0)
    thread = feed._thread
    if thread is not None and thread.is_alive() and thread is not threading.current_thread():
        thread.join(timeout=2.0)
    feed._hook_thread_id = None


def start(monitor: UserInputMonitor) -> bool:
    """Start hooks for `monitor`; False off Windows.

    Convenience wrapper around `WindowsHookFeed`; hold the feed yourself when
    you need to `stop()` it.
    """
    if not _IS_WINDOWS:
        return False
    return WindowsHookFeed(monitor).start()
