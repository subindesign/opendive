# AGENTS.md — OpenDive

Read [CONTRIBUTING.md](CONTRIBUTING.md) for the development workflow and
[SECURITY.md](SECURITY.md) for safety and privacy boundaries.

## Layout

- `crates/opendive-core/` — pure Rust: command grammar, safety gate, event
  plan. No I/O, no OS calls, no clock. `#![forbid(unsafe_code)]`.
- `crates/opendive-py/` — PyO3 cdylib exposing it as `opendive._core`
  (`abi3-py311`).
- `python/opendive/` — the Python brain: CLI, providers, loop, capture,
  executor, audio.
- `app/` — SwiftUI app and headless client for macOS.
- `clients/` — Rust clients for Linux and Windows.
- `tests/` — pytest, offline only. Rust tests live in `crates/*/tests`.

## Rules

1. Tests stay offline: no network, no real key, no real input. Use the
   scripted `fake` provider and synthetic frames.
2. Dry-run stays the default. Anything that injects input goes through the
   safety gate and the kill switch.
3. The gate and the grammar exist **only** in Rust — never a Python copy. If
   Python needs types, they come from the core.
4. Fail closed at the boundary: a missing extension or a Rust panic means
   `GateUnavailable` → `--live` refuses to start.
5. No vendor SDKs (httpx only), no telemetry, exact pins (Python `==`, Rust `=`).
6. No secrets in code, tests, fixtures or git history.
7. `make ci` is the merge gate; run `make fmt` before sending a change.
