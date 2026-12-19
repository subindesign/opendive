"""V2.3: update check against the release feed."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path

import httpx
import pytest
from opendive import __version__, cli, update
from opendive.update import (
    UpdateError,
    check_update,
    download_asset,
    fetch_checksum,
    is_newer,
    latest_release,
    parse_version,
    sha256_of,
)

RELEASE_PAYLOAD = {
    "tag_name": "v9.9.9",
    "html_url": "https://github.com/subindesign/opendive/releases/tag/v9.9.9",
    "body": "notes",
    "assets": [{"name": "OpenDive-9.9.9.dmg", "browser_download_url": "https://example.com/d.dmg"}],
}


def test_parse_version_and_is_newer() -> None:
    assert parse_version("v0.2.1") == (0, 2, 1)
    assert parse_version("1.0") == (1, 0)
    assert is_newer("0.2.1", "0.2.0")
    assert not is_newer("0.2.0", "0.2.0")
    assert not is_newer("0.1.9", "0.2.0")


def test_latest_release_reads_the_dmg_asset() -> None:
    payload = {
        "tag_name": "v0.3.0",
        "html_url": "https://github.com/subindesign/opendive/releases/tag/v0.3.0",
        "body": "notes",
        "assets": [
            {"name": "OpenDive-0.3.0.dmg", "browser_download_url": "https://example.com/d.dmg"}
        ],
    }
    release = latest_release(httpx.MockTransport(lambda request: httpx.Response(200, json=payload)))
    assert release.version == "0.3.0"
    assert release.asset_name == "OpenDive-0.3.0.dmg"
    assert release.asset_url == "https://example.com/d.dmg"


def test_latest_release_404_is_an_update_error() -> None:
    with pytest.raises(UpdateError, match="no release"):
        latest_release(httpx.MockTransport(lambda request: httpx.Response(404, json={})))


def test_sha256_of() -> None:
    assert len(sha256_of(b"opendive")) == 64


def test_download_asset_verifies_the_published_sha256(tmp_path: Path) -> None:
    payload = b"dmg-bytes"
    good = hashlib.sha256(payload).hexdigest()
    routes = {
        "https://example.com/OpenDive-0.3.0.dmg": httpx.Response(200, content=payload),
        "https://example.com/OpenDive-0.3.0.dmg.sha256": httpx.Response(
            200, text=f"{good}  OpenDive-0.3.0.dmg\n"
        ),
    }
    transport = httpx.MockTransport(lambda request: routes[str(request.url)])
    dest = tmp_path / "OpenDive-0.3.0.dmg"
    digest = download_asset("https://example.com/OpenDive-0.3.0.dmg", dest, transport=transport)
    assert digest == good
    assert dest.read_bytes() == payload


def test_download_asset_refuses_a_bad_checksum(tmp_path: Path) -> None:
    payload = b"dmg-bytes"
    routes = {
        "https://example.com/OpenDive-0.3.0.dmg": httpx.Response(200, content=payload),
        "https://example.com/OpenDive-0.3.0.dmg.sha256": httpx.Response(
            200, text="0" * 64 + "  OpenDive-0.3.0.dmg\n"
        ),
    }
    transport = httpx.MockTransport(lambda request: routes[str(request.url)])
    dest = tmp_path / "OpenDive-0.3.0.dmg"
    with pytest.raises(UpdateError, match="sha256 mismatch"):
        download_asset("https://example.com/OpenDive-0.3.0.dmg", dest, transport=transport)
    assert not dest.exists(), "a bad download is removed"


def test_fetch_checksum_is_none_when_the_release_has_no_sha256() -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(404))
    assert fetch_checksum("https://example.com/x.dmg", transport) is None


def test_check_update_reports_a_newer_release() -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(200, json=RELEASE_PAYLOAD))
    payload = check_update("0.1.0", transport)
    assert payload["current"] == "0.1.0"
    assert payload["latest"] == "9.9.9"
    assert payload["update_available"] is True
    assert payload["asset_name"] == "OpenDive-9.9.9.dmg"
    assert str(payload["url"]).endswith("/v9.9.9")
    assert payload["error"] is None


def test_check_update_is_false_when_already_latest() -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(200, json=RELEASE_PAYLOAD))
    payload = check_update("9.9.9", transport)
    assert payload["update_available"] is False
    assert payload["latest"] == "9.9.9"
    assert payload["error"] is None


def test_check_update_fails_closed_on_a_broken_feed() -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(404, json={}))
    payload = check_update("0.1.0", transport)
    assert payload["update_available"] is False
    assert payload["latest"] is None
    assert isinstance(payload["error"], str)
    assert "no release" in payload["error"]


def test_update_json_flag_prints_one_object(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(200, json=RELEASE_PAYLOAD))
    monkeypatch.setattr(update, "latest_release", lambda *a, **k: latest_release(transport))
    code = cli.main(["update", "--check", "--json"])
    assert code == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["current"] == __version__
    assert payload["latest"] == "9.9.9"
    assert payload["update_available"] is True


def test_update_json_flag_exits_2_when_the_feed_is_unreachable(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    def broken(*args: object, **kwargs: object) -> object:
        raise UpdateError("could not reach the release feed: offline")

    monkeypatch.setattr(update, "latest_release", broken)
    code = cli.main(["update", "--check", "--json"])
    assert code == 2
    payload = json.loads(capsys.readouterr().out)
    assert payload["update_available"] is False
    assert "offline" in payload["error"]
