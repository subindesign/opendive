"""P9: task store (SQLite) and the MCP stdio server."""

from __future__ import annotations

from pathlib import Path

from opendive.mcp import handle
from opendive.tasks import TaskStore


def test_task_store_round_trip(tmp_path: Path) -> None:
    store = TaskStore(tmp_path / "tasks.db")
    first = store.add("open Safari")
    second = store.add("search the weather")
    assert [task.text for task in store.list()] == ["open Safari", "search the weather"]
    assert store.complete(first.id)
    assert [task.id for task in store.list()] == [second.id]
    assert len(store.list(include_done=True)) == 2
    assert store.remove(second.id)
    assert store.list() == []
    assert store.clear() == 1  # only the completed first task is left
    store.close()


def test_mcp_lists_tools_and_answers_initialize() -> None:
    init = handle({"jsonrpc": "2.0", "id": 1, "method": "initialize"}, None)
    assert init is not None and init["result"]["serverInfo"]["name"] == "opendive"
    listed = handle({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}, None)
    assert listed is not None
    names = [tool["name"] for tool in listed["result"]["tools"]]
    assert names == ["opendive_plan", "opendive_tasks"]
    assert handle({"jsonrpc": "2.0", "method": "notifications/initialized"}, None) is None
    unknown = handle({"jsonrpc": "2.0", "id": 3, "method": "nope"}, None)
    assert unknown is not None and unknown["error"]["code"] == -32601


def test_mcp_plan_tool_dry_runs_with_the_fake_provider() -> None:
    reply = handle(
        {
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {"name": "opendive_plan", "arguments": {"text": "make some coffee"}},
        },
        "fake:script",
    )
    assert reply is not None
    text = reply["result"]["content"][0]["text"]
    assert "click 40 60" in text
    assert "done" in text
    assert "isError" not in reply["result"]


def test_mcp_unknown_tool_is_an_error_result() -> None:
    reply = handle(
        {
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {"name": "nope", "arguments": {}},
        },
        None,
    )
    assert reply is not None
    assert reply["result"]["isError"] is True
