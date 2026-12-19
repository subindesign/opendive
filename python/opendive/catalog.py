"""Model lists for Settings -> Model: ask a vendor which models it serves.

httpx only (no vendor SDK); every call is a plain GET against the vendor's
own list endpoint. The app shells out to `opendive models --json --vendor
<vendor>` and fills its pickers from this, so a new cloud model shows up in
the app without touching the app.
"""

from __future__ import annotations

import json
import os
from collections.abc import Mapping
from typing import Any

import httpx

from .providers.chatgpt import _run as _codex_run
from .providers.chatgpt import find_codex
from .providers.openai_compatible import VENDORS

ANTHROPIC_MODELS_URL = "https://api.anthropic.com/v1/models"
ANTHROPIC_VERSION = "2023-06-01"
GEMINI_MODELS_URL = "https://generativelanguage.googleapis.com/v1beta/models"
OPENAI_MODELS_URL = "https://api.openai.com/v1/models"

# vendor -> (env var holding the key or None, label). Vendors that are not in
# openai_compatible.VENDORS and need their own list call.
NATIVE_VENDORS: dict[str, tuple[str | None, str]] = {
    "anthropic": ("ANTHROPIC_API_KEY", "Anthropic"),
    "gemini": ("GEMINI_API_KEY", "Gemini"),
    "gemini-computer-use": ("GEMINI_API_KEY", "Gemini computer use"),
    "gemini-live": ("GEMINI_API_KEY", "Gemini Live"),
    "openai-realtime": ("OPENAI_API_KEY", "OpenAI Realtime"),
    "qwen": ("DASHSCOPE_API_KEY", "Qwen (DashScope)"),
    "chatgpt": (None, "ChatGPT plan (Codex CLI)"),
    "fake": (None, "Scripted"),
}


class CatalogError(Exception):
    """The vendor's model list could not be read; the message says why."""


def _scrub(text: str, secret: str | None) -> str:
    return text.replace(secret, "***") if secret else text


def _key(env: Mapping[str, str], name: str | None) -> str | None:
    if name is None:
        return None
    value = env.get(name)
    return value if value else None


def key_state(key_env: str | None, env: Mapping[str, str]) -> str:
    """'none' (no key needed), 'set' or 'missing' for the Settings picker."""
    if key_env is None:
        return "none"
    return "set" if env.get(key_env) else "missing"


def vendor_table(env: Mapping[str, str] | None = None) -> list[dict[str, Any]]:
    """Every vendor the app can pick, with whether its key is present."""
    env = os.environ if env is None else env
    rows: list[dict[str, Any]] = []
    for vendor, (url, key_env) in VENDORS.items():
        rows.append(
            {
                "vendor": vendor,
                "url": url,
                "key": key_state(key_env, env),
                "key_env": key_env,
                "native": False,
                "label": vendor,
            }
        )
    for vendor, (key_env, label) in NATIVE_VENDORS.items():
        rows.append(
            {
                "vendor": vendor,
                "url": "",
                "key": key_state(key_env, env),
                "key_env": key_env,
                "native": True,
                "label": label,
            }
        )
    rows.sort(key=lambda row: str(row["vendor"]))
    return rows


def _get(
    vendor: str,
    url: str,
    headers: dict[str, str],
    transport: httpx.BaseTransport | None,
    timeout_s: float,
    params: dict[str, str] | None = None,
) -> Any:
    secret = (
        headers.get("authorization", "").removeprefix("Bearer ")
        or headers.get("x-api-key")
        or headers.get("x-goog-api-key")
        or None
    )
    try:
        with httpx.Client(timeout=timeout_s, transport=transport) as client:
            response = client.get(url, headers=headers, params=params)
    except httpx.HTTPError as exc:
        raise CatalogError(f"{vendor}: {_scrub(str(exc), secret)}") from exc
    if response.status_code >= 400:
        detail = " ".join(response.text.split())[:200]
        raise CatalogError(f"{vendor}: HTTP {response.status_code}: {_scrub(detail, secret)}")
    try:
        return response.json()
    except ValueError as exc:
        raise CatalogError(f"{vendor}: the list answer was not JSON") from exc


def _ids(rows: object) -> list[str]:
    if not isinstance(rows, list):
        return []
    out: list[str] = []
    for row in rows:
        if isinstance(row, dict):
            row_id = row.get("id")
            if isinstance(row_id, str) and row_id:
                out.append(row_id)
    return out


def list_models(
    vendor: str,
    *,
    env: Mapping[str, str] | None = None,
    transport: httpx.BaseTransport | None = None,
    timeout_s: float = 20.0,
) -> list[str]:
    """The model ids a vendor serves, sorted. Raises CatalogError."""
    env = os.environ if env is None else env

    if vendor in VENDORS:
        base, key_env = VENDORS[vendor]
        key = _key(env, key_env)
        if key_env is not None and key is None:
            raise CatalogError(f"{vendor}: {key_env} is not set — add the key first")
        headers = {"authorization": f"Bearer {key}"} if key else {}
        payload = _get(vendor, f"{base.rstrip('/')}/models", headers, transport, timeout_s)
        if not isinstance(payload, dict):
            return []
        return sorted(set(_ids(payload.get("data"))))

    if vendor == "anthropic":
        key = _key(env, "ANTHROPIC_API_KEY")
        if key is None:
            raise CatalogError("anthropic: ANTHROPIC_API_KEY is not set — add the key first")
        payload = _get(
            vendor,
            ANTHROPIC_MODELS_URL,
            {"x-api-key": key, "anthropic-version": ANTHROPIC_VERSION},
            transport,
            timeout_s,
        )
        return sorted(set(_ids(payload.get("data")) if isinstance(payload, dict) else []))

    if vendor in ("gemini", "gemini-live", "gemini-computer-use"):
        key = _key(env, "GEMINI_API_KEY")
        if key is None:
            raise CatalogError(f"{vendor}: GEMINI_API_KEY is not set — add the key first")
        payload = _get(
            vendor,
            GEMINI_MODELS_URL,
            {"x-goog-api-key": key},
            transport,
            timeout_s,
            params={"pageSize": "1000"},
        )
        rows = payload.get("models") if isinstance(payload, dict) else None
        pairs: list[tuple[str, list[str]]] = []
        if isinstance(rows, list):
            for row in rows:
                if not isinstance(row, dict):
                    continue
                name = row.get("name")
                if not isinstance(name, str) or not name:
                    continue
                if name.startswith("models/"):
                    name = name[len("models/") :]
                methods = row.get("supportedGenerationMethods")
                pairs.append((name, [str(m) for m in methods] if isinstance(methods, list) else []))
        names = [name for name, _ in pairs]
        if vendor == "gemini-live":
            names = [name for name, methods in pairs if "bidiGenerateContent" in methods]
        elif vendor == "gemini-computer-use":
            names = [name for name, _ in pairs if "computer-use" in name] or names
        return sorted(set(names))

    if vendor == "openai-realtime":
        key = _key(env, "OPENAI_API_KEY")
        if key is None:
            raise CatalogError("openai-realtime: OPENAI_API_KEY is not set — add the key first")
        payload = _get(
            vendor,
            OPENAI_MODELS_URL,
            {"authorization": f"Bearer {key}"},
            transport,
            timeout_s,
        )
        ids = _ids(payload.get("data") if isinstance(payload, dict) else [])
        return sorted({row_id for row_id in ids if "realtime" in row_id.lower()})

    if vendor == "fake":
        return ["script"]

    if vendor == "chatgpt":
        # The ChatGPT plan runs through the user's own Codex CLI. "default"
        # lets the CLI pick its own model (what its config says); the rest is
        # the catalog `codex debug models` prints.
        return _chatgpt_models()

    raise CatalogError(f"unknown vendor {vendor!r}")


def _chatgpt_models() -> list[str]:
    """`default` plus the model slugs the Codex CLI serves (`codex debug models`)."""
    codex = find_codex()
    if codex is None:
        return ["default"]
    result = _codex_run([codex, "debug", "models"], timeout=20)
    if result is None or result.returncode != 0:
        return ["default"]
    try:
        catalog = json.loads(result.stdout)
    except ValueError:
        return ["default"]
    rows = catalog.get("models") if isinstance(catalog, dict) else None
    slugs: list[str] = []
    for row in rows if isinstance(rows, list) else []:
        if not isinstance(row, dict):
            continue
        slug = row.get("slug")
        if isinstance(slug, str) and slug and row.get("visibility", "list") == "list":
            slugs.append(slug)
    return ["default", *slugs] if slugs else ["default"]
