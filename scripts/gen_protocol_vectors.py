#!/usr/bin/env python3
"""Regenerate the shared protocol v1 schema test vectors in `protocol/vectors/`.

Boots the real brain server in-process (loopback only, fake providers, no
network) and records one dry-run session as the exact envelopes that cross the
wire:

  1. session.create        -> session.created
     media.frame.meta + one synthetic binary frame (kind 1, 1280x800)
     ping                  -> pong
     memory.set, routines.set, client.state  (accepted, no reply)
  2. input.text.append "scroll down"  (instant grammar run, no provider)
  3. input.text.append "write an email"  (planner run, fake:script)
  4. session.create {provider: fake:bad}  -> session.created
     input.text.append "do the thing"  (a run with rejected lines)
  5. confirm.reply with no waiting request  -> error unknown_confirm

`session.created.session` is a fresh random id per connection, so the vector
stores the placeholder `0123456789ab`; everything else is deterministic.
`protocol/vectors/media-header.json` packs a few `>BdI` headers.
`protocol/vectors/ax.jsonl` is the static accessibility query exchange
(`ax.query` with and without `app`, `ax.elements` with elements and
`unchanged`, `ax.result` with windows and a frame): no dry-run session emits
the ax.* events (they need a target app), so it is not recorded from a live
session.

Run from the repo root: `.venv/bin/python scripts/gen_protocol_vectors.py`
`cargo test -p opendive-protocol` and `tests/test_protocol_vectors.py` read
these files. Regenerate them only for a deliberate wire change.
"""

from __future__ import annotations

import asyncio
import json
import struct
from io import BytesIO
from pathlib import Path
from typing import Any

from opendive.server import FRAME_KIND, HEADER, SESSION_PATH, port_of, start_server
from PIL import Image
from websockets.asyncio.client import connect

ROOT = Path(__file__).resolve().parent.parent
VECTORS = ROOT / "protocol" / "vectors"
SESSION_PLACEHOLDER = "0123456789ab"


def _jpeg() -> bytes:
    image = Image.new("RGB", (64, 64), "black")
    out = BytesIO()
    image.save(out, format="JPEG", quality=95)
    return out.getvalue()


async def record() -> list[dict[str, Any]]:
    lines: list[dict[str, Any]] = []
    server = await start_server(port=0, provider="fake:script")
    try:
        port = port_of(server)
        async with connect(f"ws://127.0.0.1:{port}{SESSION_PATH}") as ws:

            async def send(kind: str, data: dict[str, Any]) -> None:
                line = {"v": 1, "type": kind, "data": data}
                lines.append(line)
                await ws.send(json.dumps(line))

            async def recv() -> dict[str, Any]:
                event: dict[str, Any] = json.loads(await asyncio.wait_for(ws.recv(), timeout=10))
                lines.append(event)
                return event

            async def run() -> None:
                while True:
                    if (await recv())["type"] == "run.finished":
                        return

            await send("session.create", {"app": "OpenDive", "version": "0.2.0", "mode": "dry-run"})
            await recv()
            await send("media.frame.meta", {"width": 1280, "height": 800, "ts": 1700000000.0})
            await ws.send(HEADER.pack(FRAME_KIND, 0.0, 1) + _jpeg())
            await send("ping", {})
            await recv()
            await send("memory.set", {"text": "prefers short emails"})
            await send(
                "routines.set",
                {
                    "routines": [
                        {
                            "name": "Check Mail",
                            "plan": {
                                "request": "check my inbox",
                                "target": "Mail",
                                "steps": [
                                    {"action": "press", "role": "AXButton", "label": "Inbox"},
                                    {"action": "plan"},
                                ],
                            },
                        },
                        {
                            "name": "Search Mail",
                            "plan": {
                                "request": "search for invoice",
                                "target": "Mail",
                                "steps": [
                                    {
                                        "action": "type",
                                        "role": "AXSearchField",
                                        "label": "Search",
                                        "word": 3,
                                    }
                                ],
                            },
                        },
                    ]
                },
            )
            await send("client.state", {"mode": "dry-run"})

            await send("input.text.append", {"text": "scroll down"})
            await run()

            await send("input.text.append", {"text": "write an email"})
            await run()

            await send("session.create", {"provider": "fake:bad"})
            await recv()
            await send("input.text.append", {"text": "do the thing"})
            await run()

            await send("confirm.reply", {"id": 7, "answer": False})
            await recv()
    finally:
        server.close()
    return lines


def normalise(lines: list[dict[str, Any]]) -> list[dict[str, Any]]:
    result = []
    for line in lines:
        if line["type"] == "session.created":
            line = {**line, "data": {**line["data"], "session": SESSION_PLACEHOLDER}}
        result.append(line)
    return result


def media_headers() -> list[dict[str, Any]]:
    cases: list[tuple[int, float, int]] = [
        (FRAME_KIND, 0.0, 1),
        (FRAME_KIND, 1700000000.0, 1),
        (FRAME_KIND, 1734500000.25, 4294967295),
        (255, -1.5, 0),
    ]
    return [
        {"kind": kind, "ts": ts, "seq": seq, "hex": struct.pack(">BdI", kind, ts, seq).hex()}
        for kind, ts, seq in cases
    ]


def ax_events() -> list[dict[str, Any]]:
    """The static accessibility query exchange: ``ax.query`` (with and without
    ``app``), ``ax.elements`` (elements and ``unchanged: true``) and
    ``ax.result`` (windows and frame). No dry-run session emits the ax.*
    events (they need a target app), so these are authored here rather than
    recorded."""
    return [
        {"v": 1, "type": "ax.query", "data": {"query_id": "ax_1", "app": "FixtureApp"}},
        {"v": 1, "type": "ax.query", "data": {"query_id": "ax_2", "app": None}},
        {
            "v": 1,
            "type": "ax.elements",
            "data": {
                "table": "t1",
                "frame_seq": 17,
                "frame": [1280, 800],
                "elements": [
                    {
                        "n": 1,
                        "role": "AXButton",
                        "title": "Search",
                        "enabled": True,
                        "layer": "menu",
                        "x": 700,
                        "y": 130,
                        "w": 68,
                        "h": 28,
                    }
                ],
                "truncated": False,
                "unchanged": True,
            },
        },
        {
            "v": 1,
            "type": "ax.result",
            "data": {
                "query_id": "ax_1",
                "app": "FixtureApp",
                "elements": [
                    {
                        "n": 2,
                        "role": "AXTextField",
                        "placeholder": "Search",
                        "enabled": False,
                        "x": 10,
                        "y": 20,
                        "w": 200,
                        "h": 24,
                    }
                ],
                "windows": [[0, 0, 1280, 800]],
                "frame": [1280, 800],
            },
        },
    ]


def main() -> None:
    lines = normalise(asyncio.run(record()))
    VECTORS.mkdir(parents=True, exist_ok=True)
    (VECTORS / "dry-run.jsonl").write_text(
        "".join(json.dumps(line, ensure_ascii=False) + "\n" for line in lines), encoding="utf-8"
    )
    (VECTORS / "media-header.json").write_text(
        json.dumps(media_headers(), indent=2) + "\n", encoding="utf-8"
    )
    ax = ax_events()
    (VECTORS / "ax.jsonl").write_text(
        "".join(json.dumps(line, ensure_ascii=False) + "\n" for line in ax), encoding="utf-8"
    )
    print(f"{len(lines)} envelope lines -> {VECTORS / 'dry-run.jsonl'}")
    print(f"{len(media_headers())} headers -> {VECTORS / 'media-header.json'}")
    print(f"{len(ax)} envelopes -> {VECTORS / 'ax.jsonl'}")


if __name__ == "__main__":
    main()
