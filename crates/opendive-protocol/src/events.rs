//! Protocol v1 events, both directions.
//!
//! Field names and types mirror `docs/PROTOCOL.md` and the `x-event-data`
//! table in `protocol/opendive-protocol.v1.json`. Optional fields on
//! [`SessionCreate`], [`MediaFrameMeta::ts`] and [`ConfirmRequest::timeout_s`]
//! are omitted from the wire when they are `None` / default, exactly as the
//! Python server and the Swift app send them. [`AxResult::app`] and
//! [`AxQuery::app`] are always written, as `null` when unset, matching the
//! server's and the Swift client's accessibility wire.
//!
//! The enums are adjacently tagged (`"type"` + `"data"`) so that flattening
//! one into [`crate::Envelope`] gives the spec's envelope.

use serde::{Deserialize, Serialize};

/// A run mode (`session.create.mode`, `session.created.mode`, `client.state.mode`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum Mode {
    /// Plan only; nothing is ever posted (the default).
    #[default]
    #[serde(rename = "dry-run")]
    DryRun,
    /// Never acts: says and draws on the overlay.
    #[serde(rename = "guide")]
    Guide,
    /// Posts input to the frontmost app's process only.
    #[serde(rename = "background")]
    Background,
    /// Real pointer and keyboard input.
    #[serde(rename = "drive")]
    Drive,
}

impl Mode {
    /// Every mode, in the spec's `x-modes` order.
    pub const ALL: [Mode; 4] = [Mode::DryRun, Mode::Guide, Mode::Background, Mode::Drive];

    /// The wire string (`"dry-run"`, `"guide"`, `"background"`, `"drive"`).
    pub fn as_str(self) -> &'static str {
        match self {
            Mode::DryRun => "dry-run",
            Mode::Guide => "guide",
            Mode::Background => "background",
            Mode::Drive => "drive",
        }
    }
}

impl std::fmt::Display for Mode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Where the frame attached to a `frame` event came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum FrameSource {
    /// A frame streamed by the client (`media.frame.meta` + binary frame).
    #[serde(rename = "client")]
    Client,
    /// The brain's own screen grab.
    #[serde(rename = "screen")]
    Screen,
}

/// Who posts a live command's input (`session.create.executor`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum Executor {
    /// The brain posts the input on its own machine (the default).
    #[default]
    #[serde(rename = "brain")]
    Brain,
    /// The connected client posts the input (`computer.execute` →
    /// `command.result`), for a brain on another machine.
    #[serde(rename = "client")]
    Client,
}

impl Executor {
    /// Every executor, in the spec's `x-executors` order.
    pub const ALL: [Executor; 2] = [Executor::Brain, Executor::Client];

    /// The wire string (`"brain"`, `"client"`).
    pub fn as_str(self) -> &'static str {
        match self {
            Executor::Brain => "brain",
            Executor::Client => "client",
        }
    }
}

impl std::fmt::Display for Executor {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Private-mode box in frame pixels: `[x0, y0, x1, y1]` with `x1 > x0` and
/// `y1 > y0`. The server refuses a session whose box breaks that rule.
pub type PrivacyBox = [u32; 4];

/// A frame size in pixels: `[w, h]`.
pub type Size = [u32; 2];

/// A rectangle in frame pixels: `[x, y, w, h]`.
pub type Rect = [i32; 4];

/// The open surface an accessibility element sits in (`AxElement::layer`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AxLayer {
    /// An open menu.
    #[serde(rename = "menu")]
    Menu,
    /// An open popover.
    #[serde(rename = "popover")]
    Popover,
    /// An open sheet.
    #[serde(rename = "sheet")]
    Sheet,
    /// An open dialog or alert.
    #[serde(rename = "dialog")]
    Dialog,
}

impl AxLayer {
    /// Every layer, in the spec's `layer` order.
    pub const ALL: [AxLayer; 4] = [
        AxLayer::Menu,
        AxLayer::Popover,
        AxLayer::Sheet,
        AxLayer::Dialog,
    ];

    /// The wire string (`"menu"`, `"popover"`, `"sheet"`, `"dialog"`).
    pub fn as_str(self) -> &'static str {
        match self {
            AxLayer::Menu => "menu",
            AxLayer::Popover => "popover",
            AxLayer::Sheet => "sheet",
            AxLayer::Dialog => "dialog",
        }
    }
}

impl std::fmt::Display for AxLayer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// The empty `data` object of `ping` / `pong`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Empty {}

// -- client -> brain ---------------------------------------------------------

/// `session.create` — the first message of a session (and a provider switch).
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct SessionCreate {
    /// The client's name, e.g. `"OpenDive"`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    /// The client's version string.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// Defaults to `dry-run` on the brain.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<Mode>,
    /// `vendor:model`; the brain falls back to its own configured provider.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    /// `true` is required for `background` / `drive` on a server started with
    /// `--allow-live`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub consent: Option<bool>,
    /// Turns on the frame guard: streamed frames with lit content outside the
    /// box are dropped and the session refuses further runs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub privacy_box: Option<PrivacyBox>,
    /// Private mode: the bundle id of the app whose accessibility tree the
    /// brain may read (other apps are left alone).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub privacy_app: Option<String>,
    /// Who posts a live command's input: `brain` (the default: the brain's
    /// own machine) or `client` (`computer.execute` → `command.result`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executor: Option<Executor>,
    /// An earlier session id (`session.created.session`) to resume while the
    /// brain still holds it (parked sessions expire after a TTL).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume: Option<String>,
    /// The companies/recipients the user accepted in the client's consent
    /// gate, e.g. `["OpenAI"]`; an empty vec means the user accepted nothing
    /// outside this Mac; omitted means no set was sent (legacy behaviour).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub consent_recipients: Option<Vec<String>>,
    /// What this client can answer beyond the base protocol, e.g.
    /// `["ax.query", "ax.elements"]` (names from the spec's `x-capabilities`).
    /// Omitted means nothing was advertised: the brain asks `ax.query` with a
    /// short timeout; an empty vec advertises none, so it sends no query.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capabilities: Option<Vec<String>>,
}

/// `media.frame.meta` — size and epoch time of the binary frame that follows.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MediaFrameMeta {
    /// Frame width in pixels.
    pub width: u32,
    /// Frame height in pixels.
    pub height: u32,
    /// Epoch seconds; `0.0` lets the binary header's `ts` (or now) win.
    #[serde(default)]
    pub ts: f64,
}

/// `memory.set` — the user's memory for this session's planner prompt only
/// (`""` clears it; at most 2000 characters).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MemorySet {
    /// The fenced, untrusted hint text.
    pub text: String,
}

/// One routine step: press/type the named accessibility element, or return to
/// the planner. The wire form is exactly the Python `Step.payload()`:
/// `{"action":"plan"}`, `{"action":"press","role","label"}` or
/// `{"action":"type","role","label","word"}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "lowercase")]
pub enum RoutineStep {
    /// Hand the request back to the planner.
    Plan,
    /// Press the one element with this role and label.
    Press {
        /// Accessibility role, e.g. `"AXButton"`.
        role: String,
        /// Accessibility label.
        label: String,
    },
    /// Focus a search field, type the 1-based `word` of the request, press return.
    Type {
        /// Accessibility role (`"AXSearchField"` or a label containing "search").
        role: String,
        /// Accessibility label.
        label: String,
        /// 1-based index of the plain word in `RoutinePlan::request`.
        word: u32,
    },
}

/// A routine: the request it replays, its target app and its steps.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RoutinePlan {
    /// The original request text.
    pub request: String,
    /// The app the routine was recorded in.
    pub target: String,
    /// The steps, 1..=40.
    pub steps: Vec<RoutineStep>,
}

/// A named routine as the client owns it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NamedRoutine {
    /// The routine's display name (`run <name>` replays it).
    pub name: String,
    /// The plan.
    pub plan: RoutinePlan,
}

/// `routines.set` — the client's routine catalog for this connection only
/// (at most 32 entries).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RoutinesSet {
    /// The named routines.
    pub routines: Vec<NamedRoutine>,
}

/// `input.text.append` — start a run (one at a time).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InputTextAppend {
    /// The task text.
    pub text: String,
}

/// `confirm.reply` — the answer to a `confirm.request`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfirmReply {
    /// The `confirm.request`'s `id`.
    pub id: u32,
    /// `true` to let the command run.
    pub answer: bool,
}

/// `client.state` — the client's current mode.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientState {
    /// The mode the client is in.
    pub mode: Mode,
}

/// `command.result` — the client's answer to a `computer.execute`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommandResult {
    /// The `computer.execute`'s `id`.
    pub id: u32,
    /// Whether the client posted the plan's input steps.
    pub ran: bool,
    /// Why not (empty when `ran`).
    pub note: String,
}

/// `history.list` — ask for recent runs (`history` reply).
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct HistoryList {
    /// At most this many runs (the brain clamps it to 1..=100; default 20).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<u32>,
}

/// One accessibility element (`AXElement` in the spec).
///
/// Secure (password) fields and everything under them are never listed.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct AxElement {
    /// 1-based element number inside its table; at least 1.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub n: Option<u32>,
    /// Accessibility role, e.g. `"AXButton"`.
    pub role: String,
    /// The element's title.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// The element's accessibility label.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// Placeholder text of a field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    /// The element's identifier.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    /// The element's value (never a secure field's).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    /// `false` when the element is disabled.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    /// Accessibility help text (tooltip).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub help: Option<String>,
    /// For an element with no name: its nearest named ancestor (not a window).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ancestor: Option<String>,
    /// The title and text of the sheet, dialog or alert the element sits in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dialog: Option<String>,
    /// The open menu, popover, sheet or dialog the element sits in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub layer: Option<AxLayer>,
    /// Frame-pixel x of the element's top-left corner.
    pub x: i32,
    /// Frame-pixel y of the element's top-left corner.
    pub y: i32,
    /// Width in frame pixels.
    pub w: i32,
    /// Height in frame pixels.
    pub h: i32,
}

/// `ax.elements` — the client's accessibility element table for its target app.
///
/// `unchanged: true` names the table the brain already has (it still holds
/// for a newer frame) and may omit `elements`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct AxElements {
    /// The client's id for this table; element commands carry it back.
    pub table: String,
    /// The frame sequence this table was read for.
    pub frame_seq: u32,
    /// Frame size the element rects are in: `[w, h]`.
    pub frame: Size,
    /// At most 150 elements (omitted when `unchanged: true`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub elements: Option<Vec<AxElement>>,
    /// The client capped the list: more elements existed than it sent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub truncated: Option<bool>,
    /// `true` when the named table still holds for this frame.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unchanged: Option<bool>,
}

/// `ax.result` — the client's answer to an `ax.query`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct AxResult {
    /// Echo of the `ax.query`'s `query_id`.
    pub query_id: String,
    /// The app whose elements these are; `null` when unknown (an older
    /// client may omit the key).
    #[serde(default)]
    pub app: Option<String>,
    /// The accessibility elements (each with role and frame-pixel rect).
    pub elements: Vec<AxElement>,
    /// The target app's windows in frame pixels: `[x, y, w, h]`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub windows: Option<Vec<Rect>>,
    /// Frame size the rects are in: `[w, h]`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame: Option<Size>,
}

/// `ax.query` — ask the client for its current accessibility element table.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct AxQuery {
    /// The request id the client echoes in `ax.result`.
    pub query_id: String,
    /// The app to read; `null` (or absent) for the session's target or the
    /// frontmost app. Written as `null` when unset.
    #[serde(default)]
    pub app: Option<String>,
}

/// client -> brain events.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", content = "data")]
pub enum ClientEvent {
    /// `session.create`
    #[serde(rename = "session.create")]
    SessionCreate(SessionCreate),
    /// `session.list` — the brain answers `sessions`
    #[serde(rename = "session.list")]
    SessionList(Empty),
    /// `media.frame.meta`
    #[serde(rename = "media.frame.meta")]
    MediaFrameMeta(MediaFrameMeta),
    /// `memory.set`
    #[serde(rename = "memory.set")]
    MemorySet(MemorySet),
    /// `routines.set`
    #[serde(rename = "routines.set")]
    RoutinesSet(RoutinesSet),
    /// `input.text.append`
    #[serde(rename = "input.text.append")]
    InputTextAppend(InputTextAppend),
    /// `confirm.reply`
    #[serde(rename = "confirm.reply")]
    ConfirmReply(ConfirmReply),
    /// `client.state`
    #[serde(rename = "client.state")]
    ClientState(ClientState),
    /// `ping`
    #[serde(rename = "ping")]
    Ping(Empty),
    /// `command.result` — the client ran (or refused) a `computer.execute`
    #[serde(rename = "command.result")]
    CommandResult(CommandResult),
    /// `stop.request` — the user pressed the client's kill switch: stop now
    #[serde(rename = "stop.request")]
    StopRequest(Empty),
    /// `history.list` — the brain answers `history`
    #[serde(rename = "history.list")]
    HistoryList(HistoryList),
    /// `ax.elements` — the client's accessibility element table
    #[serde(rename = "ax.elements")]
    AxElements(AxElements),
    /// `ax.result` — the client's answer to an `ax.query`
    #[serde(rename = "ax.result")]
    AxResult(AxResult),
}

impl ClientEvent {
    /// Every client -> brain event type, in the spec's `client_to_brain` order.
    pub const KINDS: [&'static str; 14] = [
        "session.create",
        "session.list",
        "media.frame.meta",
        "memory.set",
        "routines.set",
        "input.text.append",
        "confirm.reply",
        "client.state",
        "ping",
        "command.result",
        "stop.request",
        "history.list",
        "ax.elements",
        "ax.result",
    ];

    /// The wire `type` of this event.
    pub fn kind(&self) -> &'static str {
        match self {
            ClientEvent::SessionCreate(_) => "session.create",
            ClientEvent::SessionList(_) => "session.list",
            ClientEvent::MediaFrameMeta(_) => "media.frame.meta",
            ClientEvent::MemorySet(_) => "memory.set",
            ClientEvent::RoutinesSet(_) => "routines.set",
            ClientEvent::InputTextAppend(_) => "input.text.append",
            ClientEvent::ConfirmReply(_) => "confirm.reply",
            ClientEvent::ClientState(_) => "client.state",
            ClientEvent::Ping(_) => "ping",
            ClientEvent::CommandResult(_) => "command.result",
            ClientEvent::StopRequest(_) => "stop.request",
            ClientEvent::HistoryList(_) => "history.list",
            ClientEvent::AxElements(_) => "ax.elements",
            ClientEvent::AxResult(_) => "ax.result",
        }
    }
}

// -- brain -> client ---------------------------------------------------------

/// `session.created` — the answer to `session.create`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionCreated {
    /// The server-assigned session id (12 hex characters).
    pub session: String,
    /// The protocol version (1).
    pub protocol: u32,
    /// The mode the session runs in.
    pub mode: Mode,
    /// `true` when an earlier session was resumed through `session.create.resume`
    /// (absent on a fresh session).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resumed: Option<bool>,
}

/// One session in a `sessions` reply: attached now, or parked for resume.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SessionInfo {
    /// The session id (`session.created.session`).
    pub id: String,
    /// The client's name, e.g. `"OpenDive"`.
    pub app: String,
    /// The session's mode.
    pub mode: Mode,
    /// The `vendor:model` the session was created with, when it named one.
    pub provider: Option<String>,
    /// `true` while a client connection is attached to the session.
    pub connected: bool,
    /// `true` while a run is in progress.
    pub running: bool,
    /// Wall-clock epoch seconds when the session was created.
    pub created: f64,
    /// Wall-clock epoch seconds of the session's last connection activity.
    pub last_seen: f64,
}

/// `sessions` — the reply to `session.list`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Sessions {
    /// Every session the brain knows: attached ones first, then parked ones.
    pub sessions: Vec<SessionInfo>,
}

/// One past run in a `history` reply.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HistoryRun {
    /// The run file stem, e.g. `run-20261218-120000`.
    pub id: String,
    /// Wall-clock epoch seconds of the run record (or the file's mtime).
    pub ts: f64,
    /// The task text (empty for runs recorded before the field existed).
    #[serde(default)]
    pub task: String,
    /// Turns taken.
    pub turns: u32,
    /// Commands dispatched (sum over turns).
    pub commands: u32,
    /// Lines rejected (sum over turns).
    pub rejected: u32,
    /// Why the run stopped; empty when it never finished.
    pub stop: String,
}

/// `history` — the reply to `history.list`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct History {
    /// The newest runs first.
    pub runs: Vec<HistoryRun>,
}

/// `run.started` — a run began.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RunStarted {
    /// The task text.
    pub task: String,
    /// The provider that plans the turns.
    pub provider: String,
    /// Whether the run may post real input.
    pub live: bool,
}

/// `turn` — a planner turn began.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Turn {
    /// 1-based turn number.
    pub turn: u32,
}

/// `frame` — a frame was attached to this turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Frame {
    /// The turn the frame belongs to.
    pub turn: u32,
    /// Frame width in pixels.
    pub width: u32,
    /// Frame height in pixels.
    pub height: u32,
    /// Where the frame came from.
    pub source: FrameSource,
}

/// `computer.commands` — one parsed, accepted command line.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComputerCommands {
    /// The turn that produced the line.
    pub turn: u32,
    /// The command's verb (`click`, `type`, `done`, ...).
    pub verb: String,
    /// The canonical command line.
    pub line: String,
    /// The event plan the core built for it (overlay, input, speech).
    pub events: Vec<String>,
}

/// `rejected` — a line the grammar refused.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rejected {
    /// The turn that produced the line.
    pub turn: u32,
    /// The offending raw line.
    pub line: String,
    /// The reason code, e.g. `needs_coords`, `unknown_verb`.
    pub code: String,
    /// The human message.
    pub message: String,
}

/// `confirm.request` — wait for a `confirm.reply` (`timeout_s` seconds, then no).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfirmRequest {
    /// The request id to echo in `confirm.reply`.
    pub id: u32,
    /// The turn that produced the line.
    pub turn: u32,
    /// The command line that needs a decision.
    pub line: String,
    /// The gate's reason code.
    pub code: String,
    /// The gate's human reason.
    pub reason: String,
    /// Seconds until the brain answers no on its own (the server's
    /// `CONFIRM_TIMEOUT_S`, 180). Absent on older servers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_s: Option<u32>,
}

/// `computer.execute` — a client-executor session's plan for the client to post.
///
/// Sent instead of the brain posting input itself: the command has already
/// passed the gate (and any confirmation). Answer with `command.result`
/// echoing `id`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComputerExecute {
    /// Echo this id in `command.result`.
    pub id: u32,
    /// The canonical command line.
    pub line: String,
    /// The event plan to post (`mouse.move`, `mouse.down`, `type`, ...).
    pub events: Vec<String>,
}

/// `outcome` — what happened to a command (live modes only).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Outcome {
    /// The turn that produced the line.
    pub turn: u32,
    /// The canonical command line.
    pub line: String,
    /// The gate's verdict: `allow`, `confirm` or `deny`.
    pub verdict: String,
    /// Whether the command actually posted input.
    pub ran: bool,
    /// A note, empty when the command ran cleanly.
    pub note: String,
}

/// `run.finished` — the run ended.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RunFinished {
    /// Why the loop stopped: `done`, `max_turns`, `empty_reply`, `stopped`, ...
    pub stop: String,
    /// Turns taken.
    pub turns: u32,
    /// Commands dispatched.
    pub commands: u32,
    /// Lines rejected.
    pub rejected: u32,
}

/// `error` — an envelope or request the brain refused.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ErrorEvent {
    /// The reason code: `bad_json`, `empty_task`, `busy`, `unknown_event`,
    /// `unknown_confirm`, `provider`, `invalid_memory`, `invalid_routines`,
    /// `invalid_privacy_box`, `invalid_frame_meta`, `privacy`,
    /// `privacy_blocked`, `pointer`, ...
    pub code: String,
    /// The human message.
    pub message: String,
}

/// brain -> client events.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", content = "data")]
pub enum BrainEvent {
    /// `session.created`
    #[serde(rename = "session.created")]
    SessionCreated(SessionCreated),
    /// `run.started`
    #[serde(rename = "run.started")]
    RunStarted(RunStarted),
    /// `turn`
    #[serde(rename = "turn")]
    Turn(Turn),
    /// `frame`
    #[serde(rename = "frame")]
    Frame(Frame),
    /// `computer.commands`
    #[serde(rename = "computer.commands")]
    ComputerCommands(ComputerCommands),
    /// `rejected`
    #[serde(rename = "rejected")]
    Rejected(Rejected),
    /// `confirm.request`
    #[serde(rename = "confirm.request")]
    ConfirmRequest(ConfirmRequest),
    /// `outcome`
    #[serde(rename = "outcome")]
    Outcome(Outcome),
    /// `run.finished`
    #[serde(rename = "run.finished")]
    RunFinished(RunFinished),
    /// `error`
    #[serde(rename = "error")]
    Error(ErrorEvent),
    /// `pong`
    #[serde(rename = "pong")]
    Pong(Empty),
    /// `computer.execute` — the client-executor lane: post this plan and answer
    /// `command.result`
    #[serde(rename = "computer.execute")]
    ComputerExecute(ComputerExecute),
    /// `sessions` — the reply to `session.list`
    #[serde(rename = "sessions")]
    Sessions(Sessions),
    /// `history` — the reply to `history.list`
    #[serde(rename = "history")]
    History(History),
    /// `ax.query` — ask the client for its accessibility element table
    #[serde(rename = "ax.query")]
    AxQuery(AxQuery),
}

impl BrainEvent {
    /// Every brain -> client event type, in the spec's `brain_to_client` order.
    pub const KINDS: [&'static str; 15] = [
        "session.created",
        "run.started",
        "turn",
        "frame",
        "computer.commands",
        "rejected",
        "confirm.request",
        "outcome",
        "run.finished",
        "error",
        "pong",
        "computer.execute",
        "sessions",
        "history",
        "ax.query",
    ];

    /// The wire `type` of this event.
    pub fn kind(&self) -> &'static str {
        match self {
            BrainEvent::SessionCreated(_) => "session.created",
            BrainEvent::RunStarted(_) => "run.started",
            BrainEvent::Turn(_) => "turn",
            BrainEvent::Frame(_) => "frame",
            BrainEvent::ComputerCommands(_) => "computer.commands",
            BrainEvent::Rejected(_) => "rejected",
            BrainEvent::ConfirmRequest(_) => "confirm.request",
            BrainEvent::Outcome(_) => "outcome",
            BrainEvent::RunFinished(_) => "run.finished",
            BrainEvent::Error(_) => "error",
            BrainEvent::Pong(_) => "pong",
            BrainEvent::ComputerExecute(_) => "computer.execute",
            BrainEvent::Sessions(_) => "sessions",
            BrainEvent::History(_) => "history",
            BrainEvent::AxQuery(_) => "ax.query",
        }
    }
}
