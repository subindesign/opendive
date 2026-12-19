"""The OpenDive app's own permission report (app vs terminal).

TCC grants are per responsible app: a permission given to the terminal does
not carry to OpenDive.app (and the other way round). The app writes what it
was granted to `~/.opendive/app_status.json`; `opendive doctor` prints it next
to the terminal's own status so a mismatch is visible and names the right app.
"""

from __future__ import annotations

import json
import time
from pathlib import Path
from typing import Any


def status_path(home: Path | None = None) -> Path:
    base = Path.home() if home is None else home
    return base / ".opendive" / "app_status.json"


def read_status(path: Path | None = None) -> dict[str, Any] | None:
    """The app's last status object, or None when it never wrote one."""
    target = status_path() if path is None else path
    try:
        data = json.loads(target.read_text())
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def age_text(checked_at: object, now: float | None = None) -> str:
    """`3m ago` style age of `checked_at` (epoch seconds); "" when unknown."""
    if not isinstance(checked_at, (int, float)) or isinstance(checked_at, bool):
        return ""
    seconds = max(0, int((time.time() if now is None else now) - float(checked_at)))
    if seconds < 60:
        return f"{seconds}s ago"
    if seconds < 3600:
        return f"{seconds // 60}m ago"
    return f"{seconds // 3600}h ago"


def report(
    status: dict[str, Any] | None,
    *,
    terminal_screen: bool,
    terminal_ax: bool,
    now: float | None = None,
) -> tuple[list[str], list[str]]:
    """Lines for doctor: what OpenDive.app reports, and a warning when its
    permissions differ from the terminal's own (TCC grants are per app)."""
    if status is None:
        return ["app: no status yet (OpenDive.app has not reported its permissions)"], []
    screen = status.get("screen") is True
    ax = status.get("accessibility") is True
    when = age_text(status.get("checked_at"), now)
    suffix = f" ({when})" if when else ""
    lines = [
        f"app (OpenDive.app): screen recording {'✓' if screen else '✗'} · "
        f"accessibility {'✓' if ax else '✗'}{suffix}"
    ]
    notes: list[str] = []
    if screen != terminal_screen or ax != terminal_ax:
        notes.append(
            "permissions differ between this terminal and OpenDive.app — grant them to the "
            "app you actually launch (System Settings > Privacy & Security)"
        )
    return lines, notes
