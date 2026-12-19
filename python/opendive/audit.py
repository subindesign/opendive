"""Append-only audit log: every command line an agent tried, and what happened.

One JSON object per line in `<data_dir>/audit.jsonl`: every line the planner
or the live model issued — accepted, rejected by the grammar, denied by the
gate, refused by the desktop guard or still waiting for a confirmation — with
its verdict, whether it actually ran and the note the model got back. Task
texts and live transcripts are recorded too, so a session can be reviewed
later without the app log.

`OPENDIVE_AUDIT_LOG` overrides the file path.
"""

from __future__ import annotations

import json
import os
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from .permissions import append_private
from .redact import scrub

#: Free-text fields scrubbed of credentials before the record is written.
_SCRUB_FIELDS = frozenset({"task", "line", "said", "text", "note"})


def audit_path() -> Path:
    """Where the audit log lives: `$OPENDIVE_AUDIT_LOG` or `<data_dir>/audit.jsonl`."""
    override = os.environ.get("OPENDIVE_AUDIT_LOG", "").strip()
    if override:
        return Path(override)
    try:
        from .config import load_config

        data_dir = Path(load_config({}).data_dir)
    except Exception:
        from .config import default_data_dir

        data_dir = default_data_dir()
    return data_dir / "audit.jsonl"


def _scrub_field(name: str, value: Any) -> Any:
    if name in _SCRUB_FIELDS and isinstance(value, str):
        return scrub(value)
    return value


def audit(event: str, **fields: Any) -> None:
    """Append one record (task/line/said/text/note scrubbed). Never raises."""
    record: dict[str, Any] = {
        "ts": datetime.now(UTC).isoformat(timespec="seconds"),
        "event": event,
        **{name: _scrub_field(name, value) for name, value in fields.items()},
    }
    try:
        path = audit_path()
        append_private(path, json.dumps(record, ensure_ascii=False) + "\n")
    except OSError:
        return
