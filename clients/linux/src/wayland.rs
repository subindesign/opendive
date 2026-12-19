//! Wayland capture: the frames of an xdg-desktop-portal ScreenCast stream,
//! read from PipeWire (Linux only).
//!
//! [`crate::portal::Portal`] does the D-Bus handshake and hands over the
//! stream's node id and a PipeWire remote fd; [`WaylandFrames`] connects to
//! that fd with `connect_fd_rc`, negotiates shared-memory 32-bit RGB buffers
//! (no DMA-BUF modifiers, so the compositor falls back to CPU-readable
//! buffers) and keeps the newest frame for [`Frames::poll`].
//!
//! A real portal session needs a compositor that can screencast; the
//! integration test (`tests/wayland.rs`) drives the same code against a
//! pipewire daemon and a synthetic producer, no compositor or GPU needed.

use std::os::fd::OwnedFd;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use pipewire as pw;
use pw::properties::properties;
use pw::spa;
use pw::spa::param::video::VideoFormat;
use pw::spa::pod::Pod;

use crate::frame::{ChangeGate, Frame, Frames, Layout, Shot};
use crate::portal::{Portal, PortalSession, SOURCE_MONITOR};

/// How long the stream may take to deliver its first frame after connecting.
pub const FIRST_FRAME_TIMEOUT: Duration = Duration::from_secs(5);

/// The newest frame the PipeWire thread stored: sequence number + pixels.
type Latest = Arc<Mutex<Option<(u64, Frame)>>>;

/// What the stream negotiated: the pixel layout and the frame size.
struct Negotiated {
    layout: Option<Layout>,
    size: [u32; 2],
    /// Signalled once, on the first frame (or dropped on a setup error).
    ready: Option<std::sync::mpsc::Sender<Result<(), String>>>,
}

/// A frame source over a portal ScreenCast stream.
pub struct WaylandFrames {
    /// Keeps the portal session (and so the PipeWire stream) open.
    session: Option<PortalSession>,
    latest: Latest,
    seen: u64,
    gate: ChangeGate,
    max_edge: u32,
    quality: u8,
    interval: Duration,
    next_due: Instant,
    stop: pw::channel::Sender<()>,
}

/// The `SPA_PARAM_Buffers` allocation parameters for a 32-bit RGB capture
/// stream: eight buffers (a 2..32 range), one data block each, one whole
/// frame per buffer, 16-byte aligned. Without an explicit Buffers reply
/// PipeWire falls back to 8 KiB buffers, which overflows any real frame (even
/// a 64x48 BGRx frame is 12 288 bytes); the stream then drops every frame.
/// Shared with the synthetic producer in `tests/wayland.rs`.
pub fn buffers_pod(size: u32, stride: u32) -> Option<Vec<u8>> {
    let choice = spa::pod::Value::Choice(spa::pod::ChoiceValue::Int(spa::utils::Choice(
        spa::utils::ChoiceFlags::empty(),
        spa::utils::ChoiceEnum::Range {
            default: 8,
            min: 2,
            max: 32,
        },
    )));
    let obj = spa::pod::object!(
        spa::utils::SpaTypes::ObjectParamBuffers,
        spa::param::ParamType::Buffers,
        spa::pod::Property::new(spa::sys::SPA_PARAM_BUFFERS_buffers, choice),
        spa::pod::Property::new(spa::sys::SPA_PARAM_BUFFERS_blocks, spa::pod::Value::Int(1)),
        spa::pod::Property::new(
            spa::sys::SPA_PARAM_BUFFERS_size,
            spa::pod::Value::Int(size as i32)
        ),
        spa::pod::Property::new(
            spa::sys::SPA_PARAM_BUFFERS_stride,
            spa::pod::Value::Int(stride as i32)
        ),
        spa::pod::Property::new(spa::sys::SPA_PARAM_BUFFERS_align, spa::pod::Value::Int(16)),
    );
    let serialized = spa::pod::serialize::PodSerializer::serialize(
        std::io::Cursor::new(Vec::new()),
        &spa::pod::Value::Object(obj),
    )
    .ok()?;
    Some(serialized.0.into_inner())
}

fn layout(format: VideoFormat) -> Option<Layout> {
    // Little-endian 32-bit words: BGRx bytes are B, G, R, x.
    match format {
        VideoFormat::BGRx | VideoFormat::BGRA => Some(Layout::Bgrx),
        VideoFormat::RGBx | VideoFormat::RGBA => Some(Layout::Rgbx),
        _ => None,
    }
}

impl WaylandFrames {
    /// Open a ScreenCast session for the primary monitor through the portal
    /// and read its frames from PipeWire.
    pub fn open(fps: f32, max_edge: u32) -> Result<WaylandFrames, String> {
        let portal = Portal::connect()?;
        let session = portal.start(SOURCE_MONITOR)?;
        Self::from_session(session, fps, max_edge)
    }

    /// Frames over an already-started portal session (kept alive here until
    /// the frames are dropped).
    pub fn from_session(
        mut session: PortalSession,
        fps: f32,
        max_edge: u32,
    ) -> Result<WaylandFrames, String> {
        let fd = session
            .take_fd()
            .ok_or_else(|| "the portal gave no PipeWire remote".to_string())?;
        let node = session.stream.node;
        let mut frames = Self::from_fd(fd, node, fps, max_edge)?;
        frames.session = Some(session);
        Ok(frames)
    }

    /// Frames from a PipeWire remote fd and stream node id (no portal: the
    /// integration test connects to a pipewire daemon this way).
    pub fn from_fd(
        fd: OwnedFd,
        node: u32,
        fps: f32,
        max_edge: u32,
    ) -> Result<WaylandFrames, String> {
        let fps = f64::from(fps.max(0.5));
        let latest: Latest = Arc::new(Mutex::new(None));
        let (stop, stop_rx) = pw::channel::channel::<()>();
        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(), String>>();
        let shared = Arc::clone(&latest);
        std::thread::Builder::new()
            .name("opendive-pipewire".into())
            .spawn(move || run_pipewire(fd, node, shared, stop_rx, ready_tx))
            .map_err(|error| format!("pipewire thread: {error}"))?;
        // Constructed before the wait so a timeout also stops the loop.
        let frames = WaylandFrames {
            session: None,
            latest,
            seen: 0,
            gate: ChangeGate::new(),
            max_edge,
            quality: 70,
            interval: Duration::from_secs_f64(1.0 / fps),
            next_due: Instant::now(),
            stop,
        };
        match ready_rx.recv_timeout(FIRST_FRAME_TIMEOUT) {
            Ok(Ok(())) => Ok(frames),
            Ok(Err(error)) => Err(error),
            Err(_) => Err(format!(
                "pipewire: no frame from the stream within {} s",
                FIRST_FRAME_TIMEOUT.as_secs()
            )),
        }
    }
}

impl Frames for WaylandFrames {
    fn poll(&mut self) -> Option<Shot> {
        let now = Instant::now();
        if now < self.next_due {
            return None;
        }
        let (seq, frame) = {
            let guard = self.latest.lock().ok()?;
            let (seq, frame) = guard.as_ref()?;
            if *seq == self.seen {
                return None;
            }
            (*seq, frame.clone())
        };
        self.next_due = now + self.interval;
        self.seen = seq;
        if !self.gate.changed(&frame) {
            return None;
        }
        let scaled = frame.downscale(self.max_edge);
        let jpeg = scaled.jpeg(self.quality).ok()?;
        Some(Shot {
            jpeg,
            width: scaled.width,
            height: scaled.height,
            ts: crate::client::epoch_now(),
        })
    }
}

impl Drop for WaylandFrames {
    fn drop(&mut self) {
        let _ = self.stop.send(());
    }
}

/// The PipeWire thread: connect to the remote fd, attach a capture stream to
/// the portal's node and store every frame in `shared`.
fn run_pipewire(
    fd: OwnedFd,
    node: u32,
    shared: Latest,
    stop_rx: pw::channel::Receiver<()>,
    ready: std::sync::mpsc::Sender<Result<(), String>>,
) {
    static INIT: std::sync::Once = std::sync::Once::new();
    INIT.call_once(pw::init);
    let ready_err = ready.clone();
    let fail = move |message: String| {
        let _ = ready_err.send(Err(message));
    };
    let mainloop = match pw::main_loop::MainLoopRc::new(None) {
        Ok(mainloop) => mainloop,
        Err(error) => return fail(format!("pipewire: {error}")),
    };
    let context = match pw::context::ContextRc::new(&mainloop, None) {
        Ok(context) => context,
        Err(error) => return fail(format!("pipewire: {error}")),
    };
    let core = match context.connect_fd_rc(fd, None) {
        Ok(core) => core,
        Err(error) => return fail(format!("pipewire: connect: {error}")),
    };
    let stream = match pw::stream::StreamBox::new(
        &core,
        "opendive-capture",
        properties! {
            *pw::keys::MEDIA_TYPE => "Video",
            *pw::keys::MEDIA_CATEGORY => "Capture",
            *pw::keys::MEDIA_ROLE => "Screen",
            // The node name `pw-link` shows (`opendive-capture:in_0`).
            *pw::keys::NODE_NAME => "opendive-capture",
        },
    ) {
        Ok(stream) => stream,
        Err(error) => return fail(format!("pipewire: stream: {error}")),
    };
    let listener = stream
        .add_local_listener_with_user_data(Negotiated {
            layout: None,
            size: [0, 0],
            ready: Some(ready),
        })
        .param_changed(|stream, negotiated, id, param| {
            let Some(param) = param else { return };
            if id != spa::param::ParamType::Format.as_raw() {
                return;
            }
            let mut info = spa::param::video::VideoInfoRaw::default();
            if info.parse(param).is_ok() {
                negotiated.layout = layout(info.format());
                negotiated.size = [info.size().width, info.size().height];
                // Complete the negotiation with the buffer allocation
                // parameters (Stream docs: format param change -> update
                // params with buffer size / count). Without this PipeWire
                // allocates 8 KiB buffers and every real frame overflows.
                let [width, height] = negotiated.size;
                let stride = width * 4;
                if let Some(values) = buffers_pod(stride * height, stride)
                    && let Some(pod) = Pod::from_bytes(&values)
                {
                    let mut params = [pod];
                    let _ = stream.update_params(&mut params);
                }
            }
        })
        .process(move |stream, negotiated| {
            let Some(layout) = negotiated.layout else {
                return;
            };
            let Some(mut buffer) = stream.dequeue_buffer() else {
                return;
            };
            let datas = buffer.datas_mut();
            let Some(data) = datas.first_mut() else {
                return;
            };
            let (offset, size, stride) = {
                let chunk = data.chunk();
                (
                    chunk.offset() as usize,
                    chunk.size() as usize,
                    chunk.stride(),
                )
            };
            let Some(bytes) = data.data() else { return };
            let [width, height] = negotiated.size;
            let stride = if stride > 0 {
                stride as usize
            } else {
                width as usize * 4
            };
            let end = offset.saturating_add(size).min(bytes.len());
            if end <= offset {
                return;
            }
            let Some(frame) = Frame::from_words(width, height, stride, layout, &bytes[offset..end])
            else {
                return;
            };
            if let Ok(mut slot) = shared.lock() {
                let seq = slot.as_ref().map_or(1, |(seq, _)| seq + 1);
                *slot = Some((seq, frame));
            }
            if let Some(ready) = negotiated.ready.take() {
                let _ = ready.send(Ok(()));
            }
        })
        .register();
    let listener = match listener {
        Ok(listener) => listener,
        Err(error) => return fail(format!("pipewire: listener: {error}")),
    };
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
            Choice,
            Enum,
            Id,
            VideoFormat::BGRx,
            VideoFormat::BGRx,
            VideoFormat::BGRA,
            VideoFormat::RGBx,
            VideoFormat::RGBA
        ),
        spa::pod::property!(
            spa::param::format::FormatProperties::VideoSize,
            Choice,
            Range,
            Rectangle,
            spa::utils::Rectangle {
                width: 1920,
                height: 1080
            },
            spa::utils::Rectangle {
                width: 1,
                height: 1
            },
            spa::utils::Rectangle {
                width: 8192,
                height: 8192
            }
        ),
        spa::pod::property!(
            spa::param::format::FormatProperties::VideoFramerate,
            Choice,
            Range,
            Fraction,
            spa::utils::Fraction { num: 30, denom: 1 },
            spa::utils::Fraction { num: 0, denom: 1 },
            spa::utils::Fraction { num: 60, denom: 1 }
        ),
    );
    let values: Vec<u8> = match spa::pod::serialize::PodSerializer::serialize(
        std::io::Cursor::new(Vec::new()),
        &spa::pod::Value::Object(obj),
    ) {
        Ok(serialized) => serialized.0.into_inner(),
        Err(error) => return fail(format!("pipewire: format pod: {error}")),
    };
    let Some(pod) = Pod::from_bytes(&values) else {
        return fail("pipewire: format pod".into());
    };
    let mut params = [pod];
    if let Err(error) = stream.connect(
        spa::utils::Direction::Input,
        Some(node),
        pw::stream::StreamFlags::AUTOCONNECT | pw::stream::StreamFlags::MAP_BUFFERS,
        &mut params,
    ) {
        return fail(format!("pipewire: connect: {error}"));
    }
    let quit = mainloop.clone();
    let _stop = stop_rx.attach(mainloop.loop_(), move |_| quit.quit());
    let _listener = listener;
    mainloop.run();
}
