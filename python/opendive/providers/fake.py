"""The scripted provider: canned replies, offline tests and the dry-run demo."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from pathlib import Path

from .base import Message

# The fake streams in small chunks so the line parser is exercised mid-line.
CHUNK = 16

SCRIPTS: dict[str, list[str]] = {
    "script": [
        "I'll click the search field, say what I'm doing, type the query and press return.\n"
        "\n"
        "click 40 60\n"
        'say "Clicking the search field"\n'
        'type "hello world"\n'
        "press return\n",
        'done "Typed hello world and pressed return"\n',
    ],
    "bad": [
        "Let me try a few lines.\n\nclick 5\nnonsense line\nwait 20000\n",
        'done "Recovered after the rejected lines"\n',
    ],
}


class FakeProvider:
    """A provider with canned replies, streamed in small chunks."""

    def __init__(
        self,
        name: str,
        replies: list[str] | None = None,
        *,
        endless: str | None = None,
    ) -> None:
        self.name = name
        self._replies = replies or []
        self._endless = endless
        self._index = 0

    async def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        del messages, max_tokens
        if self._endless is not None:
            text = self._endless
        elif self._index < len(self._replies):
            text = self._replies[self._index]
            self._index += 1
        else:
            return
        for start in range(0, len(text), CHUNK):
            yield text[start : start + CHUNK]


def create_fake(spec_rest: str) -> FakeProvider:
    """`fake:script` · `fake:bad` · `fake:endless` · `fake:<path to a JSON list of replies>`."""
    name = spec_rest.strip() or "script"
    path = Path(name)
    if path.suffix == ".json" and path.is_file():
        data = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data, list):
            raise ValueError(f"{path}: a fake script is a JSON list of reply strings")
        return FakeProvider(f"fake:{name}", [str(item) for item in data])
    if name in SCRIPTS:
        return FakeProvider(f"fake:{name}", SCRIPTS[name])
    if name == "endless":
        return FakeProvider("fake:endless", endless="wait 100\n")
    raise ValueError(f"unknown fake script {name!r}; try script, bad, endless or a JSON file")
