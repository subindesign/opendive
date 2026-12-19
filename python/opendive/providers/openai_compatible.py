"""Provider for any OpenAI-compatible chat-completions endpoint.

Covers OpenAI, OpenRouter and a local Ollama server in one adapter: httpx only,
streaming SSE, no vendor SDK.
"""

from __future__ import annotations

import base64
import json
from collections.abc import AsyncIterator
from typing import Any

import httpx

from .base import Delta, Message, ProviderError

# vendor → (base_url, env var holding the key; None means no key needed)
VENDORS: dict[str, tuple[str, str | None]] = {
    "openai": ("https://api.openai.com/v1", "OPENAI_API_KEY"),
    "openrouter": ("https://openrouter.ai/api/v1", "OPENROUTER_API_KEY"),
    "ollama": ("http://127.0.0.1:11434/v1", None),
    "ollama-cloud": ("https://ollama.com/v1", "OLLAMA_API_KEY"),
    "deepseek": ("https://api.deepseek.com/v1", "DEEPSEEK_API_KEY"),
    "vercel": ("https://ai-gateway.vercel.sh/v1", "AI_GATEWAY_API_KEY"),
    "lmstudio": ("http://127.0.0.1:1234/v1", None),
    "vllm": ("http://127.0.0.1:8000/v1", None),
}


#: Extra request fields a vendor needs. Thinking models on Ollama Cloud spend a
#: small max_tokens on reasoning and the stream ends with no content at all
#: (the planner sees an empty reply); asking for no reasoning leaves the budget
#: for the command lines.
VENDOR_EXTRA: dict[str, dict[str, Any]] = {
    "ollama-cloud": {"reasoning_effort": "none"},
}


def _scrub(text: str, secret: str | None) -> str:
    return text.replace(secret, "***") if secret else text


class OpenAICompatibleProvider:
    """Streams `/chat/completions` SSE and yields the text deltas."""

    def __init__(
        self,
        *,
        name: str,
        model: str,
        base_url: str,
        api_key: str | None,
        timeout_s: float = 60.0,
        transport: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        self.name = name
        self.model = model
        self.base_url = base_url.rstrip("/")
        self._api_key = api_key
        self.timeout_s = timeout_s
        self._transport = transport

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        headers = {"content-type": "application/json"}
        if self._api_key:
            headers["authorization"] = f"Bearer {self._api_key}"
        payload: dict[str, Any] = {
            "model": self.model,
            "messages": [_message_payload(m) for m in messages],
            "max_tokens": max_tokens,
            "stream": True,
        }
        payload.update(VENDOR_EXTRA.get(self.name.split(":", 1)[0], {}))
        url = f"{self.base_url}/chat/completions"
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
                sent = 0  # characters yielded so far: the next chunk's offset
                async for line in response.aiter_lines():
                    delta = _sse_delta(line)
                    if delta is None:
                        continue
                    if delta == "[DONE]":
                        break
                    if not delta:
                        continue
                    yield Delta(delta, sent)
                    sent += len(delta)
        except httpx.HTTPError as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None


def _message_payload(message: Message) -> dict[str, Any]:
    """Plain text, or text + `image_url` parts when images are attached."""
    if not message.images:
        return {"role": message.role, "content": message.content}
    parts: list[dict[str, Any]] = [{"type": "text", "text": message.content}]
    for image in message.images:
        encoded = base64.b64encode(image).decode("ascii")
        parts.append(
            {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{encoded}"}}
        )
    return {"role": message.role, "content": parts}


def _sse_delta(line: str) -> str | None:
    """One SSE line → the text delta it carries ("" when it carries none).

    Returns "[DONE]" for the end-of-stream marker, None for lines that are not
    `data:` lines at all.
    """
    if not line.startswith("data:"):
        return None
    data = line[5:].strip()
    if data == "[DONE]":
        return "[DONE]"
    try:
        chunk: dict[str, Any] = json.loads(data)
    except json.JSONDecodeError:
        return ""
    for choice in chunk.get("choices", []):
        delta = choice.get("delta", {})
        text = delta.get("content")
        if text:
            return str(text)
    return ""
