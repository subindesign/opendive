"""Google Gemini Computer Use (`gemini-computer-use:<model>`) over httpx.

A Gemini computer-use model answers with `functionCall` parts on a 0-999 grid
over the screenshot. This adapter maps each action onto OpenDive grammar lines
in pixels (the loop's `LineParser` space) and yields them as they arrive.

Nothing is silently dropped: an unknown action, a missing coordinate or a
blocked / unconfirmed `safety_decision` becomes a `say "..."` line. Every
emitted line is ordinary grammar, so it goes through the same safety gate and
dry-run/live handling as any other provider's.
"""

from __future__ import annotations

import base64
import json
import math
from collections.abc import AsyncIterator, Mapping, Sequence
from typing import Any

import httpx

from .. import _core
from .base import Message, ProviderError

GEMINI_URL = "https://generativelanguage.googleapis.com/v1beta/models"
DEFAULT_ENVIRONMENT = "ENVIRONMENT_DESKTOP"
GRID = 1000
DEFAULT_SCROLL_MAGNITUDE = 300
DEFAULT_SIZE = (1280, 800)

# Gemini Computer Use key names (X11 / Playwright / W3C spellings) that the
# grammar does not already know, mapped onto names it does. The grammar stays
# the authority: `gemini_key` asks `_core.parse_line` whether a key is real.
_KEY_ALIASES: dict[str, str] = {
    "control_l": "control",
    "control_r": "rightcontrol",
    "ctrl_l": "control",
    "ctrl_r": "rightcontrol",
    "shift_l": "shift",
    "shift_r": "rightshift",
    "alt_l": "option",
    "alt_r": "rightoption",
    "option_l": "option",
    "option_r": "rightoption",
    "super_l": "cmd",
    "super_r": "rightcmd",
    "meta_l": "cmd",
    "meta_r": "rightcmd",
    "command_l": "cmd",
    "command_r": "rightcmd",
    "caps_lock": "capslock",
    "arrow_left": "left",
    "arrow_right": "right",
    "arrow_up": "up",
    "arrow_down": "down",
    "kp_enter": "return",
    "linefeed": "return",
    "prior": "pageup",
    "next": "pagedown",
    "bracketleft": "[",
    "bracketright": "]",
    "apostrophe": "'",
    "audio_raise_volume": "volumeup",
    "audio_lower_volume": "volumedown",
    "audio_mute": "mute",
}


def _scrub(text: str, secret: str | None) -> str:
    return text.replace(secret, "***") if secret else text


def quote_arg(text: str) -> str:
    """Encode text as a double-quoted single-line argument of the grammar."""
    escaped = (
        text.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\r\n", "\n")
        .replace("\r", "\n")
        .replace("\n", "\\n")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def format_say(text: str) -> str:
    cleaned = " ".join(text.strip().split())
    return f"say {quote_arg((cleaned or 'action noted')[: _core.MAX_SAY_CHARS])}"


def denormalize_coord(value: object, size: int) -> int:
    """Map a normalised 0-999 coordinate to `[0, size - 1]` screenshot pixels."""
    if size <= 0:
        raise ValueError(f"screenshot dimension must be positive, got {size}")
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError(f"invalid coordinate: {value!r}")
    clamped = max(0.0, min(float(GRID - 1), float(value)))
    return max(0, min(size - 1, int(clamped / float(GRID) * size)))


def denormalize_point(x: object, y: object, width: int, height: int) -> tuple[int, int]:
    """Map a normalised `(x, y)` pair onto screenshot pixels."""
    return denormalize_coord(x, width), denormalize_coord(y, height)


def denormalize_magnitude(magnitude: object, axis_size: int) -> int:
    """Map a 0-999 scroll magnitude onto a positive number of pixels."""
    if axis_size <= 0:
        raise ValueError(f"axis dimension must be positive, got {axis_size}")
    if (
        isinstance(magnitude, bool)
        or not isinstance(magnitude, (int, float))
        or not math.isfinite(magnitude)
    ):
        raise ValueError(f"invalid scroll magnitude: {magnitude!r}")
    clamped = max(0.0, min(float(GRID), abs(float(magnitude))))
    return max(1, round((clamped / float(GRID)) * axis_size))


def gemini_key(raw: object) -> str | None:
    """A Gemini Computer Use key name as a grammar key, or None if unknown.

    Translates Gemini's X11/Playwright spellings, then asks the Rust grammar
    (`_core.parse_line`) whether the result is a key it knows. The grammar,
    not this adapter, is the authority on key names.
    """
    if not isinstance(raw, str):
        return None
    token = "space" if raw == " " else raw.strip().lower()
    if not token:
        return None
    if token == "delete":
        # X11 / Playwright `Delete` is forward delete; `BackSpace` is `delete`.
        token = "forwarddelete"
    candidate = _KEY_ALIASES.get(token, token)
    parsed = _core.parse_line(f"press {candidate}").command
    if parsed is None or parsed.verb != "press":
        return None
    keys = parsed.args.get("keys")
    if not isinstance(keys, list) or len(keys) != 1:
        return None
    return str(keys[0])


def _extract_xy(
    args: Mapping[str, Any], width: int, height: int, x_key: str = "x", y_key: str = "y"
) -> tuple[int, int] | None:
    if x_key not in args or y_key not in args:
        return None
    try:
        return denormalize_point(args[x_key], args[y_key], width, height)
    except ValueError:
        return None


def _unsupported_say(name: str, args: Mapping[str, Any], detail: str = "") -> str:
    bits: list[str] = [f"Unsupported Gemini action {name}"]
    if detail:
        bits.append(detail)
    intent = args.get("intent")
    if isinstance(intent, str) and intent.strip():
        bits.append(f"intent: {intent.strip()}")
    return format_say("; ".join(bits))


def action_to_lines(
    name: str, args: Mapping[str, Any] | None, *, width: int, height: int
) -> list[str]:
    """Convert one Gemini Computer Use function call into grammar lines.

    Every returned line parses cleanly with the Rust grammar at `width` x
    `height` — the test suite checks this for every action.
    """
    action = (name or "").strip().lower()
    data: Mapping[str, Any] = args if isinstance(args, Mapping) else {}

    # Honour Gemini's safety decisions before emitting any action.
    safety = data.get("safety_decision")
    if isinstance(safety, Mapping):
        decision = str(safety.get("decision", "")).strip().lower()
        explanation = str(safety.get("explanation") or "").strip()
        if decision == "blocked":
            msg = f"Blocked action {action}"
            return [format_say(f"{msg}: {explanation}" if explanation else msg)]
        if decision == "require_confirmation":
            msg = f"Confirmation required for {action}"
            return [format_say(f"{msg}: {explanation}" if explanation else msg)]

    if action in {"click", "click_at"}:
        pt = _extract_xy(data, width, height)
        if pt is None:
            return [_unsupported_say(action, data, "missing or invalid x/y")]
        return [f"click {pt[0]} {pt[1]}"]

    if action == "double_click":
        pt = _extract_xy(data, width, height)
        if pt is None:
            return [_unsupported_say(action, data, "missing or invalid x/y")]
        return [f"double {pt[0]} {pt[1]}"]

    if action == "triple_click":
        pt = _extract_xy(data, width, height)
        if pt is None:
            return [_unsupported_say(action, data, "missing or invalid x/y")]
        return [f"click {pt[0]} {pt[1]} left x3"]

    if action in {"right_click", "middle_click"}:
        pt = _extract_xy(data, width, height)
        if pt is None:
            return [_unsupported_say(action, data, "missing or invalid x/y")]
        button = "right" if action == "right_click" else "middle"
        return [f"click {pt[0]} {pt[1]} {button}"]

    if action in {"move", "hover_at"}:
        pt = _extract_xy(data, width, height)
        if pt is None:
            return [_unsupported_say(action, data, "missing or invalid x/y")]
        return [f"move {pt[0]} {pt[1]}"]

    if action == "drag_and_drop":
        start = _extract_xy(data, width, height, "start_x", "start_y")
        if start is None:
            start = _extract_xy(data, width, height)
        end = _extract_xy(data, width, height, "end_x", "end_y")
        if end is None:
            end = _extract_xy(data, width, height, "destination_x", "destination_y")
        if start is None or end is None:
            return [_unsupported_say(action, data, "missing or invalid drag coordinates")]
        return [f"drag {start[0]} {start[1]} {end[0]} {end[1]}"]

    if action in {"scroll", "scroll_at", "scroll_document"}:
        if action == "scroll_document" and "x" not in data and "y" not in data:
            pt = denormalize_point(500, 500, width, height)
        else:
            pt = _extract_xy(data, width, height)
            if pt is None:
                pt = denormalize_point(500, 500, width, height)
        direction = str(data.get("direction", "down")).strip().lower()
        raw_mag = data.get("magnitude_in_pixels", data.get("magnitude", DEFAULT_SCROLL_MAGNITUDE))
        try:
            if direction == "down":
                dx, dy = 0, denormalize_magnitude(raw_mag, height)
            elif direction == "up":
                dx, dy = 0, -denormalize_magnitude(raw_mag, height)
            elif direction == "right":
                dx, dy = denormalize_magnitude(raw_mag, width), 0
            elif direction == "left":
                dx, dy = -denormalize_magnitude(raw_mag, width), 0
            else:
                return [_unsupported_say(action, data, f"unknown scroll direction {direction!r}")]
        except ValueError as exc:
            return [_unsupported_say(action, data, str(exc))]
        return [f"scroll {pt[0]} {pt[1]} {dx} {dy}"]

    if action in {"type", "type_text_at"}:
        lines: list[str] = []
        if "x" in data and "y" in data:
            pt = _extract_xy(data, width, height)
            if pt is None:
                return [_unsupported_say(action, data, "invalid x/y for type")]
            lines.append(f"click {pt[0]} {pt[1]}")
        if data.get("clear_before_typing"):
            lines.append("press cmd+a")
            lines.append("press delete")
        text = data.get("text")
        if isinstance(text, str) and text:
            for idx in range(0, len(text), _core.MAX_TYPE_CHARS):
                lines.append(f"type {quote_arg(text[idx : idx + _core.MAX_TYPE_CHARS])}")
        if data.get("press_enter"):
            lines.append("press return")
        if not lines:
            return [_unsupported_say(action, data, "empty type text")]
        return lines

    if action == "press_key":
        norm = gemini_key(data.get("key"))
        if norm is None:
            return [_unsupported_say(action, data, f"unknown key {data.get('key')!r}")]
        return [f"press {norm}"]

    if action in {"hotkey", "key_combination"}:
        raw_keys = data.get("keys")
        if isinstance(raw_keys, str):
            parts = [p for p in raw_keys.split("+") if p]
        elif isinstance(raw_keys, Sequence) and not isinstance(raw_keys, (bytes, bytearray)):
            parts = [str(p) for p in raw_keys]
        else:
            parts = []
        if not parts:
            return [_unsupported_say(action, data, "missing keys")]
        normalized: list[str] = []
        for part in parts:
            norm = gemini_key(part)
            if norm is None:
                return [_unsupported_say(action, data, f"unknown key {part!r} in {raw_keys!r}")]
            normalized.append(norm)
        return [f"press {'+'.join(normalized)}"]

    if action in {"key_down", "key_up"}:
        norm = gemini_key(data.get("key"))
        if norm is None:
            return [_unsupported_say(action, data, f"unknown key {data.get('key')!r}")]
        return [f"hold {norm}" if action == "key_down" else f"release {norm}"]

    if action in {"wait", "wait_5_seconds"}:
        raw_sec: object = 5 if action == "wait_5_seconds" else data.get("seconds", 1)
        if (
            isinstance(raw_sec, bool)
            or not isinstance(raw_sec, (int, float))
            or not math.isfinite(raw_sec)
        ):
            return [_unsupported_say(action, data, f"invalid seconds {raw_sec!r}")]
        ms = max(0, min(int(_core.MAX_WAIT_MS), round(float(raw_sec) * 1000.0)))
        return [f"wait {ms}"]

    if action in {"mouse_down", "mouse_up"}:
        # `hold mouse` / `release mouse`; a `move` first makes the held move a drag.
        button = str(data.get("button", "left")).strip().lower()
        if button not in {"left", "right", "middle"}:
            button = "left"
        lines = []
        if "x" in data or "y" in data:
            pt = _extract_xy(data, width, height)
            if pt is None:
                return [_unsupported_say(action, data, "invalid x/y")]
            lines.append(f"move {pt[0]} {pt[1]}")
        lines.append(f"hold mouse {button}" if action == "mouse_down" else "release mouse")
        return lines

    # Known Gemini actions with no grammar equivalent, plus any unknown action:
    # always a `say` line so nothing is silently dropped.
    detail_parts: list[str] = []
    if action == "long_press":
        pt = _extract_xy(data, width, height)
        if pt is not None:
            detail_parts.append(f"at ({pt[0]}, {pt[1]})")
    elif action == "navigate" and isinstance(data.get("url"), str):
        detail_parts.append(f"url={data['url']}")
    elif action == "open_app" and isinstance(data.get("app_name"), str):
        detail_parts.append(f"app={data['app_name']}")
    return [_unsupported_say(action or "unknown", data, ", ".join(detail_parts))]


def build_payload(
    messages: Sequence[Message],
    *,
    max_tokens: int = 600,
    environment: str = DEFAULT_ENVIRONMENT,
) -> dict[str, Any]:
    """The `streamGenerateContent` request body with the `computerUse` tool."""
    system = "\n".join(m.content for m in messages if m.role == "system" and m.content)
    contents: list[dict[str, Any]] = []
    for message in messages:
        if message.role == "system":
            continue
        parts: list[dict[str, Any]] = [
            {
                "inlineData": {
                    "mimeType": "image/jpeg",
                    "data": base64.b64encode(image).decode("ascii"),
                }
            }
            for image in message.images
        ]
        parts.append({"text": message.content})
        contents.append(
            {"role": "model" if message.role == "assistant" else "user", "parts": parts}
        )
    if not contents:
        contents.append(
            {"role": "user", "parts": [{"text": "Inspect the screen and choose the next action."}]}
        )
    payload: dict[str, Any] = {
        "contents": contents,
        "tools": [{"computerUse": {"environment": environment}}],
        "generationConfig": {"maxOutputTokens": max_tokens},
    }
    if system:
        payload["systemInstruction"] = {"parts": [{"text": system}]}
    return payload


def frame_size(
    messages: Sequence[Message], default: tuple[int, int] = DEFAULT_SIZE
) -> tuple[int, int]:
    """The pixel size of the newest attached screenshot, else `default`."""
    for message in reversed(messages):
        if message.images and message.size is not None:
            width, height = message.size
            if width > 0 and height > 0:
                return (int(width), int(height))
    return default


def _sse_event(line: str) -> dict[str, Any] | None:
    if not line.startswith("data:"):
        return None
    try:
        event = json.loads(line[5:].strip())
    except json.JSONDecodeError:
        return None
    return event if isinstance(event, dict) else None


def _parts(event: dict[str, Any]) -> list[dict[str, Any]]:
    parts: list[dict[str, Any]] = []
    for candidate in event.get("candidates") or []:
        content = candidate.get("content") if isinstance(candidate, dict) else None
        raw = content.get("parts") if isinstance(content, dict) else None
        if isinstance(raw, list):
            parts.extend(p for p in raw if isinstance(p, dict))
    return parts


class GeminiComputerUseProvider:
    """Streams a Gemini computer-use turn as OpenDive command lines."""

    def __init__(
        self,
        *,
        name: str,
        model: str,
        api_key: str,
        timeout_s: float = 60.0,
        transport: httpx.AsyncBaseTransport | None = None,
        url: str = GEMINI_URL,
        environment: str = DEFAULT_ENVIRONMENT,
        default_size: tuple[int, int] = DEFAULT_SIZE,
    ) -> None:
        self.name = name
        self.model = model
        self._api_key = api_key
        self.timeout_s = timeout_s
        self._transport = transport
        self.url = url.rstrip("/")
        self.environment = environment
        self.default_size = default_size

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        width, height = frame_size(messages, self.default_size)
        payload = build_payload(messages, max_tokens=max_tokens, environment=self.environment)
        url = f"{self.url}/{self.model}:streamGenerateContent?alt=sse"
        headers = {"content-type": "application/json", "x-goog-api-key": self._api_key}
        text_buffer: list[str] = []

        def flush_text() -> str | None:
            if not text_buffer:
                return None
            combined = "".join(text_buffer).strip()
            text_buffer.clear()
            return format_say(combined) + "\n" if combined else None

        try:
            async with (
                httpx.AsyncClient(timeout=self.timeout_s, transport=self._transport) as client,
                client.stream("POST", url, headers=headers, json=payload) as response,
            ):
                if response.status_code >= 400:
                    body = (await response.aread()).decode("utf-8", "replace")
                    raise ProviderError(
                        f"{self.name}: HTTP {response.status_code}: "
                        f"{_scrub(body[:300], self._api_key)}"
                    )
                async for line in response.aiter_lines():
                    event = _sse_event(line)
                    if event is None:
                        continue
                    if "error" in event:
                        error = event["error"]
                        status = (
                            error.get("status") or error.get("code") or "unknown"
                            if isinstance(error, dict)
                            else "unknown"
                        )
                        raise ProviderError(
                            f"{self.name}: Gemini error {_scrub(str(status), self._api_key)}"
                        )
                    for part in _parts(event):
                        if part.get("thought"):
                            continue
                        call = part.get("functionCall") or part.get("function_call")
                        if isinstance(call, dict):
                            pending = flush_text()
                            if pending is not None:
                                yield pending
                            for out in action_to_lines(
                                str(call.get("name", "")),
                                call.get("args") if isinstance(call.get("args"), Mapping) else {},
                                width=width,
                                height=height,
                            ):
                                yield out + "\n"
                            continue
                        text = part.get("text")
                        if isinstance(text, str) and text:
                            text_buffer.append(text)
                            if "\n" in text:
                                pending = flush_text()
                                if pending is not None:
                                    yield pending
        except httpx.HTTPError as exc:
            raise ProviderError(f"{self.name}: {_scrub(str(exc), self._api_key)}") from None

        pending = flush_text()
        if pending is not None:
            yield pending
