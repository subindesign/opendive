"""VoicePipeline: silence gate, transcript cleaning, stop-word classification."""

from __future__ import annotations

from opendive.audio.pipeline import VoicePipeline


def _samples(amplitude: float, count: int = 1600) -> list[float]:
    return [amplitude] * count


def test_a_silent_recording_is_not_transcribed() -> None:
    called: list[int] = []

    def transcribe(_wav: bytes) -> str:
        called.append(1)
        return "should not be used"

    result = VoicePipeline(transcribe).process(_samples(0.0))
    assert result.silent is True and result.text == ""
    assert called == []


def test_a_spoken_request_is_cleaned_of_noise_tags() -> None:
    pipeline = VoicePipeline(lambda _wav: "Open Safari [BLANK_AUDIO] now")
    result = pipeline.process(_samples(0.2))
    assert result.text == "Open Safari now"
    assert result.stop is False and result.silent is False


def test_a_stop_word_comes_back_as_stop() -> None:
    pipeline = VoicePipeline(lambda _wav: "멈춰")
    result = pipeline.process(_samples(0.2))
    assert result.stop is True and result.text == "멈춰"


def test_a_tag_only_transcript_is_silent() -> None:
    pipeline = VoicePipeline(lambda _wav: "[BLANK_AUDIO]")
    result = pipeline.process(_samples(0.2))
    assert result.silent is True and result.text == ""
