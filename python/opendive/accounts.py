"""Agent CLIs signed in on this computer ("Signed in on this Mac").

Runs each CLI's own status command, all at once, each with its own
deadline: `codex login status`, `claude auth status`, `agy login --status`.
Same boundary as the ChatGPT plan provider (providers/chatgpt.py):

- The CLI is found in the usual install folders, then absolute PATH folders
  (never empty, relative or current-folder entries), and run only if
  `trusted_executable` passes, with a trimmed environment (no API keys) and the
  home folder as working folder.
- OpenDive never reads, copies or opens another tool's credential files or
  tokens; the CLI keeps its own state. The output is reduced to a category and
  dropped (it can hold an email address or a masked key).

Only a ChatGPT sign-in can be used as a model today (`chatgpt:`). Anthropic's
terms do not let other apps route requests through a Claude Free, Pro, Max or
Ultra plan, so a signed-in Claude Code leads to an Anthropic API key instead.
There is no Antigravity route yet.

Run it directly with `python -m opendive.accounts [--json]` to print the
plain summary lines (or the categories as JSON).
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import signal
import subprocess
import sys
import threading
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path

from .providers import chatgpt

TIMEOUT = 5.0  # seconds per status command
LIMIT = 64 * 1024  # bytes of output read, at most

SIGNED_IN, API_KEY_ONLY, SIGNED_OUT, UNKNOWN, TIMED_OUT, MISSING = (
    "signed-in",
    "api-key-only",
    "signed-out",
    "unknown",
    "timed-out",
    "missing",
)


def _classify_codex(code: int, text: str) -> str:
    t = text.lower()
    if code != 0 or "not logged in" in t:
        return SIGNED_OUT
    if "chatgpt" in t:
        return SIGNED_IN
    if "api key" in t:
        return API_KEY_ONLY
    return UNKNOWN


def _classify_claude(code: int, text: str) -> str:
    if code != 0:
        return SIGNED_OUT
    start, end = text.find("{"), text.rfind("}")
    try:
        data = json.loads(text[start : end + 1]) if start >= 0 < end else None
    except ValueError:
        return UNKNOWN
    logged_in = data.get("loggedIn") if isinstance(data, dict) else None
    if not isinstance(logged_in, bool):
        return UNKNOWN
    return SIGNED_IN if logged_in else SIGNED_OUT


def _classify_exit(code: int, text: str) -> str:
    return SIGNED_IN if code == 0 else SIGNED_OUT


@dataclass(frozen=True)
class AgentCLI:
    id: str
    binary: str
    args: tuple[str, ...]
    account: str  # what the account is called
    route: str  # what using it means in OpenDive
    classify: Callable[[int, str], str]


CLIS = (
    AgentCLI(
        "codex",
        "codex",
        ("login", "status"),
        "ChatGPT",
        "provider chatgpt: (no API key)",
        _classify_codex,
    ),
    AgentCLI(
        "claude",
        "claude",
        ("auth", "status"),
        "Claude",
        "an Anthropic API key (other apps may not use a Claude plan)",
        _classify_claude,
    ),
    AgentCLI(
        "antigravity",
        "agy",
        ("login", "--status"),
        "Antigravity",
        "a Gemini API key (no Antigravity route yet)",
        _classify_exit,
    ),
)

_CONFIG_VARS = ("CLAUDE_CONFIG_DIR",)  # where a CLI keeps its own settings; never a key


def find(cli: AgentCLI, env: dict[str, str] | None = None, home: Path | None = None) -> str | None:
    """Absolute path to a trusted `cli.binary`, or None. Looks only; never installs."""
    if chatgpt.ownership_issue():
        return None
    env_map: dict[str, str] = dict(os.environ) if env is None else env
    if cli.id == "codex":
        return chatgpt.find_codex(None, env=env_map, home=home)
    seen: set[str] = set()
    for folder in [*chatgpt._candidate_dirs(home or Path.home()), *chatgpt._path_dirs(env_map)]:
        if folder in seen or not chatgpt._safe_owner(Path(folder)):
            continue
        seen.add(folder)
        found = chatgpt.trusted_executable(os.path.join(folder, cli.binary))
        if found:
            return found
    return None


def run_status(
    argv: list[str], env: dict[str, str], cwd: str, timeout: float = TIMEOUT
) -> tuple[int, str] | None:
    """(exit code, output) or None when it could not start or ran past `timeout`.
    The CLI runs in its own process group, so a child it left behind is stopped too."""
    try:
        p = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env=env,
            cwd=cwd,
            start_new_session=True,
        )
    except OSError:
        return None
    try:
        out, _ = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            # Windows has neither killpg nor SIGKILL: stop the CLI itself.
            if hasattr(os, "killpg") and hasattr(signal, "SIGKILL"):
                os.killpg(p.pid, signal.SIGKILL)
            else:
                p.kill()
        except OSError:
            p.kill()
        with contextlib.suppress(subprocess.TimeoutExpired):
            p.communicate(timeout=1)
        return None
    return p.returncode, out[:LIMIT].decode("utf-8", "replace")


def check(
    cli: AgentCLI,
    env: dict[str, str] | None = None,
    home: Path | None = None,
    timeout: float = TIMEOUT,
) -> str:
    """One CLI's category: signed-in, api-key-only, signed-out, unknown, timed-out or missing."""
    env = dict(os.environ if env is None else env)
    home = home or Path.home()
    exe = find(cli, env, home)
    if not exe:
        return MISSING
    child = chatgpt.child_env(exe, env, home)
    child.update({k: env[k] for k in _CONFIG_VARS if k in env})
    r = run_status([exe, *cli.args], child, str(home), timeout)
    if r is None:
        return TIMED_OUT
    return cli.classify(*r)


def detect(
    clis: tuple[AgentCLI, ...] = CLIS,
    env: dict[str, str] | None = None,
    home: Path | None = None,
    timeout: float = TIMEOUT,
) -> dict[str, str]:
    """Every CLI at once; returns when all answered or ran out of time."""
    out: dict[str, str] = {}

    def probe(cli: AgentCLI) -> None:
        out[cli.id] = check(cli, env, home, timeout)

    threads = [threading.Thread(target=probe, args=(c,), daemon=True) for c in clis]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout + 3)
    return {c.id: out.get(c.id, TIMED_OUT) for c in clis}


def summary(found: dict[str, str]) -> list[str]:
    """Plain lines for `opendive doctor`: what is signed in and what OpenDive does with it."""
    words = {
        SIGNED_IN: "signed in",
        API_KEY_ONLY: "signed in with an API key",
        SIGNED_OUT: "not signed in",
        UNKNOWN: "sign-in state unknown",
        TIMED_OUT: f"no answer within {TIMEOUT:g} s",
        MISSING: "not found",
    }
    lines = []
    for c in CLIS:
        state = found.get(c.id, MISSING)
        line = f"{c.account} ({c.binary}): {words[state]}"
        if state == SIGNED_IN:
            line += f"; use {c.route}"
        lines.append(line)
    return lines


def doctor_lines(found: dict[str, str] | None = None, *, timeout: float = TIMEOUT) -> list[str]:
    """The `opendive doctor` section for agent CLI sign-ins.

    Probes with `detect` when `found` is not supplied (each CLI has its own
    deadline and all run at once). Returns the section heading and its indented
    summary lines, ready for `print` in `cli._doctor`.
    """
    if found is None:
        found = detect(timeout=timeout)
    return ["accounts", *(f"  {line}" for line in summary(found))]


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="opendive-accounts",
        description="Which agent CLIs are signed in on this Mac (read-only status commands).",
    )
    parser.add_argument("--json", action="store_true", help="print the categories as JSON")
    parser.add_argument("--timeout", type=float, default=TIMEOUT, help="seconds per status command")
    args = parser.parse_args(argv)
    found = detect(timeout=args.timeout)
    if args.json:
        print(json.dumps(found, indent=2))
    else:
        for line in summary(found):
            print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
