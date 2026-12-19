"""V2.0: shared protocol schema vectors — spec, Python server, Rust crate.

`protocol/vectors/dry-run.jsonl` is one dry-run session recorded from the real
server by `scripts/gen_protocol_vectors.py`; only `session.created.session`
is a placeholder. `crates/opendive-protocol` parses the same files in
`cargo test` (`tests/vectors.rs`); here the running server must replay them:
sending the vector's client lines must produce the vector's brain lines.
"""

from __future__ import annotations

import asyncio
import json
import struct
from datetime import UTC, datetime
from io import BytesIO
from pathlib import Path
from typing import Any

import pytest
from opendive.server import FRAME_KIND, HEADER, SESSION_PATH, port_of, start_server
from PIL import Image
from websockets.asyncio.client import connect

ROOT = Path(__file__).resolve().parent.parent
SPEC = json.loads((ROOT / "protocol" / "opendive-protocol.v1.json").read_text())
VECTORS = ROOT / "protocol" / "vectors"
DRY_RUN: list[dict[str, Any]] = [
    json.loads(line)
    for line in (VECTORS / "dry-run.jsonl").read_text().splitlines()
    if line.strip()
]
MEDIA: list[dict[str, Any]] = json.loads((VECTORS / "media-header.json").read_text())
HISTORY: list[dict[str, Any]] = [
    json.loads(line)
    for line in (VECTORS / "history.jsonl").read_text().splitlines()
    if line.strip()
]
HISTORY_RUN_KEYS = {"id", "ts", "task", "turns", "commands", "rejected", "stop"}
CLIENT_KINDS = set(SPEC["client_to_brain"])
BRAIN_KINDS = set(SPEC["brain_to_client"])
# command.result and stop.request only happen in a live client-executor session;
# session.list and history.list are control queries (their replies carry live
# timestamps / local run files), not part of a recorded dry-run session flow.
LIVE_ONLY_CLIENT_KINDS = {"command.result", "stop.request", "ax.elements", "ax.result"}
CONTROL_CLIENT_KINDS = {"session.list", "history.list"}
DRY_RUN_BRAIN_KINDS = {
    "session.created",
    "run.started",
    "turn",
    "frame",
    "computer.commands",
    "rejected",
    "run.finished",
    "error",
    "pong",
}


def test_x_event_data_covers_both_event_lists() -> None:
    table = SPEC["x-event-data"]
    assert set(table["client_to_brain"]) == CLIENT_KINDS
    assert set(table["brain_to_client"]) == BRAIN_KINDS
    for side in ("client_to_brain", "brain_to_client"):
        for kind, entry in table[side].items():
            required, optional = set(entry["required"]), set(entry["optional"])
            assert not required & optional, kind
            assert all(isinstance(name, str) for name in required | optional), kind
    # confirm.request and outcome only happen in live modes.
    assert {"confirm.request", "outcome"} <= BRAIN_KINDS


def test_the_dry_run_vector_matches_the_spec() -> None:
    seen: dict[str, set[str]] = {"client_to_brain": set(), "brain_to_client": set()}
    for line in DRY_RUN:
        assert line["v"] == 1
        assert set(line) == {"v", "type", "data"}
        kind = line["type"]
        assert kind in CLIENT_KINDS | BRAIN_KINDS, kind
        direction = "client_to_brain" if kind in CLIENT_KINDS else "brain_to_client"
        entry = SPEC["x-event-data"][direction][kind]
        required, optional = set(entry["required"]), set(entry["optional"])
        keys = set(line["data"])
        assert required <= keys <= required | optional, kind
        seen[direction].add(kind)
    assert seen["client_to_brain"] == CLIENT_KINDS - LIVE_ONLY_CLIENT_KINDS - CONTROL_CLIENT_KINDS
    assert seen["brain_to_client"] == DRY_RUN_BRAIN_KINDS


def test_the_history_vector_matches_the_spec() -> None:
    assert [line["type"] for line in HISTORY] == ["history.list", "history"]
    for line in HISTORY:
        assert line["v"] == 1
        assert set(line) == {"v", "type", "data"}
        kind = line["type"]
        assert kind in CLIENT_KINDS | BRAIN_KINDS, kind
        direction = "client_to_brain" if kind in CLIENT_KINDS else "brain_to_client"
        entry = SPEC["x-event-data"][direction][kind]
        required, optional = set(entry["required"]), set(entry["optional"])
        keys = set(line["data"])
        assert required <= keys <= required | optional, kind
    runs = HISTORY[1]["data"]["runs"]
    assert runs
    for run in runs:
        assert set(run) == HISTORY_RUN_KEYS
        assert isinstance(run["id"], str) and run["id"]
        assert isinstance(run["task"], str)
        assert isinstance(run["stop"], str)
        assert isinstance(run["ts"], (int, float))
        for key in ("turns", "commands", "rejected"):
            assert isinstance(run[key], int) and not isinstance(run[key], bool)


async def _replay_history(request_line: dict[str, Any]) -> dict[str, Any]:
    server = await start_server(port=0, provider="fake:script")
    try:
        port = port_of(server)
        async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
            await ws.send(json.dumps({"v": 1, "type": "session.create", "data": {}}))
            await asyncio.wait_for(ws.recv(), timeout=5)
            await ws.send(json.dumps(request_line))
            reply: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
            return reply
    finally:
        server.close()


def test_the_server_replays_the_history_vector(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    runs_dir = tmp_path / "runs"
    runs_dir.mkdir()
    expected = HISTORY[1]
    for run in expected["data"]["runs"]:
        stamp = datetime.fromtimestamp(float(run["ts"]), UTC).isoformat(timespec="seconds")
        records: list[dict[str, Any]] = []
        for turn in range(1, run["turns"] + 1):
            records.append(
                {
                    "type": "turn",
                    "run": run["id"],
                    "ts": stamp,
                    "turn": turn,
                    "command": run["commands"] if turn == 1 else 0,
                    "rejected": run["rejected"] if turn == 1 else 0,
                    "ignored": 0,
                }
            )
        records.append(
            {
                "type": "run",
                "run": run["id"],
                "ts": stamp,
                "task": run["task"],
                "turns": run["turns"],
                "stop": run["stop"],
            }
        )
        (runs_dir / f"{run['id']}.jsonl").write_text(
            "".join(json.dumps(record) + "\n" for record in records), encoding="utf-8"
        )
    # An older run the request's `limit` must leave out.
    (runs_dir / "run-20200101-000000.jsonl").write_text(
        json.dumps(
            {
                "type": "run",
                "run": "run-20200101-000000",
                "ts": "2020-01-01T00:00:00+00:00",
                "task": "old",
                "turns": 0,
                "stop": "done",
            }
        )
        + "\n",
        encoding="utf-8",
    )
    monkeypatch.setenv("OPENDIVE_RUNS_DIR", str(runs_dir))
    assert asyncio.run(_replay_history(HISTORY[0])) == expected


def test_the_media_header_vector_matches_struct_pack() -> None:
    assert len(MEDIA) >= 3
    assert SPEC["x-media"]["header_struct"] == ">BdI"
    for row in MEDIA:
        packed = struct.pack(">BdI", row["kind"], row["ts"], row["seq"])
        assert packed.hex() == row["hex"]
        assert len(packed) == SPEC["x-media"]["header_bytes"] == HEADER.size
    assert any(row["kind"] == FRAME_KIND for row in MEDIA)


def _frame() -> bytes:
    image = Image.new("RGB", (64, 64), "black")
    out = BytesIO()
    image.save(out, format="JPEG", quality=95)
    return out.getvalue()


def _exchanges() -> list[tuple[dict[str, Any], list[dict[str, Any]]]]:
    """The vector as (client line, brain replies that must follow it)."""
    exchanges: list[tuple[dict[str, Any], list[dict[str, Any]]]] = []
    for line in DRY_RUN:
        if line["type"] in CLIENT_KINDS:
            exchanges.append((line, []))
        else:
            assert exchanges, f"a brain line with no client line before it: {line['type']}"
            exchanges[-1][1].append(line)
    return exchanges


async def _replay() -> list[tuple[dict[str, Any], dict[str, Any]]]:
    pairs: list[tuple[dict[str, Any], dict[str, Any]]] = []
    server = await start_server(port=0, provider="fake:script")
    try:
        port = port_of(server)
        async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:
            for client_line, expected in _exchanges():
                await ws.send(json.dumps(client_line))
                if client_line["type"] == "media.frame.meta":
                    # the vector's meta is followed by one streamed binary frame
                    await ws.send(HEADER.pack(FRAME_KIND, 0.0, 1) + _frame())
                for want in expected:
                    got: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=10))
                    pairs.append((want, got))
            # Nothing else may be pending: the next message must be this pong.
            await ws.send(json.dumps({"v": 1, "type": "ping", "data": {}}))
            tail: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
            assert tail == {"v": 1, "type": "pong", "data": {}}
    finally:
        server.close()
    return pairs


def _without_session(event: dict[str, Any]) -> dict[str, Any]:
    """`session.created.session` is assigned per connection (12 hex chars)."""
    if event["type"] != "session.created":
        return event
    data = {key: value for key, value in event["data"].items() if key != "session"}
    return {**event, "data": data}


def test_the_server_replays_the_dry_run_vector() -> None:
    pairs = asyncio.run(_replay())
    assert len(pairs) == sum(1 for line in DRY_RUN if line["type"] in BRAIN_KINDS)
    for want, got in pairs:
        assert _without_session(got) == _without_session(want), want["type"]
        if want["type"] == "session.created":
            session = got["data"]["session"]
            assert isinstance(session, str) and len(session) == 12
            assert session != want["data"]["session"], "the placeholder is not the live id"
