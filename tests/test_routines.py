"""P9 routines: portable steps, the JSON store, `run <name>` matching and replay."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from pathlib import Path

import pytest
from opendive import ax, cli, routines
from opendive.ax import Element
from opendive.brain.loop import run_task
from opendive.capture import Frame
from opendive.providers.base import Message
from opendive.providers.fake import FakeProvider
from opendive.routines import Routine, RoutineStore, Step, match_name, plan_step


def make_elements() -> list[Element]:
    return [
        Element(1, "AXButton", "Inbox", 10, 20, 100, 40),
        Element(2, "AXSearchField", "Search", 200, 20, 300, 40),
    ]


class OneFrame:
    def grab(self) -> Frame:
        return Frame(jpeg=b"jpg", width=1280, height=800, captured_at=0.0)

    def close(self) -> None:
        return None


class ModelNotCalled(FakeProvider):
    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        raise AssertionError("the model must not be called for a routine replay")
        yield ""  # pragma: no cover


def test_routine_round_trips_through_payload() -> None:
    routine = Routine(
        "check my inbox",
        "Mail",
        (
            Step("press", "AXButton", "Inbox"),
            Step("type", "AXSearchField", "Search", 2),
            Step("plan"),
        ),
    )
    assert Routine.read(routine.payload()) == routine
    assert Step.read({"action": "plan"}, "x") == Step("plan")


@pytest.mark.parametrize(
    "bad",
    [
        {"request": "x", "target": "Mail", "steps": []},
        {"request": "x", "target": "Mail", "steps": [{"action": "plan"}], "extra": 1},
        {"request": "x", "target": "Mail", "steps": ["plan"]},
        {
            "request": "x",
            "target": "Mail",
            "steps": [{"action": "click", "role": "AXButton", "label": "OK"}],
        },
        {
            "request": "x",
            "target": "Mail",
            "steps": [{"action": "press", "role": "AXBanana", "label": "OK"}],
        },
        {
            "request": "x",
            "target": "Mail",
            "steps": [{"action": "press", "role": "AXButton", "label": ""}],
        },
        {
            "request": "x",
            "target": "Mail",
            "steps": [{"action": "press", "role": "AXButton", "label": "OK", "word": 1}],
        },
        {
            "request": "one two",
            "target": "Mail",
            "steps": [{"action": "type", "role": "AXButton", "label": "Send", "word": 1}],
        },
        {
            "request": "one two",
            "target": "Mail",
            "steps": [{"action": "type", "role": "AXSearchField", "label": "Search", "word": 9}],
        },
        {
            "request": "api_key=abcdef",
            "target": "Mail",
            "steps": [{"action": "plan"}],
        },
    ],
)
def test_routine_read_refuses_bad_payloads(bad: dict[str, object]) -> None:
    with pytest.raises(ValueError):
        Routine.read(bad)


def test_routine_limits_step_count() -> None:
    steps = [{"action": "plan"}] * (routines.MAX_STEPS + 1)
    with pytest.raises(ValueError):
        Routine.read({"request": "x", "target": "Mail", "steps": steps})


def test_routine_store_round_trip(tmp_path: Path) -> None:
    store = RoutineStore(tmp_path / "routines.json")
    routine = Routine("check my inbox", "Mail", (Step("press", "AXButton", "Inbox"),))
    store.add("Check Mail", routine)
    assert store.get("check mail") == routine
    assert list(store.load()) == ["check mail"]
    assert store.remove("CHECK MAIL")
    assert store.get("check mail") is None
    assert not store.remove("check mail")


def test_routine_store_fails_loud_on_a_corrupt_file(tmp_path: Path) -> None:
    path = tmp_path / "routines.json"
    path.write_text("{not json", encoding="utf-8")
    with pytest.raises(ValueError):
        RoutineStore(path).load()


def test_match_name_only_for_run_requests() -> None:
    routine = Routine("check my inbox", "Mail", (Step("press", "AXButton", "Inbox"),))
    catalog = {"check mail": routine}
    assert match_name(catalog, "run check mail") is routine
    assert match_name(catalog, "Run  Check Mail.") is routine
    assert match_name(catalog, "check mail") is None
    assert match_name(catalog, "run something else") is None


def test_catalog_reads_a_client_routine_list() -> None:
    plan = {
        "request": "check my inbox",
        "target": "Mail",
        "steps": [{"action": "press", "role": "AXButton", "label": "Inbox"}],
    }
    catalog = routines.catalog({"routines": [{"name": "Check Mail", "plan": plan}]})
    assert list(catalog) == ["check mail"]
    assert catalog["check mail"].steps[0] == Step("press", "AXButton", "Inbox")


@pytest.mark.parametrize(
    "bad",
    [
        None,
        {},
        {"routines": "nope"},
        {"routines": [{"name": "x", "plan": {"request": "x", "target": "Mail", "steps": []}}]},
        {"routines": [{"name": "", "plan": {"request": "x", "target": "M", "steps": []}}]},
        {
            "routines": [
                {
                    "name": "a",
                    "plan": {"request": "x", "target": "M", "steps": [{"action": "plan"}]},
                },
                {
                    "name": "A",
                    "plan": {"request": "y", "target": "M", "steps": [{"action": "plan"}]},
                },
            ]
        },
        {"routines": [{"name": "a", "plan": {"request": "x", "target": "M", "steps": []}, "x": 1}]},
    ],
)
def test_catalog_refuses_a_malformed_routine_list(bad: object) -> None:
    with pytest.raises(ValueError):
        routines.catalog(bad)


def test_catalog_limits_the_routine_count() -> None:
    plan = {"request": "x", "target": "M", "steps": [{"action": "plan"}]}
    rows = [{"name": f"r{i}", "plan": plan} for i in range(routines.MAX_ROUTINES + 1)]
    with pytest.raises(ValueError):
        routines.catalog({"routines": rows})


def test_plan_step_resolves_role_and_label_to_frame_pixels() -> None:
    step = Step("press", "AXButton", "Inbox")
    lines = plan_step(step, "check my inbox", make_elements(), 1280, 800, (1000, 500))
    assert lines == ["click 77 64"]


def test_plan_step_needs_exactly_one_match_and_a_frame() -> None:
    step = Step("press", "AXButton", "Inbox")
    doubled = [*make_elements(), Element(3, "AXButton", "Inbox", 0, 0, 10, 10)]
    assert plan_step(step, "check my inbox", doubled, 1280, 800, (1000, 500)) is None
    assert plan_step(step, "check my inbox", make_elements(), 0, 0, (1000, 500)) is None
    assert (
        plan_step(Step("plan"), "check my inbox", make_elements(), 1280, 800, (1000, 500)) is None
    )


def test_plan_step_type_uses_the_request_word() -> None:
    step = Step("type", "AXSearchField", "Search", 3)
    lines = plan_step(step, "search for invoices", make_elements(), 1280, 800, (1000, 500))
    assert lines == ["click 448 64", 'type "invoices"']


def _fake_table(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(
        ax, "element_table", lambda limit=ax.MAX_ELEMENTS, app=None: make_elements()
    )
    monkeypatch.setattr("opendive.capture.display_size", lambda: (1000, 500))


@pytest.mark.asyncio
async def test_run_task_replays_a_routine_without_the_model(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _fake_table(monkeypatch)
    routine = Routine(
        "check my inbox",
        "Mail",
        (Step("press", "AXButton", "Inbox"), Step("type", "AXSearchField", "Search", 2)),
    )
    result = await run_task(
        "run check mail",
        provider=ModelNotCalled("fake:x", []),
        emit=lambda _: None,
        capturer=OneFrame(),
        routine=routine,
    )
    assert result.stop == "done"
    assert result.turns == 1
    lines = [item.line for item in result.dispatched]
    assert lines[:3] == ["click 77 64", "click 448 64", 'type "my"']
    assert result.dispatched[-1].verb == "done"


@pytest.mark.asyncio
async def test_blocked_routine_hands_off_to_the_planner(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _fake_table(monkeypatch)
    routine = Routine("check my inbox", "Mail", (Step("press", "AXButton", "Missing"),))
    provider = FakeProvider("fake:x", ['done "no such button, so I left it alone"'])
    result = await run_task(
        "run check mail",
        provider=provider,
        emit=lambda _: None,
        capturer=OneFrame(),
        routine=routine,
    )
    assert result.stop == "done"
    assert result.turns == 1
    assert result.dispatched[-1].line == 'done "no such button, so I left it alone"'


def test_cli_routine_add_list_show_remove(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(routines, "default_path", lambda: tmp_path / "routines.json")
    payload = {
        "request": "check my inbox",
        "target": "Mail",
        "steps": [{"action": "press", "role": "AXButton", "label": "Inbox"}],
    }
    source = tmp_path / "routine.json"
    source.write_text(json.dumps(payload), encoding="utf-8")

    assert cli.main(["routine", "add", "check mail", "--file", str(source)]) == 0
    assert "saved routine" in capsys.readouterr().out

    assert cli.main(["routine", "list"]) == 0
    listed = capsys.readouterr().out
    assert "check mail" in listed and "1 steps" in listed

    assert cli.main(["routine", "show", "check mail"]) == 0
    assert json.loads(capsys.readouterr().out)["target"] == "Mail"

    assert cli.main(["routine", "remove", "check mail"]) == 0
    assert "removed" in capsys.readouterr().out

    assert cli.main(["routine", "show", "check mail"]) == 1
    capsys.readouterr()


def test_cli_routine_add_reports_a_bad_file(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(routines, "default_path", lambda: tmp_path / "routines.json")
    source = tmp_path / "bad.json"
    source.write_text('{"request": "x", "target": "Mail", "steps": []}', encoding="utf-8")
    assert cli.main(["routine", "add", "check mail", "--file", str(source)]) == 2
    assert "routine:" in capsys.readouterr().err
