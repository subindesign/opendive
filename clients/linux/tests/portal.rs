//! The xdg-desktop-portal ScreenCast handshake against a mock portal on a
//! real session bus — the smoke container's `dbus-launch`
//! (`scripts/linux_smoke.sh`); skipped when there is no session bus (the
//! Mac).
//!
//! One sequential test: it owns `org.freedesktop.portal.Desktop`, so the
//! phases must not run concurrently with each other.

use std::collections::HashMap;
use std::os::fd::OwnedFd as StdOwnedFd;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use opendive_linux::portal::{
    CURSOR_EMBEDDED, DESTINATION, OBJECT, Portal, REQUEST, SOURCE_MONITOR, Stream, request_path,
};
use zbus::message::Header;
use zbus::{Connection, ObjectServer, OwnedObjectPath, OwnedVariant, Variant};

fn string(value: &str) -> OwnedVariant {
    OwnedVariant::try_from(Variant::from(value)).expect("a string is a variant")
}

fn option_text(options: &HashMap<String, OwnedVariant>, key: &str) -> String {
    options
        .get(key)
        .and_then(|value| value.try_clone().ok())
        .and_then(|value| String::try_from(value).ok())
        .unwrap_or_else(|| panic!("missing option {key}"))
}

fn session_path(sender: &str, token: &str) -> String {
    let sender = sender.trim_start_matches(':').replace('.', "_");
    format!("/org/freedesktop/portal/desktop/session/{sender}/{token}")
}

/// Deliver a Request.Response after the method reply, like the real portal.
fn respond(conn: &Connection, path: String, code: u32, results: HashMap<String, OwnedVariant>) {
    let conn = conn.clone();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(15));
        zbus::block_on(async {
            let _ = conn
                .emit_signal(
                    None::<&str>,
                    path.as_str(),
                    REQUEST,
                    "Response",
                    &(code, results),
                )
                .await;
        });
    });
}

#[derive(Default)]
struct Behaviour {
    /// Refuse `SelectSources` with cursor_mode once (response 2).
    reject_cursor_once: AtomicBool,
    /// The user dismisses the picker at `SelectSources` (response 1).
    cancel_select: AtomicBool,
}

struct MockSession {
    calls: Arc<Mutex<Vec<String>>>,
}

#[zbus::interface(name = "org.freedesktop.portal.Session")]
impl MockSession {
    fn close(&self) {
        self.calls.lock().expect("lock").push("Close".to_string());
    }
}

/// The portal the client talks to: CreateSession → SelectSources → Start →
/// OpenPipeWireRemote, each answering through a Response signal on the
/// Request path the client derives from its unique name and handle token.
struct MockPortal {
    calls: Arc<Mutex<Vec<String>>>,
    behaviour: Arc<Behaviour>,
    /// Keep the peer ends of the handed-out PipeWire fds open.
    fds: Mutex<Vec<StdOwnedFd>>,
    /// The streams the next `Start` answers with.
    streams: Vec<(u32, HashMap<String, OwnedVariant>)>,
}

impl MockPortal {
    fn new() -> (MockPortal, Arc<Mutex<Vec<String>>>, Arc<Behaviour>) {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let behaviour = Arc::new(Behaviour::default());
        let streams = vec![(
            40u32,
            HashMap::from([
                (
                    "position".to_string(),
                    OwnedVariant::try_from(Variant::from((-800i32, 10i32))).expect("position"),
                ),
                (
                    "size".to_string(),
                    OwnedVariant::try_from(Variant::from((2560i32, 1440i32))).expect("size"),
                ),
                (
                    "source_type".to_string(),
                    OwnedVariant::from(SOURCE_MONITOR),
                ),
            ]),
        )];
        (
            MockPortal {
                calls: Arc::clone(&calls),
                behaviour: Arc::clone(&behaviour),
                fds: Mutex::new(Vec::new()),
                streams,
            },
            calls,
            behaviour,
        )
    }
}

#[zbus::interface(name = "org.freedesktop.portal.ScreenCast")]
impl MockPortal {
    #[zbus(property, name = "version")]
    fn version(&self) -> u32 {
        4
    }

    async fn create_session(
        &self,
        options: HashMap<String, OwnedVariant>,
        #[zbus(header)] header: Header<'_>,
        #[zbus(connection)] conn: &Connection,
        #[zbus(object_server)] server: &ObjectServer,
    ) -> OwnedObjectPath {
        self.calls
            .lock()
            .expect("lock")
            .push("CreateSession".to_string());
        let token = option_text(&options, "handle_token");
        let session_token = option_text(&options, "session_handle_token");
        let sender = header.sender().expect("sender").to_string();
        let path = session_path(&sender, &session_token);
        let session = MockSession {
            calls: Arc::clone(&self.calls),
        };
        server
            .at(path.as_str(), session)
            .await
            .expect("serve the session");
        let request = request_path(&sender, &token);
        let results = HashMap::from([("session_handle".to_string(), string(&path))]);
        respond(conn, request.clone(), 0, results);
        OwnedObjectPath::try_from(request).expect("request path")
    }

    fn select_sources(
        &self,
        _session_handle: OwnedObjectPath,
        options: HashMap<String, OwnedVariant>,
        #[zbus(header)] header: Header<'_>,
        #[zbus(connection)] conn: &Connection,
    ) -> OwnedObjectPath {
        let cursor = options
            .get("cursor_mode")
            .and_then(|value| value.try_clone().ok())
            .and_then(|value| u32::try_from(value).ok());
        match cursor {
            Some(mode) => self
                .calls
                .lock()
                .expect("lock")
                .push(format!("SelectSources(cursor={mode})")),
            None => self
                .calls
                .lock()
                .expect("lock")
                .push("SelectSources".to_string()),
        }
        let token = option_text(&options, "handle_token");
        let request = request_path(&header.sender().expect("sender").to_string(), &token);
        let code = if self.behaviour.cancel_select.load(Ordering::SeqCst) {
            1
        } else if cursor.is_some()
            && self
                .behaviour
                .reject_cursor_once
                .swap(false, Ordering::SeqCst)
        {
            2
        } else {
            0
        };
        respond(conn, request.clone(), code, HashMap::new());
        OwnedObjectPath::try_from(request).expect("request path")
    }

    fn start(
        &self,
        _session_handle: OwnedObjectPath,
        _parent_window: String,
        options: HashMap<String, OwnedVariant>,
        #[zbus(header)] header: Header<'_>,
        #[zbus(connection)] conn: &Connection,
    ) -> OwnedObjectPath {
        self.calls.lock().expect("lock").push("Start".to_string());
        let token = option_text(&options, "handle_token");
        let request = request_path(&header.sender().expect("sender").to_string(), &token);
        let streams =
            OwnedVariant::try_from(Variant::from(self.streams.clone())).expect("streams value");
        let results = HashMap::from([("streams".to_string(), streams)]);
        respond(conn, request.clone(), 0, results);
        OwnedObjectPath::try_from(request).expect("request path")
    }

    #[zbus(name = "OpenPipeWireRemote")]
    fn open_pipewire_remote(
        &self,
        _session_handle: OwnedObjectPath,
        _options: HashMap<String, OwnedVariant>,
    ) -> zbus::OwnedFd {
        self.calls
            .lock()
            .expect("lock")
            .push("OpenPipeWireRemote".to_string());
        let (client, peer) = std::os::unix::net::UnixStream::pair().expect("socket pair");
        self.fds.lock().expect("lock").push(StdOwnedFd::from(peer));
        zbus::OwnedFd::from(StdOwnedFd::from(client))
    }
}

#[test]
fn the_portal_handshake_starts_a_screencast_session() {
    if std::env::var("DBUS_SESSION_BUS_ADDRESS").is_err() {
        eprintln!("skipping the portal test: no session bus");
        return;
    }
    let (mock, calls, behaviour) = MockPortal::new();
    let _portal = zbus::block_on(async {
        zbus::connection::Builder::session()
            .name(DESTINATION)
            .serve_at(OBJECT, mock)
            .build()
            .await
            .expect("portal connection")
    });

    // --- probe: the ScreenCast interface version
    assert_eq!(
        opendive_linux::portal::probe().expect("probe"),
        "ScreenCast v4"
    );

    // --- the happy path: session → sources (cursor embedded) → stream → fd
    let portal = Portal::connect().expect("portal connect");
    let mut session = portal.start(SOURCE_MONITOR).expect("start a session");
    assert_eq!(
        session.stream,
        Stream {
            node: 40,
            position: Some([-800, 10]),
            size: Some([2560, 1440]),
            source_type: Some(SOURCE_MONITOR),
        }
    );
    assert!(
        session
            .path()
            .as_str()
            .starts_with("/org/freedesktop/portal/desktop/session/"),
        "unexpected session path {}",
        session.path()
    );
    assert!(session.take_fd().is_some(), "the PipeWire remote fd");
    assert!(session.take_fd().is_none(), "the fd is handed over once");
    assert_eq!(
        *calls.lock().expect("lock"),
        vec![
            "CreateSession".to_string(),
            format!("SelectSources(cursor={CURSOR_EMBEDDED})"),
            "Start".to_string(),
            "OpenPipeWireRemote".to_string()
        ]
    );
    assert_eq!(
        session.stream.bounds(None),
        Some([-800.0, 10.0, 2560.0, 1440.0])
    );
    // Dropping the session closes it on the portal.
    drop(session);
    let deadline = Instant::now() + Duration::from_secs(2);
    while !calls
        .lock()
        .expect("lock")
        .iter()
        .any(|call| call == "Close")
    {
        assert!(Instant::now() < deadline, "the session was not closed");
        std::thread::sleep(Duration::from_millis(10));
    }

    // --- a portal that refuses cursor_mode falls back to SelectSources
    //     without it (once, not after a cancel)
    calls.lock().expect("lock").clear();
    behaviour.reject_cursor_once.store(true, Ordering::SeqCst);
    let portal = Portal::connect().expect("portal connect");
    let session = portal.start(SOURCE_MONITOR).expect("start with fallback");
    assert_eq!(session.stream.node, 40);
    assert_eq!(
        *calls.lock().expect("lock"),
        vec![
            "CreateSession".to_string(),
            format!("SelectSources(cursor={CURSOR_EMBEDDED})"),
            "SelectSources".to_string(),
            "Start".to_string(),
            "OpenPipeWireRemote".to_string()
        ]
    );
    drop(session);

    // --- the user cancels the picker: the error says so and nothing starts
    calls.lock().expect("lock").clear();
    behaviour.cancel_select.store(true, Ordering::SeqCst);
    let portal = Portal::connect().expect("portal connect");
    let error = match portal.start(SOURCE_MONITOR) {
        Ok(_) => panic!("a cancelled picker must not start a session"),
        Err(error) => error,
    };
    assert!(error.contains("cancelled"), "{error}");
    assert_eq!(
        *calls.lock().expect("lock"),
        vec![
            "CreateSession".to_string(),
            format!("SelectSources(cursor={CURSOR_EMBEDDED})")
        ]
    );
}
