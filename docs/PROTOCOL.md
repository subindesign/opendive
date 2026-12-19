# OpenDive protocol v1 (brain server)

The app (or any client) talks to the brain over one WebSocket per session.

- Endpoint: `ws://127.0.0.1:8765/v1/session` (default loopback address), started by
  `opendive serve [--host 127.0.0.1] [--port 8765] [--provider <spec>] [--token <t>]
  [--allow-live] [--pointer <spec>]`.
- Authentication uses `?token=<t>`. A server accepting live input always
  requires a token. If none is supplied, it generates one at startup and
  includes it in the printed session URL. Keep that URL private.
  The scripted demo disables live input.
- Text frames: one JSON envelope `{"v": 1, "type": "<event>", "data": {…}}`.
- Binary frames: 13-byte header `>BdI` (`kind: u8`, `ts: f64`, `seq: u32`)
  followed by the payload. `kind` 1 = JPEG screen frame, client → brain.

## Events

client → brain

| type | data |
|---|---|
| `session.create` | `{app?, version?, mode?: "dry-run"\|"guide"\|"background"\|"drive", provider?, consent?, consent_recipients?: ["OpenAI", …], capabilities?: ["ax.query", "ax.elements", …], privacy_box?: [x0, y0, x1, y1], privacy_app?: "<bundle id>", executor?: "brain"\|"client", resume?: "<session id>"}` |
| `session.list` | `{}` — ask for the brain's session list (`sessions` reply) |
| `history.list` | `{limit?}` — ask for recent runs (`history` reply; `limit` defaults to 20, clamped to 1..100) |
| `media.frame.meta` | `{width, height, ts}` — size and epoch time of the binary screen frame that follows |
| `memory.set` | `{text}` — the user's memory (≤ 2000 chars) for this session's planner prompt only; `""` clears it |
| `routines.set` | `{routines: [{name, plan: {request, target, steps}}, …]}` — up to 32 named routines this client owns |
| `input.text.append` | `{text}` — start a run (one run at a time); `run <name>` replays a routine from `routines.set` |
| `confirm.reply` | `{id, answer: bool}` — answer to `confirm.request` |
| `command.result` | `{id, ran: bool, note}` — answer to a `computer.execute` (client executor) |
| `stop.request` | `{}` — the client's kill switch fired: stop the run now |
| `client.state` | `{mode}` |
| `ping` | `{}` |
| `ax.elements` | `{table, frame_seq, frame: [w, h], elements?: [AXElement], truncated?, unchanged?}` — the client's accessibility element table for its target app (see “Accessibility queries”; `unchanged: true` may omit `elements`, at most 150 elements) |
| `ax.result` | `{query_id, app?: string\|null, elements: [AXElement], windows?: [[x, y, w, h]], frame?: [w, h]}` — the client's answer to `ax.query` |

brain → client

| type | data |
|---|---|
| `session.created` | `{session, protocol: 1, mode, resumed?}` — `resumed: true` when a parked session came back |
| `run.started` | `{task, provider, live}` |
| `turn` | `{turn}` |
| `frame` | `{turn, width, height, source}` — a frame was attached to this turn; `source` is `client` (streamed by the app) or `screen` (the brain's own grab) |
| `computer.commands` | `{turn, verb, line, events: [str]}` |
| `rejected` | `{turn, line, code, message}` |
| `confirm.request` | `{id, turn, line, code, reason, timeout_s?}` — wait for `confirm.reply` (`timeout_s` = the server's `CONFIRM_TIMEOUT_S`, 180 s, then no) |
| `computer.execute` | `{id, line, events: [str]}` — client-executor session: post this plan on the client and answer `command.result` |
| `outcome` | `{turn, line, verdict, ran, note}` |
| `run.finished` | `{stop, turns, commands, rejected}` |
| `error` | `{code, message}` — `bad_json`, `empty_task`, `busy`, `unknown_event`, `unknown_confirm`, `unknown_execution`, `provider`, `invalid_memory`, `invalid_routines`, `invalid_privacy_box`, `invalid_privacy_app`, `invalid_capabilities`, `invalid_executor`, `invalid_resume`, `unknown_session`, `session_active`, `invalid_frame_meta`, `privacy`, `privacy_blocked`, `pointer`, `live_refused` |
| `pong` | `{}` |
| `sessions` | `{sessions: [{id, app, mode, provider, connected, running, created, last_seen}, …]}` — reply to `session.list` |
| `history` | `{runs: [{id, ts, task, turns, commands, rejected, stop}, …]}` — reply to `history.list`, newest first; `ts` is epoch seconds from the run record (or the file mtime) |
| `ax.query` | `{query_id, app?: string\|null}` — ask the client for its current accessibility element table; the client answers `ax.result` with the same `query_id` |

## Accessibility queries (`ax.*`)

The client can answer a brain `ax.query` with an `ax.result` and can push its
numbered accessibility element table as `ax.elements`. These three events and
the element shapes below are defined in this spec and in
`crates/opendive-protocol`. The Python brain server (`opendive serve`) and the
macOS app speak them: in a private acting session (bound to one target app)
the app pushes `ax.elements` after a frame, and it answers `ax.query` with
`ax.result` (the server asks only sessions that carry `privacy_app`, and falls
back to its own AX when no reply arrives). The Linux and Windows Rust clients
do not use the `ax.*` events yet.

- `ax.query` (brain → client): `{query_id, app?: string|null}`. Ask the client
  for its current table. `query_id` is echoed in `ax.result`; `app` names the
  app to read, and null/absent means the session's target app or the frontmost
  app. The server and the Swift client write `app: null` when unset.
- `ax.result` (client → brain): `{query_id, app?: string|null, elements:
  [AXElement], windows?: [Rect], frame?: Size}`. The answer to `ax.query`.
  `elements` is the (possibly empty) element list; `windows` are the target
  app's window rectangles `[x, y, w, h]` in frame pixels; `frame` is the frame
  size `[w, h]` the rects are in. The Swift client writes `app: null` when the
  app could not be read.
- `ax.elements` (client → brain): `{table, frame_seq, frame: Size, elements?:
  [AXElement], truncated?: bool, unchanged?: bool}`. The client's element table
  for its target app. `table` is the client's id for the table (an element
  command echoes it back), `frame_seq` is the frame (`0..4294967295`) the rects
  were read for, `frame` is the frame size. `elements` holds at most 150
  elements. `truncated: true` says the client capped the list; `unchanged: true`
  says the table named still holds for this newer frame (`elements` may be
  omitted). Only a client bound to one target app (pid plus start time) sends
  it.

`AXElement` — one element of the target app:

| field | type | notes |
|---|---|---|
| `role` | string, required | accessibility role, e.g. `AXButton` |
| `x`, `y`, `w`, `h` | integer, required | frame-pixel rect of the element |
| `n` | integer ≥ 1 | 1-based element number inside its `ax.elements` table |
| `title`, `label`, `placeholder`, `id`, `value` | string | visible name / value; never a secure field's value |
| `enabled` | boolean | `false` when the element is disabled |
| `help` | string | accessibility help text (tooltip) |
| `ancestor` | string | for an unnamed element: its nearest named ancestor (not a window) |
| `dialog` | string | title and text of the sheet, dialog or alert the element sits in |
| `layer` | `menu` \| `popover` \| `sheet` \| `dialog` | the open surface the element sits in (listed first) |

`Rect` = `[x, y, w, h]` (integers); `Size` = `[w, h]` (non-negative
integers). Secure (password) fields and everything under them are never
listed. The Rust crate spells the types `AxElement`, `AxElements`, `AxResult`,
`AxQuery` and `AxLayer` (`menu` / `popover` / `sheet` / `dialog`).

## Notes for clients

- Media frames: send `media.frame.meta` (`{width, height, ts}`) then one binary
  frame with `kind = 1` (JPEG). The meta is consumed by the binary frame that
  follows; without it the frame is kept with `width = height = 0`. A client
  that streams frames is the session's capture source — the brain uses its
  newest frame in preference to grabbing the screen itself (the brain only
  grabs when the client sent none). The macOS app streams the display through
  ScreenCaptureKit: ≤ 1280 px on the longest edge, 2 fps, change-gated on a
  64×64 thumbnail (mean difference ≥ 1.5), own windows and `--exclude-app`
  left out.
- The client sends `session.create` first; everything else needs a session.
- `memory.set` and `routines.set` are per-connection: the brain holds them for
  that session only and never writes them to disk. `memory` reaches the
  planner prompt as one fenced, untrusted hint; a routine is replayed only by
  `input.text.append {text: "run <name>"}` and its steps still go through the
  same safety gate.
- Private mode: `session.create {privacy_box: [x0, y0, x1, y1]}` (frame
  pixels) turns on the frame guard. Streamed frames with more than 2% lit
  pixels outside the box are dropped before any run can use them; the brain
  sends `error {code: "privacy"}` and refuses further runs (`privacy_blocked`)
  for the rest of that session. The box is a heuristic guard, not a
  substitute for the client masking every frame. An optional `privacy_app`
  (bundle identifier, stripped, ≤ 200 chars; else `error {code:
  "invalid_privacy_app"}`) limits the brain's accessibility reads to that
  app's windows: the element table, `click #N` resolution and routine
  lookups walk only its windows, never the frontmost app's.
- Capabilities: `session.create {capabilities: ["ax.query", "ax.elements"]}`
  advertises what the client can answer (names from the spec's
  `x-capabilities`). The field is optional; it must be a JSON list of strings,
  anything else answers `error {code: "invalid_capabilities"}`. A client that
  advertises a list without `ax.query` is not asked for its element table; one
  that omits the field is asked with the short timeout (1 s) and the brain
  falls back to its own accessibility reader when no `ax.result` arrives. The
  app advertises `["ax.query", "ax.elements"]`.
- `live` runs: `mode` `background` / `drive` need `--allow-live` on the server
  and `"consent": true` in `session.create`; anything else answers
  `error {code: "live_refused"}` before the run starts.
- Consent set: `session.create {consent_recipients: ["OpenAI", …]}` carries the
  companies the user accepted in the client's consent gate; `[]` means the
  user accepted nothing outside this Mac, and an absent field keeps the legacy
  shape (no set sent). The brain validates it strictly — a JSON list of at most
  64 non-empty strings (stripped, deduplicated, ≤ 200 chars each) — and answers
  `error {code: "invalid_consent_recipients"}` before creating a session on
  anything else. When the message claims `"consent": true`, the set must cover
  every recipient of the provider/model or the claim answers
  `error {code: "live_refused"}`.
- Client executor (V2.1): `session.create {executor: "client"}` (default
  `"brain"`; anything else is `error {code: "invalid_executor"}`) moves only
  the posting of input to the client machine. The brain still gates and
  confirms every command exactly as usual; instead of posting it, the brain
  sends `computer.execute {id, line, events}` (ids start at 1 per run) and
  waits up to 120 s for `command.result {id, ran, note}`. `ran: true` means
  the client posted the plan; `ran: false` carries the reason in `note` and
  that note becomes the `outcome`'s note. A client `stop.request` (the
  client's kill switch, Esc×2 on Linux) abandons a waiting execute
  (`stopped (Esc twice)`), no further command is executed, and
  `run.finished` carries `stop: "stopped"`. A `command.result` for an unknown
  id, or for one already answered by the client, is `error {code:
  "unknown_execution"}`; a late result for an id `stop.request` already
  resolved is expected (stale) and is not an error. Live client-executor
  sessions still need `--allow-live` and `consent: true`.
  Implemented in `python/opendive/server/executor.py`, `clients/linux`
  (`exec.rs` / `kill.rs`: a live `opendive-linux run` sends `executor:
  "client"`, posts plans with X11 XTEST and grabs Escape for the kill switch)
  and `clients/windows` (`win_exec.rs` / `input.rs` / `hook.rs`: `SendInput`
  and a `WH_KEYBOARD_LL` hook for Escape twice).
- Pointer lane (`serve --pointer dexter` / `dexter:ws://host:port/ws`): the
  planner's `point "…"` lines are resolved by a local pointer model that
  returns ordinary move/click/scroll lines, which still pass the same gate.
  Only enabled for sessions that sent a `privacy_box` (frames leave the
  brain); a bad spec answers `error {code: "pointer"}` before the run.

## Remote brain and sessions

- **TLS + token.** `opendive serve --host 0.0.0.0 --port 8765 --tls-cert
  cert.pem --tls-key key.pem --token T` listens as `wss://` and requires
  `?token=T` on the URL; without the cert pair it stays plain `ws://`
  (loopback by default). The Rust clients take `--url wss://host:8765`,
  `--token T` and `--ca-cert FILE` (a PEM root for a private CA, on top of the
  platform trust store); the macOS app takes `--brain-url wss://host:8765` /
  `--brain-token T` (or `OPENDIVE_BRAIN_URL` / `OPENDIVE_BRAIN_TOKEN`) and
  then does not start a local `opendive serve` at all. `--url` /
  `--brain-url` add the `/v1/session` path when it is missing.
  `opendive sessions --url wss://host:8765 --token T [--ca-cert FILE] [--json]`
  prints the server's session list.
- **Session resume.** A connection that closes (Wi-Fi blip, app restart of the
  socket) does not have to lose its session: the brain *parks* it for
  `RESUME_TTL_S` (300 s) with its id, app, mode, provider, consent, executor,
  memory, routines, privacy box (and blocked flag), privacy app and newest streamed frame.
  A new connection sends `session.create {resume: "<id>"}` and gets
  `session.created {session: <the same id>, protocol: 1, mode: <the stored
  mode>, resumed: true}` with all of that state restored; a field present in
  the resuming `session.create` (mode, provider, consent, executor, privacy
  box, privacy app) overrides it, an absent one keeps the stored value. `unknown_session`
  means the id is unknown or the TTL ran out; `session_active` means that
  session is attached elsewhere (or this connection already has one);
  `invalid_resume` is a malformed value. A run in flight when the connection
  drops is stopped before the session is parked (confirmations answer no,
  a waiting `computer.execute` resolves, `should_stop` turns true) and a
  session is never parked while a run is still going — the next
  `input.text.append` after a resume starts a fresh run.
- **Session list.** `session.list` (`{}`) → `sessions` with every session the
  brain knows: attached ones first (`connected: true`), then parked ones
  (`connected: false`), oldest first; `created` / `last_seen` are wall-clock
  epoch seconds, `running` is true only while a run is in progress. The app
  and clients resume by keeping the `session.created.session` id: the macOS
  app keeps it across a dropped socket and sends `session.create {resume}`
  on the next connect (falling back to a fresh session if the brain answers
  `unknown_session`); the Rust clients send it with `run --resume ID`.
- Session state stays in process memory only; nothing is written to disk.

## Rust crate and shared test vectors

`crates/opendive-protocol` is the typed (serde) form of this spec:

- `Envelope<T>` (`ClientEnvelope` / `BrainEnvelope`) — one text frame
  `{"v":1,"type":...,"data":...}`; `Envelope::new(message)`, `to_json()`,
  `from_json()` (refuses any `v` but 1: `ProtocolError::Version`).
- `ClientEvent` (14 kinds) and `BrainEvent` (15 kinds), one struct per event:
  `SessionCreate` (`privacy_box: Option<[u32; 4]>`, `consent`, `provider`,
  `executor: Option<Executor>` = `brain` | `client`, `resume: Option<String>`,
  `consent_recipients: Option<Vec<String>>`),
  `SessionList`, `MediaFrameMeta`,
  `MemorySet`, `RoutinesSet` (`RoutineStep` = plan / press / type, serialised
  as the exact `Step.payload()` the brain's `Step.read` compares against),
  `ConfirmReply`, `CommandResult` (`id`, `ran`, `note`), `StopRequest`,
  `ClientState`, `AxElements`, `AxResult`; `SessionCreated` (`mode: Mode`,
  `resumed: Option<bool>`), `RunStarted`, `Turn`,
  `Frame` (`source: FrameSource`), `ComputerCommands`, `Rejected`,
  `ConfirmRequest`, `ComputerExecute` (`id`, `line`, `events`), `Outcome`,
  `RunFinished`, `ErrorEvent`, `Pong`, `Sessions` (`SessionInfo`: `id`, `app`,
  `mode`, `provider`, `connected`, `running`, `created`, `last_seen`),
  `AxQuery`; plus `AxElement` / `AxLayer` (the element shape, `layer` =
  `menu` | `popover` | `sheet` | `dialog`) and the `Size` / `Rect` aliases.
  `kind()` returns the wire `type`.
  The spec carries `x-executors` (`brain`, `client`) and
  `x-default-executor` (`brain`) alongside `x-modes`.
- `MediaHeader` — `to_bytes()` / `from_bytes()` / `encode(payload)` for the
  13-byte `>BdI` header (`FRAME_KIND = 1`, `HEADER_BYTES = 13`).
- `SPEC_JSON` embeds this spec; `PROTOCOL_VERSION`, `SESSION_PATH`,
  `DEFAULT_PORT`.

The spec now also carries `x-event-data` — per event the `required` and
`optional` keys of its `data` object — and `x-vectors`. The shared schema test
vectors live in `protocol/vectors/`:

- `dry-run.jsonl` — one recorded dry-run session, 39 envelopes:
  session.create → session.created; a streamed `media.frame.meta`; ping →
  pong; `memory.set`, `routines.set` (press / type / plan steps),
  `client.state` (accepted silently); the instant run "scroll down"; a
  `fake:script` planner run ("write an email"); a second `session.create
  {provider: "fake:bad"}` and a run with `rejected` lines; a `confirm.reply`
  with no waiting request → `error {code: "unknown_confirm"}`.
  `session.created.session` is the placeholder `0123456789ab` (the brain
  assigns a fresh 12-hex id per connection).
- `media-header.json` — `>BdI` rows: `kind`, `ts`, `seq` and the expected hex
  bytes.
- `history.jsonl` — `history.list {limit: 2}` → `history` with two runs
  (newest first); the server replays it against a temp runs dir, and the crate
  round-trips both envelopes.
- `ax.jsonl` — the static accessibility exchange: `ax.query` with and without
  `app`, `ax.elements` with elements plus `unchanged: true`, and `ax.result`
  with windows and a frame. No dry-run session emits the `ax.*` events (they
  need a target app), so this file is hand-authored in
  `scripts/gen_protocol_vectors.py` and the crate round-trips it.

Both sides are pinned to those files: `cargo test -p opendive-protocol`
(round-trips every vector line through the typed events, checks the spec /
`x-event-data` against the types, checks the header bytes) and
`tests/test_protocol_vectors.py` (boots the in-process server, sends the
vector's client lines, asserts the server's replies equal the vector's brain
lines). `scripts/gen_protocol_vectors.py` re-records the vectors after a
deliberate wire change. `confirm.request` and `outcome` are live-only, so they
are covered by the crate's sample tests rather than the dry-run vector.

## Mac app connection

Implemented in `python/opendive/server/__init__.py` with tests in
`tests/test_server.py`. The Swift app (`BrainModel.swift`) speaks protocol v1:
it starts `opendive serve --port 0 --allow-live`, opens one WebSocket, sends
`session.create` + `input.text.append`, and answers `confirm.request`.
Live sessions need the server flag `--allow-live` and `"consent": true` in
`session.create`; the `mode` also accepts `"dry-run"` (default).
