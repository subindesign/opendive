//! V2.5: client-side TLS — `wss://` with the platform trust store and
//! `--ca-cert` for a private CA.
//!
//! An in-process TLS brain on loopback (native-tls, the same platform TLS the
//! client uses) with a throwaway self-signed certificate made by `openssl`
//! (like `tests/test_tls.py`); no network. Skipped when `openssl` is missing.

use std::io::Cursor;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// The two tests run in parallel in one process: nanos alone can collide, and
/// a shared temp dir means one test deletes the other's certificate mid-run.
static TLS_DIR_SEQ: AtomicUsize = AtomicUsize::new(0);

use native_tls::{Identity, TlsAcceptor};
use opendive_linux::client::{self, ClientError, RunConfig};
use opendive_linux::exec::Refusing;
use opendive_linux::frame::{Frames, Shot};
use opendive_linux::overlay::NoOverlay;
use opendive_protocol::{
    BrainEnvelope, BrainEvent, ClientEnvelope, ClientEvent, Mode, RunFinished, RunStarted,
    SessionCreated,
};
use tungstenite::Message;

struct NoFrames;

impl Frames for NoFrames {
    fn poll(&mut self) -> Option<Shot> {
        None
    }
}

/// A throwaway self-signed certificate for `localhost` (SAN DNS:localhost)
/// as `cert.pem` + `identity.p12` in a fresh temp dir. None when openssl is
/// missing or fails.
fn self_signed() -> Option<PathBuf> {
    let dir = std::env::temp_dir().join(format!(
        "opendive-tls-{}-{}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos(),
        TLS_DIR_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).ok()?;
    let req = Command::new("openssl")
        .current_dir(&dir)
        .args([
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-keyout",
            "key.pem",
            "-out",
            "cert.pem",
            "-days",
            "1",
            "-subj",
            "/CN=localhost",
            "-addext",
            "subjectAltName=DNS:localhost",
            "-addext",
            "extendedKeyUsage=serverAuth",
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    let p12 = Command::new("openssl")
        .current_dir(&dir)
        .args([
            "pkcs12",
            "-export",
            "-out",
            "identity.p12",
            "-inkey",
            "key.pem",
            "-in",
            "cert.pem",
            "-passout",
            "pass:opendive",
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    match (req, p12) {
        (Ok(a), Ok(b)) if a.success() && b.success() => Some(dir),
        _ => {
            let _ = std::fs::remove_dir_all(&dir);
            None
        }
    }
}

fn send_brain<S: std::io::Read + std::io::Write>(
    socket: &mut tungstenite::WebSocket<S>,
    event: BrainEvent,
) {
    let json = BrainEnvelope::new(event).to_json().expect("brain json");
    socket.send(Message::text(json)).expect("send brain event");
}

/// An in-process `wss://` brain: TLS accept, one WebSocket, `session.create`
/// → (a 350 ms idle gap — longer than the client's 100 ms read poll, so TLS
/// reads must time out rather than look closed) `session.created` →
/// `run.started` → `run.finished`.
fn tls_brain(dir: &Path) -> (String, mpsc::Receiver<ClientEvent>, thread::JoinHandle<()>) {
    let p12 = std::fs::read(dir.join("identity.p12")).expect("identity.p12");
    let identity = Identity::from_pkcs12(&p12, "opendive").expect("pkcs12 identity");
    let acceptor = TlsAcceptor::new(identity).expect("tls acceptor");
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let (sender, receiver) = mpsc::channel();
    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        stream.set_read_timeout(Some(Duration::from_secs(10))).ok();
        let Ok(tls) = acceptor.accept(stream) else {
            return; // the client refused our certificate (expected in one test)
        };
        let mut socket = tungstenite::accept(tls).expect("ws accept");
        let create = match socket.read().expect("read") {
            Message::Text(text) => {
                ClientEnvelope::from_json(text.as_str())
                    .expect("client envelope")
                    .message
            }
            other => panic!("expected text, got {other:?}"),
        };
        sender.send(create).expect("seen");
        send_brain(
            &mut socket,
            BrainEvent::SessionCreated(SessionCreated {
                session: "0123456789ab".into(),
                protocol: 1,
                mode: Mode::DryRun,
                resumed: None,
            }),
        );
        thread::sleep(Duration::from_millis(350));
        // The client sent its task during the idle gap (it waits for
        // session.created) — read it so the close is graceful.
        match socket.read().expect("read task") {
            Message::Text(text) => {
                let envelope = ClientEnvelope::from_json(text.as_str()).expect("client envelope");
                assert!(matches!(envelope.message, ClientEvent::InputTextAppend(_)));
            }
            other => panic!("expected the task text, got {other:?}"),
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
    (format!("wss://localhost:{port}"), receiver, handle)
}

fn config(url: &str, ca_cert: Option<&Path>) -> RunConfig {
    RunConfig {
        url: url.to_string(),
        token: None,
        ca_cert: ca_cert.map(|path| path.display().to_string()),
        resume: None,
        mode: Mode::DryRun,
        provider: Some("fake:script".into()),
        consent: false,
        consent_recipients: None,
        task: "scroll down".into(),
        auto_confirm: false,
        timeout: Duration::from_secs(10),
        send_frames: false,
    }
}

fn run(config: &RunConfig) -> (Result<client::RunSummary, ClientError>, String) {
    let mut frames = NoFrames;
    let mut executor = Refusing::new("not a live session");
    let mut out = Cursor::new(Vec::new());
    let result = client::run(config, &mut frames, &mut executor, &mut NoOverlay, &mut out);
    (result, String::from_utf8(out.into_inner()).expect("utf8"))
}

#[test]
fn wss_with_the_ca_cert_runs_a_session_over_tls() {
    let Some(dir) = self_signed() else {
        eprintln!("skipping: openssl is not installed");
        return;
    };
    let (url, seen, handle) = tls_brain(&dir);
    let cert = dir.join("cert.pem");
    let (result, text) = run(&config(&url, Some(&cert)));
    let summary = result.expect("wss run ok");
    handle.join().expect("brain thread");

    assert_eq!(summary.stop, "done");
    assert_eq!(summary.session, "0123456789ab");
    let create = seen.recv_timeout(Duration::from_secs(2)).expect("create");
    let ClientEvent::SessionCreate(create) = create else {
        panic!("expected session.create, got {create:?}");
    };
    assert_eq!(create.app.as_deref(), Some("OpenDive Linux"));
    assert!(text.contains("session 0123456789ab · dry-run"), "{text}");
    assert!(text.contains("stop: done"), "{text}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn wss_without_the_ca_cert_is_refused() {
    let Some(dir) = self_signed() else {
        eprintln!("skipping: openssl is not installed");
        return;
    };
    let (url, _seen, handle) = tls_brain(&dir);
    let (result, _) = run(&config(&url, None));
    let error = result.expect_err("an untrusted certificate is refused");
    assert!(matches!(error, ClientError::Socket(_)), "{error:?}");
    handle.join().expect("brain thread");
    let _ = std::fs::remove_dir_all(&dir);
}
