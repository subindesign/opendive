"""Configuration: defaults → user TOML → ./opendive.toml → OPENDIVE_* env → CLI flags.

API keys are never stored here: config only names the environment variable
that holds each vendor's key (see providers/openai_compatible.py).
"""

from __future__ import annotations

import os
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .permissions import ensure_dir

ENV_PREFIX = "OPENDIVE_"
SETTINGS: tuple[str, ...] = (
    "provider",
    "max_turns",
    "max_tokens",
    "timeout_s",
    "runs_dir",
    "data_dir",
    "screen",
    "max_edge",
    "jpeg_quality",
    "change_threshold",
    "heartbeat_s",
    "pointer",
    "dexter_url",
    "pointer_max_seconds",
    "pointer_max_presses",
    "pointer_guard_box",
    "dexter_allow_cleartext",
    "codex_bin",
    "codex_effort",
)
# The working-directory file is untrusted: it may not choose where requests go.
CWD_FORBIDDEN: tuple[str, ...] = ("provider", "pointer", "dexter_url", "codex_bin")

_DEFAULTS: dict[str, Any] = {
    "provider": "fake:script",
    "max_turns": 8,
    "max_tokens": 600,
    "timeout_s": 60.0,
    "screen": True,
    "max_edge": 1280,
    "jpeg_quality": 70,
    "change_threshold": 1.5,
    "heartbeat_s": 2.0,
    # Pointer lane (Dexter): off unless set. "dexter" or "dexter:ws://host:port/ws".
    "pointer": "",
    "dexter_url": "",
    "pointer_max_seconds": 20.0,
    "pointer_max_presses": 2,
    "pointer_guard_box": "",
    "dexter_allow_cleartext": False,
    # chatgpt: provider — the user's own Codex CLI (see providers/chatgpt.py).
    "codex_bin": "",
    "codex_effort": "low",
}

_TRUE = {"1", "true", "yes", "on"}
_FALSE = {"0", "false", "no", "off"}


class ConfigError(ValueError):
    """A config file could not be read, or tried to set something it may not."""


@dataclass(frozen=True)
class Config:
    provider: str
    max_turns: int
    max_tokens: int
    timeout_s: float
    runs_dir: Path
    data_dir: Path
    screen: bool = True
    max_edge: int = 1280
    jpeg_quality: int = 70
    change_threshold: float = 1.5
    heartbeat_s: float = 2.0
    # Pointer lane: the planner writes `point "Click the Apply button"` and a
    # pointer model does the mouse work. Off unless set.
    pointer: str = ""
    dexter_url: str = ""
    pointer_max_seconds: float = 20.0
    pointer_max_presses: int = 2
    pointer_guard_box: str = ""
    dexter_allow_cleartext: bool = False
    # chatgpt: provider — absolute path to a trusted Codex CLI ("" = search),
    # and the reasoning effort each Codex turn asks for.
    codex_bin: str = ""
    codex_effort: str = "low"


def default_data_dir() -> Path:
    return Path.home() / ".opendive"


def user_config_path() -> Path:
    return Path.home() / ".config" / "opendive" / "config.toml"


def cwd_config_path() -> Path:
    return Path.cwd() / "opendive.toml"


def _read_toml(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as exc:
        raise ConfigError(f"{path}: {exc}") from exc
    return data


def _as_bool(value: Any) -> bool:
    if isinstance(value, bool):
        return value
    text = str(value).strip().lower()
    if text in _TRUE:
        return True
    if text in _FALSE:
        return False
    raise ValueError(f"not a boolean: {value!r}")


def load_config(overrides: dict[str, Any] | None = None) -> Config:
    """Merge the layers, validate, and return a `Config`."""
    values: dict[str, Any] = dict(_DEFAULTS)

    for key, value in _read_toml(user_config_path()).items():
        if key in SETTINGS:
            values[key] = value

    cwd_values = _read_toml(cwd_config_path())
    forbidden = [key for key in CWD_FORBIDDEN if key in cwd_values]
    if forbidden:
        raise ConfigError(f"{cwd_config_path()}: may not set {', '.join(forbidden)}")
    for key in SETTINGS:
        if key in cwd_values:
            values[key] = cwd_values[key]

    for key in SETTINGS:
        raw = os.environ.get(f"{ENV_PREFIX}{key.upper()}")
        if raw is not None:
            values[key] = raw

    if overrides:
        for key, value in overrides.items():
            if value is not None and key in SETTINGS:
                values[key] = value

    data_dir = Path(str(values["data_dir"])) if values.get("data_dir") else default_data_dir()
    ensure_dir(data_dir)
    runs = values.get("runs_dir")
    runs_dir = Path(str(runs)) if runs else data_dir / "runs"

    try:
        return Config(
            provider=str(values["provider"]),
            max_turns=int(values["max_turns"]),
            max_tokens=int(values["max_tokens"]),
            timeout_s=float(values["timeout_s"]),
            runs_dir=runs_dir,
            data_dir=data_dir,
            screen=_as_bool(values["screen"]),
            max_edge=int(values["max_edge"]),
            jpeg_quality=int(values["jpeg_quality"]),
            change_threshold=float(values["change_threshold"]),
            heartbeat_s=float(values["heartbeat_s"]),
            pointer=str(values["pointer"]),
            dexter_url=str(values["dexter_url"]),
            pointer_max_seconds=float(values["pointer_max_seconds"]),
            pointer_max_presses=int(values["pointer_max_presses"]),
            pointer_guard_box=str(values["pointer_guard_box"]),
            dexter_allow_cleartext=_as_bool(values["dexter_allow_cleartext"]),
            codex_bin=str(values["codex_bin"]),
            codex_effort=str(values["codex_effort"]),
        )
    except (TypeError, ValueError) as exc:
        raise ConfigError(f"bad config value: {exc}") from exc
