"""Type stubs for the Rust extension `opendive._core` (see crates/opendive-py)."""

from typing import Any

MAX_TYPE_CHARS: int
MAX_WAIT_MS: int
MAX_LABEL_CHARS: int
MAX_OPEN_CHARS: int
MAX_SAY_CHARS: int
MAX_POINT_CHARS: int
MAX_TASK_CHARS: int
MIN_COPY_PX: int
RISK_THRESHOLD: float

class Event:
    @property
    def kind(self) -> str: ...
    @property
    def args(self) -> dict[str, Any]: ...

class Verdict:
    @property
    def action(self) -> str: ...
    @property
    def code(self) -> str: ...
    @property
    def reason(self) -> str: ...
    @property
    def wants_risk(self) -> bool: ...

def gate_check(
    command: Command,
    *,
    target_name: str | None = None,
    risk_score: float | None = None,
    context: str | None = None,
) -> Verdict: ...
def core_version() -> str:
    """Version of the ``opendive-core`` Rust crate."""

def parse_line(
    line: str,
    *,
    width: int | None = None,
    height: int | None = None,
    space: str = "pixels",
) -> Line:
    """Parse one line of model output (``pixels`` or ``norm1000`` coordinates)."""

def parse_phrase(
    text: str,
    *,
    width: int | None = None,
    height: int | None = None,
) -> Command | None:
    """Instant commands: a short phrase -> a Command, without a model call."""

class Command:
    @property
    def verb(self) -> str: ...
    @property
    def line(self) -> str: ...
    @property
    def args(self) -> dict[str, Any]: ...
    @property
    def events(self) -> list[str]: ...
    @property
    def plan(self) -> list[Event]: ...

class Rejected:
    @property
    def raw(self) -> str: ...
    @property
    def code(self) -> str: ...
    @property
    def message(self) -> str: ...

class Line:
    @property
    def raw(self) -> str: ...
    @property
    def command(self) -> Command | None: ...
    @property
    def rejected(self) -> Rejected | None: ...
    @property
    def ignored(self) -> bool: ...

class LineParser:
    def __init__(
        self,
        *,
        width: int | None = None,
        height: int | None = None,
        space: str = "pixels",
    ) -> None: ...
    def feed(self, chunk: str) -> list[Line]: ...
    def flush(self) -> list[Line]: ...
