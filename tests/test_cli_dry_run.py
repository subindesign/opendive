"""M2: the dry-run CLI against the scripted provider, pinned to golden output."""

from __future__ import annotations

import json
from pathlib import Path

import pytest
from opendive import config
from opendive.cli import main

GOLDEN = Path(__file__).resolve().parent / "golden"


@pytest.fixture
def isolated(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """No user config, no repo config, telemetry in a temp runs dir."""
    monkeypatch.setattr(config, "user_config_path", lambda: tmp_path / "config.toml")
    monkeypatch.setattr(config, "cwd_config_path", lambda: tmp_path / "opendive.toml")
    monkeypatch.setenv("OPENDIVE_RUNS_DIR", str(tmp_path / "runs"))
    return tmp_path


def test_fake_script_dry_run_matches_golden(
    isolated: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    code = main(["run", "--text", "search for X", "--provider", "fake:script", "--no-screen"])
    assert code == 0
    out = capsys.readouterr().out
    assert out == (GOLDEN / "fake_script_dry_run.txt").read_text(encoding="utf-8")
    runs = list((isolated / "runs").glob("run-*.jsonl"))
    assert len(runs) == 1


def test_fake_bad_dry_run_matches_golden(
    isolated: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    code = main(["run", "--text", "check", "--provider", "fake:bad", "--no-screen"])
    assert code == 0
    assert capsys.readouterr().out == (GOLDEN / "fake_bad_dry_run.txt").read_text(encoding="utf-8")


def test_endless_stops_at_max_turns(isolated: Path, capsys: pytest.CaptureFixture[str]) -> None:
    code = main(
        ["run", "--text", "loop", "--provider", "fake:endless", "--max-turns", "3", "--no-screen"]
    )
    assert code == 0
    out = capsys.readouterr().out
    assert "stop: max_turns · turns: 3 · commands: 3 · rejected: 0" in out


def test_live_refuses_when_the_gate_or_permission_is_missing(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    from opendive import cli

    def fake_make_live(
        mode: str = "drive",
        decider: object = None,
        *,
        privacy_app: str | None = None,
        privacy_box: tuple[int, int, int, int] | None = None,
    ) -> str:
        del mode, decider, privacy_app, privacy_box
        return "Accessibility permission is missing"

    monkeypatch.setattr(cli, "make_live", fake_make_live)
    assert main(["run", "--text", "x", "--live", "--no-screen"]) == 2
    assert "Accessibility permission is missing" in capsys.readouterr().err


def test_replay_prints_the_table(isolated: Path, capsys: pytest.CaptureFixture[str]) -> None:
    assert main(["run", "--text", "search for X", "--provider", "fake:script", "--no-screen"]) == 0
    capsys.readouterr()
    assert main(["replay"]) == 0
    lines = capsys.readouterr().out.splitlines()
    assert lines[0].startswith("run run-")
    assert "stop done" in lines[0] and "turns 2" in lines[0]
    assert "transport" in lines[1]
    assert len(lines) == 4  # header + title + two turns
    assert lines[2].split()[0] == "1"
    assert lines[3].split()[0] == "2"


def test_replay_without_runs_exits_1(isolated: Path, capsys: pytest.CaptureFixture[str]) -> None:
    assert main(["replay"]) == 1
    assert "no runs" in capsys.readouterr().err


def test_history_lists_runs_and_prints_json(
    isolated: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    assert main(["run", "--text", "search for X", "--provider", "fake:script", "--no-screen"]) == 0
    capsys.readouterr()
    assert main(["history"]) == 0
    lines = capsys.readouterr().out.splitlines()
    assert lines[0].split() == ["time", "id", "stop", "turns", "commands", "rejected", "task"]
    assert "search for X" in lines[1]
    assert "done" in lines[1]
    assert "run-" in lines[1]

    assert main(["history", "--json", "--limit", "1"]) == 0
    payload = json.loads(capsys.readouterr().out)
    runs = payload["runs"]
    assert len(runs) == 1
    assert runs[0]["task"] == "search for X"
    assert runs[0]["stop"] == "done"
    assert runs[0]["turns"] == 2
    assert runs[0]["commands"] > 0

    other = isolated / "other-runs"
    assert main(["history", "--runs-dir", str(other)]) == 0
    assert "no runs" in capsys.readouterr().err


def test_host_app_names_the_terminal(monkeypatch: pytest.MonkeyPatch) -> None:
    from opendive.macos import host_app

    monkeypatch.setenv("TERM_PROGRAM", "Apple_Terminal")
    assert host_app() == "Terminal.app"
    monkeypatch.delenv("TERM_PROGRAM")
    assert host_app() == "your terminal app"
