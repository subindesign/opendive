# OpenDive benchmarks

Numbers from `opendive bench --n 10`, run on 2026-12-18 on this Mac:

- Apple M3 Max, macOS 26.5.2, Python 3.12.11
- frame 1280x827 → 85 KB JPEG

| what | mean | min | max | n | notes |
| --- | --- | --- | --- | --- | --- |
| capture (`ScreenCapturer.grab`) | 66.8 ms | 52.1 ms | 135.6 ms | 10 | Screen Recording permission; includes downscale + JPEG |
| instant (`parse_phrase("scroll down")`) | 1.9 µs | — | — | 2000 | Rust grammar, no model call |
| parse (`parse_line("click 40 60")`) | 3.1 µs | — | — | 2000 | Rust grammar |
| gate (`gate_check(click 40 60, risk 0.2)`) | 0.7 µs | — | — | 2000 | Rust safety gate |
| loop (one dry-run turn) | 29.0 µs | 27.3 µs | 96.1 µs | 100 | parse + dispatch + report, `fake` model, no capture |

`capture` is skipped with a note on stderr when Screen Recording permission or
an active display is missing; the remaining rows still run.

## Provider latency

Provider latency is a network measurement, so it is opt-in: pass the provider
spec. `opendive doctor --ping` sends one tiny request (answers ok / failed);
`bench --provider` times it `n` times and reports time to the first delta
(TTFT) and the total wall time.

Measured 2026-12-18 on the same Mac (key from the env, 3 requests):

| provider | ttft mean | ttft min | ttft max | total mean | total min | total max | n |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `gemini:gemini-2.5-flash` | 626.8 ms | 600.9 ms | 674.5 ms | 637.8 ms | 601.3 ms | 676.2 ms | 3 |

```
opendive bench --provider gemini:gemini-2.5-flash --provider-n 3
provider  ttft mean 626.8 ms  min 600.9  max 674.5  total mean 637.8 ms  min 601.3  max 676.2  n=3  gemini:gemini-2.5-flash
```

`fake:<replies.json>` works offline to check the plumbing without a key
(sub-millisecond results print in µs).

## Reproduce

```
opendive bench --n 10
opendive bench --provider <spec> --provider-n 3
```

## Notes

- Capture dominates a dry-run turn on a Mac (tens of ms); parsing, the gate
  and the loop skeleton are microseconds — the model call is the only other
  cost.
- `--provider` needs a key and the network (`opendive models` shows which key
  each vendor wants); never publish a number from a fake/stub provider.
- The Linux client (`clients/linux`) and the Swift app use their own capture
  paths (X11 / ScreenCaptureKit); this table is the macOS Python capturer.
