"""MCP server: JSON-RPC 2.0 over stdio, so other agents can use the brain.

Tools: `opendive_plan` (dry-run a task against the screen, nothing executed)
and `opendive_tasks` (list the local task store). One JSON message per line.
"""

from __future__ import annotations

import asyncio
import json
import sys
from typing import Any

from .. import __version__
from ..tasks import TaskStore

PROTOCOL_VERSION = "2024-11-05"


def tools() -> list[dict[str, Any]]:
    return [
        {
            "name": "opendive_plan",
            "description": (
                "Dry-run: plan a task against the screen with the configured planner "
                "model. Nothing is executed."
            ),
            "inputSchema": {
                "type": "object",
                "properties": {"text": {"type": "string"}},
                "required": ["text"],
            },
        },
        {
            "name": "opendive_tasks",
            "description": "List the active tasks in the OpenDive task store.",
            "inputSchema": {"type": "object", "properties": {}},
        },
    ]


def call_tool(name: str, arguments: dict[str, Any], provider_spec: str | None) -> str:
    if name == "opendive_tasks":
        store = TaskStore()
        try:
            rows = store.list()
        finally:
            store.close()
        if not rows:
            return "no active tasks"
        return "\n".join(f"#{task.id} {task.text}" for task in rows)
    if name == "opendive_plan":
        text = str(arguments.get("text", "")).strip()
        if not text:
            raise ValueError("opendive_plan needs `text`")
        from ..brain.loop import run_task
        from ..brain.report import TextReporter
        from ..config import load_config
        from ..providers import get_provider

        config = load_config({"provider": provider_spec})
        provider = get_provider(config.provider, timeout_s=config.timeout_s, config=config)
        lines: list[str] = []
        asyncio.run(run_task(text, provider=provider, reporter=TextReporter(lines.append)))
        return "\n".join(lines)
    raise ValueError(f"unknown tool {name!r}")


def handle(message: dict[str, Any], provider_spec: str | None) -> dict[str, Any] | None:
    """One JSON-RPC message in, one response out (None for notifications)."""
    method = message.get("method")
    request_id = message.get("id")
    if request_id is None and (method or "").startswith("notifications/"):
        return None
    if method == "initialize":
        result: dict[str, Any] = {
            "protocolVersion": PROTOCOL_VERSION,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "opendive", "version": __version__},
        }
    elif method == "tools/list":
        result = {"tools": tools()}
    elif method == "tools/call":
        params = message.get("params") or {}
        try:
            text = call_tool(
                str(params.get("name", "")), params.get("arguments") or {}, provider_spec
            )
            result = {"content": [{"type": "text", "text": text}]}
        except Exception as exc:  # a tool error is a result, not a crash
            result = {"content": [{"type": "text", "text": f"error: {exc}"}], "isError": True}
    elif method == "ping":
        result = {}
    else:
        return {
            "jsonrpc": "2.0",
            "id": request_id,
            "error": {"code": -32601, "message": f"method not found: {method}"},
        }
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


def main(provider_spec: str | None = None) -> int:
    """stdio loop: one JSON message per line until stdin closes."""
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(message, dict):
            continue
        response = handle(message, provider_spec)
        if response is not None:
            sys.stdout.write(json.dumps(response) + "\n")
            sys.stdout.flush()
    return 0
