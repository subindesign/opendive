"""Extra redaction coverage: key shapes, auth schemes, signed URLs, tokens, remembered values."""

from __future__ import annotations

import urllib.request

import pytest
from opendive import redact


@pytest.fixture(autouse=True)
def _isolated_secret_state(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(redact, "_extra_envs", set())
    monkeypatch.setattr(redact, "_SECRET_VALUES", set())


def test_provider_key_shapes_are_scrubbed_but_short_ones_stay() -> None:
    assert redact.scrub("key sk-ant-" + "a" * 24 + " here") == "key *** here"
    assert redact.scrub("sk-12345678") == "***"
    assert redact.scrub("sk-1234567") == "sk-1234567"
    assert redact.scrub("ghp_" + "a" * 30) == "***"
    assert redact.scrub("ghp_abc") == "ghp_abc"
    assert redact.scrub("xoxb-12345678") == "***"
    assert redact.scrub("vck_" + "A" * 20) == "***"
    assert redact.scrub("AIza" + "x" * 35) == "***"
    jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"  # gitleaks:allow (fake test token)
    assert redact.scrub(f"token {jwt}") == "token ***"
    assert redact.scrub("plain text with no secrets") == "plain text with no secrets"


@pytest.mark.parametrize(
    "scheme",
    [
        "Bearer",
        "Basic",
        "Token",
        "ApiKey",
        "API-Key",
        "OAuth",
        "Digest",
        "Negotiate",
        "Hawk",
        "Mutual",
        "HOBA",
        "MAC",
        "HMAC",
        "AWS4-HMAC-SHA256",
        "SCRAM-SHA-256",
    ],
)
def test_authorization_schemes_keep_known_words_and_scrub_tokens(scheme: str) -> None:
    assert redact.scrub(f"Authorization: {scheme} hunter2secret") == f"Authorization: {scheme} ***"
    assert redact.scrub(f"authorization: {scheme} hunter2secret") == f"authorization: {scheme} ***"


def test_unknown_authorization_schemes_lose_the_whole_value() -> None:
    out = redact.scrub("Authorization: WeirdScheme hunter2secret")
    assert out == "Authorization: ***"
    assert "WeirdScheme" not in out and "hunter2secret" not in out


def test_signed_url_and_query_secrets_are_scrubbed() -> None:
    cases = [
        ("https://x/a?key=hunter2secret", "https://x/a?key=***"),
        ("https://x/a?sig=hunter2secret", "https://x/a?sig=***"),
        ("https://x/a?X-Amz-Signature=hunter2secret", "https://x/a?X-Amz-Signature=***"),
        ("https://x/a?X-Goog-Signature=hunter2secret", "https://x/a?X-Goog-Signature=***"),
        ("https://x/a?X-Amz-Credential=hunter2secret", "https://x/a?X-Amz-Credential=***"),
        ("Signature=hunter2secret", "Signature=***"),
        ("AccountKey=hunter2secret", "AccountKey=***"),
        ("SharedAccessKey=hunter2secret", "SharedAccessKey=***"),
        ("https://example.com/path?q=1", "https://example.com/path?q=1"),
    ]
    for text, expected in cases:
        assert redact.scrub(text) == expected, text


def test_api_key_labels_and_json_fields_are_scrubbed() -> None:
    assert redact.scrub("api_key=hunter2secret") == "***"
    assert redact.scrub("password=hunter2secret") == "***"
    assert redact.scrub("token=hunter2secret") == "***"
    assert redact.scrub("secret=hunter2secret") == "***"
    assert redact.scrub('"api_key": "hunter2secret"') == '"api_key": "***"'
    for header in ("x-api-key: hunter2secret", "x-goog-api-key: hunter2secret"):
        out = redact.scrub(header)
        assert "hunter2secret" not in out and "***" in out


def test_url_credentials_are_scrubbed_but_hosts_stay() -> None:
    assert (
        redact.scrub("ftp://bob:hunter2secret@files.example.com/a")
        == "ftp://***@files.example.com/a"
    )
    out = redact.scrub(
        "one http://ann:hunter2secret@a.local/x two https://ben:hunter2secret@b.local/y"
    )
    assert out == "one http://***@a.local/x two https://***@b.local/y"
    assert redact.scrub("ftp://host/path") == "ftp://host/path"


def test_long_tokens_are_scrubbed_while_ids_and_paths_are_kept() -> None:
    token = "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7cD0fG"  # gitleaks:allow (fake test token)
    assert redact.scrub(f"key {token}") == "key ***"
    assert redact.scrub(token) == "***"
    assert redact.scrub_long_tokens("short_token") == "short_token"
    uuid = "550e8400-e29b-41d4-a716-446655440000"
    assert redact.scrub(uuid) == uuid
    model = "ollama-cloud:deepseek-v4.1-flash:1214"
    assert redact.scrub(model) == model
    for path in (
        "/opt/homebrew/lib/python3.12/site-packages",
        "src/opendive/brain/stream_guard.py",
    ):
        assert redact.scrub(path) == path
    assert redact.scrub("abcd1234********efgh5678") == "***"
    assert redact.scrub("Ab3dE6gH9jK2mN5pQ8sT1+Q==") == "***"


@pytest.mark.parametrize(
    "text",
    [
        "req_a1b2c3d4e5f6g7h8i9j0",
        "gen-AbCdEf1234567890",
        "request id: abcdef1234567890",
        "cf-ray: 1234567890abcdef",
        "trace id: abcdef1234567890",
    ],
)
def test_support_and_trace_ids_are_kept(text: str) -> None:
    assert redact.scrub(text) == text
    assert redact.scrub_long_tokens(text) == text


def test_remember_value_and_env_names_scrub_configured_secrets(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    redact.remember_value("short")
    assert "short" not in redact.configured_secrets()
    assert redact.scrub("echo short") == "echo short"
    redact.remember_value("remembered-secret-value")
    assert "remembered-secret-value" in redact.configured_secrets()
    assert redact.scrub("echo remembered-secret-value back") == "echo *** back"

    monkeypatch.setenv("OPENDIVE_TEST_TOKEN", "env-token-value-123")
    assert "env-token-value-123" in redact.configured_secrets()
    redact.remember_env("OPENDIVE_TEST_TOKEN")
    assert redact.scrub("got env-token-value-123") == "got ***"
    redact.remember_env("")

    monkeypatch.setenv("OPENDIVE_TEST_API_KEY", "api-key-env-value-456")
    assert redact.scrub("got api-key-env-value-456") == "got ***"

    monkeypatch.setenv("OPENDIVE_TEST_SECRET", "a-much-longer-secret-value")
    monkeypatch.setenv("OPENDIVE_TEST_KEY", "short-key-val")
    values = redact.configured_secrets()
    assert values.index("a-much-longer-secret-value") < values.index("short-key-val")


def test_redact_extra_values_and_empty_inputs() -> None:
    assert redact.redact_provider_text("abc1234 xyz", extra=("abc1234",)) == "abc1234 xyz"
    assert (
        redact.redact_provider_text("long-extra-value xyz", extra=("long-extra-value",))
        == "*** xyz"
    )
    assert redact.redact("") == ""
    assert redact.scrub("") == ""
    assert redact.redact("   ") == "   "
    assert redact.scrub_long_tokens("") == ""


def test_redact_truncates_at_max_scan() -> None:
    long_text = "a" * (redact.MAX_SCAN + 5000)
    out = redact.redact(long_text)
    assert len(out) == redact.MAX_SCAN
    assert out == "a" * redact.MAX_SCAN
    assert len(redact.scrub(long_text)) == redact.MAX_SCAN


def test_error_text_scrubs_secrets_and_truncates() -> None:
    secret = "sk-ant-" + "c" * 24
    out = redact.error_text(RuntimeError(f"{secret} " + "z" * 400), limit=50)
    assert len(out) == 50
    assert secret not in out
    assert out.startswith("*** ")
    assert redact.error_text(RuntimeError("plain error"), limit=100) == "plain error"
    assert len(redact.error_text(RuntimeError("x" * 500))) == 300


def test_proxy_passwords_returns_raw_and_decoded_and_scrubs_them(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        urllib.request,
        "getproxies",
        lambda: {
            "https": "http://alice:p%40ss%2Fword@proxy.local:8080",
            "http": "http://plain.host:3128",
        },
    )
    assert redact.proxy_passwords() == ["p%40ss%2Fword", "p@ss/word"]
    assert redact.scrub("failed with p@ss/word") == "failed with ***"
    assert redact.scrub("failed with p%40ss%2Fword") == "failed with ***"

    def broken() -> dict[str, str]:
        raise RuntimeError("no proxy registry")

    monkeypatch.setattr(urllib.request, "getproxies", broken)
    assert redact.proxy_passwords() == []
