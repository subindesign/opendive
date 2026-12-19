//! The tray icon against a real session bus — the smoke container's
//! `dbus-launch` (`scripts/linux_smoke.sh`); skipped when there is no session
//! bus (the Mac).
//!
//! One sequential test: it owns `org.kde.StatusNotifierWatcher` and the item's
//! bus name, so the cases must not run concurrently with each other.

use std::net::{TcpListener, TcpStream};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use opendive_linux::client::{self, RunConfig};
use opendive_linux::exec::Refusing;
use opendive_linux::frame::{Frames, Shot};
use opendive_linux::overlay::{NoOverlay, Status};
use opendive_linux::tray::{
    ICON_SIZE, ITEM_INTERFACE, ITEM_PATH, MENU_INTERFACE, MENU_PATH, MENU_QUIT, MenuAction,
    MenuNode, Tray, TrayEvent, TrayOverlay, WATCHER_NAME, WATCHER_PATH,
};
use opendive_protocol::{
    BrainEnvelope, BrainEvent, ClientEnvelope, ClientEvent, Mode, RunFinished, RunStarted,
    SessionCreated,
};
use tungstenite::{Message, WebSocket};
use zbus::{OwnedObjectPath, OwnedVariant, Variant};

/// The stand-in tray host: records who registered.
struct MockWatcher {
    registered: Arc<Mutex<Vec<String>>>,
}

#[zbus::interface(name = "org.kde.StatusNotifierWatcher")]
impl MockWatcher {
    fn register_status_notifier_item(&self, service: String) {
        self.registered.lock().expect("lock").push(service);
    }

    fn register_status_notifier_host(&self, _service: String) {}

    #[zbus(property)]
    fn registered_status_notifier_items(&self) -> Vec<String> {
        self.registered.lock().expect("lock").clone()
    }

    #[zbus(property)]
    fn is_status_notifier_host_registered(&self) -> bool {
        true
    }

    #[zbus(property)]
    fn protocol_version(&self) -> i32 {
        0
    }
}

fn poll_events(tray: &Tray, wait: Duration) -> Vec<TrayEvent> {
    let until = Instant::now() + wait;
    let mut events = Vec::new();
    loop {
        events.extend(tray.poll());
        if !events.is_empty() || Instant::now() >= until {
            return events;
        }
        thread::sleep(Duration::from_millis(10));
    }
}

/// One frame source that never has a frame.
struct NoFrames;

impl Frames for NoFrames {
    fn poll(&mut self) -> Option<Shot> {
        None
    }
}

fn brain_json(event: &BrainEvent) -> String {
    BrainEnvelope::new(event.clone())
        .to_json()
        .expect("brain envelope json")
}

fn send_brain(socket: &mut WebSocket<TcpStream>, event: BrainEvent) {
    socket
        .send(Message::text(brain_json(&event)))
        .expect("send brain event");
}

fn read_text(socket: &mut WebSocket<TcpStream>) -> ClientEvent {
    match socket.read().expect("read") {
        Message::Text(text) => {
            let envelope = ClientEnvelope::from_json(text.as_str()).expect("client envelope");
            envelope.message
        }
        other => panic!("expected text, got {other:?}"),
    }
}

/// A scripted brain that starts a run, waits for the client's `stop.request`
/// (the tray's "Quit OpenDive") and finishes the run as `stopped`.
fn scripted_stop_brain() -> (String, mpsc::Receiver<bool>, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let (sender, receiver) = mpsc::channel();
    let handle = thread::spawn(move || {
        let (stream, _) = listener.accept().expect("accept");
        stream
            .set_read_timeout(Some(Duration::from_secs(15)))
            .expect("read timeout");
        let mut socket = tungstenite::accept(stream).expect("accept ws");
        match read_text(&mut socket) {
            ClientEvent::SessionCreate(_) => {}
            other => panic!("expected session.create, got {other:?}"),
        }
        send_brain(
            &mut socket,
            BrainEvent::SessionCreated(SessionCreated {
                session: "0123456789ab".into(),
                protocol: 1,
                mode: Mode::DryRun,
                resumed: None,
            }),
        );
        match read_text(&mut socket) {
            ClientEvent::InputTextAppend(task) => assert_eq!(task.text, "keep going"),
            other => panic!("expected the task, got {other:?}"),
        }
        send_brain(
            &mut socket,
            BrainEvent::RunStarted(RunStarted {
                task: "keep going".into(),
                provider: "fake:script".into(),
                live: false,
            }),
        );
        match read_text(&mut socket) {
            ClientEvent::StopRequest(_) => {}
            other => panic!("expected stop.request, got {other:?}"),
        }
        let stop_requested = true;
        send_brain(
            &mut socket,
            BrainEvent::RunFinished(RunFinished {
                stop: "stopped".into(),
                turns: 0,
                commands: 0,
                rejected: 0,
            }),
        );
        let _ = socket.close(None);
        sender.send(stop_requested).expect("send seen");
    });
    (format!("ws://127.0.0.1:{port}"), receiver, handle)
}

#[test]
fn the_tray_registers_delivers_clicks_and_quits_a_run() {
    if std::env::var("DBUS_SESSION_BUS_ADDRESS").is_err() {
        eprintln!("skipping the tray test: no session bus");
        return;
    }
    let registered = Arc::new(Mutex::new(Vec::new()));
    let watcher = MockWatcher {
        registered: Arc::clone(&registered),
    };
    let _watcher = zbus::block_on(async {
        zbus::connection::Builder::session()
            .name(WATCHER_NAME)
            .serve_at(WATCHER_PATH, watcher)
            .build()
            .await
            .expect("watcher connection")
    });

    // --- the item: bus name, registration, SNI properties
    let tray = Tray::connect("OpenDive").expect("tray connect");
    let name = format!("org.kde.StatusNotifierItem-{}-1", std::process::id());
    assert_eq!(tray.bus_name(), name);
    assert!(tray.registered(), "registered with the watcher");
    assert_eq!(*registered.lock().expect("lock"), vec![name.clone()]);

    let client = zbus::block_on(zbus::Connection::session()).expect("client connection");
    // No property cache: the reads below go to the item, not a stale copy.
    let item: zbus::Proxy = zbus::block_on(
        zbus::proxy::Builder::new(&client)
            .destination(name.as_str())
            .path(ITEM_PATH)
            .interface(ITEM_INTERFACE)
            .cache_properties(zbus::proxy::CacheProperties::No)
            .build(),
    )
    .expect("item proxy");
    let title: String = zbus::block_on(item.get_property("Title")).expect("Title");
    assert_eq!(title, "OpenDive");
    let status: String = zbus::block_on(item.get_property("Status")).expect("Status");
    assert_eq!(status, "Active");
    let menu: OwnedObjectPath = zbus::block_on(item.get_property("Menu")).expect("Menu");
    assert_eq!(menu.as_str(), MENU_PATH);
    let icon: OwnedVariant = zbus::block_on(item.get_property("IconPixmap")).expect("IconPixmap");
    assert_eq!(icon.value_signature().to_string(), "a(iiay)");
    let pixmaps = Vec::<(i32, i32, Vec<u8>)>::try_from(icon).expect("icon pixmaps");
    assert_eq!((pixmaps[0].0, pixmaps[0].1), (ICON_SIZE, ICON_SIZE));
    assert_eq!(pixmaps[0].2.len(), (ICON_SIZE * ICON_SIZE * 4) as usize);

    tray.set_state(Status::Working, "write an email", "click 40 60");
    let tooltip: OwnedVariant = zbus::block_on(item.get_property("ToolTip")).expect("ToolTip");
    assert_eq!(tooltip.value_signature().to_string(), "(sa(iiay)ss)");
    let (_, _, tip_title, tip_text) =
        <(String, Vec<(i32, i32, Vec<u8>)>, String, String)>::try_from(tooltip)
            .expect("tooltip tuple");
    assert_eq!(tip_title, "OpenDive");
    assert_eq!(tip_text, "working · write an email — click 40 60");

    // --- a click on the icon (Activate) reaches the client
    zbus::block_on(item.call_method("Activate", &(0i32, 0i32))).expect("Activate");
    assert_eq!(
        poll_events(&tray, Duration::from_secs(2)),
        vec![TrayEvent::Activate]
    );

    // --- the menu: the macOS menu bar item's layout, Quit clicks through
    let menu_proxy = zbus::block_on(zbus::Proxy::new(
        &client,
        name.as_str(),
        MENU_PATH,
        MENU_INTERFACE,
    ))
    .expect("menu proxy");
    let reply =
        zbus::block_on(menu_proxy.call_method("GetLayout", &(0i32, -1i32, Vec::<String>::new())))
            .expect("GetLayout");
    let (revision, layout): (u32, MenuNode) = reply.body().deserialize().expect("layout");
    assert!(revision >= 1, "the revision was bumped by set_state");
    assert_eq!(layout.id, 0);
    assert_eq!(layout.children.len(), 3);
    let label_reply =
        zbus::block_on(menu_proxy.call_method("GetProperty", &(1i32, "label".to_string())))
            .expect("GetProperty");
    let label: OwnedVariant = label_reply.body().deserialize().expect("label value");
    assert_eq!(
        String::try_from(label).expect("label string"),
        "Show OpenDive"
    );
    let data = OwnedVariant::try_from(Variant::new("")).expect("event data");
    zbus::block_on(
        menu_proxy.call_method("Event", &(MENU_QUIT, "clicked".to_string(), data, 0u32)),
    )
    .expect("Event");
    assert_eq!(
        poll_events(&tray, Duration::from_secs(2)),
        vec![TrayEvent::MenuItem(MenuAction::Quit)]
    );

    // --- TrayOverlay: "Quit OpenDive" during a run sends stop.request
    let (url, seen, brain) = scripted_stop_brain();
    let clicker = {
        let name = name.clone();
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(300));
            let client = zbus::block_on(zbus::Connection::session()).expect("clicker connection");
            let menu = zbus::block_on(zbus::Proxy::new(
                &client,
                name.as_str(),
                MENU_PATH,
                MENU_INTERFACE,
            ))
            .expect("clicker menu proxy");
            let data = OwnedVariant::try_from(Variant::new("")).expect("event data");
            zbus::block_on(
                menu.call_method("Event", &(MENU_QUIT, "clicked".to_string(), data, 0u32)),
            )
            .expect("Event");
        })
    };
    let config = RunConfig {
        url,
        token: None,

        ca_cert: None,

        resume: None,
        mode: Mode::DryRun,
        provider: None,
        consent: false,
        consent_recipients: None,
        task: "keep going".into(),
        auto_confirm: false,
        timeout: Duration::from_secs(15),
        send_frames: false,
    };
    let mut overlay = TrayOverlay::new(Box::new(NoOverlay), tray);
    let mut frames = NoFrames;
    let mut executor = Refusing::new("no input in this test");
    let mut out: Vec<u8> = Vec::new();
    let summary = client::run(&config, &mut frames, &mut executor, &mut overlay, &mut out)
        .expect("the run should stop, not fail");
    clicker.join().expect("clicker");
    assert_eq!(summary.stop, "stopped");
    let text = String::from_utf8(out).expect("utf8 output");
    assert!(text.contains("⏹ tray quit — stop requested"), "{text}");
    assert!(text.contains("stop: stopped"), "{text}");
    let stop_requested = seen
        .recv_timeout(Duration::from_secs(2))
        .expect("brain seen");
    assert!(stop_requested, "the brain saw stop.request");
    brain.join().expect("brain thread");
}
