"""StreamGuard: run each streamed line once.

A reply reaches the loop as text deltas and each complete line runs as soon
as it lands. Transports can hand the same text over twice (a chunk delivered
again, chunks out of order, a restarted reply) — without a guard the parser
would see `click 10 20` twice and click twice.

Providers that can see repeats yield `providers.base.Delta`s (text plus its
offset in the reply and the attempt it belongs to). This guard turns them
back into the reply text, in order and once:

- a chunk already seen at the same offset is dropped;
- a chunk ahead of a gap waits until the gap is filled;
- a new attempt passes on only the text beyond what already ran, after
  checking that it starts with that text; a new attempt that disagrees with
  lines that already ran is a different plan: the guard says so (`diverged`)
  and the turn stops so the planner looks at the screen again.

Plain `str` deltas carry no position and pass through unchanged: the model
may write the same line twice on purpose (scroll down, then scroll down).
"""

from __future__ import annotations

from ..providers.base import Delta

MAX_PENDING = 256  # chunks waiting for a gap; beyond this the stream is broken


class StreamGuard:
    def __init__(self) -> None:
        self.text = ""  # what was passed on: the reply as the parser sees it
        self.attempt = 0
        self._got = ""  # this attempt's text, contiguous from offset 0
        self._pending: dict[int, str] = {}  # offset -> text, ahead of a gap
        self.repeats = 0  # chunks dropped as already seen
        self.reordered = 0  # chunks that waited for an earlier one
        self.restarts = 0  # attempts after the first
        self.diverged: str | None = None  # why the stream cannot be trusted

    @property
    def missing(self) -> int:
        """Chunks still waiting for a gap that was never filled."""
        return len(self._pending)

    def feed(self, chunk: str) -> str:
        """The new text to pass on ("" when the chunk adds nothing yet)."""
        if self.diverged is not None:
            return ""
        if not isinstance(chunk, Delta):
            self.text += chunk
            return chunk
        if chunk.attempt < self.attempt:
            self.repeats += 1  # a late chunk from an attempt that was replaced
            return ""
        if chunk.attempt > self.attempt:
            self.attempt = chunk.attempt
            self.restarts += 1
            self._got = ""
            self._pending.clear()
        offset, text = chunk.offset, str(chunk)
        if offset < 0:
            return self._stop("a chunk with a negative offset")
        end = offset + len(text)
        have = len(self._got)
        if end <= have:
            if self._got[offset:end] != text:
                return self._stop("the same part of the reply arrived with different text")
            self.repeats += 1
            return ""
        if offset > have:
            if self._pending.get(offset, text) != text:
                return self._stop("the same part of the reply arrived with different text")
            if offset in self._pending:
                self.repeats += 1
                return ""
            if len(self._pending) >= MAX_PENDING:
                return self._stop("too many chunks out of order")
            self._pending[offset] = text
            self.reordered += 1
            return ""
        if self._got[offset:] != text[: have - offset]:
            return self._stop("the same part of the reply arrived with different text")
        self._got += text[have - offset :]
        self._drain()
        return self._emit()

    def _drain(self) -> None:
        while self._pending:
            have = len(self._got)
            ready = [offset for offset in self._pending if offset <= have]
            if not ready:
                return
            for offset in sorted(ready):
                text = self._pending.pop(offset)
                if offset + len(text) <= len(self._got):
                    if self._got[offset : offset + len(text)] != text:
                        self._stop("the same part of the reply arrived with different text")
                        return
                    continue
                if self._got[offset:] != text[: len(self._got) - offset]:
                    self._stop("the same part of the reply arrived with different text")
                    return
                self._got += text[len(self._got) - offset :]

    def _emit(self) -> str:
        """The part of this attempt beyond what already ran."""
        if self.diverged is not None:
            return ""
        passed = len(self.text)
        if len(self._got) <= passed:
            if self.text[: len(self._got)] != self._got:
                return self._stop("the model started its reply over with different lines")
            return ""
        if self._got[:passed] != self.text:
            return self._stop("the model started its reply over with different lines")
        new = self._got[passed:]
        self.text += new
        return new

    def _stop(self, reason: str) -> str:
        self.diverged = reason
        return ""
