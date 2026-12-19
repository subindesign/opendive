"""A tiny protocol v1 client for the CLI: `opendive sessions` (session.list).

URL normalisation (`ws://host:port` → the session path; `?token=`), the TLS
context for `wss://` (system trust, plus `--ca-cert` for a private CA) and one
`session.list` request with its `sessions` reply.
"""

from __future__ import annotations

import asyncio
import json
import ssl
from typing import Any
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

from websockets.asyncio.client import connect

from . import SESSION_PATH


def session_url(url: str, *, token: str | None = None) -> str:
    """The full WebSocket URL: the session path is added when missing and
    `?token=` when a token was given and the URL has none. ws:// or wss://."""
    parts = urlsplit(url.strip())
    if parts.scheme not in ("ws", "wss"):
        raise ValueError(f"{url!r} must start with ws:// or wss://")
    if not parts.netloc:
        raise ValueError(f"{url!r} has no host")
    path = parts.path if parts.path not in ("", "/") else SESSION_PATH
    pairs = parse_qsl(parts.query, keep_blank_values=True)
    if token is not None and not any(key == "token" for key, _value in pairs):
        pairs.append(("token", token))
    return urlunsplit((parts.scheme, parts.netloc, path, urlencode(pairs), ""))


async def list_sessions(
    url: str,
    *,
    token: str | None = None,
    ca_cert: str | None = None,
    timeout: float = 5.0,
) -> list[dict[str, Any]]:
    """Send `session.list` and return the `sessions` rows (the brain's list)."""
    target = session_url(url, token=token)
    tls = (
        ssl.create_default_context(cafile=ca_cert)
        if ca_cert and target.startswith("wss://")
        else None
    )
    async with connect(target, ssl=tls, open_timeout=timeout) as ws:
        # `session.list` needs an attached session: attach a short-lived
        # listing session, list, and drop the listing session's own row.
        await ws.send(
            json.dumps(
                {
                    "v": 1,
                    "type": "session.create",
                    "data": {"app": "opendive sessions", "mode": "dry-run"},
                }
            )
        )
        created: Any = json.loads(await asyncio.wait_for(ws.recv(), timeout=timeout))
        if created.get("type") != "session.created":
            data = created.get("data") or {}
            raise RuntimeError(f"{data.get('code', 'error')}: {data.get('message', '')}")
        own_id = (created.get("data") or {}).get("session")
        await ws.send(json.dumps({"v": 1, "type": "session.list", "data": {}}))
        reply: Any = json.loads(await asyncio.wait_for(ws.recv(), timeout=timeout))
    if reply.get("type") == "error":
        data = reply.get("data") or {}
        raise RuntimeError(f"{data.get('code', 'error')}: {data.get('message', '')}")
    if reply.get("type") != "sessions":
        raise RuntimeError(f"unexpected reply {reply.get('type')!r}")
    rows: list[dict[str, Any]] = [
        row
        for row in list((reply.get("data") or {}).get("sessions") or [])
        if row.get("id") != own_id
    ]
    return rows
