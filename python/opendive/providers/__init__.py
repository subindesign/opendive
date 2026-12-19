"""Provider registry: `"vendor:model"` → Provider."""

from __future__ import annotations

import os

from ..config import Config
from ..redact import remember_env
from .base import Message, Provider, ProviderError
from .fake import FakeProvider, create_fake
from .openai_compatible import VENDORS, OpenAICompatibleProvider

__all__ = [
    "FakeProvider",
    "Message",
    "Provider",
    "ProviderError",
    "get_provider",
    "split_spec",
    "validate_spec",
]

#: Longest provider spec accepted from a client.
MAX_SPEC_CHARS = 200
#: Vendors whose spec needs no model part.
_VENDORS_WITHOUT_MODEL = frozenset({"fake", "demo", "chatgpt", "codex"})
#: Every vendor `get_provider` knows (plus the built-in Demo name).
_KNOWN_VENDORS = frozenset(
    {
        "fake",
        "demo",
        "openai-responses",
        "openai-realtime",
        "qwen",
        "gemini-live",
        "chatgpt",
        "codex",
        "gemini-computer-use",
        "anthropic",
        "gemini",
        *VENDORS,
    }
)
#: Built-in scripted fake replies (a client may not pick `fake:<path>`).
FAKE_SCRIPTS = frozenset({"script", "bad", "endless"})


def validate_spec(spec: object, *, allow_fake_path: bool = True) -> str:
    """Validate a provider spec without building the provider (fail closed).

    A client-chosen spec (the brain server's `session.create.provider`) may
    name a known vendor and model; it may not smuggle an unknown vendor or a
    `fake:<path>` that reads an arbitrary local JSON file.
    """
    if not isinstance(spec, str):
        raise ValueError("provider must be a string")
    text = spec.strip()
    if not text or len(text) > MAX_SPEC_CHARS:
        raise ValueError(f"provider must be 1 to {MAX_SPEC_CHARS} characters")
    if not text.isprintable() or any(ch.isspace() for ch in text):
        raise ValueError("provider must be one printable token")
    vendor, sep, tail = text.partition(":")
    vendor = vendor.strip().lower()
    rest = tail.strip()
    if vendor not in _KNOWN_VENDORS:
        raise ValueError(f"unknown provider vendor {vendor!r}")
    if vendor == "fake" and not allow_fake_path and rest not in ("", *FAKE_SCRIPTS):
        raise ValueError("fake provider on the server must name script, bad or endless")
    if vendor not in _VENDORS_WITHOUT_MODEL and (not sep or not rest):
        raise ValueError(f"provider spec {text!r} needs a model: {vendor}:<model>")
    return text


def _env_key(name: str) -> str | None:
    """An API key from the environment, remembered so it is scrubbed later."""
    value = os.environ.get(name)
    if value:
        remember_env(name)
    return value


def split_spec(spec: str) -> tuple[str, str]:
    vendor, _, rest = spec.partition(":")
    return vendor.strip().lower(), rest.strip()


def get_provider(spec: str, *, timeout_s: float = 60.0, config: Config | None = None) -> Provider:
    vendor, rest = split_spec(spec)
    if vendor == "fake":
        return create_fake(rest)
    if vendor == "openai-responses":
        if not rest:
            raise ValueError(f"provider spec {spec!r} needs a model: openai-responses:<model>")
        key_name = "OPENAI_API_KEY"
        key = _env_key(key_name)
        if not key:
            raise ProviderError(f"{spec}: {key_name} is not set")
        from .openai_responses import OpenAIResponsesProvider

        return OpenAIResponsesProvider(name=spec, model=rest, api_key=key, timeout_s=timeout_s)
    if vendor == "openai-realtime":
        if not rest:
            raise ValueError(f"provider spec {spec!r} needs a model: openai-realtime:<model>")
        realtime_key = _env_key("OPENAI_API_KEY")
        if not realtime_key:
            raise ProviderError(f"{spec}: OPENAI_API_KEY is not set")
        from .openai_realtime import OpenAIRealtimeProvider

        return OpenAIRealtimeProvider(
            name=spec, model=rest, api_key=realtime_key, timeout_s=timeout_s
        )
    if vendor == "qwen":
        if not rest:
            raise ValueError(f"provider spec {spec!r} needs a model: qwen:<model>")
        dashscope_key = _env_key("DASHSCOPE_API_KEY")
        if not dashscope_key:
            raise ProviderError(f"{spec}: DASHSCOPE_API_KEY is not set")
        from .openai_realtime import QwenOmniProvider

        return QwenOmniProvider(name=spec, model=rest, api_key=dashscope_key, timeout_s=timeout_s)
    if vendor == "gemini-live":
        if not rest:
            raise ValueError(f"provider spec {spec!r} needs a model: gemini-live:<model>")
        live_key = _env_key("GEMINI_API_KEY")
        if not live_key:
            raise ProviderError(f"{spec}: GEMINI_API_KEY is not set")
        from .gemini_live import GeminiLiveProvider

        return GeminiLiveProvider(name=spec, model=rest, api_key=live_key, timeout_s=timeout_s)
    if vendor in ("chatgpt", "codex"):
        from .chatgpt import ChatGPTProvider

        return ChatGPTProvider(
            rest,
            codex_bin=(config.codex_bin if config is not None else "") or None,
            workdir=str(config.data_dir / "chatgpt-workdir") if config is not None else None,
            effort=config.codex_effort if config is not None else "low",
        )
    if vendor == "gemini-computer-use":
        if not rest:
            raise ValueError(f"provider spec {spec!r} needs a model: gemini-computer-use:<model>")
        cu_key = _env_key("GEMINI_API_KEY")
        if not cu_key:
            raise ProviderError(f"{spec}: GEMINI_API_KEY is not set")
        from .gemini_computer_use import GeminiComputerUseProvider

        return GeminiComputerUseProvider(name=spec, model=rest, api_key=cu_key, timeout_s=timeout_s)
    if vendor in ("anthropic", "gemini"):
        if not rest:
            raise ValueError(f"provider spec {spec!r} needs a model: {vendor}:<model>")
        key_name = "ANTHROPIC_API_KEY" if vendor == "anthropic" else "GEMINI_API_KEY"
        key = _env_key(key_name)
        if not key:
            raise ProviderError(f"{spec}: {key_name} is not set")
        if vendor == "anthropic":
            from .anthropic import AnthropicProvider

            return AnthropicProvider(name=spec, model=rest, api_key=key, timeout_s=timeout_s)
        from .gemini import GeminiProvider

        return GeminiProvider(name=spec, model=rest, api_key=key, timeout_s=timeout_s)
    if vendor in VENDORS:
        if not rest:
            raise ValueError(f"provider spec {spec!r} needs a model: {vendor}:<model>")
        base_url, key_env = VENDORS[vendor]
        api_key = _env_key(key_env) if key_env else None
        if key_env and not api_key:
            raise ProviderError(f"{spec}: {key_env} is not set")
        return OpenAICompatibleProvider(
            name=spec,
            model=rest,
            base_url=base_url,
            api_key=api_key,
            timeout_s=timeout_s,
        )
    known = ", ".join(
        [
            "fake",
            "anthropic",
            "gemini",
            "gemini-computer-use",
            "chatgpt",
            "openai-responses",
            "openai-realtime",
            "gemini-live",
            "qwen",
            *sorted(VENDORS),
        ]
    )
    raise ValueError(f"unknown provider vendor {vendor!r}; known: {known}")
