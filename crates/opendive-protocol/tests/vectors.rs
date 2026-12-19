//! The shared schema test vectors in `protocol/vectors/` parse and round-trip
//! through these types, and the media header vector matches the `>BdI` layout.
//!
//! `tests/test_protocol_vectors.py` replays the same files against the Python
//! server, so one vector contract pins both sides.

use std::collections::BTreeSet;

use opendive_protocol::{BrainEvent, ClientEvent, Envelope, FRAME_KIND, HEADER_BYTES, MediaHeader};
use serde_json::Value;

const DRY_RUN: &str = include_str!("../../../protocol/vectors/dry-run.jsonl");
const MEDIA: &str = include_str!("../../../protocol/vectors/media-header.json");
const HISTORY: &str = include_str!("../../../protocol/vectors/history.jsonl");
const AX: &str = include_str!("../../../protocol/vectors/ax.jsonl");

fn lines() -> Vec<&'static str> {
    DRY_RUN
        .lines()
        .filter(|line| !line.trim().is_empty())
        .collect()
}

/// Client events the dry-run vector does not record: live client-executor
/// events, the control queries `session.list` / `history.list` (their replies
/// carry live timestamps / local run files; `history.jsonl` pins
/// `history.list`), and the accessibility table events (`ax.jsonl` pins them;
/// a client bound to one target app sends them, not a dry-run session).
fn live_only_client() -> BTreeSet<String> {
    [
        "command.result",
        "stop.request",
        "session.list",
        "history.list",
        "ax.elements",
        "ax.result",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect()
}

#[test]
fn the_dry_run_vector_round_trips_through_both_directions() {
    let mut client_kinds: BTreeSet<String> = BTreeSet::new();
    let mut brain_kinds: BTreeSet<String> = BTreeSet::new();
    for (index, raw) in lines().into_iter().enumerate() {
        let value: Value =
            serde_json::from_str(raw).unwrap_or_else(|error| panic!("line {index}: {error}"));
        let kind = value["type"]
            .as_str()
            .unwrap_or_else(|| panic!("line {index}: no type"));
        assert_eq!(value["v"].as_u64(), Some(1), "line {index} {kind}");

        if ClientEvent::KINDS.contains(&kind) {
            let envelope = Envelope::<ClientEvent>::from_json(raw)
                .unwrap_or_else(|error| panic!("line {index} {kind}: {error}"));
            assert_eq!(envelope.v, 1);
            assert_eq!(envelope.message.kind(), kind);
            let back = serde_json::to_value(&envelope).expect("serialises");
            assert_eq!(back, value, "line {index} {kind}: round trip");
            client_kinds.insert(kind.to_owned());
        } else if BrainEvent::KINDS.contains(&kind) {
            let envelope = Envelope::<BrainEvent>::from_json(raw)
                .unwrap_or_else(|error| panic!("line {index} {kind}: {error}"));
            assert_eq!(envelope.v, 1);
            assert_eq!(envelope.message.kind(), kind);
            let back = serde_json::to_value(&envelope).expect("serialises");
            assert_eq!(back, value, "line {index} {kind}: round trip");
            brain_kinds.insert(kind.to_owned());
        } else {
            panic!("line {index}: {kind} is in neither direction");
        }
    }
    assert!(
        lines().len() >= 30,
        "the vector should cover a full session"
    );
    assert_eq!(
        client_kinds,
        ClientEvent::KINDS
            .iter()
            .map(|kind| (*kind).to_owned())
            .collect::<BTreeSet<_>>()
            .difference(&live_only_client())
            .cloned()
            .collect::<BTreeSet<_>>(),
        "every dry-run client event appears in the vector"
    );
    let dry_run_brain: BTreeSet<String> = [
        "session.created",
        "run.started",
        "turn",
        "frame",
        "computer.commands",
        "rejected",
        "run.finished",
        "error",
        "pong",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect();
    assert_eq!(brain_kinds, dry_run_brain);
    // Live-mode only: covered by the sample tests in tests/schema.rs.
    assert!(!brain_kinds.contains("confirm.request"));
    assert!(!brain_kinds.contains("outcome"));
    assert!(!brain_kinds.contains("ax.query"));
}

#[test]
fn the_dry_run_vector_frames_are_client_streamed() {
    let frames: Vec<Value> = lines()
        .into_iter()
        .filter_map(|raw| serde_json::from_str::<Value>(raw).ok())
        .filter(|value| value["type"] == "frame")
        .collect();
    assert!(!frames.is_empty());
    for frame in frames {
        assert_eq!(frame["data"]["source"].as_str(), Some("client"));
        assert_eq!(frame["data"]["width"].as_u64(), Some(1280));
        assert_eq!(frame["data"]["height"].as_u64(), Some(800));
    }
}

fn decode_hex(text: &str) -> Vec<u8> {
    assert_eq!(
        text.len() % 2,
        0,
        "hex has an even number of digits: {text}"
    );
    (0..text.len())
        .step_by(2)
        .map(|at| u8::from_str_radix(&text[at..at + 2], 16).expect("hex digits"))
        .collect()
}

#[test]
fn the_history_vector_round_trips_through_both_directions() {
    let mut kinds: BTreeSet<String> = BTreeSet::new();
    for (index, raw) in HISTORY
        .lines()
        .filter(|line| !line.trim().is_empty())
        .enumerate()
    {
        let value: Value =
            serde_json::from_str(raw).unwrap_or_else(|error| panic!("line {index}: {error}"));
        let kind = value["type"]
            .as_str()
            .unwrap_or_else(|| panic!("line {index}: no type"));
        assert_eq!(value["v"].as_u64(), Some(1), "line {index} {kind}");
        if ClientEvent::KINDS.contains(&kind) {
            let envelope = Envelope::<ClientEvent>::from_json(raw)
                .unwrap_or_else(|error| panic!("line {index} {kind}: {error}"));
            assert_eq!(envelope.message.kind(), kind);
            let back = serde_json::to_value(&envelope).expect("serialises");
            assert_eq!(back, value, "line {index} {kind}: round trip");
        } else if BrainEvent::KINDS.contains(&kind) {
            let envelope = Envelope::<BrainEvent>::from_json(raw)
                .unwrap_or_else(|error| panic!("line {index} {kind}: {error}"));
            assert_eq!(envelope.message.kind(), kind);
            let back = serde_json::to_value(&envelope).expect("serialises");
            assert_eq!(back, value, "line {index} {kind}: round trip");
        } else {
            panic!("line {index}: {kind} is in neither direction");
        }
        kinds.insert(kind.to_owned());
    }
    assert_eq!(
        kinds,
        ["history.list", "history"]
            .into_iter()
            .map(str::to_owned)
            .collect::<BTreeSet<_>>()
    );
}

#[test]
fn the_ax_vector_round_trips_through_both_directions() {
    let mut kinds: BTreeSet<String> = BTreeSet::new();
    for (index, raw) in AX
        .lines()
        .filter(|line| !line.trim().is_empty())
        .enumerate()
    {
        let value: Value =
            serde_json::from_str(raw).unwrap_or_else(|error| panic!("line {index}: {error}"));
        let kind = value["type"]
            .as_str()
            .unwrap_or_else(|| panic!("line {index}: no type"));
        assert_eq!(value["v"].as_u64(), Some(1), "line {index} {kind}");
        if ClientEvent::KINDS.contains(&kind) {
            let envelope = Envelope::<ClientEvent>::from_json(raw)
                .unwrap_or_else(|error| panic!("line {index} {kind}: {error}"));
            assert_eq!(envelope.message.kind(), kind);
            let back = serde_json::to_value(&envelope).expect("serialises");
            assert_eq!(back, value, "line {index} {kind}: round trip");
        } else if BrainEvent::KINDS.contains(&kind) {
            let envelope = Envelope::<BrainEvent>::from_json(raw)
                .unwrap_or_else(|error| panic!("line {index} {kind}: {error}"));
            assert_eq!(envelope.message.kind(), kind);
            let back = serde_json::to_value(&envelope).expect("serialises");
            assert_eq!(back, value, "line {index} {kind}: round trip");
        } else {
            panic!("line {index}: {kind} is in neither direction");
        }
        kinds.insert(kind.to_owned());
    }
    assert_eq!(
        kinds,
        ["ax.query", "ax.elements", "ax.result"]
            .into_iter()
            .map(str::to_owned)
            .collect::<BTreeSet<_>>()
    );
}

#[test]
fn the_media_header_vector_matches_the_bd_i_layout() {
    let rows: Vec<Value> = serde_json::from_str(MEDIA).expect("media-header.json is JSON");
    assert!(rows.len() >= 3);
    for row in &rows {
        let kind = u8::try_from(row["kind"].as_u64().expect("kind")).expect("kind fits u8");
        let ts = row["ts"].as_f64().expect("ts");
        let seq = u32::try_from(row["seq"].as_u64().expect("seq")).expect("seq fits u32");
        let bytes = decode_hex(row["hex"].as_str().expect("hex"));
        assert_eq!(bytes.len(), HEADER_BYTES);

        let header = MediaHeader { kind, ts, seq };
        assert_eq!(header.to_bytes().to_vec(), bytes, "to_bytes");
        let (parsed, payload) = MediaHeader::from_bytes(&bytes).expect("parses");
        assert_eq!(parsed, header);
        assert!(payload.is_empty());

        let message = header.encode(b"jpeg-bytes");
        assert_eq!(message.len(), HEADER_BYTES + b"jpeg-bytes".len());
        assert_eq!(&message[..HEADER_BYTES], bytes.as_slice());
        assert_eq!(&message[HEADER_BYTES..], b"jpeg-bytes");
        let (again, payload) = MediaHeader::from_bytes(&message).expect("parses");
        assert_eq!(again, header);
        assert_eq!(payload, b"jpeg-bytes");
    }
    assert!(
        rows.iter()
            .any(|row| row["kind"].as_u64() == Some(u64::from(FRAME_KIND)))
    );
    assert!(MediaHeader::from_bytes(&[0u8; HEADER_BYTES - 1]).is_err());
}
