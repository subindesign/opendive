"""`--decider` specs: local (default), fake:<file>, or structured:<provider spec>.

`structured:<vendor:model>` answers the bounded questions with a model — the
gate's risk score and the loop's `step_done` check — falling back to the
offline heuristic whenever the model says something unusable.
"""

from __future__ import annotations

import json
from pathlib import Path

from .base import Decider
from .fake import FakeDecider
from .heuristic import HeuristicDecider
from .structured import StructuredDecider


def _structured(provider_spec: str) -> StructuredDecider:
    from ..providers import Message, get_provider

    provider = get_provider(provider_spec)

    async def ask_async(prompt: str) -> str:
        chunks: list[str] = []
        async for delta in provider.stream([Message("user", prompt)], max_tokens=64):
            chunks.append(delta)
        return "".join(chunks)

    return StructuredDecider(ask_async=ask_async)


def get_decider(spec: str | None) -> Decider:
    name = (spec or "local").strip()
    if name in ("", "local", "heuristic"):
        return HeuristicDecider()
    if name.startswith("fake:"):
        path = Path(name.split(":", 1)[1])
        answers = json.loads(path.read_text()) if path.exists() else {}
        return FakeDecider({str(k): float(v) for k, v in answers.items()})
    if name.startswith("openai-decisions"):
        from .decisions import DecisionsDecider, OpenAIDecisions

        model = name.split(":", 1)[1].strip() if ":" in name else ""
        return DecisionsDecider(OpenAIDecisions(model or "gpt-6-luna"))
    if name.startswith("gemini-decisions"):
        from .decisions import DecisionsDecider, GeminiDecisions

        model = name.split(":", 1)[1].strip() if ":" in name else ""
        return DecisionsDecider(GeminiDecisions(model or "gemini-decision-2"))
    if name.startswith("structured:"):
        provider_spec = name.split(":", 1)[1].strip()
        if not provider_spec:
            raise ValueError(
                "structured:<vendor:model> needs a provider spec, e.g. "
                "structured:ollama-cloud:deepseek-v4.1-flash:1214"
            )
        return _structured(provider_spec)
    raise ValueError(
        f"unknown decider {name!r} (use local, fake:<file.json>, structured:<vendor:model>, "
        "openai-decisions[:<model>] or gemini-decisions[:<model>])"
    )
