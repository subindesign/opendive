"""OpenAI Responses API (streaming SSE) over httpx — no vendor SDK."""

from __future__ import annotations

import base64
import json
from collections.abc import AsyncIterator
from typing import Any

import httpx

from .base import Message, ProviderError

OPENAI_RESPONSES_URL = "https://api.openai.com/v1/responses"


def _scrub(text: str, secret: str | None) -> str:
    return text.replace(secret, "***") if secret else text


def _content(message: Message) -> list[dict[str, Any]]:
    parts: list[dict[str, Any]] = [{"type": "input_text", "text": message.content}]
    for image in message.images:
        parts.append(
            {
                "type": "input_image",
                "image_url": "data:image/jpeg;base64," + base64.b64encode(image).decode("ascii"),
            }
        )
    return parts


class OpenAIResponsesProvider:
    """Streams the Responses API and yields `response.output_text.delta` text."""

    def __init__(
        self,
        *,
        name: str,
        model: str,
        api_key: str,
        timeout_s: float = 60.0,
        transport: httpx.AsyncBaseTransport | None = None,
        url: str = OPENAI_RESPONSES_URL,
    ) -> None:
        self.name = name
        self.model = model
        self._api_key = api_key
        self.timeout_s = timeout_s
        self._transport = transport
        self.url = url

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        instructions = "\n".join(m.content for m in messages if m.role == "system")
        payload: dict[str, Any] = {
            "model": self.model,
            "input": [
                {"role": m.role, "content": _content(m)} for m in messages if m.role != "system"
            ],
            "max_output_tokens": max_tokens,
            "stream": True,
        }
        if instructions:
            payload["instructions"] = instructions
        headers = {"content-type": "application/json", "authorization": f"Bearer {self._api_key}"}
        try:
            async with (
                httpx.AsyncClient(timeout=self.timeout_s, transport=self._transport) as client,
                client.stream("POST", self.url, headers=headers, json=payload) as response,
            ):
                if response.status_code >= 400:
                    body = (await response.aread()).decode("utf-8", "replace")
                    raise ProviderError(
                        f"{self.name}: HTTP {response.status_code}: "
                        f"{_scrub(body[:300], self._api_key)}"
                    )
                async for line in response.aiter_lines():
                    delta = _sse_delta(line)
                    if delta:
                        yield delta
        except httpx.HTTPError as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None


def _sse_delta(line: str) -> str | None:
    if not line.startswith("data:"):
        return None
    try:
        event = json.loads(line[5:].strip())
    except json.JSONDecodeError:
        return None
    if event.get("type") == "response.output_text.delta":
        delta = event.get("delta")
        return delta if isinstance(delta, str) else None
    return None
