//! Protocol v1 of the OpenDive client <-> brain wire, typed with serde.
//!
//! One WebSocket per session. Text frames carry one JSON envelope
//! `{"v": 1, "type": "<event>", "data": {...}}`; binary frames carry a 13-byte
//! `>BdI` header (`kind: u8`, `ts: f64`, `seq: u32`) followed by the payload.
//!
//! The spec is `protocol/opendive-protocol.v1.json`; the shared schema test
//! vectors are `protocol/vectors/`. `cargo test -p opendive-protocol` checks
//! these types against both, and `tests/test_protocol_vectors.py` replays the
//! same vectors against the Python server.

#![forbid(unsafe_code)]
#![warn(missing_docs)]

pub mod events;
pub mod media;

pub use events::{
    AxElement, AxElements, AxLayer, AxQuery, AxResult, BrainEvent, ClientEvent, ClientState,
    CommandResult, ComputerCommands, ComputerExecute, ConfirmReply, ConfirmRequest, Empty,
    ErrorEvent, Executor, Frame, FrameSource, History, HistoryList, HistoryRun, InputTextAppend,
    MediaFrameMeta, MemorySet, Mode, NamedRoutine, Outcome, PrivacyBox, Rect, Rejected,
    RoutinePlan, RoutineStep, RoutinesSet, RunFinished, RunStarted, SessionCreate, SessionCreated,
    SessionInfo, Sessions, Size, Turn,
};
pub use media::{FRAME_KIND, HEADER_BYTES, MediaError, MediaHeader};

use serde::Deserialize;
use serde::Serialize;
use serde::de::DeserializeOwned;

/// The protocol version carried in every envelope's `v` field.
pub const PROTOCOL_VERSION: u32 = 1;

/// The WebSocket path of a session.
pub const SESSION_PATH: &str = "/v1/session";

/// The brain server's default port (`opendive serve`).
pub const DEFAULT_PORT: u16 = 8765;

/// The protocol v1 JSON spec, embedded so clients and tests read one copy.
pub const SPEC_JSON: &str = include_str!("../../../protocol/opendive-protocol.v1.json");

/// One text-frame envelope: `{"v": 1, "type": ..., "data": ...}`.
///
/// `T` is [`ClientEvent`] or [`BrainEvent`]; `v` is always
/// [`PROTOCOL_VERSION`] on a freshly built envelope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Envelope<T> {
    /// The protocol version; [`Envelope::from_json`] refuses anything but 1.
    pub v: u32,
    /// The event itself, flattened into the envelope's `type` and `data` keys.
    #[serde(flatten)]
    pub message: T,
}

/// A client -> brain envelope.
pub type ClientEnvelope = Envelope<ClientEvent>;

/// A brain -> client envelope.
pub type BrainEnvelope = Envelope<BrainEvent>;

/// Why a text frame is not a valid envelope of the requested direction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProtocolError {
    /// The text is not JSON, or not an event of this direction / shape.
    Json(String),
    /// The envelope's `v` is not [`PROTOCOL_VERSION`].
    Version(u32),
}

impl std::fmt::Display for ProtocolError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ProtocolError::Json(message) => write!(f, "invalid envelope: {message}"),
            ProtocolError::Version(found) => {
                write!(
                    f,
                    "unsupported protocol version {found} (this crate speaks {PROTOCOL_VERSION})"
                )
            }
        }
    }
}

impl std::error::Error for ProtocolError {}

impl<T> Envelope<T> {
    /// An envelope for `message` at [`PROTOCOL_VERSION`].
    pub fn new(message: T) -> Self {
        Self {
            v: PROTOCOL_VERSION,
            message,
        }
    }
}

impl<T: Serialize> Envelope<T> {
    /// The JSON text of one WebSocket text frame.
    pub fn to_json(&self) -> Result<String, ProtocolError> {
        serde_json::to_string(self).map_err(|error| ProtocolError::Json(error.to_string()))
    }
}

impl<T: DeserializeOwned> Envelope<T> {
    /// Parse one WebSocket text frame; the version must be [`PROTOCOL_VERSION`].
    pub fn from_json(text: &str) -> Result<Self, ProtocolError> {
        let envelope: Self =
            serde_json::from_str(text).map_err(|error| ProtocolError::Json(error.to_string()))?;
        if envelope.v != PROTOCOL_VERSION {
            return Err(ProtocolError::Version(envelope.v));
        }
        Ok(envelope)
    }
}
