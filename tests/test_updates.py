"""App updater (`python -m opendive.updates`): check payloads and verified downloads.

Offline only: `httpx.MockTransport` stands in for GitHub, and the download
tests use tiny in-memory DMG stand-ins.
"""

from __future__ import annotations

import hashlib
import json
from collections.abc import Callable
from pathlib import Path

import httpx
import pytest
from opendive import updates
from opendive.update import UpdateError
from opendive.updates import Feed, FeedError, check, default_feed, download

DMG_URL = "https://github.com/subindesign/opendive/releases/download/v0.2.0/OpenDive-0.2.0.dmg"
CHECKSUM_URL = DMG_URL + ".sha256"
PAYLOAD = b"dmg-bytes"
GOOD = hashlib.sha256(PAYLOAD).hexdigest()


def release_payload(
    *,
    tag: str = "v0.2.0",
    size: int = 1234,
    digest: str | None = "sha256:" + GOOD,
    name: str = "OpenDive-0.2.0.dmg",
    url: str = DMG_URL,
    assets: list[dict[str, object]] | None = None,
) -> dict[str, object]:
    if assets is None:
        asset: dict[str, object] = {"name": name, "size": size, "browser_download_url": url}
        if digest is not None:
            asset["digest"] = digest
        assets = [asset]
    return {
        "tag_name": tag,
        "html_url": "https://github.com/subindesign/opendive/releases/tag/" + tag,
        "body": "notes",
        "assets": assets,
    }


def transport(routes: dict[str, httpx.Response]) -> httpx.MockTransport:
    def handler(request: httpx.Request) -> httpx.Response:
        return routes.get(str(request.url), httpx.Response(404, json={}))

    return httpx.MockTransport(handler)


def test_default_feed_is_github_over_https() -> None:
    feed = default_feed({})
    assert feed.releases_url.startswith("https://api.github.com/")
    assert feed.allowed == updates.GITHUB_HOSTS
    feed.check_url(DMG_URL)


def test_default_feed_loopback_override_and_refusal() -> None:
    feed = default_feed({"OPENDIVE_UPDATE_FEED": "http://127.0.0.1:8123"})
    assert feed.releases_url == "http://127.0.0.1:8123/api/releases/latest"
    assert feed.releases_page == "http://127.0.0.1:8123/releases"
    feed.check_url("http://127.0.0.1:8123/x.dmg")
    with pytest.raises(FeedError, match=r"must be http://127\.0\.0\.1:PORT"):
        default_feed({"OPENDIVE_UPDATE_FEED": "http://example.com:80"})
    with pytest.raises(FeedError, match=r"must be http://127\.0\.0\.1:PORT"):
        default_feed({"OPENDIVE_UPDATE_FEED": "http://127.0.0.1"})


def test_feed_refuses_a_non_github_url() -> None:
    with pytest.raises(FeedError, match="GitHub over HTTPS"):
        Feed().check_url("https://evil.example/OpenDive-0.2.0.dmg")
    with pytest.raises(FeedError, match="GitHub over HTTPS"):
        Feed().check_url("http://github.com/OpenDive-0.2.0.dmg")


def test_check_available_reports_version_size_and_digest() -> None:
    t = transport({updates.RELEASES_URL: httpx.Response(200, json=release_payload(size=4321))})
    out = check("0.1.0", transport=t)
    assert out["status"] == "available"
    assert out["version"] == "0.2.0"
    assert out["tag"] == "v0.2.0"
    assert out["releases_url"] == updates.RELEASES_PAGE
    assert out["notes_url"] == "https://github.com/subindesign/opendive/releases/tag/v0.2.0"
    assert out["error"] is None
    assert out["asset"] == {
        "name": "OpenDive-0.2.0.dmg",
        "size": 4321,
        "sha256": GOOD,
        "team_id": None,
    }


def test_check_up_to_date_and_never_a_downgrade() -> None:
    same = transport({updates.RELEASES_URL: httpx.Response(200, json=release_payload())})
    assert check("0.2.0", transport=same)["status"] == "up_to_date"
    older = transport(
        {updates.RELEASES_URL: httpx.Response(200, json=release_payload(tag="v0.1.0"))}
    )
    assert check("0.2.0", transport=older)["status"] == "up_to_date"


def test_check_feed_failures_are_plain_errors() -> None:
    not_found = transport({updates.RELEASES_URL: httpx.Response(404, json={})})
    out = check("0.1.0", transport=not_found)
    assert out["status"] == "error"
    assert isinstance(out["error"], str) and "no release" in out["error"]

    down = transport({updates.RELEASES_URL: httpx.Response(503, json={})})
    assert check("0.1.0", transport=down)["status"] == "error"


def test_check_refuses_releases_without_a_dmg_or_bad_urls() -> None:
    no_asset = transport(
        {updates.RELEASES_URL: httpx.Response(200, json=release_payload(assets=[]))}
    )
    out = check("0.1.0", transport=no_asset)
    assert out["status"] == "error" and "no DMG asset" in str(out["error"])

    evil = transport(
        {
            updates.RELEASES_URL: httpx.Response(
                200, json=release_payload(url="https://evil.example/OpenDive-0.2.0.dmg")
            )
        }
    )
    out = check("0.1.0", transport=evil)
    assert out["status"] == "error" and "GitHub over HTTPS" in str(out["error"])

    bad_name = transport(
        {updates.RELEASES_URL: httpx.Response(200, json=release_payload(name="../OpenDive.dmg"))}
    )
    assert check("0.1.0", transport=bad_name)["status"] == "error"


def test_check_refuses_a_malformed_version() -> None:
    bad = transport({updates.RELEASES_URL: httpx.Response(200, json=release_payload(tag="v1.2"))})
    out = check("0.1.0", transport=bad)
    assert out["status"] == "error" and "malformed version" in str(out["error"])


def test_download_uses_the_feed_digest_and_reports_progress(tmp_path: Path) -> None:
    t = transport(
        {
            updates.RELEASES_URL: httpx.Response(200, json=release_payload(size=len(PAYLOAD))),
            DMG_URL: httpx.Response(200, content=PAYLOAD),
        }
    )
    seen: list[tuple[int, int]] = []
    out = download("0.1.0", tmp_path, transport=t, progress=lambda d, tot: seen.append((d, tot)))
    assert out["status"] == "downloaded"
    dest = tmp_path / "OpenDive-0.2.0.dmg"
    assert out["path"] == str(dest)
    assert out["asset"] == {
        "name": "OpenDive-0.2.0.dmg",
        "size": len(PAYLOAD),
        "sha256": GOOD,
        "team_id": None,
    }
    assert dest.read_bytes() == PAYLOAD
    assert seen == [(len(PAYLOAD), len(PAYLOAD))]


def test_download_reads_the_published_sha256_asset(tmp_path: Path) -> None:
    t = transport(
        {
            updates.RELEASES_URL: httpx.Response(
                200, json=release_payload(digest=None, size=len(PAYLOAD))
            ),
            CHECKSUM_URL: httpx.Response(200, text=f"{GOOD}  OpenDive-0.2.0.dmg\n"),
            DMG_URL: httpx.Response(200, content=PAYLOAD),
        }
    )
    out = download("0.1.0", tmp_path, transport=t)
    assert out["status"] == "downloaded"
    assert (tmp_path / "OpenDive-0.2.0.dmg").read_bytes() == PAYLOAD


def test_download_refuses_when_no_checksum_is_published(tmp_path: Path) -> None:
    t = transport(
        {
            updates.RELEASES_URL: httpx.Response(
                200, json=release_payload(digest=None, size=len(PAYLOAD))
            ),
            DMG_URL: httpx.Response(200, content=PAYLOAD),
        }
    )
    out = download("0.1.0", tmp_path, transport=t)
    assert out["status"] == "error"
    assert "no SHA-256" in str(out["error"])
    assert not (tmp_path / "OpenDive-0.2.0.dmg").exists()


def test_download_refuses_a_bad_checksum_and_removes_the_file(tmp_path: Path) -> None:
    wrong = hashlib.sha256(b"something-else").hexdigest()
    t = transport(
        {
            updates.RELEASES_URL: httpx.Response(
                200, json=release_payload(digest="sha256:" + wrong, size=len(PAYLOAD))
            ),
            DMG_URL: httpx.Response(200, content=PAYLOAD),
        }
    )
    out = download("0.1.0", tmp_path, transport=t)
    assert out["status"] == "error"
    assert "sha256 mismatch" in str(out["error"])
    assert not (tmp_path / "OpenDive-0.2.0.dmg").exists()


def test_download_caps_the_size_and_cleans_up(tmp_path: Path) -> None:
    t = transport(
        {
            updates.RELEASES_URL: httpx.Response(200, json=release_payload(size=len(PAYLOAD))),
            DMG_URL: httpx.Response(200, content=PAYLOAD),
        }
    )
    out = download("0.1.0", tmp_path, transport=t, max_bytes=2)
    assert out["status"] == "error"
    assert not (tmp_path / "OpenDive-0.2.0.dmg").exists()


def test_download_passes_an_http_error_through(tmp_path: Path) -> None:
    t = transport(
        {
            updates.RELEASES_URL: httpx.Response(200, json=release_payload(size=len(PAYLOAD))),
            DMG_URL: httpx.Response(500, content=b""),
        }
    )
    out = download("0.1.0", tmp_path, transport=t)
    assert out["status"] == "error" and "HTTP 500" in str(out["error"])


def test_download_inherits_check_errors(tmp_path: Path) -> None:
    t = transport({updates.RELEASES_URL: httpx.Response(404, json={})})
    out = download("0.1.0", tmp_path, transport=t)
    assert out["status"] == "error" and "no release" in str(out["error"])


def test_cli_check_prints_one_json_object(
    capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(
        updates, "check", lambda current, feed=None: {"status": "available", "current": current}
    )
    assert updates.main(["check", "--json", "--current", "0.1.0"]) == 0
    out = capsys.readouterr().out.strip().splitlines()
    assert json.loads(out[-1]) == {"status": "available", "current": "0.1.0"}

    monkeypatch.setattr(
        updates, "check", lambda current, feed=None: {"status": "error", "current": current}
    )
    assert updates.main(["check", "--json", "--current", "0.1.0"]) == 2


def test_cli_download_emits_progress_on_stderr(
    capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    def fake_download(
        current: str,
        to_dir: str,
        *,
        feed: Feed | None = None,
        progress: Callable[[int, int], None] | None = None,
    ) -> dict[str, object]:
        del feed, to_dir
        assert progress is not None
        progress(5, 10)
        progress(10, 10)
        return {"status": "downloaded", "current": current, "path": str(tmp_path / "x.dmg")}

    monkeypatch.setattr(updates, "download", fake_download)
    assert (
        updates.main(
            ["download", "--json", "--progress", "--current", "0.1.0", "--to", str(tmp_path)]
        )
        == 0
    )
    captured = capsys.readouterr()
    lines = [json.loads(line) for line in captured.err.strip().splitlines()]
    assert lines == [{"progress": 5, "total": 10}, {"progress": 10, "total": 10}]
    assert json.loads(captured.out.strip())["status"] == "downloaded"


def test_cli_reports_a_bad_feed_override(
    capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("OPENDIVE_UPDATE_FEED", "https://example.com")
    assert updates.main(["check", "--json", "--current", "0.1.0"]) == 2
    assert json.loads(capsys.readouterr().out.strip())["status"] == "error"


def test_update_error_still_exported() -> None:
    assert issubclass(FeedError, UpdateError)
