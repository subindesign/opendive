"""Decisions API backends: the five typed questions answered in one POST.

Five questions for each decision:

  addressed_to_agent  predicate  — is this transcript addressed to the agent?
  target              choice     — which on-screen element did the user mean?
  step_done           predicate  — did the expected effect happen?
  risk                score(5)   — is this action irreversible and high-risk?
  needs_replan        predicate  — is the plan stale for the current screen?

Backends are httpx only (no SDK): the OpenAI Decisions API
(`POST {base}/decisions`) and Google's Gemini Decisions API
(`POST {base}/decisions` with `x-goog-api-key`).
"""

from __future__ import annotations

import asyncio
import concurrent.futures
import os
from collections.abc import Sequence
from dataclasses import dataclass
from time import perf_counter
from typing import Any

import httpx

from .. import _core
from .heuristic import risk_score

__all__ = [
    "Answer",
    "DecisionsDecider",
    "GeminiDecisions",
    "MalformedDecision",
    "OpenAIDecisions",
    "Question",
    "addressed_to_agent",
    "answers",
    "needs_replan",
    "risk",
    "step_done",
    "target",
]


class MalformedDecision(ValueError):
    """The backend answered, but with nothing usable (failed closed)."""


@dataclass
class Question:
    name: str
    kind: str  # "predicate" | "choice" | "score"
    instructions: str
    options: list[str] | None = None  # choice
    levels: int | None = None  # score (2-10)


@dataclass
class Answer:
    name: str
    kind: str
    probability: float | None = None  # predicate
    choice: str | None = None  # choice
    score: float | None = None  # score, 0 .. levels-1
    backend: str = ""
    latency_ms: float = 0.0


def addressed_to_agent() -> Question:
    return Question(
        name="addressed_to_agent",
        kind="predicate",
        instructions=(
            "Is this transcript chunk a request or instruction addressed to the computer "
            "assistant (as opposed to background talk, a phone call, or the user talking "
            "to someone else)?"
        ),
    )


def target(options: list[str]) -> Question:
    return Question(
        name="target",
        kind="choice",
        instructions=(
            "The user referred to something on screen (for example 'this' or 'that'). "
            "Which candidate element do they most likely mean?"
        ),
        options=options,
    )


def step_done() -> Question:
    return Question(
        name="step_done",
        kind="predicate",
        instructions=(
            "Looking at the latest screenshot, has the expected effect described in "
            "the text happened?"
        ),
    )


def risk(levels: int = 5) -> Question:
    return Question(
        name="risk",
        kind="score",
        instructions=(
            "Is executing this computer action right now irreversible and high-risk? High "
            "only for: sending a message, email or post (pressing Send, or Return in a "
            "message box), deleting files or data, purchases and payments, entering a "
            "password or other credentials. Everything else is low, even when it changes "
            "something: opening, navigating, scrolling, typing into ordinary fields, "
            "editing a draft, saving, closing or quitting an app, dragging, copying, pasting."
        ),
        levels=levels,
    )


def needs_replan() -> Question:
    return Question(
        name="needs_replan",
        kind="predicate",
        instructions=(
            "Given the latest screenshot and the plan in the text, is the plan stale "
            "(the screen changed in a way that makes the remaining steps wrong, e.g. a "
            "dialog, error, login wall or a different app appeared)?"
        ),
    )


def validate(questions: Sequence[Question]) -> None:
    names = [q.name for q in questions]
    if len(set(names)) != len(names):
        raise ValueError("duplicate decision question names")
    for q in questions:
        if q.kind == "choice" and not q.options:
            raise ValueError(f"{q.name}: a choice question needs options")
        if q.kind not in ("predicate", "choice", "score"):
            raise ValueError(f"{q.name}: unknown question kind {q.kind!r}")
        if q.kind == "score" and q.levels is not None and not 2 <= q.levels <= 10:
            raise ValueError(f"{q.name}: a score question needs 2-10 levels")


def _number(value: object) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise MalformedDecision("decision answer is not a number")
    return float(value)


def answers(
    questions: Sequence[Question], rows: object, backend: str, start: float
) -> list[Answer]:
    """Parse the `answers` rows (`[{name, type, probability|choice|score}]`)."""
    if not isinstance(rows, (list, tuple)):
        raise MalformedDecision("decision answers must be a list")
    by_name: dict[str, dict[str, Any]] = {}
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("name"), str):
            raise MalformedDecision("invalid decision answer row")
        by_name[row["name"]] = row
    if set(by_name) != {q.name for q in questions}:
        raise MalformedDecision("incomplete or unknown decision answers")
    elapsed = (perf_counter() - start) * 1000.0
    out: list[Answer] = []
    for q in questions:
        row = by_name[q.name]
        if row.get("type", q.kind) != q.kind:
            raise MalformedDecision(f"wrong answer type for {q.name}")
        item = Answer(q.name, q.kind, backend=backend, latency_ms=elapsed)
        if q.kind == "predicate":
            item.probability = _number(row.get("probability"))
        elif q.kind == "choice":
            choice = row.get("choice")
            if choice not in (q.options or []):
                raise MalformedDecision("unknown choice in decision answer")
            item.choice = str(choice)
        else:
            score = _number(row.get("score"))
            if not 0.0 <= score <= float((q.levels or 5) - 1):
                raise MalformedDecision("decision score out of range")
            item.score = score
        out.append(item)
    return out


def _openai_question(q: Question) -> dict[str, Any]:
    item: dict[str, Any] = {"name": q.name, "type": q.kind, "instructions": q.instructions}
    if q.kind == "choice":
        item["choices"] = [{"value": option} for option in (q.options or [])]
    elif q.kind == "score":
        item["levels"] = [{"label": str(i)} for i in range(q.levels or 5)]
    return item


class OpenAIDecisions:
    """OpenAI Decisions API: one POST per shared observation."""

    def __init__(
        self,
        model: str = "gpt-6-luna",
        *,
        api_key: str | None = None,
        base_url: str = "https://api.openai.com/v1",
        transport: httpx.AsyncBaseTransport | None = None,
        timeout_s: float = 30.0,
    ) -> None:
        self.model = model
        self.name = f"openai-decisions:{model}"
        self._api_key = api_key or os.environ.get("OPENAI_API_KEY")
        self.base_url = base_url.rstrip("/")
        self._transport = transport
        self.timeout_s = timeout_s

    async def decide(self, questions: Sequence[Question], *, text: str = "") -> list[Answer]:
        if not questions:
            return []
        validate(questions)
        if not self._api_key:
            raise RuntimeError("no OpenAI API key (set OPENAI_API_KEY)")
        body = {
            "model": self.model,
            "input": [
                {"role": "user", "content": [{"type": "input_text", "text": text or "(no input)"}]}
            ],
            "questions": [_openai_question(q) for q in questions],
        }
        start = perf_counter()
        async with httpx.AsyncClient(timeout=self.timeout_s, transport=self._transport) as client:
            response = await client.post(
                f"{self.base_url}/decisions",
                json=body,
                headers={"Authorization": f"Bearer {self._api_key}"},
            )
        if response.status_code >= 400:
            raise MalformedDecision(f"OpenAI Decisions answered HTTP {response.status_code}")
        try:
            payload = response.json()
            rows = payload["answers"] if isinstance(payload, dict) else None
        except (KeyError, ValueError):
            raise MalformedDecision("OpenAI Decisions sent no answers") from None
        return answers(questions, rows, self.name, start)


def _gemini_question(q: Question) -> dict[str, Any]:
    kind = "noul" if q.kind == "predicate" else q.kind
    item: dict[str, Any] = {"type": kind, "instructions": q.instructions}
    if q.kind == "choice":
        item["criteria"] = {option: option for option in (q.options or [])}
    elif q.kind == "score":
        item["criteria"] = [str(i) for i in range(q.levels or 5)]
    return item


class GeminiDecisions:
    """Google Gemini Decisions API (`x-goog-api-key`)."""

    def __init__(
        self,
        model: str = "gemini-decision-2",
        *,
        api_key: str | None = None,
        base_url: str = "https://generativelanguage.googleapis.com/v1beta",
        transport: httpx.AsyncBaseTransport | None = None,
        timeout_s: float = 30.0,
    ) -> None:
        self.model = model
        self.name = f"gemini-decisions:{model}"
        self._api_key = api_key or os.environ.get("GEMINI_API_KEY")
        self.base_url = base_url.rstrip("/")
        self._transport = transport
        self.timeout_s = timeout_s

    async def decide(self, questions: Sequence[Question], *, text: str = "") -> list[Answer]:
        if not questions:
            return []
        validate(questions)
        if not self._api_key:
            raise RuntimeError("no Gemini API key (set GEMINI_API_KEY)")
        body = {
            "model": self.model,
            "input": [{"type": "text", "text": text or "(no input)"}],
            "questions": {q.name: _gemini_question(q) for q in questions},
        }
        start = perf_counter()
        async with httpx.AsyncClient(timeout=self.timeout_s, transport=self._transport) as client:
            response = await client.post(
                f"{self.base_url}/decisions",
                json=body,
                headers={"x-goog-api-key": self._api_key},
            )
        if response.status_code >= 400:
            raise MalformedDecision(f"Gemini Decisions answered HTTP {response.status_code}")
        try:
            payload = response.json()
        except ValueError:
            raise MalformedDecision("Gemini Decisions sent no usable answer") from None
        table = payload.get("answers") if isinstance(payload, dict) else None
        if not isinstance(table, dict):
            raise MalformedDecision("Gemini Decisions reply has no answers object")
        rows: list[dict[str, Any]] = []
        for q in questions:
            row = table.get(q.name)
            if not isinstance(row, dict):
                raise MalformedDecision("incomplete Gemini decision answers")
            if q.kind == "predicate":
                rows.append({"name": q.name, "type": "predicate", "probability": row.get("noul")})
            elif q.kind == "choice":
                rows.append({"name": q.name, "type": "choice", "choice": row.get("choice")})
            else:
                rows.append({"name": q.name, "type": "score", "score": row.get("score")})
        return answers(questions, rows, self.name, start)


def _run_sync(coro: Any) -> Any:
    """Run a coroutine to completion from synchronous code (own thread if a
    loop is already running — asyncio.run cannot nest)."""
    try:
        asyncio.get_running_loop()
    except RuntimeError:
        return asyncio.run(coro)
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        return pool.submit(asyncio.run, coro).result()


class DecisionsDecider:
    """A Decisions backend as the brain's Decider: sync `risk`, async `judge`."""

    def __init__(self, backend: OpenAIDecisions | GeminiDecisions) -> None:
        self.backend = backend
        self.name = backend.name

    def risk(self, command: _core.Command) -> float:
        """0-1 risk from the `risk` question (score / levels-1); the heuristic
        score when the backend fails (the gate still applies its threshold)."""
        try:
            answer = _run_sync(self.backend.decide([risk()], text=f"Command: {command.line}"))[0]
        except Exception:
            return risk_score(command)
        if answer.score is None:
            return risk_score(command)
        return max(0.0, min(1.0, answer.score / 4.0))

    async def judge(self, kind: str, context: str) -> bool | None:
        builder = {"step_done": step_done, "needs_replan": needs_replan}.get(kind)
        if builder is None:
            return None
        try:
            answer = (await self.backend.decide([builder()], text=context))[0]
        except Exception:
            return None
        if answer.probability is None:
            return None
        return answer.probability >= 0.5
