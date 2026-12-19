#![cfg(target_os = "linux")]
//! Wayland capture's PipeWire path against a real headless `pipewire` daemon
//! and a synthetic producer stream — no compositor and no portal, the smoke
//! container's tools (`pipewire`, `pw-link`); skipped where `pipewire` is not
//! installed (the Mac).
//!
//! One sequential test: it starts its own daemon in a private
//! `XDG_RUNTIME_DIR`, so nothing shares the bus or the socket with another
//! pipewire instance.

use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use opendive_linux::frame::Frames;
use opendive_linux::wayland::{WaylandFrames, buffers_pod};
use pipewire as pw;
use pw::properties::properties;
use pw::spa;
use pw::spa::param::video::VideoFormat;
use pw::spa::pod::Pod;

/// The synthetic screen: 64x48, BGRx, alternating between two high-contrast
/// colours so the change gate sees every change.
const WIDTH: u32 = 64;
const HEIGHT: u32 = 48;

/// A headless pipewire daemon with a private runtime directory (removed on
/// drop).
struct Daemon {
    child: Child,
    dir: PathBuf,
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn start_daemon() -> Option<Daemon> {
    let dir = std::env::temp_dir().join(format!("opendive-wayland-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).ok()?;
    std::fs::set_permissions(&dir, std::os::unix::fs::PermissionsExt::from_mode(0o700)).ok()?;
    let child = Command::new("pipewire")
        .env("XDG_RUNTIME_DIR", &dir)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let daemon = Daemon { child, dir };
    let socket = daemon.dir.join("pipewire-0");
    let deadline = Instant::now() + Duration::from_secs(5);
    while !socket.exists() {
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    Some(daemon)
}

fn options_pod() -> Vec<u8> {
    let obj = spa::pod::object!(
        spa::utils::SpaTypes::ObjectParamFormat,
        spa::param::ParamType::EnumFormat,
        spa::pod::property!(
            spa::param::format::FormatProperties::MediaType,
            Id,
            spa::param::format::MediaType::Video
        ),
        spa::pod::property!(
            spa::param::format::FormatProperties::MediaSubtype,
            Id,
            spa::param::format::MediaSubtype::Raw
        ),
        spa::pod::property!(
            spa::param::format::FormatProperties::VideoFormat,
            Id,
            VideoFormat::BGRx
        ),
        spa::pod::property!(
            spa::param::format::FormatProperties::VideoSize,
            Rectangle,
            spa::utils::Rectangle {
                width: WIDTH,
                height: HEIGHT
            }
        ),
        spa::pod::property!(
            spa::param::format::FormatProperties::VideoFramerate,
            Fraction,
            spa::utils::Fraction { num: 30, denom: 1 }
        ),
    );
    spa::pod::serialize::PodSerializer::serialize(
        std::io::Cursor::new(Vec::new()),
        &spa::pod::Value::Object(obj),
    )
    .expect("format pod")
    .0
    .into_inner()
}

/// The synthetic producer: an output stream on the daemon that writes
/// alternating solid BGRx frames. Returns its node id and a stop handle.
fn spawn_producer(fd: std::os::fd::OwnedFd) -> Option<(u32, pw::channel::Sender<()>)> {
    let (node_tx, node_rx) = mpsc::channel::<u32>();
    let (stop_tx, stop_rx) = pw::channel::channel::<()>();
    let spawned = std::thread::Builder::new()
        .name("opendive-test-producer".into())
        .spawn(move || {
            pw::init();
            let mainloop = pw::main_loop::MainLoopRc::new(None).expect("mainloop");
            let context = pw::context::ContextRc::new(&mainloop, None).expect("context");
            let core = context.connect_fd_rc(fd, None).expect("connect");
            let stream = pw::stream::StreamBox::new(
                &core,
                "opendive-test-producer",
                properties! {
                    *pw::keys::MEDIA_TYPE => "Video",
                    *pw::keys::MEDIA_CATEGORY => "Source",
                    *pw::keys::MEDIA_ROLE => "Screen",
                    *pw::keys::NODE_NAME => "opendive-test-producer",
                },
            )
            .expect("producer stream");
            let frames = Arc::new(Mutex::new(0u64));
            let counter = Arc::clone(&frames);
            let tx = node_tx.clone();
            let _listener = stream
                .add_local_listener_with_user_data(())
                .state_changed(move |stream, _, _old, _new| {
                    let id = stream.node_id();
                    if id != u32::MAX {
                        let _ = tx.send(id);
                    }
                })
                .param_changed(|stream, _, id, _param| {
                    // Buffer allocation (one whole frame per buffer): the
                    // default 8 KiB is smaller than a 64x48 BGRx frame.
                    if id != spa::param::ParamType::Format.as_raw() {
                        return;
                    }
                    let stride = WIDTH * 4;
                    if let Some(values) = buffers_pod(stride * HEIGHT, stride)
                        && let Some(pod) = Pod::from_bytes(&values)
                    {
                        let mut params = [pod];
                        let _ = stream.update_params(&mut params);
                    }
                })
                .process(move |stream, _| {
                    let Some(mut buffer) = stream.dequeue_buffer() else {
                        return;
                    };
                    let datas = buffer.datas_mut();
                    let Some(data) = datas.first_mut() else {
                        return;
                    };
                    let Some(bytes) = data.data() else {
                        return;
                    };
                    let n = {
                        let mut guard = counter.lock().expect("counter");
                        *guard += 1;
                        *guard
                    };
                    // (b, g, r) of the two colours, 5 frames each (~110 ms).
                    let (b, g, r) = if (n / 5) % 2 == 0 {
                        (20u8, 40u8, 200u8)
                    } else {
                        (240u8, 220u8, 30u8)
                    };
                    let row = WIDTH as usize * 4;
                    for y in 0..HEIGHT as usize {
                        let start = y * row;
                        if start + row > bytes.len() {
                            break;
                        }
                        for pixel in bytes[start..start + row].as_chunks_mut::<4>().0 {
                            pixel.copy_from_slice(&[b, g, r, 0]);
                        }
                    }
                    let chunk = data.chunk_mut();
                    *chunk.offset_mut() = 0;
                    *chunk.stride_mut() = row as i32;
                    *chunk.size_mut() = (row * HEIGHT as usize) as u32;
                })
                .register()
                .expect("producer listener");
            let values = options_pod();
            let pod = Pod::from_bytes(&values).expect("pod");
            let mut params = [pod];
            stream
                .connect(
                    spa::utils::Direction::Output,
                    None,
                    pw::stream::StreamFlags::AUTOCONNECT | pw::stream::StreamFlags::MAP_BUFFERS,
                    &mut params,
                )
                .expect("producer connect");
            let quit = mainloop.clone();
            let _stop = stop_rx.attach(mainloop.loop_(), move |_| quit.quit());
            let _listener = _listener;
            mainloop.run();
        })
        .ok()?;
    let node = node_rx.recv_timeout(Duration::from_secs(5)).ok()?;
    drop(spawned);
    Some((node, stop_tx))
}

fn pw_link(dir: &std::path::Path, args: &[&str]) -> std::process::Output {
    Command::new("pw-link")
        .args(args)
        .env("XDG_RUNTIME_DIR", dir)
        .stdin(Stdio::null())
        .output()
        .expect("pw-link")
}

/// Wait until the capture stream's input port exists, then link the producer
/// to it (`pw-link`; a session manager would do this on a desktop).
fn link_producer_to_capture(dir: &std::path::Path) -> bool {
    let deadline = Instant::now() + Duration::from_secs(4);
    loop {
        let inputs = pw_link(dir, &["-I", "-i"]);
        let text = String::from_utf8_lossy(&inputs.stdout);
        if text.contains("opendive-capture:in_0") {
            break;
        }
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    for _ in 0..20 {
        let linked = pw_link(
            dir,
            &["opendive-test-producer:out_0", "opendive-capture:in_0"],
        );
        if linked.status.success() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

fn open_daemon_fd(dir: &std::path::Path) -> std::os::fd::OwnedFd {
    UnixStream::connect(dir.join("pipewire-0"))
        .expect("the daemon socket")
        .into()
}

#[test]
fn wayland_frames_arrive_over_pipewire_and_change() {
    let Some(daemon) = start_daemon() else {
        eprintln!("skipping the wayland test: no pipewire daemon");
        return;
    };
    // Both sides connect to the daemon's socket directly (the capture side
    // the way the portal's OpenPipeWireRemote hands an fd over), so nothing
    // reads XDG_RUNTIME_DIR from the test process.
    let Some((node, _stop_producer)) = spawn_producer(open_daemon_fd(&daemon.dir)) else {
        eprintln!("skipping the wayland test: the producer stream did not start");
        return;
    };
    let link_dir = daemon.dir.clone();
    let link = std::thread::spawn(move || link_producer_to_capture(&link_dir));
    let fd = open_daemon_fd(&daemon.dir);
    let mut frames = WaylandFrames::from_fd(fd, node, 20.0, 1280)
        .expect("the capture stream negotiates its first frame");
    assert!(
        link.join().expect("linker"),
        "pw-link connected the streams"
    );

    let poll_until = |frames: &mut WaylandFrames, deadline: Instant, differ_from: Option<&[u8]>| {
        while Instant::now() < deadline {
            if let Some(shot) = frames.poll()
                && differ_from.is_none_or(|previous| shot.jpeg != previous)
            {
                return Some(shot);
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        None
    };

    let first = poll_until(&mut frames, Instant::now() + Duration::from_secs(3), None)
        .expect("a frame from the producer");
    assert_eq!((first.width, first.height), (WIDTH, HEIGHT));
    assert_eq!(&first.jpeg[..2], &[0xFF, 0xD8], "a JPEG starts with SOI");
    assert_eq!(
        &first.jpeg[first.jpeg.len() - 2..],
        &[0xFF, 0xD9],
        "a JPEG ends with EOI"
    );
    assert!(first.ts > 0.0, "the shot carries a timestamp");

    // The producer flips colours every 5 frames: the change gate passes the
    // next flip and the stream yields a different JPEG.
    let second = poll_until(
        &mut frames,
        Instant::now() + Duration::from_secs(3),
        Some(&first.jpeg),
    )
    .expect("a changed frame after the colour flip");
    assert_ne!(first.jpeg, second.jpeg);

    // The stream stops with its thread when dropped; a stream on a node that
    // does not exist never delivers a frame.
    drop(frames);
    let bogus = WaylandFrames::from_fd(open_daemon_fd(&daemon.dir), 999_999, 20.0, 1280);
    let error = match bogus {
        Ok(_) => panic!("a missing node must not deliver frames"),
        Err(error) => error,
    };
    assert!(
        error.contains("no frame from the stream"),
        "unexpected error: {error}"
    );
}
