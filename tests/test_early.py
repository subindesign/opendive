"""P5 early transcription: STT starts in the pause, before the hangover ends."""

from __future__ import annotations

import threading
import time

from opendive.audio.early import EarlyTranscriber, Transcriber
from opendive.audio.vad import EndOfSpeech
from opendive.audio.voice import capture_speech

# Small thresholds keep the numbers readable: 1600 samples = 0.1 s, 800 = 0.05 s.


def _early(client: Transcriber) -> EarlyTranscriber:
    return EarlyTranscriber(
        client,
        min_audio_s=0.05,
        min_new_s=0.05,
        tail_s=0.05,
    )


class FakeStt:
    """Scripted STT client: records each WAV and can block until released."""

    def __init__(self, texts: list[str] | None = None, gate: threading.Event | None = None) -> None:
        self.calls: list[bytes] = []
        self.texts = list(texts or [])
        self.gate = gate
        self.started = threading.Event()

    def transcribe(self, wav: bytes) -> str:
        self.calls.append(wav)
        self.started.set()
        if self.gate is not None:
            self.gate.wait(5.0)
        return self.texts.pop(0) if self.texts else ""


class FlakyStt:
    def __init__(self) -> None:
        self.calls = 0

    def transcribe(self, wav: bytes) -> str:
        self.calls += 1
        if self.calls == 1:
            raise RuntimeError("stt down")
        return "second time"


def test_capture_speech_reports_each_pause_start_with_the_samples_so_far() -> None:
    speech = [0.5] * 100
    quiet = [0.0] * 100
    blocks = iter([speech, quiet, quiet, speech, *[quiet] * 10])
    pauses: list[int] = []
    detector = EndOfSpeech(threshold=0.01, hangover_s=0.06)
    samples = capture_speech(
        lambda: next(blocks),
        detector=detector,
        max_samples=100_000,
        on_pause=lambda collected: pauses.append(len(collected)),
    )
    assert pauses == [200, 500]
    assert len(samples) == 1400


def test_finish_uses_the_early_transcript_when_the_speaker_stays_quiet() -> None:
    gate = threading.Event()
    client = FakeStt(["open Safari"], gate=gate)
    early = _early(client)
    speech = [0.5] * 1600  # 0.1 s
    assert early.offer(speech) is True
    assert client.started.wait(2.0)  # runs while the recording is still going
    gate.set()
    assert early.finish(speech) == "open Safari"
    assert len(client.calls) == 1


def test_finish_retranscribes_when_speech_carried_on() -> None:
    client = FakeStt(["open", "open Safari"])
    early = _early(client)
    first = [0.5] * 1600
    assert early.offer(first) is True
    assert early.finish(first + [0.5] * 1600) == "open Safari"  # 0.1 s more > tail
    assert len(client.calls) == 2


def test_offer_skips_short_audio_inflight_and_unchanged_audio() -> None:
    gate = threading.Event()
    client = FakeStt(["hello", "hello again"], gate=gate)
    early = _early(client)
    assert early.offer([0.5] * 100) is False  # 6 ms: too short
    first = [0.5] * 1600
    assert early.offer(first) is True
    assert early.offer(first + [0.5] * 1600) is False  # still in flight
    gate.set()
    deadline = time.time() + 2.0
    while early.in_flight and time.time() < deadline:
        time.sleep(0.01)
    assert early.in_flight is False
    assert early.offer(first + [0.5] * 400) is False  # 0.025 s new < min_new_s
    assert early.offer(first + [0.5] * 1600) is True  # 0.1 s new: another go


def test_finish_retries_when_the_early_attempt_failed() -> None:
    client = FlakyStt()
    early = _early(client)
    speech = [0.5] * 1600
    assert early.offer(speech) is True
    assert early.finish(speech) == "second time"
    assert client.calls == 2


def test_finish_retries_when_the_early_attempt_was_empty() -> None:
    client = FakeStt(["", "real text"])
    early = _early(client)
    speech = [0.5] * 1600
    assert early.offer(speech) is True
    assert early.finish(speech) == "real text"
    assert len(client.calls) == 2
