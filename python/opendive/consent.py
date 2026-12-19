"""Consent recipients: who receives OpenDive data, and whether the accepted set covers it.

Mirrors the app's ``DisclosureCore`` (``app/Sources/DisclosureCore/Disclosure.swift``)
so the brain server checks the same company names the onboarding consent page
showed, and the sentence builders produce the same wording (pinned by tests in
``tests/test_consent.py`` and in Swift).

Where the accepted set lives
----------------------------
The app stores it in UserDefaults under ``opendive.consentRecipients`` (sorted
company names; the key is *absent* before the first acceptance, and an empty
list means the user accepted a "nothing leaves this Mac" disclosure). The app
sends it as the optional ``session.create.consent_recipients`` field.

The server gate (``python/opendive/server/__init__.py``)
------------------------------------------------------
Decision: backward compatible when no consent data is sent, fail closed when
it is.

- ``consent_recipients`` absent from ``session.create``: the old rule stands
  (``--allow-live`` on the server plus ``"consent": true`` in the message).
  Older clients (the Rust clients, the CLI and protocol-vector tests) never
  send a recipient set and keep working.
- ``consent_recipients`` present: it must be a JSON list of strings (validated
  strictly, else ``error {code: "invalid_consent_recipients"}`` and no session
  is created). When the same message claims ``"consent": true``, the accepted
  set must cover every recipient of the session's provider/model; otherwise
  the claim is refused with ``error {code: "live_refused", message: ...}`` at
  ``session.create`` and again before a live run starts (``_run_blocking``).
  A present set is never treated as "no opinion": the app always sends its
  stored set, so a stale set (a new provider or Live on adds a company) is
  refused rather than ignored.
"""

from __future__ import annotations

import os
from collections.abc import Sequence
from dataclasses import dataclass
from urllib.parse import urlsplit

#: Limits on the wire field, so a client cannot send unbounded data.
MAX_CONSENT_RECIPIENTS = 64
MAX_RECIPIENT_CHARS = 200

#: Specs that send nothing anywhere: the offline checks, the scripted fake and
#: the speech models the brain runs itself.
OFFLINE_SPECS = frozenset(
    {
        "local",
        "heuristic",
        "none",
        "fake",
        "off",
        "demo",
        "whisper-local",
        "parakeet",
        "canary",
        "whisper",
    }
)

#: Servers the user runs: named only when their address is not loopback.
SELF_HOSTED: dict[str, str] = {
    "ollama": "Ollama",
    "lmstudio": "LM Studio",
    "vllm": "vLLM",
    "openai-compatible": "model",
}

ON_DEVICE_SPEECH = (
    "If your speech setting cannot turn a push to talk into text, Apple's speech "
    "recognition does it on this Mac. Nothing is sent for that."
)

MEMORY_SENT = (
    "Memory is on: your requests also carry a short list of your recent tasks and "
    "stated preferences, kept only on this Mac in ~/.opendive."
)
MEMORY_LOCAL = (
    "Memory is on: your recent tasks and stated preferences stay on this Mac in ~/.opendive."
)


def company(vendor: str) -> str | None:
    """The company that receives data for a vendor prefix; None when local."""
    match vendor.lower():
        case "openrouter":
            return "OpenRouter"
        case "openai" | "openai-responses" | "openai-realtime" | "realtime":
            return "OpenAI"
        case "chatgpt" | "codex":
            return "OpenAI"  # ChatGPT plan: screenshots go to OpenAI via Codex CLI
        case "anthropic" | "claude":
            return "Anthropic"
        case "gemini" | "google" | "gemini-live" | "gemini-computer-use":
            return "Google"
        case "deepseek":
            return "DeepSeek"
        case "dashscope" | "qwen":
            return "Alibaba Cloud"
        case "vercel":
            return "Vercel"
        case "ollama-cloud":
            return "Ollama"  # the hosted Ollama service at ollama.com
        case "groq":
            return "Groq"
        case _:
            return None


def model_company(model: str) -> str | None:
    """The company behind a routed model id (``google/...`` -> Google); None if unknown."""
    prefix, sep, _rest = model.partition("/")
    if not sep:
        return None
    match prefix.lower():
        case "google":
            return "Google"
        case "openai":
            return "OpenAI"
        case "anthropic":
            return "Anthropic"
        case "meta-llama" | "meta":
            return "Meta"
        case "mistralai" | "mistral":
            return "Mistral"
        case "qwen":
            return "Alibaba Cloud"
        case "x-ai" | "xai":
            return "xAI"
        case "deepseek":
            return "DeepSeek"
        case "moonshotai":
            return "Moonshot AI"
        case "z-ai":
            return "Zhipu AI"
        case "amazon":
            return "Amazon"
        case "microsoft":
            return "Microsoft"
        case "cohere":
            return "Cohere"
        case _:
            return None


def split_spec(spec: str) -> tuple[str, str]:
    """Split ``vendor:model`` on the FIRST colon (model ids may contain colons)."""
    trimmed = spec.strip()
    vendor, sep, rest = trimmed.partition(":")
    if not sep:
        return trimmed.lower(), ""
    return vendor.strip().lower(), rest.strip()


def is_loopback(host: str) -> bool:
    """True for localhost and loopback addresses (127.0.0.0/8, ::1)."""
    h = host.lower().strip("[]")
    if h == "localhost" or h in ("::1", "0:0:0:0:0:0:0:1"):
        return True
    parts = h.split(".")
    if len(parts) != 4 or parts[0] != "127":
        return False
    try:
        return all(0 <= int(part) <= 255 for part in parts)
    except ValueError:
        return False


def remote_server(base_url: str | None, label: str) -> str | None:
    """``the <label> server at <host>``; None for no address or a loopback one."""
    raw = (base_url or "").strip()
    if not raw:
        return None
    parsed = urlsplit(raw)
    host = parsed.hostname or ""
    if not host:
        return f"the {label} server at {raw}"
    return None if is_loopback(host) else f"the {label} server at {host}"


def planner_name(
    provider: str, model: str | None = None, *, base_url: str | None = None
) -> str | None:
    """The planner's recipient: ``OpenAI``, ``OpenRouter (Google model)``; None if local.

    A vendor this list does not know is named by its own id, never left out.
    """
    spec = provider.strip()
    if not spec:
        return None
    vendor, spec_model = split_spec(spec)
    if vendor in OFFLINE_SPECS:
        return None
    if vendor in SELF_HOSTED:
        return remote_server(base_url, SELF_HOSTED[vendor])
    name = company(vendor)
    if name is None:
        return vendor
    routed = model_company(model if model is not None else spec_model)
    if routed is not None and routed != name:
        return f"{name} ({routed} model)"
    return name


def decider_company(spec: str | None) -> str | None:
    """The company a decider spec sends the proposed action, task and frame to."""
    raw = (spec or "").strip()
    if not raw:
        return None
    vendor, _, rest = raw.partition(":")
    vendor = vendor.lower()
    if vendor in ("gemini-decision", "gemini"):
        return "Google"
    if vendor in ("jev", "typesafe"):
        return "OpenRouter" if rest.startswith("openrouter:") else "TypeSafe"
    if vendor == "structured":
        inner = rest.partition(":")[0]
        return None if inner.lower() == "openai" else company(inner)
    return None


def recipient(spec: str | None, *, base_url: str | None = None) -> str | None:
    """Who a brain spec sends data to; None when it runs on this Mac."""
    raw = (spec or "").strip()
    if not raw:
        return None
    vendor, rest = split_spec(raw)
    if vendor in OFFLINE_SPECS:
        return None
    if vendor == "structured":
        return recipient(rest, base_url=base_url)
    if vendor in ("jev", "typesafe") and rest.lower().startswith("openrouter:"):
        return "OpenRouter"
    if vendor in SELF_HOSTED:
        return remote_server(base_url, SELF_HOSTED[vendor])
    name = company(vendor)
    if name is None:
        return vendor
    routed = model_company(rest)
    if routed is not None and routed != name:
        return f"{name} ({routed} model)"
    return name


def stt_recipient(spec: str | None) -> str | None:
    """Who receives push-to-talk voice; None when speech becomes text on this Mac."""
    raw = (spec or "").strip()
    if not raw:
        return None
    lower = raw.lower()
    if lower.startswith("openai-stt"):
        return "OpenAI"
    if lower.startswith("gemini-stt"):
        return "Google"
    if lower.startswith("deepseek-stt"):
        return "DeepSeek"
    if lower in OFFLINE_SPECS:
        return None
    parsed = urlsplit(raw)
    host = parsed.hostname or ""
    if host:
        return None if is_loopback(host) else f"the speech-to-text server at {host}"
    return f"the speech-to-text server at {raw}"


def pointer_recipient(spec: str | None) -> str | None:
    """Who receives app frames for the pointer lane; None when off or on this Mac.

    `dexter` uses OPENDIVE_DEXTER_URL when the spec names no URL; an unknown
    pointer vendor is named by its own id (fail closed, never dropped).
    """
    raw = (spec or "").strip()
    if not raw or raw.lower() in ("off", "none"):
        return None
    vendor, _, rest = raw.partition(":")
    vendor = vendor.strip().lower()
    rest = rest.strip()
    if vendor != "dexter":
        return f"the pointer server at {rest}" if "://" in rest else vendor
    url = rest or os.environ.get("OPENDIVE_DEXTER_URL", "").strip()
    if not url:
        return None  # no URL configured: the lane cannot send frames
    try:
        host = urlsplit(url).hostname or ""
    except ValueError:
        host = ""
    if not host:
        return f"the pointer server at {url}"
    return None if is_loopback(host) else f"the pointer server at {host}"


def voice_leaves_mac(live_provider: str | None, live_on: bool, stt_url: str | None = None) -> bool:
    """True when voice audio leaves this Mac (Live on, or a non-local STT)."""
    if live_on and recipient(live_provider) is not None:
        return True
    return stt_recipient(stt_url) is not None


def required_recipients(
    provider: str | None,
    *,
    live_provider: str | None = None,
    live_on: bool = False,
    openai_key: bool = False,
    stt_url: str | None = None,
    decider: str | None = None,
    pointer: str | None = None,
    brain_specs: Sequence[str] = (),
) -> list[str]:
    """Every company that receives data for this setup, in order, once each."""
    out: list[str] = []

    def add(name: str | None) -> None:
        if name is not None and name not in out:
            out.append(name)

    add(planner_name(provider or ""))
    if live_on:
        add(recipient(live_provider))
    add(decider_company(decider))
    if openai_key:
        add("OpenAI")
    add(stt_recipient(stt_url))
    add(pointer_recipient(pointer))
    for spec in brain_specs:
        add(recipient(spec))
    return out


def list_names(names: Sequence[str]) -> str:
    """``OpenAI``, ``OpenAI and Google``, ``OpenRouter, Google and OpenAI``."""
    items = list(names)
    if not items:
        return ""
    if len(items) == 1:
        return items[0]
    return ", ".join(items[:-1]) + " and " + items[-1]


def first_run(recipients: Sequence[str], voice_local: bool = False, memory_on: bool = False) -> str:
    """The first-run disclosure sentence (the app's ``Disclosure.firstRun``)."""
    names = list(recipients)
    if not names:
        base = (
            "OpenDive reads your screen, your voice and the text of the app you are using "
            "on this Mac only, while it is running."
        )
        return f"{base} {MEMORY_LOCAL}" if memory_on else base
    if voice_local:
        base = (
            "OpenDive sends your screen and the text of the app you are using to "
            f"{list_names(names)}, while it is running. Your voice stays on this Mac."
        )
    else:
        base = (
            "OpenDive sends your screen, your voice and the text of the app you are using to "
            f"{list_names(names)}, while it is running."
        )
    return f"{base} {MEMORY_SENT}" if memory_on else base


def new_recipients_line(new: Sequence[str]) -> str | None:
    """The extra line when the disclosure is shown again: who is new."""
    items = list(new)
    return None if not items else f"New since you last agreed: {list_names(items)}."


@dataclass(frozen=True)
class ConsentVerdict:
    """Whether an accepted set covers the recipients of a session's provider."""

    accepted: bool
    missing: tuple[str, ...]
    required: tuple[str, ...]
    message: str | None


def check_consent(
    accepted: Sequence[str] | None,
    provider: str | None,
    *,
    live_provider: str | None = None,
    live_on: bool = False,
    openai_key: bool = False,
    stt_url: str | None = None,
    decider: str | None = None,
    pointer: str | None = None,
    brain_specs: Sequence[str] = (),
) -> ConsentVerdict:
    """Check an accepted recipient set against every recipient of the session.

    ``accepted is None`` (no consent data sent): the legacy path, always
    accepted here -- the caller keeps its old allow-live + consent rule.
    A present set must cover every required recipient (planner, decider,
    speech-to-text, pointer, connected brain specs); anything missing is a
    refusal (fail closed).
    """
    required = required_recipients(
        provider,
        live_provider=live_provider,
        live_on=live_on,
        openai_key=openai_key,
        stt_url=stt_url,
        decider=decider,
        pointer=pointer,
        brain_specs=brain_specs,
    )
    if accepted is None:
        return ConsentVerdict(accepted=True, missing=(), required=tuple(required), message=None)
    held = set(accepted)
    missing = [name for name in required if name not in held]
    if not missing:
        return ConsentVerdict(accepted=True, missing=(), required=tuple(required), message=None)
    spec = provider or "the default provider"
    message = f"the accepted recipients do not cover {spec}: not accepted: {list_names(missing)}"
    return ConsentVerdict(
        accepted=False, missing=tuple(missing), required=tuple(required), message=message
    )


def consent_problem(
    accepted: Sequence[str] | None,
    provider: str | None,
    *,
    live_provider: str | None = None,
    live_on: bool = False,
    openai_key: bool = False,
    stt_url: str | None = None,
    decider: str | None = None,
    pointer: str | None = None,
    brain_specs: Sequence[str] = (),
) -> str | None:
    """The refusal message for an accepted set that does not cover ``provider``.

    None when the set covers every recipient of the session or when no set
    was sent at all (``accepted is None``: legacy behaviour, decided in the
    module docstring).
    """
    return check_consent(
        accepted,
        provider,
        live_provider=live_provider,
        live_on=live_on,
        openai_key=openai_key,
        stt_url=stt_url,
        decider=decider,
        pointer=pointer,
        brain_specs=brain_specs,
    ).message


def parse_consent_recipients(value: object) -> list[str]:
    """Validate ``session.create.consent_recipients``: a JSON list of company names.

    Raises ValueError on anything else (fail closed: the caller answers
    ``error {code: "invalid_consent_recipients"}`` and creates no session).
    """
    if not isinstance(value, list):
        raise ValueError("consent_recipients must be a list of company names")
    if len(value) > MAX_CONSENT_RECIPIENTS:
        raise ValueError(f"consent_recipients must have at most {MAX_CONSENT_RECIPIENTS} entries")
    out: list[str] = []
    for item in value:
        if not isinstance(item, str):
            raise ValueError("consent_recipients entries must be strings")
        name = item.strip()
        if not name:
            raise ValueError("consent_recipients entries must not be empty")
        if len(name) > MAX_RECIPIENT_CHARS:
            raise ValueError(
                f"consent_recipients entries must be at most {MAX_RECIPIENT_CHARS} characters"
            )
        if name not in out:
            out.append(name)
    return out
