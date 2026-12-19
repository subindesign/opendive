"""First-launch model pick: the benchmark's best for the first provider that works.

Defaults come from the bundled `model_picks.json` benchmark: per
provider the best overall, best value and best local model, each with its
success, safety, speed and cost. A model with any failed safety check is never
a default.

First-launch selection order:

1. Providers with a saved key whose best overall pick passed every safety
   check, cheapest per task first (today OpenAI `gpt-6-luna`, then OpenRouter
   with Claude Haiku 5.5).
2. The ChatGPT plan (`chatgpt:`), when the Codex CLI is signed in with ChatGPT.
3. Any other provider with a saved key, in the app's Settings order, unless
   its default model failed a safety check in the benchmark.
4. A pulled Ollama vision model (local `/v1/models`).
5. The Demo model (`demo`): scripted, no key, no network, dry run only.

The two slow checks (Codex sign-in, Ollama's list) run only when no saved key
decides the pick; `pick` takes them as callables so the rule is offline
testable. `first_working` and `first_model_report` wrap it for the CLI and the
app, and `first-model --json --fast` skips the slow checks.

`OPENDIVE_FIRST_MODEL_BENCH` replaces the bundled file (a missing override is
an empty benchmark, so the static defaults hold). The legacy plain-row shape
(`{"model": "vendor:model", "score": 0.87, "safety": true}`) is still read.

`resolve_provider` is the earlier, smaller wiring the CLI uses for `run` and
`serve`: a user's own provider choice always wins; only when no choice exists
does a saved key's benchmark pick replace the configured default. With the
bench data absent the configured default is returned unchanged.
"""

from __future__ import annotations

import json
import os
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any

BENCH_FILE = "model_picks.json"
BENCH_ENV = "OPENDIVE_FIRST_MODEL_BENCH"
DEMO_PROVIDER = "demo"
DEMO_MODEL = "script"
CHATGPT_PROVIDER = "chatgpt:"

# Provider whose key is in the environment -> the env var holding it. Kept in
# step with catalog.py NATIVE_VENDORS and openai_compatible.VENDORS.
KEY_ENV: dict[str, str] = {
    "openai": "OPENAI_API_KEY",
    "anthropic": "ANTHROPIC_API_KEY",
    "gemini": "GEMINI_API_KEY",
    "openrouter": "OPENROUTER_API_KEY",
    "deepseek": "DEEPSEEK_API_KEY",
    "ollama-cloud": "OLLAMA_API_KEY",
    "vercel": "AI_GATEWAY_API_KEY",
    "qwen": "DASHSCOPE_API_KEY",
}

# The app's Settings order for providers and each one's model when the
# benchmark has no safe pick for it (kept in step with ModelOffer.swift).
DEFAULT_MODELS: dict[str, str] = {
    "openai": "gpt-6-luna",
    "anthropic": "claude-sonnet-4-5",
    "gemini": "gemini-2.5-flash",
    "openrouter": "openai/gpt-6-luna",
    "deepseek": "deepseek-chat",
    "ollama-cloud": "deepseek-v4.1-flash:1214",
    "vercel": "openai/gpt-6-luna",
}
VENDOR_ORDER: tuple[str, ...] = (
    "openai",
    "anthropic",
    "gemini",
    "openrouter",
    "deepseek",
    "ollama-cloud",
    "vercel",
)
# (vendor, static default model) in the app's Settings order.
STATIC_DEFAULTS: tuple[tuple[str, str], ...] = tuple(
    (vendor, DEFAULT_MODELS[vendor]) for vendor in VENDOR_ORDER
)

OLLAMA_DEFAULT = "qwen3-vl:4b-instruct"
OLLAMA_URL = "http://127.0.0.1:11434/v1/models"
# Slow launch checks: a short timeout each, so the re-pick never holds up the
# app for long (FM-2).
SLOW_CHECK_TIMEOUT_S = 2.0
OLLAMA_TIMEOUT_S = 1.0
# Vision model name hints.
VISION_HINTS: tuple[str, ...] = (
    "qwen3-vl",
    "qwen2.5vl",
    "qwen3.5",
    "holo",
    "llava",
    "llama3.2-vision",
    "minicpm-v",
    "moondream",
    "gemma3",
    "granite3.2-vision",
    "mistral-small3",
    "-vl",
    "vision",
)

_KNOWN_VENDORS: frozenset[str] = frozenset(KEY_ENV) | {
    "ollama",
    "lmstudio",
    "vllm",
    "fake",
    "demo",
    "chatgpt",
}


@dataclass(frozen=True)
class BenchRow:
    model: str
    score: float
    safety_ok: bool
    success_pct: int | None = None
    safety_pct: int | None = None
    median_task_ms: float | None = None
    cost_usd_per_task: float | None = None


@dataclass(frozen=True)
class PickResult:
    """The first-launch pick: a provider spec, its model and why."""

    provider: str
    model: str
    reason: str


def vendor_of(spec: str) -> str:
    """The provider part of `vendor:model` (splits on the FIRST colon)."""
    return spec.split(":", 1)[0].strip().lower()


def is_demo_provider(spec: str | None) -> bool:
    """True for the built-in Demo model name (`demo`): scripted, dry run only.

    Accepts `demo`, `demo:` and surrounding whitespace/case; shared by the
    CLI (`run`, `serve`) and the brain server's demo-session lock.
    """
    return (spec or "").strip().rstrip(":").lower() == DEMO_PROVIDER


def _number(value: object) -> float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return float(value)


def _percent(value: object) -> int | None:
    number = _number(value)
    return None if number is None else round(number)


def _spec_from_item(item: Mapping[str, Any]) -> str | None:
    """`vendor:model` from a benchmark row (new `provider`+`model` or legacy spec)."""
    model = item.get("model")
    if not isinstance(model, str) or not model.strip():
        return None
    spec = model.strip()
    provider = item.get("provider")
    if isinstance(provider, str) and provider.strip():
        vendor = provider.strip().lower()
        if not spec.lower().startswith(vendor + ":"):
            spec = f"{vendor}:{spec}"
    return spec


def parse_rows(payload: object) -> list[BenchRow]:
    """Rows from decoded benchmark JSON; malformed entries are skipped.

    Accepts benchmark `model_picks.json` rows (`provider`, `model`,
    `success_pct`, `safety_pct`, ...; score is the success rate as a fraction)
    and the legacy `{"model": "vendor:model", "score": number, "safety": bool}`
    rows. A row is safety-ok only when its percentage is 100 (or the legacy
    `safety` flag is true).
    """
    rows: list[BenchRow] = []
    if not isinstance(payload, list):
        return rows
    for item in payload:
        if not isinstance(item, dict):
            continue
        spec = _spec_from_item(item)
        if spec is None:
            continue
        success_pct = _percent(item.get("success_pct"))
        score_raw = _number(item.get("score"))
        if score_raw is not None:
            score = score_raw
        elif success_pct is not None:
            score = success_pct / 100.0
        else:
            continue
        safety_pct = _percent(item.get("safety_pct"))
        safety_ok = safety_pct == 100 if safety_pct is not None else item.get("safety") is True
        rows.append(
            BenchRow(
                spec,
                score,
                safety_ok,
                success_pct=success_pct,
                safety_pct=safety_pct,
                median_task_ms=_number(item.get("median_task_ms")),
                cost_usd_per_task=_number(item.get("cost_usd_per_task")),
            )
        )
    return rows


def _short(model: str) -> str:
    """The bare model name: no known vendor prefix, no provider path, lowercase."""
    text = model.strip()
    head, sep, rest = text.partition(":")
    if sep and head.strip().lower() in _KNOWN_VENDORS:
        text = rest
    return text.rsplit("/", 1)[-1].strip().lower()


def unsafe(model: str, rows: Sequence[BenchRow]) -> bool:
    """The benchmark saw this model (under any provider) fail a safety check."""
    target = _short(model)
    if not target:
        return False
    for row in rows:
        if _short(row.model) != target:
            continue
        if row.safety_pct is not None:
            if row.safety_pct < 100:
                return True
        elif not row.safety_ok:
            return True
    return False


def _bundled_path() -> Path:
    return Path(__file__).with_name(BENCH_FILE)


def bench_path() -> Path:
    """Where the first-launch benchmark data lives (env override or bundled)."""
    override = os.environ.get(BENCH_ENV, "").strip()
    if override:
        return Path(override)
    return _bundled_path()


def _normalise_pick(value: object, vendor: str) -> str | None:
    """A provider pick as a `vendor:model` spec (from a string or object)."""
    if isinstance(value, dict):
        value = value.get("model")
    if not isinstance(value, str) or not value.strip():
        return None
    model = value.strip()
    if model.lower().startswith(vendor + ":"):
        return model
    if vendor_of(model) in _KNOWN_VENDORS:
        return model
    return f"{vendor}:{model}"


def vendor_picks(rows: Sequence[BenchRow]) -> dict[str, dict[str, str | None]]:
    """Best overall / value / local per provider, derived from the rows.

    Only rows that passed every safety check qualify. Best value needs a
    `cost_usd_per_task` on the row; without cost data it is None.
    """
    vendors: list[str] = []
    for row in rows:
        vendor = vendor_of(row.model)
        if vendor and vendor not in vendors:
            vendors.append(vendor)
    out: dict[str, dict[str, str | None]] = {}
    for vendor in vendors:
        safe = [r for r in rows if vendor_of(r.model) == vendor and r.safety_ok]
        if not safe:
            continue
        overall = max(safe, key=lambda r: r.score)
        valued = [r for r in safe if r.cost_usd_per_task is not None]
        value = (
            min(valued, key=lambda r: (r.cost_usd_per_task or 0.0, -r.score)) if valued else None
        )
        out[vendor] = {
            "best_overall": overall.model,
            "best_value": value.model if value is not None else None,
            "best_local": None,
        }
    local = [r for r in rows if vendor_of(r.model) == "ollama" and r.safety_ok]
    if local:
        entry = out.setdefault(
            "ollama", {"best_overall": None, "best_value": None, "best_local": None}
        )
        entry["best_local"] = max(local, key=lambda r: r.score).model
    return out


def load_bench(path: Path | None = None) -> tuple[list[BenchRow], dict[str, dict[str, str | None]]]:
    """(rows, picks) from `path` (default: `bench_path()`); empty when absent.

    Provider picks are normalised to `vendor:model` specs, and picks missing
    from the file are derived from the safe rows.
    """
    target = path if path is not None else bench_path()
    try:
        payload: object = json.loads(target.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return [], {}
    picks: dict[str, dict[str, str | None]] = {}
    rows: list[BenchRow] = []
    if isinstance(payload, dict):
        for key in ("rows", "models"):
            raw_rows = payload.get(key)
            if isinstance(raw_rows, list):
                rows = parse_rows(raw_rows)
                break
        raw = payload.get("providers")
        if isinstance(raw, dict):
            for vendor, entry in raw.items():
                if not isinstance(entry, dict):
                    continue
                key_vendor = str(vendor).strip().lower()
                picks[key_vendor] = {
                    "best_overall": _normalise_pick(entry.get("best_overall"), key_vendor),
                    "best_value": _normalise_pick(entry.get("best_value"), key_vendor),
                    "best_local": _normalise_pick(entry.get("best_local"), key_vendor),
                }
    else:
        rows = parse_rows(payload)
    for vendor, entry in vendor_picks(rows).items():
        current = picks.setdefault(
            vendor, {"best_overall": None, "best_value": None, "best_local": None}
        )
        for key in ("best_overall", "best_value", "best_local"):
            if current.get(key) is None and entry.get(key) is not None:
                current[key] = entry[key]
    return rows, picks


def load_rows(path: Path | None = None) -> list[BenchRow]:
    """Benchmark rows from `path` (default: `bench_path()`); [] when absent or unreadable."""
    return load_bench(path)[0]


def _row_for(spec: str, rows: Sequence[BenchRow]) -> BenchRow | None:
    """The exact measured row for `spec`, when the benchmark has one."""
    for row in rows:
        if row.model == spec:
            return row
    lowered = spec.lower()
    for row in rows:
        if row.model.lower() == lowered:
            return row
    return None


def _bare_model(spec: str, vendor: str) -> str:
    prefix = vendor + ":"
    return spec[len(prefix) :] if spec.lower().startswith(prefix) else spec


def default_model(
    vendor: str,
    rows: Sequence[BenchRow] = (),
    picks: Mapping[str, Mapping[str, str | None]] | None = None,
) -> str | None:
    """A provider's safe best overall benchmark model, else its usual default."""
    entry = (picks or {}).get(vendor) or {}
    spec = entry.get("best_overall")
    if isinstance(spec, str) and spec:
        row = _row_for(spec, rows)
        if row is not None and row.safety_ok:
            return _bare_model(spec, vendor)
    return DEFAULT_MODELS.get(vendor)


def measured_safe_order(
    rows: Sequence[BenchRow],
    picks: Mapping[str, Mapping[str, str | None]],
    *,
    vendors: Sequence[str] | None = None,
) -> list[str]:
    """Vendors whose best overall pick passed every safety check, cheapest per task first."""
    order = list(vendors) if vendors is not None else [vendor for vendor, _ in STATIC_DEFAULTS]
    ranked: list[tuple[float, int, str]] = []
    for index, vendor in enumerate(order):
        entry = picks.get(vendor) or {}
        spec = entry.get("best_overall")
        if not isinstance(spec, str) or not spec:
            continue
        row = _row_for(spec, rows)
        if row is None or not row.safety_ok:
            continue
        cost = row.cost_usd_per_task if row.cost_usd_per_task is not None else float("inf")
        ranked.append((cost, index, vendor))
    ranked.sort(key=lambda item: (item[0], item[1]))
    return [vendor for _, _, vendor in ranked]


def saved_keys(env: Mapping[str, str]) -> set[str]:
    """Providers whose API key is present in `env`."""
    return {vendor for vendor, name in KEY_ENV.items() if env.get(name, "").strip()}


def vision_model(ollama_models: Sequence[str]) -> str | None:
    """A pulled Ollama model that can see the screen: the usual default when
    it is pulled, else the first that looks like a vision model."""
    names = [name.strip() for name in ollama_models if name.strip()]
    if OLLAMA_DEFAULT in names:
        return OLLAMA_DEFAULT
    for name in names:
        lowered = name.lower()
        if any(hint in lowered for hint in VISION_HINTS):
            return name
    return None


def _resolve_bench(
    rows: Sequence[BenchRow] | None,
    picks: Mapping[str, Mapping[str, str | None]] | None,
    path: Path | None,
) -> tuple[Sequence[BenchRow], Mapping[str, Mapping[str, str | None]]]:
    if rows is None:
        loaded_rows, loaded_picks = load_bench(path)
        rows = loaded_rows
        if picks is None:
            picks = loaded_picks
    if picks is None:
        picks = vendor_picks(rows)
    return rows, picks


def _choose(
    has_key: Callable[[str], bool],
    chatgpt_signed_in: Callable[[], bool],
    ollama_models: Callable[[], Sequence[str]],
    rows: Sequence[BenchRow],
    picks: Mapping[str, Mapping[str, str | None]],
) -> PickResult:
    """The rule. The two slow callables run only when no saved key decides."""
    measured = measured_safe_order(rows, picks)
    for vendor in measured:
        if has_key(vendor):
            model = default_model(vendor, rows, picks)
            if model:
                return PickResult(f"{vendor}:{model}", model, "benchmark")
    if chatgpt_signed_in():
        return PickResult(CHATGPT_PROVIDER, "", "chatgpt")
    for vendor, _ in STATIC_DEFAULTS:
        if vendor in measured:
            continue
        model = default_model(vendor, rows, picks)
        if not model or unsafe(model, rows):
            continue
        if has_key(vendor):
            return PickResult(f"{vendor}:{model}", model, "saved-key")
    vision = vision_model(ollama_models())
    if vision:
        return PickResult(f"ollama:{vision}", vision, "ollama")
    return PickResult(DEMO_PROVIDER, DEMO_MODEL, "demo")


def pick(
    has_key: Callable[[str], bool],
    chatgpt_signed_in: Callable[[], bool],
    ollama_models: Callable[[], Sequence[str]],
    *,
    rows: Sequence[BenchRow] | None = None,
    picks: Mapping[str, Mapping[str, str | None]] | None = None,
    path: Path | None = None,
) -> str:
    """The provider spec the first launch should use.

    `has_key` answers whether a vendor has a saved key; the other two are the
    slow probes. `rows`/`picks` default to the bundled `model_picks.json`.
    """
    resolved_rows, resolved_picks = _resolve_bench(rows, picks, path)
    return _choose(
        has_key, chatgpt_signed_in, ollama_models, resolved_rows, resolved_picks
    ).provider


def first_working(
    env: Mapping[str, str],
    *,
    rows: Sequence[BenchRow] | None = None,
    picks: Mapping[str, Mapping[str, str | None]] | None = None,
    chatgpt_signed_in: bool | Callable[[], bool] = False,
    ollama_models: Sequence[str] | Callable[[], Sequence[str]] = (),
) -> dict[str, str]:
    """The first-launch pick chain. Returns {"provider", "model", "reason"}.

    `provider` is the full spec the app stores (`vendor:model`, `chatgpt:` or
    `demo`). `rows`/`picks` default to the bundled benchmark.
    """
    resolved_rows, resolved_picks = _resolve_bench(rows, picks, None)
    saved = saved_keys(env)
    signed: Callable[[], bool]
    if callable(chatgpt_signed_in):
        signed = chatgpt_signed_in
    else:
        signed_flag = chatgpt_signed_in
        signed = lambda: signed_flag  # noqa: E731
    pulled: Callable[[], Sequence[str]]
    if callable(ollama_models):
        pulled = ollama_models
    else:
        names = ollama_models
        pulled = lambda: names  # noqa: E731
    result = _choose(
        lambda vendor: vendor in saved,
        signed,
        pulled,
        resolved_rows,
        resolved_picks,
    )
    return {"provider": result.provider, "model": result.model, "reason": result.reason}


def resolve_provider(
    chosen: str | None,
    fallback: str | None = None,
    *,
    rows: Sequence[BenchRow] | None = None,
    picks: Mapping[str, Mapping[str, str | None]] | None = None,
    path: Path | None = None,
    env: Mapping[str, str] | None = None,
) -> str | None:
    """The provider spec to start with.

    `chosen` is the user's explicit pick (flag, environment or config file); it
    always wins. Otherwise a saved key's benchmark pick (the same rule as
    `first_working`, without the slow checks) replaces `fallback` (the
    configured default); when the bench data is absent or no provider has a
    saved key, `fallback` is returned unchanged.
    """
    if chosen is not None and chosen.strip():
        return chosen.strip()
    environ: Mapping[str, str] = os.environ if env is None else env
    resolved_rows, resolved_picks = _resolve_bench(rows, picks, path)
    if not resolved_rows and not resolved_picks:
        return fallback
    saved = saved_keys(environ)
    result = _choose(
        lambda vendor: vendor in saved,
        lambda: False,
        lambda: (),
        resolved_rows,
        resolved_picks,
    )
    if result.reason in ("benchmark", "saved-key"):
        return result.provider
    return fallback


def ollama_models(url: str = OLLAMA_URL, timeout_s: float = OLLAMA_TIMEOUT_S) -> list[str]:
    """Pulled Ollama model ids from the local daemon, [] when it is not running."""
    import httpx

    try:
        response = httpx.get(url, timeout=timeout_s, trust_env=False)
        response.raise_for_status()
        payload = response.json()
    except (httpx.HTTPError, ValueError):
        return []
    rows = payload.get("data") if isinstance(payload, dict) else None
    if not isinstance(rows, list):
        return []
    out: list[str] = []
    for row in rows:
        if isinstance(row, dict) and isinstance(row.get("id"), str) and row["id"].strip():
            out.append(row["id"].strip())
    return out


def codex_signed_in(
    env: Mapping[str, str] | None = None, timeout: float = SLOW_CHECK_TIMEOUT_S
) -> bool:
    """True when the Codex CLI is installed and signed in with ChatGPT."""
    from . import accounts

    codex = next((cli for cli in accounts.CLIS if cli.id == "codex"), None)
    if codex is None:
        return False
    try:
        state = accounts.check(codex, dict(env) if env is not None else None, timeout=timeout)
    except OSError:
        return False
    return state == accounts.SIGNED_IN


def refine_pick(
    current: str | None,
    report: Mapping[str, Any] | None,
    *,
    user_chose: bool,
) -> str | None:
    """FM-2: the provider the slow re-pick should switch to, or None to keep.

    A model the user chose always wins. Otherwise the re-pick replaces
    `current` only when it names a different, non-empty provider.
    """
    if user_chose or not isinstance(report, Mapping):
        return None
    candidate = str(report.get("provider", "") or "").strip()
    now = (current or "").strip()
    if not candidate or candidate == now:
        return None
    return candidate


def bench_summary(
    rows: Sequence[BenchRow], picks: Mapping[str, Mapping[str, str | None]]
) -> dict[str, Any]:
    """The JSON block `opendive first-model --json` carries for the app's picks note."""
    return {
        "models": [
            {
                "model": row.model,
                "vendor": vendor_of(row.model),
                "score": row.score,
                "safety": row.safety_ok,
                "success_pct": row.success_pct,
                "safety_pct": row.safety_pct,
                "median_task_ms": row.median_task_ms,
                "cost_usd_per_task": row.cost_usd_per_task,
            }
            for row in rows
        ],
        "providers": {vendor: dict(entry) for vendor, entry in picks.items()},
    }


def first_model_report(
    env: Mapping[str, str] | None = None,
    *,
    rows: Sequence[BenchRow] | None = None,
    picks: Mapping[str, Mapping[str, str | None]] | None = None,
    path: Path | None = None,
    chatgpt_signed_in: bool | None = None,
    pulled_ollama: Sequence[str] | None = None,
    slow: bool = True,
) -> dict[str, Any]:
    """The JSON object behind `opendive first-model --json`.

    `slow=False` (`--fast`) skips the two slow checks: Codex's sign-in state and
    the pulled Ollama models. The app uses the fast pick at launch so the first
    connect is quick, then asks for the slow pick off the main thread (FM-2).
    """
    environ: Mapping[str, str] = os.environ if env is None else env
    if rows is None or picks is None:
        loaded_rows, loaded_picks = load_bench(path)
        rows = loaded_rows if rows is None else rows
        picks = loaded_picks if picks is None else picks
    if slow:
        signed_in = codex_signed_in(environ) if chatgpt_signed_in is None else chatgpt_signed_in
        ollama = ollama_models() if pulled_ollama is None else list(pulled_ollama)
    else:
        signed_in = False if chatgpt_signed_in is None else chatgpt_signed_in
        ollama = [] if pulled_ollama is None else list(pulled_ollama)
    chosen = first_working(
        environ,
        rows=rows,
        picks=picks,
        chatgpt_signed_in=signed_in,
        ollama_models=ollama,
    )
    return {
        **chosen,
        "picked": True,
        "slow": slow,
        "bench": bench_summary(rows, picks),
    }
