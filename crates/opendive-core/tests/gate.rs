//! The shared gate case table, against the core directly.

use opendive_core::commands::{Options, Outcome, parse_line};
use opendive_core::gate::{Action, check};
use serde_json::Value;

const CASES: &str = include_str!("cases/gate_cases.json");

#[test]
fn shared_gate_cases_match() {
    let doc: Value = serde_json::from_str(CASES).expect("gate_cases.json is valid JSON");
    let cases = doc["cases"].as_array().expect("cases is an array");
    assert!(
        cases.len() >= 40,
        "the gate table needs at least 40 cases, has {}",
        cases.len()
    );

    for (i, case) in cases.iter().enumerate() {
        let line = case["line"].as_str().expect("line is a string");
        let Outcome::Command(cmd) = parse_line(line, Options::default()) else {
            panic!("case {i} {line:?}: did not parse to a command");
        };
        let target = case.get("target").and_then(Value::as_str);
        let score = case
            .get("risk_score")
            .and_then(Value::as_f64)
            .map(|v| v as f32);
        let context = case.get("context").and_then(Value::as_str);
        let verdict = check(&cmd, target, score, context);

        let expected = match case["expect"].as_str().expect("expect is a string") {
            "allow" => Action::Allow,
            "confirm" => Action::Confirm,
            "deny" => Action::Deny,
            other => panic!("case {i}: unknown expectation {other:?}"),
        };
        assert_eq!(verdict.action, expected, "case {i} {line:?}: {verdict:?}");
        assert_eq!(
            verdict.code,
            case["code"].as_str().expect("code is a string"),
            "case {i} {line:?}: {verdict:?}"
        );
        assert_eq!(
            verdict.wants_risk,
            case["wants_risk"].as_bool().expect("wants_risk is a bool"),
            "case {i} {line:?}: {verdict:?}"
        );
    }
}
