"""`chatgpt:` provider — the user's own Codex CLI in app-server mode (offline).

Never runs the real Codex CLI or a model: `tests/codex_stub.py` stands in for
it as a real child process speaking the app-server protocol over stdio.
"""

from __future__ import annotations

import asyncio
import json
import stat
import sys
from pathlib import Path
from types import SimpleNamespace
from typing import Any, cast

import pytest
from opendive import config
from opendive.config import ConfigError, load_config
from opendive.providers import ProviderError, chatgpt, get_provider
from opendive.providers.base import Message

STUB = Path(__file__).with_name("codex_stub.py")
MSGS = [
    Message("system", "SYSTEM PROMPT"),
    Message("user", "Task: open a new Safari tab", images=(b"\xff\xd8jpeg",), size=(64, 40)),
]

posix_only = pytest.mark.skipif(sys.platform == "win32", reason="no Codex is trusted on Windows")


@pytest.fixture(autouse=True)
def _ignore_real_codex_install(monkeypatch: pytest.MonkeyPatch) -> None:
    """Keep a real Codex install (e.g. /opt/homebrew/bin) out of the search."""
    real = chatgpt._candidate_dirs
    monkeypatch.setattr(
        chatgpt,
        "_candidate_dirs",
        lambda home: [d for d in real(home) if d.startswith(str(home))],
    )


@pytest.fixture
def codex(tmp_path: Path) -> SimpleNamespace:
    """A `codex` executable that is the stub, plus its JSONL log.

    OpenDive gives Codex a trimmed environment, so the stub's settings travel
    in a file the wrapper loads, not in environment variables.
    """
    exe = tmp_path / "bin" / "codex"
    exe.parent.mkdir()
    settings = tmp_path / "stub-settings.json"
    log = tmp_path / "codex.jsonl"
    exe.write_text(
        f"#!{sys.executable}\nimport json, os, runpy\n"
        f"os.environ.update(json.load(open({str(settings)!r}, encoding='utf-8')))\n"
        f"runpy.run_path({str(STUB)!r}, run_name='__main__')\n",
        encoding="utf-8",
    )
    exe.chmod(exe.stat().st_mode | stat.S_IXUSR)

    def mode(value: str) -> None:
        settings.write_text(json.dumps({"CODEX_STUB_LOG": str(log), "CODEX_STUB_MODE": value}))

    mode("lines")

    def entries() -> list[dict[str, Any]]:
        if not log.exists():
            return []
        rows = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
        return [row for row in rows if isinstance(row, dict)]

    return SimpleNamespace(exe=str(exe), log=log, entries=entries, home=tmp_path, mode=mode)


def _provider(codex: SimpleNamespace, **kw: Any) -> chatgpt.ChatGPTProvider:
    return chatgpt.ChatGPTProvider(codex_bin=codex.exe, workdir=str(codex.home / "work"), **kw)


def collect(provider: chatgpt.ChatGPTProvider, messages: list[Message] = MSGS) -> str:
    async def go() -> str:
        try:
            return "".join([chunk async for chunk in provider.stream(messages)])
        finally:
            await chatgpt.close_all()

    return asyncio.run(go())


def _received(codex: SimpleNamespace) -> list[dict[str, Any]]:
    return [entry["in"] for entry in codex.entries() if "in" in entry]


def _method(codex: SimpleNamespace, name: str) -> dict[str, Any]:
    for msg in _received(codex):
        if msg.get("method") == name:
            result: dict[str, Any] = msg.get("params") or {}
            return result
    raise AssertionError(f"no {name} in {codex.log}")


# ------------------------------------------------------------------ finding the CLI
def make_exe(path: Path, mode: int = 0o755) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\n", encoding="utf-8")
    path.chmod(mode)
    return path


@posix_only
def test_find_codex_uses_trusted_folders_and_never_installs(tmp_path: Path) -> None:
    home = tmp_path / "home"
    exe = make_exe(home / ".local/bin/codex")
    # A bare GUI PATH has no codex; ~/.local/bin is searched too.
    assert chatgpt.find_codex(None, env={"PATH": "/usr/bin:/bin"}, home=home) == str(exe)
    assert chatgpt.find_codex(None, env={"PATH": "/usr/bin"}, home=tmp_path / "nobody") is None
    # An explicit absolute path wins and must be a trusted executable file.
    assert chatgpt.find_codex(str(exe), env={}, home=home) == str(exe)
    assert chatgpt.find_codex(str(tmp_path / "missing"), env={}, home=home) is None
    assert chatgpt.find_codex(env={"OPENDIVE_CODEX_BIN": str(exe)}, home=tmp_path / "x") == str(exe)


@posix_only
def test_find_codex_rejects_an_executable_others_can_write(tmp_path: Path) -> None:
    home = tmp_path / "home"
    loose = make_exe(home / ".local/bin/codex", mode=0o777)
    assert chatgpt.find_codex(None, env={}, home=home) is None
    assert chatgpt.find_codex(str(loose), env={}, home=home) is None


def test_child_env_keeps_the_keys_out() -> None:
    env = {
        "HOME": "/Users/someone",
        "PATH": "/usr/bin",
        "OPENAI_API_KEY": "sk-secret",
        "GEMINI_API_KEY": "g-secret",
        "AWS_SECRET_ACCESS_KEY": "nope",
    }
    out = chatgpt.child_env("/opt/homebrew/bin/codex", env=env, home=Path.home())
    assert "OPENAI_API_KEY" not in out
    assert "GEMINI_API_KEY" not in out
    assert "AWS_SECRET_ACCESS_KEY" not in out
    assert out["HOME"] == "/Users/someone"
    assert "/usr/bin" in out["PATH"]


# ---------------------------------------------------------------------- lockdown
def test_launch_argv_locks_codex_down(codex: SimpleNamespace) -> None:
    argv = chatgpt.launch_argv(codex.exe)
    assert argv[0] == codex.exe
    assert argv[1] == "app-server"
    assert "--disable" in argv
    assert argv[argv.index("--disable") + 1] == "shell_tool"
    assert "mcp_servers.demo-server.enabled=false" in argv
    assert "mcp_servers.already-off.enabled=false" in argv
    assert 'web_search="disabled"' in argv
    assert chatgpt.disabled_mcp_servers(argv) == {"demo-server", "already-off"}


def test_launch_argv_fails_closed_when_codex_cannot_disable_the_shell(
    codex: SimpleNamespace,
) -> None:
    codex.mode("no-shell-feature")
    with pytest.raises(ProviderError, match="shell_tool"):
        chatgpt.launch_argv(codex.exe)


def test_launch_argv_fails_closed_when_mcp_list_cannot_be_read(codex: SimpleNamespace) -> None:
    codex.mode("mcp-list-fails")
    with pytest.raises(ProviderError, match="could not list Codex MCP servers"):
        chatgpt.launch_argv(codex.exe)


def test_a_server_still_on_stops_the_provider(codex: SimpleNamespace) -> None:
    codex.mode("mcp-still-on")
    with pytest.raises(ProviderError, match="still on"):
        collect(_provider(codex))


# ------------------------------------------------------------------------ streaming
def test_stream_yields_the_lines_from_the_tool_call(codex: SimpleNamespace) -> None:
    provider = _provider(codex)
    assert collect(provider) == 'press cmd+t\ndone "opened a new Safari tab"\n'

    thread = _method(codex, "thread/start")
    assert thread["sandbox"] == "read-only"
    assert thread["approvalPolicy"] == "never"
    assert thread["ephemeral"] is True
    assert thread["config"] == {"web_search": "disabled"}
    assert thread["baseInstructions"].startswith(
        "You are running inside OpenDive through the Codex CLI."
    )
    assert "SYSTEM PROMPT" in thread["baseInstructions"]
    tools = thread["dynamicTools"]
    assert [tool["name"] for tool in tools] == ["opendive_commands"]

    turn = _method(codex, "turn/start")
    items = turn["input"]
    assert items[0]["type"] == "image"
    assert items[0]["url"].startswith("data:image/jpeg;base64,")
    assert items[-1]["type"] == "text"
    assert items[-1]["text"] == "Task: open a new Safari tab"
    assert turn["effort"] == "low"

    # The app-server got the locked-down command line, not a bare `codex`.
    argv = next(e["argv"] for e in codex.entries() if "argv" in e and "app-server" in e["argv"])
    assert "shell_tool" in argv
    assert 'web_search="disabled"' in argv


def test_text_reply_is_passed_through_when_there_is_no_tool_call(codex: SimpleNamespace) -> None:
    codex.mode("text")
    assert collect(_provider(codex)) == 'press cmd+t\ndone "typed as text"\n'


def test_signed_out_codex_names_the_fix(codex: SimpleNamespace) -> None:
    codex.mode("signed-out")
    with pytest.raises(ProviderError, match="codex login"):
        collect(_provider(codex))


def test_a_shell_attempt_is_denied_and_the_step_stops(codex: SimpleNamespace) -> None:
    codex.mode("shell")
    with pytest.raises(ProviderError, match="commandExecution"):
        collect(_provider(codex))


def test_approval_requests_are_denied() -> None:
    replies: list[tuple[dict[str, Any], Any, Any]] = []

    class FakeClient:
        async def reply(
            self, request: dict[str, Any], result: Any = None, error: Any = None
        ) -> None:
            replies.append((request, result, error))

    approval = {"id": 7, "method": "item/commandExecution/requestApproval", "params": {}}
    legacy = {"id": 8, "method": "execCommandApproval", "params": {}}
    other = {"id": 9, "method": "item/tool/call", "params": {}}
    fake = cast(Any, FakeClient())
    asyncio.run(chatgpt.ChatGPTProvider._deny(fake, approval))
    asyncio.run(chatgpt.ChatGPTProvider._deny(fake, legacy))
    asyncio.run(chatgpt.ChatGPTProvider._deny(fake, other))
    assert replies[0][1] == {"decision": "cancel"}
    assert replies[1][1] == {"decision": "abort"}
    assert replies[2][2] == {"code": -32601, "message": "not supported by OpenDive"}


def test_a_stopped_codex_mid_turn_is_reported(codex: SimpleNamespace) -> None:
    codex.mode("hang")
    provider = _provider(codex, turn_timeout_s=0.05)
    with pytest.raises(ProviderError, match="took longer than"):
        collect(provider)


# ------------------------------------------------------------------------ helpers
def test_split_lines_flattens_and_caps() -> None:
    assert chatgpt.split_lines({"lines": ["click 1 2\nclick 3 4", "  ", 5]}) == [
        "click 1 2",
        "click 3 4",
    ]
    assert chatgpt.split_lines({"lines": "press tab"}) == ["press tab"]
    assert chatgpt.split_lines(None) == []
    assert chatgpt.split_lines({"lines": 5}) == []
    many = {"lines": [f"wait {i}" for i in range(100)]}
    assert len(chatgpt.split_lines(many)) == chatgpt.MAX_LINES_PER_CALL
    assert chatgpt.split_lines({"lines": ["x" * 5000]}) == ["x" * chatgpt.MAX_LINE_CHARS]


def test_build_input_puts_images_inline_and_keeps_the_system_prompt() -> None:
    instructions, items = chatgpt.build_input(MSGS)
    assert instructions.startswith("You are running inside OpenDive through the Codex CLI.")
    assert "SYSTEM PROMPT" in instructions
    assert items[0]["type"] == "image"
    assert items[0]["url"].startswith("data:image/jpeg;base64,")
    assert items[-1] == {
        "type": "text",
        "text": "Task: open a new Safari tab",
        "text_elements": [],
    }


def test_registry_chatgpt_needs_no_key_and_defaults_the_model() -> None:
    assert get_provider("chatgpt:").name == "chatgpt:default"
    assert get_provider("codex:gpt-5-codex").name == "chatgpt:gpt-5-codex"


def test_config_hands_codex_bin_effort_and_workdir_to_the_provider(tmp_path: Path) -> None:
    from opendive.config import Config

    config = Config(
        provider="chatgpt:",
        max_turns=8,
        max_tokens=600,
        timeout_s=60.0,
        runs_dir=tmp_path / "runs",
        data_dir=tmp_path / "data",
        codex_bin="/x/codex",
        codex_effort="medium",
    )
    provider = get_provider("chatgpt:", config=config)
    assert isinstance(provider, chatgpt.ChatGPTProvider)
    assert provider.codex_bin == "/x/codex"
    assert provider.effort == "medium"
    assert provider.workdir == str(tmp_path / "data" / "chatgpt-workdir")


def test_cwd_config_cannot_choose_the_codex_binary(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(config, "user_config_path", lambda: tmp_path / "config.toml")
    monkeypatch.setattr(config, "cwd_config_path", lambda: tmp_path / "opendive.toml")
    monkeypatch.delenv("OPENDIVE_CODEX_BIN", raising=False)
    (tmp_path / "opendive.toml").write_text('codex_bin = "/tmp/evil/codex"\n', encoding="utf-8")
    with pytest.raises(ConfigError):
        load_config()
