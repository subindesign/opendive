"""Shared test setup: the audit log never touches the real ~/.opendive file."""

from __future__ import annotations

from pathlib import Path

import pytest


@pytest.fixture(autouse=True)
def _audit_log_in_tmp(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("OPENDIVE_AUDIT_LOG", str(tmp_path / "audit.jsonl"))
