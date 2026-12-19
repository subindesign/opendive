//! Event-plan lines from the brain (`computer.commands.events`) → input steps.
//!
//! The plan itself is owned by the Rust core (`opendive-core::events`); this
//! module only *reads* its canonical lines (`mouse.move 10 20`, `key.down cmd`,
//! `type "hi"`, ...). Lines that are not input (`say`, `open`, `done`, …) or
//! that this client does not know are [`Step::NotInput`] and never posted.

/// A mouse button (`left`, `right`, `middle`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Button {
    /// Left button.
    Left,
    /// Right button.
    Right,
    /// Middle button.
    Middle,
}

impl Button {
    /// The canonical name from the core's `mouse.down <button>` lines.
    pub fn from_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "left" => Some(Self::Left),
            "right" => Some(Self::Right),
            "middle" => Some(Self::Middle),
            _ => None,
        }
    }

    /// The X11 core button number (1 left, 2 middle, 3 right).
    pub fn x11_number(self) -> u8 {
        match self {
            Self::Left => 1,
            Self::Middle => 2,
            Self::Right => 3,
        }
    }

    /// The canonical name.
    pub fn name(self) -> &'static str {
        match self {
            Self::Left => "left",
            Self::Middle => "middle",
            Self::Right => "right",
        }
    }
}

/// The longest a single `wait MS` step may sleep (2 s). A longer wait would
/// hold the run loop and delay the stop switch and the run deadline.
pub const MAX_WAIT_MS: u32 = 2_000;

/// `ms` clamped to [`MAX_WAIT_MS`].
pub fn clamp_wait_ms(ms: u32) -> u32 {
    ms.min(MAX_WAIT_MS)
}

/// One step of an event plan, as the X11 input layer posts it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// `mouse.move X Y`
    Move {
        /// Frame x in pixels.
        x: i32,
        /// Frame y in pixels.
        y: i32,
    },
    /// `mouse.down <button>`
    Down(Button),
    /// `mouse.up <button>`
    Up(Button),
    /// `scroll DX DY` (positive dy scrolls down, positive dx right).
    Scroll {
        /// Horizontal notches.
        dx: i32,
        /// Vertical notches.
        dy: i32,
    },
    /// `key.down <key>`
    KeyDown(String),
    /// `key.up <key>`
    KeyUp(String),
    /// `type "<text>"`
    Type(String),
    /// `wait MS`
    Wait(u32),
    /// `release_all`
    ReleaseAll,
    /// Not an input event, or a line this client does not understand.
    NotInput(String),
}

fn ints(rest: &str) -> Option<Vec<i32>> {
    rest.split_whitespace()
        .map(|t| t.parse::<i32>().ok())
        .collect()
}

/// Parse one canonical event-plan line.
pub fn parse_line(line: &str) -> Step {
    let line = line.trim();
    let (verb, rest) = match line.split_once(char::is_whitespace) {
        Some((verb, rest)) => (verb, rest.trim()),
        None => (line, ""),
    };
    match verb {
        "mouse.move" => match ints(rest).as_deref() {
            Some([x, y]) => Step::Move { x: *x, y: *y },
            _ => Step::NotInput(line.to_string()),
        },
        "mouse.down" => match Button::from_name(rest) {
            Some(button) => Step::Down(button),
            None => Step::NotInput(line.to_string()),
        },
        "mouse.up" => match Button::from_name(rest) {
            Some(button) => Step::Up(button),
            None => Step::NotInput(line.to_string()),
        },
        "scroll" => match ints(rest).as_deref() {
            Some([dx, dy]) => Step::Scroll { dx: *dx, dy: *dy },
            _ => Step::NotInput(line.to_string()),
        },
        "key.down" => {
            if rest.is_empty() {
                Step::NotInput(line.to_string())
            } else {
                Step::KeyDown(rest.to_string())
            }
        }
        "key.up" => {
            if rest.is_empty() {
                Step::NotInput(line.to_string())
            } else {
                Step::KeyUp(rest.to_string())
            }
        }
        "type" => Step::Type(unquote(rest)),
        "wait" => match rest.parse::<u32>() {
            Ok(ms) => Step::Wait(clamp_wait_ms(ms)),
            Err(_) => Step::NotInput(line.to_string()),
        },
        "release_all" => Step::ReleaseAll,
        _ => Step::NotInput(line.to_string()),
    }
}

/// Strip one layer of surrounding quotes and resolve `\n \t \" \' \\` —
/// the mirror of `opendive_core::commands::quote`.
pub fn unquote(text: &str) -> String {
    let s = text.trim();
    let Some(first) = s.chars().next() else {
        return String::new();
    };
    let quoted = (first == '"' || first == '\'') && s.chars().count() >= 2 && s.ends_with(first);
    if !quoted {
        return s.to_string();
    }
    let inner = &s[first.len_utf8()..s.len() - first.len_utf8()];
    let mut out = String::with_capacity(inner.len());
    let mut chars = inner.chars();
    while let Some(c) = chars.next() {
        if c != '\\' {
            out.push(c);
            continue;
        }
        match chars.next() {
            Some('n') => out.push('\n'),
            Some('t') => out.push('\t'),
            Some('"') => out.push('"'),
            Some('\'') => out.push('\''),
            Some('\\') => out.push('\\'),
            Some(other) => {
                out.push('\\');
                out.push(other);
            }
            None => out.push('\\'),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mouse_lines_become_move_and_button_steps() {
        assert_eq!(parse_line("mouse.move 10 20"), Step::Move { x: 10, y: 20 });
        assert_eq!(parse_line("mouse.down left"), Step::Down(Button::Left));
        assert_eq!(parse_line("mouse.up right"), Step::Up(Button::Right));
        assert_eq!(parse_line("mouse.down middle"), Step::Down(Button::Middle));
    }

    #[test]
    fn malformed_mouse_lines_are_not_input() {
        assert_eq!(
            parse_line("mouse.move 10"),
            Step::NotInput("mouse.move 10".into())
        );
        assert_eq!(
            parse_line("mouse.down purple"),
            Step::NotInput("mouse.down purple".into())
        );
    }

    #[test]
    fn scroll_and_wait_and_release_all_parse() {
        assert_eq!(parse_line("scroll 0 5"), Step::Scroll { dx: 0, dy: 5 });
        assert_eq!(parse_line("wait 250"), Step::Wait(250));
        assert_eq!(parse_line("wait -1"), Step::NotInput("wait -1".into()));
        assert_eq!(parse_line("wait 2000"), Step::Wait(MAX_WAIT_MS));
        assert_eq!(
            parse_line("wait 999999"),
            Step::Wait(MAX_WAIT_MS),
            "a wait longer than the cap is clamped"
        );
        assert_eq!(parse_line("wait 4294967295"), Step::Wait(MAX_WAIT_MS));
        assert_eq!(parse_line("release_all"), Step::ReleaseAll);
    }

    #[test]
    fn key_lines_keep_their_name() {
        assert_eq!(parse_line("key.down cmd"), Step::KeyDown("cmd".to_string()));
        assert_eq!(parse_line("key.up shift"), Step::KeyUp("shift".to_string()));
        assert_eq!(parse_line("key.down"), Step::NotInput("key.down".into()));
    }

    #[test]
    fn type_unquotes_with_escapes() {
        assert_eq!(parse_line("type \"a b\""), Step::Type("a b".into()));
        assert_eq!(
            parse_line("type \"say \\\"hi\\\"\\nnext\\tcol\""),
            Step::Type("say \"hi\"\nnext\tcol".into())
        );
        assert_eq!(parse_line("type hello"), Step::Type("hello".into()));
        assert_eq!(unquote("plain"), "plain");
        assert_eq!(unquote("'single'"), "single");
    }

    #[test]
    fn non_input_lines_are_marked_not_input() {
        assert_eq!(
            parse_line("say \"hi\""),
            Step::NotInput("say \"hi\"".into())
        );
        assert_eq!(parse_line("done"), Step::NotInput("done".into()));
        assert_eq!(
            parse_line("open \"Safari\""),
            Step::NotInput("open \"Safari\"".into())
        );
        assert_eq!(parse_line(""), Step::NotInput(String::new()));
    }

    #[test]
    fn button_numbers_follow_x11() {
        assert_eq!(Button::Left.x11_number(), 1);
        assert_eq!(Button::Middle.x11_number(), 2);
        assert_eq!(Button::Right.x11_number(), 3);
        assert_eq!(Button::from_name("RIGHT"), Some(Button::Right));
        assert_eq!(Button::from_name("nope"), None);
    }
}
