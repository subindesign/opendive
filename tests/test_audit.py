"""Audit log: every command line an agent tried lands in audit.jsonl (offline)."""

from __future__ import annotations

import json
from pathlib import Path

import pytest
from opendive.audit import audit
from opendive.brain.loop import run_task
from opendive.live import FakeLiveModel, LiveSession, ToolCall
from opendive.providers.fake import FakeProvider


def _records(path: Path) -> list[dict[str, object]]:
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def test_audit_appends_a_json_line(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = tmp_path / "audit.jsonl"
    monkeypatch.setenv("OPENDIVE_AUDIT_LOG", str(path))
    audit("command", source="test", line="click 10 20", ran=True)
    rows = _records(path)
    assert len(rows) == 1
    assert rows[0]["event"] == "command"
    assert rows[0]["line"] == "click 10 20"
    assert rows[0]["ran"] is True
    assert "ts" in rows[0]


def test_audit_scrubs_credentials_in_task_line_said_text_and_note(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = tmp_path / "audit.jsonl"
    monkeypatch.setenv("OPENDIVE_AUDIT_LOG", str(path))
    secret = "sk-test1234567890abcdef"  # gitleaks:allow (fake test token)
    audit("command", line=f'type "{secret}"', said=f"key {secret}", note=f"n {secret}")
    audit("task", task=f"use {secret}", text=f"echo {secret}")
    rows = _records(path)
    raw = path.read_text()
    assert secret not in raw
    line = str(rows[0]["line"])
    assert line.endswith('"***"') and "***" in str(rows[0]["said"])
    assert "***" in str(rows[0]["note"])
    assert "***" in str(rows[1]["task"]) and "***" in str(rows[1]["text"])


@pytest.mark.asyncio
async def test_a_plan_run_audits_the_task_every_line_and_the_stop(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = tmp_path / "audit.jsonl"
    monkeypatch.setenv("OPENDIVE_AUDIT_LOG", str(path))
    provider = FakeProvider("fake:audit", ['click 10 20\ndone "ok"\n'])
    await run_task("t", provider=provider, emit=lambda _: None)
    rows = _records(path)
    assert any(r["event"] == "task" for r in rows)
    command_lines = [r["line"] for r in rows if r["event"] == "command"]
    assert "click 10 20" in command_lines
    assert 'done "ok"' in command_lines
    run_row = next(r for r in rows if r["event"] == "run")
    assert run_row["stop"] == "done"
    assert run_row["turns"] == 1


@pytest.mark.asyncio
async def test_a_rejected_line_is_audited(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = tmp_path / "audit.jsonl"
    monkeypatch.setenv("OPENDIVE_AUDIT_LOG", str(path))
    provider = FakeProvider("fake:audit", ["click 5\n", 'done "ok"\n'])
    await run_task("t", provider=provider, emit=lambda _: None)
    rows = _records(path)
    rejected = [r for r in rows if r["event"] == "command" and r.get("kind") == "rejected"]
    assert rejected
    assert rejected[0]["line"] == "click 5"


@pytest.mark.asyncio
async def test_a_live_act_is_audited(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = tmp_path / "audit.jsonl"
    monkeypatch.setenv("OPENDIVE_AUDIT_LOG", str(path))
    model = FakeLiveModel([ToolCall("c1", "act", {"command": "click 10 20"})])
    await LiveSession(model, out=lambda _: None).run()
    rows = [r for r in _records(path) if r["event"] == "command"]
    assert rows[-1]["source"] == "live"
    assert rows[-1]["line"] == "click 10 20"
    assert rows[-1]["ran"] is False
    assert str(rows[-1]["note"]).startswith("dry run")
