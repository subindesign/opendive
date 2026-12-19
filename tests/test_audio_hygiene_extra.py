"""Extra audio hygiene coverage: VAD edge cases, transcript cleaning, pipeline, early STT."""

from __future__ import annotations

import array
import io
import threading
import wave

import pytest
from opendive.audio.early import EarlyTranscriber
from opendive.audio.pipeline import VoicePipeline
from opendive.audio.utterance import clean_transcript, heard_speech, is_stop, looks_complete
from opendive.audio.vad import EndOfSpeech, rms, rms_dbfs
from opendive.audio.voice import wav_bytes


def _pcm(amplitude: float, samples: int = 1600) -> bytes:
    values = array.array("h", [int(amplitude * 32767)] * samples)
    return values.tobytes()


def _samples(amplitude: float, count: int = 1600) -> list[float]:
    return [amplitude] * count


class _Transcriber:
    def __init__(self, text: str | None = None, *, fail_first: bool = False) -> None:
        self.text = text
        self.fail_first = fail_first
        self.calls: list[int] = []

    def transcribe(self, wav: bytes) -> str:
        self.calls.append(len(wav))
        if self.fail_first and len(self.calls) == 1:
            raise RuntimeError("stt down")
        if self.text is not None:
            return self.text
        return f"call{len(self.calls)}"


class _SlowFirstTranscriber:
    """Blocks the first (early) call until released so call order is deterministic."""

    def __init__(self) -> None:
        self.calls = 0
        self.started = threading.Event()
        self.release = threading.Event()

    def transcribe(self, wav: bytes) -> str:
        del wav
        self.calls += 1
        if self.calls == 1:
            self.started.set()
            self.release.wait(timeout=2.0)
            return "early"
        return f"call{self.calls}"


def test_rms_dbfs_measures_level_and_handles_digital_silence() -> None:
    assert rms_dbfs(b"") == float("-inf")
    assert rms_dbfs(_pcm(0.0)) == float("-inf")
    full = rms_dbfs(array.array("h", [32767] * 100).tobytes())
    half = rms_dbfs(array.array("h", [16384] * 100).tobytes())
    assert full == pytest.approx(0.0, abs=0.01)
    assert half == pytest.approx(-6.02, abs=0.05)
    assert rms_dbfs(_pcm(0.001)) == pytest.approx(-60.2, abs=0.2)
    assert rms_dbfs(_pcm(0.002)) == pytest.approx(-54.05, abs=0.2)


def test_heard_speech_honours_the_silence_floor() -> None:
    assert heard_speech(_pcm(0.0), 16000) is False
    assert heard_speech(_pcm(0.001), 16000) is False
    assert heard_speech(_pcm(0.002), 16000) is True
    assert heard_speech(b"", 16000) is False
    burst = _pcm(0.0, 1600) + _pcm(0.2, 1600) + _pcm(0.0, 1600)
    assert heard_speech(burst, 16000) is True
    assert heard_speech(_pcm(0.0, 1600) + _pcm(0.2, 800), 8000) is True


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("", ""),
        ("   ", ""),
        ("...", ""),
        ("12345", "12345"),
        ("[hello]", ""),
        ("[BLANK_AUDIO]", ""),
        ("(coughing) \u266a", ""),
        ("*laughs* ok", "ok"),
        ("\uc548\ub155 [noise]", "\uc548\ub155"),
        ("\u266a \u266b", ""),
        ("  Hello [noise] world  ", "Hello world"),
    ],
)
def test_clean_transcript_strips_noise_tags_and_keeps_words(text: str, expected: str) -> None:
    assert clean_transcript(text) == expected


@pytest.mark.parametrize(
    "text",
    [
        "stop",
        "cancel",
        "cancel that",
        "abort",
        "halt",
        "never mind",
        "basta",
        "para",
        "stopp",
        "h\u00f6r auf",
        "\u0441\u0442\u043e\u043f",
        "\u043e\u0441\u0442\u0430\u043d\u043e\u0432\u0438\u0441\u044c",
        "\u505c",
        "\u6b62\u3081\u3066",
        "\u3084\u3081\u3066",
        "\uadf8\ub9cc",
        "\uba48\ucdb0",
        "\u062a\u0648\u0642\u0641",
        "hey opendive stop",
        "stop please",
        "ok stop now",
        "stop stop",
        "stop stop stop",
        "STOP!!!",
        "Stop, please!",
        "opendive, \uba48\ucdb0",
    ],
)
def test_is_stop_accepts_polite_and_multilingual_stop_utterances(text: str) -> None:
    assert is_stop(text) is True, text


@pytest.mark.parametrize(
    "text",
    [
        "",
        "stop the timer",
        "cancel my subscription",
        "don't stop",
        "stop stop stop stop",
        "please open Safari",
        "\uadf8\ub9cc\ub465",
        "that is the stop button",
    ],
)
def test_is_stop_rejects_sentences_and_too_many_repeats(text: str) -> None:
    assert is_stop(text) is False, text


@pytest.mark.parametrize(
    "text",
    [
        "open Safari",
        "open Safari.",
        "hello world",
        "  open Safari  ",
        "\uc0ac\ud30c\ub9ac\ub97c \uc5f4\uc5b4\uc918",
    ],
)
def test_looks_complete_accepts_finished_utterances(text: str) -> None:
    assert looks_complete(text) is True, text


@pytest.mark.parametrize(
    "text",
    [
        "",
        "  ",
        "open Safari and",
        "scroll down,",
        "scroll down;",
        "scroll down:",
        "click the",
        "click a",
        "open Safari with",
        "open Safari \u2014",
        "open Safari-",
    ],
)
def test_looks_complete_flags_trailing_punctuation_and_dangling_words(text: str) -> None:
    assert looks_complete(text) is False, text


def test_end_of_speech_waits_for_the_whole_hangover() -> None:
    detector = EndOfSpeech(hangover_s=0.1)
    assert detector.feed([0.0] * 16000) is False
    assert detector.started is False and detector.silence_s == 0.0
    assert detector.feed([0.2] * 1600) is False
    assert detector.started is True and detector.silence_s == 0.0
    for _ in range(3):
        assert detector.feed([0.0] * 400) is False
    assert detector.silence_s == pytest.approx(0.075)
    assert detector.feed([0.0] * 400) is True
    assert detector.silence_s == pytest.approx(0.1)


def test_speech_resets_the_silence_clock() -> None:
    detector = EndOfSpeech(hangover_s=0.1)
    detector.feed([0.2] * 1600)
    for _ in range(3):
        assert detector.feed([0.0] * 400) is False
    assert detector.feed([0.2] * 100) is False
    assert detector.silence_s == 0.0
    for _ in range(3):
        assert detector.feed([0.0] * 400) is False
    assert detector.feed([0.0] * 400) is True


def test_adaptive_vad_raises_the_limit_before_speech_and_freezes_it_after() -> None:
    detector = EndOfSpeech(threshold=0.01, hangover_s=0.1, adaptive=True)
    for _ in range(50):
        detector.feed([0.02] * 100)
    assert detector.noise_floor > 0.015
    assert detector.started is False
    # 0.03 is above the plain threshold but below the raised limit (floor * 4).
    assert detector.feed([0.03] * 100) is False
    assert detector.started is False
    assert detector.feed([0.5] * 100) is False
    assert detector.started is True
    floor = detector.noise_floor
    for _ in range(10):
        detector.feed([0.0] * 100)
    assert detector.noise_floor == floor


def test_non_adaptive_vad_ignores_the_noise_floor() -> None:
    detector = EndOfSpeech(threshold=0.01, adaptive=False)
    assert detector.noise_floor == 0.01
    assert detector.feed([0.02] * 100) is False
    assert detector.started is True
    assert detector.noise_floor == 0.01
    assert rms([]) == 0.0
    assert rms([0.5]) == pytest.approx(0.5)


def test_voice_pipeline_passes_a_complete_wav_to_the_transcriber() -> None:
    seen: list[bytes] = []

    def transcribe(wav: bytes) -> str:
        seen.append(wav)
        return "Open Safari [BLANK_AUDIO] now"

    result = VoicePipeline(transcribe).process(_samples(0.2))
    assert result.text == "Open Safari now"
    assert result.stop is False and result.silent is False
    assert len(seen) == 1
    wav = seen[0]
    assert wav[:4] == b"RIFF"
    assert len(wav) > 44
    with wave.open(io.BytesIO(wav)) as reader:
        assert (reader.getnchannels(), reader.getsampwidth(), reader.getframerate()) == (
            1,
            2,
            16000,
        )
        assert reader.getnframes() == 1600


def test_voice_pipeline_cleans_and_classifies_spoken_stop_words() -> None:
    stopped = VoicePipeline(lambda _wav: "[BLANK_AUDIO] \uba48\ucdb0 [noise]").process(
        _samples(0.2)
    )
    assert (stopped.text, stopped.stop, stopped.silent) == ("\uba48\ucdb0", True, False)
    shouted = VoicePipeline(lambda _wav: "Stop!").process(_samples(0.2))
    assert (shouted.text, shouted.stop) == ("Stop!", True)
    blank = VoicePipeline(lambda _wav: "   ").process(_samples(0.2))
    assert (blank.text, blank.stop, blank.silent) == ("", False, True)


def test_voice_pipeline_silence_gate_uses_the_configured_rate() -> None:
    calls: list[bytes] = []

    def transcribe(wav: bytes) -> str:
        calls.append(wav)
        return "hello"

    pipeline = VoicePipeline(transcribe, sample_rate=8000)
    silent = pipeline.process(_samples(0.0, 800))
    assert (silent.silent, silent.text) == (True, "")
    assert calls == []
    spoken = pipeline.process(_samples(0.2, 800))
    assert (spoken.text, spoken.silent, spoken.stop) == ("hello", False, False)
    assert len(calls) == 1
    with wave.open(io.BytesIO(calls[0])) as reader:
        assert reader.getframerate() == 8000


def test_early_transcriber_offers_at_a_pause_and_uses_the_early_text() -> None:
    transcriber = _Transcriber("early-text")
    early = EarlyTranscriber(transcriber, min_audio_s=0.5, min_new_s=0.25, tail_s=0.2)
    base = _samples(0.2, 16000)
    assert early.offer(_samples(0.2, 1000)) is False
    assert early.started is False
    assert early.offer(base) is True
    assert early.started is True
    assert early.offer(base + _samples(0.2, 100)) is False
    assert early.finish(base) == "early-text"
    assert len(transcriber.calls) == 1

    whole = _Transcriber("whole")
    plain = EarlyTranscriber(whole)
    assert plain.finish(base) == "whole"
    assert plain.started is False and plain.in_flight is False
    assert len(whole.calls) == 1


def test_early_transcriber_retranscribes_when_extra_audio_arrived() -> None:
    transcriber = _SlowFirstTranscriber()
    early = EarlyTranscriber(transcriber, min_audio_s=0.5, min_new_s=0.25, tail_s=0.2)
    base = _samples(0.2, 16000)
    assert early.offer(base) is True
    assert transcriber.started.wait(timeout=2.0)
    result = early.finish(base + _samples(0.2, 8000))
    transcriber.release.set()
    assert result == "call2"
    assert transcriber.calls == 2


def test_early_transcriber_retries_after_a_failed_early_call() -> None:
    transcriber = _Transcriber("retry-text", fail_first=True)
    early = EarlyTranscriber(transcriber, min_audio_s=0.5)
    base = _samples(0.2, 16000)
    assert early.offer(base) is True
    assert early.finish(base) == "retry-text"
    assert len(transcriber.calls) == 2


def test_wav_bytes_clamps_out_of_range_samples() -> None:
    wav = wav_bytes([2.0, -2.0, 0.5], sample_rate=16000)
    with wave.open(io.BytesIO(wav)) as reader:
        frames = reader.readframes(3)
    decoded = array.array("h")
    decoded.frombytes(frames)
    assert list(decoded) == [32767, -32767, 16383]
