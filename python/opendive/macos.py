"""macOS framework modules (Quartz, ApplicationServices), imported lazily.

They are ``None`` on other platforms, so the package still imports on Linux CI.
"""

from __future__ import annotations

import importlib
import os
from typing import Any

Quartz: Any = None
ApplicationServices: Any = None
AppKit: Any = None

try:  # pragma: no cover - exercised on macOS only
    Quartz = importlib.import_module("Quartz")
except ImportError:  # pragma: no cover
    Quartz = None

try:  # pragma: no cover - exercised on macOS only
    ApplicationServices = importlib.import_module("ApplicationServices")
except ImportError:  # pragma: no cover
    ApplicationServices = None

try:  # pragma: no cover - exercised on macOS only
    AppKit = importlib.import_module("AppKit")
except ImportError:  # pragma: no cover
    AppKit = None

# System Settings panes, for the `open …` hint in `opendive doctor`.
SCREEN_RECORDING_PANE = (
    "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
)
ACCESSIBILITY_PANE = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"


def host_app() -> str:
    """The app the user is typing in — the process macOS asks for a permission.

    TCC grants are per responsible app, so a permission given to one terminal
    does not carry to another: the message has to name the right one.
    """
    program = os.environ.get("TERM_PROGRAM", "").strip()
    if program == "Apple_Terminal":
        return "Terminal.app"
    return program or "your terminal app"
