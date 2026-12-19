"""M2: providers — the scripted fake, the registry, the OpenAI-compatible adapter."""

from __future__ import annotations

import json

import httpx
import pytest
from opendive.providers import ProviderError, get_provider, split_spec
from opendive.providers.base import Message
from opendive.providers.fake import CHUNK, FakeProvider
from opendive.providers.openai_compatible import VENDORS, OpenAICompatibleProvider


async def collect(provider: FakeProvider | OpenAICompatibleProvider) -> list[str]:
    return [chunk async for chunk in provider.stream([Message("user", "hi")])]


def test_split_spec() -> None:
    assert split_spec("fake:script") == ("fake", "script")
    assert split_spec("openrouter:google/gemini-3.1-flash-lite") == (
        "openrouter",
        "google/gemini-3.1-flash-lite",
    )
    # a model id that itself contains a colon stays whole
    assert split_spec("ollama-cloud:deepseek-v4.1-flash:1214") == (
        "ollama-cloud",
        "deepseek-v4.1-flash:1214",
    )


def test_ollama_cloud_wants_its_key(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("OLLAMA_API_KEY", raising=False)
    with pytest.raises(ProviderError):
        get_provider("ollama-cloud:deepseek-v4.1-flash:1214")


def test_get_provider_fake() -> None:
    assert get_provider("fake:script").name == "fake:script"


def test_get_provider_unknown_vendor() -> None:
    with pytest.raises(ValueError):
        get_provider("nope:model")


def test_get_provider_needs_its_key(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("OPENROUTER_API_KEY", raising=False)
    with pytest.raises(ProviderError):
        get_provider("openrouter:some/model")


@pytest.mark.asyncio
async def test_fake_streams_in_chunks_one_reply_at_a_time() -> None:
    provider = FakeProvider("fake:x", ["one line\n", "second\n"])
    first = await collect(provider)
    assert "".join(first) == "one line\n"
    assert all(len(chunk) <= CHUNK for chunk in first)
    assert "".join(await collect(provider)) == "second\n"
    assert await collect(provider) == []


@pytest.mark.asyncio
async def test_openai_compatible_streams_sse_deltas() -> None:
    sse = (
        'data: {"choices":[{"delta":{"content":"hel"}}]}\n\n'
        'data: {"choices":[{"delta":{"content":"lo"}}]}\n\n'
        "data: [DONE]\n\n"
    )
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(200, headers={"content-type": "text/event-stream"}, content=sse)

    provider = OpenAICompatibleProvider(
        name="openai:test-model",
        model="test-model",
        base_url="https://example.invalid/v1",
        api_key="sk-secret",
        transport=httpx.MockTransport(handler),
    )
    chunks: list[str] = [
        chunk async for chunk in provider.stream([Message("user", "hi")], max_tokens=50)
    ]
    assert "".join(chunks) == "hello"

    request = seen[0]
    assert request.headers["authorization"] == "Bearer sk-secret"
    body = json.loads(request.content)
    assert body["model"] == "test-model"
    assert body["stream"] is True
    assert body["max_tokens"] == 50
    assert body["messages"] == [{"role": "user", "content": "hi"}]


@pytest.mark.asyncio
async def test_openai_compatible_error_scrubs_the_key() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        del request
        return httpx.Response(401, text="bad key sk-secret")

    provider = OpenAICompatibleProvider(
        name="openai:m",
        model="m",
        base_url="https://example.invalid/v1",
        api_key="sk-secret",
        transport=httpx.MockTransport(handler),
    )
    with pytest.raises(ProviderError) as info:
        async for _ in provider.stream([Message("user", "hi")]):
            pass
    message = str(info.value)
    assert "sk-secret" not in message
    assert "HTTP 401" in message


@pytest.mark.asyncio
async def test_image_messages_become_image_parts() -> None:
    sse = 'data: {"choices":[{"delta":{"content":"ok"}}]}\n\ndata: [DONE]\n\n'
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(200, headers={"content-type": "text/event-stream"}, content=sse)

    provider = OpenAICompatibleProvider(
        name="openai:vision",
        model="vision",
        base_url="https://example.invalid/v1",
        api_key=None,
        transport=httpx.MockTransport(handler),
    )
    chunks = [
        chunk
        async for chunk in provider.stream(
            [Message("user", "what is on screen?", images=(b"\xff\xd8jpeg",))]
        )
    ]
    assert "".join(chunks) == "ok"
    body = json.loads(seen[0].content)
    parts = body["messages"][0]["content"]
    assert parts[0] == {"type": "text", "text": "what is on screen?"}
    assert parts[1]["type"] == "image_url"
    assert parts[1]["image_url"]["url"].startswith("data:image/jpeg;base64,")


@pytest.mark.asyncio
async def test_anthropic_streams_text_deltas() -> None:
    from opendive.providers.anthropic import AnthropicProvider

    sse = (
        'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"hel"}}\n\n'
        'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"lo"}}\n\n'
        'data: {"type":"message_stop"}\n\n'
    )
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(200, headers={"content-type": "text/event-stream"}, content=sse)

    provider = AnthropicProvider(
        name="anthropic:claude-test",
        model="claude-test",
        api_key="sk-ant",
        transport=httpx.MockTransport(handler),
    )
    chunks = [
        c async for c in provider.stream([Message("system", "be brief"), Message("user", "hi")])
    ]
    assert "".join(chunks) == "hello"
    assert seen[0].headers["x-api-key"] == "sk-ant"
    body = json.loads(seen[0].content)
    assert body["system"] == "be brief"
    assert body["stream"] is True


@pytest.mark.asyncio
async def test_gemini_streams_text_deltas() -> None:
    from opendive.providers.gemini import GeminiProvider

    sse = (
        'data: {"candidates":[{"content":{"parts":[{"text":"hel"}]}}]}\n\n'
        'data: {"candidates":[{"content":{"parts":[{"text":"lo"}]}}]}\n\n'
    )
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(200, headers={"content-type": "text/event-stream"}, content=sse)

    provider = GeminiProvider(
        name="gemini:gemini-test",
        model="gemini-test",
        api_key="g-key",
        transport=httpx.MockTransport(handler),
    )
    chunks = [c async for c in provider.stream([Message("user", "hi")])]
    assert "".join(chunks) == "hello"
    assert seen[0].headers["x-goog-api-key"] == "g-key"
    assert "streamGenerateContent" in str(seen[0].url)


def test_anthropic_and_gemini_need_their_keys(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    with pytest.raises(ProviderError):
        get_provider("anthropic:claude-test")
    with pytest.raises(ProviderError):
        get_provider("gemini:gemini-test")
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-ant")
    monkeypatch.setenv("GEMINI_API_KEY", "g-key")
    assert get_provider("anthropic:claude-test").name == "anthropic:claude-test"
    assert get_provider("gemini:gemini-test").name == "gemini:gemini-test"
    for vendor in ("deepseek", "vercel", "lmstudio", "vllm"):
        assert vendor in VENDORS


@pytest.mark.asyncio
async def test_openai_responses_streams_output_text_deltas() -> None:
    from opendive.providers.openai_responses import OpenAIResponsesProvider

    sse = (
        'data: {"type":"response.output_text.delta","delta":"hel"}\n\n'
        'data: {"type":"response.output_text.delta","delta":"lo"}\n\n'
        'data: {"type":"response.completed"}\n\n'
    )
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(200, headers={"content-type": "text/event-stream"}, content=sse)

    provider = OpenAIResponsesProvider(
        name="openai-responses:test",
        model="test",
        api_key="***",
        transport=httpx.MockTransport(handler),
    )
    chunks = [c async for c in provider.stream([Message("system", "sys"), Message("user", "hi")])]
    assert "".join(chunks) == "hello"
    body = json.loads(seen[0].content)
    assert body["instructions"] == "sys"
    assert body["stream"] is True


@pytest.mark.asyncio
async def test_ollama_cloud_asks_for_no_reasoning() -> None:
    sse = 'data: {"choices":[{"delta":{"content":"ok"}}]}\n\ndata: [DONE]\n\n'
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(200, headers={"content-type": "text/event-stream"}, content=sse)

    for name, expected in [
        ("ollama-cloud:deepseek-v4.1-flash:1214", True),
        ("openai:gpt-6-luna", False),
    ]:
        provider = OpenAICompatibleProvider(
            name=name,
            model="m",
            base_url="https://example.invalid/v1",
            api_key="k",
            transport=httpx.MockTransport(handler),
        )
        _ = [chunk async for chunk in provider.stream([Message("user", "hi")])]
        body = json.loads(seen[-1].content)
        assert ("reasoning_effort" in body) is expected
        if expected:
            assert body["reasoning_effort"] == "none"
