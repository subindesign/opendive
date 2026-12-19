//! The protocol v1 client: one WebSocket session with the brain.
//!
//! `run` mirrors what the macOS app does in `BrainModel.swift` (and the Linux
//! client in `clients/linux/src/client.rs`): connect, send `session.create`,
//! stream changed frames (`media.frame.meta` + a `>BdI` binary frame), send
//! the task, answer `confirm.request`s and print the brain's events until
//! `run.finished`.

use std::io::Write;
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use opendive_client_core::consent::Accepted;
use opendive_client_core::wire;
use opendive_protocol::{
    BrainEnvelope, BrainEvent, ClientEnvelope, ClientEvent, CommandResult, ConfirmReply, Empty,
    FrameSource, InputTextAppend, MediaFrameMeta, MediaHeader, Mode, SESSION_PATH, SessionCreate,
};
use tungstenite::stream::MaybeTlsStream;
use tungstenite::{Connector, Message, WebSocket};

use crate::exec::Executor;
use crate::frame::{Frames, Shot};
use crate::overlay::{Overlay, Status};

/// How long one `read` may block before the loop polls the frame source.
pub const READ_POLL: Duration = Duration::from_millis(100);

/// How long the connect + TLS handshake may block before the socket is open.
pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);

/// The largest WebSocket message (and frame) accepted from the brain; a
/// hostile or broken server cannot make the client buffer unboundedly.
pub const MAX_MESSAGE_BYTES: usize = 4 * 1024 * 1024;

/// How long the task waits for the session's first frame before it is sent
/// anyway (the brain only prefers client frames once one has arrived).
pub const FIRST_FRAME_WAIT: Duration = Duration::from_secs(2);

/// A WebSocket over plain TCP (`ws://`) or TLS (`wss://`, platform TLS).
pub type Socket = WebSocket<MaybeTlsStream<TcpStream>>;

/// What can go wrong in a run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClientError {
    /// A bad `--url` (or a scheme this client does not speak yet).
    Url(String),
    /// The TCP connection failed.
    Connect(String),
    /// The WebSocket handshake or a frame failed.
    Socket(String),
    /// The brain sent something unreadable, or an `error` event.
    Protocol(String),
    /// The run did not finish within `--timeout`.
    Timeout(String),
    /// The run refused to stream frames without the user's consent.
    Consent(String),
}

impl std::fmt::Display for ClientError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ClientError::Url(message) => write!(f, "url: {message}"),
            ClientError::Connect(message) => write!(f, "connect: {message}"),
            ClientError::Socket(message) => write!(f, "socket: {message}"),
            ClientError::Protocol(message) => write!(f, "protocol: {message}"),
            ClientError::Timeout(message) => write!(f, "timeout: {message}"),
            ClientError::Consent(message) => write!(f, "consent: {message}"),
        }
    }
}

impl std::error::Error for ClientError {}

/// What one `run` is asked to do.
#[derive(Debug, Clone)]
pub struct RunConfig {
    /// `ws://host:port` or `wss://host:port`, or the full session URL.
    pub url: String,
    /// Optional `?token=` for a server started with `--token`.
    pub token: Option<String>,
    /// A PEM certificate to trust for `wss://` (a private CA), on top of the
    /// platform trust store.
    pub ca_cert: Option<String>,
    /// A parked session id to resume (`session.create {resume}`).
    pub resume: Option<String>,
    /// Session mode.
    pub mode: Mode,
    /// `vendor:model` for this session (None: the brain's own default).
    pub provider: Option<String>,
    /// `true` is required for `background` / `drive`.
    pub consent: bool,
    /// The consent gate's proof that the user accepted these recipients
    /// (only [`opendive_client_core::consent::Gate::check`] makes an
    /// [`Accepted`]), sent as `session.create.consent_recipients`. `None`:
    /// the user did not accept the disclosure, so streaming frames is
    /// refused before connecting.
    pub consent_recipients: Option<Accepted>,
    /// The task text sent with `input.text.append`.
    pub task: String,
    /// Answer confirmations with yes (`--auto-confirm`); the default answers
    /// no (or asks on the overlay strip).
    pub auto_confirm: bool,
    /// Overall deadline for the run.
    pub timeout: Duration,
    /// Stream screen frames from the client (the brain prefers them).
    pub send_frames: bool,
}

/// What a finished run did.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct RunSummary {
    /// The brain's session id.
    pub session: String,
    /// `true` when the run resumed a parked session (`session.created.resumed`).
    pub resumed: bool,
    /// The stop reason of `run.finished`.
    pub stop: String,
    /// Turns taken.
    pub turns: u32,
    /// Commands dispatched.
    pub commands: u32,
    /// Lines rejected.
    pub rejected: u32,
    /// Frames streamed to the brain.
    pub frames_sent: u32,
    /// `computer.execute` plans the client posted (client executor).
    pub executed: u32,
}

/// Where a `--url` points: scheme, TCP authority and WebSocket path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UrlParts {
    /// `true` for `wss://` (TLS), `false` for `ws://`.
    pub secure: bool,
    /// `host:port`.
    pub authority: String,
    /// The WebSocket path (the session path when the URL had none).
    pub path: String,
}

/// Split a `--url` into its scheme, TCP authority and the WebSocket path
/// (with the session path added when the URL is just `ws://host:port`).
pub fn ws_parts(url: &str) -> Result<UrlParts, ClientError> {
    let trimmed = url.trim();
    let (secure, rest) = if let Some(rest) = trimmed.strip_prefix("ws://") {
        (false, rest)
    } else if let Some(rest) = trimmed.strip_prefix("wss://") {
        (true, rest)
    } else {
        return Err(ClientError::Url(format!(
            "{url:?} must start with ws:// or wss://"
        )));
    };
    let (authority, path) = match rest.split_once('/') {
        Some((authority, path)) => (authority, format!("/{path}")),
        None => (rest, SESSION_PATH.to_string()),
    };
    if authority.is_empty() {
        return Err(ClientError::Url(format!("{url:?} has no host")));
    }
    let path = if path == "/" || path.is_empty() {
        SESSION_PATH.to_string()
    } else {
        path
    };
    Ok(UrlParts {
        secure,
        authority: authority.to_string(),
        path,
    })
}

/// The URL with the token as its `token=` query parameter (when given and
/// not already present).
pub fn with_token(path: &str, token: Option<&str>) -> String {
    match token {
        None => path.to_string(),
        Some(_) if path.contains("token=") => path.to_string(),
        Some(token) => {
            if path.contains('?') {
                format!("{path}&token={token}")
            } else {
                format!("{path}?token={token}")
            }
        }
    }
}

fn now_epoch() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}

/// The platform TLS connector for a `wss://` URL: the system trust store,
/// plus `ca_cert` (one PEM certificate) when the server is signed by a
/// private CA.
fn tls_connector(ca_cert: Option<&str>) -> Result<Connector, ClientError> {
    let mut builder = native_tls::TlsConnector::builder();
    if let Some(path) = ca_cert {
        let pem = std::fs::read(path)
            .map_err(|error| ClientError::Connect(format!("{path}: {error}")))?;
        let certificate = native_tls::Certificate::from_pem(&pem)
            .map_err(|error| ClientError::Connect(format!("{path}: {error}")))?;
        builder.add_root_certificate(certificate);
    }
    let connector = builder
        .build()
        .map_err(|error| ClientError::Connect(format!("tls: {error}")))?;
    Ok(Connector::NativeTls(connector))
}

/// Once the socket is open, reads time out every [`READ_POLL`] so the loop
/// can poll the frame source (and the kill switch).
fn set_read_timeout(socket: &mut Socket, timeout: Duration) -> Result<(), ClientError> {
    let result = match socket.get_mut() {
        MaybeTlsStream::Plain(stream) => stream.set_read_timeout(Some(timeout)),
        MaybeTlsStream::NativeTls(stream) => stream.get_mut().set_read_timeout(Some(timeout)),
        _ => Ok(()),
    };
    result.map_err(|error| ClientError::Socket(error.to_string()))
}

/// Open the TCP connection (5 s per address), the TLS handshake for `wss://`
/// and the WebSocket handshake; the read timeout is [`READ_POLL`] afterwards.
pub fn connect(
    url: &str,
    token: Option<&str>,
    ca_cert: Option<&str>,
) -> Result<Socket, ClientError> {
    let parts = ws_parts(url)?;
    let path = with_token(&parts.path, token);
    let addrs: Vec<SocketAddr> = parts
        .authority
        .to_socket_addrs()
        .map_err(|error| ClientError::Connect(format!("{}: {error}", parts.authority)))?
        .collect();
    let mut last_error = None;
    let mut stream = None;
    for addr in addrs {
        match TcpStream::connect_timeout(&addr, Duration::from_secs(5)) {
            Ok(connected) => {
                stream = Some(connected);
                break;
            }
            Err(error) => last_error = Some(format!("{addr}: {error}")),
        }
    }
    let stream = stream.ok_or_else(|| {
        ClientError::Connect(
            last_error.unwrap_or_else(|| format!("{}: no address", parts.authority)),
        )
    })?;
    // The handshake may block longer than a frame poll; once the socket is
    // open the timeout drops back to READ_POLL.
    stream
        .set_read_timeout(Some(HANDSHAKE_TIMEOUT))
        .map_err(|error| ClientError::Connect(error.to_string()))?;
    let scheme = if parts.secure { "wss" } else { "ws" };
    let request = format!("{scheme}://{}{path}", parts.authority);
    let connector = if parts.secure {
        Some(tls_connector(ca_cert)?)
    } else {
        Some(Connector::Plain)
    };
    let (mut socket, _response) = tungstenite::client_tls_with_config(
        request,
        stream,
        Some(
            tungstenite::protocol::WebSocketConfig::default()
                .max_message_size(Some(MAX_MESSAGE_BYTES))
                .max_frame_size(Some(MAX_MESSAGE_BYTES)),
        ),
        connector,
    )
    .map_err(|error| ClientError::Socket(error.to_string()))?;
    set_read_timeout(&mut socket, READ_POLL)?;
    Ok(socket)
}

fn send_event(socket: &mut Socket, event: &ClientEvent) -> Result<(), ClientError> {
    let json = ClientEnvelope::new(event.clone())
        .to_json()
        .map_err(|error| ClientError::Protocol(error.to_string()))?;
    socket
        .send(Message::text(json))
        .map_err(|error| ClientError::Socket(error.to_string()))
}

fn send_shot(socket: &mut Socket, shot: &Shot, seq: u32) -> Result<(), ClientError> {
    let meta = ClientEvent::MediaFrameMeta(MediaFrameMeta {
        width: shot.width,
        height: shot.height,
        ts: shot.ts,
    });
    send_event(socket, &meta)?;
    let payload = MediaHeader::frame(shot.ts, seq).encode(&shot.jpeg);
    socket
        .send(Message::binary(payload))
        .map_err(|error| ClientError::Socket(error.to_string()))
}

fn is_timeout(error: &tungstenite::Error) -> bool {
    matches!(
        error,
        tungstenite::Error::Io(io) if io.kind() == std::io::ErrorKind::WouldBlock
            || io.kind() == std::io::ErrorKind::TimedOut
    )
}

/// Run one session to `run.finished` and print what happened to `out`.
///
/// Live sessions created with `executor: "client"` get `computer.execute`
/// events: `executor` posts the plan and the client answers `command.result`.
/// `overlay` (the Windows overlay with `--overlay`; [`NoOverlay`] otherwise)
/// sees the run states and, when it can, takes the answer to a
/// `confirm.request` click by click.
///
/// [`NoOverlay`]: crate::overlay::NoOverlay
pub fn run(
    config: &RunConfig,
    frames: &mut dyn Frames,
    executor: &mut dyn Executor,
    overlay: &mut dyn Overlay,
    out: &mut dyn Write,
) -> Result<RunSummary, ClientError> {
    // No frame without the user's yes (the gate ran before this call).
    if config.send_frames && config.consent_recipients.is_none() {
        return Err(ClientError::Consent(
            "no screen sent: OpenDive needs your yes before the first frame; run in a \
             terminal, or add --yes to accept the recipients it names (confirmations \
             still need --auto-confirm)"
                .into(),
        ));
    }
    let mut socket = connect(
        &config.url,
        config.token.as_deref(),
        config.ca_cert.as_deref(),
    )?;
    let live = matches!(config.mode, Mode::Background | Mode::Drive);
    // Only a consented live session may post input on this machine.
    let can_execute = live && config.consent;
    let create = SessionCreate {
        app: Some("OpenDive Windows".to_string()),
        version: Some(env!("CARGO_PKG_VERSION").to_string()),
        mode: Some(config.mode),
        provider: config.provider.clone(),
        consent: if live && config.consent {
            Some(true)
        } else {
            None
        },
        privacy_box: None,
        privacy_app: None,
        executor: if live {
            Some(opendive_protocol::Executor::Client)
        } else {
            None
        },
        resume: config.resume.clone(),
        consent_recipients: config
            .consent_recipients
            .as_ref()
            .map(|accepted| accepted.recipients().to_vec()),
        capabilities: None,
    };
    let json = wire::session_create_json(
        &create,
        config.consent_recipients.as_ref().map(Accepted::recipients),
    )
    .map_err(|error| ClientError::Protocol(error.to_string()))?;
    socket
        .send(Message::text(json))
        .map_err(|error| ClientError::Socket(error.to_string()))?;

    let deadline = Instant::now() + config.timeout;
    let mut summary = RunSummary::default();
    let mut created_at: Option<Instant> = None;
    let mut task_sent = false;
    let mut first_frame_sent = false;
    let mut stop_sent = false;
    let mut frame_size: Option<(u32, u32)> = None;
    let mut seq: u32 = 0;

    loop {
        if Instant::now() >= deadline {
            return Err(ClientError::Timeout(format!(
                "no run.finished within {} s",
                config.timeout.as_secs()
            )));
        }
        match socket.read() {
            Ok(Message::Text(text)) => {
                let envelope = BrainEnvelope::from_json(text.as_str())
                    .map_err(|error| ClientError::Protocol(error.to_string()))?;
                match envelope.message {
                    BrainEvent::SessionCreated(created) => {
                        summary.session.clone_from(&created.session);
                        summary.resumed = created.resumed.unwrap_or(false);
                        let _ = writeln!(
                            out,
                            "session {} · {} (protocol {}){}",
                            created.session,
                            created.mode,
                            created.protocol,
                            if summary.resumed { " · resumed" } else { "" }
                        );
                        created_at = Some(Instant::now());
                        if !config.send_frames {
                            send_task(&mut socket, &config.task)?;
                            task_sent = true;
                        }
                    }
                    BrainEvent::RunStarted(started) => {
                        let _ = writeln!(
                            out,
                            "{} · provider {} · task {:?}",
                            if started.live { "live" } else { "dry-run" },
                            started.provider,
                            started.task
                        );
                        overlay.state(
                            Status::Working,
                            &started.task,
                            if started.live { "live" } else { "dry-run" },
                        );
                    }
                    BrainEvent::Turn(turn) => {
                        summary.turns = turn.turn;
                        let _ = writeln!(out, "turn {}", turn.turn);
                    }
                    BrainEvent::Frame(frame) => {
                        let source = match frame.source {
                            FrameSource::Client => "client",
                            FrameSource::Screen => "screen",
                        };
                        let _ = writeln!(
                            out,
                            "  [screenshot {}x{} · {source}]",
                            frame.width, frame.height
                        );
                        frame_size = Some((frame.width, frame.height));
                    }
                    BrainEvent::ComputerCommands(commands) => {
                        summary.commands += 1;
                        let _ = writeln!(out, "  {}", commands.line);
                        for event in &commands.events {
                            let _ = writeln!(out, "    → {event}");
                        }
                        overlay.command(&commands.line, frame_size);
                    }
                    BrainEvent::Rejected(rejected) => {
                        summary.rejected += 1;
                        let _ = writeln!(out, "  {}", rejected.line);
                        let _ = writeln!(out, "    ✗ {} — {}", rejected.code, rejected.message);
                        overlay.rejected(&rejected.code, &rejected.message);
                    }
                    BrainEvent::ConfirmRequest(request) => {
                        let _ =
                            writeln!(out, "    ? confirm ({}): {}", request.code, request.reason);
                        let answer = if config.auto_confirm {
                            true
                        } else if stop_sent {
                            false
                        } else if overlay.confirm(&request.line, &request.code, &request.reason) {
                            // The strip takes the answer: wait for the click (the
                            // Esc×2 kill switch still stops the run).
                            let clicked = loop {
                                if Instant::now() >= deadline {
                                    overlay.hide_confirm();
                                    return Err(ClientError::Timeout(format!(
                                        "no answer to the confirmation within {} s",
                                        config.timeout.as_secs()
                                    )));
                                }
                                if let Some(choice) = overlay.poll_answer() {
                                    break choice;
                                }
                                if can_execute && !stop_sent && executor.kill_triggered() {
                                    stop_sent = true;
                                    let _ = writeln!(out, "  ⏹ Esc twice — stop requested");
                                    send_event(
                                        &mut socket,
                                        &ClientEvent::StopRequest(Empty::default()),
                                    )?;
                                    break false;
                                }
                                overlay.tick();
                                if overlay.stop_requested() && !stop_sent {
                                    stop_sent = true;
                                    let _ = writeln!(out, "  ⏹ tray quit — stop requested");
                                    send_event(
                                        &mut socket,
                                        &ClientEvent::StopRequest(Empty::default()),
                                    )?;
                                    break false;
                                }
                                std::thread::sleep(Duration::from_millis(20));
                            };
                            overlay.hide_confirm();
                            clicked
                        } else {
                            false
                        };
                        send_event(
                            &mut socket,
                            &ClientEvent::ConfirmReply(ConfirmReply {
                                id: request.id,
                                answer,
                            }),
                        )?;
                    }
                    BrainEvent::ComputerExecute(execute) => {
                        let outcome = if can_execute {
                            let mut stop = || stop_sent;
                            executor.execute(&execute.events, deadline, &mut stop)
                        } else {
                            Err(
                                "not a live session: this client only posts input in background/drive with --consent"
                                    .to_string(),
                            )
                        };
                        match outcome {
                            Ok(steps) => {
                                summary.executed += 1;
                                let _ =
                                    writeln!(out, "    ⚡ {steps} input steps · {}", execute.line);
                                send_event(
                                    &mut socket,
                                    &ClientEvent::CommandResult(CommandResult {
                                        id: execute.id,
                                        ran: true,
                                        note: String::new(),
                                    }),
                                )?;
                            }
                            Err(note) => {
                                let _ = writeln!(out, "    ✗ {note}");
                                send_event(
                                    &mut socket,
                                    &ClientEvent::CommandResult(CommandResult {
                                        id: execute.id,
                                        ran: false,
                                        note: note.clone(),
                                    }),
                                )?;
                            }
                        }
                    }
                    BrainEvent::Outcome(outcome) => {
                        if outcome.ran {
                            let _ = writeln!(out, "    ✓ ran");
                        } else if !outcome.note.is_empty() {
                            let _ = writeln!(out, "    ✗ {}", outcome.note);
                        }
                        overlay.outcome(&outcome.line, outcome.ran, &outcome.note);
                    }
                    BrainEvent::RunFinished(finished) => {
                        summary.stop.clone_from(&finished.stop);
                        summary.turns = finished.turns;
                        summary.commands = finished.commands;
                        summary.rejected = finished.rejected;
                        let _ = writeln!(
                            out,
                            "stop: {} · turns {} · commands {} · rejected {} · frames {}",
                            finished.stop,
                            finished.turns,
                            finished.commands,
                            finished.rejected,
                            summary.frames_sent
                        );
                        overlay.finished(&finished.stop, finished.turns, finished.commands);
                        return Ok(summary);
                    }
                    BrainEvent::Error(error) => {
                        let _ = writeln!(out, "[error {}] {}", error.code, error.message);
                        return Err(ClientError::Protocol(format!(
                            "{}: {}",
                            error.code, error.message
                        )));
                    }
                    BrainEvent::Pong(_) => {}
                    BrainEvent::Sessions(_) => {}
                    BrainEvent::History(_) => {}
                    BrainEvent::AxQuery(_) => {}
                }
            }
            Ok(Message::Binary(_)) => {}
            Ok(Message::Close(_)) => {
                return Err(ClientError::Socket(
                    "the brain closed the connection".into(),
                ));
            }
            Ok(_) => {}
            Err(error) if is_timeout(&error) => {}
            Err(tungstenite::Error::ConnectionClosed) => {
                return Err(ClientError::Socket(
                    "the brain closed the connection".into(),
                ));
            }
            Err(error) => return Err(ClientError::Socket(error.to_string())),
        }

        if can_execute && !stop_sent && executor.kill_triggered() {
            stop_sent = true;
            let _ = writeln!(out, "  ⏹ Esc twice — stop requested");
            send_event(&mut socket, &ClientEvent::StopRequest(Empty::default()))?;
        }

        if config.send_frames {
            if let Some(shot) = frames.poll() {
                seq = seq.wrapping_add(1).max(1);
                send_shot(&mut socket, &shot, seq)?;
                summary.frames_sent += 1;
                first_frame_sent = true;
            }
            if !task_sent && created_at.is_some() {
                let waited = created_at
                    .map(|at| at.elapsed() >= FIRST_FRAME_WAIT)
                    .unwrap_or(false);
                if first_frame_sent || waited {
                    send_task(&mut socket, &config.task)?;
                    task_sent = true;
                }
            }
        }

        overlay.tick();
        if overlay.stop_requested() && !stop_sent {
            stop_sent = true;
            let _ = writeln!(out, "  ⏹ tray quit — stop requested");
            send_event(&mut socket, &ClientEvent::StopRequest(Empty::default()))?;
        }
    }
}

fn send_task(socket: &mut Socket, task: &str) -> Result<(), ClientError> {
    send_event(
        socket,
        &ClientEvent::InputTextAppend(InputTextAppend {
            text: task.to_string(),
        }),
    )
}

/// The frame time a capture would carry (exposed for tests).
pub fn epoch_now() -> f64 {
    now_epoch()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ws_urls_split_into_authority_and_session_path() {
        assert_eq!(
            ws_parts("ws://127.0.0.1:8765").expect("parts"),
            UrlParts {
                secure: false,
                authority: "127.0.0.1:8765".to_string(),
                path: SESSION_PATH.to_string(),
            }
        );
        assert_eq!(
            ws_parts("ws://127.0.0.1:8765/").expect("parts").path,
            SESSION_PATH
        );
        assert_eq!(
            ws_parts("ws://127.0.0.1:8765/v1/session")
                .expect("parts")
                .path,
            "/v1/session"
        );
        assert_eq!(
            ws_parts("ws://host.docker.internal:8765/v1/session?x=1")
                .expect("parts")
                .path,
            "/v1/session?x=1"
        );
    }

    #[test]
    fn wss_urls_are_secure_and_keep_the_same_parts() {
        let parts = ws_parts("wss://brain.example.ts.net:8765").expect("parts");
        assert!(parts.secure);
        assert_eq!(parts.authority, "brain.example.ts.net:8765");
        assert_eq!(parts.path, SESSION_PATH);
        assert!(!ws_parts("ws://localhost:8765").expect("parts").secure);
    }

    #[test]
    fn bad_urls_are_refused() {
        assert!(matches!(ws_parts("http://x"), Err(ClientError::Url(_))));
        assert!(matches!(ws_parts("ws://"), Err(ClientError::Url(_))));
        assert!(matches!(ws_parts("wss://"), Err(ClientError::Url(_))));
    }

    #[test]
    fn the_token_becomes_a_query_parameter() {
        assert_eq!(with_token("/v1/session", None), "/v1/session");
        assert_eq!(with_token("/v1/session", Some("t")), "/v1/session?token=t");
        assert_eq!(
            with_token("/v1/session?a=1", Some("t")),
            "/v1/session?a=1&token=t"
        );
        assert_eq!(
            with_token("/v1/session?token=z", Some("t")),
            "/v1/session?token=z"
        );
    }
}
