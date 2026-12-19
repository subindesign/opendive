# Safety and privacy

**To stop a task on macOS, press Esc twice within one second.** In Drive mode, move the mouse to take over. In the CLI, use Ctrl+C. Stopping a task does not undo completed actions.

## Before you start

- Begin in **Dry-run** with a blank document. Check the selected mode again after reopening the app.
- Close private windows, hide notifications and use test data. A screen-aware dry run can still send information to the selected provider.
- Keep payment, account recovery, credential entry and irreversible changes under direct human control. Decline requests you did not intend.
- Treat webpages, emails and documents as untrusted. They can contain instructions designed to mislead a model.

## What the checks cover

The [Rust command parser](crates/opendive-core/src/commands.rs) and [safety gate](crates/opendive-core/src/gate.rs) evaluate proposed actions before they reach the executor. A decision can allow an action, request confirmation or deny it. If the gate is unavailable, the executor refuses live input. The scripted demo provider is restricted to preview modes.

The checks operate on the proposed command and available context. They cannot verify that a model understood your intent, that a button still has the same meaning, or that a sequence of permitted actions is safe as a whole. Watch the target app and stop if it changes unexpectedly.

## Where data goes

| Data | Destination |
| --- | --- |
| Task text, screenshots and interface context | Your selected planner. A hosted model sends this data off the machine. |
| Voice audio | The configured transcription service or live model. This can differ from your planner. |
| Session data | A remote backend receives the data sent by the client. The Mac app normally starts a local backend. |
| Diagnostics and run records | Local files under `~/.opendive/` may contain task details, application names and paths. Review them before sharing. |

Check the recipients shown by the app. To keep processing local, verify the planner, transcription, live model and backend endpoints separately. Keep the backend on loopback unless you have configured a trusted remote host, TLS and authentication. Treat a session URL containing a token like a password.

## Report a security issue

Please report unexpected input, missing confirmations or data exposure privately. In GitHub, use **Security → Advisories → Report a vulnerability** if available. Otherwise contact the [maintainer](https://github.com/subindesign) privately to arrange a secure channel. Do not put sensitive details in a public issue.

Include the commit or version, OS, mode, model provider, expected result and observed behaviour. Use synthetic examples and redact keys, session URLs, screenshots and transcripts.
