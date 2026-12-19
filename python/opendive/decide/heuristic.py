"""Offline heuristic decider: instant, no network, deliberately conservative."""

from __future__ import annotations

from .. import _core

# Words in typed text that suggest a message about to go out, money about to
# move, or something being destroyed — they score into confirm range.
RISKY_TEXT = (
    "delete",
    "erase",
    "remove",
    "trash",
    "send",
    "submit",
    "pay",
    "buy",
    "purchase",
    "confirm",
    "sign out",
    "log out",
    "unsubscribe",
    "shutdown",
)
RISKY_TARGETS = ("wallet", "bank", "payment", "checkout", "invoice")
QUIT_KEYS = ("q", "w", "delete", "forwarddelete")


def risk_score(command: _core.Command) -> float:
    """A 0-1 risk score for one command (the gate treats >= 0.6 as confirm)."""
    verb = command.verb
    args = command.args
    if verb in ("wait", "say", "done", "clear"):
        return 0.0
    if verb in ("move", "scroll", "circle", "arrow", "box", "label", "card"):
        return 0.05
    if verb == "type":
        text = str(args.get("text", "")).lower()
        return 0.75 if any(word in text for word in RISKY_TEXT) else 0.15
    if verb == "press":
        keys = [str(key).lower() for key in args.get("keys", [])]
        if "cmd" in keys and any(key in QUIT_KEYS for key in keys):
            return 0.85
        if "cmd" in keys and "return" in keys:
            return 0.7
        return 0.1
    if verb == "open":
        target = str(args.get("text", "")).lower()
        return 0.5 if any(word in target for word in RISKY_TARGETS) else 0.2
    if verb in ("click", "double", "drag", "hold", "release"):
        return 0.2
    return 0.3


class HeuristicDecider:
    """The default decider: the offline rule table above."""

    name = "local"

    def risk(self, command: _core.Command) -> float:
        return risk_score(command)
