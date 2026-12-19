#!/usr/bin/env python3
"""Synthetic voice fixtures for the Linux smoke (no microphone in the container).

  --raw PATH      raw S16_LE 16 kHz mono tone — what the ALSA `file` plugin
                  feeds the client's cpal capture stream (smoke/asoundrc)
  --wav PATH      the same tone as a 16 kHz mono 16-bit WAV (`voice --wav`)
  --silence PATH  an all-zero WAV — the RMS gate must skip the STT server
"""

import argparse
import math
import struct
import wave

RATE = 16000
TONE_HZ = 440.0
AMPLITUDE = 0.25


def tone(seconds):
    return [
        int(AMPLITUDE * 32767 * math.sin(2 * math.pi * TONE_HZ * i / RATE))
        for i in range(int(RATE * seconds))
    ]


def write_wav(path, samples):
    with wave.open(path, "wb") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(RATE)
        handle.writeframes(b"".join(struct.pack("<h", s) for s in samples))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--raw")
    parser.add_argument("--wav")
    parser.add_argument("--silence")
    args = parser.parse_args()
    if args.raw:
        # 8 s so several recordings (partials included) never reach EOF.
        samples = tone(8.0)
        with open(args.raw, "wb") as handle:
            handle.write(b"".join(struct.pack("<h", s) for s in samples))
        print(f"fixture: {args.raw} {len(samples)} samples (raw s16le {RATE} Hz mono)")
    if args.wav:
        samples = tone(0.6)
        write_wav(args.wav, samples)
        print(f"fixture: {args.wav} {len(samples)} samples (wav {RATE} Hz mono 16-bit)")
    if args.silence:
        samples = [0] * int(RATE * 0.6)
        write_wav(args.silence, samples)
        print(f"fixture: {args.silence} {len(samples)} samples (silence)")


if __name__ == "__main__":
    main()
