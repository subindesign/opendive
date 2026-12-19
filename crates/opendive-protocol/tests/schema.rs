//! The crate agrees with `protocol/opendive-protocol.v1.json`: version,
//! endpoint, media header, modes, the event lists and every event's data
//! fields (`x-event-data`).

use std::collections::BTreeSet;

use opendive_protocol::{
    BrainEvent, ClientEvent, Envelope, Executor, HEADER_BYTES, Mode, PROTOCOL_VERSION,
    SESSION_PATH, SPEC_JSON,
};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value, json};

fn spec() -> Value {
    serde_json::from_str(SPEC_JSON).expect("SPEC_JSON is JSON")
}

fn strings(value: &Value) -> Vec<String> {
    value
        .as_array()
        .expect("a JSON array")
        .iter()
        .map(|item| item.as_str().expect("a JSON string").to_owned())
        .collect()
}

trait Wire: Sized + Serialize + DeserializeOwned {
    fn kinds() -> &'static [&'static str];
    fn kind(&self) -> &'static str;
}

impl Wire for ClientEvent {
    fn kinds() -> &'static [&'static str] {
        &ClientEvent::KINDS
    }
    fn kind(&self) -> &'static str {
        ClientEvent::kind(self)
    }
}

impl Wire for BrainEvent {
    fn kinds() -> &'static [&'static str] {
        &BrainEvent::KINDS
    }
    fn kind(&self) -> &'static str {
        BrainEvent::kind(self)
    }
}

#[test]
fn the_spec_header_matches_the_crate() {
    let spec = spec();
    assert_eq!(
        spec["x-version"].as_u64(),
        Some(u64::from(PROTOCOL_VERSION))
    );
    assert_eq!(spec["x-endpoint"]["path"].as_str(), Some(SESSION_PATH));
    assert_eq!(spec["x-media"]["header_struct"].as_str(), Some(">BdI"));
    assert_eq!(
        spec["x-media"]["header_bytes"].as_u64(),
        Some(HEADER_BYTES as u64)
    );
    assert_eq!(
        spec["x-media"]["meta_event"].as_str(),
        Some("media.frame.meta")
    );
    assert_eq!(
        spec["x-media"]["kinds"]["1"]["name"].as_str(),
        Some("screen_frame")
    );
    assert_eq!(
        spec["x-media"]["kinds"]["1"]["payload"].as_str(),
        Some("JPEG")
    );

    let modes: Vec<String> = strings(&spec["x-modes"]);
    let crate_modes: Vec<String> = Mode::ALL
        .iter()
        .map(|mode| mode.as_str().to_owned())
        .collect();
    assert_eq!(modes, crate_modes);
    assert_eq!(
        spec["x-default-mode"].as_str(),
        Some(Mode::default().as_str())
    );

    let executors: Vec<String> = strings(&spec["x-executors"]);
    let crate_executors: Vec<String> = Executor::ALL
        .iter()
        .map(|executor| executor.as_str().to_owned())
        .collect();
    assert_eq!(executors, crate_executors);
    assert_eq!(
        spec["x-default-executor"].as_str(),
        Some(Executor::default().as_str())
    );
}

#[test]
fn session_create_schema_lists_consent_recipients() {
    let spec = spec();
    let entry = &spec["x-event-data"]["client_to_brain"]["session.create"];
    let optional = strings(&entry["optional"]);
    assert!(
        optional.iter().any(|field| field == "consent_recipients"),
        "consent_recipients is an optional session.create data field"
    );
    let description = entry["description"].as_str().expect("a description");
    assert!(description.contains("consent_recipients"));
    assert!(description.contains("list of company names"));
}

#[test]
fn session_create_schema_lists_capabilities() {
    let spec = spec();
    let entry = &spec["x-event-data"]["client_to_brain"]["session.create"];
    let optional = strings(&entry["optional"]);
    assert!(
        optional.iter().any(|field| field == "capabilities"),
        "capabilities is an optional session.create data field"
    );
    let description = entry["description"].as_str().expect("a description");
    assert!(description.contains("capabilities"));
    assert!(description.contains("ax.query"));
}

#[test]
fn the_spec_event_lists_match_the_event_enums() {
    let spec = spec();
    for (side, kinds) in [
        ("client_to_brain", ClientEvent::KINDS.as_slice()),
        ("brain_to_client", BrainEvent::KINDS.as_slice()),
    ] {
        let listed = strings(&spec[side]);
        let crate_kinds: Vec<String> = kinds.iter().map(|kind| (*kind).to_owned()).collect();
        assert_eq!(listed, crate_kinds, "{side}");
        let unique: BTreeSet<&String> = listed.iter().collect();
        assert_eq!(unique.len(), listed.len(), "{side} has a duplicate");
    }
}

#[test]
fn x_event_data_lists_every_event_once() {
    let spec = spec();
    let table = &spec["x-event-data"];
    for (side, kinds) in [
        ("client_to_brain", ClientEvent::KINDS.as_slice()),
        ("brain_to_client", BrainEvent::KINDS.as_slice()),
    ] {
        let entries = table[side]
            .as_object()
            .expect("x-event-data side is an object");
        let listed: BTreeSet<String> = kinds.iter().map(|kind| (*kind).to_owned()).collect();
        let tabled: BTreeSet<String> = entries.keys().cloned().collect();
        assert_eq!(tabled, listed, "{side}");
        for (kind, entry) in entries {
            let required: BTreeSet<String> = strings(&entry["required"]).into_iter().collect();
            let optional: BTreeSet<String> = strings(&entry["optional"]).into_iter().collect();
            let overlap: Vec<&String> = required.intersection(&optional).collect();
            assert!(overlap.is_empty(), "{side} {kind}: {overlap:?}");
        }
    }
}

/// One sample `data` object per client event, every field populated.
fn sample_client(kind: &str) -> Value {
    match kind {
        "session.create" => json!({
            "app": "OpenDive",
            "version": "0.2.0",
            "mode": "dry-run",
            "provider": "fake:script",
            "consent": true,
            "privacy_box": [0, 0, 640, 400],
            "privacy_app": "com.example.App",
            "executor": "client",
            "resume": "0123456789ab",
            "consent_recipients": ["OpenAI"],
            "capabilities": ["ax.query", "ax.elements"],
        }),
        "session.list" => json!({}),
        "media.frame.meta" => json!({"width": 1280, "height": 800, "ts": 1.5}),
        "memory.set" => json!({"text": "prefers short emails"}),
        "routines.set" => json!({"routines": [{
            "name": "Check Mail",
            "plan": {
                "request": "check my inbox",
                "target": "Mail",
                "steps": [
                    {"action": "press", "role": "AXButton", "label": "Inbox"},
                    {"action": "type", "role": "AXSearchField", "label": "Search", "word": 3},
                    {"action": "plan"},
                ],
            },
        }]}),
        "input.text.append" => json!({"text": "scroll down"}),
        "confirm.reply" => json!({"id": 1, "answer": true}),
        "client.state" => json!({"mode": "guide"}),
        "ping" => json!({}),
        "command.result" => json!({"id": 1, "ran": true, "note": ""}),
        "stop.request" => json!({}),
        "history.list" => json!({"limit": 20}),
        "ax.elements" => json!({
            "table": "t1",
            "frame_seq": 17,
            "frame": [1280, 800],
            "elements": [{
                "n": 1,
                "role": "AXButton",
                "title": "Search",
                "label": "Search",
                "placeholder": "Search",
                "id": "search",
                "value": "query",
                "enabled": true,
                "help": "Search the document",
                "ancestor": "Search bar",
                "dialog": "Find",
                "layer": "dialog",
                "x": 700,
                "y": 130,
                "w": 68,
                "h": 28,
            }],
            "truncated": false,
            "unchanged": true,
        }),
        "ax.result" => json!({
            "query_id": "ax_1",
            "app": "FixtureApp",
            "elements": [{
                "n": 2,
                "role": "AXTextField",
                "placeholder": "Search",
                "enabled": false,
                "layer": "popover",
                "x": 10,
                "y": 20,
                "w": 200,
                "h": 24,
            }],
            "windows": [[0, 0, 1280, 800]],
            "frame": [1280, 800],
        }),
        other => panic!("no client sample for {other}"),
    }
}

/// One sample `data` object per brain event, every field populated.
fn sample_brain(kind: &str) -> Value {
    match kind {
        "session.created" => {
            json!({"session": "0123456789ab", "protocol": 1, "mode": "dry-run", "resumed": true})
        }
        "run.started" => json!({"task": "scroll down", "provider": "fake:script", "live": false}),
        "turn" => json!({"turn": 1}),
        "frame" => json!({"turn": 1, "width": 1280, "height": 800, "source": "client"}),
        "computer.commands" => json!({
            "turn": 1,
            "verb": "scroll",
            "line": "scroll 640 400 0 9",
            "events": ["mouse.move 640 400", "scroll 0 9"],
        }),
        "rejected" => json!({
            "turn": 1,
            "line": "click 5",
            "code": "needs_coords",
            "message": "click needs X Y",
        }),
        "confirm.request" => json!({
            "id": 1,
            "turn": 1,
            "line": "press cmd+q",
            "code": "quit",
            "reason": "cmd+q quits the app",
            "timeout_s": 180,
        }),
        "outcome" => json!({
            "turn": 1,
            "line": "press cmd+q",
            "verdict": "confirm",
            "ran": false,
            "note": "not run: you declined the confirmation",
        }),
        "run.finished" => json!({"stop": "done", "turns": 1, "commands": 1, "rejected": 0}),
        "error" => json!({"code": "unknown_event", "message": "nonsense"}),
        "pong" => json!({}),
        "computer.execute" => json!({
            "id": 1,
            "line": "click 40 60",
            "events": ["mouse.move 40 60", "mouse.down left", "mouse.up left"],
        }),
        "sessions" => json!({
            "sessions": [{
                "id": "0123456789ab",
                "app": "OpenDive",
                "mode": "dry-run",
                "provider": "fake:script",
                "connected": true,
                "running": false,
                "created": 1700000000.0,
                "last_seen": 1700000005.5,
            }],
        }),
        "history" => json!({
            "runs": [{
                "id": "run-20261218-120000",
                "ts": 1766029200.0,
                "task": "scroll down",
                "turns": 1,
                "commands": 1,
                "rejected": 0,
                "stop": "done",
            }],
        }),
        "ax.query" => json!({"query_id": "ax_1", "app": "FixtureApp"}),
        other => panic!("no brain sample for {other}"),
    }
}

fn check_wire<E: Wire>(side: &str, spec: &Value, sample: fn(&str) -> Value) {
    let table = &spec["x-event-data"][side];
    for kind in E::kinds() {
        let data = sample(kind);
        let line = format!(r#"{{"v":1,"type":"{kind}","data":{data}}}"#);
        let envelope = Envelope::<E>::from_json(&line)
            .unwrap_or_else(|error| panic!("{side} {kind}: {error}"));
        assert_eq!(envelope.message.kind(), *kind);

        let back = serde_json::to_value(&envelope).expect("an envelope serialises");
        let original: Value = serde_json::from_str(&line).expect("the sample line is JSON");
        assert_eq!(back, original, "{side} {kind}: round trip");

        let keys: BTreeSet<String> = back["data"]
            .as_object()
            .unwrap_or_else(|| panic!("{side} {kind}: data is not an object"))
            .keys()
            .cloned()
            .collect();
        let required: BTreeSet<String> = strings(&table[kind]["required"]).into_iter().collect();
        let optional: BTreeSet<String> = strings(&table[kind]["optional"]).into_iter().collect();
        let expected: BTreeSet<String> = required.union(&optional).cloned().collect();
        assert_eq!(
            keys, expected,
            "{side} {kind}: serialised data keys vs x-event-data"
        );

        // Every optional field may be left out of the wire form.
        let mut minimal = Map::new();
        for key in &required {
            minimal.insert(key.clone(), data[key].clone());
        }
        let minimal_line = format!(
            r#"{{"v":1,"type":"{kind}","data":{}}}"#,
            Value::Object(minimal)
        );
        Envelope::<E>::from_json(&minimal_line)
            .unwrap_or_else(|error| panic!("{side} {kind}: required-only form: {error}"));
    }
}

#[test]
fn every_client_event_serialises_the_spec_fields() {
    check_wire::<ClientEvent>("client_to_brain", &spec(), sample_client);
}

#[test]
fn every_brain_event_serialises_the_spec_fields() {
    check_wire::<BrainEvent>("brain_to_client", &spec(), sample_brain);
}
