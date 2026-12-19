"""Anthropic Messages API (streaming SSE) over httpx — no vendor SDK."""

from __future__ import annotations

import base64
import json
from collections.abc import AsyncIterator
from typing import Any

import httpx

from .base import Message, ProviderError

ANTHROPIC_URL = "https://api.anthropic.com/v1/messages"
ANTHROPIC_VERSION = "2023-06-01"


def _scrub(text: str, secret: str | None) -> str:
    return text.replace(secret, "***") if secret else text


def _content(message: Message) -> str | list[dict[str, Any]]:
    if not message.images:
        return message.content
    parts: list[dict[str, Any]] = [{"type": "text", "text": message.content}]
    for image in message.images:
        parts.append(
            {
                "type": "image",
                "source": {
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": base64.b64encode(image).decode("ascii"),
                },
            }
        )
    return parts


class AnthropicProvider:
    """Streams the Anthropic Messages API and yields text deltas."""

    def __init__(
        self,
        *,
        name: str,
        model: str,
        api_key: str,
        timeout_s: float = 60.0,
        transport: httpx.AsyncBaseTransport | None = None,
        url: str = ANTHROPIC_URL,
    ) -> None:
        self.name = name
        self.model = model
        self._api_key = api_key
        self.timeout_s = timeout_s
        self._transport = transport
        self.url = url

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        system = "\n".join(m.content for m in messages if m.role == "system")
        payload: dict[str, Any] = {
            "model": self.model,
            "max_tokens": max_tokens,
            "messages": [
                {"role": m.role, "content": _content(m)} for m in messages if m.role != "system"
            ],
            "stream": True,
        }
        if system:
            payload["system"] = system
        headers = {
            "content-type": "application/json",
            "x-api-key": self._api_key,
            "anthropic-version": ANTHROPIC_VERSION,
        }
        try:
            async with (
                httpx.AsyncClient(timeout=self.timeout_s, transport=self._transport) as client,
                client.stream("POST", self.url, headers=headers, json=payload) as response,
            ):
                if response.status_code >= 400:
                    body = (await response.aread()).decode("utf-8", "replace")
                    raise ProviderError(
                        f"{self.name}: HTTP {response.status_code}: {_scrub(body[:300], self._api_key)}"
                    )
                async for line in response.aiter_lines():
                    delta = _sse_text(line)
                    if delta:
                        yield delta
        except httpx.HTTPError as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None


def _sse_text(line: str) -> str | None:
    if not line.startswith("data:"):
        return None
    try:
        event = json.loads(line[5:].strip())
    except json.JSONDecodeError:
        return None
    if event.get("type") == "content_block_delta":
        delta = event.get("delta") or {}
        if delta.get("type") == "text_delta":
            text = delta.get("text")
            return text if isinstance(text, str) else None
    return None
