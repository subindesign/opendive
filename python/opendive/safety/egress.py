"""Egress policy: where the brain may send what."""

from __future__ import annotations

from urllib.parse import urlsplit

LOOPBACK_HOSTS = frozenset({"127.0.0.1", "::1", "localhost"})


def is_loopback(url: str) -> bool:
    host = (urlsplit(url).hostname or "").lower()
    return host in LOOPBACK_HOSTS


def check_stt_url(url: str, *, local_only: bool) -> str | None:
    """None when the STT URL is allowed, else the refusal message."""
    if local_only and not is_loopback(url):
        return f"refused: --stt url {url} is not loopback (voice stays on this Mac)"
    return None
