//! The client loop against a scripted in-process brain over a loopback
//! WebSocket — no network, no X server, no model.

use std::io::Cursor;
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use opendive_client_core::consent::{Accepted, Gate};
use opendive_linux::client::{self, ClientError, RunConfig, RunSummary};
use opendive_linux::exec::{Executor, Refusing};
use opendive_linux::frame::{Frames, Shot};
use opendive_linux::overlay::{NoOverlay, Overlay, Status};
use opendive_protocol::{
    BrainEnvelope, BrainEvent, ClientEnvelope, ClientEvent, CommandResult, ComputerCommands,
    ComputerExecute, ConfirmReply, ConfirmRequest, ErrorEvent, Executor as ExecutorKind,
    MediaFrameMeta, MediaHeader, Mode, Outcome, RunFinished, RunStarted, SessionCreated, Turn,
};
use tungstenite::{Message, WebSocket};

/// What the scripted brain saw from the client.
#[derive(Debug, Default)]
struct Seen {
    session_create: Option<ClientEvent>,
    session_create_raw: Option<String>,
    frame_meta: Option<MediaFrameMeta>,
    frame: Vec<u8>,
    task: Option<String>,
    confirm: Option<ConfirmReply>,
}

fn brain_json(event: &BrainEvent) -> String {
    BrainEnvelope::new(event.clone())
        .to_json()
        .expect("brain envelope json")
}

fn read_text_raw(socket: &mut WebSocket<TcpStream>) -> (String, ClientEvent) {
    match socket.read().expect("read") {
        Message::Text(text) => {
            let envelope = ClientEnvelope::from_json(text.as_str()).expect("client envelope");
            (text.to_string(), envelope.message)
        }
        other => panic!("expected text, got {other:?}"),
    }
}

fn read_text(socket: &mut WebSocket<TcpStream>) -> ClientEvent {
    read_text_raw(socket).1
}

/// The `consent_recipients` field in a raw `session.create` JSON text.
fn consent_recipients_in(raw: &str) -> Option<Vec<String>> {
    let value: serde_json::Value = serde_json::from_str(raw).expect("session.create json");
    value["data"]
        .get("consent_recipients")
        .map(|names| serde_json::from_value(names.clone()).expect("recipient list"))
}

fn send_brain(socket: &mut WebSocket<TcpStream>, event: BrainEvent) {
    socket
        .send(Message::text(brain_json(&event)))
        .expect("send brain event");
}

/// A scripted brain that answers `session.create`, waits for a frame + task,
/// asks one confirmation, then finishes the run.
fn scripted_brain() -> (String, mpsc::Receiver<Seen>, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let (sender, receiver) = mpsc::channel();
    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        let mut socket = tungstenite::accept(stream).expect("accept ws");
        let (raw_create, create_event) = read_text_raw(&mut socket);
        let mut seen = Seen {
            session_create: Some(create_event),
            session_create_raw: Some(raw_create),
            ..Seen::default()
        };
        send_brain(
            &mut socket,
            BrainEvent::SessionCreated(SessionCreated {
                session: "0123456789ab".into(),
                protocol: 1,
                mode: Mode::DryRun,
                resumed: None,
            }),
        );
        send_brain(
            &mut socket,
            BrainEvent::RunStarted(RunStarted {
                task: "scroll down".into(),
                provider: "fake:script".into(),
                live: false,
            }),
        );

        loop {
            match socket.read().expect("read") {
                Message::Text(text) => {
                    let envelope = ClientEnvelope::from_json(text.as_str()).expect("envelope");
                    match envelope.message {
                        ClientEvent::MediaFrameMeta(meta) => seen.frame_meta = Some(meta),
                        ClientEvent::InputTextAppend(task) => {
                            seen.task = Some(task.text);
                            break;
                        }
                        other => panic!("unexpected client event {other:?}"),
                    }
                }
                Message::Binary(bytes) => seen.frame = bytes.to_vec(),
                other => panic!("unexpected frame {other:?}"),
            }
        }

        send_brain(&mut socket, BrainEvent::Turn(Turn { turn: 1 }));
        send_brain(
            &mut socket,
            BrainEvent::ComputerCommands(ComputerCommands {
                turn: 1,
                verb: "click".into(),
                line: "click 40 60".into(),
                events: vec![
                    "mouse.move 40 60".into(),
                    "mouse.down left".into(),
                    "mouse.up left".into(),
                ],
            }),
        );
        send_brain(
            &mut socket,
            BrainEvent::ConfirmRequest(ConfirmRequest {
                id: 7,
                turn: 1,
                line: "click 40 60".into(),
                code: "risky".into(),
                reason: "test confirmation".into(),
                timeout_s: Some(180),
            }),
        );
        match read_text(&mut socket) {
            ClientEvent::ConfirmReply(reply) => seen.confirm = Some(reply),
            other => panic!("expected confirm.reply, got {other:?}"),
        }
        let answer = seen
            .confirm
            .as_ref()
            .map(|reply| reply.answer)
            .unwrap_or(false);
        send_brain(
            &mut socket,
            BrainEvent::Outcome(Outcome {
                turn: 1,
                line: "click 40 60".into(),
                verdict: "confirm".into(),
                ran: answer,
                note: String::new(),
            }),
        );
        send_brain(
            &mut socket,
            BrainEvent::RunFinished(RunFinished {
                stop: "done".into(),
                turns: 1,
                commands: 1,
                rejected: 0,
            }),
        );
        let _ = socket.close(None);
        sender.send(seen).expect("send seen");
    });
    (format!("ws://127.0.0.1:{port}"), receiver, handle)
}

/// One fixed shot, then silence.
struct OneShot(Option<Shot>);

impl Frames for OneShot {
    fn poll(&mut self) -> Option<Shot> {
        self.0.take()
    }
}

fn solid_shot() -> Shot {
    let frame = opendive_linux::frame::Frame::solid(64, 48, [30, 60, 90]);
    let jpeg = frame.jpeg(70).expect("jpeg");
    Shot {
        jpeg,
        width: frame.width,
        height: frame.height,
        ts: 1_700_000_000.0,
    }
}

/// A real accepted recipient set: produced by the same consent gate a run
/// uses, since `Accepted` cannot be constructed directly.
fn accepted(names: &[&str]) -> Accepted {
    let recipients: Vec<String> = names.iter().map(|name| name.to_string()).collect();
    let mut gate = Gate::new(None, false, Box::new(|_| Some("y\n".to_string())));
    gate.check(&recipients, &mut |_| {})
        .expect("gate accepts the recipients")
}

fn config(url: &str) -> RunConfig {
    RunConfig {
        url: url.to_string(),
        token: None,

        ca_cert: None,

        resume: None,
        mode: Mode::DryRun,
        provider: Some("fake:script".into()),
        consent: false,
        consent_recipients: Some(accepted(&["OpenAI"])),
        task: "scroll down".into(),
        auto_confirm: false,
        timeout: Duration::from_secs(10),
        send_frames: true,
    }
}

fn run(config: RunConfig, shot: Option<Shot>) -> (Result<RunSummary, ClientError>, String) {
    let mut frames = OneShot(shot);
    let mut executor = Refusing::new("not a live session");
    let mut out = Cursor::new(Vec::new());
    let result = client::run(
        &config,
        &mut frames,
        &mut executor,
        &mut NoOverlay,
        &mut out,
    );
    let text = String::from_utf8(out.into_inner()).expect("utf8");
    (result, text)
}

#[test]
fn a_dry_run_sends_a_session_a_frame_a_task_and_answers_the_confirm() {
    let (url, seen, handle) = scripted_brain();
    let (result, output) = run(config(&url), Some(solid_shot()));
    let summary = result.expect("run ok");
    handle.join().expect("brain thread");

    assert_eq!(summary.session, "0123456789ab");
    assert_eq!(summary.stop, "done");
    assert_eq!(summary.turns, 1);
    assert_eq!(summary.commands, 1);
    assert_eq!(summary.rejected, 0);
    assert_eq!(summary.frames_sent, 1);

    let seen = seen.recv().expect("seen");
    let Some(ClientEvent::SessionCreate(create)) = seen.session_create else {
        panic!("no session.create");
    };
    assert_eq!(create.app.as_deref(), Some("OpenDive Linux"));
    assert_eq!(create.mode, Some(Mode::DryRun));
    assert_eq!(create.provider.as_deref(), Some("fake:script"));
    assert_eq!(create.consent, None);
    assert_eq!(
        create.executor, None,
        "a dry-run session has the brain post input"
    );
    assert_eq!(
        consent_recipients_in(seen.session_create_raw.as_deref().expect("raw create")),
        Some(vec!["OpenAI".to_string()]),
        "the accepted recipient set rides in session.create"
    );

    let meta = seen.frame_meta.expect("frame meta");
    assert_eq!((meta.width, meta.height), (64, 48));
    let (header, payload) = MediaHeader::from_bytes(&seen.frame).expect("header");
    assert_eq!(header.kind, opendive_protocol::FRAME_KIND);
    assert_eq!(header.seq, 1);
    assert_eq!(header.ts, 1_700_000_000.0);
    assert_eq!(payload, solid_shot().jpeg.as_slice());
    assert_eq!(seen.task.as_deref(), Some("scroll down"));

    let confirm = seen.confirm.expect("confirm reply");
    assert_eq!(confirm.id, 7);
    assert!(
        !confirm.answer,
        "the default answers a confirmation with no"
    );

    assert!(output.contains("session 0123456789ab · dry-run"));
    assert!(output.contains("  click 40 60"));
    assert!(output.contains("    → mouse.move 40 60"));
    assert!(output.contains("    ? confirm (risky): test confirmation"));
    assert!(output.contains("stop: done · turns 1 · commands 1 · rejected 0"));
}

#[test]
fn yes_answers_the_confirmation_with_yes() {
    let (url, seen, handle) = scripted_brain();
    let mut cfg = config(&url);
    cfg.auto_confirm = true;
    let (result, output) = run(cfg, Some(solid_shot()));
    result.expect("run ok");
    handle.join().expect("brain thread");
    let seen = seen.recv().expect("seen");
    assert!(seen.confirm.expect("confirm").answer);
    assert!(output.contains("✓ ran"));
}

#[test]
fn without_frames_the_task_goes_out_at_once_and_no_frame_is_sent() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        let mut socket = tungstenite::accept(stream).expect("accept ws");
        assert!(matches!(
            read_text(&mut socket),
            ClientEvent::SessionCreate(_)
        ));
        send_brain(
            &mut socket,
            BrainEvent::SessionCreated(SessionCreated {
                session: "aaaabbbbcccc".into(),
                protocol: 1,
                mode: Mode::DryRun,
                resumed: None,
            }),
        );
        let task = match read_text(&mut socket) {
            ClientEvent::InputTextAppend(task) => task.text,
            other => panic!("expected input.text.append, got {other:?}"),
        };
        send_brain(
            &mut socket,
            BrainEvent::RunFinished(RunFinished {
                stop: "done".into(),
                turns: 0,
                commands: 0,
                rejected: 0,
            }),
        );
        task
    });

    let mut cfg = config(&format!("ws://127.0.0.1:{port}"));
    cfg.send_frames = false;
    let mut frames = OneShot(Some(solid_shot()));
    let mut executor = Refusing::new("not a live session");
    let mut out = Cursor::new(Vec::new());
    let summary =
        client::run(&cfg, &mut frames, &mut executor, &mut NoOverlay, &mut out).expect("run ok");
    assert_eq!(summary.frames_sent, 0);
    assert_eq!(handle.join().expect("brain thread"), "scroll down");
}

#[test]
fn a_brain_error_event_fails_the_run() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        let mut socket = tungstenite::accept(stream).expect("accept ws");
        let _ = read_text(&mut socket);
        send_brain(
            &mut socket,
            BrainEvent::Error(ErrorEvent {
                code: "live_refused".into(),
                message: "live needs --allow-live on the server and consent".into(),
            }),
        );
        let _ = socket.close(None);
    });

    let mut cfg = config(&format!("ws://127.0.0.1:{port}"));
    cfg.mode = Mode::Background;
    cfg.consent = true;
    cfg.send_frames = false;
    let mut frames = OneShot(None);
    let mut executor = Refusing::new("not a live session");
    let mut out = Cursor::new(Vec::new());
    let error = client::run(&cfg, &mut frames, &mut executor, &mut NoOverlay, &mut out)
        .expect_err("must fail");
    handle.join().expect("brain thread");
    assert!(
        matches!(error, ClientError::Protocol(ref message) if message.contains("live_refused"))
    );
    let text = String::from_utf8(out.into_inner()).expect("utf8");
    assert!(text.contains("[error live_refused]"));
}

#[test]
fn a_dead_port_is_a_connect_error() {
    // Bind then drop the listener: the port is (very likely) closed.
    let port = {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        listener.local_addr().expect("addr").port()
    };
    let mut cfg = config(&format!("ws://127.0.0.1:{port}"));
    cfg.send_frames = false;
    cfg.timeout = Duration::from_secs(2);
    let mut frames = OneShot(None);
    let mut executor = Refusing::new("not a live session");
    let mut out = Cursor::new(Vec::new());
    let error = client::run(&cfg, &mut frames, &mut executor, &mut NoOverlay, &mut out)
        .expect_err("must fail");
    assert!(matches!(error, ClientError::Connect(_)), "got {error:?}");
}

/// What the scripted live brain saw from a client-executor session.
#[derive(Debug, Default)]
struct ExecSeen {
    create: Option<ClientEvent>,
    create_raw: Option<String>,
    task: Option<String>,
    result: Option<CommandResult>,
    stop: Option<ClientEvent>,
}

/// A live brain: answers `session.create`, waits for the task, sends one
/// `computer.execute` (when given), waits for `stop.request` (when asked),
/// then finishes the run.
fn executor_brain(
    execute: Option<ComputerExecute>,
    expect_stop: bool,
) -> (String, mpsc::Receiver<ExecSeen>, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let (sender, receiver) = mpsc::channel();
    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        let mut socket = tungstenite::accept(stream).expect("accept ws");
        let (raw_create, create_event) = read_text_raw(&mut socket);
        let mut seen = ExecSeen {
            create: Some(create_event),
            create_raw: Some(raw_create),
            ..ExecSeen::default()
        };
        send_brain(
            &mut socket,
            BrainEvent::SessionCreated(SessionCreated {
                session: "bbbbccccdddd".into(),
                protocol: 1,
                mode: Mode::Background,
                resumed: None,
            }),
        );
        match read_text(&mut socket) {
            ClientEvent::InputTextAppend(task) => seen.task = Some(task.text),
            other => panic!("expected input.text.append, got {other:?}"),
        }
        if let Some(execute) = execute {
            send_brain(&mut socket, BrainEvent::Turn(Turn { turn: 1 }));
            send_brain(&mut socket, BrainEvent::ComputerExecute(execute));
            match read_text(&mut socket) {
                ClientEvent::CommandResult(result) => seen.result = Some(result),
                other => panic!("expected command.result, got {other:?}"),
            }
        }
        if expect_stop {
            match read_text(&mut socket) {
                event @ ClientEvent::StopRequest(_) => seen.stop = Some(event),
                other => panic!("expected stop.request, got {other:?}"),
            }
        }
        send_brain(
            &mut socket,
            BrainEvent::RunFinished(RunFinished {
                stop: if expect_stop {
                    "stopped".into()
                } else {
                    "done".into()
                },
                turns: 1,
                commands: 1,
                rejected: 0,
            }),
        );
        let _ = socket.close(None);
        sender.send(seen).expect("send seen");
    });
    (format!("ws://127.0.0.1:{port}"), receiver, handle)
}

/// An executor double: records each plan, optionally fails with a note,
/// optionally reports the kill switch fired (always, or after N calls).
struct Recording {
    plans: Vec<Vec<String>>,
    fail: Option<String>,
    kill: bool,
    kill_after: Option<usize>,
    kill_calls: usize,
}

impl Recording {
    fn new() -> Self {
        Self {
            plans: Vec::new(),
            fail: None,
            kill: false,
            kill_after: None,
            kill_calls: 0,
        }
    }
}

impl Executor for Recording {
    fn execute(
        &mut self,
        events: &[String],
        _deadline: std::time::Instant,
        _should_stop: &mut dyn FnMut() -> bool,
    ) -> Result<u32, String> {
        self.plans.push(events.to_vec());
        match &self.fail {
            Some(note) => Err(note.clone()),
            None => Ok(events.len() as u32),
        }
    }

    fn kill_triggered(&mut self) -> bool {
        self.kill_calls += 1;
        match self.kill_after {
            Some(after) => self.kill_calls > after,
            None => self.kill,
        }
    }
}

fn live_config(url: &str) -> RunConfig {
    let mut cfg = config(url);
    cfg.mode = Mode::Background;
    cfg.consent = true;
    cfg.send_frames = false;
    cfg
}

fn run_with(
    config: RunConfig,
    executor: &mut dyn Executor,
) -> (Result<RunSummary, ClientError>, String) {
    let mut frames = OneShot(None);
    let mut out = Cursor::new(Vec::new());
    let result = client::run(&config, &mut frames, executor, &mut NoOverlay, &mut out);
    (result, String::from_utf8(out.into_inner()).expect("utf8"))
}

#[test]
fn a_live_consented_session_executes_computer_execute_and_answers_command_result() {
    let plan = vec![
        "mouse.move 40 60".to_string(),
        "mouse.down left".to_string(),
        "mouse.up left".to_string(),
    ];
    let (url, seen, handle) = executor_brain(
        Some(ComputerExecute {
            id: 3,
            line: "click 40 60".into(),
            events: plan.clone(),
        }),
        false,
    );
    let mut executor = Recording::new();
    let (result, output) = run_with(live_config(&url), &mut executor);
    let summary = result.expect("run ok");
    handle.join().expect("brain thread");
    let seen = seen.recv().expect("seen");

    let Some(ClientEvent::SessionCreate(create)) = seen.create else {
        panic!("no session.create");
    };
    assert_eq!(create.mode, Some(Mode::Background));
    assert_eq!(create.consent, Some(true));
    assert_eq!(
        consent_recipients_in(seen.create_raw.as_deref().expect("raw create")),
        Some(vec!["OpenAI".to_string()]),
        "a live claim carries the accepted recipient set the server checks"
    );
    assert_eq!(
        create.executor,
        Some(ExecutorKind::Client),
        "a live session asks the brain to send computer.execute"
    );
    assert_eq!(seen.task.as_deref(), Some("scroll down"));

    let sent = seen.result.expect("command.result");
    assert_eq!(sent.id, 3);
    assert!(sent.ran);
    assert_eq!(sent.note, "");
    assert_eq!(
        executor.plans,
        vec![plan],
        "the exact plan reached the executor"
    );
    assert_eq!(summary.executed, 1);
    assert!(output.contains("⚡ 3 input steps · click 40 60"));
}

#[test]
fn a_refusing_executor_answers_command_result_ran_false_with_the_note() {
    let (url, seen, handle) = executor_brain(
        Some(ComputerExecute {
            id: 9,
            line: "click 40 60".into(),
            events: vec!["mouse.move 40 60".into()],
        }),
        false,
    );
    let mut executor = Refusing::new("the client has no X display: DISPLAY unset");
    let (result, output) = run_with(live_config(&url), &mut executor);
    let summary = result.expect("run ok");
    handle.join().expect("brain thread");
    let seen = seen.recv().expect("seen");

    let sent = seen.result.expect("command.result");
    assert_eq!(sent.id, 9);
    assert!(!sent.ran);
    assert_eq!(sent.note, "the client has no X display: DISPLAY unset");
    assert_eq!(summary.executed, 0);
    assert!(output.contains("✗ the client has no X display: DISPLAY unset"));
}

#[test]
fn a_live_session_without_consent_never_calls_the_executor() {
    let (url, seen, handle) = executor_brain(
        Some(ComputerExecute {
            id: 4,
            line: "click 40 60".into(),
            events: vec!["mouse.move 40 60".into()],
        }),
        false,
    );
    let mut cfg = live_config(&url);
    cfg.consent = false;
    let mut executor = Recording::new();
    let (result, output) = run_with(cfg, &mut executor);
    let summary = result.expect("run ok");
    handle.join().expect("brain thread");
    let seen = seen.recv().expect("seen");

    let Some(ClientEvent::SessionCreate(create)) = seen.create else {
        panic!("no session.create");
    };
    assert_eq!(create.consent, None);

    let sent = seen.result.expect("command.result");
    assert_eq!(sent.id, 4);
    assert!(!sent.ran);
    assert!(
        sent.note.contains("not a live session"),
        "note: {:?}",
        sent.note
    );
    assert!(
        executor.plans.is_empty(),
        "no plan may reach the executor without consent"
    );
    assert_eq!(summary.executed, 0);
    assert!(output.contains("✗ not a live session"));
}

#[test]
fn the_kill_switch_sends_stop_request() {
    let (url, seen, handle) = executor_brain(None, true);
    let mut executor = Recording::new();
    executor.kill = true;
    let (result, output) = run_with(live_config(&url), &mut executor);
    let summary = result.expect("run ok");
    handle.join().expect("brain thread");
    let seen = seen.recv().expect("seen");

    assert!(matches!(seen.stop, Some(ClientEvent::StopRequest(_))));
    assert_eq!(summary.stop, "stopped");
    assert!(output.contains("⏹ Esc twice — stop requested"));
}

/// An overlay double: records what the run loop showed, and answers a
/// confirmation with a fixed click (or never, for `None`).
struct RecordingOverlay {
    calls: Vec<String>,
    answer: Option<bool>,
    asked: bool,
}

impl RecordingOverlay {
    fn new(answer: Option<bool>) -> Self {
        Self {
            calls: Vec::new(),
            answer,
            asked: false,
        }
    }
}

impl Overlay for RecordingOverlay {
    fn state(&mut self, status: Status, caption: &str, detail: &str) {
        self.calls
            .push(format!("state {} {caption}|{detail}", status.as_str()));
    }

    fn command(&mut self, line: &str, _frame: Option<(u32, u32)>) {
        self.calls.push(format!("command {line}"));
    }

    fn rejected(&mut self, code: &str, _message: &str) {
        self.calls.push(format!("rejected {code}"));
    }

    fn confirm(&mut self, line: &str, code: &str, _reason: &str) -> bool {
        self.asked = true;
        self.calls.push(format!("confirm {code} {line}"));
        true
    }

    fn hide_confirm(&mut self) {
        self.calls.push("hide_confirm".to_string());
    }

    fn poll_answer(&mut self) -> Option<bool> {
        if self.asked { self.answer } else { None }
    }

    fn outcome(&mut self, line: &str, ran: bool, _note: &str) {
        self.calls.push(format!("outcome {line} ran={ran}"));
    }

    fn finished(&mut self, stop: &str, _turns: u32, _commands: u32) {
        self.calls.push(format!("finished {stop}"));
    }

    fn tick(&mut self) {}
}

#[test]
fn the_overlay_follows_the_run_and_its_click_answers_the_confirm() {
    let (url, seen, handle) = scripted_brain();
    let mut overlay = RecordingOverlay::new(Some(true));
    let mut frames = OneShot(Some(solid_shot()));
    let mut executor = Refusing::new("not a live session");
    let mut out = Cursor::new(Vec::new());
    let result = client::run(
        &config(&url),
        &mut frames,
        &mut executor,
        &mut overlay,
        &mut out,
    );
    let summary = result.expect("run ok");
    handle.join().expect("brain thread");
    assert_eq!(summary.stop, "done");

    let seen = seen.recv().expect("seen");
    let confirm = seen.confirm.expect("confirm reply");
    assert_eq!(confirm.id, 7);
    assert!(
        confirm.answer,
        "the click on the confirmation strip answers yes"
    );

    let calls = &overlay.calls;
    assert!(
        calls.contains(&"state working scroll down|dry-run".to_string()),
        "{calls:?}"
    );
    assert!(
        calls.contains(&"command click 40 60".to_string()),
        "{calls:?}"
    );
    assert!(
        calls.contains(&"confirm risky click 40 60".to_string()),
        "{calls:?}"
    );
    assert!(calls.contains(&"hide_confirm".to_string()), "{calls:?}");
    assert!(
        calls.contains(&"outcome click 40 60 ran=true".to_string()),
        "{calls:?}"
    );
    assert!(calls.contains(&"finished done".to_string()), "{calls:?}");
}

#[test]
fn a_clicked_no_on_the_overlay_answers_no() {
    let (url, seen, handle) = scripted_brain();
    let mut overlay = RecordingOverlay::new(Some(false));
    let mut frames = OneShot(Some(solid_shot()));
    let mut executor = Refusing::new("not a live session");
    let mut out = Cursor::new(Vec::new());
    let result = client::run(
        &config(&url),
        &mut frames,
        &mut executor,
        &mut overlay,
        &mut out,
    );
    result.expect("run ok");
    handle.join().expect("brain thread");
    let seen = seen.recv().expect("seen");
    assert!(!seen.confirm.expect("confirm reply").answer);
    assert!(overlay.calls.contains(&"hide_confirm".to_string()));
}

#[test]
fn yes_skips_the_confirmation_strip() {
    let (url, seen, handle) = scripted_brain();
    let mut cfg = config(&url);
    cfg.auto_confirm = true;
    let mut overlay = RecordingOverlay::new(Some(false));
    let mut frames = OneShot(Some(solid_shot()));
    let mut executor = Refusing::new("not a live session");
    let mut out = Cursor::new(Vec::new());
    let result = client::run(&cfg, &mut frames, &mut executor, &mut overlay, &mut out);
    result.expect("run ok");
    handle.join().expect("brain thread");
    let seen = seen.recv().expect("seen");
    assert!(seen.confirm.expect("confirm reply").answer);
    assert!(
        !overlay
            .calls
            .iter()
            .any(|call| call.starts_with("confirm ")),
        "--auto-confirm answers without the strip: {:?}",
        overlay.calls
    );
}

/// What a confirm-wait brain saw: the stop request and the confirm reply.
#[derive(Debug, Default)]
struct ConfirmSeen {
    stop: bool,
    confirm: Option<ConfirmReply>,
}

/// A live brain whose one command needs a confirmation; it reads both the
/// stop request and the confirm reply (in either order), then finishes as
/// stopped.
fn confirm_brain() -> (String, mpsc::Receiver<ConfirmSeen>, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let (sender, receiver) = mpsc::channel();
    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        let mut socket = tungstenite::accept(stream).expect("accept ws");
        let mut seen = ConfirmSeen::default();
        let _ = read_text(&mut socket);
        send_brain(
            &mut socket,
            BrainEvent::SessionCreated(SessionCreated {
                session: "ccccddddeeee".into(),
                protocol: 1,
                mode: Mode::Background,
                resumed: None,
            }),
        );
        match read_text(&mut socket) {
            ClientEvent::InputTextAppend(_) => {}
            other => panic!("expected input.text.append, got {other:?}"),
        }
        send_brain(
            &mut socket,
            BrainEvent::ConfirmRequest(ConfirmRequest {
                id: 11,
                turn: 1,
                line: "press cmd+q".into(),
                code: "confirm_quit".into(),
                reason: "press cmd+q closes or quits an app".into(),
                timeout_s: Some(180),
            }),
        );
        for _ in 0..2 {
            match read_text(&mut socket) {
                ClientEvent::StopRequest(_) => seen.stop = true,
                ClientEvent::ConfirmReply(reply) => seen.confirm = Some(reply),
                other => panic!("unexpected client event {other:?}"),
            }
        }
        send_brain(
            &mut socket,
            BrainEvent::RunFinished(RunFinished {
                stop: "stopped".into(),
                turns: 1,
                commands: 1,
                rejected: 0,
            }),
        );
        let _ = socket.close(None);
        sender.send(seen).expect("send seen");
    });
    (format!("ws://127.0.0.1:{port}"), receiver, handle)
}

#[test]
fn the_kill_switch_answers_a_waiting_confirm_with_no_and_asks_to_stop() {
    let (url, seen, handle) = confirm_brain();
    let mut overlay = RecordingOverlay::new(None);
    let mut executor = Recording::new();
    // The first poll is before the confirm arrives; Esc twice fires during the wait.
    executor.kill_after = Some(1);
    let mut frames = OneShot(None);
    let mut out = Cursor::new(Vec::new());
    let result = client::run(
        &live_config(&url),
        &mut frames,
        &mut executor,
        &mut overlay,
        &mut out,
    );
    let summary = result.expect("run ok");
    handle.join().expect("brain thread");
    let seen = seen.recv().expect("seen");

    assert!(seen.stop, "stop.request reaches the brain");
    let confirm = seen.confirm.expect("confirm reply");
    assert_eq!(confirm.id, 11);
    assert!(!confirm.answer, "a stopped run declines the confirmation");
    assert_eq!(summary.stop, "stopped");
    let text = String::from_utf8(out.into_inner()).expect("utf8");
    assert!(text.contains("⏹ Esc twice — stop requested"), "{text}");
    assert!(
        overlay
            .calls
            .contains(&"confirm confirm_quit press cmd+q".to_string()),
        "{:?}",
        overlay.calls
    );
    assert!(overlay.calls.contains(&"hide_confirm".to_string()));
}

/// A brain that answers `session.create` with a resumed session, then ends
/// the run straight after the task arrives.
fn resumed_brain() -> (String, mpsc::Receiver<ClientEvent>, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let (sender, receiver) = mpsc::channel();
    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        let mut socket = tungstenite::accept(stream).expect("accept ws");
        let create = read_text(&mut socket);
        sender.send(create).expect("send seen");
        send_brain(
            &mut socket,
            BrainEvent::SessionCreated(SessionCreated {
                session: "0123456789ab".into(),
                protocol: 1,
                mode: Mode::Guide,
                resumed: Some(true),
            }),
        );
        loop {
            match socket.read().expect("read") {
                Message::Text(text) => {
                    let envelope = ClientEnvelope::from_json(text.as_str()).expect("envelope");
                    if let ClientEvent::InputTextAppend(task) = envelope.message {
                        sender
                            .send(ClientEvent::InputTextAppend(task))
                            .expect("seen");
                        break;
                    }
                }
                other => panic!("unexpected frame {other:?}"),
            }
        }
        send_brain(
            &mut socket,
            BrainEvent::RunStarted(RunStarted {
                task: "scroll down".into(),
                provider: "fake:script".into(),
                live: false,
            }),
        );
        send_brain(
            &mut socket,
            BrainEvent::RunFinished(RunFinished {
                stop: "done".into(),
                turns: 1,
                commands: 0,
                rejected: 0,
            }),
        );
    });
    (format!("ws://127.0.0.1:{port}"), receiver, handle)
}

#[test]
fn a_resume_id_is_sent_and_a_resumed_reply_is_reported() {
    let (url, seen, handle) = resumed_brain();
    let mut cfg = config(&url);
    cfg.send_frames = false;
    cfg.mode = Mode::Guide;
    cfg.resume = Some("0123456789ab".into());
    let (result, text) = run(cfg, None);
    let summary = result.expect("run ok");
    handle.join().expect("brain thread");

    let create = seen.recv_timeout(Duration::from_secs(2)).expect("create");
    let ClientEvent::SessionCreate(create) = create else {
        panic!("expected session.create, got {create:?}");
    };
    assert_eq!(create.resume.as_deref(), Some("0123456789ab"));
    let ClientEvent::InputTextAppend(task) =
        seen.recv_timeout(Duration::from_secs(2)).expect("task")
    else {
        panic!("expected the task");
    };
    assert_eq!(task.text, "scroll down");
    assert_eq!(summary.session, "0123456789ab");
    assert!(
        summary.resumed,
        "session.created.resumed is carried on the summary"
    );
    assert!(
        text.contains("session 0123456789ab · guide (protocol 1) · resumed"),
        "{text}"
    );
    assert!(text.contains("stop: done"), "{text}");
}

/// A brain that records the raw `session.create` text and ends the run with
/// an error event.
fn raw_create_brain() -> (String, mpsc::Receiver<String>, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let (sender, receiver) = mpsc::channel();
    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        let mut socket = tungstenite::accept(stream).expect("accept ws");
        let raw = match socket.read().expect("read") {
            Message::Text(text) => text.to_string(),
            other => panic!("expected session.create, got {other:?}"),
        };
        sender.send(raw).expect("send raw create");
        send_brain(
            &mut socket,
            BrainEvent::Error(ErrorEvent {
                code: "test".into(),
                message: "stop after session.create".into(),
            }),
        );
        let _ = socket.close(None);
    });
    (format!("ws://127.0.0.1:{port}"), receiver, handle)
}

#[test]
fn frames_are_refused_without_an_accepted_consent_set_and_nothing_connects() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    listener.set_nonblocking(true).expect("nonblocking");
    let port = listener.local_addr().expect("addr").port();
    let mut cfg = config(&format!("ws://127.0.0.1:{port}"));
    cfg.send_frames = true;
    cfg.consent_recipients = None;
    let (result, text) = run(cfg, Some(solid_shot()));
    let error = result.expect_err("frames without consent must be refused");
    assert!(
        matches!(&error, ClientError::Consent(message)
            if message.contains("no screen sent") && message.contains("--yes")),
        "{error:?}"
    );
    assert!(text.is_empty(), "nothing was printed: {text:?}");
    assert!(
        matches!(listener.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock),
        "the client must not connect before consent"
    );
}

#[test]
fn session_create_carries_the_accepted_set_and_omits_it_without_consent() {
    let (url, raw, handle) = raw_create_brain();
    let mut cfg = config(&url);
    cfg.send_frames = true;
    cfg.consent_recipients = Some(accepted(&["Anthropic", "OpenAI"]));
    let (result, _) = run(cfg, Some(solid_shot()));
    assert!(result.is_err(), "the brain's error ends the run");
    handle.join().expect("brain thread");
    let raw = raw.recv_timeout(Duration::from_secs(2)).expect("create");
    let value: serde_json::Value = serde_json::from_str(&raw).expect("json");
    assert_eq!(
        value["data"]["consent_recipients"],
        serde_json::json!(["Anthropic", "OpenAI"])
    );
    assert!(
        value["data"].get("consent").is_none(),
        "a dry-run is not a live claim: {value}"
    );

    let (url, raw, handle) = raw_create_brain();
    let mut cfg = config(&url);
    cfg.send_frames = false;
    cfg.consent_recipients = None;
    let (result, _) = run(cfg, None);
    assert!(result.is_err(), "the brain's error ends the run");
    handle.join().expect("brain thread");
    let raw = raw.recv_timeout(Duration::from_secs(2)).expect("create");
    let value: serde_json::Value = serde_json::from_str(&raw).expect("json");
    assert!(
        value["data"].get("consent_recipients").is_none(),
        "no consent set keeps the old wire shape: {value}"
    );
}
