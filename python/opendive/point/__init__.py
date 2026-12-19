"""Pointer lanes: a fast model that does the mouse work for one instruction.

The planner (any provider) writes ``point "Click the Search button"``. The
brain hands the instruction to the configured pointer, which watches the
target app's frames and returns ordinary command lines (move, click, double,
drag, scroll). Each line goes through the safety gate and the client like any
other.

    pointer = ""                          off (default)
    pointer = "dexter"                    dexter-server at OPENDIVE_DEXTER_URL
    pointer = "dexter:ws://host:8765/ws"  dexter-server at that URL

"""

from __future__ import annotations

import os
from collections.abc import Awaitable, Callable
from typing import Any, Protocol, cast

from ..config import Config
from .dexter import (
    DexterPointer,
    FixedFrames,
    FrameSource,
    PointerError,
    PointResult,
    check_url,
    cleartext_remote,
)

__all__ = [
    "DexterPointer",
    "FixedFrames",
    "FrameSource",
    "PointResult",
    "Pointer",
    "PointerError",
    "cleartext_remote",
    "get_pointer",
    "guard_for",
    "pointer_source",
    "pointer_url",
]

DEXTER_KEY_ENV = "OPENDIVE_DEXTER_KEY"


class Pointer(Protocol):
    name: str

    async def point(
        self,
        instruction: str,
        *,
        frames: FrameSource,
        dispatch: Callable[[str], Awaitable[bool]],
        should_stop: Callable[[], bool] = ...,
        stop_after_press: bool = ...,
    ) -> PointResult: ...


def _split_spec(spec: str) -> tuple[str, str]:
    vendor, _, rest = spec.partition(":")
    return vendor.strip().lower(), rest.strip()


def pointer_url(spec: str, cfg: Config) -> str:
    vendor, rest = _split_spec(spec)
    if vendor != "dexter":
        # Never echo the spec: it may hold a URL with a key in it.
        raise PointerError("unknown pointer (use dexter or dexter:ws://host:port/ws)")
    url = rest or cfg.dexter_url
    if not url:
        raise PointerError(
            "pointer dexter needs OPENDIVE_DEXTER_URL (for example ws://127.0.0.1:8770/ws)"
        )
    check_url(url)
    if cleartext_remote(url) and not cfg.dexter_allow_cleartext:
        raise PointerError(
            f"{url} would send app frames to another host unencrypted. Use wss:// or an SSH "
            "tunnel to a 127.0.0.1 port, or set OPENDIVE_DEXTER_ALLOW_CLEARTEXT=1 on a network "
            "you trust"
        )
    return url


def guard_for(cfg: Config) -> Callable[[bytes], None] | None:
    """privacy.check against cfg.pointer_guard_box, or None when unset."""
    if not cfg.pointer_guard_box:
        return None
    try:
        x0, y0, x1, y1 = (int(v) for v in cfg.pointer_guard_box.split(","))
    except ValueError as exc:
        raise PointerError("pointer_guard_box must be x0,y0,x1,y1") from exc
    from ..privacy import check

    return lambda jpeg: check(jpeg, (x0, y0, x1, y1))


def get_pointer(spec: str, cfg: Config) -> Pointer | None:
    if not spec or spec.strip().lower() in ("off", "none"):
        return None
    from .. import __version__

    return DexterPointer(
        pointer_url(spec, cfg),
        key=os.environ.get(DEXTER_KEY_ENV) or None,
        max_seconds=cfg.pointer_max_seconds,
        max_presses=cfg.pointer_max_presses,
        guard=guard_for(cfg),
        package_version=f"opendive-{__version__}",
    )


def pointer_source(capturer: Any) -> FrameSource | None:
    """The streaming capturer itself when it is a frame source (ContinuousCapturer),
    else None: capture is per turn and the lane sees the turn's screenshot."""
    newest = getattr(capturer, "newest", None)
    if callable(newest):
        return cast(FrameSource, capturer)
    return None
