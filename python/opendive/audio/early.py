"""Early transcription: start STT in the pause before the speaker has finished.

`record_until_silence` reports every pause (the first silent block after
speech) through `on_pause`. `EarlyTranscriber.offer` turns that into an STT
request on a worker thread while the end-of-speech hangover is still running,
so the transcript is usually back by the time the recording stops. `finish`
uses that transcript when the speaker stayed quiet afterwards (no more than
`tail_s` of new audio); otherwise it transcribes the whole recording.
"""

from __future__ import annotations

import threading
from collections.abc import Sequence
from typing import Protocol

from .vad import SAMPLE_RATE
from .voice import wav_bytes


class Transcriber(Protocol):
    """What the early path needs: WAV bytes in, text out (an SttClient)."""

    def transcribe(self, wav: bytes) -> str: ...


class EarlyTranscriber:
    """Runs one STT request at a time, as early as the first pause allows."""

    def __init__(
        self,
        transcriber: Transcriber,
        *,
        sample_rate: int = SAMPLE_RATE,
        min_audio_s: float = 0.5,
        min_new_s: float = 0.25,
        tail_s: float = 0.2,
    ) -> None:
        self._transcriber = transcriber
        self._sample_rate = sample_rate
        self._min_samples = int(min_audio_s * sample_rate)
        self._min_new_samples = int(min_new_s * sample_rate)
        self._tail_samples = int(tail_s * sample_rate)
        self._lock = threading.Lock()
        self._thread: threading.Thread | None = None
        self._covered = 0
        self._text: str | None = None
        self._error: Exception | None = None

    @property
    def started(self) -> bool:
        """True once an early transcription has been submitted."""
        return self._thread is not None

    @property
    def in_flight(self) -> bool:
        thread = self._thread
        return thread is not None and thread.is_alive()

    def offer(self, samples: Sequence[float]) -> bool:
        """Called from a pause: transcribe what has been said so far.

        Returns True when a transcription was started. Skips when the last one
        is still running, the audio is shorter than `min_audio_s`, or no more
        than `min_new_s` was said since the last one was submitted.
        """
        with self._lock:
            if self._thread is not None and self._thread.is_alive():
                return False
            count = len(samples)
            if count < self._min_samples or count - self._covered < self._min_new_samples:
                return False
            self._covered = count
            self._text = None
            self._error = None
            thread = threading.Thread(
                target=self._run,
                args=(wav_bytes(samples, sample_rate=self._sample_rate),),
                name="opendive-early-stt",
                daemon=True,
            )
            self._thread = thread
            thread.start()
            return True

    def _run(self, wav: bytes) -> None:
        try:
            text = self._transcriber.transcribe(wav)
        except Exception as exc:  # surfaced by finish(), which then re-tries
            with self._lock:
                self._error = exc
            return
        with self._lock:
            self._text = text

    def finish(self, samples: Sequence[float]) -> str:
        """The transcript for the whole recording.

        The early transcript is used when the speaker stayed quiet after it was
        started (no more than `tail_s` of new audio); otherwise the whole
        recording is transcribed now.
        """
        with self._lock:
            thread, covered = self._thread, self._covered
        if thread is not None and len(samples) - covered <= self._tail_samples:
            thread.join()
            with self._lock:
                text, error = self._text, self._error
            if error is None and text:
                return text
        return self._transcriber.transcribe(wav_bytes(samples, sample_rate=self._sample_rate))
