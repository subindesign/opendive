"""Model lists for Settings -> Model (`opendive models --json`)."""

from __future__ import annotations

import json

import httpx
import pytest
from opendive import catalog as catalog_module
from opendive.catalog import CatalogError, list_models, vendor_table
from opendive.cli import main


def _transport(
    payload: object, status: int = 200, seen: list[httpx.Request] | None = None
) -> httpx.MockTransport:
    def handler(request: httpx.Request) -> httpx.Response:
        if seen is not None:
            seen.append(request)
        return httpx.Response(status, json=payload)

    return httpx.MockTransport(handler)


def test_ollama_cloud_models_use_the_bearer_key() -> None:
    seen: list[httpx.Request] = []
    payload = {"data": [{"id": "deepseek-v4.1-flash:1214"}, {"id": "minimax-m3.1-flash"}]}
    models = list_models(
        "ollama-cloud", env={"OLLAMA_API_KEY": "k"}, transport=_transport(payload, seen=seen)
    )
    assert models == ["deepseek-v4.1-flash:1214", "minimax-m3.1-flash"]
    assert seen[0].headers["authorization"] == "Bearer k"
    assert str(seen[0].url) == "https://ollama.com/v1/models"


def test_a_missing_key_names_the_variable() -> None:
    with pytest.raises(CatalogError, match="OLLAMA_API_KEY"):
        list_models("ollama-cloud", env={}, transport=_transport({}))


def test_http_errors_never_leak_the_key() -> None:
    transport = _transport({"error": "bad key sk-secret"}, status=401)
    with pytest.raises(CatalogError) as caught:
        list_models("ollama-cloud", env={"OLLAMA_API_KEY": "sk-secret"}, transport=transport)
    assert "401" in str(caught.value)
    assert "sk-secret" not in str(caught.value)


def test_http_error_body_is_shown_on_one_line() -> None:
    body = '{\n  "error": {\n    "code": 403,\n    "message": "Permission denied on the service."\n  }\n}'
    transport = httpx.MockTransport(lambda request: httpx.Response(403, text=body))
    with pytest.raises(CatalogError) as caught:
        list_models("ollama-cloud", env={"OLLAMA_API_KEY": "k"}, transport=transport)
    text = str(caught.value)
    assert "\n" not in text
    assert "403" in text and "Permission denied" in text


def test_anthropic_uses_its_own_headers() -> None:
    seen: list[httpx.Request] = []
    transport = _transport({"data": [{"id": "claude-sonnet-4-5"}]}, seen=seen)
    models = list_models("anthropic", env={"ANTHROPIC_API_KEY": "a"}, transport=transport)
    assert models == ["claude-sonnet-4-5"]
    assert seen[0].headers["x-api-key"] == "a"
    assert seen[0].headers["anthropic-version"] == "2023-06-01"


def test_gemini_live_keeps_only_the_live_models() -> None:
    payload = {
        "models": [
            {"name": "models/gemini-4-live", "supportedGenerationMethods": ["bidiGenerateContent"]},
            {"name": "models/gemini-4-pro", "supportedGenerationMethods": ["generateContent"]},
        ]
    }
    transport = _transport(payload)
    assert list_models("gemini-live", env={"GEMINI_API_KEY": "g"}, transport=transport) == [
        "gemini-4-live"
    ]
    assert list_models("gemini", env={"GEMINI_API_KEY": "g"}, transport=transport) == [
        "gemini-4-live",
        "gemini-4-pro",
    ]


def test_openai_realtime_keeps_the_realtime_models() -> None:
    payload = {
        "data": [{"id": "gpt-6"}, {"id": "gpt-realtime-3"}, {"id": "gpt-4o-realtime-preview"}]
    }
    models = list_models(
        "openai-realtime", env={"OPENAI_API_KEY": "o"}, transport=_transport(payload)
    )
    assert models == ["gpt-4o-realtime-preview", "gpt-realtime-3"]


def test_chatgpt_plan_offers_the_codex_default_model(monkeypatch: pytest.MonkeyPatch) -> None:
    # Without a Codex CLI the list is "default": Codex picks the model itself.
    monkeypatch.setattr(catalog_module, "find_codex", lambda: None)
    assert list_models("chatgpt", env={}) == ["default"]


def test_chatgpt_lists_the_codex_catalog_models(monkeypatch: pytest.MonkeyPatch) -> None:
    class Done:
        returncode = 0
        stdout = json.dumps(
            {
                "models": [
                    {"slug": "gpt-6.3-astra", "visibility": "list"},
                    {"slug": "gpt-reserve", "visibility": "hide"},
                    {"slug": "gpt-6-luna", "visibility": "list"},
                    {"nope": 1},
                ]
            }
        )

    seen: list[list[str]] = []

    def run(argv: list[str], timeout: float = 15) -> Done:
        seen.append(argv)
        return Done()

    monkeypatch.setattr(catalog_module, "find_codex", lambda: "/usr/local/bin/codex")
    monkeypatch.setattr(catalog_module, "_codex_run", run)
    assert list_models("chatgpt", env={}) == ["default", "gpt-6.3-astra", "gpt-6-luna"]
    assert seen == [["/usr/local/bin/codex", "debug", "models"]]


def test_chatgpt_unreadable_catalog_falls_back_to_default(monkeypatch: pytest.MonkeyPatch) -> None:
    class Done:
        returncode = 0
        stdout = "not json"

    monkeypatch.setattr(catalog_module, "find_codex", lambda: "/usr/local/bin/codex")
    monkeypatch.setattr(catalog_module, "_codex_run", lambda argv, timeout=15: Done())
    assert list_models("chatgpt", env={}) == ["default"]


def test_cli_json_lists_the_chatgpt_default(
    capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(catalog_module, "find_codex", lambda: None)
    assert main(["models", "--json", "--vendor", "chatgpt"]) == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["models"] == ["default"]
    assert payload.get("error") in (None, "")


def test_unknown_vendor_is_an_error() -> None:
    with pytest.raises(CatalogError, match="unknown vendor"):
        list_models("nope", env={})


def test_vendor_table_marks_which_keys_are_present() -> None:
    rows = {row["vendor"]: row for row in vendor_table({"OLLAMA_API_KEY": "k"})}
    assert rows["ollama-cloud"]["key"] == "set"
    assert rows["openai"]["key"] == "missing"
    assert rows["ollama"]["key"] == "none"
    assert rows["gemini-live"]["native"] is True


def test_cli_json_prints_the_vendor_table(capsys: pytest.CaptureFixture[str]) -> None:
    assert main(["models", "--json"]) == 0
    payload = json.loads(capsys.readouterr().out)
    vendors = {row["vendor"] for row in payload["vendors"]}
    assert {"ollama-cloud", "openai", "anthropic", "gemini-live"} <= vendors


def test_cli_json_vendor_error_is_still_json(capsys: pytest.CaptureFixture[str]) -> None:
    assert main(["models", "--json", "--vendor", "nope"]) == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["vendor"] == "nope"
    assert payload["models"] == []
    assert "unknown vendor" in payload["error"]


def test_every_first_model_key_vendor_is_in_the_settings_picker() -> None:
    from opendive import first_model

    rows = {row["vendor"]: row for row in vendor_table({})}
    for vendor, env_name in first_model.KEY_ENV.items():
        assert vendor in rows
        assert rows[vendor]["key_env"] == env_name
        assert rows[vendor]["key"] == "missing"
    # The benchmark's bundled providers are real catalog vendors too.
    for vendor in first_model.load_bench()[1]:
        assert vendor in rows
