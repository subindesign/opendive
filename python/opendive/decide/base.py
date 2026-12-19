"""Decider contract: a bounded, typed judgment answered by a fast backend."""

from __future__ import annotations

from typing import Protocol

from .. import _core

# The typed-question contract (Question/Answer + the five standard questions)
# lives in `decisions.py`; re-exported here for backends and callers.
from .decisions import Answer as Answer
from .decisions import Question as Question
from .decisions import addressed_to_agent as addressed_to_agent
from .decisions import needs_replan as needs_replan
from .decisions import risk as risk
from .decisions import step_done as step_done
from .decisions import target as target


class Decider(Protocol):
    """Answers the bounded questions the gate and the loop ask."""

    name: str

    def risk(self, command: _core.Command) -> float:
        """0-1: how risky is this command? The gate confirms at 0.6 and above."""
        ...


async def judge(decider: object | None, kind: str, context: str) -> bool | None:
    """Ask a decider's optional `judge(kind, context)` for a yes/no answer.

    Returns True / False, or None when the decider cannot judge (the offline
    heuristic decider has no `judge`; an unusable model answer is None too) —
    the loop then relies on its own deterministic check.
    """
    if decider is None:
        return None
    method = getattr(decider, "judge", None)
    if method is None:
        return None
    try:
        answer = await method(kind, context)
    except Exception:
        return None
    return answer if isinstance(answer, bool) else None
