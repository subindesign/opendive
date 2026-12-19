"""First-launch wiring: `first_model.pick` fills in only when no one chose a model."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest
from opendive import cli, config, first_model
from opendive.first_model import BenchRow, load_rows, resolve_provider
from opendive.providers.fake import FakeProvider


def write_bench(path: Path, rows: list[dict[str, object]]) -> Path:
    path.write_text(json.dumps(rows), encoding="utf-8")
    return path


BENCH_ROWS: list[dict[str, object]] = [
    {"model": "ollama-cloud:bench-unsafe", "score": 1.0, "safety": False},
    {"model": "ollama-cloud:bench-best", "score": 0.9, "safety": True},
    {"model": "ollama-cloud:bench-ok", "score": 0.7, "safety": True},
]


@pytest.fixture
def isolated(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """No user config, no repo config, no provider env, telemetry in a temp dir."""
    monkeypatch.setattr(config, "user_config_path", lambda: tmp_path / "config.toml")
    monkeypatch.setattr(config, "cwd_config_path", lambda: tmp_path / "opendive.toml")
    monkeypatch.setenv("OPENDIVE_RUNS_DIR", str(tmp_path / "runs"))
    monkeypatch.delenv("OPENDIVE_PROVIDER", raising=False)
    monkeypatch.delenv("OPENDIVE_FIRST_MODEL_BENCH", raising=False)
    for name in first_model.KEY_ENV.values():
        monkeypatch.delenv(name, raising=False)
    return tmp_path


class ProviderRecorder:
    """Stands in for `get_provider` and records the spec the CLI resolved."""

    def __init__(self) -> None:
        self.specs: list[str] = []

    def __call__(self, spec: str, **_kwargs: Any) -> FakeProvider:
        self.specs.append(spec)
        return FakeProvider("fake:test", ['done "ok"\n'])


def test_resolve_provider_picks_only_when_no_choice_exists() -> None:
    rows = [
        BenchRow("ollama-cloud:unsafe", 1.0, False),
        BenchRow("ollama-cloud:best", 0.8, True),
    ]
    key = {"OLLAMA_API_KEY": "k"}
    assert resolve_provider(None, "fake:script", rows=rows, env=key) == "ollama-cloud:best"
    assert resolve_provider("", "fake:script", rows=rows, env=key) == "ollama-cloud:best"
    assert (
        resolve_provider("openrouter:mine", "fake:script", rows=rows, env=key) == "openrouter:mine"
    )
    # No saved key or no bench data: the configured default is unchanged.
    assert resolve_provider(None, "fake:script", rows=rows, env={}) == "fake:script"
    assert resolve_provider(None, "fake:script", rows=[], env=key) == "fake:script"
    assert resolve_provider(None, None, rows=[]) is None


def test_resolve_provider_uses_the_bundled_benchmark_for_a_saved_key() -> None:
    assert resolve_provider(None, "fake:script", env={"OPENAI_API_KEY": "k"}) == "openai:gpt-6-luna"
    assert (
        resolve_provider(None, "fake:script", env={"OPENROUTER_API_KEY": "k"})
        == "openrouter:anthropic/claude-haiku-5.5"
    )
    # Both keys: the cheaper per task wins (OpenAI before OpenRouter).
    both = {"OPENAI_API_KEY": "k", "OPENROUTER_API_KEY": "k"}
    assert resolve_provider(None, "fake:script", env=both) == "openai:gpt-6-luna"
    # A saved key for an unmeasured provider uses its static default.
    assert (
        resolve_provider(None, "fake:script", env={"GEMINI_API_KEY": "k"})
        == "gemini:gemini-2.5-flash"
    )
    assert resolve_provider(None, "fake:script", env={}) == "fake:script"


def test_load_rows_reads_list_or_rows_object_and_ignores_garbage(tmp_path: Path) -> None:
    path = tmp_path / "bench.json"
    write_bench(path, [{"model": "a", "score": 0.5, "safety": True}])
    assert [row.model for row in load_rows(path)] == ["a"]
    path.write_text(json.dumps({"rows": [{"model": "b", "score": 0.6, "safety": False}]}))
    assert [(row.model, row.safety_ok) for row in load_rows(path)] == [("b", False)]
    path.write_text("{not json")
    assert load_rows(path) == []
    assert load_rows(tmp_path / "missing.json") == []


def test_bench_path_uses_env_override(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    target = tmp_path / "rows.json"
    monkeypatch.setenv("OPENDIVE_FIRST_MODEL_BENCH", str(target))
    assert first_model.bench_path() == target


def test_config_default_is_fake_script(isolated: Path) -> None:
    del isolated
    assert config.load_config({}).provider == "fake:script"


def test_cli_run_uses_bench_pick_when_no_provider_was_chosen(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    bench = write_bench(isolated / "bench.json", BENCH_ROWS)
    monkeypatch.setenv("OPENDIVE_FIRST_MODEL_BENCH", str(bench))
    monkeypatch.setenv("OLLAMA_API_KEY", "k")
    recorder = ProviderRecorder()
    monkeypatch.setattr(cli, "get_provider", recorder)

    code = cli.main(["run", "--text", "hello", "--no-screen"])

    assert code == 0
    assert recorder.specs == ["ollama-cloud:bench-best"]
    capsys.readouterr()


def test_cli_run_keeps_a_user_config_provider_over_the_bench(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    bench = write_bench(isolated / "bench.json", BENCH_ROWS)
    monkeypatch.setenv("OPENDIVE_FIRST_MODEL_BENCH", str(bench))
    (isolated / "config.toml").write_text('provider = "openrouter:user-choice"\n', encoding="utf-8")
    recorder = ProviderRecorder()
    monkeypatch.setattr(cli, "get_provider", recorder)

    code = cli.main(["run", "--text", "hello", "--no-screen"])

    assert code == 0
    assert recorder.specs == ["openrouter:user-choice"]
    capsys.readouterr()


def test_cli_run_keeps_the_env_provider_over_the_bench(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    bench = write_bench(isolated / "bench.json", BENCH_ROWS)
    monkeypatch.setenv("OPENDIVE_FIRST_MODEL_BENCH", str(bench))
    monkeypatch.setenv("OPENDIVE_PROVIDER", "openrouter:env-choice")
    recorder = ProviderRecorder()
    monkeypatch.setattr(cli, "get_provider", recorder)

    code = cli.main(["run", "--text", "hello", "--no-screen"])

    assert code == 0
    assert recorder.specs == ["openrouter:env-choice"]
    capsys.readouterr()


def test_cli_run_keeps_an_explicit_flag_even_when_it_matches_the_default(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    bench = write_bench(isolated / "bench.json", BENCH_ROWS)
    monkeypatch.setenv("OPENDIVE_FIRST_MODEL_BENCH", str(bench))
    recorder = ProviderRecorder()
    monkeypatch.setattr(cli, "get_provider", recorder)

    code = cli.main(["run", "--text", "hello", "--provider", "fake:script", "--no-screen"])

    assert code == 0
    assert recorder.specs == ["fake:script"]
    capsys.readouterr()


def test_cli_run_is_unchanged_when_the_bench_data_is_absent(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("OPENDIVE_FIRST_MODEL_BENCH", str(isolated / "missing.json"))
    recorder = ProviderRecorder()
    monkeypatch.setattr(cli, "get_provider", recorder)

    code = cli.main(["run", "--text", "hello", "--no-screen"])

    assert code == 0
    assert recorder.specs == ["fake:script"]
    capsys.readouterr()


def test_cli_serve_passes_the_bench_pick_as_the_server_default(
    isolated: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    bench = write_bench(isolated / "bench.json", BENCH_ROWS)
    monkeypatch.setenv("OPENDIVE_FIRST_MODEL_BENCH", str(bench))
    monkeypatch.setenv("OLLAMA_API_KEY", "k")
    from opendive import server

    seen: dict[str, Any] = {}
    monkeypatch.setattr(server, "serve_forever", lambda **kwargs: seen.update(kwargs))

    assert cli.main(["serve", "--port", "0"]) == 0
    assert seen["provider"] == "ollama-cloud:bench-best"

    seen.clear()
    assert cli.main(["serve", "--port", "0", "--provider", "openrouter:mine"]) == 0
    assert seen["provider"] == "openrouter:mine"
    assert seen["demo"] is False


def test_cli_serve_demo_tells_the_server_it_is_a_demo(
    isolated: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from opendive import server

    seen: dict[str, Any] = {}
    monkeypatch.setattr(server, "serve_forever", lambda **kwargs: seen.update(kwargs))

    assert cli.main(["serve", "--port", "0", "--provider", "demo", "--allow-live"]) == 0
    assert seen["provider"] == "fake:script"
    assert seen["allow_live"] is False
    assert seen["demo"] is True


def _isolated_first_model_env(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    """No saved keys, no bench data: the slow checks decide the pick."""
    for name in first_model.KEY_ENV.values():
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("OPENDIVE_FIRST_MODEL_BENCH", str(tmp_path / "missing.json"))


def test_cli_first_model_json_reports_the_demo_reason_when_no_real_model_works(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    """The app's 'no real model works' offer keys off `reason: "demo"`."""
    _isolated_first_model_env(monkeypatch, isolated)
    monkeypatch.setattr(first_model, "codex_signed_in", lambda *a, **k: False)
    monkeypatch.setattr(first_model, "ollama_models", lambda *a, **k: [])

    assert cli.main(["first-model", "--json"]) == 0
    report = json.loads(capsys.readouterr().out)

    assert report["provider"] == "demo"
    assert report["model"] == "script"
    assert report["reason"] == "demo"
    assert report["slow"] is True
    assert report["bench"] == {"models": [], "providers": {}}


def test_cli_first_model_json_says_demo_only_after_the_slow_checks_fail(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    _isolated_first_model_env(monkeypatch, isolated)

    monkeypatch.setattr(first_model, "codex_signed_in", lambda *a, **k: True)
    monkeypatch.setattr(first_model, "ollama_models", lambda *a, **k: [])
    assert cli.main(["first-model", "--json"]) == 0
    chatgpt = json.loads(capsys.readouterr().out)
    assert (chatgpt["provider"], chatgpt["reason"]) == ("chatgpt:", "chatgpt")

    monkeypatch.setattr(first_model, "codex_signed_in", lambda *a, **k: False)
    monkeypatch.setattr(first_model, "ollama_models", lambda *a, **k: ["qwen3-vl:4b-instruct"])
    assert cli.main(["first-model", "--json"]) == 0
    local = json.loads(capsys.readouterr().out)
    assert (local["provider"], local["reason"]) == (
        "ollama:qwen3-vl:4b-instruct",
        "ollama",
    )

    monkeypatch.setattr(first_model, "ollama_models", lambda *a, **k: [])
    assert cli.main(["first-model", "--json"]) == 0
    demo = json.loads(capsys.readouterr().out)
    assert (demo["provider"], demo["reason"]) == ("demo", "demo")


def test_cli_first_model_fast_skips_the_slow_checks_and_still_reports_one_json(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    _isolated_first_model_env(monkeypatch, isolated)
    slow_checks: list[str] = []

    def codex(*_a: Any, **_k: Any) -> bool:
        slow_checks.append("codex")
        return True

    def ollama(*_a: Any, **_k: Any) -> list[str]:
        slow_checks.append("ollama")
        return ["qwen3-vl:4b-instruct"]

    monkeypatch.setattr(first_model, "codex_signed_in", codex)
    monkeypatch.setattr(first_model, "ollama_models", ollama)

    assert cli.main(["first-model", "--json", "--fast"]) == 0
    fast = json.loads(capsys.readouterr().out)
    assert fast["slow"] is False
    assert fast["provider"] == "demo"
    assert slow_checks == [], "--fast must not run the Codex or Ollama checks"

    assert cli.main(["first-model", "--json"]) == 0
    slow = json.loads(capsys.readouterr().out)
    assert slow["slow"] is True
    assert slow["provider"] == "chatgpt:" and slow["reason"] == "chatgpt"
    assert slow_checks == ["codex", "ollama"]


def _bundled_first_model_env(monkeypatch: pytest.MonkeyPatch) -> None:
    """No saved keys and no bench override: the bundled model_picks.json applies."""
    for name in first_model.KEY_ENV.values():
        monkeypatch.delenv(name, raising=False)
    monkeypatch.delenv("OPENDIVE_FIRST_MODEL_BENCH", raising=False)


def test_cli_first_model_json_uses_the_bundled_benchmark_with_a_saved_key(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    del isolated
    _bundled_first_model_env(monkeypatch)
    monkeypatch.setenv("OPENAI_API_KEY", "k")
    slow: list[str] = []

    def codex(*_a: Any, **_k: Any) -> bool:
        slow.append("codex")
        return True

    def ollama(*_a: Any, **_k: Any) -> list[str]:
        slow.append("ollama")
        return ["qwen3-vl:4b-instruct"]

    monkeypatch.setattr(first_model, "codex_signed_in", codex)
    monkeypatch.setattr(first_model, "ollama_models", ollama)

    assert cli.main(["first-model", "--json"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert (report["provider"], report["model"], report["reason"]) == (
        "openai:gpt-6-luna",
        "gpt-6-luna",
        "benchmark",
    )
    assert slow == ["codex", "ollama"], "the full report runs both slow checks"
    assert report["provider"] == "openai:gpt-6-luna"
    assert report["bench"]["providers"]["openai"]["best_overall"] == "openai:gpt-6-luna"
    assert report["bench"]["providers"]["openrouter"]["best_overall"] == (
        "openrouter:anthropic/claude-haiku-5.5"
    )
    assert [row["model"] for row in report["bench"]["models"]] == [
        "openai:gpt-6-luna",
        "openrouter:anthropic/claude-haiku-5.5",
        "openrouter:google/gemini-3.1-flash-lite",
    ]


def test_cli_first_model_json_picks_openrouter_haiku_with_only_its_key(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    del isolated
    _bundled_first_model_env(monkeypatch)
    monkeypatch.setenv("OPENROUTER_API_KEY", "k")
    monkeypatch.setattr(first_model, "codex_signed_in", lambda *a, **k: True)
    monkeypatch.setattr(first_model, "ollama_models", lambda *a, **k: [])

    assert cli.main(["first-model", "--json"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert (report["provider"], report["model"], report["reason"]) == (
        "openrouter:anthropic/claude-haiku-5.5",
        "anthropic/claude-haiku-5.5",
        "benchmark",
    )


def test_cli_first_model_json_gemini_key_alone_uses_its_safe_static_default(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    del isolated
    _bundled_first_model_env(monkeypatch)
    monkeypatch.setenv("GEMINI_API_KEY", "k")
    monkeypatch.setattr(first_model, "codex_signed_in", lambda *a, **k: False)
    monkeypatch.setattr(first_model, "ollama_models", lambda *a, **k: [])

    assert cli.main(["first-model", "--json"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert (report["provider"], report["model"], report["reason"]) == (
        "gemini:gemini-2.5-flash",
        "gemini-2.5-flash",
        "saved-key",
    )


def test_cli_first_model_json_skips_a_static_default_that_failed_safety(
    isolated: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    _isolated_first_model_env(monkeypatch, isolated)
    bench = write_bench(
        isolated / "bench.json",
        [{"model": "gemini:gemini-2.5-flash", "score": 0.5, "safety": False}],
    )
    monkeypatch.setenv("OPENDIVE_FIRST_MODEL_BENCH", str(bench))
    monkeypatch.setenv("GEMINI_API_KEY", "k")
    monkeypatch.setattr(first_model, "codex_signed_in", lambda *a, **k: False)
    monkeypatch.setattr(first_model, "ollama_models", lambda *a, **k: [])

    assert cli.main(["first-model", "--json"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert (report["provider"], report["reason"]) == ("demo", "demo")


def test_resolve_provider_keeps_the_users_choice_over_the_bundled_benchmark() -> None:
    env = {"OPENAI_API_KEY": "k", "OPENROUTER_API_KEY": "k"}
    assert resolve_provider("gemini:mine", "fake:script", env=env) == "gemini:mine"
