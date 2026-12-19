//! Property tests: parsing never panics, and every command round-trips
//! through its canonical line.

use opendive_core::commands::{Button, Command, Options, Outcome, Target, parse_line};
use proptest::prelude::*;

const KEY_NAMES: &[&str] = &[
    "cmd", "shift", "option", "control", "fn", "t", "a", "1", "return", "escape", "space", "tab",
    "delete", "left", "up", "f5", "volumeup",
];

fn button() -> impl Strategy<Value = Button> {
    prop_oneof![
        Just(Button::Left),
        Just(Button::Right),
        Just(Button::Middle)
    ]
}

fn key() -> impl Strategy<Value = String> {
    prop::sample::select(KEY_NAMES).prop_map(str::to_string)
}

fn target() -> impl Strategy<Value = Target> {
    prop_oneof![
        key().prop_map(Target::Key),
        button().prop_map(Target::Mouse)
    ]
}

fn command() -> impl Strategy<Value = Command> {
    prop_oneof![
        (0u32..1500, 0u32..1500).prop_map(|(x, y)| Command::Move { x, y }),
        (0u32..1500, 0u32..1500, button(), 1u8..=3).prop_map(|(x, y, button, count)| {
            Command::Click {
                x,
                y,
                button,
                count,
                element: None,
            }
        }),
        (0u32..1500, 0u32..1500).prop_map(|(x, y)| Command::Double { x, y }),
        (0u32..1500, 0u32..1500, 0u32..1500, 0u32..1500)
            .prop_map(|(x1, y1, x2, y2)| Command::Drag { x1, y1, x2, y2 }),
        (0u32..1500, 0u32..1500, -200i32..200, -200i32..200)
            .prop_map(|(x, y, dx, dy)| Command::Scroll { x, y, dx, dy }),
        "[ -~]{1,60}".prop_map(|text| Command::Type { text }),
        prop::collection::vec(key(), 1..4).prop_map(|keys| Command::Press { keys }),
        target().prop_map(|target| Command::Hold { target }),
        prop_oneof![target(), Just(Target::All)].prop_map(|target| Command::Release { target }),
        (0u32..=10_000).prop_map(|ms| Command::Wait { ms }),
        "[A-Za-z0-9][A-Za-z0-9 ._-]{0,40}".prop_map(|text| Command::Open {
            text: text.trim().to_string()
        }),
        "[ -~]{1,100}".prop_map(|text| Command::Say { text }),
        "[A-Za-z0-9][ -~]{0,99}".prop_map(|text| Command::Point {
            text: text.trim().to_string(),
        }),
        "[ -~]{0,100}".prop_map(|text| Command::Done {
            text: text.trim().to_string()
        }),
    ]
}

proptest! {
    #[test]
    fn parse_line_never_panics(line in ".*") {
        let _ = parse_line(&line, Options::default());
    }

    #[test]
    fn every_command_round_trips_through_its_canonical_line(cmd in command()) {
        let line = cmd.line();
        let parsed = parse_line(&line, Options::default());
        prop_assert_eq!(parsed, Outcome::Command(cmd), "line: {:?}", line);
    }
}
