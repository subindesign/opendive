//! The pure event plan: the OS-level events a command expands to.
//!
//! Dry-run prints exactly these events; the live executor posts exactly these
//! events — one plan, two executors.

use crate::commands::{Button, Command, Target, quote};

/// One OS-level event.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    MouseMove { x: u32, y: u32 },
    MouseDown { button: Button },
    MouseUp { button: Button },
    Scroll { dx: i32, dy: i32 },
    KeyDown { key: String },
    KeyUp { key: String },
    TypeText { text: String },
    Wait { ms: u32 },
    Open { text: String },
    Say { text: String },
    Done { text: String },
    ReleaseAll,
}

impl Event {
    /// The canonical line for the event (what dry-run prints).
    pub fn line(&self) -> String {
        match self {
            Event::MouseMove { x, y } => format!("mouse.move {x} {y}"),
            Event::MouseDown { button } => format!("mouse.down {}", button.as_str()),
            Event::MouseUp { button } => format!("mouse.up {}", button.as_str()),
            Event::Scroll { dx, dy } => format!("scroll {dx} {dy}"),
            Event::KeyDown { key } => format!("key.down {key}"),
            Event::KeyUp { key } => format!("key.up {key}"),
            Event::TypeText { text } => format!("type {}", quote(text)),
            Event::Wait { ms } => format!("wait {ms}"),
            Event::Open { text } => format!("open {}", quote(text)),
            Event::Say { text } => format!("say {}", quote(text)),
            Event::Done { text } => {
                if text.is_empty() {
                    "done".to_string()
                } else {
                    format!("done {}", quote(text))
                }
            }
            Event::ReleaseAll => "release_all".to_string(),
        }
    }
}

/// The events a command posts, in order.
pub fn event_plan(cmd: &Command) -> Vec<Event> {
    match cmd {
        Command::Move { x, y } => vec![Event::MouseMove { x: *x, y: *y }],
        Command::Click {
            x,
            y,
            button,
            count,
            element,
        } => {
            if element.is_some() {
                // unresolved: the loop turns `click #N` into coordinates first
                return Vec::new();
            }
            let mut out = vec![Event::MouseMove { x: *x, y: *y }];
            for _ in 0..*count {
                out.push(Event::MouseDown { button: *button });
                out.push(Event::MouseUp { button: *button });
            }
            out
        }
        Command::Double { x, y } => vec![
            Event::MouseMove { x: *x, y: *y },
            Event::MouseDown {
                button: Button::Left,
            },
            Event::MouseUp {
                button: Button::Left,
            },
            Event::MouseDown {
                button: Button::Left,
            },
            Event::MouseUp {
                button: Button::Left,
            },
        ],
        Command::Drag { x1, y1, x2, y2 } => vec![
            Event::MouseMove { x: *x1, y: *y1 },
            Event::MouseDown {
                button: Button::Left,
            },
            Event::MouseMove { x: *x2, y: *y2 },
            Event::MouseUp {
                button: Button::Left,
            },
        ],
        Command::Scroll { x, y, dx, dy } => vec![
            Event::MouseMove { x: *x, y: *y },
            Event::Scroll { dx: *dx, dy: *dy },
        ],
        Command::Type { text } => vec![Event::TypeText { text: text.clone() }],
        // `type #N "text"` is unresolved: the loop clicks element #N, then types.
        Command::TypeElement { .. } => Vec::new(),
        Command::Press { keys } => {
            let mut out: Vec<Event> = keys
                .iter()
                .map(|key| Event::KeyDown { key: key.clone() })
                .collect();
            out.extend(
                keys.iter()
                    .rev()
                    .map(|key| Event::KeyUp { key: key.clone() }),
            );
            out
        }
        Command::Hold { target } => match target {
            Target::Key(key) => vec![Event::KeyDown { key: key.clone() }],
            Target::Mouse(button) => vec![Event::MouseDown { button: *button }],
            Target::All => Vec::new(),
        },
        Command::Release { target } => match target {
            Target::Key(key) => vec![Event::KeyUp { key: key.clone() }],
            Target::Mouse(button) => vec![Event::MouseUp { button: *button }],
            Target::All => vec![Event::ReleaseAll],
        },
        Command::Wait { ms } => vec![Event::Wait { ms: *ms }],
        Command::Open { text } => vec![Event::Open { text: text.clone() }],
        Command::Say { text } => vec![Event::Say { text: text.clone() }],
        // The pointer lane owns the mouse work: each line it returns is a
        // command of its own, gated and dispatched by the loop.
        Command::Point { .. } => Vec::new(),
        Command::Done { text } => vec![Event::Done { text: text.clone() }],
        // `inspect` crops the brain's frame, `copy` puts a region on the
        // clipboard, `task` updates the brain's task list, `point #N` and the
        // element-anchored drawings are resolved by the loop: no OS input.
        Command::Inspect { .. }
        | Command::Copy { .. }
        | Command::Task { .. }
        | Command::ElementPoint { .. } => Vec::new(),
        // Drawings are ink on the overlay only: never an OS input event.
        Command::Circle { .. }
        | Command::Arrow { .. }
        | Command::Box { .. }
        | Command::Highlight { .. }
        | Command::Ellipse { .. }
        | Command::Line { .. }
        | Command::Stroke { .. }
        | Command::Step { .. }
        | Command::Label { .. }
        | Command::Card { .. }
        | Command::Text { .. }
        | Command::Pen { .. }
        | Command::Marker { .. }
        | Command::Erase { .. }
        | Command::Answer { .. }
        | Command::Clear => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::commands::{Options, Outcome, parse_line};

    fn plan(line: &str) -> Vec<String> {
        let Outcome::Command(cmd) = parse_line(line, Options::default()) else {
            panic!("{line:?} did not parse to a command");
        };
        event_plan(&cmd).iter().map(Event::line).collect()
    }

    #[test]
    fn click_is_move_then_down_up() {
        assert_eq!(
            plan("click 10 20"),
            ["mouse.move 10 20", "mouse.down left", "mouse.up left"]
        );
    }

    #[test]
    fn click_x2_repeats_down_up() {
        assert_eq!(
            plan("click 10 20 right x2"),
            [
                "mouse.move 10 20",
                "mouse.down right",
                "mouse.up right",
                "mouse.down right",
                "mouse.up right"
            ]
        );
    }

    #[test]
    fn double_is_two_left_clicks() {
        assert_eq!(
            plan("double 5 6"),
            [
                "mouse.move 5 6",
                "mouse.down left",
                "mouse.up left",
                "mouse.down left",
                "mouse.up left"
            ]
        );
    }

    #[test]
    fn drag_is_move_down_move_up() {
        assert_eq!(
            plan("drag 1 2 3 4"),
            [
                "mouse.move 1 2",
                "mouse.down left",
                "mouse.move 3 4",
                "mouse.up left"
            ]
        );
    }

    #[test]
    fn press_holds_modifiers_around_the_key() {
        assert_eq!(
            plan("press cmd+shift+t"),
            [
                "key.down cmd",
                "key.down shift",
                "key.down t",
                "key.up t",
                "key.up shift",
                "key.up cmd"
            ]
        );
    }

    #[test]
    fn hold_and_release_are_single_events() {
        assert_eq!(plan("hold cmd"), ["key.down cmd"]);
        assert_eq!(plan("release cmd"), ["key.up cmd"]);
        assert_eq!(plan("hold mouse right"), ["mouse.down right"]);
        assert_eq!(plan("release all"), ["release_all"]);
    }

    #[test]
    fn text_events_quote_their_text() {
        assert_eq!(plan("type \"a b\""), ["type \"a b\""]);
        assert_eq!(plan("say \"hi\""), ["say \"hi\""]);
        assert_eq!(plan("done"), ["done"]);
        assert_eq!(plan("done \"all set\""), ["done \"all set\""]);
        assert_eq!(plan("wait 250"), ["wait 250"]);
        assert_eq!(plan("scroll 10 20 0 5"), ["mouse.move 10 20", "scroll 0 5"]);
        assert_eq!(plan("open \"Safari\""), ["open \"Safari\""]);
    }

    #[test]
    fn every_draw_shape_plans_no_os_events() {
        for line in [
            "box 1 1 5 5",
            "highlight 1 1 5 5",
            "circle 1 2 3",
            "ellipse 1 1 5 5",
            "line 1 2 3 4",
            "arrow 1 2 3 4",
            "stroke 1 1 20 20",
            "step 1 5 5",
            "label 5 5 \"x\"",
            "card 5 5 \"x\"",
            "text 5 5 \"x\"",
            "pen 1 1 2 2",
            "marker 1 1 2 2",
            "erase @a",
            "answer \"x\"",
            "box #4",
            "highlight #4 \"here\"",
            "circle #4",
            "ellipse #4",
            "arrow #4 \"go\"",
            "step 2 #4",
            "label #4 \"x\"",
            "card #4 \"x\"",
            "answer #4 \"x\"",
            "clear",
        ] {
            assert!(plan(line).is_empty(), "{line:?}");
        }
    }

    #[test]
    fn brain_side_verbs_plan_no_os_events() {
        for line in [
            "inspect 10 10 100 100",
            "copy 10 10 100 100",
            "task add \"write the report\"",
            "task activate 2",
            "task done 2",
            "point #4",
            "point #4 \"here\"",
        ] {
            assert!(plan(line).is_empty(), "{line:?}");
        }
    }
}
