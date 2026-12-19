"""Extra decider contract coverage: Question/Answer, five questions, Decisions backends."""

from __future__ import annotations

import json
from collections.abc import Sequence
from pathlib import Path
from time import perf_counter
from typing import Any

import httpx
import pytest
from opendive import _core
from opendive.decide.base import judge
from opendive.decide.decisions import (
    Answer,
    DecisionsDecider,
    GeminiDecisions,
    MalformedDecision,
    OpenAIDecisions,
    Question,
    addressed_to_agent,
    answers,
    needs_replan,
    risk,
    step_done,
    target,
    validate,
)
from opendive.decide.fake import FakeDecider
from opendive.decide.heuristic import HeuristicDecider, risk_score
from opendive.decide.registry import get_decider


class _StubBackend(OpenAIDecisions):
    """A Decisions backend with canned Answer lists and no HTTP."""

    def __init__(
        self, answers: dict[str, list[Answer]] | None = None, *, fail: bool = False
    ) -> None:
        super().__init__(model="stub", api_key="stub-key")
        self.answers = answers or {}
        self.fail = fail
        self.calls: list[tuple[list[str], str]] = []

    async def decide(self, questions: Sequence[Question], *, text: str = "") -> list[Answer]:
        self.calls.append(([q.name for q in questions], text))
        if self.fail:
            raise RuntimeError("backend down")
        return self.answers[questions[0].name]


class _BoolJudge:
    """A decider whose judge returns an arbitrary value (bool or not)."""

    def __init__(self, value: object) -> None:
        self.value = value

    async def judge(self, kind: str, context: str) -> object:
        del kind, context
        return self.value


class _ExplodingJudge:
    async def judge(self, kind: str, context: str) -> bool:
        del kind, context
        raise RuntimeError("judge exploded")


def _command(line: str) -> _core.Command:
    parsed = _core.parse_line(line)
    assert parsed.command is not None, line
    return parsed.command


def _parse(questions: Sequence[Question], rows: object) -> list[Answer]:
    return answers(questions, rows, "test-backend", perf_counter())


def test_question_and_answer_dataclass_defaults() -> None:
    question = Question(name="q", kind="predicate", instructions="why")
    assert question.options is None and question.levels is None
    answer = Answer(name="q", kind="predicate")
    assert (answer.probability, answer.choice, answer.score) == (None, None, None)
    assert (answer.backend, answer.latency_ms) == ("", 0.0)
    chosen = Answer(name="target", kind="choice", choice="Save", backend="b", latency_ms=12.5)
    assert (chosen.choice, chosen.backend, chosen.latency_ms) == ("Save", "b", 12.5)
    scored = Answer(name="risk", kind="score", score=2.5)
    assert scored.score == 2.5


def test_the_five_questions_carry_their_names_kinds_and_options() -> None:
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
    assert [q.kind for q in questions] == [
        "predicate",
        "choice",
        "predicate",
        "score",
        "predicate",
    ]
    assert all(q.instructions.strip() for q in questions)
    assert questions[0].options is None and questions[0].levels is None
    assert questions[1].options == ["Save", "Cancel"]
    assert questions[3].levels == 5
    assert risk(7).levels == 7
    assert risk(levels=3).levels == 3


def test_validate_accepts_the_five_questions() -> None:
    validate(
        [
            addressed_to_agent(),
            target(["Save", "Cancel"]),
            step_done(),
            risk(),
            needs_replan(),
        ]
    )


@pytest.mark.parametrize(
    ("questions", "match"),
    [
        ([addressed_to_agent(), addressed_to_agent()], "duplicate decision question names"),
        ([target([])], "a choice question needs options"),
        ([Question("q", "choice", "pick one")], "a choice question needs options"),
        ([Question("q", "weird", "what")], "unknown question kind"),
    ],
)
def test_validate_rejects_malformed_questions(questions: list[Question], match: str) -> None:
    with pytest.raises(ValueError, match=match):
        validate(questions)


def test_validate_rejects_a_score_question_with_one_level() -> None:
    with pytest.raises(ValueError):
        validate([risk(levels=1)])


def test_answers_parses_rows_in_question_order_and_defaults_missing_types() -> None:
    questions = [addressed_to_agent(), target(["Save", "Cancel"]), risk()]
    rows = [
        {"name": "risk", "type": "score", "score": 3},
        {"name": "target", "choice": "Cancel"},
        {"name": "addressed_to_agent", "type": "predicate", "probability": 0.8},
    ]
    parsed = _parse(questions, rows)
    assert [answer.name for answer in parsed] == ["addressed_to_agent", "target", "risk"]
    assert [answer.kind for answer in parsed] == ["predicate", "choice", "score"]
    assert parsed[0].probability == pytest.approx(0.8)
    assert parsed[1].choice == "Cancel"
    assert parsed[2].score == pytest.approx(3.0)
    assert all(answer.backend == "test-backend" for answer in parsed)
    assert all(answer.latency_ms >= 0.0 for answer in parsed)


def test_answers_accepts_score_range_boundaries_and_custom_levels() -> None:
    low = _parse([risk()], [{"name": "risk", "type": "score", "score": 0}])
    high = _parse([risk()], [{"name": "risk", "type": "score", "score": 4.0}])
    assert low[0].score == 0.0 and high[0].score == 4.0
    custom = Question(name="risk", kind="score", instructions="x", levels=3)
    assert _parse([custom], [{"name": "risk", "score": 2.0}])[0].score == 2.0
    with pytest.raises(MalformedDecision, match="out of range"):
        _parse([custom], [{"name": "risk", "score": 2.5}])
    with pytest.raises(MalformedDecision, match="out of range"):
        _parse([risk()], [{"name": "risk", "score": 4.1}])
    with pytest.raises(MalformedDecision, match="out of range"):
        _parse([risk()], [{"name": "risk", "score": -0.1}])


@pytest.mark.parametrize(
    ("questions", "rows", "match"),
    [
        ([risk()], "not a list", "decision answers must be a list"),
        ([risk()], [{"name": 5}], "invalid decision answer row"),
        ([risk()], ["not a dict"], "invalid decision answer row"),
        ([risk(), step_done()], [{"name": "risk", "score": 1}], "incomplete or unknown"),
        (
            [risk()],
            [{"name": "risk", "score": 1}, {"name": "extra", "score": 1}],
            "incomplete or unknown",
        ),
        ([risk()], [{"name": "risk", "type": "predicate", "score": 1}], "wrong answer type"),
        ([step_done()], [{"name": "step_done", "probability": True}], "not a number"),
        ([step_done()], [{"name": "step_done", "probability": "high"}], "not a number"),
        ([target(["Save"])], [{"name": "target", "choice": "Delete"}], "unknown choice"),
    ],
)
def test_answers_rejects_malformed_rows(
    questions: list[Question], rows: object, match: str
) -> None:
    with pytest.raises(MalformedDecision, match=match):
        _parse(questions, rows)


@pytest.mark.asyncio
async def test_openai_decisions_posts_questions_and_parses_answers() -> None:
    bodies: list[dict[str, Any]] = []
    auth: list[str | None] = []

    def handler(request: httpx.Request) -> httpx.Response:
        assert str(request.url) == "https://api.example.test/v1/decisions"
        auth.append(request.headers.get("authorization"))
        bodies.append(json.loads(request.content))
        name = bodies[-1]["questions"][0]["name"]
        if name == "addressed_to_agent":
            return httpx.Response(
                200,
                json={
                    "answers": [
                        {"name": "addressed_to_agent", "type": "predicate", "probability": 0.25},
                        {"name": "target", "type": "choice", "choice": "Cancel"},
                        {"name": "risk", "type": "score", "score": 3},
                    ]
                },
            )
        return httpx.Response(
            200, json={"answers": [{"name": name, "type": "predicate", "probability": 0.1}]}
        )

    backend = OpenAIDecisions(
        model="test-model",
        api_key="test-key",
        base_url="https://api.example.test/v1/",
        transport=httpx.MockTransport(handler),
    )
    questions = [addressed_to_agent(), target(["Save", "Cancel"]), risk()]
    out = await backend.decide(questions, text="look here")
    assert auth == ["Bearer test-key"]
    body = bodies[0]
    assert body["model"] == "test-model"
    assert body["input"] == [
        {"role": "user", "content": [{"type": "input_text", "text": "look here"}]}
    ]
    sent = body["questions"]
    assert [q["name"] for q in sent] == ["addressed_to_agent", "target", "risk"]
    assert [q["type"] for q in sent] == ["predicate", "choice", "score"]
    assert "choices" not in sent[0] and "levels" not in sent[0]
    assert sent[1]["choices"] == [{"value": "Save"}, {"value": "Cancel"}]
    assert sent[2]["levels"] == [{"label": str(i)} for i in range(5)]
    assert out[0].probability == pytest.approx(0.25)
    assert out[1].choice == "Cancel"
    assert out[2].score == pytest.approx(3.0)
    assert all(answer.backend == "openai-decisions:test-model" for answer in out)

    await backend.decide([step_done()])
    assert bodies[1]["input"][0]["content"][0]["text"] == "(no input)"


@pytest.mark.asyncio
async def test_openai_decisions_maps_bad_responses_to_malformed_decision() -> None:
    cases: list[tuple[httpx.Response, str]] = [
        (httpx.Response(500, json={"error": "boom"}), "OpenAI Decisions answered HTTP 500"),
        (httpx.Response(200, json={}), "OpenAI Decisions sent no answers"),
        (httpx.Response(200, json=["not-an-object"]), "decision answers must be a list"),
        (
            httpx.Response(200, content=b"not json", headers={"content-type": "application/json"}),
            "OpenAI Decisions sent no answers",
        ),
    ]
    for response, match in cases:

        def handler(request: httpx.Request, response: httpx.Response = response) -> httpx.Response:
            del request
            return response

        backend = OpenAIDecisions(api_key="k", transport=httpx.MockTransport(handler))
        with pytest.raises(MalformedDecision, match=match):
            await backend.decide([risk()])


@pytest.mark.asyncio
async def test_openai_decisions_returns_empty_for_no_questions_without_a_key(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)

    def never(request: httpx.Request) -> httpx.Response:
        raise AssertionError("no HTTP call expected")

    backend = OpenAIDecisions(api_key="", transport=httpx.MockTransport(never))
    assert await backend.decide([]) == []
    with pytest.raises(RuntimeError, match="no OpenAI API key"):
        await backend.decide([risk()])


@pytest.mark.asyncio
async def test_gemini_decisions_uses_noul_and_criteria_and_reads_answers() -> None:
    bodies: list[dict[str, Any]] = []
    keys: list[str | None] = []

    def handler(request: httpx.Request) -> httpx.Response:
        assert str(request.url) == "https://gem.example.test/v1beta/decisions"
        keys.append(request.headers.get("x-goog-api-key"))
        body = json.loads(request.content)
        bodies.append(body)
        return httpx.Response(
            200,
            json={
                "answers": {
                    "addressed_to_agent": {"type": "noul", "noul": 0.75},
                    "target": {"type": "choice", "choice": "Save"},
                    "risk": {"type": "score", "score": 2},
                    "step_done": {"type": "noul", "noul": 0.9},
                }
            },
        )

    backend = GeminiDecisions(
        model="gem-test",
        api_key="g-key",
        base_url="https://gem.example.test/v1beta/",
        transport=httpx.MockTransport(handler),
    )
    questions = [addressed_to_agent(), target(["Save", "Cancel"]), risk(), step_done()]
    out = await backend.decide(questions, text="look")
    assert keys == ["g-key"]
    body = bodies[0]
    assert body["model"] == "gem-test"
    assert body["input"] == [{"type": "text", "text": "look"}]
    sent = body["questions"]
    assert set(sent) == {"addressed_to_agent", "target", "risk", "step_done"}
    assert sent["addressed_to_agent"]["type"] == "noul"
    assert "criteria" not in sent["addressed_to_agent"]
    assert sent["target"]["type"] == "choice"
    assert sent["target"]["criteria"] == {"Save": "Save", "Cancel": "Cancel"}
    assert sent["risk"]["type"] == "score"
    assert sent["risk"]["criteria"] == [str(i) for i in range(5)]
    assert sent["step_done"]["type"] == "noul"
    assert out[0].probability == pytest.approx(0.75)
    assert out[1].choice == "Save"
    assert out[2].score == pytest.approx(2.0)
    assert out[3].probability == pytest.approx(0.9)
    assert all(answer.backend == "gemini-decisions:gem-test" for answer in out)

    await backend.decide([step_done()])
    assert bodies[1]["input"][0]["text"] == "(no input)"


@pytest.mark.asyncio
async def test_gemini_decisions_maps_bad_responses_to_malformed_decision() -> None:
    cases: list[tuple[httpx.Response, list[Question], str]] = [
        (httpx.Response(403, json={"error": "denied"}), [risk()], "HTTP 403"),
        (
            httpx.Response(200, content=b"not json", headers={"content-type": "application/json"}),
            [risk()],
            "Gemini Decisions sent no usable answer",
        ),
        (httpx.Response(200, json={"answers": []}), [risk()], "no answers object"),
        (httpx.Response(200, json={"answers": {}}), [step_done()], "incomplete Gemini"),
        (
            httpx.Response(200, json={"answers": {"step_done": "nope"}}),
            [step_done()],
            "incomplete Gemini",
        ),
        (
            httpx.Response(200, json={"answers": {"step_done": {"type": "noul"}}}),
            [step_done()],
            "not a number",
        ),
        (
            httpx.Response(200, json={"answers": {"risk": {"type": "score", "score": 9}}}),
            [risk()],
            "out of range",
        ),
    ]
    for response, questions, match in cases:

        def handler(request: httpx.Request, response: httpx.Response = response) -> httpx.Response:
            del request
            return response

        backend = GeminiDecisions(api_key="k", transport=httpx.MockTransport(handler))
        with pytest.raises(MalformedDecision, match=match):
            await backend.decide(questions)


@pytest.mark.asyncio
async def test_gemini_decisions_needs_a_key_only_when_questions_are_asked(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    backend = GeminiDecisions(api_key="")
    assert await backend.decide([]) == []
    with pytest.raises(RuntimeError, match="no Gemini API key"):
        await backend.decide([risk()])


@pytest.mark.asyncio
async def test_decisions_decider_risk_maps_and_clamps_scores() -> None:
    command = _command("click 10 20")
    for score, expected in (
        (0.0, 0.0),
        (2.0, 0.5),
        (3.0, 0.75),
        (4.0, 1.0),
        (9.0, 1.0),
        (-1.0, 0.0),
    ):
        stub = _StubBackend({"risk": [Answer("risk", "score", score=score)]})
        stub.name = "stub:risk"
        decider = DecisionsDecider(stub)
        assert decider.name == "stub:risk"
        assert decider.risk(command) == pytest.approx(expected), score
        assert stub.calls == [(["risk"], "Command: click 10 20")]


def test_decisions_decider_risk_falls_back_to_the_heuristic() -> None:
    command = _command('type "delete everything"')
    expected = risk_score(command)
    missing_score = _StubBackend({"risk": [Answer("risk", "score", score=None)]})
    assert DecisionsDecider(missing_score).risk(command) == pytest.approx(expected)
    failing = _StubBackend(fail=True)
    assert DecisionsDecider(failing).risk(command) == pytest.approx(expected)
    missing_answer = _StubBackend({"other": []})
    assert DecisionsDecider(missing_answer).risk(command) == pytest.approx(expected)


@pytest.mark.asyncio
async def test_decisions_decider_risk_runs_from_inside_an_event_loop() -> None:
    stub = _StubBackend({"risk": [Answer("risk", "score", score=2.0)]})
    assert DecisionsDecider(stub).risk(_command("click 10 20")) == pytest.approx(0.5)


@pytest.mark.asyncio
async def test_decisions_decider_judge_threshold_kinds_and_failures() -> None:
    stub = _StubBackend(
        {
            "step_done": [Answer("step_done", "predicate", probability=0.5)],
            "needs_replan": [Answer("needs_replan", "predicate", probability=0.49)],
        }
    )
    decider = DecisionsDecider(stub)
    assert await decider.judge("step_done", "ctx one") is True
    assert await decider.judge("needs_replan", "ctx two") is False
    assert await decider.judge("unknown", "ignored") is None
    assert stub.calls == [(["step_done"], "ctx one"), (["needs_replan"], "ctx two")]
    no_probability = _StubBackend(
        {"step_done": [Answer("step_done", "predicate", probability=None)]}
    )
    assert await DecisionsDecider(no_probability).judge("step_done", "ctx") is None
    assert await DecisionsDecider(_StubBackend(fail=True)).judge("step_done", "ctx") is None


@pytest.mark.asyncio
async def test_judge_helper_contract() -> None:
    assert await judge(None, "step_done", "ctx") is None
    assert await judge(object(), "step_done", "ctx") is None
    assert await judge(HeuristicDecider(), "step_done", "ctx") is None
    assert await judge(_BoolJudge("yes"), "step_done", "ctx") is None
    assert await judge(_BoolJudge(1), "step_done", "ctx") is None
    assert await judge(_BoolJudge(True), "step_done", "ctx") is True
    assert await judge(_BoolJudge(False), "step_done", "ctx") is False
    assert await judge(_ExplodingJudge(), "step_done", "ctx") is None


def test_registry_builds_fake_file_and_decisions_deciders(tmp_path: Path) -> None:
    path = tmp_path / "answers.json"
    path.write_text(json.dumps({"click": 0.8}), encoding="utf-8")
    decider = get_decider(f"fake:{path}")
    assert isinstance(decider, FakeDecider)
    assert decider.risk(_command("click 10 20")) == pytest.approx(0.8)
    assert decider.risk(_command("move 1 2")) == pytest.approx(0.0)
    assert decider.calls == ["click 10 20", "move 1 2"]

    missing = get_decider(f"fake:{tmp_path / 'missing.json'}")
    assert isinstance(missing, FakeDecider)
    assert missing.risk(_command("click 10 20")) == pytest.approx(0.0)

    openai = get_decider("openai-decisions:gpt-x")
    assert isinstance(openai, DecisionsDecider) and openai.name == "openai-decisions:gpt-x"
    gemini = get_decider("gemini-decisions:gemini-y")
    assert isinstance(gemini, DecisionsDecider) and gemini.name == "gemini-decisions:gemini-y"
    assert get_decider("heuristic").name == "local"
    with pytest.raises(ValueError, match="unknown decider"):
        get_decider("nonsense")
    with pytest.raises(ValueError, match="needs a provider spec"):
        get_decider("structured:")
