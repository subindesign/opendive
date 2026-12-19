"""The six clocks of one turn: observe, transport, inference, dispatch, app, feedback."""

from __future__ import annotations

from dataclasses import asdict, dataclass

CLOCK_NAMES: tuple[str, ...] = (
    "observe_ms",
    "transport_ms",
    "inference_ms",
    "dispatch_ms",
    "app_ms",
    "feedback_ms",
)


@dataclass
class TurnClocks:
    """Where one turn's time went, in milliseconds.

    observe   — getting the newest frame (0 until capture lands)
    transport — request sent → first token (network + time to first token)
    inference — first token → end of stream
    dispatch  — parsing + event plan, per command line
    app       — waiting for the screen to react (0 in dry-run)
    feedback  — building the next turn's context
    """

    observe_ms: float = 0.0
    transport_ms: float = 0.0
    inference_ms: float = 0.0
    dispatch_ms: float = 0.0
    app_ms: float = 0.0
    feedback_ms: float = 0.0

    def as_dict(self) -> dict[str, float]:
        return asdict(self)
