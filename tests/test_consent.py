"""Consent recipients + the server's consent gate (offline).

`opendive.consent` mirrors the app's `DisclosureCore`; the exact sentences and
company names are pinned here and in `app/Tests/DisclosureCoreTests`.
"""

from __future__ import annotations

import asyncio
import json
from pathlib import Path
from typing import Any

import pytest
from opendive import consent
from opendive.server import SESSION_PATH, port_of, start_server
from websockets.asyncio.client import connect
from websockets.asyncio.server import Server


def _msg(kind: str, data: dict[str, Any]) -> str:
    return json.dumps({"v": 1, "type": kind, "data": data})


def _url(server: Server) -> str:
    token = getattr(server, "token", None)
    suffix = f"?token={token}" if token else ""
    return f"ws://127.0.0.1:{port_of(server)}{SESSION_PATH}{suffix}"


async def _create(server: Server, data: dict[str, Any]) -> dict[str, Any]:
    """One session.create; returns the first reply (session.created or error)."""
    async with connect(_url(server)) as ws:
        await ws.send(_msg("session.create", data))
        event: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
        return event


# -- company names ------------------------------------------------------------


def test_company_table_covers_every_provider() -> None:
    assert consent.company("openai") == "OpenAI"
    assert consent.company("openai-realtime") == "OpenAI"
    assert consent.company("chatgpt") == "OpenAI"
    assert consent.company("codex") == "OpenAI"
    assert consent.company("anthropic") == "Anthropic"
    assert consent.company("gemini") == "Google"
    assert consent.company("gemini-live") == "Google"
    assert consent.company("gemini-computer-use") == "Google"
    assert consent.company("openrouter") == "OpenRouter"
    assert consent.company("deepseek") == "DeepSeek"
    assert consent.company("ollama-cloud") == "Ollama"
    assert consent.company("vercel") == "Vercel"
    assert consent.company("qwen") == "Alibaba Cloud"
    assert consent.company("groq") == "Groq"
    # Local / offline vendors name nobody.
    for vendor in ("ollama", "lmstudio", "vllm", "fake", "local", "off", "someco"):
        assert consent.company(vendor) is None, vendor


def test_model_company_reads_routed_ids() -> None:
    assert consent.model_company("google/gemini-2.5-flash") == "Google"
    assert consent.model_company("anthropic/claude-haiku-5") == "Anthropic"
    assert consent.model_company("meta-llama/llama-4") == "Meta"
    assert consent.model_company("qwen/qwen3") == "Alibaba Cloud"
    assert consent.model_company("gpt-6-luna") is None
    assert consent.model_company("someone-new/model") is None


def test_split_spec_splits_on_the_first_colon() -> None:
    assert consent.split_spec("ollama-cloud:deepseek-v4.1-flash:1214") == (
        "ollama-cloud",
        "deepseek-v4.1-flash:1214",
    )
    assert consent.split_spec("OpenAI:gpt-6-luna") == ("openai", "gpt-6-luna")
    assert consent.split_spec("fake") == ("fake", "")


# -- planner / recipients ------------------------------------------------------


def test_planner_name_for_every_provider() -> None:
    assert consent.planner_name("openai:gpt-6-luna") == "OpenAI"
    assert consent.planner_name("anthropic:claude-sonnet-5") == "Anthropic"
    assert consent.planner_name("gemini:gemini-2.5-flash") == "Google"
    assert consent.planner_name("deepseek:deepseek-chat") == "DeepSeek"
    assert consent.planner_name("openrouter:google/gemini-2.5-flash") == "OpenRouter (Google model)"
    assert consent.planner_name("chatgpt:gpt-5") == "OpenAI"
    assert consent.planner_name("ollama-cloud:deepseek-v4.1-flash:1214") == "Ollama"
    assert consent.planner_name("qwen:qwen-omni-turbo") == "Alibaba Cloud"
    # Local servers stay on this Mac at their default / looback address.
    assert consent.planner_name("ollama:qwen3-vl:4b-instruct") is None
    assert consent.planner_name("fake:script") is None
    assert (
        consent.planner_name("ollama:qwen3-vl:4b-instruct", base_url="http://gpu-box.lan:11434/v1")
        == "the Ollama server at gpu-box.lan"
    )
    assert (
        consent.planner_name("lmstudio:x", base_url="http://192.168.1.20:1234/v1")
        == "the LM Studio server at 192.168.1.20"
    )
    assert (
        consent.planner_name("vllm:llama", base_url="http://gpu-box.lan:8000/v1")
        == "the vLLM server at gpu-box.lan"
    )
    assert consent.planner_name("ollama:x", base_url="http://127.0.0.1:11434/v1") is None
    # Unknown vendors are named by id, never left out.
    assert consent.planner_name("someco:model") == "someco"
    assert consent.planner_name("") is None


def test_recipient_specs_and_decider() -> None:
    assert consent.recipient("openai:gpt-6-luna") == "OpenAI"
    assert consent.recipient("structured:openrouter:google/gemini-2.5-flash") == (
        "OpenRouter (Google model)"
    )
    assert consent.recipient("jev:openrouter:typesafe/jev-1.14") == "OpenRouter"
    assert consent.recipient("heuristic") is None
    assert consent.recipient("off") is None
    assert consent.recipient("someco:model") == "someco"
    assert consent.recipient("ollama:qwen3") is None
    assert consent.recipient("ollama:qwen3", base_url="http://gpu-box.lan:11434/v1") == (
        "the Ollama server at gpu-box.lan"
    )
    assert consent.recipient("nemotron") == "nemotron"  # unknown here: named by id
    assert consent.decider_company("gemini-decision:gemini-decision-2") == "Google"
    assert consent.decider_company("structured:gemini:gemini-2.5-flash") == "Google"
    assert consent.decider_company("jev") == "TypeSafe"
    assert consent.decider_company("jev:openrouter:typesafe/jev-1.14") == "OpenRouter"
    assert consent.decider_company("openai:gpt-6-luna") is None
    assert consent.decider_company("local") is None


def test_speech_to_text_recipient_and_voice() -> None:
    assert consent.stt_recipient(None) is None
    assert consent.stt_recipient("") is None
    assert consent.stt_recipient("http://127.0.0.1:8001/v1/audio/transcriptions") is None
    assert consent.stt_recipient("http://localhost:8014/v1/audio/transcriptions") is None
    assert consent.stt_recipient("whisper-local") is None
    assert consent.stt_recipient("openai-stt") == "OpenAI"
    assert consent.stt_recipient("openai-stt:whisper-1") == "OpenAI"
    assert consent.stt_recipient("gemini-stt") == "Google"
    assert consent.stt_recipient("deepseek-stt") == "DeepSeek"
    assert consent.stt_recipient("https://stt.example.com/v1/audio/transcriptions") == (
        "the speech-to-text server at stt.example.com"
    )
    assert not consent.voice_leaves_mac(None, False)
    assert consent.voice_leaves_mac(None, False, "openai-stt")
    assert consent.voice_leaves_mac("gemini-live:gemini-4-live", True)
    assert not consent.voice_leaves_mac("gemini-live:gemini-4-live", False)


def test_required_recipients_order_and_dedupe() -> None:
    assert consent.required_recipients("openai:gpt-6-luna") == ["OpenAI"]
    assert consent.required_recipients("anthropic:claude-sonnet-5") == ["Anthropic"]
    assert consent.required_recipients("openrouter:google/gemini-2.5-flash") == [
        "OpenRouter (Google model)"
    ]
    assert consent.required_recipients("ollama-cloud:deepseek-v4.1-flash:1214") == ["Ollama"]
    assert consent.required_recipients("ollama:qwen3-vl") == []
    assert consent.required_recipients("fake:script") == []
    assert consent.required_recipients(None) == []
    assert consent.required_recipients(
        "openrouter:google/gemini-2.5-flash",
        live_provider="gemini-live:gemini-4-live",
        live_on=True,
        openai_key=True,
    ) == ["OpenRouter (Google model)", "Google", "OpenAI"]
    # Live off: the Live model's company is not named.
    assert consent.required_recipients(
        "openrouter:google/gemini-2.5-flash",
        live_provider="gemini-live:gemini-4-live",
        live_on=False,
    ) == ["OpenRouter (Google model)"]
    assert consent.required_recipients(
        "openai:gpt-6-luna",
        live_provider="openai-realtime:gpt-realtime",
        live_on=True,
        openai_key=True,
    ) == ["OpenAI"]
    assert consent.required_recipients("anthropic:claude-sonnet-5", stt_url="openai-stt") == [
        "Anthropic",
        "OpenAI",
    ]
    assert consent.required_recipients("anthropic:claude-sonnet-5", decider="gemini-decision") == [
        "Anthropic",
        "Google",
    ]
    assert consent.required_recipients(
        "ollama:qwen3-vl", brain_specs=["openai:gpt-6-luna", "local", "off"]
    ) == ["OpenAI"]


# -- sentences (same wording as the app's DisclosureCore) ----------------------


def test_first_run_sentence_matches_the_app() -> None:
    assert consent.first_run(["OpenAI"]) == (
        "OpenDive sends your screen, your voice and the text of the app you are using to "
        "OpenAI, while it is running."
    )
    assert consent.first_run(["OpenRouter", "Google", "OpenAI"]) == (
        "OpenDive sends your screen, your voice and the text of the app you are using to "
        "OpenRouter, Google and OpenAI, while it is running."
    )
    assert consent.first_run([]) == (
        "OpenDive reads your screen, your voice and the text of the app you are using on "
        "this Mac only, while it is running."
    )
    assert consent.first_run(["OpenAI"], voice_local=True) == (
        "OpenDive sends your screen and the text of the app you are using to OpenAI, "
        "while it is running. Your voice stays on this Mac."
    )
    assert consent.first_run(["OpenAI"], memory_on=True) == (
        "OpenDive sends your screen, your voice and the text of the app you are using to "
        "OpenAI, while it is running. " + consent.MEMORY_SENT
    )
    assert consent.first_run([], memory_on=True).endswith(consent.MEMORY_LOCAL)
    assert consent.list_names(["A", "B", "C"]) == "A, B and C"
    assert consent.list_names([]) == ""
    assert consent.new_recipients_line(["Google"]) == "New since you last agreed: Google."
    assert consent.new_recipients_line([]) is None
    assert consent.ON_DEVICE_SPEECH == (
        "If your speech setting cannot turn a push to talk into text, Apple's speech "
        "recognition does it on this Mac. Nothing is sent for that."
    )


# -- accepted set rules --------------------------------------------------------


def test_consent_problem_legacy_covers_and_missing() -> None:
    # No consent data sent: legacy behaviour (caller keeps the old check).
    assert consent.consent_problem(None, "openai:gpt-6-luna") is None
    # Present set covering the provider: fine.
    assert consent.consent_problem(["OpenAI"], "openai:gpt-6-luna") is None
    assert consent.consent_problem([], "fake:script") is None
    assert consent.consent_problem([], "ollama:qwen3-vl") is None
    assert (
        consent.consent_problem(["OpenRouter (Google model)"], "openrouter:google/gemini-2.5-flash")
        is None
    )
    # A present set that misses a company is refused, naming it.
    problem = consent.consent_problem([], "openai:gpt-6-luna")
    assert problem is not None and "OpenAI" in problem and "openai:gpt-6-luna" in problem
    problem = consent.consent_problem(["Anthropic"], "openai:gpt-6-luna")
    assert problem is not None and "OpenAI" in problem
    problem = consent.consent_problem(["OpenAI"], "anthropic:claude-sonnet-5")
    assert problem is not None and "Anthropic" in problem
    verdict = consent.check_consent(["OpenAI"], "anthropic:claude-sonnet-5")
    assert not verdict.accepted
    assert verdict.missing == ("Anthropic",)
    assert verdict.required == ("Anthropic",)
    assert verdict.message == problem
    # Local-only accepted set does not cover a remote planner.
    assert consent.consent_problem([], "openai:gpt-6-luna") is not None
    # Routed names include the model's company: "Google" alone is not enough.
    assert consent.consent_problem(["Google"], "openrouter:google/gemini-2.5-flash") is not None


def test_parse_consent_recipients_is_strict() -> None:
    assert consent.parse_consent_recipients(["OpenAI", " Google ", "OpenAI"]) == [
        "OpenAI",
        "Google",
    ]
    assert consent.parse_consent_recipients([]) == []
    for bad in (
        None,
        "OpenAI",
        {"OpenAI": True},
        1,
        True,
        ["OpenAI", 2],
        [""],
        ["   "],
        ["x" * (consent.MAX_RECIPIENT_CHARS + 1)],
        ["OpenAI"] * (consent.MAX_CONSENT_RECIPIENTS + 1) + ["Google"],
    ):
        with pytest.raises(ValueError):
            consent.parse_consent_recipients(bad)


# -- server gate ---------------------------------------------------------------


def test_server_refuses_a_consent_claim_that_does_not_cover_the_provider() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="openai:gpt-6-luna", allow_live=True)
        try:
            stale = await _create(
                server,
                {
                    "app": "tests",
                    "mode": "background",
                    "consent": True,
                    "consent_recipients": [],
                },
            )
            other = await _create(
                server,
                {
                    "app": "tests",
                    "mode": "background",
                    "consent": True,
                    "consent_recipients": ["Anthropic"],
                },
            )
            # A dry-run consent claim with a stale set is refused too.
            dry = await _create(
                server,
                {
                    "app": "tests",
                    "mode": "dry-run",
                    "consent": True,
                    "consent_recipients": [],
                },
            )
            return [stale, other, dry]
        finally:
            server.close()

    for event in asyncio.run(scenario()):
        assert event["type"] == "error", event
        assert event["data"]["code"] == "live_refused"
        assert "OpenAI" in event["data"]["message"]
        assert "openai:gpt-6-luna" in event["data"]["message"]


def test_server_checks_a_claim_against_the_default_provider() -> None:
    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, allow_live=True)  # provider None → config default
        try:
            return await _create(
                server,
                {
                    "app": "tests",
                    "mode": "background",
                    "consent": True,
                    "consent_recipients": [],
                },
            )
        finally:
            server.close()

    # The default config provider is fake:script (offline): [] covers it.
    event = asyncio.run(scenario())
    assert event["type"] == "session.created"


def test_server_rejects_malformed_consent_recipients() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", allow_live=True)
        try:
            events: list[dict[str, Any]] = []
            for bad in ("OpenAI", None, {"OpenAI": True}, ["OpenAI", 2], [""]):
                events.append(
                    await _create(
                        server,
                        {
                            "app": "tests",
                            "mode": "dry-run",
                            "consent_recipients": bad,
                        },
                    )
                )
            return events
        finally:
            server.close()

    for event in asyncio.run(scenario()):
        assert event["type"] == "error", event
        assert event["data"]["code"] == "invalid_consent_recipients"


def test_server_accepts_a_covering_consent_set() -> None:
    async def scenario() -> dict[str, Any]:
        server = await start_server(port=0, provider="openai:gpt-6-luna", allow_live=True)
        try:
            return await _create(
                server,
                {
                    "app": "tests",
                    "mode": "background",
                    "consent": True,
                    "consent_recipients": ["OpenAI"],
                },
            )
        finally:
            server.close()

    event = asyncio.run(scenario())
    assert event["type"] == "session.created"


def test_server_live_requires_consent_recipients(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """No recipient set sent: a live claim on --allow-live is refused.

    The legacy consent-only path (server --allow-live + consent: true with no
    `consent_recipients`) is dropped: the accepted recipient list is required.
    """
    monkeypatch.setenv("OPENDIVE_DATA_DIR", str(tmp_path))

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="fake:script", allow_live=True)
        try:
            events: list[dict[str, Any]] = []
            async with connect(_url(server)) as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {"app": "tests", "mode": "background", "consent": True},
                    )
                )
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["type"] == "error"
    assert events[0]["data"]["code"] == "live_refused"
    assert "consent_recipients" in events[0]["data"]["message"]


def test_server_live_run_rechecks_the_accepted_set(monkeypatch: pytest.MonkeyPatch) -> None:
    """The live check in `_run_blocking` refuses a provider the set does not cover.

    The session was consented while the config provider was the offline fake;
    the config provider then changed to a remote one before the live run.
    """

    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, allow_live=True)
        try:
            events: list[dict[str, Any]] = []
            async with connect(_url(server)) as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {
                            "app": "tests",
                            "mode": "background",
                            "consent": True,
                            "consent_recipients": [],
                        },
                    )
                )
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
                monkeypatch.setenv("OPENDIVE_PROVIDER", "anthropic:claude-sonnet-5")
                monkeypatch.setenv("ANTHROPIC_API_KEY", "test-key-not-used")
                await ws.send(_msg("input.text.append", {"text": "write an email"}))
                while True:
                    event = json.loads(await asyncio.wait_for(ws.recv(), timeout=10))
                    events.append(event)
                    if event["type"] == "error":
                        break
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["type"] == "session.created"
    assert events[-1]["type"] == "error"
    assert events[-1]["data"]["code"] == "live_refused"
    assert "Anthropic" in events[-1]["data"]["message"]


def test_required_recipients_cover_pointer_and_check_fails_closed() -> None:
    assert consent.pointer_recipient("off") is None
    assert consent.pointer_recipient("dexter") is None
    assert consent.pointer_recipient("dexter:ws://127.0.0.1:8770/ws") is None
    assert (
        consent.pointer_recipient("dexter:ws://10.0.0.5:8770/ws")
        == "the pointer server at 10.0.0.5"
    )
    assert consent.required_recipients(
        "anthropic:claude-sonnet-5",
        decider="gemini-decision",
        stt_url="openai-stt",
        pointer="dexter:ws://10.0.0.5:8770/ws",
    ) == ["Anthropic", "Google", "OpenAI", "the pointer server at 10.0.0.5"]
    # A set that covers only the planner misses the other recipients (fail closed).
    verdict = consent.check_consent(
        ["Anthropic"],
        "anthropic:claude-sonnet-5",
        decider="gemini-decision",
        stt_url="openai-stt",
        pointer="dexter:ws://10.0.0.5:8770/ws",
    )
    assert not verdict.accepted
    assert verdict.missing == ("Google", "OpenAI", "the pointer server at 10.0.0.5")
    assert verdict.message is not None and "Google" in verdict.message


def test_server_consent_gate_checks_decider_pointer_and_stt() -> None:
    async def scenario(
        *,
        decider_spec: str | None = None,
        pointer: str | None = None,
        stt_url: str | None = None,
        accepted: list[str],
    ) -> dict[str, Any]:
        import os

        previous = os.environ.get("OPENDIVE_STT_URL")
        if stt_url is not None:
            os.environ["OPENDIVE_STT_URL"] = stt_url
        server = await start_server(
            port=0,
            provider="fake:script",
            allow_live=True,
            pointer=pointer,
            decider_spec=decider_spec,
        )
        try:
            return await _create(
                server,
                {
                    "app": "tests",
                    "mode": "background",
                    "consent": True,
                    "consent_recipients": accepted,
                },
            )
        finally:
            server.close()
            if stt_url is not None:
                if previous is None:
                    os.environ.pop("OPENDIVE_STT_URL", None)
                else:
                    os.environ["OPENDIVE_STT_URL"] = previous

    decider = asyncio.run(scenario(decider_spec="gemini-decision", accepted=[]))
    assert decider["type"] == "error" and decider["data"]["code"] == "live_refused"
    assert "Google" in decider["data"]["message"]

    pointer = asyncio.run(scenario(pointer="dexter:ws://10.0.0.5:8770/ws", accepted=[]))
    assert pointer["type"] == "error" and pointer["data"]["code"] == "live_refused"
    assert "10.0.0.5" in pointer["data"]["message"]

    stt = asyncio.run(scenario(stt_url="https://stt.example/v1/audio/transcriptions", accepted=[]))
    assert stt["type"] == "error" and stt["data"]["code"] == "live_refused"
    assert "stt.example" in stt["data"]["message"]

    covered = asyncio.run(
        scenario(
            decider_spec="gemini-decision",
            pointer="dexter:ws://10.0.0.5:8770/ws",
            stt_url="https://stt.example/v1/audio/transcriptions",
            accepted=[
                "Google",
                "the pointer server at 10.0.0.5",
                "the speech-to-text server at stt.example",
            ],
        )
    )
    assert covered["type"] == "session.created"


def test_server_refuses_a_stale_set_after_resume() -> None:
    async def scenario() -> list[dict[str, Any]]:
        server = await start_server(port=0, provider="openai:gpt-6-luna", allow_live=True)
        try:
            url = _url(server)
            events: list[dict[str, Any]] = []
            async with connect(url) as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {"app": "tests", "mode": "dry-run", "consent_recipients": []},
                    )
                )
                created = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                events.append(created)
                session_id = created["data"]["session"]
            # Parked; resume with a consent claim but no new recipient set.
            async with connect(url) as ws:
                await ws.send(
                    _msg(
                        "session.create",
                        {
                            "app": "tests",
                            "resume": session_id,
                            "mode": "background",
                            "consent": True,
                        },
                    )
                )
                events.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))
            return events
        finally:
            server.close()

    events = asyncio.run(scenario())
    assert events[0]["type"] == "session.created"  # no consent claim: not gated
    assert events[1]["type"] == "error"
    assert events[1]["data"]["code"] == "live_refused"
    assert "OpenAI" in events[1]["data"]["message"]
