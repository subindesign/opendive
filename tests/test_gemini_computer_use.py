"""P6 rest: Gemini Computer Use provider — function calls → grammar lines (offline)."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from typing import Any

import httpx
import pytest
from opendive import _core
from opendive.brain.loop import run_task
from opendive.capture import Frame
from opendive.providers import ProviderError, get_provider
from opendive.providers.base import Message
from opendive.providers.fake import FakeProvider
from opendive.providers.gemini_computer_use import (
    DEFAULT_ENVIRONMENT,
    GeminiComputerUseProvider,
    action_to_lines,
    build_payload,
    denormalize_coord,
    denormalize_magnitude,
    frame_size,
    gemini_key,
)

JPEG = b"\xff\xd8jpeg"


def _sse(*events: dict[str, Any]) -> str:
    return "".join(f"data: {json.dumps(event)}\n\n" for event in events)


def _function_call(name: str, args: dict[str, Any]) -> dict[str, Any]:
    return {
        "candidates": [{"content": {"parts": [{"functionCall": {"name": name, "args": args}}]}}]
    }


def _provider(handler: Any, **kwargs: Any) -> GeminiComputerUseProvider:
    return GeminiComputerUseProvider(
        name="gemini-computer-use:gemini-4-neon",
        model="gemini-4-neon",
        api_key="g-secret",
        transport=httpx.MockTransport(handler),
        **kwargs,
    )


def _assert_parses(lines: list[str], width: int, height: int) -> None:
    for line in lines:
        assert _core.parse_line(line, width=width, height=height).command is not None, line


@pytest.mark.asyncio
async def test_stream_maps_function_calls_and_request_shape() -> None:
    sse = _sse(
        {
            "candidates": [
                {
                    "content": {
                        "parts": [
                            {"text": "Internal reasoning", "thought": True},
                            {
                                "functionCall": {
                                    "name": "click",
                                    "args": {"x": 500, "y": 250, "intent": "Focus search"},
                                }
                            },
                        ]
                    }
                }
            ]
        },
        {
            "candidates": [
                {
                    "content": {
                        "parts": [
                            {
                                "functionCall": {
                                    "name": "type",
                                    "args": {"text": "OpenDive", "press_enter": True},
                                }
                            },
                            {
                                "functionCall": {
                                    "name": "teleport_cursor",
                                    "args": {"intent": "Unknown tool test"},
                                }
                            },
                        ]
                    }
                }
            ],
            "usageMetadata": {"promptTokenCount": 1200, "candidatesTokenCount": 45},
        },
    )
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(200, headers={"content-type": "text/event-stream"}, content=sse)

    provider = _provider(handler)
    chunks = [
        chunk
        async for chunk in provider.stream(
            [
                Message("system", "Act safely."),
                Message("user", "Search for OpenDive", images=(JPEG,), size=(1440, 900)),
            ],
            max_tokens=512,
        )
    ]
    joined = "".join(chunks)

    request = seen[0]
    assert request.url.path.endswith("/models/gemini-4-neon:streamGenerateContent")
    assert request.url.params.get("alt") == "sse"
    assert request.headers["x-goog-api-key"] == "g-secret"
    body = json.loads(request.content)
    assert body["systemInstruction"]["parts"][0]["text"] == "Act safely."
    assert body["tools"] == [{"computerUse": {"environment": DEFAULT_ENVIRONMENT}}]
    assert body["generationConfig"]["maxOutputTokens"] == 512
    assert body["contents"][-1]["parts"][0]["inlineData"]["mimeType"] == "image/jpeg"
    assert body["contents"][-1]["parts"][1] == {"text": "Search for OpenDive"}

    assert "Internal reasoning" not in joined
    lines = [line for line in joined.splitlines() if line.strip()]
    # 1440x900: (500, 250) on the 0-999 grid -> (720, 225) pixels.
    assert lines[0] == "click 720 225"
    assert lines[1] == 'type "OpenDive"'
    assert lines[2] == "press return"
    assert lines[3].startswith('say "Unsupported Gemini action teleport_cursor')
    assert "intent: Unknown tool test" in lines[3]
    _assert_parses(lines, 1440, 900)


@pytest.mark.asyncio
async def test_safety_decisions_are_say_lines_never_actions() -> None:
    sse = _sse(
        _function_call(
            "click_at",
            {
                "x": 100,
                "y": 100,
                "safety_decision": {"decision": "blocked", "explanation": "risky target"},
            },
        ),
        _function_call(
            "click_at",
            {
                "x": 100,
                "y": 100,
                "safety_decision": {"decision": "require_confirmation", "explanation": "purchase"},
            },
        ),
    )

    def handler(request: httpx.Request) -> httpx.Response:
        del request
        return httpx.Response(200, content=sse)

    provider = _provider(handler)
    lines = [
        line
        async for line in provider.stream([Message("user", "go", images=(JPEG,), size=(1000, 500))])
    ]
    assert lines == [
        'say "Blocked action click_at: risky target"\n',
        'say "Confirmation required for click_at: purchase"\n',
    ]
    _assert_parses([line.strip() for line in lines], 1000, 500)


def test_action_mapping() -> None:
    w, h = 1000, 500
    cases: list[tuple[str, dict[str, Any], list[str]]] = [
        ("click_at", {"x": 500, "y": 500}, ["click 500 250"]),
        ("double_click", {"x": 500, "y": 500}, ["double 500 250"]),
        ("triple_click", {"x": 500, "y": 500}, ["click 500 250 left x3"]),
        ("right_click", {"x": 500, "y": 500}, ["click 500 250 right"]),
        ("middle_click", {"x": 500, "y": 500}, ["click 500 250 middle"]),
        ("hover_at", {"x": 500, "y": 500}, ["move 500 250"]),
        (
            "drag_and_drop",
            {"start_x": 0, "start_y": 0, "end_x": 500, "end_y": 500},
            ["drag 0 0 500 250"],
        ),
        (
            "drag_and_drop",
            {"x": 0, "y": 0, "destination_x": 500, "destination_y": 500},
            ["drag 0 0 500 250"],
        ),
        ("scroll", {"x": 500, "y": 500, "direction": "down"}, ["scroll 500 250 0 150"]),
        ("scroll_at", {"x": 500, "y": 500, "direction": "up"}, ["scroll 500 250 0 -150"]),
        ("scroll_document", {"direction": "right", "magnitude": 500}, ["scroll 500 250 500 0"]),
        ("press_key", {"key": "Control_L"}, ["press control"]),
        ("hotkey", {"keys": ["Super_L", "shift", "t"]}, ["press cmd+shift+t"]),
        ("hotkey", {"keys": "meta_l+space"}, ["press cmd+space"]),
        ("key_down", {"key": "alt_l"}, ["hold option"]),
        ("key_up", {"key": "alt_r"}, ["release rightoption"]),
        ("wait", {"seconds": 1.5}, ["wait 1500"]),
        ("wait_5_seconds", {}, ["wait 5000"]),
        ("wait", {"seconds": 9999}, ["wait 10000"]),
        ("mouse_down", {"x": 500, "y": 500}, ["move 500 250", "hold mouse left"]),
        ("mouse_up", {"button": "right"}, ["release mouse"]),
    ]
    for name, args, expected in cases:
        assert action_to_lines(name, args, width=w, height=h) == expected, name
        _assert_parses(expected, w, h)


def test_type_text_at_and_clear() -> None:
    lines = action_to_lines(
        "type_text_at",
        {"x": 500, "y": 500, "text": "hi", "clear_before_typing": True, "press_enter": True},
        width=1000,
        height=500,
    )
    assert lines == [
        "click 500 250",
        "press cmd+a",
        "press delete",
        'type "hi"',
        "press return",
    ]
    _assert_parses(lines, 1000, 500)

    long_text = "x" * (_core.MAX_TYPE_CHARS + 5)
    chunks = action_to_lines("type", {"text": long_text}, width=1000, height=500)
    assert len(chunks) == 2
    assert all(len(chunk) <= _core.MAX_TYPE_CHARS + len('type ""') for chunk in chunks)
    _assert_parses(chunks, 1000, 500)


def test_unknown_actions_and_bad_arguments_become_say_lines() -> None:
    assert action_to_lines("teleport_cursor", {"intent": "x"}, width=100, height=100) == [
        'say "Unsupported Gemini action teleport_cursor; intent: x"'
    ]
    missing = action_to_lines("click_at", {}, width=100, height=100)
    assert missing == ['say "Unsupported Gemini action click_at; missing or invalid x/y"']
    bad_scroll = action_to_lines(
        "scroll", {"x": 1, "y": 1, "direction": "sideways"}, width=100, height=100
    )
    assert bad_scroll[0].startswith(
        'say "Unsupported Gemini action scroll; unknown scroll direction'
    )
    bad_wait = action_to_lines("wait", {"seconds": "soon"}, width=100, height=100)
    assert bad_wait[0].startswith('say "Unsupported Gemini action wait; invalid seconds')
    empty_type = action_to_lines("type", {}, width=100, height=100)
    assert empty_type == ['say "Unsupported Gemini action type; empty type text"']
    _assert_parses([missing[0], bad_scroll[0], bad_wait[0], empty_type[0]], 100, 100)


def test_key_names_go_through_the_grammar() -> None:
    assert gemini_key("Control_L") == "control"
    assert gemini_key("Super_L") == "cmd"
    assert gemini_key("Alt_R") == "rightoption"
    assert gemini_key("Delete") == "forwarddelete"
    assert gemini_key("BackSpace") == "delete"
    assert gemini_key("arrow_left") == "left"
    assert gemini_key(" ") == "space"
    assert gemini_key("UnknownKeyXYZ") is None
    assert gemini_key(None) is None
    assert action_to_lines("press_key", {"key": "UnknownKeyXYZ"}, width=100, height=100) == [
        "say \"Unsupported Gemini action press_key; unknown key 'UnknownKeyXYZ'\""
    ]
    assert action_to_lines("hotkey", {"keys": ["ctrl_l", "bogus"]}, width=100, height=100)[
        0
    ].startswith("say \"Unsupported Gemini action hotkey; unknown key 'bogus'")


def test_coordinate_and_magnitude_maths() -> None:
    assert denormalize_coord(0, 1280) == 0
    assert denormalize_coord(999, 1280) == 1278  # clamped to the last pixel row/column
    assert denormalize_coord(1000, 1280) == 1278
    assert denormalize_coord(-50, 1280) == 0
    assert denormalize_coord(500, 1000) == 500
    with pytest.raises(ValueError):
        denormalize_coord(float("inf"), 1000)
    with pytest.raises(ValueError):
        denormalize_coord(float("nan"), 1000)
    with pytest.raises(ValueError):
        denormalize_coord(True, 1000)
    with pytest.raises(ValueError):
        denormalize_coord(5, 0)
    assert denormalize_magnitude(300, 500) == 150
    assert denormalize_magnitude(-300, 500) == 150
    assert denormalize_magnitude(0, 500) == 1
    with pytest.raises(ValueError):
        denormalize_magnitude("lots", 500)


def test_build_payload_defaults_and_empty_input() -> None:
    payload = build_payload([], max_tokens=64)
    assert payload["tools"][0]["computerUse"]["environment"] == DEFAULT_ENVIRONMENT
    assert payload["contents"][0]["role"] == "user"
    assert payload["generationConfig"]["maxOutputTokens"] == 64
    assert "systemInstruction" not in payload


def test_frame_size_prefers_the_newest_screenshot() -> None:
    sized = Message("user", "a", images=(JPEG,), size=(1440, 900))
    assert frame_size([Message("user", "hi")]) == (1280, 800)
    assert frame_size([sized]) == (1440, 900)
    assert frame_size([Message("user", "x", images=(JPEG,)), sized]) == (1440, 900)


@pytest.mark.asyncio
async def test_text_parts_become_say_lines() -> None:
    sse = _sse(
        {"candidates": [{"content": {"parts": [{"text": "I will "}, {"text": "open Safari\n"}]}}]},
        _function_call("press_key", {"key": "super_l"}),
    )

    def handler(request: httpx.Request) -> httpx.Response:
        del request
        return httpx.Response(200, content=sse)

    provider = _provider(handler)
    lines = [
        line
        async for line in provider.stream(
            [Message("user", "open it", images=(JPEG,), size=(1000, 500))]
        )
    ]
    assert lines[0] == 'say "I will open Safari"\n'
    assert lines[1] == "press cmd\n"
    _assert_parses([line.strip() for line in lines], 1000, 500)


@pytest.mark.asyncio
async def test_http_and_event_errors_scrub_the_key() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        del request
        return httpx.Response(403, text="bad key g-secret")

    provider = _provider(handler)
    with pytest.raises(ProviderError) as info:
        async for _ in provider.stream([Message("user", "hi")]):
            pass
    assert "g-secret" not in str(info.value)
    assert "HTTP 403" in str(info.value)

    def error_handler(request: httpx.Request) -> httpx.Response:
        del request
        return httpx.Response(
            200, content=_sse({"error": {"status": "PERMISSION_DENIED", "message": "g-secret"}})
        )

    provider = _provider(error_handler)
    with pytest.raises(ProviderError) as event_info:
        async for _ in provider.stream([Message("user", "hi")]):
            pass
    assert "g-secret" not in str(event_info.value)
    assert "PERMISSION_DENIED" in str(event_info.value)


def test_registry_wants_gemini_key(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    with pytest.raises(ProviderError):
        get_provider("gemini-computer-use:gemini-4-neon")
    with pytest.raises(ValueError):
        get_provider("gemini-computer-use:")
    monkeypatch.setenv("GEMINI_API_KEY", "g-key")
    provider = get_provider("gemini-computer-use:gemini-4-neon")
    assert provider.name == "gemini-computer-use:gemini-4-neon"


class _SizedFrame:
    def grab(self) -> Frame:
        return Frame(jpeg=JPEG, width=1440, height=900, captured_at=0.0)

    def close(self) -> None:
        return None


class _WatchingProvider:
    name = "watching"

    def __init__(self, provider: FakeProvider) -> None:
        self._provider = provider
        self.seen: list[list[Message]] = []

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        self.seen.append(list(messages))
        return self._provider.stream(messages, max_tokens=max_tokens)


@pytest.mark.asyncio
async def test_loop_hands_the_frame_size_to_the_provider() -> None:
    provider = _WatchingProvider(FakeProvider("fake:x", ['done "ok"\n']))
    await run_task(
        "look at the screen",
        provider=provider,
        emit=lambda _: None,
        capturer=_SizedFrame(),
    )
    message = provider.seen[0][-1]
    assert message.size == (1440, 900)
    assert message.images == (JPEG,)
