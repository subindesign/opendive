"""M4: the safety gate through the binding — the shared gate case table."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest
from opendive import _core
from opendive.safety import gate

GATE_CASES = (
    Path(__file__).resolve().parent.parent
    / "crates"
    / "opendive-core"
    / "tests"
    / "cases"
    / "gate_cases.json"
)
CASES: list[dict[str, Any]] = json.loads(GATE_CASES.read_text(encoding="utf-8"))["cases"]


@pytest.mark.parametrize("case", CASES, ids=[case["line"][:40] for case in CASES])
def test_shared_gate_table(case: dict[str, Any]) -> None:
    line = _core.parse_line(case["line"])
    assert line.command is not None
    verdict = gate.check(
        line.command,
        target_name=case.get("target"),
        risk_score=case.get("risk_score"),
        context=case.get("context"),
    )
    assert verdict.action == case["expect"]
    assert verdict.code == case["code"]
    assert verdict.wants_risk == case["wants_risk"]


def test_gate_is_available() -> None:
    assert gate.available()


def test_risk_threshold_is_exposed() -> None:
    assert pytest.approx(0.6) == _core.RISK_THRESHOLD


def test_events_and_plan_agree() -> None:
    line = _core.parse_line("click 10 20")
    assert line.command is not None
    plan = line.command.plan
    assert [event.kind for event in plan] == ["mouse_move", "mouse_down", "mouse_up"]
    assert plan[0].args == {"x": 10, "y": 20}
    assert plan[1].args == {"button": "left"}
    assert line.command.events == ["mouse.move 10 20", "mouse.down left", "mouse.up left"]
