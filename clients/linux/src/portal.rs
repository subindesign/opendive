//! xdg-desktop-portal ScreenCast: the Wayland capture handshake.
//!
//! [`Portal::start`] drives the session bus: `CreateSession` → `SelectSources`
//! → `Start` → `OpenPipeWireRemote`, returning the stream's node id and the
//! PipeWire remote fd that [`crate::wayland::WaylandFrames`] reads frames
//! from. The handshake needs a running portal backend and shows the
//! compositor's picker; the parts that do not need a bus (request paths,
//! Response codes, stream parsing, bounds) are pure and tested on any OS, and
//! `tests/portal.rs` runs the whole handshake against a mock portal on a real
//! session bus.

use std::collections::HashMap;
use std::time::Duration;

use zbus::{OwnedObjectPath, OwnedVariant, Variant};

/// The portal's bus name.
pub const DESTINATION: &str = "org.freedesktop.portal.Desktop";
/// The portal's object.
pub const OBJECT: &str = "/org/freedesktop/portal/desktop";
/// The ScreenCast interface.
pub const SCREENCAST: &str = "org.freedesktop.portal.ScreenCast";
/// The Request interface a portal call answers through.
pub const REQUEST: &str = "org.freedesktop.portal.Request";
/// The Session interface (`Close()` ends a started session).
pub const SESSION: &str = "org.freedesktop.portal.Session";

/// ScreenCast source type: a whole monitor.
pub const SOURCE_MONITOR: u32 = 1;
/// ScreenCast source type: one window.
pub const SOURCE_WINDOW: u32 = 2;
/// `cursor_mode`: the pointer is drawn into the frames (the model sees it).
pub const CURSOR_EMBEDDED: u32 = 2;

/// How long a portal method call itself may take.
pub const CALL_TIMEOUT: Duration = Duration::from_secs(10);
/// How long a Response may take: the user may be looking at the picker.
pub const RESPONSE_TIMEOUT: Duration = Duration::from_secs(120);

/// The Request object a portal call will answer on: the caller's unique bus
/// name without `:` and with `.` replaced by `_`, then the handle token.
pub fn request_path(unique_name: &str, token: &str) -> String {
    let sender = unique_name.trim_start_matches(':').replace('.', "_");
    format!("{OBJECT}/request/{sender}/{token}")
}

/// A Request.Response code: 0 succeeded, 1 the user cancelled, anything else
/// failed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reply {
    /// Response code 0.
    Ok,
    /// Response code 1: the user dismissed the dialog.
    Cancelled,
    /// Response code 2 (or another): the portal refused.
    Failed(u32),
}

/// Classify a Request.Response code.
pub fn reply(code: u32) -> Reply {
    match code {
        0 => Reply::Ok,
        1 => Reply::Cancelled,
        other => Reply::Failed(other),
    }
}

/// One PipeWire stream the portal started.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Stream {
    /// The PipeWire node id to connect the capture stream to.
    pub node: u32,
    /// Position in the compositor's logical space (monitor sources).
    pub position: Option<[i32; 2]>,
    /// Size in the compositor's logical space (may be missing or empty on
    /// some backends: the frame size supplies it then).
    pub size: Option<[i32; 2]>,
    /// `SOURCE_MONITOR` or `SOURCE_WINDOW`.
    pub source_type: Option<u32>,
}

impl Stream {
    /// `[x, y, w, h]` in logical points from the stream properties, falling
    /// back to the frame size when the portal's size is missing or empty.
    pub fn bounds(&self, frame: Option<[u32; 2]>) -> Option<[f64; 4]> {
        let [x, y] = self.position.unwrap_or([0, 0]);
        let [width, height] = match self.size {
            Some([width, height]) if width > 0 && height > 0 => {
                [f64::from(width), f64::from(height)]
            }
            _ => frame?.map(f64::from),
        };
        (width > 0.0 && height > 0.0).then_some([f64::from(x), f64::from(y), width, height])
    }
}

fn unwrap<'a>(mut value: &'a Variant<'_>) -> &'a Variant<'a> {
    while let Variant::Variant(inner) = value {
        value = inner;
    }
    value
}

fn pair(value: &Variant<'_>) -> Option<[i32; 2]> {
    match unwrap(value) {
        Variant::Structure(structure) => match structure.fields() {
            [Variant::I32(first), Variant::I32(second)] => Some([*first, *second]),
            _ => None,
        },
        _ => None,
    }
}

/// The `streams` result of `Start`: `a(ua{sv})` — node id and properties
/// (`position`, `size`, `source_type`, ...). Unknown or malformed entries are
/// skipped.
pub fn parse_streams(value: &OwnedVariant) -> Vec<Stream> {
    let Variant::Array(array) = unwrap(value) else {
        return Vec::new();
    };
    let mut streams = Vec::new();
    for item in array.inner() {
        let Variant::Structure(entry) = unwrap(item) else {
            continue;
        };
        let fields = entry.fields();
        let (Some(Variant::U32(node)), Some(properties)) =
            (fields.first().map(unwrap), fields.get(1).map(unwrap))
        else {
            continue;
        };
        let Variant::Dict(dict) = properties else {
            continue;
        };
        let mut stream = Stream {
            node: *node,
            ..Stream::default()
        };
        for (key, value) in dict.iter() {
            let Variant::Str(key) = unwrap(key) else {
                continue;
            };
            let value = unwrap(value);
            match key.as_str() {
                "position" => stream.position = pair(value),
                "size" => stream.size = pair(value),
                "source_type" => {
                    if let Variant::U32(kind) = value {
                        stream.source_type = Some(*kind);
                    }
                }
                _ => {}
            }
        }
        streams.push(stream);
    }
    streams
}

/// A session handle value: the spec says a string; some portals send an
/// object path.
fn parse_handle(value: &OwnedVariant) -> Option<OwnedObjectPath> {
    match unwrap(value) {
        Variant::Str(text) => OwnedObjectPath::try_from(text.to_string()).ok(),
        Variant::ObjectPath(path) => Some(OwnedObjectPath::from(path.clone())),
        _ => None,
    }
}

fn text(value: &str) -> OwnedVariant {
    OwnedVariant::try_from(Variant::from(value)).expect("a string is a variant")
}

fn session_handle(results: &HashMap<String, OwnedVariant>) -> Result<OwnedObjectPath, Failure> {
    results
        .get("session_handle")
        .and_then(parse_handle)
        .ok_or_else(|| Failure::Failed("the portal answered without a session handle".into()))
}

/// Why a portal step did not produce its result.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Failure {
    /// The user dismissed a dialog (Response code 1): no retry.
    Cancelled,
    /// The bus, the portal or the protocol refused.
    Failed(String),
}

impl std::fmt::Display for Failure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Failure::Cancelled => write!(formatter, "the user cancelled the portal dialog"),
            Failure::Failed(message) => write!(formatter, "{message}"),
        }
    }
}

fn failed<E: std::fmt::Display>(error: E) -> Failure {
    Failure::Failed(format!("portal: {error}"))
}

/// One portal session on the session bus.
pub struct Portal {
    conn: zbus::Connection,
    tokens: u32,
}

impl Portal {
    /// Connect to the session bus.
    pub fn connect() -> Result<Portal, String> {
        let conn = zbus::block_on(async {
            zbus::connection::Builder::session()
                .method_timeout(CALL_TIMEOUT)
                .build()
                .await
        })
        .map_err(|error| format!("the session bus: {error}"))?;
        Ok(Portal { conn, tokens: 0 })
    }

    fn token(&mut self) -> String {
        self.tokens += 1;
        format!("opendive_{}_{}", std::process::id(), self.tokens)
    }

    /// Call a portal method that answers through a Request object and wait
    /// for its Response (the user may be looking at a dialog).
    fn request<B>(
        &self,
        iface: &str,
        method: &str,
        token: &str,
        body: &B,
    ) -> Result<HashMap<String, OwnedVariant>, Failure>
    where
        B: serde::Serialize + zbus::DynamicType,
    {
        let unique = self
            .conn
            .unique_name()
            .map(ToString::to_string)
            .ok_or_else(|| Failure::Failed("no unique name on the session bus".into()))?;
        let path = request_path(&unique, token);
        // Subscribe before the call so a fast Response cannot be missed.
        let mut responses = zbus::block_on(async {
            let proxy: zbus::Proxy = zbus::proxy::Builder::new(&self.conn)
                .destination(DESTINATION)
                .path(path.as_str())
                .interface(REQUEST)
                .cache_properties(zbus::proxy::CacheProperties::No)
                .build()
                .await
                .map_err(failed)?;
            proxy.receive_signal("Response").await.map_err(failed)
        })?;
        zbus::block_on(
            self.conn
                .call_method(Some(DESTINATION), OBJECT, Some(iface), method, body),
        )
        .map_err(|error| Failure::Failed(format!("{method}: {error}")))?;
        // Wait for the Response on a helper thread so a portal that never
        // answers times out instead of hanging the client.
        let (sender, answers) = std::sync::mpsc::channel();
        std::thread::Builder::new()
            .name("opendive-portal-response".into())
            .spawn(move || {
                use ordered_stream::OrderedStreamExt;
                let message = zbus::block_on(async { responses.next().await });
                let _ = sender.send(message);
            })
            .map_err(|error| Failure::Failed(format!("portal response thread: {error}")))?;
        let message = match answers.recv_timeout(RESPONSE_TIMEOUT) {
            Ok(Some(message)) => message,
            Ok(None) => return Err(Failure::Failed("the portal went away".into())),
            Err(_) => {
                return Err(Failure::Failed(format!(
                    "the portal did not answer {method} within {} s",
                    RESPONSE_TIMEOUT.as_secs()
                )));
            }
        };
        let (code, results): (u32, HashMap<String, OwnedVariant>) = message
            .body()
            .deserialize()
            .map_err(|error| Failure::Failed(format!("{method} response: {error}")))?;
        match reply(code) {
            Reply::Ok => Ok(results),
            Reply::Cancelled => Err(Failure::Cancelled),
            Reply::Failed(code) => Err(Failure::Failed(format!(
                "the portal refused {method} (response {code})"
            ))),
        }
    }

    fn create_session(&mut self) -> Result<OwnedObjectPath, Failure> {
        let token = self.token();
        let session_token = self.token();
        let mut options: HashMap<String, OwnedVariant> = HashMap::new();
        options.insert("handle_token".to_string(), text(&token));
        options.insert("session_handle_token".to_string(), text(&session_token));
        let results = self.request(SCREENCAST, "CreateSession", &token, &(options,))?;
        session_handle(&results)
    }

    fn select_sources(
        &mut self,
        handle: &OwnedObjectPath,
        source_type: u32,
        cursor: Option<u32>,
    ) -> Result<(), Failure> {
        let token = self.token();
        let mut options: HashMap<String, OwnedVariant> = HashMap::new();
        options.insert("handle_token".to_string(), text(&token));
        options.insert("types".to_string(), OwnedVariant::from(source_type));
        options.insert("multiple".to_string(), OwnedVariant::from(false));
        if let Some(cursor) = cursor {
            options.insert("cursor_mode".to_string(), OwnedVariant::from(cursor));
        }
        self.request(
            SCREENCAST,
            "SelectSources",
            &token,
            &(handle.clone(), options),
        )?;
        Ok(())
    }

    fn start_streams(
        &mut self,
        handle: &OwnedObjectPath,
    ) -> Result<HashMap<String, OwnedVariant>, Failure> {
        let token = self.token();
        let mut options: HashMap<String, OwnedVariant> = HashMap::new();
        options.insert("handle_token".to_string(), text(&token));
        self.request(
            SCREENCAST,
            "Start",
            &token,
            &(handle.clone(), String::new(), options),
        )
    }

    fn open_pipewire_remote(&self, handle: &OwnedObjectPath) -> Result<zbus::OwnedFd, Failure> {
        let reply = zbus::block_on(self.conn.call_method(
            Some(DESTINATION),
            OBJECT,
            Some(SCREENCAST),
            "OpenPipeWireRemote",
            &(handle.clone(), HashMap::<String, OwnedVariant>::new()),
        ))
        .map_err(|error| Failure::Failed(format!("OpenPipeWireRemote: {error}")))?;
        reply
            .body()
            .deserialize::<zbus::OwnedFd>()
            .map_err(|error| Failure::Failed(format!("OpenPipeWireRemote: {error}")))
    }

    /// Start a ScreenCast session for `source_type` ([`SOURCE_MONITOR`] or
    /// [`SOURCE_WINDOW`]) and return its first stream and the PipeWire
    /// remote. Shows the compositor's picker.
    pub fn start(mut self, source_type: u32) -> Result<PortalSession, String> {
        self.start_session(source_type)
            .map_err(|failure| failure.to_string())
    }

    fn start_session(&mut self, source_type: u32) -> Result<PortalSession, Failure> {
        let handle = self.create_session()?;
        // Ask for the pointer drawn into the frames; some backends refuse
        // cursor_mode, so retry once without it (but never after a cancel).
        if let Err(first) = self.select_sources(&handle, source_type, Some(CURSOR_EMBEDDED)) {
            match first {
                Failure::Cancelled => return Err(Failure::Cancelled),
                first => self
                    .select_sources(&handle, source_type, None)
                    .map_err(|second| match second {
                        Failure::Cancelled => Failure::Cancelled,
                        second => {
                            Failure::Failed(format!("{first}; without cursor_mode: {second}"))
                        }
                    })?,
            }
        }
        let results = self.start_streams(&handle)?;
        let stream = results
            .get("streams")
            .map(parse_streams)
            .and_then(|streams| streams.into_iter().next())
            .ok_or_else(|| Failure::Failed("the portal started no stream".into()))?;
        let fd: std::os::fd::OwnedFd = self.open_pipewire_remote(&handle)?.into();
        Ok(PortalSession {
            conn: self.conn.clone(),
            handle,
            stream,
            fd: Some(fd),
        })
    }
}

/// A started ScreenCast session: its stream, the PipeWire remote fd, and the
/// session handle (closed on drop).
pub struct PortalSession {
    conn: zbus::Connection,
    handle: OwnedObjectPath,
    /// The stream the portal started.
    pub stream: Stream,
    fd: Option<std::os::fd::OwnedFd>,
}

impl PortalSession {
    /// Take the PipeWire remote fd (the capture stream connects to it with
    /// `connect_fd_rc`). The session stays open until this is dropped.
    pub fn take_fd(&mut self) -> Option<std::os::fd::OwnedFd> {
        self.fd.take()
    }

    /// The session's object path on the bus.
    pub fn path(&self) -> &OwnedObjectPath {
        &self.handle
    }
}

impl Drop for PortalSession {
    fn drop(&mut self) {
        let _ = zbus::block_on(self.conn.call_method(
            Some(DESTINATION),
            &self.handle,
            Some(SESSION),
            "Close",
            &(),
        ));
    }
}

/// Check the session bus for a ScreenCast portal (`doctor`).
pub fn probe() -> Result<String, String> {
    let portal = Portal::connect()?;
    let proxy: zbus::Proxy = zbus::block_on(async {
        zbus::proxy::Builder::new(&portal.conn)
            .destination(DESTINATION)
            .path(OBJECT)
            .interface(SCREENCAST)
            .cache_properties(zbus::proxy::CacheProperties::No)
            .build()
            .await
            .map_err(failed)
    })
    .map_err(|failure| failure.to_string())?;
    let version: u32 = zbus::block_on(proxy.get_property("version"))
        .map_err(|error| format!("no ScreenCast portal: {error}"))?;
    Ok(format!("ScreenCast v{version}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stream_value(entries: Vec<(u32, HashMap<String, OwnedVariant>)>) -> OwnedVariant {
        OwnedVariant::try_from(Variant::from(entries)).expect("streams value")
    }

    fn properties(pairs: Vec<(&str, OwnedVariant)>) -> HashMap<String, OwnedVariant> {
        pairs
            .into_iter()
            .map(|(key, value)| (key.to_string(), value))
            .collect()
    }

    #[test]
    fn request_paths_are_the_senders_unique_name_and_the_token() {
        assert_eq!(
            request_path(":1.42", "opendive_7_1"),
            "/org/freedesktop/portal/desktop/request/1_42/opendive_7_1"
        );
    }

    #[test]
    fn response_codes_say_ok_cancelled_or_failed() {
        assert_eq!(reply(0), Reply::Ok);
        assert_eq!(reply(1), Reply::Cancelled);
        assert_eq!(reply(2), Reply::Failed(2));
        assert_eq!(reply(9), Reply::Failed(9));
    }

    #[test]
    fn streams_parse_node_position_size_and_type() {
        let entries = vec![(
            40u32,
            properties(vec![
                (
                    "position",
                    OwnedVariant::try_from(Variant::from((-800i32, 10i32))).expect("pair"),
                ),
                (
                    "size",
                    OwnedVariant::try_from(Variant::from((2560i32, 1440i32))).expect("pair"),
                ),
                ("source_type", OwnedVariant::from(SOURCE_MONITOR)),
            ]),
        )];
        let streams = parse_streams(&stream_value(entries));
        assert_eq!(
            streams,
            vec![Stream {
                node: 40,
                position: Some([-800, 10]),
                size: Some([2560, 1440]),
                source_type: Some(SOURCE_MONITOR),
            }]
        );
        assert_eq!(
            streams[0].bounds(None),
            Some([-800.0, 10.0, 2560.0, 1440.0])
        );
    }

    #[test]
    fn a_stream_without_a_size_takes_the_first_frame_size() {
        let stream = Stream {
            node: 52,
            position: None,
            size: Some([0, 0]),
            source_type: Some(SOURCE_WINDOW),
        };
        assert_eq!(stream.bounds(None), None);
        assert_eq!(
            stream.bounds(Some([750, 444])),
            Some([0.0, 0.0, 750.0, 444.0])
        );
        let sized = Stream {
            size: Some([800, 600]),
            ..stream
        };
        assert_eq!(
            sized.bounds(Some([1600, 1200])),
            Some([0.0, 0.0, 800.0, 600.0])
        );
    }

    #[test]
    fn malformed_streams_are_skipped() {
        assert!(parse_streams(&OwnedVariant::from(7u32)).is_empty());
        let entries: Vec<(u32, HashMap<String, OwnedVariant>)> =
            vec![(1, properties(vec![("size", text("big"))]))];
        let streams = parse_streams(&stream_value(entries));
        assert_eq!(streams.len(), 1);
        assert_eq!(streams[0].node, 1);
        assert_eq!(streams[0].size, None);
    }

    #[test]
    fn handles_parse_from_strings_and_object_paths() {
        let string = OwnedVariant::try_from(Variant::from(
            "/org/freedesktop/portal/desktop/session/1_42/opendive_1",
        ))
        .expect("string handle");
        assert_eq!(
            parse_handle(&string).expect("string handle").as_str(),
            "/org/freedesktop/portal/desktop/session/1_42/opendive_1"
        );
        let path = OwnedVariant::from(
            zbus::ObjectPath::try_from("/org/freedesktop/portal/desktop/session/1_42/opendive_2")
                .expect("object path"),
        );
        assert_eq!(
            parse_handle(&path).expect("object path handle").as_str(),
            "/org/freedesktop/portal/desktop/session/1_42/opendive_2"
        );
        assert!(parse_handle(&OwnedVariant::from(5u32)).is_none());
    }
}
