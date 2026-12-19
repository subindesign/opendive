//! The line-command grammar: one command per line, parsed as each newline arrives.
//!
//! ```text
//! move X Y                     click X Y [left|right|middle] [xN]     double X Y
//! drag X1 Y1 X2 Y2             scroll X Y DX DY                        type "text"
//! press KEY[+KEY]              hold KEY | hold mouse [left|right|middle]
//! release KEY | release mouse [left|right|middle] | release all        wait MS
//! open "app or folder"         say "short spoken reply"                done ["summary"]
//! point "one short mouse step"                      (hand it to the pointer lane)
//! point #N ["label"]           inspect X Y W H      copy X Y W H
//! task add "..." | task activate ID | task done ID
//! box #N ["label"]  circle #N ["label"]  step K #N ["label"]  answer #N "text"
//!                             (element-anchored drawings: the loop resolves #N)
//! ```
//!
//! Coordinates are frame pixels. With [`Space::Norm1000`] the model writes on a
//! 0–1000 grid over the frame; the numbers are validated on the grid and
//! converted to pixels before the command is returned.
//!
//! The parser is lenient about what models actually write — bullets,
//! numbering, backticks, commas between numbers, `click(10, 20)` and smart
//! quotes are accepted. Lines that do not start with a verb are prose
//! ([`Outcome::Ignored`]); a line that starts with a verb but is wrong is
//! [`Outcome::Rejected`] with a reason code. It never guesses.

use std::fmt;
use std::sync::LazyLock;

use regex::Regex;

use crate::keys::{normalize_key, parse_combo};

pub const MAX_TYPE_CHARS: usize = 2_000;
pub const MAX_WAIT_MS: u32 = 10_000;
pub const MAX_LABEL_CHARS: usize = 120;
pub const MAX_TEXT_CHARS: usize = 120;
pub const MAX_CARD_CHARS: usize = 600;
pub const MAX_ANSWER_CHARS: usize = 4_000;
pub const MAX_STROKE_POINTS: usize = 48;
pub const MAX_INK_MOVES: usize = 64;
/// `say` is a spoken sentence or two, not a paragraph.
pub const MAX_SAY_CHARS: usize = 600;
pub const MAX_OPEN_CHARS: usize = 200;
pub const MAX_DONE_CHARS: usize = 2_000;
/// `point "Click the Apply button"`: one short instruction for the pointer lane.
pub const MAX_POINT_CHARS: usize = 200;
/// `task add "..."`: the task title limit.
pub const MAX_TASK_CHARS: usize = 2_000;
/// `copy X Y W H`: smaller than this is a slip, not a picture.
pub const MIN_COPY_PX: u32 = 8;
/// The 0–1000 grid size for [`Space::Norm1000`].
pub const GRID: i32 = 1000;

/// Where the model writes its coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Space {
    /// Frame pixels (the grammar's native space).
    #[default]
    Pixels,
    /// A 0–1000 grid over the frame, converted to pixels on the way out.
    Norm1000,
}

/// The frame the model is looking at.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Frame {
    pub width: u32,
    pub height: u32,
}

/// What the parser needs to know beyond the line itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Options {
    /// The frame's pixel size. `None` means unknown: pixel bounds are not checked.
    pub frame: Option<Frame>,
    pub space: Space,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Button {
    Left,
    Right,
    Middle,
}

impl Button {
    pub fn as_str(self) -> &'static str {
        match self {
            Button::Left => "left",
            Button::Right => "right",
            Button::Middle => "middle",
        }
    }
}

/// What `hold` and `release` act on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    Key(String),
    Mouse(Button),
    All,
}

/// What a `task` line does: add a task, or activate / finish one by id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TaskOp {
    Add(String),
    Activate(u64),
    Done(u64),
}

/// The options a draw line carries after its geometry and text.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct DrawOptions {
    /// `@id` or `id=name`: replaces a drawing with the same id; `erase @id` removes it.
    pub id: Option<String>,
    /// A colour name or `#rrggbb[aa]`, lowercased.
    pub color: Option<String>,
    /// An SF Symbol name on labels, cards, steps and answers.
    pub icon: Option<String>,
    /// Stroke width in points (1–24).
    pub width: Option<u32>,
    /// Ink pace in points per second (50–4000).
    pub speed: Option<u32>,
    /// `straight`: an arrow without its curve.
    pub straight: bool,
    /// `keep`: stays until erased or cleared instead of fading.
    pub keep: bool,
}

impl DrawOptions {
    fn is_empty(&self) -> bool {
        self.id.is_none()
            && self.color.is_none()
            && self.icon.is_none()
            && self.width.is_none()
            && self.speed.is_none()
            && !self.straight
            && !self.keep
    }
}

/// One parsed command. Every verb and every argument is in the type.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Move {
        x: u32,
        y: u32,
    },
    Click {
        x: u32,
        y: u32,
        button: Button,
        count: u8,
        /// `click #N`: an accessibility element from the client's table. The
        /// loop resolves it to x, y before dispatch; x, y are 0 until then.
        element: Option<u32>,
    },
    Double {
        x: u32,
        y: u32,
    },
    Drag {
        x1: u32,
        y1: u32,
        x2: u32,
        y2: u32,
    },
    Scroll {
        x: u32,
        y: u32,
        dx: i32,
        dy: i32,
    },
    Type {
        text: String,
    },
    /// `type #N "text"`: focus accessibility element #N and type the text. The
    /// loop turns it into a click on the element and a type; no events until then.
    TypeElement {
        element: u32,
        text: String,
    },
    Press {
        keys: Vec<String>,
    },
    Hold {
        target: Target,
    },
    Release {
        target: Target,
    },
    Wait {
        ms: u32,
    },
    Open {
        text: String,
    },
    Say {
        text: String,
    },
    /// `point "Click the Search button"`: one short mouse step for the pointer
    /// lane (a small model does the mouse work and returns ordinary lines).
    Point {
        text: String,
    },
    Done {
        text: String,
    },
    /// `inspect X Y W H`: crop a region of the screenshot for a closer look.
    Inspect {
        x: u32,
        y: u32,
        w: u32,
        h: u32,
    },
    /// `copy X Y W H`: copy a region of the screenshot to the clipboard as a picture.
    Copy {
        x: u32,
        y: u32,
        w: u32,
        h: u32,
    },
    /// `task add "..."` | `task activate ID` | `task done ID`: the brain's task list.
    Task {
        op: TaskOp,
    },
    /// `point #N ["label"]`: show accessibility element #N. The loop resolves it
    /// to a `label X Y` draw on the element's centre.
    ElementPoint {
        element: u32,
        label: String,
    },
    Circle {
        x: u32,
        y: u32,
        r: u32,
        label: String,
        /// `circle #N`: an accessibility element from the client's table. The
        /// loop resolves it to a frame before dispatch; x, y, r are 0 until then.
        element: Option<u32>,
        opts: DrawOptions,
    },
    Arrow {
        x1: u32,
        y1: u32,
        x2: u32,
        y2: u32,
        label: String,
        element: Option<u32>,
        opts: DrawOptions,
    },
    Box {
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        label: String,
        element: Option<u32>,
        opts: DrawOptions,
    },
    Highlight {
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        label: String,
        element: Option<u32>,
        opts: DrawOptions,
    },
    Ellipse {
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        label: String,
        element: Option<u32>,
        opts: DrawOptions,
    },
    Line {
        x1: u32,
        y1: u32,
        x2: u32,
        y2: u32,
        opts: DrawOptions,
    },
    Stroke {
        pts: Vec<(u32, u32)>,
        opts: DrawOptions,
    },
    Step {
        n: u32,
        x: u32,
        y: u32,
        label: String,
        element: Option<u32>,
        opts: DrawOptions,
    },
    Label {
        x: u32,
        y: u32,
        text: String,
        element: Option<u32>,
        opts: DrawOptions,
    },
    Card {
        x: u32,
        y: u32,
        text: String,
        element: Option<u32>,
        opts: DrawOptions,
    },
    Text {
        x: u32,
        y: u32,
        text: String,
        opts: DrawOptions,
    },
    Pen {
        x: u32,
        y: u32,
        moves: Vec<(i32, i32)>,
        opts: DrawOptions,
    },
    Marker {
        x: u32,
        y: u32,
        moves: Vec<(i32, i32)>,
        opts: DrawOptions,
    },
    /// `erase @id` or `erase X Y W H`.
    Erase {
        id: Option<String>,
        rect: Option<(u32, u32, u32, u32)>,
    },
    /// The written answer card: `answer "text"`, `answer X Y "text"` (or `#N`).
    Answer {
        at: Option<(u32, u32)>,
        text: String,
        element: Option<u32>,
        opts: DrawOptions,
    },
    Clear,
}

impl Command {
    /// The verb, as the grammar spells it.
    pub fn verb(&self) -> &'static str {
        match self {
            Command::Move { .. } => "move",
            Command::Click { .. } => "click",
            Command::Double { .. } => "double",
            Command::Drag { .. } => "drag",
            Command::Scroll { .. } => "scroll",
            Command::Type { .. } | Command::TypeElement { .. } => "type",
            Command::Press { .. } => "press",
            Command::Hold { .. } => "hold",
            Command::Release { .. } => "release",
            Command::Wait { .. } => "wait",
            Command::Open { .. } => "open",
            Command::Say { .. } => "say",
            Command::Point { .. } | Command::ElementPoint { .. } => "point",
            Command::Done { .. } => "done",
            Command::Inspect { .. } => "inspect",
            Command::Copy { .. } => "copy",
            Command::Task { .. } => "task",
            Command::Circle { .. } => "circle",
            Command::Arrow { .. } => "arrow",
            Command::Box { .. } => "box",
            Command::Highlight { .. } => "highlight",
            Command::Ellipse { .. } => "ellipse",
            Command::Line { .. } => "line",
            Command::Stroke { .. } => "stroke",
            Command::Step { .. } => "step",
            Command::Label { .. } => "label",
            Command::Card { .. } => "card",
            Command::Text { .. } => "text",
            Command::Pen { .. } => "pen",
            Command::Marker { .. } => "marker",
            Command::Erase { .. } => "erase",
            Command::Answer { .. } => "answer",
            Command::Clear => "clear",
        }
    }

    /// The canonical line: parsing it again gives the same command.
    pub fn line(&self) -> String {
        match self {
            Command::Move { x, y } => format!("move {x} {y}"),
            Command::Click {
                x,
                y,
                button,
                count,
                element,
            } => {
                let mut s = match element {
                    Some(index) => format!("click #{index}"),
                    None => format!("click {x} {y}"),
                };
                if *button != Button::Left {
                    s.push(' ');
                    s.push_str(button.as_str());
                }
                if *count > 1 {
                    s.push_str(&format!(" x{count}"));
                }
                s
            }
            Command::Double { x, y } => format!("double {x} {y}"),
            Command::Drag { x1, y1, x2, y2 } => format!("drag {x1} {y1} {x2} {y2}"),
            Command::Scroll { x, y, dx, dy } => format!("scroll {x} {y} {dx} {dy}"),
            Command::Type { text } => format!("type {}", quote(text)),
            Command::TypeElement { element, text } => format!("type #{element} {}", quote(text)),
            Command::Press { keys } => format!("press {}", keys.join("+")),
            Command::Hold { target } => format!("hold {}", target_line(target)),
            Command::Release { target } => format!("release {}", target_line(target)),
            Command::Wait { ms } => format!("wait {ms}"),
            Command::Open { text } => format!("open {}", quote(text)),
            Command::Say { text } => format!("say {}", quote(text)),
            Command::Point { text } => format!("point {}", quote(text)),
            Command::Done { text } => {
                if text.is_empty() {
                    "done".to_string()
                } else {
                    format!("done {}", quote(text))
                }
            }
            Command::Inspect { x, y, w, h } => format!("inspect {x} {y} {w} {h}"),
            Command::Copy { x, y, w, h } => format!("copy {x} {y} {w} {h}"),
            Command::Task { op } => match op {
                TaskOp::Add(text) => format!("task add {}", quote(text)),
                TaskOp::Activate(id) => format!("task activate {id}"),
                TaskOp::Done(id) => format!("task done {id}"),
            },
            Command::ElementPoint { element, label } => {
                if label.is_empty() {
                    format!("point #{element}")
                } else {
                    format!("point #{element} {}", quote(label))
                }
            }
            Command::Circle {
                x,
                y,
                r,
                label,
                element,
                opts,
            } => {
                let base = match element {
                    Some(index) => format!("circle #{index}"),
                    None => format!("circle {x} {y} {r}"),
                };
                with_opts(with_label(base, label), opts)
            }
            Command::Arrow {
                x1,
                y1,
                x2,
                y2,
                label,
                element,
                opts,
            } => {
                let base = match element {
                    Some(index) => format!("arrow #{index}"),
                    None => format!("arrow {x1} {y1} {x2} {y2}"),
                };
                with_opts(with_label(base, label), opts)
            }
            Command::Box {
                x,
                y,
                w,
                h,
                label,
                element,
                opts,
            } => {
                let base = match element {
                    Some(index) => format!("box #{index}"),
                    None => format!("box {x} {y} {w} {h}"),
                };
                with_opts(with_label(base, label), opts)
            }
            Command::Highlight {
                x,
                y,
                w,
                h,
                label,
                element,
                opts,
            } => {
                let base = match element {
                    Some(index) => format!("highlight #{index}"),
                    None => format!("highlight {x} {y} {w} {h}"),
                };
                with_opts(with_label(base, label), opts)
            }
            Command::Ellipse {
                x,
                y,
                w,
                h,
                label,
                element,
                opts,
            } => {
                let base = match element {
                    Some(index) => format!("ellipse #{index}"),
                    None => format!("ellipse {x} {y} {w} {h}"),
                };
                with_opts(with_label(base, label), opts)
            }
            Command::Line {
                x1,
                y1,
                x2,
                y2,
                opts,
            } => with_opts(format!("line {x1} {y1} {x2} {y2}"), opts),
            Command::Stroke { pts, opts } => {
                let mut s = "stroke".to_string();
                for (x, y) in pts {
                    s.push_str(&format!(" {x} {y}"));
                }
                with_opts(s, opts)
            }
            Command::Step {
                n,
                x,
                y,
                label,
                element,
                opts,
            } => {
                let base = match element {
                    Some(index) => format!("step {n} #{index}"),
                    None => format!("step {n} {x} {y}"),
                };
                with_opts(with_label(base, label), opts)
            }
            Command::Label {
                x,
                y,
                text,
                element,
                opts,
            } => {
                let base = match element {
                    Some(index) => format!("label #{index} {}", quote(text)),
                    None => format!("label {x} {y} {}", quote(text)),
                };
                with_opts(base, opts)
            }
            Command::Card {
                x,
                y,
                text,
                element,
                opts,
            } => {
                let base = match element {
                    Some(index) => format!("card #{index} {}", quote(text)),
                    None => format!("card {x} {y} {}", quote(text)),
                };
                with_opts(base, opts)
            }
            Command::Text { x, y, text, opts } => {
                with_opts(format!("text {x} {y} {}", quote(text)), opts)
            }
            Command::Pen { x, y, moves, opts } => {
                let mut s = format!("pen {x} {y}");
                for (dx, dy) in moves {
                    s.push_str(&format!(" {dx} {dy}"));
                }
                with_opts(s, opts)
            }
            Command::Marker { x, y, moves, opts } => {
                let mut s = format!("marker {x} {y}");
                for (dx, dy) in moves {
                    s.push_str(&format!(" {dx} {dy}"));
                }
                with_opts(s, opts)
            }
            Command::Erase { id, rect } => match (id, rect) {
                (Some(id), _) => format!("erase @{id}"),
                (None, Some((x, y, w, h))) => format!("erase {x} {y} {w} {h}"),
                (None, None) => "erase".to_string(),
            },
            Command::Answer {
                at,
                text,
                element,
                opts,
            } => {
                let base = match element {
                    Some(index) => format!("answer #{index} {}", quote(text)),
                    None => match at {
                        Some((x, y)) => format!("answer {x} {y} {}", quote(text)),
                        None => format!("answer {}", quote(text)),
                    },
                };
                with_opts(base, opts)
            }
            Command::Clear => "clear".to_string(),
        }
    }
}

/// Append draw options in canonical order.
fn with_opts(base: String, opts: &DrawOptions) -> String {
    let mut s = base;
    if let Some(id) = &opts.id {
        s.push_str(&format!(" @{id}"));
    }
    if let Some(color) = &opts.color {
        s.push_str(&format!(" color={color}"));
    }
    if let Some(icon) = &opts.icon {
        s.push_str(&format!(" icon={icon}"));
    }
    if let Some(width) = opts.width {
        s.push_str(&format!(" width={width}"));
    }
    if let Some(speed) = opts.speed {
        s.push_str(&format!(" speed={speed}"));
    }
    if opts.straight {
        s.push_str(" straight");
    }
    if opts.keep {
        s.push_str(" keep");
    }
    s
}

fn target_line(target: &Target) -> String {
    match target {
        Target::Key(key) => key.clone(),
        Target::Mouse(button) => format!("mouse {}", button.as_str()),
        Target::All => "all".to_string(),
    }
}

/// Why a line was rejected. Codes are stable; messages are for the model's log.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorCode {
    NeedsCoords,
    MissingArg,
    MissingText,
    OutOfBounds,
    UnknownOption,
    UnknownKey,
    UnterminatedQuote,
    TooLong,
    BadValue,
}

impl ErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            ErrorCode::NeedsCoords => "needs_coords",
            ErrorCode::MissingArg => "missing_arg",
            ErrorCode::MissingText => "missing_text",
            ErrorCode::OutOfBounds => "out_of_bounds",
            ErrorCode::UnknownOption => "unknown_option",
            ErrorCode::UnknownKey => "unknown_key",
            ErrorCode::UnterminatedQuote => "unterminated_quote",
            ErrorCode::TooLong => "too_long",
            ErrorCode::BadValue => "bad_value",
        }
    }
}

/// A malformed command line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rejected {
    pub raw: String,
    pub code: ErrorCode,
    pub message: String,
}

/// What one line turned out to be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    Command(Command),
    Rejected(Rejected),
    /// Prose, a comment or a blank line: nothing to run.
    Ignored(String),
}

/// A parser that cannot do its job (a setup mistake, not a bad line).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConfigError {
    Norm1000NeedsFrame,
}

impl fmt::Display for ConfigError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ConfigError::Norm1000NeedsFrame => {
                write!(f, "norm1000 needs the frame width and height")
            }
        }
    }
}

impl std::error::Error for ConfigError {}

const VERBS: &[&str] = &[
    "move",
    "click",
    "double",
    "drag",
    "scroll",
    "type",
    "press",
    "hold",
    "release",
    "wait",
    "open",
    "say",
    "point",
    "done",
    "inspect",
    "copy",
    "task",
    "circle",
    "arrow",
    "box",
    "highlight",
    "ellipse",
    "line",
    "stroke",
    "step",
    "label",
    "card",
    "text",
    "pen",
    "marker",
    "erase",
    "answer",
    "clear",
];

fn alias(verb: &str) -> &str {
    match verb {
        "doubleclick" | "double_click" | "dblclick" => "double",
        "rightclick" | "right_click" => "click",
        "mouse_move" | "hover" => "move",
        "key" | "hotkey" | "keypress" => "press",
        "sleep" => "wait",
        "finish" => "done",
        "write" => "type",
        // element-first spellings: the same commands as `click #N` / `type #N "…"`
        "el_press" | "el_click" | "el_focus" => "click",
        "el_type" => "type",
        // Element-first drawing names and `point #N`.
        "el_point" => "point",
        "el_box" => "box",
        "el_highlight" => "highlight",
        "el_circle" => "circle",
        "el_ellipse" => "ellipse",
        "el_arrow" => "arrow",
        "el_step" => "step",
        "el_label" => "label",
        "el_card" => "card",
        "el_answer" => "answer",
        // `point_at X Y "label"` takes the same arguments as `label`.
        "point_at" => "label",
        // Drawing aliases.
        "rect" | "rectangle" => "box",
        "oval" => "ellipse",
        "polyline" => "stroke",
        "highlighter" => "marker",
        "badge" => "step",
        "eraser" => "erase",
        "callout" => "card",
        other => other,
    }
}

fn is_verb_word(word: &str) -> bool {
    VERBS.contains(&alias(&word.to_ascii_lowercase()))
}

/// Double-quote text so that [`unquote`] (and the canonical line) read it back.
pub fn quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for c in text.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            other => out.push(other),
        }
    }
    out.push('"');
    out
}

/// Strip one layer of surrounding quotes and resolve `\n \t \" \' \\`.
fn unquote(text: &str) -> String {
    let s = text.trim();
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return String::new();
    };
    let quoted = (first == '"' || first == '\'') && s.chars().count() >= 2 && s.ends_with(first);
    if !quoted {
        return s.to_string();
    }
    let inner: String = chars.collect();
    let inner = &inner[..inner.len() - first.len_utf8()];
    let mut out = String::with_capacity(inner.len());
    let mut it = inner.chars();
    while let Some(c) = it.next() {
        if c == '\\' {
            match it.next() {
                Some('n') => out.push('\n'),
                Some('t') => out.push('\t'),
                Some(q) if q == '"' || q == '\'' || q == '\\' => out.push(q),
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            }
        } else {
            out.push(c);
        }
    }
    out
}

/// True when the text opens a quote that never closes (a cut-off line).
fn unterminated_quote(text: &str) -> bool {
    let s = text.trim();
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if first != '"' && first != '\'' {
        return false;
    }
    let mut escaped = false;
    for c in chars {
        if escaped {
            escaped = false;
            continue;
        }
        if c == '\\' {
            escaped = true;
            continue;
        }
        if c == first {
            return false;
        }
    }
    true
}

fn is_control_free(s: &str) -> bool {
    s.chars().all(|c| !c.is_control())
}

/// Lenient clean-up of what the model wrote, before the strict parse.
fn clean(line: &str) -> String {
    let mut s: String = line
        .chars()
        .map(|c| match c {
            '“' | '”' | '„' => '"',
            '‘' | '’' => '\'',
            other => other,
        })
        .collect();
    s = s.trim().to_string();
    s = strip_marker(&s);
    s = s.trim_end_matches('`').trim().to_string();
    // click(10, 20)  /  click(10, 20);  ->  click 10, 20
    if let Some(open) = s.find('(') {
        let verb = &s[..open];
        let ok_verb = !verb.is_empty() && verb.chars().all(|c| c.is_ascii_alphabetic() || c == '_');
        let end = if s.ends_with(");") {
            Some(s.len() - 2)
        } else if s.ends_with(')') {
            Some(s.len() - 1)
        } else {
            None
        };
        if let (true, Some(end)) = (ok_verb, end) {
            s = format!("{} {}", verb, s[open + 1..end].trim());
        }
    }
    s
}

/// Strip leading list markers and backticks a model puts before a command.
fn strip_marker(s: &str) -> String {
    let t = s.trim_start().trim_start_matches('`').trim_start();
    match bullet_rest(t) {
        Some(rest) => rest.trim().to_string(),
        None => t.to_string(),
    }
}

fn bullet_rest(s: &str) -> Option<&str> {
    let first = s.chars().next()?;
    if matches!(first, '-' | '*' | '•' | '>') {
        let rest = &s[first.len_utf8()..];
        return if rest.starts_with(char::is_whitespace) {
            Some(rest)
        } else {
            None
        };
    }
    if first.is_ascii_digit() {
        let bytes = s.as_bytes();
        let mut i = 0;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        let rest = &s[i..];
        if rest.starts_with('.') || rest.starts_with(')') {
            let after = &rest[1..];
            if after.starts_with(char::is_whitespace) {
                return Some(after);
            }
        }
    }
    None
}

/// Split `<verb><rest>`. A verb is an ASCII letter/underscore word; a word
/// followed by another letter or digit (`click5`) is not a verb.
fn split_verb(s: &str) -> Option<(&str, &str)> {
    let end = s
        .find(|c: char| !(c.is_ascii_alphabetic() || c == '_'))
        .unwrap_or(s.len());
    if end == 0 {
        return None;
    }
    if let Some(next) = s[end..].chars().next()
        && next.is_ascii_alphanumeric()
    {
        return None;
    }
    Some((&s[..end], &s[end..]))
}

fn tokens(rest: &str) -> Vec<&str> {
    rest.split(|c: char| c.is_whitespace() || c == ',')
        .filter(|t| !t.is_empty())
        .collect()
}

/// `#N` (1..=999): an accessibility element index from the client's table.
fn element_ref(token: &str) -> Option<u32> {
    let digits = token.strip_prefix('#')?;
    let n: u32 = digits.parse().ok()?;
    (1..=999).contains(&n).then_some(n)
}

/// Any `#<digits>` token, in range or not: an out-of-range id is rejected by
/// the line parser instead of being read as prose.
fn is_element_token(token: &str) -> bool {
    token
        .strip_prefix('#')
        .is_some_and(|rest| !rest.is_empty() && rest.bytes().all(|b| b.is_ascii_digit()))
}

fn with_label(base: String, label: &str) -> String {
    if label.is_empty() {
        base
    } else {
        format!("{base} {}", quote(label))
    }
}

const DRAW_COLORS: &[&str] = &[
    "red", "orange", "yellow", "green", "mint", "teal", "cyan", "blue", "indigo", "purple", "pink",
    "brown", "gray", "white", "black",
];
const DRAW_WIDTH_VERBS: &[&str] = &[
    "line",
    "arrow",
    "stroke",
    "pen",
    "marker",
    "box",
    "highlight",
    "circle",
    "ellipse",
];
const DRAW_ICON_VERBS: &[&str] = &["label", "card", "step", "answer"];
const DRAW_PACED_VERBS: &[&str] = &["stroke", "pen", "marker"];
const DRAW_LABELED_VERBS: &[&str] = &["box", "highlight", "circle", "ellipse", "arrow", "step"];
const DRAW_NEEDS_TEXT_VERBS: &[&str] = &["label", "card", "text", "answer"];
const DRAW_ELEMENT_SHAPES: &[&str] = &[
    "box",
    "highlight",
    "circle",
    "ellipse",
    "arrow",
    "step",
    "label",
    "card",
    "answer",
];
const DRAW_WIDTH_MAX: i32 = 24;
const DRAW_STEP_MAX: i32 = 99;
const DRAW_MIN_SPEED: i32 = 50;
const DRAW_MAX_SPEED: i32 = 4000;
const DRAW_MIN_ALPHA: u32 = 0x40;

#[derive(Debug, Clone)]
struct InkToken {
    raw: String,
    quoted: bool,
}

/// Split on spaces and commas outside quotes. A quote
/// that never closes is an error.
fn ink_tokens(rest: &str) -> Result<Vec<InkToken>, ()> {
    let chars: Vec<char> = rest.chars().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        while i < chars.len() && (chars[i].is_whitespace() || chars[i] == ',') {
            i += 1;
        }
        if i >= chars.len() {
            break;
        }
        if chars[i] == '"' || chars[i] == '\'' {
            let quote = chars[i];
            let start = i;
            i += 1;
            let mut closed = false;
            while i < chars.len() {
                if chars[i] == '\\' {
                    i = (i + 2).min(chars.len());
                    continue;
                }
                if chars[i] == quote {
                    closed = true;
                    i += 1;
                    break;
                }
                i += 1;
            }
            if !closed {
                return Err(());
            }
            let raw: String = chars[start..i].iter().collect();
            out.push(InkToken { raw, quoted: true });
        } else {
            let start = i;
            while i < chars.len()
                && !chars[i].is_whitespace()
                && chars[i] != ','
                && chars[i] != '"'
                && chars[i] != '\''
            {
                i += 1;
            }
            let raw: String = chars[start..i].iter().collect();
            out.push(InkToken { raw, quoted: false });
        }
    }
    Ok(out)
}

fn valid_draw_id(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 24
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

fn valid_draw_icon(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 48
        && value
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.')
}

fn parse_draw_color(c: &str) -> Result<String, (ErrorCode, String)> {
    let lower = c.to_ascii_lowercase();
    if DRAW_COLORS.contains(&lower.as_str()) {
        return Ok(lower);
    }
    if let Some(hex) = c.strip_prefix('#')
        && (hex.len() == 6 || hex.len() == 8)
        && hex.bytes().all(|b| b.is_ascii_hexdigit())
    {
        if hex.len() == 8 {
            let alpha = u32::from_str_radix(&hex[6..], 16).unwrap_or(0);
            if alpha < DRAW_MIN_ALPHA {
                return Err((
                    ErrorCode::BadValue,
                    format!(
                        "color {c:?} is nearly invisible: alpha at least {:02x}",
                        DRAW_MIN_ALPHA
                    ),
                ));
            }
        }
        return Ok(lower);
    }
    Err((
        ErrorCode::BadValue,
        format!(
            "unknown color {c:?}: use a name (red, orange, yellow, green, blue, purple...) or #RRGGBB"
        ),
    ))
}

/// Options after the geometry and text, in any order.
fn parse_draw_options(verb: &str, toks: &[InkToken]) -> Result<DrawOptions, (ErrorCode, String)> {
    let mut out = DrawOptions::default();
    for t in toks {
        let s = t.raw.as_str();
        if t.quoted {
            return Err((
                ErrorCode::UnknownOption,
                format!("unknown {verb} option {s:?}"),
            ));
        }
        if let Some(name) = s.strip_prefix('@') {
            if !valid_draw_id(name) {
                return Err((
                    ErrorCode::BadValue,
                    format!("bad id {s:?}: 1-24 letters, digits, - or _"),
                ));
            }
            out.id = Some(name.to_string());
            continue;
        }
        let (key_raw, eq, value) = match s.find('=') {
            Some(pos) => (&s[..pos], true, &s[pos + 1..]),
            None => (s, false, ""),
        };
        let key = key_raw.to_ascii_lowercase();
        if key == "id" && eq {
            if !valid_draw_id(value) {
                return Err((
                    ErrorCode::BadValue,
                    format!("bad id {s:?}: 1-24 letters, digits, - or _"),
                ));
            }
            out.id = Some(value.to_string());
        } else if key == "keep" && !eq {
            out.keep = true;
        } else if key == "straight" && !eq && verb == "arrow" {
            out.straight = true;
        } else if ((key == "color" || key == "colour") && eq)
            || (!eq && DRAW_COLORS.contains(&key.as_str()))
        {
            let c = if eq { value } else { key.as_str() };
            out.color = Some(parse_draw_color(c)?);
        } else if key == "icon" && eq && DRAW_ICON_VERBS.contains(&verb) {
            if !valid_draw_icon(value) {
                return Err((
                    ErrorCode::BadValue,
                    format!("bad icon {value:?}: an SF Symbol name like star.fill"),
                ));
            }
            if value == "apple.logo" || value == "applelogo" {
                return Err((
                    ErrorCode::BadValue,
                    format!(
                        "icon {value:?} is not allowed: a drawing never wears the system's marks"
                    ),
                ));
            }
            out.icon = Some(value.to_string());
        } else if key == "width" && eq && DRAW_WIDTH_VERBS.contains(&verb) {
            match parse_int(value) {
                Some(w) if (1..=DRAW_WIDTH_MAX).contains(&w) => out.width = Some(w as u32),
                _ => {
                    return Err((
                        ErrorCode::BadValue,
                        format!("width must be 1-{DRAW_WIDTH_MAX}"),
                    ));
                }
            }
        } else if key == "speed" && eq && DRAW_PACED_VERBS.contains(&verb) {
            let preset = match value.to_ascii_lowercase().as_str() {
                "slow" => Some(300),
                "normal" => Some(700),
                "fast" => Some(1600),
                _ => parse_int(value),
            };
            match preset {
                Some(s) if (DRAW_MIN_SPEED..=DRAW_MAX_SPEED).contains(&s) => {
                    out.speed = Some(s as u32);
                }
                _ => {
                    return Err((
                        ErrorCode::BadValue,
                        format!(
                            "speed must be slow, normal, fast or {DRAW_MIN_SPEED}-{DRAW_MAX_SPEED}"
                        ),
                    ));
                }
            }
        } else {
            return Err((
                ErrorCode::UnknownOption,
                format!("unknown {verb} option {s:?}"),
            ));
        }
    }
    Ok(out)
}

/// Draw text that asks the user for a credential: never ask on screen.
fn asks_for_secret(text: &str) -> bool {
    static RE: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
            r"(?i)\b(?:enter|type|give|send|share|tell|provide|paste|input|write|re-?enter|confirm|submit|say|read out|what(?:'s| is))\b[^.\n]{0,30}?\b(?:password|passcode|passphrase|pin|(?:verification|security|one[- ]time|2fa|login|sms|authentication) code)s?\b",
        )
        .expect("valid secret-asking regex")
    });
    RE.is_match(text)
}

/// Markdown links and autolinks in cards/answers become plain text.
fn strip_links(text: &str) -> String {
    static MD_LINK: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"\[([^\]\n]*)\]\(([^)\n]*)\)").expect("valid link regex"));
    static AUTOLINK: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"<([a-zA-Z][a-zA-Z0-9+.-]*:[^>\s]*)>").expect("valid autolink regex")
    });
    let plain = MD_LINK.replace_all(text, "$1");
    AUTOLINK.replace_all(&plain, "$1").into_owned()
}

fn draw_text(raw: &str, verb: &str) -> Result<String, (ErrorCode, String)> {
    let mut text = unquote(raw);
    if verb == "card" || verb == "answer" {
        let limit = if verb == "card" {
            MAX_CARD_CHARS
        } else {
            MAX_ANSWER_CHARS
        };
        text = text.trim().to_string();
        if text.is_empty() {
            return Err((ErrorCode::MissingText, format!("{verb} needs text")));
        }
        if text.chars().count() > limit {
            return Err((
                ErrorCode::TooLong,
                format!("{verb} text longer than {limit} chars"),
            ));
        }
        if text
            .chars()
            .any(|c| c.is_control() && c != '\n' && c != '\t')
        {
            return Err((
                ErrorCode::BadValue,
                format!("{verb} text has control characters"),
            ));
        }
        text = strip_links(&text);
    } else {
        text = text.split_whitespace().collect::<Vec<_>>().join(" ");
        let limit = if verb == "text" {
            MAX_TEXT_CHARS
        } else {
            MAX_LABEL_CHARS
        };
        if DRAW_NEEDS_TEXT_VERBS.contains(&verb) && text.is_empty() {
            return Err((ErrorCode::MissingText, format!("{verb} needs text")));
        }
        if text.chars().count() > limit {
            return Err((
                ErrorCode::TooLong,
                format!("{verb} text longer than {limit} chars"),
            ));
        }
        if text.chars().any(|c| c.is_control()) {
            return Err((
                ErrorCode::BadValue,
                format!("{verb} text must be 1-{limit} printable chars on one line"),
            ));
        }
    }
    if asks_for_secret(&text) {
        return Err((
            ErrorCode::BadValue,
            format!(
                "{verb} text asks for a password or code: OpenDive never asks for one on screen"
            ),
        ));
    }
    Ok(text)
}

/// `-?\d+(\.\d+)?`, rounded to an `i32`; `None` for anything else.
fn parse_int(token: &str) -> Option<i32> {
    let body = token.strip_prefix('-').unwrap_or(token);
    if body.is_empty() {
        return None;
    }
    let mut parts = body.split('.');
    let whole = parts.next()?;
    if whole.is_empty() || !whole.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if let Some(frac) = parts.next()
        && (frac.is_empty() || !frac.bytes().all(|b| b.is_ascii_digit()))
    {
        return None;
    }
    if parts.next().is_some() {
        return None;
    }
    let v: f64 = token.parse().ok()?;
    if !v.is_finite() {
        return None;
    }
    let r = v.round();
    if !(-2_147_483_648.0..=2_147_483_647.0).contains(&r) {
        return None;
    }
    Some(r as i32)
}

fn nums(tokens: &[&str], n: usize) -> Option<Vec<i32>> {
    if tokens.len() < n {
        return None;
    }
    let mut out = Vec::with_capacity(n);
    for t in tokens.iter().take(n) {
        out.push(parse_int(t)?);
    }
    Some(out)
}

/// 0–1000 grid → `0..size` pixels, the same rule Gemini computer use uses.
pub fn grid_to_px(value: i32, size: u32) -> u32 {
    let v = value.clamp(0, GRID - 1) as u64;
    let s = size as u64;
    ((v * s) / GRID as u64).min(s.saturating_sub(1)) as u32
}

/// A width or height on the 0–1000 grid in pixels, at least 1.
pub fn grid_len_to_px(value: i32, size: u32) -> u32 {
    let v = value.clamp(0, GRID) as f64;
    let px = (v * size as f64 / GRID as f64).round() as u32;
    px.max(1)
}

fn to_px(x: i32, y: i32, opts: Options) -> Result<(u32, u32), (ErrorCode, String)> {
    match opts.space {
        Space::Norm1000 => {
            let Some(frame) = opts.frame else {
                return Err((
                    ErrorCode::BadValue,
                    "norm1000 needs the frame size".to_string(),
                ));
            };
            if !(0..=GRID).contains(&x) || !(0..=GRID).contains(&y) {
                return Err((
                    ErrorCode::OutOfBounds,
                    format!("point {x},{y} outside the 0-1000 grid"),
                ));
            }
            Ok((grid_to_px(x, frame.width), grid_to_px(y, frame.height)))
        }
        Space::Pixels => {
            if x < 0 || y < 0 {
                return Err((ErrorCode::OutOfBounds, format!("point {x},{y} is negative")));
            }
            if let Some(frame) = opts.frame
                && (x as u32 >= frame.width || y as u32 >= frame.height)
            {
                return Err((
                    ErrorCode::OutOfBounds,
                    format!(
                        "point {x},{y} outside the {}x{} frame",
                        frame.width, frame.height
                    ),
                ));
            }
            Ok((x as u32, y as u32))
        }
    }
}

/// Parse one shape, ink or answer card per line with optional style arguments.
fn parse_draw(verb: &str, raw: &str, rest: &str, capitalised: bool, opts: Options) -> Outcome {
    let bad = |code: ErrorCode, msg: String| -> Outcome {
        if capitalised {
            Outcome::Ignored(raw.to_string())
        } else {
            rejected(raw, code, msg)
        }
    };
    if verb == "clear" {
        return if rest.trim().is_empty() {
            Outcome::Command(Command::Clear)
        } else {
            Outcome::Ignored(raw.to_string())
        };
    }
    let mut toks = match ink_tokens(rest) {
        Ok(t) => t,
        Err(()) => {
            return bad(
                ErrorCode::UnterminatedQuote,
                "unterminated quoted string".to_string(),
            );
        }
    };
    if verb == "answer"
        && let Some(first) = toks.first_mut()
        && !first.quoted
        && first.raw.starts_with(':')
    {
        first.raw.remove(0);
        if first.raw.is_empty() {
            toks.remove(0);
        }
    }
    let first_raw = toks.first().map(|t| t.raw.as_str()).unwrap_or("");
    let first_quoted = toks.first().is_some_and(|t| t.quoted);
    let starts = !first_raw.is_empty()
        && (parse_int(first_raw).is_some()
            || (!first_quoted && is_element_token(first_raw))
            || first_quoted
            || (verb == "erase" && !first_quoted && first_raw.starts_with('@')));
    let mut answer_prose = false;
    if verb == "answer" && !toks.is_empty() && !starts && !capitalised {
        let body = rest.trim_start_matches(':').trim().replace('"', "\\\"");
        toks = vec![InkToken {
            raw: format!("\"{body}\""),
            quoted: true,
        }];
        answer_prose = true;
    }
    if !starts && !answer_prose {
        return Outcome::Ignored(raw.to_string());
    }

    let mut i = 0;
    let mut step_n: Option<u32> = None;
    if verb == "step" {
        let Some(k) = parse_int(&toks[0].raw) else {
            return bad(
                ErrorCode::NeedsCoords,
                "step needs K X Y or K #N".to_string(),
            );
        };
        if !(1..=DRAW_STEP_MAX).contains(&k) {
            return bad(
                ErrorCode::BadValue,
                format!("step number must be 1-{DRAW_STEP_MAX}"),
            );
        }
        step_n = Some(k as u32);
        i = 1;
    }
    let mut element: Option<u32> = None;
    if i < toks.len() && !toks[i].quoted && toks[i].raw.starts_with('#') {
        let Some(index) = element_ref(&toks[i].raw) else {
            return bad(
                ErrorCode::BadValue,
                format!("bad element id {:?}: #1-#999", toks[i].raw),
            );
        };
        if !DRAW_ELEMENT_SHAPES.contains(&verb) {
            return bad(
                ErrorCode::BadValue,
                format!("{verb} takes coordinates, not #N"),
            );
        }
        element = Some(index);
        i += 1;
    }
    let mut nums: Vec<i32> = Vec::new();
    if element.is_none() {
        while i < toks.len() && !toks[i].quoted {
            let Some(v) = parse_int(&toks[i].raw) else {
                break;
            };
            nums.push(v);
            i += 1;
        }
    }
    let mut text: Option<String> = None;
    if i < toks.len() && toks[i].quoted {
        text = match draw_text(&toks[i].raw, verb) {
            Ok(t) => Some(t),
            Err((code, msg)) => return bad(code, msg),
        };
        if !DRAW_LABELED_VERBS.contains(&verb) && !DRAW_NEEDS_TEXT_VERBS.contains(&verb) {
            return bad(ErrorCode::BadValue, format!("{verb} takes no text"));
        }
        i += 1;
    }
    let draw_opts = match parse_draw_options(verb, &toks[i..]) {
        Ok(o) => o,
        Err((code, msg)) => return bad(code, msg),
    };
    if DRAW_NEEDS_TEXT_VERBS.contains(&verb) && text.is_none() {
        let need = match verb {
            "label" => "label needs X Y \"text\" or #N \"text\"",
            "card" => "card needs X Y \"text\" or #N \"text\"",
            "text" => "text needs X Y \"text\"",
            _ => "answer needs \"text\" (answer \"...\", answer #N \"...\", answer X Y \"...\")",
        };
        return bad(ErrorCode::MissingText, need.to_string());
    }

    match verb {
        "box" | "highlight" | "ellipse" => {
            let (x, y, w, h) = if element.is_some() {
                (0, 0, 0, 0)
            } else {
                if nums.len() != 4 {
                    return bad(
                        ErrorCode::NeedsCoords,
                        format!("{verb} needs X Y W H or #N"),
                    );
                }
                match parse_draw_rect(verb, &nums, opts) {
                    Ok(r) => r,
                    Err((code, msg)) => return bad(code, msg),
                }
            };
            let label = text.unwrap_or_default();
            Outcome::Command(match verb {
                "box" => Command::Box {
                    x,
                    y,
                    w,
                    h,
                    label,
                    element,
                    opts: draw_opts,
                },
                "highlight" => Command::Highlight {
                    x,
                    y,
                    w,
                    h,
                    label,
                    element,
                    opts: draw_opts,
                },
                _ => Command::Ellipse {
                    x,
                    y,
                    w,
                    h,
                    label,
                    element,
                    opts: draw_opts,
                },
            })
        }
        "circle" => {
            let (x, y, r) = if element.is_some() {
                (0, 0, 0)
            } else {
                if nums.len() != 3 {
                    return bad(ErrorCode::NeedsCoords, "circle needs X Y R".to_string());
                }
                let (x, y) = match to_px(nums[0], nums[1], opts) {
                    Ok(p) => p,
                    Err((code, msg)) => return bad(code, msg),
                };
                if nums[2] <= 0 {
                    return bad(
                        ErrorCode::BadValue,
                        "circle needs a positive radius".to_string(),
                    );
                }
                let r = match opts.space {
                    Space::Norm1000 => {
                        if nums[2] as i64 > (GRID + 1) as i64 {
                            return bad(
                                ErrorCode::OutOfBounds,
                                "circle R larger than the screenshot".to_string(),
                            );
                        }
                        let Some(frame) = opts.frame else {
                            return bad(
                                ErrorCode::BadValue,
                                "norm1000 needs the frame size".to_string(),
                            );
                        };
                        let mean =
                            ((frame.width + frame.height) as f64 / 2.0).round_ties_even() as u32;
                        grid_len_to_px(nums[2], mean)
                    }
                    Space::Pixels => {
                        if let Some(frame) = opts.frame
                            && nums[2] as u32 > frame.width.max(frame.height)
                        {
                            return bad(
                                ErrorCode::OutOfBounds,
                                "circle R larger than the screenshot".to_string(),
                            );
                        }
                        nums[2] as u32
                    }
                };
                (x, y, r)
            };
            Outcome::Command(Command::Circle {
                x,
                y,
                r,
                label: text.unwrap_or_default(),
                element,
                opts: draw_opts,
            })
        }
        "line" | "arrow" => {
            if element.is_some() {
                Outcome::Command(Command::Arrow {
                    x1: 0,
                    y1: 0,
                    x2: 0,
                    y2: 0,
                    label: text.unwrap_or_default(),
                    element,
                    opts: draw_opts,
                })
            } else {
                if nums.len() != 4 {
                    return bad(ErrorCode::NeedsCoords, format!("{verb} needs X1 Y1 X2 Y2"));
                }
                let (x1, y1) = match to_px(nums[0], nums[1], opts) {
                    Ok(p) => p,
                    Err((code, msg)) => return bad(code, msg),
                };
                let (x2, y2) = match to_px(nums[2], nums[3], opts) {
                    Ok(p) => p,
                    Err((code, msg)) => return bad(code, msg),
                };
                if (x1, y1) == (x2, y2) {
                    return bad(
                        ErrorCode::BadValue,
                        format!("{verb} needs two different points"),
                    );
                }
                Outcome::Command(if verb == "line" {
                    Command::Line {
                        x1,
                        y1,
                        x2,
                        y2,
                        opts: draw_opts,
                    }
                } else {
                    Command::Arrow {
                        x1,
                        y1,
                        x2,
                        y2,
                        label: text.unwrap_or_default(),
                        element: None,
                        opts: draw_opts,
                    }
                })
            }
        }
        "stroke" => {
            let n = nums.len();
            if !n.is_multiple_of(2) || !(4..=2 * MAX_STROKE_POINTS).contains(&n) {
                return bad(
                    ErrorCode::NeedsCoords,
                    format!("stroke needs 2-{MAX_STROKE_POINTS} points: X1 Y1 X2 Y2 ..."),
                );
            }
            let mut pts = Vec::with_capacity(n / 2);
            for pair in nums.as_chunks::<2>().0 {
                match to_px(pair[0], pair[1], opts) {
                    Ok(p) => pts.push(p),
                    Err((code, msg)) => return bad(code, msg),
                }
            }
            Outcome::Command(Command::Stroke {
                pts,
                opts: draw_opts,
            })
        }
        "pen" | "marker" => {
            let n = nums.len();
            if !n.is_multiple_of(2) || !(4..=2 + 2 * MAX_INK_MOVES).contains(&n) {
                return bad(
                    ErrorCode::NeedsCoords,
                    format!("{verb} needs X Y then 1-{MAX_INK_MOVES} moves DX DY"),
                );
            }
            let (sx, sy) = match to_px(nums[0], nums[1], opts) {
                Ok(p) => p,
                Err((code, msg)) => return bad(code, msg),
            };
            let mut moves: Vec<(i32, i32)> = Vec::with_capacity((n - 2) / 2);
            match opts.space {
                Space::Norm1000 => {
                    let Some(frame) = opts.frame else {
                        return bad(
                            ErrorCode::BadValue,
                            "norm1000 needs the frame size".to_string(),
                        );
                    };
                    let mut gx = nums[0] as i64;
                    let mut gy = nums[1] as i64;
                    let mut px = sx as i64;
                    let mut py = sy as i64;
                    for pair in nums[2..].as_chunks::<2>().0 {
                        gx += pair[0] as i64;
                        gy += pair[1] as i64;
                        if !(0..=GRID as i64).contains(&gx) || !(0..=GRID as i64).contains(&gy) {
                            return bad(
                                ErrorCode::OutOfBounds,
                                format!("{verb} runs outside screenshot at {gx},{gy}"),
                            );
                        }
                        let nx = grid_to_px(gx as i32, frame.width) as i64;
                        let ny = grid_to_px(gy as i32, frame.height) as i64;
                        moves.push(((nx - px) as i32, (ny - py) as i32));
                        px = nx;
                        py = ny;
                    }
                    if moves.iter().all(|&(dx, dy)| dx == 0 && dy == 0) {
                        return bad(
                            ErrorCode::BadValue,
                            format!("{verb} needs a path longer than one pixel"),
                        );
                    }
                }
                Space::Pixels => {
                    let mut cx = nums[0] as i64;
                    let mut cy = nums[1] as i64;
                    for pair in nums[2..].as_chunks::<2>().0 {
                        let dx = pair[0];
                        let dy = pair[1];
                        cx += dx as i64;
                        cy += dy as i64;
                        let outside = cx < 0
                            || cy < 0
                            || opts.frame.is_some_and(|frame| {
                                cx >= frame.width as i64 || cy >= frame.height as i64
                            });
                        if outside {
                            return bad(
                                ErrorCode::OutOfBounds,
                                format!("{verb} runs outside screenshot at {cx},{cy}"),
                            );
                        }
                        moves.push((dx, dy));
                    }
                }
            }
            Outcome::Command(if verb == "pen" {
                Command::Pen {
                    x: sx,
                    y: sy,
                    moves,
                    opts: draw_opts,
                }
            } else {
                Command::Marker {
                    x: sx,
                    y: sy,
                    moves,
                    opts: draw_opts,
                }
            })
        }
        "step" => {
            let (x, y) = if element.is_some() {
                (0, 0)
            } else {
                if nums.len() != 2 {
                    return bad(
                        ErrorCode::NeedsCoords,
                        "step needs K X Y or K #N".to_string(),
                    );
                }
                match to_px(nums[0], nums[1], opts) {
                    Ok(p) => p,
                    Err((code, msg)) => return bad(code, msg),
                }
            };
            Outcome::Command(Command::Step {
                n: step_n.unwrap_or(1),
                x,
                y,
                label: text.unwrap_or_default(),
                element,
                opts: draw_opts,
            })
        }
        "label" | "card" | "text" => {
            let (x, y) = if element.is_some() {
                (0, 0)
            } else {
                if nums.len() != 2 {
                    let need = if verb == "text" {
                        "text needs X Y \"text\"".to_string()
                    } else {
                        format!("{verb} needs X Y or #N")
                    };
                    return bad(ErrorCode::NeedsCoords, need);
                }
                match to_px(nums[0], nums[1], opts) {
                    Ok(p) => p,
                    Err((code, msg)) => return bad(code, msg),
                }
            };
            let body = text.unwrap_or_default();
            Outcome::Command(match verb {
                "label" => Command::Label {
                    x,
                    y,
                    text: body,
                    element,
                    opts: draw_opts,
                },
                "card" => Command::Card {
                    x,
                    y,
                    text: body,
                    element,
                    opts: draw_opts,
                },
                _ => Command::Text {
                    x,
                    y,
                    text: body,
                    opts: draw_opts,
                },
            })
        }
        "erase" => {
            let rest_opts = DrawOptions {
                id: None,
                ..draw_opts.clone()
            };
            let only_id = draw_opts.id.is_some() && rest_opts.is_empty();
            if nums.is_empty() && only_id {
                Outcome::Command(Command::Erase {
                    id: draw_opts.id.clone(),
                    rect: None,
                })
            } else if nums.len() == 4 && draw_opts.is_empty() {
                match parse_draw_rect("erase", &nums, opts) {
                    Ok((x, y, w, h)) => Outcome::Command(Command::Erase {
                        id: None,
                        rect: Some((x, y, w, h)),
                    }),
                    Err((code, msg)) => bad(code, msg),
                }
            } else {
                bad(
                    ErrorCode::NeedsCoords,
                    "erase needs @id or X Y W H".to_string(),
                )
            }
        }
        "answer" => {
            if !(nums.is_empty() || nums.len() == 2) {
                return bad(
                    ErrorCode::NeedsCoords,
                    "answer needs \"text\" (answer \"...\", answer #N \"...\", answer X Y \"...\")"
                        .to_string(),
                );
            }
            let at = if nums.len() == 2 {
                match to_px(nums[0], nums[1], opts) {
                    Ok(p) => Some(p),
                    Err((code, msg)) => return bad(code, msg),
                }
            } else {
                None
            };
            Outcome::Command(Command::Answer {
                at,
                text: text.unwrap_or_default(),
                element,
                opts: draw_opts,
            })
        }
        _ => Outcome::Ignored(raw.to_string()),
    }
}

fn parse_draw_rect(
    verb: &str,
    nums: &[i32],
    opts: Options,
) -> Result<(u32, u32, u32, u32), (ErrorCode, String)> {
    let (x, y) = to_px(nums[0], nums[1], opts)?;
    if nums[2] <= 0 || nums[3] <= 0 {
        return Err((
            ErrorCode::BadValue,
            format!("{verb} needs a positive width and height"),
        ));
    }
    match opts.space {
        Space::Norm1000 => {
            let max_grid = (GRID + 1) as i64;
            if nums[0] as i64 + nums[2] as i64 > max_grid
                || nums[1] as i64 + nums[3] as i64 > max_grid
            {
                return Err((
                    ErrorCode::OutOfBounds,
                    format!("{verb} runs outside screenshot"),
                ));
            }
            let Some(frame) = opts.frame else {
                return Err((
                    ErrorCode::BadValue,
                    "norm1000 needs the frame size".to_string(),
                ));
            };
            let w = grid_len_to_px(nums[2], frame.width).min(frame.width - x);
            let h = grid_len_to_px(nums[3], frame.height).min(frame.height - y);
            Ok((x, y, w, h))
        }
        Space::Pixels => {
            let (w, h) = (nums[2] as u32, nums[3] as u32);
            if let Some(frame) = opts.frame
                && (x + w > frame.width || y + h > frame.height)
            {
                return Err((
                    ErrorCode::OutOfBounds,
                    format!("{verb} {x},{y} {w}x{h} runs outside screenshot"),
                ));
            }
            Ok((x, y, w, h))
        }
    }
}

fn rejected(raw: &str, code: ErrorCode, message: impl Into<String>) -> Outcome {
    Outcome::Rejected(Rejected {
        raw: raw.to_string(),
        code,
        message: message.into(),
    })
}

/// A coordinate line with no usable numbers: a command (a number or nothing
/// after the verb) is rejected; anything else is prose.
fn coord_failure(raw: &str, tokens: &[&str], message: &str) -> Outcome {
    let first_is_number = tokens.first().and_then(|t| parse_int(t)).is_some();
    if tokens.is_empty() || first_is_number {
        rejected(raw, ErrorCode::NeedsCoords, message)
    } else {
        Outcome::Ignored(raw.to_string())
    }
}

/// A rectangle side (W or H): converted from the 0–1000 grid when the line is
/// written on it, else as written.
fn rect_sides(w: i32, h: i32, opts: Options) -> Result<(u32, u32), (ErrorCode, String)> {
    match opts.space {
        Space::Norm1000 => {
            let Some(frame) = opts.frame else {
                return Err((
                    ErrorCode::BadValue,
                    "norm1000 needs the frame size".to_string(),
                ));
            };
            Ok((
                grid_len_to_px(w, frame.width),
                grid_len_to_px(h, frame.height),
            ))
        }
        Space::Pixels => Ok((w as u32, h as u32)),
    }
}

/// `point #N ["label"]`: show (point at) an accessibility element.
fn parse_element_point(raw: &str, rest: &str) -> Outcome {
    let body = &rest[1..];
    let digits: String = body.chars().take_while(char::is_ascii_digit).collect();
    let after = &body[digits.len()..];
    let boundary = after
        .chars()
        .next()
        .is_none_or(|c| !(c.is_alphanumeric() || c == '_'));
    if digits.is_empty() || digits.len() > 6 || !boundary {
        return rejected(
            raw,
            ErrorCode::BadValue,
            "point needs #N (an element id from the table)",
        );
    }
    let Ok(index) = digits.parse::<u32>() else {
        return rejected(
            raw,
            ErrorCode::BadValue,
            "point needs #N (an element id from the table)",
        );
    };
    if element_ref(&format!("#{index}")).is_none() {
        return rejected(
            raw,
            ErrorCode::BadValue,
            format!("no element #{index} in the table"),
        );
    }
    let tail = after.trim();
    let tail = tail.strip_prefix(':').map(str::trim_start).unwrap_or(tail);
    let label = if tail.is_empty() {
        String::new()
    } else {
        let first = tail.chars().next().unwrap_or(' ');
        let quoted =
            (first == '"' || first == '\'') && tail.chars().count() >= 2 && tail.ends_with(first);
        if unterminated_quote(tail) {
            return rejected(
                raw,
                ErrorCode::UnterminatedQuote,
                "unterminated quoted string",
            );
        }
        if !quoted {
            return rejected(
                raw,
                ErrorCode::BadValue,
                "point #N takes an optional quoted label: point #N \"label\"",
            );
        }
        let text = unquote(tail)
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        if text.chars().count() > MAX_LABEL_CHARS {
            return rejected(
                raw,
                ErrorCode::TooLong,
                format!("point label longer than {MAX_LABEL_CHARS} chars"),
            );
        }
        if !is_control_free(&text) {
            return rejected(raw, ErrorCode::BadValue, "point label needs printable text");
        }
        text
    };
    Outcome::Command(Command::ElementPoint {
        element: index,
        label,
    })
}

/// Parse one line. Never guesses.
pub fn parse_line(line: &str, opts: Options) -> Outcome {
    let s = clean(line);
    if s.is_empty() || s.starts_with('#') || s.starts_with("//") {
        return Outcome::Ignored(s);
    }
    let Some((word, rest)) = split_verb(&s) else {
        return Outcome::Ignored(s);
    };
    let lower = word.to_ascii_lowercase();
    let verb = alias(&lower);
    if !VERBS.contains(&verb) {
        return Outcome::Ignored(s);
    }
    let capitalised = word.chars().next().is_some_and(|c| c.is_uppercase());
    let rest = rest.trim_start();

    match verb {
        "move" | "double" => {
            let toks = tokens(rest);
            let Some(v) = nums(&toks, 2) else {
                return coord_failure(&s, &toks, &format!("{verb} needs X Y"));
            };
            match to_px(v[0], v[1], opts) {
                Ok((x, y)) => Outcome::Command(if verb == "move" {
                    Command::Move { x, y }
                } else {
                    Command::Double { x, y }
                }),
                Err((code, msg)) => rejected(&s, code, msg),
            }
        }
        "click" => {
            let toks = tokens(rest);
            if let Some(index) = toks.first().and_then(|t| element_ref(t)) {
                let mut button = if lower == "rightclick" || lower == "right_click" {
                    Button::Right
                } else {
                    Button::Left
                };
                let mut count: u8 = 1;
                for t in &toks[1..] {
                    match t.to_ascii_lowercase().as_str() {
                        "left" => button = Button::Left,
                        "right" => button = Button::Right,
                        "middle" => button = Button::Middle,
                        "x1" => count = 1,
                        "x2" => count = 2,
                        "x3" => count = 3,
                        _ => {
                            return rejected(
                                &s,
                                ErrorCode::UnknownOption,
                                format!("unknown click option {t:?}"),
                            );
                        }
                    }
                }
                return Outcome::Command(Command::Click {
                    x: 0,
                    y: 0,
                    button,
                    count,
                    element: Some(index),
                });
            }
            let Some(v) = nums(&toks, 2) else {
                return coord_failure(&s, &toks, "click needs X Y");
            };
            let (x, y) = match to_px(v[0], v[1], opts) {
                Ok(p) => p,
                Err((code, msg)) => return rejected(&s, code, msg),
            };
            let mut button = if lower == "rightclick" || lower == "right_click" {
                Button::Right
            } else {
                Button::Left
            };
            let mut count: u8 = 1;
            for t in &toks[2..] {
                match t.to_ascii_lowercase().as_str() {
                    "left" => button = Button::Left,
                    "right" => button = Button::Right,
                    "middle" => button = Button::Middle,
                    "x1" => count = 1,
                    "x2" => count = 2,
                    "x3" => count = 3,
                    _ => {
                        return rejected(
                            &s,
                            ErrorCode::UnknownOption,
                            format!("unknown click option {t:?}"),
                        );
                    }
                }
            }
            Outcome::Command(Command::Click {
                x,
                y,
                button,
                count,
                element: None,
            })
        }
        "drag" => {
            let toks = tokens(rest);
            let Some(v) = nums(&toks, 4) else {
                return rejected(&s, ErrorCode::NeedsCoords, "drag needs X1 Y1 X2 Y2");
            };
            let (x1, y1) = match to_px(v[0], v[1], opts) {
                Ok(p) => p,
                Err((code, msg)) => return rejected(&s, code, msg),
            };
            let (x2, y2) = match to_px(v[2], v[3], opts) {
                Ok(p) => p,
                Err((code, msg)) => return rejected(&s, code, msg),
            };
            Outcome::Command(Command::Drag { x1, y1, x2, y2 })
        }
        "scroll" => {
            let toks = tokens(rest);
            let Some(v) = nums(&toks, 4) else {
                return rejected(&s, ErrorCode::NeedsCoords, "scroll needs X Y DX DY");
            };
            let (x, y) = match to_px(v[0], v[1], opts) {
                Ok(p) => p,
                Err((code, msg)) => return rejected(&s, code, msg),
            };
            Outcome::Command(Command::Scroll {
                x,
                y,
                dx: v[2],
                dy: v[3],
            })
        }
        "wait" => {
            let toks = tokens(rest);
            let Some(v) = nums(&toks, 1) else {
                return rejected(&s, ErrorCode::BadValue, "wait needs MS");
            };
            if v[0] < 0 || v[0] as i64 > MAX_WAIT_MS as i64 {
                return rejected(
                    &s,
                    ErrorCode::BadValue,
                    format!("wait must be 0-{MAX_WAIT_MS} ms"),
                );
            }
            Outcome::Command(Command::Wait { ms: v[0] as u32 })
        }
        "press" => {
            let toks = tokens(rest);
            if let Some(index) = toks.first().and_then(|t| element_ref(t)) {
                // `press #N`: press an accessibility element — a click on its centre.
                return Outcome::Command(Command::Click {
                    x: 0,
                    y: 0,
                    button: Button::Left,
                    count: 1,
                    element: Some(index),
                });
            }
            let text = rest.trim();
            if text.is_empty() {
                return rejected(&s, ErrorCode::MissingArg, "press needs KEY[+KEY]");
            }
            let parsed = if text.contains('+') {
                parse_combo(&text.replace(' ', ""))
            } else {
                tokens(text).first().and_then(|t| parse_combo(t))
            };
            match parsed {
                Some(keys) => Outcome::Command(Command::Press { keys }),
                None => rejected(
                    &s,
                    ErrorCode::UnknownKey,
                    format!("unknown key in {text:?}"),
                ),
            }
        }
        "hold" | "release" => {
            let toks = tokens(rest);
            let Some(first) = toks.first() else {
                return rejected(&s, ErrorCode::MissingArg, format!("{verb} needs KEY"));
            };
            if first.eq_ignore_ascii_case("mouse") {
                if toks.len() > 2 {
                    return rejected(&s, ErrorCode::UnknownOption, "mouse takes one button");
                }
                let button = match toks.get(1) {
                    None => Button::Left,
                    Some(b) => match b.to_ascii_lowercase().as_str() {
                        "left" => Button::Left,
                        "right" => Button::Right,
                        "middle" => Button::Middle,
                        other => {
                            return rejected(
                                &s,
                                ErrorCode::UnknownOption,
                                format!("unknown mouse button {other:?}"),
                            );
                        }
                    },
                };
                let target = Target::Mouse(button);
                return Outcome::Command(if verb == "hold" {
                    Command::Hold { target }
                } else {
                    Command::Release { target }
                });
            }
            if toks.len() > 1 {
                return rejected(
                    &s,
                    ErrorCode::UnknownOption,
                    format!("{verb} takes one key; use press KEY+KEY for chords"),
                );
            }
            if verb == "release" && first.eq_ignore_ascii_case("all") {
                return Outcome::Command(Command::Release {
                    target: Target::All,
                });
            }
            match normalize_key(first) {
                Some(key) => {
                    let target = Target::Key(key);
                    Outcome::Command(if verb == "hold" {
                        Command::Hold { target }
                    } else {
                        Command::Release { target }
                    })
                }
                None => rejected(&s, ErrorCode::UnknownKey, format!("unknown key {first:?}")),
            }
        }
        "circle" | "arrow" | "box" | "highlight" | "ellipse" | "line" | "stroke" | "step"
        | "label" | "card" | "text" | "pen" | "marker" | "erase" | "answer" | "clear" => {
            parse_draw(verb, &s, rest, capitalised, opts)
        }
        "type" => {
            let toks = tokens(rest);
            if let Some(index) = toks.first().and_then(|t| element_ref(t)) {
                // `type #N "text"`: the element reference comes first, the text after it.
                let trimmed = rest.trim_start();
                let after = match trimmed.find(char::is_whitespace) {
                    Some(cut) => trimmed[cut..].trim_start(),
                    None => "",
                };
                return match parse_text_verb("type", &s, after, capitalised) {
                    Outcome::Command(Command::Type { text }) => {
                        Outcome::Command(Command::TypeElement {
                            element: index,
                            text,
                        })
                    }
                    other => other,
                };
            }
            parse_text_verb("type", &s, rest, capitalised)
        }
        "say" | "done" | "open" => parse_text_verb(verb, &s, rest, capitalised),
        "point" => {
            let trimmed = rest.trim_start();
            if trimmed.starts_with('#') {
                parse_element_point(&s, trimmed)
            } else {
                parse_text_verb("point", &s, rest, capitalised)
            }
        }
        "inspect" => {
            let toks = tokens(rest);
            let Some(v) = nums(&toks, 4) else {
                return coord_failure(&s, &toks, "inspect needs X Y W H");
            };
            let (x, y) = match to_px(v[0], v[1], opts) {
                Ok(p) => p,
                Err((code, msg)) => return rejected(&s, code, msg),
            };
            if v[2] <= 0 || v[3] <= 0 {
                return rejected(&s, ErrorCode::BadValue, "inspect needs positive W H");
            }
            let (w, h) = match rect_sides(v[2], v[3], opts) {
                Ok(size) => size,
                Err((code, msg)) => return rejected(&s, code, msg),
            };
            Outcome::Command(Command::Inspect { x, y, w, h })
        }
        "copy" => {
            let toks = tokens(rest);
            let Some(v) = nums(&toks, 4) else {
                return coord_failure(&s, &toks, "copy needs X Y W H");
            };
            if v[2] < MIN_COPY_PX as i32 || v[3] < MIN_COPY_PX as i32 {
                return rejected(
                    &s,
                    ErrorCode::BadValue,
                    format!("copy needs W and H of at least {MIN_COPY_PX}"),
                );
            }
            let (x, y) = match to_px(v[0], v[1], opts) {
                Ok(p) => p,
                Err((code, msg)) => return rejected(&s, code, msg),
            };
            let (w, h) = match rect_sides(v[2], v[3], opts) {
                Ok(size) => size,
                Err((code, msg)) => return rejected(&s, code, msg),
            };
            Outcome::Command(Command::Copy { x, y, w, h })
        }
        "task" => {
            let (sub_raw, tail) = match rest.find(char::is_whitespace) {
                Some(i) => (&rest[..i], rest[i..].trim_start()),
                None => (rest, ""),
            };
            let sub = sub_raw.to_ascii_lowercase();
            match sub.as_str() {
                "add" => {
                    if unterminated_quote(tail) {
                        return rejected(
                            &s,
                            ErrorCode::UnterminatedQuote,
                            "unterminated quoted string",
                        );
                    }
                    let text = unquote(tail).trim().to_string();
                    if text.is_empty() {
                        return rejected(&s, ErrorCode::MissingText, "task add needs text");
                    }
                    if text.chars().count() > MAX_TASK_CHARS {
                        return rejected(
                            &s,
                            ErrorCode::TooLong,
                            format!("task text longer than {MAX_TASK_CHARS} chars"),
                        );
                    }
                    if !is_control_free(&text) {
                        return rejected(
                            &s,
                            ErrorCode::BadValue,
                            "task text needs printable characters",
                        );
                    }
                    Outcome::Command(Command::Task {
                        op: TaskOp::Add(text),
                    })
                }
                "activate" | "done" => {
                    let tid = tail.trim().trim_matches('"');
                    let ok = !tid.is_empty()
                        && tid.len() <= 18
                        && tid.bytes().all(|b| b.is_ascii_digit());
                    match tid.parse::<u64>() {
                        Ok(id) if ok => Outcome::Command(Command::Task {
                            op: if sub == "activate" {
                                TaskOp::Activate(id)
                            } else {
                                TaskOp::Done(id)
                            },
                        }),
                        _ => rejected(
                            &s,
                            ErrorCode::BadValue,
                            format!("task {sub} needs a numeric ID"),
                        ),
                    }
                }
                _ => {
                    if capitalised {
                        Outcome::Ignored(s)
                    } else {
                        rejected(&s, ErrorCode::BadValue, "task needs add|activate|done")
                    }
                }
            }
        }
        _ => Outcome::Ignored(s),
    }
}

fn parse_text_verb(verb: &str, raw: &str, rest_in: &str, capitalised: bool) -> Outcome {
    let mut rest = rest_in.trim();
    if let Some(r) = rest.strip_prefix(':') {
        rest = r.trim_start();
    }
    let first = rest.chars().next();
    let quote_char = first.filter(|c| *c == '"' || *c == '\'');
    let quoted = quote_char.is_some()
        && rest.chars().count() >= 2
        && rest.ends_with(quote_char.unwrap_or('"'));
    if !quoted && capitalised && verb != "done" {
        return Outcome::Ignored(raw.to_string());
    }
    if unterminated_quote(rest) {
        return rejected(
            raw,
            ErrorCode::UnterminatedQuote,
            "unterminated quoted string",
        );
    }
    let text = unquote(rest);
    match verb {
        "type" => {
            if text.is_empty() {
                return rejected(raw, ErrorCode::MissingText, "type needs text");
            }
            if text.chars().count() > MAX_TYPE_CHARS {
                return rejected(
                    raw,
                    ErrorCode::TooLong,
                    format!("type text longer than {MAX_TYPE_CHARS} chars"),
                );
            }
            Outcome::Command(Command::Type { text })
        }
        "say" => {
            if text.is_empty() {
                return rejected(raw, ErrorCode::MissingText, "say needs text");
            }
            if text.chars().count() > MAX_SAY_CHARS {
                return rejected(
                    raw,
                    ErrorCode::TooLong,
                    format!("say text longer than {MAX_SAY_CHARS} chars"),
                );
            }
            Outcome::Command(Command::Say { text })
        }
        "open" => {
            let text = text.trim().to_string();
            if text.is_empty() {
                return rejected(
                    raw,
                    ErrorCode::MissingText,
                    "open needs an app, folder or link",
                );
            }
            if text.chars().count() > MAX_OPEN_CHARS {
                return rejected(
                    raw,
                    ErrorCode::TooLong,
                    format!("open text longer than {MAX_OPEN_CHARS} chars"),
                );
            }
            if !is_control_free(&text) {
                return rejected(raw, ErrorCode::BadValue, "open needs printable text");
            }
            Outcome::Command(Command::Open { text })
        }
        "point" => {
            let text = text.trim().to_string();
            if text.is_empty() {
                return rejected(
                    raw,
                    ErrorCode::MissingText,
                    "point needs one short instruction",
                );
            }
            if text.chars().count() > MAX_POINT_CHARS {
                return rejected(
                    raw,
                    ErrorCode::TooLong,
                    format!("point instruction longer than {MAX_POINT_CHARS} chars"),
                );
            }
            if !is_control_free(&text) {
                return rejected(raw, ErrorCode::BadValue, "point needs printable text");
            }
            Outcome::Command(Command::Point { text })
        }
        _ => {
            let text = text.trim().to_string();
            if text.chars().count() > MAX_DONE_CHARS {
                return rejected(
                    raw,
                    ErrorCode::TooLong,
                    format!("done summary longer than {MAX_DONE_CHARS} chars"),
                );
            }
            Outcome::Command(Command::Done { text })
        }
    }
}

/// Feeds streamed model text; every complete line is parsed the moment its
/// newline arrives.
#[derive(Debug, Clone)]
pub struct LineParser {
    opts: Options,
    buffer: String,
    in_fence: bool,
}

impl LineParser {
    pub fn new(opts: Options) -> Result<Self, ConfigError> {
        if opts.space == Space::Norm1000 && opts.frame.is_none() {
            return Err(ConfigError::Norm1000NeedsFrame);
        }
        Ok(Self {
            opts,
            buffer: String::new(),
            in_fence: false,
        })
    }

    /// Feed a chunk of text; returns the outcomes of the lines it completed.
    pub fn feed(&mut self, chunk: &str) -> Vec<Outcome> {
        self.buffer.push_str(chunk);
        let mut out = Vec::new();
        while let Some(pos) = self.buffer.find('\n') {
            let line: String = self.buffer[..pos].to_string();
            self.buffer.drain(..=pos);
            if let Some(outcome) = self.line(&line) {
                out.push(outcome);
            }
        }
        out
    }

    /// Parse whatever is left in the buffer (end of stream, no newline).
    pub fn flush(&mut self) -> Vec<Outcome> {
        let tail = std::mem::take(&mut self.buffer);
        match self.line(&tail) {
            Some(outcome) => vec![outcome],
            None => Vec::new(),
        }
    }

    fn line(&mut self, line: &str) -> Option<Outcome> {
        let trimmed = line.trim();
        let mut text = line;
        if trimmed.starts_with("```") {
            self.in_fence = !self.in_fence;
            let rest = trimmed.trim_start_matches('`').trim();
            if rest.is_empty() {
                return None;
            }
            // A bare language tag (```text) is not a command line. A bare word
            // that is a complete command on its own (```clear, ```done) is.
            let bare_word = rest
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-');
            let lower_rest = rest.to_ascii_lowercase();
            if bare_word
                && (!is_verb_word(rest) || !matches!(lower_rest.as_str(), "clear" | "done"))
            {
                return None;
            }
            text = rest;
        }
        let cleaned = clean(text);
        if cleaned.is_empty() {
            return None;
        }
        Some(parse_line(&cleaned, self.opts))
    }
}

/// Parse a whole text (as if it were one `feed` plus `flush`).
pub fn parse_all(text: &str, opts: Options) -> Result<Vec<Outcome>, ConfigError> {
    let mut parser = LineParser::new(opts)?;
    let mut out = parser.feed(text);
    out.extend(parser.flush());
    Ok(out)
}

/// Instant commands: short spoken phrases that run without a model call.
///
/// `width`/`height` are the frame size in pixels (0 = unknown); the scroll
/// phrases act at the centre of the frame. `press …`, `type …` and `open …`
/// go through the normal grammar, so they get the same bounds and rejects.
/// Lower-case and strip polite dressing ("please scroll down", "hey opendive,
/// scroll down please") — only whole leading/trailing politeness words.
fn normalise_phrase(text: &str) -> String {
    let mut phrase = text
        .trim()
        .trim_end_matches(['.', '!', '?'])
        .trim()
        .to_lowercase();
    loop {
        let mut stripped = None;
        for prefix in [
            "please ",
            "hey opendive, ",
            "hey opendive ",
            "opendive, ",
            "opendive ",
            "can you ",
            "could you ",
            "would you ",
        ] {
            if let Some(rest) = phrase.strip_prefix(prefix) {
                stripped = Some(rest.trim_start().to_string());
                break;
            }
        }
        match stripped {
            Some(rest) if !rest.is_empty() => phrase = rest,
            _ => break,
        }
    }
    if let Some(rest) = phrase.strip_suffix(" please") {
        phrase = rest.trim_end().to_string();
    }
    phrase
}

/// A page is 85% of the frame height; a line is 40 px (3 lines = 1 notch).
fn page_lines(height: u32) -> i32 {
    let px = (height as f32 * 0.85).round() as i32;
    (px / 40).max(3)
}

fn word_number(word: &str) -> Option<i32> {
    match word {
        "a" | "an" | "one" => Some(1),
        "two" => Some(2),
        "three" => Some(3),
        "four" => Some(4),
        "five" => Some(5),
        other => other.parse::<i32>().ok().filter(|n| (1..=10).contains(n)),
    }
}

/// Lines to scroll for the words after "scroll up|down": nothing (3 notches),
/// N notches, a bit / a little / a lot / more, or a page amount.
fn parse_scroll_amount(rest: &[&str], page: i32) -> Option<i32> {
    let rest = if rest.first() == Some(&"by") {
        &rest[1..]
    } else {
        rest
    };
    match rest {
        [] => return Some(9),
        ["a", "bit"] | ["a", "little"] | ["a", "little", "bit"] => return Some(3),
        ["a", "lot"] => return Some(24),
        ["more"] => return Some(9),
        [only] => {
            if let Ok(n) = only.parse::<i32>() {
                return (1..=30).contains(&n).then_some(n * 3);
            }
        }
        _ => {}
    }
    let words: Vec<&str> = rest
        .iter()
        .copied()
        .filter(|w| !matches!(*w, "full" | "whole" | "entire"))
        .collect();
    match words.as_slice() {
        ["half", "a", "page"] | ["half", "a", "pages"] | ["half", "page"] | ["half", "pages"] => {
            Some(page / 2)
        }
        [n, "page"] | [n, "pages"] => word_number(n).map(|k| k * page),
        _ => None,
    }
}

/// Instant commands: short spoken phrases that run without a model call.
///
/// `width`/`height` are the frame size in pixels (0 = unknown); the scroll
/// phrases act at the centre of the frame. `press …`, `type …` and `open …`
/// go through the normal grammar, so they get the same bounds and rejects.
/// Anything with a connective ("open the settings and …", "type a reply to
/// Anna") is a model task, not an instant command.
pub fn parse_phrase(text: &str, width: u32, height: u32) -> Option<Command> {
    let phrase = normalise_phrase(text);
    let words: Vec<&str> = phrase.split_whitespace().collect();
    let first = *words.first()?;
    let (cx, cy) = (width / 2, height / 2);
    let page = page_lines(height);
    let opts = Options {
        frame: (width > 0 && height > 0).then_some(Frame { width, height }),
        space: Space::Pixels,
    };

    if first == "scroll" {
        let dir = *words.get(1)?;
        if dir == "left" || dir == "right" {
            if words.len() != 2 {
                return None;
            }
            let dx = if dir == "left" { -3 } else { 3 };
            return Some(Command::Scroll {
                x: cx,
                y: cy,
                dx,
                dy: 0,
            });
        }
        let sign = match dir {
            "up" => -1,
            "down" => 1,
            _ => return None,
        };
        let amount = parse_scroll_amount(&words[2..], page)?;
        return Some(Command::Scroll {
            x: cx,
            y: cy,
            dx: 0,
            dy: sign * amount,
        });
    }
    if first == "page" && words.len() == 2 {
        let sign = match words[1] {
            "up" => -1,
            "down" => 1,
            _ => return None,
        };
        return Some(Command::Scroll {
            x: cx,
            y: cy,
            dx: 0,
            dy: sign * page,
        });
    }

    match phrase.as_str() {
        "next tab" => {
            return Some(Command::Press {
                keys: vec!["control".into(), "tab".into()],
            });
        }
        "previous tab" | "prev tab" | "last tab" => {
            return Some(Command::Press {
                keys: vec!["control".into(), "shift".into(), "tab".into()],
            });
        }
        "zoom in" => {
            return Some(Command::Press {
                keys: vec!["cmd".into(), "=".into()],
            });
        }
        "zoom out" => {
            return Some(Command::Press {
                keys: vec!["cmd".into(), "-".into()],
            });
        }
        "undo" => {
            return Some(Command::Press {
                keys: vec!["cmd".into(), "z".into()],
            });
        }
        _ => {}
    }

    // The verb is matched case-insensitively; the rest keeps its case (Safari).
    let raw_trimmed = text.trim().trim_end_matches(['.', '!', '?']).trim();
    let mut verb_rest: Option<(&str, &str)> = None;
    for verb in ["press", "type", "open"] {
        let head = format!("{verb} ");
        if phrase.starts_with(&head) {
            if let Some(rest) = raw_trimmed.get(head.len()..) {
                verb_rest = Some((verb, rest.trim()));
            }
            break;
        }
    }
    let (verb, rest) = verb_rest?;
    if rest.is_empty() || rest.contains('"') {
        return None;
    }
    if verb != "press" && has_connective(rest) {
        return None;
    }
    let line = if verb == "press" {
        format!("press {rest}")
    } else {
        format!("{verb} \"{rest}\"")
    };
    match parse_line(&line, opts) {
        Outcome::Command(command) => Some(command),
        _ => None,
    }
}

/// A connective or punctuation means the phrase is a task for the model
/// ("open the settings and turn on dark mode"), not an instant command.
fn has_connective(rest: &str) -> bool {
    if rest.contains([',', ';', ':', '!', '?']) {
        return true;
    }
    rest.to_lowercase().split_whitespace().any(|word| {
        matches!(
            word,
            "and"
                | "then"
                | "in"
                | "into"
                | "on"
                | "onto"
                | "to"
                | "with"
                | "for"
                | "from"
                | "at"
                | "about"
                | "after"
                | "before"
                | "until"
                | "so"
                | "that"
                | "which"
                | "if"
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const FRAME: Options = Options {
        frame: Some(Frame {
            width: 1000,
            height: 1000,
        }),
        space: Space::Pixels,
    };

    fn cmd(line: &str) -> Command {
        match parse_line(line, FRAME) {
            Outcome::Command(c) => c,
            other => panic!("{line:?} did not parse to a command: {other:?}"),
        }
    }

    fn code(line: &str) -> ErrorCode {
        match parse_line(line, FRAME) {
            Outcome::Rejected(r) => r.code,
            other => panic!("{line:?} was not rejected: {other:?}"),
        }
    }

    #[test]
    fn type_text_over_the_limit_is_too_long() {
        let long = format!("type \"{}\"", "a".repeat(MAX_TYPE_CHARS + 1));
        assert_eq!(code(&long), ErrorCode::TooLong);
        let ok = format!("type \"{}\"", "a".repeat(MAX_TYPE_CHARS));
        assert!(matches!(
            parse_line(&ok, FRAME),
            Outcome::Command(Command::Type { .. })
        ));
    }

    #[test]
    fn say_text_over_the_limit_is_too_long() {
        let long = format!("say \"{}\"", "a".repeat(MAX_SAY_CHARS + 1));
        assert_eq!(code(&long), ErrorCode::TooLong);
        let ok = format!("say \"{}\"", "a".repeat(MAX_SAY_CHARS));
        assert!(matches!(
            parse_line(&ok, FRAME),
            Outcome::Command(Command::Say { .. })
        ));
    }

    #[test]
    fn open_text_over_the_limit_is_too_long() {
        let long = format!("open \"{}\"", "a".repeat(MAX_OPEN_CHARS + 1));
        assert_eq!(code(&long), ErrorCode::TooLong);
    }

    #[test]
    fn norm1000_needs_a_frame_at_construction() {
        let opts = Options {
            frame: None,
            space: Space::Norm1000,
        };
        assert_eq!(
            LineParser::new(opts).unwrap_err(),
            ConfigError::Norm1000NeedsFrame
        );
    }

    #[test]
    fn grid_conversion_matches_the_gemini_rule() {
        assert_eq!(grid_to_px(0, 2000), 0);
        assert_eq!(grid_to_px(500, 2000), 1000);
        assert_eq!(grid_to_px(999, 1000), 999);
        assert_eq!(grid_to_px(1000, 1000), 999);
    }

    #[test]
    fn lines_can_be_fed_one_character_at_a_time() {
        let script = "click 10 20\nsay \"hi\"\n";
        let mut parser = LineParser::new(FRAME).unwrap();
        let mut out = Vec::new();
        for ch in script.chars() {
            out.extend(parser.feed(&ch.to_string()));
        }
        assert_eq!(out.len(), 2);
        assert_eq!(
            cmd("click 10 20"),
            match &out[0] {
                Outcome::Command(c) => c.clone(),
                other => panic!("{other:?}"),
            }
        );
    }
    #[test]
    fn instant_phrases_map_to_commands_without_a_model() {
        assert_eq!(
            parse_phrase("scroll down", 1280, 800).unwrap().line(),
            "scroll 640 400 0 9"
        );
        assert_eq!(
            parse_phrase("Scroll up.", 1280, 800).unwrap().line(),
            "scroll 640 400 0 -9"
        );
        assert_eq!(
            parse_phrase("next tab", 0, 0).unwrap().line(),
            "press control+tab"
        );
        assert_eq!(parse_phrase("zoom in", 0, 0).unwrap().line(), "press cmd+=");
        assert_eq!(
            parse_phrase("zoom out", 0, 0).unwrap().line(),
            "press cmd+-"
        );
        assert_eq!(
            parse_phrase("press cmd+t", 0, 0).unwrap().line(),
            "press cmd+t"
        );
        assert_eq!(
            parse_phrase("type hello world", 0, 0).unwrap().line(),
            "type \"hello world\""
        );
        assert_eq!(
            parse_phrase("open Safari", 0, 0).unwrap().line(),
            "open \"Safari\""
        );
        assert!(parse_phrase("what is the weather", 0, 0).is_none());
        assert!(parse_phrase("type \"quoted\"", 0, 0).is_none());
    }

    #[test]
    fn instant_scroll_amounts_and_pages() {
        let line = |phrase: &str| parse_phrase(phrase, 1280, 800).map(|c| c.line());
        // an 800 px tall frame: a page is 0.85 * 800 / 40 = 17 lines
        assert_eq!(line("scroll down 5").unwrap(), "scroll 640 400 0 15");
        assert_eq!(line("scroll up 2").unwrap(), "scroll 640 400 0 -6");
        assert_eq!(line("scroll down a bit").unwrap(), "scroll 640 400 0 3");
        assert_eq!(line("scroll down a little").unwrap(), "scroll 640 400 0 3");
        assert_eq!(line("scroll down a lot").unwrap(), "scroll 640 400 0 24");
        assert_eq!(line("scroll down more").unwrap(), "scroll 640 400 0 9");
        assert_eq!(line("scroll down a page").unwrap(), "scroll 640 400 0 17");
        assert_eq!(
            line("scroll up half a page").unwrap(),
            "scroll 640 400 0 -8"
        );
        assert_eq!(line("scroll down 2 pages").unwrap(), "scroll 640 400 0 34");
        assert_eq!(line("page down").unwrap(), "scroll 640 400 0 17");
        assert_eq!(line("page up").unwrap(), "scroll 640 400 0 -17");
        assert_eq!(line("please scroll down").unwrap(), "scroll 640 400 0 9");
        assert_eq!(line("scroll down please").unwrap(), "scroll 640 400 0 9");
        assert_eq!(
            line("hey opendive, scroll up").unwrap(),
            "scroll 640 400 0 -9"
        );
        assert_eq!(line("undo").unwrap(), "press cmd+z");
        assert!(line("scroll down 99").is_none());
        assert!(line("scroll sideways").is_none());
        assert!(line("open the settings and turn on dark mode").is_none());
        assert!(line("type a reply to Anna").is_none());
    }

    #[test]
    fn draw_lines_round_trip_and_normalise_options() {
        for line in [
            "circle 10 20 30 \"here\" color=red width=4 keep @c",
            "arrow 1 2 3 4 \"go\" straight width=2",
            "box 10 10 50 20 \"Save\" @s color=red keep",
            "highlight 10 10 50 20 yellow",
            "ellipse 10 10 30 20 \"round\" color=#00ff00 width=2",
            "line 0 0 50 50 width=6",
            "stroke 1 1 20 20 40 5 speed=slow color=blue",
            "step 2 40 40 \"Then\" icon=star.fill",
            "label 30 30 \"Here\" icon=star.fill",
            "card 30 30 \"Line one\\nLine two\" color=#ff0000cc",
            "text 10 10 \"hi\" blue",
            "pen 10 10 20 0 0 20 speed=fast width=3",
            "marker 5 5 40 0",
            "erase @s",
            "erase 0 0 10 10",
            "answer \"## Steps\\n1. Open\"",
            "answer 20 30 \"here\"",
            "answer the search is at the top",
            "inspect 10 20 300 200",
            "copy 10 20 300 200",
            "task add \"write the report\"",
            "task activate 2",
            "task done 2",
            "point #4",
            "point #4 \"here\"",
            "point #4 \"the \\\"Apply\\\" button\"",
            "box #4 \"Save\" color=red keep",
            "highlight #4 \"panel\"",
            "circle #4 \"here\" width=3",
            "ellipse #4 \"round\"",
            "arrow #4 \"go\" straight",
            "step 2 #4 \"Then\" icon=star.fill",
            "label #4 \"Here\"",
            "card #4 \"Line one\\nLine two\"",
            "answer #4 \"## Done\"",
        ] {
            let parsed = cmd(line);
            let canonical = parsed.line();
            let again = match parse_line(&canonical, FRAME) {
                Outcome::Command(c) => c,
                other => panic!("canonical line {canonical:?} did not parse: {other:?}"),
            };
            assert_eq!(parsed, again, "line: {line:?}");
        }
    }

    #[test]
    fn draw_limits_and_secret_refusal() {
        let ok_stroke = format!("stroke {}", "1 1 ".repeat(MAX_STROKE_POINTS));
        assert!(matches!(
            parse_line(&ok_stroke, FRAME),
            Outcome::Command(Command::Stroke { .. })
        ));
        let long_stroke = format!("stroke {}", "1 1 ".repeat(MAX_STROKE_POINTS + 1));
        assert_eq!(code(&long_stroke), ErrorCode::NeedsCoords);

        let ok_pen = format!("pen 1 1 {}", "1 0 ".repeat(MAX_INK_MOVES));
        assert!(matches!(
            parse_line(&ok_pen, FRAME),
            Outcome::Command(Command::Pen { .. })
        ));
        let long_pen = format!("pen 1 1 {}", "1 0 ".repeat(MAX_INK_MOVES + 1));
        assert_eq!(code(&long_pen), ErrorCode::NeedsCoords);

        let long_label = format!("label 5 5 \"{}\"", "x".repeat(MAX_LABEL_CHARS + 1));
        assert_eq!(code(&long_label), ErrorCode::TooLong);
        let long_card = format!("card 5 5 \"{}\"", "x".repeat(MAX_CARD_CHARS + 1));
        assert_eq!(code(&long_card), ErrorCode::TooLong);
        let long_answer = format!("answer \"{}\"", "x".repeat(MAX_ANSWER_CHARS + 1));
        assert_eq!(code(&long_answer), ErrorCode::TooLong);

        for line in [
            "label 5 5 \"Enter your password\"",
            "answer \"Please type the verification code we sent\"",
            "card 5 5 \"Confirm your Apple ID passcode here\"",
            "text 5 5 \"What is your PIN?\"",
            "box 1 1 5 5 \"Re-enter password\"",
            "step 1 5 5 \"Paste the 2FA code\"",
            "label 5 5 \"x\" icon=apple.logo",
            "box 1 1 5 5 color=#ff000010",
        ] {
            assert_eq!(code(line), ErrorCode::BadValue, "{line:?}");
        }
        for line in [
            "label 5 5 \"Password\"",
            "answer \"The code is in the README\"",
            "box 1 1 5 5 \"Password field\"",
        ] {
            assert!(
                matches!(parse_line(line, FRAME), Outcome::Command(_)),
                "{line:?}"
            );
        }
    }

    #[test]
    fn draw_verbs_are_show_commands_and_never_act() {
        use crate::gate::{Action, check};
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
            "highlight #4 \"panel\"",
            "circle #4",
            "ellipse #4",
            "arrow #4 \"go\"",
            "step 2 #4",
            "label #4 \"x\"",
            "card #4 \"x\"",
            "answer #4 \"x\"",
            "clear",
            "inspect 10 10 100 100",
            "task add \"write the report\"",
            "task activate 2",
            "task done 2",
            "point #4",
            "point #4 \"here\"",
        ] {
            let command = cmd(line);
            let verdict = check(&command, None, None, None);
            assert_eq!(
                (verdict.action, verdict.code, verdict.wants_risk),
                (Action::Allow, "ok", false),
                "{line:?}"
            );
            assert!(crate::events::event_plan(&command).is_empty(), "{line:?}");
        }
        // `copy` writes the clipboard: a side effect that always confirms.
        let copy = cmd("copy 10 10 100 100");
        let verdict = check(&copy, None, None, None);
        assert_eq!(
            (verdict.action, verdict.code, verdict.wants_risk),
            (Action::Confirm, "confirm_copy", false)
        );
        assert!(crate::events::event_plan(&copy).is_empty());
    }
}
