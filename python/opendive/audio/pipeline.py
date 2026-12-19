"""The voice pipeline: silence gate → transcription → cleaning → stop check.

A recording without a loud enough moment is never sent to a speech service;
the transcript is cleaned of noise tags; a whole-utterance stop word ("stop",
"멈춰") comes back as `stop=True` so the session stops the task instead of
starting a new one.
"""

from __future__ import annotations

from collections.abc import Callable, Sequence
from dataclasses import dataclass

from .utterance import clean_transcript, heard_speech, is_stop
from .vad import SAMPLE_RATE
from .voice import wav_bytes


@dataclass(frozen=True)
class VoiceResult:
    text: str
    stop: bool = False
    silent: bool = False


class VoicePipeline:
    """`transcribe(wav_bytes) -> str` is the STT callable (local or cloud)."""

    def __init__(
        self,
        transcribe: Callable[[bytes], str],
        *,
        sample_rate: int = SAMPLE_RATE,
    ) -> None:
        self.transcribe = transcribe
        self.sample_rate = sample_rate

    def process(self, samples: Sequence[float]) -> VoiceResult:
        """Gate, transcribe, clean and classify one recording of float samples."""
        wav = wav_bytes(samples, sample_rate=self.sample_rate)
        if not heard_speech(wav[44:], self.sample_rate):
            return VoiceResult(text="", silent=True)
        text = clean_transcript(self.transcribe(wav))
        if not text:
            return VoiceResult(text="", silent=True)
        return VoiceResult(text=text, stop=is_stop(text))
