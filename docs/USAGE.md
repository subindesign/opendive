# Using OpenDive

[Back to OpenDive](../README.md) · [Safety and privacy](../SECURITY.md)

## Choose a model

The planner decides what to do next. Speech recognition turns audio into text. You can use different providers for each. Start with a typed task to check the planner before adding voice.

| Choice | Setup | CLI provider |
| --- | --- | --- |
| Scripted demo | No credentials. Replays a fixed example and cannot operate your desktop. | `fake:script` |
| Local model | Run Ollama locally and choose an installed vision-capable model. | `ollama:<model>` |
| ChatGPT | Install the Codex CLI and sign in with `codex login` using your ChatGPT account. | `chatgpt:` |
| OpenAI API | Configure an OpenAI API key and choose a vision model. | `openai:<model>` |
| OpenRouter | Configure an OpenRouter API key and choose a supported model. | `openrouter:<vendor>/<model>` |

Replace placeholders with model IDs from your setup. Provider support varies by model. A text-only model cannot interpret screenshots. Check **Settings → Model** in the app or run these commands from the repository root:

```sh
.venv/bin/opendive doctor
.venv/bin/opendive models
```

The app can store provider keys in the macOS login Keychain. For the CLI, use your shell's environment or a secret manager. Keep keys out of commands you share, screenshots and tracked files.

## Grant permissions as needed

Open **System Settings → Privacy & Security** and select the app that macOS lists for the request. The terminal and OpenDive can have separate permissions.

| Permission | When you need it |
| --- | --- |
| Screen Recording | Reading the desktop for a screen-aware task |
| Accessibility | Using the system-wide talk shortcut or sending input |
| Microphone | Speaking directly into the app |

If a change has no effect, quit and reopen the relevant app. The offline demo in the [quick start](../README.md#1-run-the-offline-demo) skips all three.

## Try a screen-aware task

Open a blank document with no sensitive information on screen. This example uses your signed-in ChatGPT account and sends screen context to the provider. Leave out `--live` to preview the actions.

```sh
.venv/bin/opendive run --provider chatgpt: --text "Type a packing list for a weekend in Sydney"
```

For a local planner, replace `chatgpt:` with `ollama:` followed by your local model ID. Verify the endpoint and speech configuration separately. A local planner alone does not make the entire session local.

Once you understand the preview, choose **Background** or **Drive** in the app to allow real input. The CLI uses `--live` with an explicit consent prompt. A live run plans against the current screen and may differ from the preview. Decline anything unexpected. Press **Esc twice within one second** to stop, or **Ctrl+C** in the CLI.

## Voice input

Use **Settings → Voice** to choose a microphone and configure speech recognition. Check the shortcut in **Settings → Shortcuts**. Hold the shortcut while speaking, then release it to submit the transcript. If you prefer typing, enter a request in the app and press Return.

For CLI microphone support, install the voice dependencies and configure a transcription service. The voice extra supplies capture libraries. It does not start a speech server.

```sh
uv sync --locked --extra voice
.venv/bin/opendive run --voice --provider chatgpt: --stt qwen3
```

The CLI accepts `qwen3` (local port 8001), `whisper` (local port 8014) or a compatible transcription URL via `--stt`. Use `--voice-file sample.wav` instead of `--voice` for a recording. A remote transcription service receives the audio.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| The app cannot start its backend | Run `uv sync --locked` and use the [launch command](../README.md#2-launch-the-app) from the repository root. It points the app to this checkout's executable. |
| Every task produces “hello world” | The scripted demo is active. Select a real model. |
| The screen is blank | Check Screen Recording permission and restart the app. |
| Speech produces no text | Check the selected microphone, permissions and transcription service. Try a typed task to isolate the problem. |
| The app shows a plan but nothing happens | Check the mode and any pending confirmation. Dry-run and Guide never send input. |
| Live input is unavailable after a source change | Run `make rebuild-core` with the virtual environment active, then rerun `.venv/bin/opendive doctor`. |

For CLI options, run `.venv/bin/opendive run --help`. Review diagnostic output before sharing it.
