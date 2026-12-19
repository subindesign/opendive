"""B8: data directory 0700, sensitive files 0600 (even when pre-existing)."""

from __future__ import annotations

import json
import os
import stat
from pathlib import Path

import pytest
from opendive import app_notes, audit, config, memory, permissions
from opendive.brain.report import JsonReporter
from opendive.capture import Frame
from opendive.routines import RoutineStore
from opendive.tasks import TaskStore
from opendive.telemetry import Telemetry, new_run_path


def _mode(path: Path) -> int:
    return stat.S_IMODE(os.stat(path).st_mode)


def _loose_dir(path: Path) -> Path:
    path.mkdir(parents=True, exist_ok=True)
    path.chmod(0o755)
    return path


def _loose_file(path: Path) -> Path:
    path.write_text("x", encoding="utf-8")
    path.chmod(0o644)
    return path


def test_helpers_restrict_existing_directory_and_file(tmp_path: Path) -> None:
    folder = _loose_dir(tmp_path / "dot")
    assert _mode(permissions.ensure_dir(folder)) == 0o700
    assert _mode(folder) == 0o700
    target = _loose_file(folder / "secret.txt")
    permissions.write_private(target, "hello")
    assert _mode(target) == 0o600
    permissions.append_private(target, "world")
    assert _mode(target) == 0o600
    assert target.read_text(encoding="utf-8") == "helloworld"
    other = folder / "empty.db"
    permissions.open_private(other)
    assert _mode(other) == 0o600


def test_config_creates_and_restricts_the_data_dir(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    data_dir = tmp_path / "dot-opendive"
    data_dir.mkdir()
    data_dir.chmod(0o755)
    monkeypatch.setenv("OPENDIVE_DATA_DIR", str(data_dir))
    monkeypatch.setattr(config, "user_config_path", lambda: tmp_path / "config.toml")
    monkeypatch.setattr(config, "cwd_config_path", lambda: tmp_path / "opendive.toml")
    cfg = config.load_config({})
    assert cfg.data_dir == data_dir
    assert _mode(data_dir) == 0o700


def test_audit_writes_a_private_file(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    folder = _loose_dir(tmp_path / "audit-dir")
    path = _loose_file(folder / "audit.jsonl")
    monkeypatch.setenv("OPENDIVE_AUDIT_LOG", str(path))
    audit.audit("command", line="click 10 20")
    assert _mode(path) == 0o600
    assert _mode(folder) == 0o700


def test_telemetry_runs_and_frames_are_private(tmp_path: Path) -> None:
    runs_dir = _loose_dir(tmp_path / "runs")
    path = new_run_path(runs_dir)
    telemetry = Telemetry(path, run=path.stem, task="scroll down")
    telemetry.turn(turn=1, clocks={}, lines=[{"kind": "command", "line": "scroll down"}])
    telemetry.finish(turns=1, stop="done")
    assert _mode(path) == 0o600
    assert _mode(runs_dir) == 0o700

    frames_dir = _loose_dir(tmp_path / "frames")
    reporter = JsonReporter(lambda _: None, frames_dir=frames_dir)
    reporter.frame(1, Frame(jpeg=b"jpeg", width=8, height=8, captured_at=0.0))
    frame = frames_dir / "turn-1.jpg"
    assert _mode(frame) == 0o600
    assert _mode(frames_dir) == 0o700


def test_notes_routines_tasks_and_memory_are_private(tmp_path: Path) -> None:
    folder = _loose_dir(tmp_path / "dot-opendive")

    notes = _loose_file(folder / "app_notes.json")
    app_notes.save({"Mail": "sign as Sam"}, notes)
    assert _mode(notes) == 0o600

    routines_path = _loose_file(folder / "routines.json")
    RoutineStore(routines_path).save({})
    assert _mode(routines_path) == 0o600
    assert json.loads(routines_path.read_text(encoding="utf-8")) == {}

    db = folder / "tasks.db"
    db.touch()
    db.chmod(0o644)
    store = TaskStore(db)
    try:
        store.add("write the report")
    finally:
        store.close()
    assert _mode(db) == 0o600

    mem = _loose_file(folder / "memory.txt")
    memory.save("prefers dark mode", mem)
    assert _mode(mem) == 0o600
    assert _mode(folder) == 0o700
