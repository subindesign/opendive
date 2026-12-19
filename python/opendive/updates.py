"""Built-in updates for the app: check with sizes, verified download with progress.

This module is the app-facing updater and is run as
`python -m opendive.updates check|download --json [--progress] --current X`.
It does not replace `opendive.update` (the `opendive update` CLI keeps its
existing JSON shape); it adds what the install flow needs:

- `check` answers `available | up_to_date | error` with the asset's name,
  size and SHA-256 (when the release publishes one).
- `download` streams the DMG into a directory, **requires** the published
  SHA-256 (from the release feed's digest or the `<dmg>.sha256` asset), caps
  the size, verifies the digest and only then keeps the file. Progress goes
  to stderr as `{"progress": done, "total": total}` JSON lines.
- Every request and redirect must be HTTPS to a GitHub host (the test harness
  may point at a loopback feed with OPENDIVE_UPDATE_FEED).

Nothing here runs on its own: the app calls it after "Check for Updates..."
or the opt-in daily check. The code signature of the downloaded app is
checked by the app (`UpdateInstall.swift`).
"""

from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import os
import re
import sys
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

import httpx

from .update import MAX_ASSET_BYTES, UpdateError, is_newer

RELEASES_URL = "https://api.github.com/repos/subindesign/opendive/releases/latest"
RELEASES_PAGE = "https://github.com/subindesign/opendive/releases"
GITHUB_HOSTS = frozenset(
    {
        "api.github.com",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    }
)
FEED_ENV = "OPENDIVE_UPDATE_FEED"
SAFE_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
TAG = re.compile(r"v[0-9][0-9A-Za-z.+-]*")
SHA256_HEX = re.compile(r"[0-9a-f]{64}")
NOTES_CHARS = 400
MAX_REDIRECTS = 5


class FeedError(UpdateError):
    """A refused feed or download, in plain words for the user."""


@dataclass(frozen=True)
class Feed:
    """Where the release list lives and which hosts may answer."""

    releases_url: str = RELEASES_URL
    releases_page: str = RELEASES_PAGE
    allowed: frozenset[str] = GITHUB_HOSTS
    scheme: str = "https"

    def check_url(self, url: str) -> None:
        parts = urlsplit(url)
        host = (parts.hostname or "").lower()
        netloc = host if parts.port is None else f"{host}:{parts.port}"
        if (
            parts.scheme != self.scheme
            or netloc not in self.allowed
            or parts.username
            or parts.password
        ):
            raise FeedError(
                f"Refused {parts.scheme or '?'}://{netloc or '?'}: updates come only from "
                "GitHub over HTTPS."
            )


def default_feed(environ: dict[str, str] | None = None) -> Feed:
    """The real GitHub feed, or a loopback feed from OPENDIVE_UPDATE_FEED (tests/e2e)."""
    env = os.environ if environ is None else environ
    base = env.get(FEED_ENV, "").strip().rstrip("/")
    if not base:
        return Feed()
    parts = urlsplit(base)
    host = (parts.hostname or "").lower()
    try:
        loopback = host == "localhost" or ipaddress.ip_address(host).is_loopback
    except ValueError:
        loopback = False
    if parts.scheme != "http" or not loopback or parts.port is None:
        raise FeedError(f"{FEED_ENV} must be http://127.0.0.1:PORT, got {base!r}")
    netloc = f"{host}:{parts.port}"
    return Feed(
        releases_url=f"{base}/api/releases/latest",
        releases_page=f"{base}/releases",
        allowed=frozenset({netloc}),
        scheme="http",
    )


@dataclass(frozen=True)
class Asset:
    name: str
    size: int
    url: str
    sha256: str | None


@dataclass(frozen=True)
class Release:
    version: str
    tag: str
    notes: str
    notes_url: str | None
    asset: Asset | None
    checksum_url: str | None


def _digest(value: object) -> str | None:
    """GitHub's `digest` field (`sha256:<hex>`) -> the 64-char lower-case hex, or None."""
    if not isinstance(value, str):
        return None
    prefix, _, rest = value.partition(":")
    token = rest.lower() if prefix.lower() == "sha256" else ""
    return token if SHA256_HEX.fullmatch(token) else None


def latest_release(
    feed: Feed | None = None,
    transport: httpx.BaseTransport | None = None,
    *,
    timeout_s: float = 10.0,
) -> Release:
    """The newest published release with its DMG asset (raises UpdateError)."""
    feed = feed or default_feed()
    headers = {"accept": "application/vnd.github+json", "user-agent": "OpenDive-update-check"}
    try:
        with httpx.Client(timeout=timeout_s, transport=transport) as client:
            response = client.get(feed.releases_url, headers=headers)
    except httpx.HTTPError as exc:
        raise UpdateError(f"could not reach the release feed: {exc}") from None
    if response.status_code == 404:
        raise UpdateError("no release published yet")
    if response.status_code >= 400:
        raise UpdateError(f"release feed answered HTTP {response.status_code}")
    try:
        payload = response.json()
    except ValueError:
        raise UpdateError("release feed answered unreadable JSON") from None
    if not isinstance(payload, dict):
        raise UpdateError("release feed answered an unexpected shape")
    version = str(payload.get("tag_name", "")).lstrip("vV")
    tag = f"v{version}"
    notes_url = payload.get("html_url")
    assets = payload.get("assets")
    if not isinstance(assets, list):
        assets = []
    dmg: dict[str, object] | None = None
    checksum_asset: dict[str, object] | None = None
    for entry in assets:
        if not isinstance(entry, dict):
            continue
        name = str(entry.get("name", ""))
        if name.endswith(".dmg") and dmg is None:
            dmg = entry
        elif name.endswith(".sha256") and checksum_asset is None:
            checksum_asset = entry
    asset: Asset | None = None
    checksum_url: str | None = None
    if dmg is not None:
        name = str(dmg.get("name", ""))
        url = str(dmg.get("browser_download_url", ""))
        size = dmg.get("size")
        numeric_size = int(size) if isinstance(size, int) else 0
        sha = _digest(dmg.get("digest"))
        if sha is None and checksum_asset is not None:
            sha = _digest(checksum_asset.get("digest"))
        if url:
            # The conventional sibling asset the release workflow uploads.
            checksum_url = url + ".sha256"
        asset = Asset(name=name, size=numeric_size, url=url, sha256=sha)
    return Release(
        version=version,
        tag=tag,
        notes=str(payload.get("body", ""))[:NOTES_CHARS],
        notes_url=str(notes_url) if isinstance(notes_url, str) and notes_url else None,
        asset=asset,
        checksum_url=checksum_url,
    )


def _payload(
    *,
    status: str,
    current: str,
    release: Release | None = None,
    feed: Feed | None = None,
    error: str | None = None,
    path: str | None = None,
) -> dict[str, object]:
    """The one JSON object `check`/`download` print. Every key is always present."""
    page = (feed or Feed()).releases_page
    asset = release.asset if release is not None else None
    return {
        "status": status,
        "current": current,
        "version": release.version if release is not None else None,
        "tag": release.tag if release is not None else None,
        "notes": release.notes if release is not None else None,
        "notes_url": release.notes_url if release is not None else None,
        "releases_url": page,
        "asset": (
            {
                "name": asset.name,
                "size": asset.size,
                "sha256": asset.sha256,
                "team_id": None,
            }
            if asset is not None
            else None
        ),
        "path": path,
        "error": error,
    }


def check(
    current: str,
    *,
    feed: Feed | None = None,
    transport: httpx.BaseTransport | None = None,
    timeout_s: float = 10.0,
) -> dict[str, object]:
    """Ask the feed whether a newer, well-formed release with a DMG exists."""
    try:
        feed = feed or default_feed()
        release = latest_release(feed, transport, timeout_s=timeout_s)
    except UpdateError as exc:
        return _payload(status="error", current=current, error=str(exc))
    parts = release.version.split(".")
    if len(parts) != 3 or not all(part.isdigit() for part in parts):
        return _payload(
            status="error", current=current, error="the release has a malformed version", feed=feed
        )
    if not TAG.fullmatch(release.tag):
        return _payload(
            status="error", current=current, error="the release tag is malformed", feed=feed
        )
    if not is_newer(release.version, current):
        return _payload(status="up_to_date", current=current, release=release, feed=feed)
    if release.asset is None or not release.asset.url:
        return _payload(
            status="error",
            current=current,
            release=release,
            feed=feed,
            error="the latest release has no DMG asset",
        )
    if release.asset.size <= 0:
        return _payload(
            status="error",
            current=current,
            release=release,
            feed=feed,
            error="the release's DMG has no size",
        )
    if not SAFE_NAME.fullmatch(release.asset.name):
        return _payload(
            status="error",
            current=current,
            release=release,
            feed=feed,
            error="the release's DMG has an unexpected file name",
        )
    try:
        feed.check_url(release.asset.url)
    except FeedError as exc:
        return _payload(status="error", current=current, release=release, feed=feed, error=str(exc))
    return _payload(status="available", current=current, release=release, feed=feed)


def published_sha256(
    release: Release,
    *,
    feed: Feed | None = None,
    transport: httpx.BaseTransport | None = None,
    timeout_s: float = 10.0,
) -> str | None:
    """The SHA-256 the release publishes: the feed's digest, else `<dmg>.sha256`."""
    if release.asset is None:
        return None
    if release.asset.sha256 is not None:
        return release.asset.sha256
    url = release.checksum_url or (release.asset.url + ".sha256")
    try:
        (feed or Feed()).check_url(url)
    except FeedError:
        return None
    try:
        with httpx.Client(timeout=timeout_s, transport=transport) as client:
            response = client.get(url)
    except httpx.HTTPError:
        return None
    if response.status_code != 200:
        return None
    parts = response.text.split()
    token = parts[0].lower() if parts else ""
    return token if SHA256_HEX.fullmatch(token) else None


def fetch_checksum(
    asset_url: str,
    *,
    feed: Feed | None = None,
    transport: httpx.BaseTransport | None = None,
    timeout_s: float = 10.0,
) -> str | None:
    """The sha256 hex from `<asset_url>.sha256`, or None when the release lacks it."""
    url = asset_url + ".sha256"
    try:
        (feed or Feed()).check_url(url)
    except FeedError:
        return None
    try:
        with httpx.Client(timeout=timeout_s, transport=transport) as client:
            response = client.get(url)
    except httpx.HTTPError:
        return None
    if response.status_code != 200:
        return None
    parts = response.text.split()
    token = parts[0].lower() if parts else ""
    return token if SHA256_HEX.fullmatch(token) else None


def download(
    current: str,
    to_dir: str | Path,
    *,
    feed: Feed | None = None,
    transport: httpx.BaseTransport | None = None,
    timeout_s: float = 120.0,
    progress: Callable[[int, int], None] | None = None,
    max_bytes: int = MAX_ASSET_BYTES,
) -> dict[str, object]:
    """Check, download the DMG into `to_dir`, require and verify its SHA-256.

    The file is kept only when the digest matches; a mismatch unlinks it.
    Progress is reported through `progress(done, total)` as bytes arrive.
    """
    feed = feed or default_feed()
    checked = check(current, feed=feed, transport=transport)
    if checked.get("status") != "available":
        return checked
    try:
        release = latest_release(feed, transport)
    except UpdateError as exc:  # pragma: no cover - check() just succeeded
        return _payload(status="error", current=current, feed=feed, error=str(exc))
    asset = release.asset
    if asset is None:
        return _payload(
            status="error",
            current=current,
            release=release,
            feed=feed,
            error="the release has no DMG",
        )
    expected = published_sha256(release, feed=feed, transport=transport)
    if expected is None:
        return _payload(
            status="error",
            current=current,
            release=release,
            feed=feed,
            error="the release publishes no SHA-256 checksum, so the download was refused",
        )
    dest_dir = Path(to_dir)
    dest_dir.mkdir(parents=True, exist_ok=True)
    dest = dest_dir / asset.name
    digest = hashlib.sha256()
    size = 0
    total = asset.size
    try:
        with (
            httpx.Client(
                timeout=timeout_s,
                transport=transport,
                follow_redirects=True,
                max_redirects=MAX_REDIRECTS,
            ) as client,
            client.stream("GET", asset.url) as response,
        ):
            if response.status_code >= 400:
                raise FeedError(f"download failed: HTTP {response.status_code}")
            feed.check_url(str(response.url))
            with dest.open("wb") as fh:
                for chunk in response.iter_bytes():
                    if not chunk:
                        continue
                    fh.write(chunk)
                    digest.update(chunk)
                    size += len(chunk)
                    if size > max_bytes:
                        raise FeedError("download aborted: asset is larger than allowed")
                    if progress is not None:
                        progress(size, total)
    except (httpx.HTTPError, OSError) as exc:
        dest.unlink(missing_ok=True)
        return _payload(
            status="error",
            current=current,
            release=release,
            feed=feed,
            error=f"download failed: {exc}",
        )
    except UpdateError as exc:
        dest.unlink(missing_ok=True)
        return _payload(status="error", current=current, release=release, feed=feed, error=str(exc))
    got = digest.hexdigest()
    if expected != got:
        dest.unlink(missing_ok=True)
        return _payload(
            status="error",
            current=current,
            release=release,
            feed=feed,
            error=f"sha256 mismatch: expected {expected}, got {got}",
        )
    return _payload(
        status="downloaded", current=current, release=release, feed=feed, path=str(dest)
    )


def _stderr_progress(done: int, total: int) -> None:
    print(json.dumps({"progress": done, "total": total}), file=sys.stderr, flush=True)


def main(argv: list[str] | None = None) -> int:
    """`python -m opendive.updates check|download --json --current X`."""
    parser = argparse.ArgumentParser(prog="opendive.updates", description="OpenDive app updater")
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("check", "download"):
        p = sub.add_parser(name)
        p.add_argument("--json", action="store_true", help="print one JSON object")
        p.add_argument("--current", default="0.0.0", help="the running app's version")
        if name == "download":
            p.add_argument("--to", required=True, metavar="DIR", help="directory for the DMG")
            p.add_argument("--progress", action="store_true", help="progress JSON lines on stderr")
    args = parser.parse_args(argv)
    try:
        feed: Feed | None = default_feed()
    except UpdateError as exc:
        print(json.dumps({"status": "error", "current": args.current, "error": str(exc)}))
        return 2
    if args.command == "check":
        payload = check(str(args.current), feed=feed)
    else:
        report = _stderr_progress if bool(args.progress) else None
        payload = download(str(args.current), str(args.to), feed=feed, progress=report)
    print(json.dumps(payload))
    return 0 if payload.get("status") in ("available", "up_to_date", "downloaded") else 2


if __name__ == "__main__":
    raise SystemExit(main())
