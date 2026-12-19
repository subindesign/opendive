"""Energy VAD with hangover: has speech started, and has the speaker stopped?"""

from __future__ import annotations

import math
from collections.abc import Sequence

SAMPLE_RATE = 16000
SPEECH_RMS = 0.01


def rms_dbfs(pcm: bytes) -> float:
    """Level of 16-bit little-endian mono PCM in dBFS (0 = full scale).

    -inf for empty or silent input. Used by `heard_speech`: a recording
    without a single loud enough 30 ms window is silence, not a request."""
    count = len(pcm) // 2
    if count == 0:
        return float("-inf")
    total = 0.0
    for i in range(0, count * 2, 2):
        sample = int.from_bytes(pcm[i : i + 2], "little", signed=True) / 32768.0
        total += sample * sample
    level = math.sqrt(total / count)
    return 20.0 * math.log10(level) if level > 0.0 else float("-inf")


def rms(samples: Sequence[float]) -> float:
    """Root-mean-square level of a block of float samples (about -1..1)."""
    if not samples:
        return 0.0
    total = 0.0
    for sample in samples:
        total += sample * sample
    return math.sqrt(total / len(samples))


class EndOfSpeech:
    """Feed it audio blocks; it reports when speech started and then stopped.

    A block counts as speech when its RMS is at least `threshold`. After the
    last speech block, `hangover_s` seconds of silence must pass before `feed`
    returns True.
    """

    def __init__(
        self,
        *,
        threshold: float = SPEECH_RMS,
        hangover_s: float = 0.6,
        sample_rate: int = SAMPLE_RATE,
        adaptive: bool = False,
        factor: float = 4.0,
    ) -> None:
        self.threshold = threshold
        self.hangover_s = hangover_s
        self.sample_rate = sample_rate
        self.adaptive = adaptive
        self.factor = factor
        self.noise_floor = threshold
        self.started = False
        self._silence_s = 0.0

    @property
    def silence_s(self) -> float:
        """Seconds of silence since the last speech block (0 while speech goes on)."""
        return self._silence_s

    def feed(self, block: Sequence[float]) -> bool:
        """Add one block of samples; True when speech has started and now ended."""
        level = rms(block)
        limit = self.threshold
        if self.adaptive:
            limit = max(self.threshold, self.noise_floor * self.factor)
        if level >= limit:
            self.started = True
            self._silence_s = 0.0
            return False
        if self.adaptive and not self.started:
            self.noise_floor = self.noise_floor * 0.95 + level * 0.05
        if not self.started:
            return False
        self._silence_s += len(block) / self.sample_rate
        return self._silence_s >= self.hangover_s
