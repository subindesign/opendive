"""Utterance hygiene: silence gate, transcript cleaning, multilingual stop words."""

from __future__ import annotations

import array

from opendive.audio.utterance import clean_transcript, heard_speech, is_stop


def _pcm(amplitude: float, samples: int = 1600) -> bytes:
    values = array.array("h", [int(amplitude * 32767)] * samples)
    return values.tobytes()


def test_a_silent_recording_has_no_speech() -> None:
    assert heard_speech(_pcm(0.0), 16000) is False
    assert heard_speech(_pcm(0.001), 16000) is False
    assert heard_speech(_pcm(0.2), 16000) is True


def test_noise_tags_are_dropped_and_a_tag_only_transcript_is_empty() -> None:
    assert clean_transcript("[BLANK_AUDIO]") == ""
    assert clean_transcript("(coughing) ♪") == ""
    assert clean_transcript("  Hello [noise] world  ") == "Hello world"


def test_stop_words_are_whole_utterances_in_many_languages() -> None:
    for text in ("stop", "Stop!", "stop, stop", "멈춰", "그만", "stop please", "arrête"):
        assert is_stop(text), text
    for text in ("stop the timer", "please open Safari", "that is the stop button"):
        assert not is_stop(text), text
