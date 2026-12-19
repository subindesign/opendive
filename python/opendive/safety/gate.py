"""The safety gate: thin, fail-closed wrapper around the pure Rust gate."""

from __future__ import annotations

import inspect
from collections.abc import Callable

from .. import _core


class GateUnavailable(RuntimeError):
    """The gate could not answer: live runs must refuse to start."""


def check(
    command: _core.Command,
    *,
    target_name: str | None = None,
    risk_score: float | None = None,
    context: str | None = None,
) -> _core.Verdict:
    """The verdict for one command: allow, confirm or deny.

    Any failure inside the extension — including a Rust panic, which PyO3
    raises as a ``BaseException`` — becomes `GateUnavailable`, and callers
    treat that as a denial.
    """
    try:
        return _core.gate_check(
            command, target_name=target_name, risk_score=risk_score, context=context
        )
    except (KeyboardInterrupt, SystemExit):
        raise
    except BaseException as exc:
        raise GateUnavailable(str(exc)) from None


def call_gate(
    gate: Callable[..., _core.Verdict],
    command: _core.Command,
    *,
    target_name: str | None = None,
    risk_score: float | None = None,
    context: str | None = None,
) -> _core.Verdict:
    """Call a gate callable with the optional context it accepts.

    `check` takes `target_name` / `risk_score` / `context` as keyword-only
    arguments, but a wrapper gate may take a narrower signature (or a
    `**kwargs` catch-all). The arity is read from the callable up front and
    only the parameters it accepts are forwarded, so a wrapper without
    `context` never loses `target_name` (or the reverse) and an error inside
    the wrapper itself is never swallowed.
    """
    kwargs: dict[str, object] = {}
    if target_name:
        kwargs["target_name"] = target_name
    if risk_score is not None:
        kwargs["risk_score"] = risk_score
    if context:
        kwargs["context"] = context
    if not kwargs:
        return gate(command)
    return gate(command, **_accepted_kwargs(gate, kwargs))


def _accepted_kwargs(
    gate: Callable[..., _core.Verdict], kwargs: dict[str, object]
) -> dict[str, object]:
    """The subset of `kwargs` the gate callable's signature accepts."""
    try:
        signature = inspect.signature(gate)
    except (TypeError, ValueError):
        # No introspectable signature (some builtins): pass everything; a
        # mismatch raises instead of silently dropping a safety argument.
        return dict(kwargs)
    parameters = signature.parameters
    if any(p.kind is inspect.Parameter.VAR_KEYWORD for p in parameters.values()):
        return dict(kwargs)
    return {name: value for name, value in kwargs.items() if name in parameters}


def available() -> bool:
    """True when the gate answers for a trivial command."""
    try:
        line = _core.parse_line("wait 1")
        if line.command is None:
            return False
        return check(line.command).action == "allow"
    except (KeyboardInterrupt, SystemExit):
        raise
    except BaseException:
        return False
