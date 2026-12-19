# Contributing to OpenDive

For a bug, include the commit, OS, mode, provider and the shortest steps that reproduce it. Use a blank document and synthetic data. For unexpected input or privacy concerns, follow [the private reporting process](SECURITY.md#report-a-security-issue).

## Set up a checkout

Follow the [macOS setup](README.md#get-started-on-macos) or use the [CI workflow](.github/workflows/ci.yml) for Linux build dependencies. Install Rust with rustup and Python tooling with uv. Run these commands at the repository root:

```sh
uv sync --locked
source .venv/bin/activate
make fmt
make ci
```

After changing the Rust extension, run `make rebuild-core` before testing Python. For Mac changes, run `swift test --package-path app` and `make app` on macOS. The tests use scripted providers and synthetic input. Some start short-lived servers on the loopback interface. They require no real credentials or live desktop input.

## Where to change things

| Area | Location |
| --- | --- |
| Command grammar, safety rules, event plans | [Pure Rust core](crates/opendive-core) and [Python bindings](crates/opendive-py) |
| Planner, providers, voice, CLI and session server | [Python package](python/opendive) |
| Mac app, overlay and native executor | [Swift sources](app/Sources) |
| Linux and Windows clients | [Rust clients](clients) |
| Wire format and compatibility tests | [Protocol reference](docs/PROTOCOL.md), [schema and vectors](protocol) |

## Submit a change

1. Create a branch for a single change. Keep unrelated formatting out of the diff.
2. Cover the behaviour with an offline test. For input changes, test confirmation, denial and interruption as well as success. Keep the grammar and safety rules in Rust.
3. Check that Dry-run still posts no input. Do not introduce real credentials, personal recordings or desktop captures into fixtures.
4. Open a pull request with the user-visible change, commands run and any tests skipped. Document new permissions or data recipients.
