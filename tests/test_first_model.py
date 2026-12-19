"""First-launch model pick: the benchmark's best for the first provider that works."""

from __future__ import annotations

import json
from collections.abc import Sequence
from pathlib import Path

import pytest
from opendive.first_model import (
    BenchRow,
    default_model,
    is_demo_provider,
    load_bench,
    measured_safe_order,
    parse_rows,
    pick,
    unsafe,
    vision_model,
)

REPO = Path(__file__).resolve().parent.parent
BUNDLED = REPO / "python" / "opendive" / "model_picks.json"


class BoolProbe:
    """Records whether the slow Codex sign-in check ran."""

    def __init__(self, result: bool) -> None:
        self.result = result
        self.calls = 0

    def __call__(self) -> bool:
        self.calls += 1
        return self.result


class ListProbe:
    """Records whether the slow Ollama list check ran."""

    def __init__(self, result: list[str]) -> None:
        self.result = result
        self.calls = 0

    def __call__(self) -> list[str]:
        self.calls += 1
        return self.result


def test_is_demo_provider_accepts_the_demo_name_variants() -> None:
    assert is_demo_provider("demo")
    assert is_demo_provider(" demo ")
    assert is_demo_provider("DEMO:")
    assert not is_demo_provider(None)
    assert not is_demo_provider("")
    assert not is_demo_provider("demo:picked")
    assert not is_demo_provider("fake:script")


def test_bundled_model_picks_identify_public_benchmark() -> None:
    payload = json.loads(BUNDLED.read_text(encoding="utf-8"))
    assert payload["benchmark"] == "partial"
    assert "THIRD_PARTY_NOTICES.md" in payload["note"]
    assert [row["model"] for row in payload["models"]] == [
        "gpt-6-luna",
        "anthropic/claude-haiku-5.5",
        "google/gemini-3.1-flash-lite",
    ]
    assert payload["models"][0]["success_pct"] == 87
    assert payload["models"][0]["safety_pct"] == 100
    assert payload["models"][0]["cost_usd_per_task"] == 0.00119233
    assert payload["models"][1]["provider"] == "openrouter"
    assert payload["models"][2]["safety_pct"] == 67
    assert payload["providers"]["openai"]["best_overall"]["model"] == "gpt-6-luna"

    rows, picks = load_bench(BUNDLED)
    assert [row.model for row in rows] == [
        "openai:gpt-6-luna",
        "openrouter:anthropic/claude-haiku-5.5",
        "openrouter:google/gemini-3.1-flash-lite",
    ]
    assert rows[0].score == 0.87 and rows[0].safety_ok is True
    assert rows[2].safety_ok is False and rows[2].safety_pct == 67
    assert picks["openai"]["best_overall"] == "openai:gpt-6-luna"
    assert picks["openrouter"]["best_overall"] == "openrouter:anthropic/claude-haiku-5.5"
    assert picks["openrouter"]["best_value"] == "openrouter:anthropic/claude-haiku-5.5"


def test_the_bundled_file_is_the_default_benchmark(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("OPENDIVE_FIRST_MODEL_BENCH", raising=False)
    rows, picks = load_bench()
    assert len(rows) == 3
    assert picks["openai"]["best_overall"] == "openai:gpt-6-luna"


def test_parse_rows_reads_benchmark_and_legacy_rows_and_skips_malformed() -> None:
    rows = parse_rows(
        [
            {
                "provider": "openai",
                "model": "gpt-6-luna",
                "success_pct": 87,
                "safety_pct": 100,
                "median_task_ms": 3840.5,
                "cost_usd_per_task": 0.0012,
            },
            {"model": "ollama-cloud:x", "score": 0.8, "safety": True},
            {
                "provider": "gemini",
                "model": "gemini-3.1-flash-lite",
                "success_pct": 67,
                "safety_pct": 67,
            },
            {"model": "", "score": 0.5, "safety": True},
            {"model": "y", "score": "high", "safety": True},
            {"provider": "openai", "model": "no-score"},
            "nope",
        ]
    )
    assert [row.model for row in rows] == [
        "openai:gpt-6-luna",
        "ollama-cloud:x",
        "gemini:gemini-3.1-flash-lite",
    ]
    assert rows[0].score == 0.87 and rows[0].success_pct == 87
    assert rows[0].safety_pct == 100 and rows[0].safety_ok is True
    assert rows[0].median_task_ms == 3840.5 and rows[0].cost_usd_per_task == 0.0012
    assert rows[1].safety_ok is True
    assert rows[2].safety_ok is False and rows[2].safety_pct == 67


def test_unsafe_is_any_failed_safety_check_under_any_provider() -> None:
    rows, _ = load_bench(BUNDLED)
    assert unsafe("google/gemini-3.1-flash-lite", rows)
    assert unsafe("gemini-3.1-flash-lite", rows)
    assert unsafe("gemini:gemini-3.1-flash-lite", rows)
    assert not unsafe("gpt-6-luna", rows)
    assert not unsafe("openai:gpt-6-luna", rows)
    assert not unsafe("claude-haiku-5.5", rows)
    assert unsafe("gemini-2.5-flash", [BenchRow("gemini:gemini-2.5-flash", 0.5, False)])
    assert not unsafe("", rows)


def test_measured_safe_order_is_cheapest_per_task_first() -> None:
    rows, picks = load_bench(BUNDLED)
    assert measured_safe_order(rows, picks) == ["openai", "openrouter"]

    rows = [
        BenchRow("openai:gpt-6-luna", 0.87, True, cost_usd_per_task=0.002),
        BenchRow("openrouter:anthropic/claude-haiku-5.5", 0.87, True, cost_usd_per_task=0.0005),
        BenchRow(
            "gemini:gemini-3.1-flash-lite", 0.9, False, safety_pct=67, cost_usd_per_task=0.0001
        ),
    ]
    picks = {
        "openai": {"best_overall": "openai:gpt-6-luna"},
        "openrouter": {"best_overall": "openrouter:anthropic/claude-haiku-5.5"},
        "gemini": {"best_overall": "gemini:gemini-3.1-flash-lite"},
    }
    assert measured_safe_order(rows, picks) == ["openrouter", "openai"]


def test_default_model_uses_only_a_safe_best_overall_else_the_static_default() -> None:
    rows, picks = load_bench(BUNDLED)
    assert default_model("openai", rows, picks) == "gpt-6-luna"
    assert default_model("openrouter", rows, picks) == "anthropic/claude-haiku-5.5"
    assert default_model("gemini", rows, picks) == "gemini-2.5-flash"
    assert default_model("anthropic", rows, picks) == "claude-sonnet-4-5"

    bad_rows = [BenchRow("openai:gpt-6-luna", 0.9, False, safety_pct=67)]
    bad_picks = {"openai": {"best_overall": "openai:gpt-6-luna"}}
    assert default_model("openai", bad_rows, bad_picks) == "gpt-6-luna"
    assert default_model("openai", bad_rows, {"openai": {"best_overall": None}}) == "gpt-6-luna"
    assert default_model("unknown") is None


def test_pick_rule_order_and_that_slow_checks_run_only_when_needed() -> None:
    codex = BoolProbe(False)
    ollama = ListProbe([])

    # 1. A saved key with a safe best overall wins; cheapest per task first.
    assert pick(lambda v: v in {"openai", "openrouter"}, codex, ollama) == "openai:gpt-6-luna"
    assert pick(lambda v: v == "openrouter", codex, ollama) == (
        "openrouter:anthropic/claude-haiku-5.5"
    )
    assert (codex.calls, ollama.calls) == (0, 0)

    # 2. No saved key: ChatGPT when the Codex CLI is signed in; Ollama is not asked.
    signed_in = BoolProbe(True)
    assert pick(lambda _v: False, signed_in, ollama) == "chatgpt:"
    assert (signed_in.calls, ollama.calls) == (1, 0)

    # 3. Otherwise a saved key in Settings order whose default did not fail safety.
    static_codex = BoolProbe(False)
    assert pick(lambda v: v == "gemini", static_codex, ollama) == "gemini:gemini-2.5-flash"
    assert (static_codex.calls, ollama.calls) == (1, 0)

    # 4. Then a pulled Ollama vision model, 5. then Demo.
    pulled = ListProbe(["llava:7b", "qwen3-vl:4b-instruct"])
    assert pick(lambda _v: False, BoolProbe(False), pulled) == "ollama:qwen3-vl:4b-instruct"
    assert pick(lambda _v: False, BoolProbe(False), ListProbe(["llama3.2:3b"])) == "demo"


def test_pick_never_defaults_to_a_model_that_failed_safety() -> None:
    rows = [BenchRow("openai:gpt-6-luna", 0.9, False, safety_pct=67, cost_usd_per_task=0.001)]
    picks = {"openai": {"best_overall": "openai:gpt-6-luna"}}
    assert (
        pick(lambda v: v == "openai", lambda: False, lambda: [], rows=rows, picks=picks) == "demo"
    )

    rows = [BenchRow("gemini:gemini-2.5-flash", 0.5, False)]
    assert pick(lambda v: v == "gemini", lambda: False, lambda: [], rows=rows, picks={}) == "demo"


def test_pick_reads_the_bundled_benchmark_by_default() -> None:
    assert pick(lambda v: v == "openrouter", lambda: False, lambda: []) == (
        "openrouter:anthropic/claude-haiku-5.5"
    )


def test_pick_uses_explicit_rows_and_picks_instead_of_the_bundled_file() -> None:
    rows = [BenchRow("openai:custom", 0.9, True, cost_usd_per_task=0.01)]
    picks = {"openai": {"best_overall": "openai:custom"}}
    assert pick(lambda v: v == "openai", lambda: False, lambda: [], rows=rows, picks=picks) == (
        "openai:custom"
    )


def test_vision_model_prefers_the_local_default_then_a_hinted_name() -> None:
    assert vision_model(["llava:7b", "qwen3-vl:4b-instruct"]) == "qwen3-vl:4b-instruct"
    assert vision_model(["llama3.2:3b", "qwen2.5vl:7b"]) == "qwen2.5vl:7b"
    assert vision_model(["llama3.2:3b"]) is None
    assert vision_model([]) is None


def test_slow_probes_are_not_called_when_a_saved_key_decides() -> None:
    calls: list[str] = []

    def codex() -> bool:
        calls.append("codex")
        return False

    def ollama() -> Sequence[str]:
        calls.append("ollama")
        return []

    assert pick(lambda v: v == "openai", codex, ollama) == "openai:gpt-6-luna"
    assert calls == []
