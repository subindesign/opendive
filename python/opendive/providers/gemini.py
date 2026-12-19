"""Google Gemini `streamGenerateContent` (SSE) over httpx — no vendor SDK."""

from __future__ import annotations

import base64
import json
from collections.abc import AsyncIterator
from typing import Any

import httpx

from .base import Message, ProviderError

GEMINI_URL = "https://generativelanguage.googleapis.com/v1beta/models"


def _scrub(text: str, secret: str | None) -> str:
    return text.replace(secret, "***") if secret else text


def _parts(message: Message) -> list[dict[str, Any]]:
    parts: list[dict[str, Any]] = [{"text": message.content}]
    for image in message.images:
        parts.append(
            {
                "inline_data": {
                    "mime_type": "image/jpeg",
                    "data": base64.b64encode(image).decode("ascii"),
                }
            }
        )
    return parts


class GeminiProvider:
    """Streams Gemini's `streamGenerateContent?alt=sse` and yields text deltas."""

    def __init__(
        self,
        *,
        name: str,
        model: str,
        api_key: str,
        timeout_s: float = 60.0,
        transport: httpx.AsyncBaseTransport | None = None,
        url: str = GEMINI_URL,
    ) -> None:
        self.name = name
        self.model = model
        self._api_key = api_key
        self.timeout_s = timeout_s
        self._transport = transport
        self.url = url.rstrip("/")

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        system = "\n".join(m.content for m in messages if m.role == "system")
        contents: list[dict[str, Any]] = [
            {"role": "model" if m.role == "assistant" else "user", "parts": _parts(m)}
            for m in messages
            if m.role != "system"
        ]
        payload: dict[str, Any] = {
            "contents": contents,
            "generationConfig": {"maxOutputTokens": max_tokens},
        }
        if system:
            payload["systemInstruction"] = {"parts": [{"text": system}]}
        url = f"{self.url}/{self.model}:streamGenerateContent?alt=sse"
        headers = {"content-type": "application/json", "x-goog-api-key": self._api_key}
        try:
            async with (
                httpx.AsyncClient(timeout=self.timeout_s, transport=self._transport) as client,
                client.stream("POST", url, headers=headers, json=payload) as response,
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
    for candidate in event.get("candidates") or []:
        for part in (candidate.get("content") or {}).get("parts") or []:
            text = part.get("text")
            if isinstance(text, str) and text:
                return text
    return None
