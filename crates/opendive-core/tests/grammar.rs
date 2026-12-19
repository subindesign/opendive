//! The shared case table and the streamed parser, against the core directly.

use opendive_core::commands::{Frame, LineParser, Options, Outcome, Space, parse_line};
use serde_json::Value;

const CASES: &str = include_str!("cases/parse_cases.json");

fn dim(case: &Value, defaults: &Value, key: &str) -> Option<u32> {
    match case.get(key) {
        Some(Value::Null) => None,
        Some(v) => v.as_u64().map(|n| n as u32),
        None => defaults[key].as_u64().map(|n| n as u32),
    }
}

#[test]
fn shared_table_cases_match() {
    let doc: Value = serde_json::from_str(CASES).expect("parse_cases.json is valid JSON");
    let defaults = &doc["defaults"];
    let cases = doc["cases"].as_array().expect("cases is an array");
    assert!(
        cases.len() >= 60,
        "the table needs at least 60 cases, has {}",
        cases.len()
    );

    for (i, case) in cases.iter().enumerate() {
        let line = case["line"].as_str().expect("line is a string");
        let space_name = case
            .get("space")
            .and_then(Value::as_str)
            .or_else(|| defaults["space"].as_str())
            .unwrap_or("pixels");
        let space = match space_name {
            "norm1000" => Space::Norm1000,
            _ => Space::Pixels,
        };
        let frame = match (dim(case, defaults, "width"), dim(case, defaults, "height")) {
            (Some(width), Some(height)) => Some(Frame { width, height }),
            _ => None,
        };
        let outcome = parse_line(line, Options { frame, space });
        let expected = case["outcome"].as_str().expect("outcome is a string");

        match expected {
            "command" => {
                let Outcome::Command(cmd) = &outcome else {
                    panic!("case {i} {line:?}: expected a command, got {outcome:?}");
                };
                assert_eq!(
                    cmd.verb(),
                    case["verb"].as_str().unwrap(),
                    "case {i}: {line:?}"
                );
                assert_eq!(
                    cmd.line(),
                    case["canonical"].as_str().unwrap(),
                    "case {i}: {line:?}"
                );
            }
            "rejected" => {
                let Outcome::Rejected(rejected) = &outcome else {
                    panic!("case {i} {line:?}: expected a rejection, got {outcome:?}");
                };
                assert_eq!(
                    rejected.code.as_str(),
                    case["code"].as_str().unwrap(),
                    "case {i}: {line:?}"
                );
            }
            "ignored" => {
                assert!(
                    matches!(outcome, Outcome::Ignored(_)),
                    "case {i} {line:?}: expected ignored, got {outcome:?}"
                );
            }
            other => panic!("case {i}: unknown outcome {other:?}"),
        }
    }
}

const SCRIPT: &str = "I'll take a look.\n\n```text\nclick 40 60\nsay \"Clicking the button\"\n```\ntype \"hello\"\nnot a command\nwait 500\n```\n";

#[test]
fn streamed_text_parses_the_same_whole_or_character_by_character() {
    let opts = Options {
        frame: Some(Frame {
            width: 1000,
            height: 1000,
        }),
        space: Space::Pixels,
    };

    let mut whole_parser = LineParser::new(opts).unwrap();
    let mut whole = whole_parser.feed(SCRIPT);
    whole.extend(whole_parser.flush());

    let mut parser = LineParser::new(opts).unwrap();
    let mut streamed = Vec::new();
    for ch in SCRIPT.chars() {
        streamed.extend(parser.feed(&ch.to_string()));
    }
    streamed.extend(parser.flush());

    assert_eq!(whole, streamed);

    let commands = whole
        .iter()
        .filter(|o| matches!(o, Outcome::Command(_)))
        .count();
    assert_eq!(commands, 4, "click, say, type, wait: {whole:?}");
    let ignored = whole
        .iter()
        .filter(|o| matches!(o, Outcome::Ignored(_)))
        .count();
    assert_eq!(ignored, 2, "two prose lines: {whole:?}");
}

#[test]
fn a_trailing_line_without_a_newline_arrives_on_flush() {
    let opts = Options::default();
    let mut parser = LineParser::new(opts).unwrap();
    assert!(parser.feed("click 10").is_empty());
    let tail = parser.flush();
    assert_eq!(tail.len(), 1);
    assert!(matches!(&tail[0], Outcome::Rejected(r) if r.code.as_str() == "needs_coords"));
}
