//! The Windows client's consent refusal and `session.create` consent fields
//! (pure, runs on any OS).

use std::io::Cursor;
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use opendive_client_core::consent::{Accepted, Gate};
use opendive_protocol::{
    BrainEnvelope, BrainEvent, ClientEnvelope, ClientEvent, Mode, RunFinished, SessionCreated,
};
use opendive_windows::client::{self, ClientError, RunConfig, RunSummary};
use opendive_windows::exec::Refusing;
use opendive_windows::frame::{Frames, Shot};
use opendive_windows::overlay::NoOverlay;
use tungstenite::Message;

struct OneShot(Option<Shot>);

impl Frames for OneShot {
    fn poll(&mut self) -> Option<Shot> {
        self.0.take()
    }
}

fn solid_shot() -> Shot {
    let frame = opendive_windows::frame::Frame::solid(64, 48, [30, 60, 90]);
    let jpeg = frame.jpeg(70).expect("jpeg");
    Shot {
        jpeg,
        width: frame.width,
        height: frame.height,
        ts: 1_700_000_000.0,
    }
}

/// A real accepted recipient set from the consent gate (`Accepted` cannot be
/// constructed directly).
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
        provider: Some("openai:gpt-6-luna".into()),
        consent: false,
        consent_recipients: Some(accepted(&["OpenAI"])),
        task: "scroll down".into(),
        auto_confirm: false,
        timeout: Duration::from_secs(10),
        send_frames: false,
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
    (result, String::from_utf8(out.into_inner()).expect("utf8"))
}

fn send_brain(socket: &mut tungstenite::WebSocket<TcpStream>, event: BrainEvent) {
    let json = BrainEnvelope::new(event).to_json().expect("brain json");
    socket.send(Message::text(json)).expect("send brain event");
}

/// A brain that records the raw `session.create`, answers `session.created`,
/// reads the task and finishes the run.
fn create_brain() -> (String, mpsc::Receiver<String>, thread::JoinHandle<()>) {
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
            BrainEvent::SessionCreated(SessionCreated {
                session: "0123456789ab".into(),
                protocol: 1,
                mode: Mode::DryRun,
                resumed: None,
            }),
        );
        match socket.read().expect("read task") {
            Message::Text(text) => {
                let envelope = ClientEnvelope::from_json(text.as_str()).expect("envelope");
                assert!(matches!(envelope.message, ClientEvent::InputTextAppend(_)));
            }
            other => panic!("expected the task, got {other:?}"),
        }
        send_brain(
            &mut socket,
            BrainEvent::RunFinished(RunFinished {
                stop: "done".into(),
                turns: 0,
                commands: 0,
                rejected: 0,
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
fn session_create_sends_the_accepted_recipients_and_live_consent_together() {
    let (url, raw, handle) = create_brain();
    let (result, _) = run(config(&url), None);
    let summary = result.expect("run ok");
    assert_eq!(summary.stop, "done");
    handle.join().expect("brain thread");
    let raw = raw.recv_timeout(Duration::from_secs(2)).expect("create");
    let value: serde_json::Value = serde_json::from_str(&raw).expect("json");
    assert_eq!(
        value["data"]["consent_recipients"],
        serde_json::json!(["OpenAI"])
    );
    assert!(
        value["data"].get("consent").is_none(),
        "a dry-run makes no live claim: {value}"
    );

    let (url, raw, handle) = create_brain();
    let mut cfg = config(&url);
    cfg.mode = Mode::Background;
    cfg.consent = true;
    let (result, _) = run(cfg, None);
    let summary = result.expect("run ok");
    assert_eq!(summary.stop, "done");
    handle.join().expect("brain thread");
    let raw = raw.recv_timeout(Duration::from_secs(2)).expect("create");
    let value: serde_json::Value = serde_json::from_str(&raw).expect("json");
    assert_eq!(value["data"]["consent"], true);
    assert_eq!(
        value["data"]["consent_recipients"],
        serde_json::json!(["OpenAI"])
    );
}

#[test]
fn without_a_consent_set_the_field_is_omitted_from_session_create() {
    let (url, raw, handle) = create_brain();
    let mut cfg = config(&url);
    cfg.consent_recipients = None;
    cfg.send_frames = false;
    let (result, _) = run(cfg, None);
    assert_eq!(result.expect("run ok").stop, "done");
    handle.join().expect("brain thread");
    let raw = raw.recv_timeout(Duration::from_secs(2)).expect("create");
    let value: serde_json::Value = serde_json::from_str(&raw).expect("json");
    assert!(
        value["data"].get("consent_recipients").is_none(),
        "no consent set keeps the old wire shape: {value}"
    );
}
