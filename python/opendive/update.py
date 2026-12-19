"""Update check against the GitHub release feed (no auto-install)."""

from __future__ import annotations

import hashlib
from dataclasses import dataclass
from pathlib import Path

import httpx

RELEASES_URL = "https://api.github.com/repos/subindesign/opendive/releases/latest"


class UpdateError(Exception):
    """The release feed could not be read."""


@dataclass(frozen=True)
class Release:
    version: str
    url: str
    notes: str
    asset_url: str | None
    asset_name: str | None


def parse_version(text: str) -> tuple[int, ...]:
    """`v0.2.1` -> (0, 2, 1); non-numeric parts count as 0."""
    parts: list[int] = []
    for piece in text.strip().lstrip("vV").split("."):
        digits = ""
        for ch in piece:
            if ch.isdigit():
                digits += ch
            else:
                break
        parts.append(int(digits) if digits else 0)
    return tuple(parts)


def is_newer(latest: str, current: str) -> bool:
    return parse_version(latest) > parse_version(current)


def latest_release(
    transport: httpx.BaseTransport | None = None,
    *,
    timeout_s: float = 10.0,
    url: str = RELEASES_URL,
) -> Release:
    """The latest published release (raises UpdateError when there is none)."""
    headers = {"accept": "application/vnd.github+json"}
    try:
        with httpx.Client(timeout=timeout_s, transport=transport) as client:
            response = client.get(url, headers=headers)
    except httpx.HTTPError as exc:
        raise UpdateError(f"could not reach the release feed: {exc}") from None
    if response.status_code == 404:
        raise UpdateError("no release published yet")
    if response.status_code >= 400:
        raise UpdateError(f"release feed answered HTTP {response.status_code}")
    payload = response.json()
    assets = payload.get("assets") or []
    dmg = next((a for a in assets if str(a.get("name", "")).endswith(".dmg")), None)
    return Release(
        version=str(payload.get("tag_name", "")).lstrip("vV"),
        url=str(payload.get("html_url", "")),
        notes=str(payload.get("body", ""))[:400],
        asset_url=str(dmg.get("browser_download_url")) if dmg else None,
        asset_name=str(dmg.get("name")) if dmg else None,
    )


def check_update(
    current: str,
    transport: httpx.BaseTransport | None = None,
    *,
    timeout_s: float = 10.0,
    url: str = RELEASES_URL,
) -> dict[str, object]:
    """The release-feed check as one JSON-friendly dict (`opendive update --json`).

    Every key is always present; `error` is None on a successful check, else the
    feed's failure message and `update_available` is False (fail closed — a
    broken feed must never look like an update or a silent success).
    """
    try:
        release = latest_release(transport, timeout_s=timeout_s, url=url)
    except UpdateError as exc:
        return {
            "current": current,
            "latest": None,
            "update_available": False,
            "url": None,
            "notes": None,
            "asset_url": None,
            "asset_name": None,
            "error": str(exc),
        }
    return {
        "current": current,
        "latest": release.version,
        "update_available": is_newer(release.version, current),
        "url": release.url,
        "notes": release.notes,
        "asset_url": release.asset_url,
        "asset_name": release.asset_name,
        "error": None,
    }


def sha256_of(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


MAX_ASSET_BYTES = 400 * 1024 * 1024  # a sanity cap on a DMG download


def fetch_checksum(
    asset_url: str,
    transport: httpx.BaseTransport | None = None,
    *,
    timeout_s: float = 10.0,
) -> str | None:
    """The sha256 hex from `<asset_url>.sha256`, or None when the release lacks it."""
    try:
        with httpx.Client(timeout=timeout_s, transport=transport) as client:
            response = client.get(asset_url + ".sha256")
    except httpx.HTTPError:
        return None
    if response.status_code != 200:
        return None
    parts = response.text.split()
    token = parts[0].lower() if parts else ""
    if len(token) == 64 and all(ch in "0123456789abcdef" for ch in token):
        return token
    return None


def download_asset(
    asset_url: str,
    dest: Path,
    *,
    transport: httpx.BaseTransport | None = None,
    timeout_s: float = 120.0,
) -> str:
    """Stream the asset to `dest`, verify the published sha256; returns the digest."""
    expected = fetch_checksum(asset_url, transport)
    digest = hashlib.sha256()
    size = 0
    try:
        with (
            httpx.Client(timeout=timeout_s, transport=transport, follow_redirects=True) as client,
            client.stream("GET", asset_url) as response,
        ):
            if response.status_code >= 400:
                raise UpdateError(f"download failed: HTTP {response.status_code}")
            with dest.open("wb") as fh:
                for chunk in response.iter_bytes():
                    fh.write(chunk)
                    digest.update(chunk)
                    size += len(chunk)
                    if size > MAX_ASSET_BYTES:
                        raise UpdateError("download aborted: asset is larger than 400 MB")
    except httpx.HTTPError as exc:
        raise UpdateError(f"download failed: {exc}") from None
    got = digest.hexdigest()
    if expected is not None and expected != got:
        dest.unlink(missing_ok=True)
        raise UpdateError(f"sha256 mismatch: expected {expected}, got {got}")
    return got
