"""Decisions API backends: the five typed questions, offline via MockTransport."""

from __future__ import annotations

import json

import httpx
import pytest
from opendive import _core
from opendive.decide.decisions import (
    DecisionsDecider,
    GeminiDecisions,
    MalformedDecision,
    OpenAIDecisions,
    addressed_to_agent,
    needs_replan,
    risk,
    step_done,
    target,
)


def _command(line: str) -> _core.Command:
    parsed = _core.parse_line(line)
    assert parsed.command is not None
    return parsed.command


def test_the_five_questions_have_unique_names_and_kinds() -> None:
    questions = [
        addressed_to_agent(),
        target(["Save", "Cancel"]),
        step_done(),
        risk(),
        needs_replan(),
    ]
    assert [q.name for q in questions] == [
        "addressed_to_agent",
        "target",
        "step_done",
        "risk",
        "needs_replan",
    ]
    assert [q.kind for q in questions] == ["predicate", "choice", "predicate", "score", "predicate"]


@pytest.mark.asyncio
async def test_openai_decisions_posts_the_questions_and_parses_a_risk_score() -> None:
    seen: dict[str, object] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        seen["url"] = str(request.url)
        seen["auth"] = request.headers.get("authorization")
        seen["questions"] = body["questions"]
        return httpx.Response(
            200, json={"answers": [{"name": "risk", "type": "score", "score": 3}]}
        )

    backend = OpenAIDecisions(api_key="sk-test", transport=httpx.MockTransport(handler))
    out = await backend.decide([risk()], text="Command: click 10 20")
    assert out[0].score == 3.0
    assert str(seen["url"]).endswith("/decisions")
    assert seen["auth"] == "Bearer sk-test"
    questions = seen["questions"]
    assert isinstance(questions, list) and questions[0]["name"] == "risk"
    assert questions[0]["type"] == "score"


@pytest.mark.asyncio
async def test_gemini_decisions_reads_noul_and_choice() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        assert request.headers.get("x-goog-api-key") == "g-key"
        body = json.loads(request.content)
        assert set(body["questions"]) == {"step_done", "target"}
        return httpx.Response(
            200,
            json={
                "answers": {
                    "step_done": {"type": "noul", "noul": 0.9},
                    "target": {"type": "choice", "choice": "Save"},
                }
            },
        )

    backend = GeminiDecisions(api_key="g-key", transport=httpx.MockTransport(handler))
    out = await backend.decide([step_done(), target(["Save", "Cancel"])], text="context")
    assert out[0].probability == 0.9
    assert out[1].choice == "Save"


@pytest.mark.asyncio
async def test_a_malformed_answer_fails_closed() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(200, json={"answers": [{"name": "risk", "type": "score"}]})

    backend = OpenAIDecisions(api_key="k", transport=httpx.MockTransport(handler))
    with pytest.raises(MalformedDecision):
        await backend.decide([risk()])


def test_decisions_decider_maps_the_risk_score_into_the_gate() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        question = json.loads(request.content)["questions"][0]
        if question["name"] == "risk":
            return httpx.Response(
                200, json={"answers": [{"name": "risk", "type": "score", "score": 3}]}
            )
        return httpx.Response(
            200,
            json={
                "answers": [
                    {"name": "step_done", "type": "predicate", "probability": 0.8},
                    {"name": "needs_replan", "type": "predicate", "probability": 0.2},
                ]
            },
        )

    backend = OpenAIDecisions(api_key="k", transport=httpx.MockTransport(handler))
    decider = DecisionsDecider(backend)
    command = _command("click 10 20")
    assert decider.risk(command) == pytest.approx(0.75)
    assert _core.gate_check(command, risk_score=0.75).action == "confirm"


@pytest.mark.asyncio
async def test_decisions_decider_judges_from_the_predicate_questions() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        # Gemini questions are a dict keyed by the question name
        name = next(iter(json.loads(request.content)["questions"]))
        if name == "step_done":
            return httpx.Response(
                200,
                json={"answers": {"step_done": {"type": "noul", "noul": 0.8}}},
            )
        return httpx.Response(
            200,
            json={"answers": {"needs_replan": {"type": "noul", "noul": 0.1}}},
        )

    backend = GeminiDecisions(api_key="k", transport=httpx.MockTransport(handler))
    decider = DecisionsDecider(backend)
    assert await decider.judge("step_done", "context") is True
    assert await decider.judge("needs_replan", "context") is False
    assert await decider.judge("unknown", "context") is None
