//! Serde details the vectors do not reach: mode / frame-source enums, the
//! exact routine step payloads the Python `Step.read` compares against,
//! optional-field omission, the version check and parse failures.

use opendive_protocol::{
    AxElement, AxElements, AxLayer, AxQuery, AxResult, BrainEvent, ClientEnvelope, ClientEvent,
    CommandResult, ComputerExecute, ConfirmReply, ConfirmRequest, Empty, Envelope, ErrorEvent,
    Executor, FrameSource, History, HistoryList, HistoryRun, Mode, NamedRoutine, ProtocolError,
    RoutinePlan, RoutineStep, RoutinesSet, SessionCreate, SessionCreated, SessionInfo, Sessions,
};
use serde_json::{Value, json};

fn value_of<T: serde::Serialize>(item: &T) -> Value {
    serde_json::to_value(item).expect("serialises")
}

#[test]
fn modes_round_trip_through_their_wire_strings() {
    for (mode, wire) in [
        (Mode::DryRun, "dry-run"),
        (Mode::Guide, "guide"),
        (Mode::Background, "background"),
        (Mode::Drive, "drive"),
    ] {
        assert_eq!(mode.as_str(), wire);
        assert_eq!(mode.to_string(), wire);
        assert_eq!(value_of(&mode), Value::String(wire.to_owned()));
        let parsed: Mode = serde_json::from_value(Value::String(wire.to_owned())).expect("parses");
        assert_eq!(parsed, mode);
    }
    assert_eq!(Mode::default(), Mode::DryRun);
    assert!(serde_json::from_str::<Mode>("\"live\"").is_err());
}

#[test]
fn frame_sources_are_client_or_screen() {
    assert_eq!(value_of(&FrameSource::Client), json!("client"));
    assert_eq!(value_of(&FrameSource::Screen), json!("screen"));
    assert!(serde_json::from_str::<FrameSource>("\"window\"").is_err());
}

#[test]
fn executors_are_brain_or_client() {
    for (executor, wire) in [(Executor::Brain, "brain"), (Executor::Client, "client")] {
        assert_eq!(executor.as_str(), wire);
        assert_eq!(executor.to_string(), wire);
        assert_eq!(value_of(&executor), Value::String(wire.to_owned()));
        let parsed: Executor =
            serde_json::from_value(Value::String(wire.to_owned())).expect("parses");
        assert_eq!(parsed, executor);
    }
    assert_eq!(Executor::default(), Executor::Brain);
    assert!(serde_json::from_str::<Executor>("\"remote\"").is_err());
}

#[test]
fn computer_execute_and_command_result_round_trip() {
    let execute = BrainEvent::ComputerExecute(ComputerExecute {
        id: 3,
        line: "click 40 60".into(),
        events: vec![
            "mouse.move 40 60".into(),
            "mouse.down left".into(),
            "mouse.up left".into(),
        ],
    });
    let text = Envelope::new(execute.clone()).to_json().expect("json");
    assert_eq!(
        text,
        r#"{"v":1,"type":"computer.execute","data":{"id":3,"line":"click 40 60","events":["mouse.move 40 60","mouse.down left","mouse.up left"]}}"#
    );
    let parsed: Envelope<BrainEvent> = Envelope::from_json(&text).expect("parses");
    assert_eq!(parsed.message, execute);

    let result = ClientEvent::CommandResult(CommandResult {
        id: 3,
        ran: true,
        note: String::new(),
    });
    let text = Envelope::new(result.clone()).to_json().expect("json");
    assert_eq!(
        text,
        r#"{"v":1,"type":"command.result","data":{"id":3,"ran":true,"note":""}}"#
    );
    let parsed: Envelope<ClientEvent> = Envelope::from_json(&text).expect("parses");
    assert_eq!(parsed.message, result);

    let stop = ClientEvent::StopRequest(Empty::default());
    assert_eq!(
        Envelope::new(stop).to_json().expect("json"),
        r#"{"v":1,"type":"stop.request","data":{}}"#
    );
}

#[test]
fn routine_steps_serialise_the_exact_python_payload() {
    let plan = RoutineStep::Plan;
    assert_eq!(value_of(&plan), json!({"action": "plan"}));

    let press = RoutineStep::Press {
        role: "AXButton".into(),
        label: "Inbox".into(),
    };
    assert_eq!(
        value_of(&press),
        json!({"action": "press", "role": "AXButton", "label": "Inbox"})
    );

    let typed = RoutineStep::Type {
        role: "AXSearchField".into(),
        label: "Search".into(),
        word: 3,
    };
    assert_eq!(
        value_of(&typed),
        json!({"action": "type", "role": "AXSearchField", "label": "Search", "word": 3})
    );

    for step in [plan, press, typed] {
        let payload = value_of(&step);
        let parsed: RoutineStep = serde_json::from_value(payload).expect("parses");
        assert_eq!(parsed, step);
    }
}

#[test]
fn a_routines_set_envelope_is_the_clients_catalog() {
    let set = ClientEvent::RoutinesSet(RoutinesSet {
        routines: vec![NamedRoutine {
            name: "Check Mail".into(),
            plan: RoutinePlan {
                request: "check my inbox".into(),
                target: "Mail".into(),
                steps: vec![
                    RoutineStep::Press {
                        role: "AXButton".into(),
                        label: "Inbox".into(),
                    },
                    RoutineStep::Plan,
                ],
            },
        }],
    });
    let envelope = Envelope::new(set);
    assert_eq!(envelope.v, 1);
    let text = envelope.to_json().expect("serialises");
    let value: Value = serde_json::from_str(&text).expect("JSON");
    assert_eq!(value["type"], "routines.set");
    assert_eq!(
        value["data"]["routines"][0]["plan"]["steps"][1],
        json!({"action": "plan"})
    );
    let parsed = ClientEnvelope::from_json(&text).expect("parses");
    assert_eq!(parsed, envelope);
}

#[test]
fn optional_session_create_fields_are_left_out_when_unset() {
    let bare = Envelope::new(ClientEvent::SessionCreate(SessionCreate::default()));
    assert_eq!(
        bare.to_json().expect("serialises"),
        r#"{"v":1,"type":"session.create","data":{}}"#
    );

    let full = ClientEvent::SessionCreate(SessionCreate {
        app: Some("OpenDive".into()),
        version: Some("0.2.0".into()),
        mode: Some(Mode::Drive),
        provider: Some("fake:script".into()),
        consent: Some(true),
        privacy_box: Some([0, 0, 640, 400]),
        privacy_app: Some("com.example.App".into()),
        executor: Some(Executor::Client),
        resume: Some("0123456789ab".into()),
        consent_recipients: Some(vec!["OpenAI".into(), "Google".into()]),
        capabilities: Some(vec!["ax.query".into(), "ax.elements".into()]),
    });
    let value = value_of(&Envelope::new(full));
    assert_eq!(
        value,
        json!({
            "v": 1,
            "type": "session.create",
            "data": {
                "app": "OpenDive",
                "version": "0.2.0",
                "mode": "drive",
                "provider": "fake:script",
                "consent": true,
                "privacy_box": [0, 0, 640, 400],
                "privacy_app": "com.example.App",
                "executor": "client",
                "resume": "0123456789ab",
                "consent_recipients": ["OpenAI", "Google"],
                "capabilities": ["ax.query", "ax.elements"],
            },
        })
    );

    // The server tolerates a session.create with only the fields it uses.
    let parsed =
        ClientEnvelope::from_json(r#"{"v":1,"type":"session.create","data":{"mode":"guide"}}"#)
            .expect("parses");
    let ClientEvent::SessionCreate(create) = parsed.message else {
        panic!("expected session.create");
    };
    assert_eq!(create.mode, Some(Mode::Guide));
    assert_eq!(create.app, None);
    assert_eq!(create.privacy_box, None);
    assert_eq!(create.privacy_app, None);
    assert_eq!(create.consent_recipients, None);
    assert_eq!(create.capabilities, None);
}

#[test]
fn session_create_consent_recipients_round_trip() {
    let with = ClientEvent::SessionCreate(SessionCreate {
        consent_recipients: Some(vec!["OpenAI".into(), "Google".into()]),
        ..SessionCreate::default()
    });
    let text = Envelope::new(with.clone()).to_json().expect("json");
    assert_eq!(
        text,
        r#"{"v":1,"type":"session.create","data":{"consent_recipients":["OpenAI","Google"]}}"#
    );
    let parsed: Envelope<ClientEvent> = Envelope::from_json(&text).expect("parses");
    assert_eq!(parsed.message, with);

    let empty = Envelope::new(ClientEvent::SessionCreate(SessionCreate {
        consent_recipients: Some(Vec::new()),
        ..SessionCreate::default()
    }));
    let text = empty.to_json().expect("json");
    assert_eq!(
        text,
        r#"{"v":1,"type":"session.create","data":{"consent_recipients":[]}}"#
    );
    let parsed: Envelope<ClientEvent> = Envelope::from_json(&text).expect("parses");
    let ClientEvent::SessionCreate(create) = parsed.message else {
        panic!("expected session.create");
    };
    assert_eq!(create.consent_recipients, Some(Vec::new()));

    let absent = Envelope::new(ClientEvent::SessionCreate(SessionCreate::default()));
    assert_eq!(
        absent.to_json().expect("json"),
        r#"{"v":1,"type":"session.create","data":{}}"#
    );
    assert_eq!(SessionCreate::default().consent_recipients, None);
}

#[test]
fn session_create_capabilities_round_trip() {
    let with = ClientEvent::SessionCreate(SessionCreate {
        capabilities: Some(vec!["ax.query".into(), "ax.elements".into()]),
        ..SessionCreate::default()
    });
    let text = Envelope::new(with.clone()).to_json().expect("json");
    assert_eq!(
        text,
        r#"{"v":1,"type":"session.create","data":{"capabilities":["ax.query","ax.elements"]}}"#
    );
    let parsed: Envelope<ClientEvent> = Envelope::from_json(&text).expect("parses");
    assert_eq!(parsed.message, with);

    let empty = Envelope::new(ClientEvent::SessionCreate(SessionCreate {
        capabilities: Some(Vec::new()),
        ..SessionCreate::default()
    }));
    let text = empty.to_json().expect("json");
    assert_eq!(
        text,
        r#"{"v":1,"type":"session.create","data":{"capabilities":[]}}"#
    );
    let parsed: Envelope<ClientEvent> = Envelope::from_json(&text).expect("parses");
    let ClientEvent::SessionCreate(create) = parsed.message else {
        panic!("expected session.create");
    };
    assert_eq!(create.capabilities, Some(Vec::new()));

    // Absent means None: the key is omitted from the wire form.
    let absent = Envelope::new(ClientEvent::SessionCreate(SessionCreate::default()));
    assert_eq!(
        absent.to_json().expect("json"),
        r#"{"v":1,"type":"session.create","data":{}}"#
    );
    assert_eq!(SessionCreate::default().capabilities, None);

    // The field is a list of strings: other shapes are refused.
    for bad in [
        r#"{"v":1,"type":"session.create","data":{"capabilities":"ax.query"}}"#,
        r#"{"v":1,"type":"session.create","data":{"capabilities":[1]}}"#,
    ] {
        assert!(ClientEnvelope::from_json(bad).is_err(), "{bad}");
    }
}

#[test]
fn a_privacy_box_must_be_four_unsigned_ints() {
    let ok = r#"{"v":1,"type":"session.create","data":{"privacy_box":[8,8,48,48]}}"#;
    ClientEnvelope::from_json(ok).expect("an [x0,y0,x1,y1] box parses");
    for bad in [
        r#"{"v":1,"type":"session.create","data":{"privacy_box":[8,8,48]}}"#,
        r#"{"v":1,"type":"session.create","data":{"privacy_box":[8,8,48,-1]}}"#,
        r#"{"v":1,"type":"session.create","data":{"privacy_box":"8 8 48 48"}}"#,
    ] {
        assert!(ClientEnvelope::from_json(bad).is_err(), "{bad}");
    }
}

#[test]
fn a_confirm_round_trip_carries_the_request_id() {
    let request = BrainEvent::ConfirmRequest(ConfirmRequest {
        id: 2,
        turn: 1,
        line: "press cmd+q".into(),
        code: "quit".into(),
        reason: "cmd+q quits the app".into(),
        timeout_s: Some(180),
    });
    let value = value_of(&Envelope::new(request));
    assert_eq!(value["type"], "confirm.request");
    assert_eq!(value["data"]["id"], 2);
    assert_eq!(value["data"]["turn"], 1);
    assert_eq!(value["data"]["timeout_s"], 180);

    let old = r#"{"v":1,"type":"confirm.request","data":{"id":2,"turn":1,"line":"press cmd+q","code":"quit","reason":"cmd+q quits the app"}}"#;
    let parsed: Envelope<BrainEvent> = Envelope::from_json(old).expect("old request parses");
    assert_eq!(
        parsed.message,
        BrainEvent::ConfirmRequest(ConfirmRequest {
            id: 2,
            turn: 1,
            line: "press cmd+q".into(),
            code: "quit".into(),
            reason: "cmd+q quits the app".into(),
            timeout_s: None,
        })
    );

    let reply = ClientEvent::ConfirmReply(ConfirmReply {
        id: 2,
        answer: false,
    });
    let value = value_of(&Envelope::new(reply));
    assert_eq!(
        value,
        json!({"v": 1, "type": "confirm.reply", "data": {"id": 2, "answer": false}})
    );
}

#[test]
fn brain_events_parse_with_their_mode_and_error_codes() {
    let created = r#"{"v":1,"type":"session.created","data":{"session":"0123456789ab","protocol":1,"mode":"background"}}"#;
    let parsed: Envelope<BrainEvent> = Envelope::from_json(created).expect("parses");
    let BrainEvent::SessionCreated(created) = parsed.message else {
        panic!("expected session.created");
    };
    assert_eq!(created.session, "0123456789ab");
    assert_eq!(created.protocol, 1);
    assert_eq!(created.mode, Mode::Background);

    let failure = r#"{"v":1,"type":"error","data":{"code":"privacy","message":"frame shows content outside the private area"}}"#;
    let parsed: Envelope<BrainEvent> = Envelope::from_json(failure).expect("parses");
    assert_eq!(
        parsed.message,
        BrainEvent::Error(ErrorEvent {
            code: "privacy".into(),
            message: "frame shows content outside the private area".into(),
        })
    );
}

#[test]
fn session_list_and_sessions_round_trip() {
    let ask = ClientEnvelope::new(ClientEvent::SessionList(Empty::default()));
    assert_eq!(
        ask.to_json().expect("serialises"),
        r#"{"v":1,"type":"session.list","data":{}}"#
    );

    let reply = BrainEvent::Sessions(Sessions {
        sessions: vec![SessionInfo {
            id: "0123456789ab".into(),
            app: "OpenDive".into(),
            mode: Mode::Guide,
            provider: Some("fake:script".into()),
            connected: true,
            running: false,
            created: 1700000000.0,
            last_seen: 1700000005.5,
        }],
    });
    let value = value_of(&Envelope::new(reply));
    assert_eq!(value["type"], "sessions");
    assert_eq!(value["data"]["sessions"][0]["id"], "0123456789ab");
    assert_eq!(value["data"]["sessions"][0]["mode"], "guide");
    assert!(value["data"]["sessions"][0]["provider"].is_string());

    let parsed: Envelope<BrainEvent> =
        Envelope::from_json(&value.to_string()).expect("round trips");
    let BrainEvent::Sessions(sessions) = parsed.message else {
        panic!("expected sessions");
    };
    assert_eq!(sessions.sessions[0].app, "OpenDive");
    assert!(sessions.sessions[0].connected);

    // A fresh `session.created` has no `resumed` key; a resumed one says so.
    let fresh = Envelope::new(BrainEvent::SessionCreated(SessionCreated {
        session: "0123456789ab".into(),
        protocol: 1,
        mode: Mode::DryRun,
        resumed: None,
    }));
    assert_eq!(
        fresh.to_json().expect("serialises"),
        r#"{"v":1,"type":"session.created","data":{"session":"0123456789ab","protocol":1,"mode":"dry-run"}}"#
    );
    let resumed: Envelope<BrainEvent> = Envelope::from_json(
        r#"{"v":1,"type":"session.created","data":{"session":"0123456789ab","protocol":1,"mode":"dry-run","resumed":true}}"#,
    )
    .expect("parses");
    let BrainEvent::SessionCreated(created) = resumed.message else {
        panic!("expected session.created");
    };
    assert_eq!(created.resumed, Some(true));
}

#[test]
fn the_version_is_checked_and_other_versions_are_refused() {
    let error = ClientEnvelope::from_json(r#"{"v":2,"type":"ping","data":{}}"#)
        .expect_err("v 2 is refused");
    assert_eq!(error, ProtocolError::Version(2));
    assert!(error.to_string().contains("unsupported protocol version 2"));

    let missing =
        ClientEnvelope::from_json(r#"{"type":"ping","data":{}}"#).expect_err("v is required");
    assert!(matches!(missing, ProtocolError::Json(_)));

    let envelope: ClientEnvelope = Envelope::new(ClientEvent::Ping(Default::default()));
    assert_eq!(
        envelope.to_json().expect("serialises"),
        r#"{"v":1,"type":"ping","data":{}}"#
    );
}

#[test]
fn history_list_and_history_round_trip() {
    let bare = ClientEnvelope::new(ClientEvent::HistoryList(HistoryList::default()));
    assert_eq!(
        bare.to_json().expect("serialises"),
        r#"{"v":1,"type":"history.list","data":{}}"#
    );

    let bounded = ClientEnvelope::new(ClientEvent::HistoryList(HistoryList { limit: Some(5) }));
    assert_eq!(
        bounded.to_json().expect("serialises"),
        r#"{"v":1,"type":"history.list","data":{"limit":5}}"#
    );

    let reply = BrainEvent::History(History {
        runs: vec![HistoryRun {
            id: "run-20261218-120000".into(),
            ts: 1766029200.0,
            task: "scroll down".into(),
            turns: 1,
            commands: 1,
            rejected: 0,
            stop: "done".into(),
        }],
    });
    let value = value_of(&Envelope::new(reply));
    assert_eq!(value["type"], "history");
    assert_eq!(value["data"]["runs"][0]["task"], "scroll down");
    let parsed: Envelope<BrainEvent> =
        Envelope::from_json(&value.to_string()).expect("round trips");
    let BrainEvent::History(history) = parsed.message else {
        panic!("expected history");
    };
    assert_eq!(history.runs[0].id, "run-20261218-120000");
    assert_eq!(history.runs[0].commands, 1);

    // Older run records have no `task`; it defaults to the empty string.
    let old = r#"{"v":1,"type":"history","data":{"runs":[{"id":"run-1","ts":1.0,"turns":0,"commands":0,"rejected":0,"stop":""}]}}"#;
    let parsed: Envelope<BrainEvent> = Envelope::from_json(old).expect("parses");
    let BrainEvent::History(history) = parsed.message else {
        panic!("expected history");
    };
    assert_eq!(history.runs[0].task, "");
}

#[test]
fn an_event_of_the_other_direction_or_an_unknown_type_is_a_json_error() {
    let pong = r#"{"v":1,"type":"pong","data":{}}"#;
    assert!(Envelope::<ClientEvent>::from_json(pong).is_err());
    assert!(Envelope::<BrainEvent>::from_json(pong).is_ok());

    let unknown = ClientEnvelope::from_json(r#"{"v":1,"type":"nonsense.event","data":{}}"#)
        .expect_err("unknown type");
    match unknown {
        ProtocolError::Json(message) => assert!(message.contains("nonsense.event"), "{message}"),
        other => panic!("expected a JSON error, got {other:?}"),
    }
}

fn full_element() -> AxElement {
    AxElement {
        n: Some(1),
        role: "AXButton".into(),
        title: Some("Search".into()),
        label: Some("Search the document".into()),
        placeholder: Some("Search".into()),
        id: Some("search".into()),
        value: Some("query".into()),
        enabled: Some(true),
        help: Some("Search the document".into()),
        ancestor: Some("Search bar".into()),
        dialog: Some("Find".into()),
        layer: Some(AxLayer::Dialog),
        x: 700,
        y: 130,
        w: 68,
        h: 28,
    }
}

#[test]
fn ax_layers_round_trip_through_their_wire_strings() {
    let expected = [
        (AxLayer::Menu, "menu"),
        (AxLayer::Popover, "popover"),
        (AxLayer::Sheet, "sheet"),
        (AxLayer::Dialog, "dialog"),
    ];
    assert_eq!(AxLayer::ALL, expected.map(|(layer, _)| layer));
    for (layer, wire) in expected {
        assert_eq!(layer.as_str(), wire);
        assert_eq!(layer.to_string(), wire);
        assert_eq!(value_of(&layer), Value::String(wire.to_owned()));
        let parsed: AxLayer =
            serde_json::from_value(Value::String(wire.to_owned())).expect("parses");
        assert_eq!(parsed, layer);
    }
    assert!(serde_json::from_str::<AxLayer>("\"window\"").is_err());
}

#[test]
fn ax_elements_round_trip_with_elements_and_unchanged() {
    let event = ClientEvent::AxElements(AxElements {
        table: "t1".into(),
        frame_seq: 17,
        frame: [1280, 800],
        elements: Some(vec![full_element()]),
        truncated: Some(false),
        unchanged: Some(true),
    });
    let value = value_of(&Envelope::new(event.clone()));
    assert_eq!(value["v"], 1);
    assert_eq!(value["type"], "ax.elements");
    assert_eq!(value["data"]["table"], "t1");
    assert_eq!(value["data"]["frame_seq"], 17);
    assert_eq!(value["data"]["frame"], json!([1280, 800]));
    assert_eq!(value["data"]["unchanged"], true);
    let element = &value["data"]["elements"][0];
    assert_eq!(element["n"], 1);
    assert_eq!(element["role"], "AXButton");
    assert_eq!(element["layer"], "dialog");
    assert_eq!(element["x"], 700);
    assert_eq!(element["h"], 28);
    let parsed: Envelope<ClientEvent> =
        Envelope::from_json(&value.to_string()).expect("round trips");
    assert_eq!(parsed.message, event);

    // `unchanged: true` may omit the elements: the table named still holds.
    let unchanged = r#"{"v":1,"type":"ax.elements","data":{"table":"t1","frame_seq":18,"frame":[1280,800],"unchanged":true}}"#;
    let parsed: Envelope<ClientEvent> = Envelope::from_json(unchanged).expect("parses");
    assert_eq!(
        parsed.message,
        ClientEvent::AxElements(AxElements {
            table: "t1".into(),
            frame_seq: 18,
            frame: [1280, 800],
            elements: None,
            truncated: None,
            unchanged: Some(true),
        })
    );
    assert_eq!(
        Envelope::new(parsed.message).to_json().expect("serialises"),
        unchanged
    );
}

#[test]
fn ax_elements_require_role_and_a_frame_rect() {
    for bad in [
        r#"{"v":1,"type":"ax.elements","data":{"table":"t1","frame_seq":1,"frame":[10,10],"elements":[{"x":0,"y":0,"w":1,"h":1}]}}"#,
        r#"{"v":1,"type":"ax.elements","data":{"table":"t1","frame_seq":1,"frame":[10,10],"elements":[{"role":"AXButton","y":0,"w":1,"h":1}]}}"#,
        r#"{"v":1,"type":"ax.elements","data":{"table":"t1","frame_seq":1,"frame":[10,10],"elements":[{"role":"AXButton","x":0,"y":0,"w":1}]}}"#,
        r#"{"v":1,"type":"ax.elements","data":{"table":"t1","frame_seq":1,"frame":[10]}}"#,
    ] {
        assert!(ClientEnvelope::from_json(bad).is_err(), "{bad}");
    }
}

#[test]
fn ax_result_round_trips_with_null_app_and_windows() {
    let line = r#"{"v":1,"type":"ax.result","data":{"query_id":"ax_1","app":null,"elements":[{"n":2,"role":"AXTextField","placeholder":"Search","enabled":false,"x":10,"y":20,"w":200,"h":24}],"windows":[[0,0,1280,800],[0,0,640,400]],"frame":[1280,800]}}"#;
    let parsed: Envelope<ClientEvent> = Envelope::from_json(line).expect("parses");
    let ClientEvent::AxResult(result) = parsed.message.clone() else {
        panic!("expected ax.result");
    };
    assert_eq!(result.query_id, "ax_1");
    assert_eq!(result.app, None);
    assert_eq!(
        result.windows,
        Some(vec![[0, 0, 1280, 800], [0, 0, 640, 400]])
    );
    assert_eq!(result.frame, Some([1280, 800]));
    assert_eq!(result.elements.len(), 1);
    assert_eq!(result.elements[0].role, "AXTextField");
    assert_eq!(result.elements[0].enabled, Some(false));

    let encoded = parsed.to_json().expect("serialises");
    assert_eq!(encoded, line, "ax.result with app:null round-trips exactly");
    let again: Envelope<ClientEvent> = Envelope::from_json(&encoded).expect("round trips");
    assert_eq!(again.message, parsed.message);

    // The typed form with `app: None` and windows also round-trips; `app` is
    // written as null when unset (the server and the Swift client do the same).
    let typed = ClientEvent::AxResult(AxResult {
        query_id: "ax_1".into(),
        app: None,
        elements: vec![AxElement {
            role: "AXButton".into(),
            x: 10,
            y: 20,
            w: 68,
            h: 28,
            ..AxElement::default()
        }],
        windows: Some(vec![[0, 0, 1280, 800]]),
        frame: Some([1280, 800]),
    });
    let value = value_of(&Envelope::new(typed.clone()));
    assert_eq!(value["type"], "ax.result");
    assert_eq!(value["data"]["app"], Value::Null);
    assert_eq!(value["data"]["windows"], json!([[0, 0, 1280, 800]]));
    assert_eq!(value["data"]["frame"], json!([1280, 800]));
    let back: Envelope<ClientEvent> = Envelope::from_json(&value.to_string()).expect("round trips");
    assert_eq!(back.message, typed);

    let named = ClientEvent::AxResult(AxResult {
        query_id: "ax_1".into(),
        app: Some("FixtureApp".into()),
        ..AxResult::default()
    });
    assert_eq!(
        Envelope::new(named).to_json().expect("serialises"),
        r#"{"v":1,"type":"ax.result","data":{"query_id":"ax_1","app":"FixtureApp","elements":[]}}"#
    );
}

#[test]
fn ax_query_round_trips_with_and_without_app() {
    let with = BrainEvent::AxQuery(AxQuery {
        query_id: "ax_1".into(),
        app: Some("FixtureApp".into()),
    });
    let text = Envelope::new(with.clone()).to_json().expect("serialises");
    assert_eq!(
        text,
        r#"{"v":1,"type":"ax.query","data":{"query_id":"ax_1","app":"FixtureApp"}}"#
    );
    let parsed: Envelope<BrainEvent> = Envelope::from_json(&text).expect("parses");
    assert_eq!(parsed.message, with);

    let without = BrainEvent::AxQuery(AxQuery {
        query_id: "ax_2".into(),
        app: None,
    });
    let text = Envelope::new(without.clone())
        .to_json()
        .expect("serialises");
    assert_eq!(
        text,
        r#"{"v":1,"type":"ax.query","data":{"query_id":"ax_2","app":null}}"#
    );
    let parsed: Envelope<BrainEvent> = Envelope::from_json(&text).expect("parses");
    assert_eq!(parsed.message, without);

    // A wire app:null and an omitted app mean the same thing.
    let null = r#"{"v":1,"type":"ax.query","data":{"query_id":"ax_2","app":null}}"#;
    let parsed: Envelope<BrainEvent> = Envelope::from_json(null).expect("parses");
    assert_eq!(parsed.message, without);
    let omitted = r#"{"v":1,"type":"ax.query","data":{"query_id":"ax_2"}}"#;
    let parsed: Envelope<BrainEvent> = Envelope::from_json(omitted).expect("parses");
    assert_eq!(parsed.message, without);
}
