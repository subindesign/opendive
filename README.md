<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/brand/banner-dark-1280x640.png">
    <img src="docs/assets/brand/banner-1280x640.png" width="100%" alt="OpenDive — The free, open-source alternative to OpenAI Skydive. Just say what you need. OpenDive sees your screen, clicks and types for you. Safety first. Every action checked by a Rust-powered safety layer.">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/subindesign/opendive/actions/workflows/ci.yml"><img src="https://github.com/subindesign/opendive/actions/workflows/ci.yml/badge.svg?branch=main" alt="CI on main"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-355a87" alt="MIT licence"></a>
</p>

<p align="center">
  <a href="#about">About</a> ·
  <a href="#how-it-works">How It Works</a> ·
  <a href="#safety-first">Safety Architecture</a> ·
  <a href="#get-started-on-macos">Get Started</a> ·
  <a href="docs/USAGE.md#choose-a-model">Models</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

---

## About

Tell your computer what you want to do, by voice or text. OpenDive reads the screen, proposes the next step, checks every action through a Rust safety layer, and verifies the result before continuing. **Start in Dry-run** to see what it would click or type without changing anything.

OpenDive is an independent, MIT-licensed alternative to [OpenAI Skydive](https://openai.com/index/meet-skydive/). Bring **any model** — OpenAI, Anthropic, Gemini, your existing ChatGPT/Codex login, OpenRouter, or a 100% local vision model via Ollama/LM Studio/vLLM. OpenDive is free to use (hosted models may require a subscription or charge for usage).

| | **OpenDive** | **OpenAI Skydive** | **Traditional CUA** |
| :--- | :--- | :--- | :--- |
| **License & Cost** | **Free & MIT open-source** (BYO model or local) | Paid ChatGPT Pro / Business Premium | Varies |
| **Interaction Loop** | Continuous change-gated screen + voice streaming | Live video + audio streaming | Blocking screenshot → think → act loop |
| **Models** | **Any provider** (OpenAI, Claude, Gemini, ChatGPT/Codex, Ollama, etc.) | OpenAI GPT-6 family only | Single vendor / API |
| **Safety Layer** | **Auditable Rust gate** (`0.7 µs`, fail-closed) + dry-run default | Closed-source server-side safeguards | Minimal or prompt-only |
| **Platforms** | **macOS** (SwiftUI app); **Linux** & **Windows** *(experimental Rust clients)* | macOS & Windows (regional rollout) | Usually browser-only or VM |
| **Privacy & Telemetry** | **Zero telemetry**, local STT, secure-field blackout, privacy box | Cloud-hosted inference | Varies |

---

## How It Works

Traditional computer-use agents operate in a slow, blocking loop: request a screenshot, upload it, wait for one action, then request another screenshot.

OpenDive streams **change-gated desktop frames** and **voice** continuously into the planner while streaming commands back **one line at a time**. Every command is parsed and checked by the Rust core (`opendive-core`) in microseconds before a single mouse click or keystroke reaches your OS.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/diagrams/how-it-works-dark.svg">
    <img src="docs/assets/diagrams/how-it-works-light.svg" width="100%" alt="Previous computer use vs OpenDive continuous streaming with Rust safety gate">
  </picture>
</p>

### Try it on a blank document

Open a new TextEdit document and say **“Type a packing list for a weekend in Sydney.”** Choose how much you want OpenDive to do:

| Mode | What happens | Posts OS input? |
| :--- | :--- | :--- |
| **Dry-run** *(default)* | Preview the proposed clicks, keystrokes, and overlay target rings. The document stays blank. | No |
| **Guide** | Get on-screen instructions and click-through visual cues (circles, arrows, boxes, cards). You do the clicking and typing. | No |
| **Background** | OpenDive acts directly in the target app while you keep using your pointer. | Yes (gated) |
| **Drive** (`--live`) | OpenDive uses your mouse and keyboard. Move the mouse or press keys to take over. | Yes (gated) |

> [!IMPORTANT]
> **Press Esc twice within one second to stop.** OpenDive remembers your mode — check it before starting a new task.

**Measured core latency** ([`docs/BENCHMARKS.md`](docs/BENCHMARKS.md), M3 Max): `0.7 µs` Rust gate · `1.9 µs` instant commands · `3.1 µs` parser · `66.8 ms` capture (2 fps).

---

## Safety First

Giving an AI control of your mouse and keyboard demands deterministic, auditable guardrails — not prompt instructions that a model can ignore. In OpenDive, **the command grammar and safety gate live exclusively in pure Rust ([`crates/opendive-core/src/gate.rs`](crates/opendive-core/src/gate.rs), `#![forbid(unsafe_code)]`, zero I/O, linear-time regexes)** and are exposed to Python via PyO3.

If the safety layer is unavailable or panics, OpenDive **fails closed** (`GateUnavailable`) and live input is disabled.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/diagrams/security-architecture-dark.svg">
    <img src="docs/assets/diagrams/security-architecture-light.svg" width="100%" alt="OpenDive three-stage Rust-powered safety architecture">
  </picture>
</p>

> [!NOTE]
> **Dry-run prevents input, not data sharing.** A cloud model can still receive screenshots and your request. Close sensitive windows first, or use a local model (`ollama:`). Review unexpected prompts carefully, especially when a webpage or message asks the agent to act. See [safety limits and reporting](SECURITY.md).

<details>
<summary><strong>Inspect the full safety stack &amp; 5-stage Rust gate rules</strong></summary>

#### 1. Privacy & Input Hygiene *(Before the Model Sees Anything)*
- **Secure-field blackout**: Accessibility-identified password and secure fields are painted black in captured frames (`SecureFieldMask`) and excluded from element tables.
- **Privacy box & app exclusion**: Restrict capture to a specific app or screen region (`--privacy-app`, `--privacy-box`); a leaking frame drops and halts the session.
- **Secret redaction**: API keys, bearer tokens, and URL credentials are scrubbed before logs or provider error reporting.
- **Fenced untrusted context**: Per-app notes and user memory are fenced as untrusted data and can never alter safety gate verdicts.

#### 2. Five-Stage Rust Safety Gate (`opendive-core`)
Every action — from an LLM, live voice, instant phrase, or saved routine — is evaluated in strict order (first match wins):

1. **Hard `DENY`** — Blocks destructive shell commands (`sudo`, `rm -rf`, `curl | sh`, `mkfs`, `dd if=`, fork bombs, etc.) even when obfuscated with `$IFS`, ANSI-C `$'...'`, backslash line continuations, quote splitting, PowerShell `& ('r'+'m')`, cmd carets, or nested substitutions. Also blocks non-web URL schemes (`shortcuts:`, `ssh:`, `javascript:`, `file:`, `smb:`, `prefs:`, etc.).
2. **Context & Combo `CONFIRM`** — Requires approval for high-impact chords (`⌘Q`, `⌘W`, `⌘⌫`, `⌘Return`), multiline typed text, or pressing `Return` in message-send fields and terminals.
3. **Target Name Floor `CONFIRM`** — Resolves `#N` accessibility targets and forces confirmation whenever a button's visible title contains risky words (`Send`, `Submit`, `Delete`, `Remove`, `Trash`, `Pay`, `Buy`, `Purchase`, `Confirm`, `Sign out`, `Log out`).
4. **Risk Decider `CONFIRM`** — Runs an offline heuristic or structured model decider on mutating actions; scores `≥ 0.6` require confirmation.
5. **`ALLOW`** — Emits a deterministic OS event plan. If any step in a reply is denied, declined, or fails, **all remaining dependent steps in that reply are skipped**.

#### 3. Human Control & Transport Hardening
- **Dry-run by default** and explicit consent before posting real input.
- **Confirm Pill near your pointer**: One-click **Yes / No** right where you're looking (plus in the app window).
- **Instant `Esc × 2` kill switch**: Immediately halts the run and releases held modifier keys; moving your mouse or typing takes priority.
- **Authenticated brain server**: `opendive serve` uses per-launch token authentication (`hmac.compare_digest`), supports `wss://` TLS for remote sessions, and collects **zero telemetry** (audit logs stay local under `~/.opendive/runs`).

</details>

---

## Get started on macOS

The Mac app requires macOS 14 or later, Xcode Command Line Tools, Rust via `rustup`, and `uv`. The repository pins Python 3.12 and the Rust toolchain.

### 1. Run the offline demo

```sh
git clone https://github.com/subindesign/opendive.git
cd opendive
uv sync --locked
.venv/bin/opendive run --provider fake:script --no-screen --text "demo"
```

After dependencies are installed, this scripted run needs no API key, screen access, or microphone. It prints a simulated click, types “hello world” in the preview, and finishes with `stop: done`. No input reaches your apps.

### 2. Launch the app

Run these commands from the same directory:

```sh
make app
OPENDIVE_BIN="$PWD/.venv/bin/opendive" ./app/build/OpenDive.app/Contents/MacOS/OpenDive
```

Keep the terminal open. In **Settings → Model**, choose a provider and a model that can read screenshots. Review who will receive your data and grant the permissions you need. Select **Dry-run** and type a request first.

### 3. Speak a task

Set up transcription in **Settings → Voice**. Hold **Option + Space**, speak, then release. With multiple keyboard input sources, the default is **Control + Shift + Space**. Check **Settings → Shortcuts** for your current shortcut.

[Setup, permissions, voice, models and troubleshooting →](docs/USAGE.md)

---

## Explore the project

| For | Start here |
| :--- | :--- |
| Using the app or CLI | [Models, permissions, voice and examples](docs/USAGE.md) |
| Safety & security policy | [Safety limits and vulnerability reporting](SECURITY.md) |
| Building a client | [Session protocol](docs/PROTOCOL.md) · [Message schema](protocol/opendive-protocol.v1.json) |
| Working on OpenDive | [Contributing](CONTRIBUTING.md) · [Benchmarks](docs/BENCHMARKS.md) |
| Packaging a build | [macOS, Windows and Linux](docs/DISTRIBUTION.md) |

The SwiftUI app runs on **macOS** (primary, hardware-verified). [Linux](clients/linux) (X11/Wayland) and [Windows](clients/windows) (WGC/GDI — voice input & real-hardware QA pending) are available as experimental Rust clients. The Mac setup and shortcuts above apply to the SwiftUI app.

[MIT licence](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
