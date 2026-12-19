"""Redaction upgrade: URL credentials, remembered env values, long tokens."""

from __future__ import annotations

import pytest
from opendive import redact


def test_url_credentials_are_scrubbed_but_the_host_stays() -> None:
    out = redact.scrub("proxy failed: http://alice:s3cret@proxy.local:8080/path")
    assert "s3cret" not in out
    assert out == "proxy failed: http://***@proxy.local:8080/path"


def test_remembered_env_value_is_scrubbed(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("OPENDIVE_TEST_SECRET", "hunter2-long-value")
    redact.remember_env("OPENDIVE_TEST_SECRET")
    assert "hunter2-long-value" not in redact.scrub("echo got hunter2-long-value back")


def test_a_long_mixed_case_token_is_scrubbed() -> None:
    token = "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7cD0fG"  # gitleaks:allow (fake test token)
    assert redact.scrub(f"key {token}") == "key ***"
    # a path-like run with no mixed case is left alone
    assert redact.scrub("/usr/local/share/application-data") == (
        "/usr/local/share/application-data"
    )


def test_error_text_is_scrubbed_and_cut() -> None:
    out = redact.error_text(RuntimeError("failed sk-ant-" + "a" * 24 + " tail"), limit=12)
    assert "sk-ant" not in out
    assert len(out) <= 16


def test_redact_provider_text_scrubs_extra_values() -> None:
    out = redact.redact_provider_text("echo my-own-key-value here", extra=("my-own-key-value",))
    assert out == "echo *** here"


def test_an_authorization_scheme_keeps_its_word_and_loses_the_token() -> None:
    out = redact.scrub("Authorization: Token abcdef123456")
    assert out == "Authorization: Token ***"
    unknown = redact.scrub("authorization: WeirdScheme9 abcdef123456")
    assert "abcdef123456" not in unknown and "WeirdScheme9" not in unknown
    assert unknown == "authorization: ***"


def test_signed_url_query_values_are_scrubbed() -> None:
    out = redact.scrub("https://x.blob.core.windows.net/f?sv=2022&sig=AbCdEf123456%2Fxyz")
    assert "sig=AbCdEf123456" not in out
    assert out.endswith("sig=***")


def test_support_ids_are_kept_while_a_key_is_scrubbed() -> None:
    kept = "request failed: req_a1b2c3d4e5f6g7h8i9j0"
    assert redact.scrub(kept) == kept
    key = "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7cD0fG"  # gitleaks:allow (fake test token)
    assert redact.scrub(f"echo {key}") == "echo ***"


def test_proxy_passwords_are_scrubbed_outside_a_url(monkeypatch: pytest.MonkeyPatch) -> None:
    import urllib.request

    monkeypatch.setattr(
        urllib.request,
        "getproxies",
        lambda: {"https": "http://alice:pr0xy%2Fpass@proxy.local:8080"},
    )
    out = redact.scrub("connect failed with password pr0xy/pass quoted")
    assert "pr0xy/pass" not in out
    assert "pr0xy%2Fpass" not in out
