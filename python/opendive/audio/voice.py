"""Push-to-talk: record the microphone until the speaker stops; WAV helpers."""

from __future__ import annotations

import array
import io
import wave
from collections.abc import Callable, Iterable, Sequence

from .vad import SAMPLE_RATE, EndOfSpeech

BLOCK = 1024


def wav_bytes(samples: Iterable[float], *, sample_rate: int = SAMPLE_RATE) -> bytes:
    """16-bit mono WAV in memory from float samples (about -1..1)."""
    pcm = array.array("h")
    for sample in samples:
        clamped = max(-1.0, min(1.0, float(sample)))
        pcm.append(int(clamped * 32767))
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(sample_rate)
        wav.writeframes(pcm.tobytes())
    return buffer.getvalue()


def capture_speech(
    read_block: Callable[[], Sequence[float]],
    *,
    detector: EndOfSpeech,
    max_samples: int,
    on_pause: Callable[[list[float]], object] | None = None,
) -> list[float]:
    """Read blocks until the speaker has stopped; returns the float samples.

    `on_pause(samples)` fires once at the onset of every pause (the first
    silent block after speech) — the window early transcription starts in.
    """
    collected: list[float] = []
    paused = False
    while len(collected) < max_samples:
        block = read_block()
        collected.extend(block)
        if detector.feed(block):
            break
        if on_pause is not None and detector.started:
            if detector.silence_s > 0:
                if not paused:
                    paused = True
                    on_pause(list(collected))
            else:
                paused = False
    return collected


def record_until_silence(
    *,
    max_s: float = 20.0,
    hangover_s: float = 0.6,
    threshold: float | None = None,
    sample_rate: int = SAMPLE_RATE,
    adaptive: bool = True,
    on_pause: Callable[[list[float]], object] | None = None,
) -> list[float]:
    """Block on the microphone until the speaker stops; returns float samples."""
    try:
        import sounddevice as sd  # optional dependency: the `voice` extra
    except ImportError as exc:  # pragma: no cover - exercised without the extra
        raise RuntimeError(
            "microphone capture needs the voice extra: uv sync --extra voice"
        ) from exc

    detector = EndOfSpeech(hangover_s=hangover_s, sample_rate=sample_rate, adaptive=adaptive)
    if threshold is not None:
        detector.threshold = threshold
    with sd.InputStream(
        samplerate=sample_rate, channels=1, dtype="float32", blocksize=BLOCK
    ) as stream:

        def read_block() -> list[float]:
            data, _ = stream.read(BLOCK)
            return [float(row[0]) for row in data]

        return capture_speech(
            read_block,
            detector=detector,
            max_samples=int(max_s * sample_rate),
            on_pause=on_pause,
        )
