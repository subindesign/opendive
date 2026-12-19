//! The overlay model — the Windows counterpart of the macOS app's
//! `app/Sources/OpenDive/Overlay.swift` (and of the Linux `X11Overlay`): a
//! companion strip (status dot, caption, detail) next to the pointer, an
//! action ring where a `click`/`move`/`double` line is about to act, and a
//! clickable confirmation strip.
//!
//! This module holds the platform-neutral model: the [`Overlay`] trait the run
//! loop drives, the layout arithmetic ([`ring_point`], [`companion_place`],
//! [`confirm_place`], [`confirm_hit`]) and [`NoOverlay`]. The Windows drawing
//! lives in `win_overlay.rs` (topmost popup windows painted with GDI).

use std::time::Duration;

/// The companion strip's width in pixels.
pub const COMPANION_WIDTH: u16 = 330;
/// The companion strip's height in pixels.
pub const COMPANION_HEIGHT: u16 = 66;
/// The action ring window's width in pixels.
pub const RING_WIDTH: u16 = 72;
/// The action ring window's height in pixels.
pub const RING_HEIGHT: u16 = 76;
/// The confirmation strip's width in pixels.
pub const CONFIRM_WIDTH: u16 = 360;
/// The confirmation strip's height in pixels.
pub const CONFIRM_HEIGHT: u16 = 96;
/// How long an action ring stays on screen.
pub const RING_LIFETIME: Duration = Duration::from_millis(1100);
/// How long the companion stays on screen after the run finished.
pub const DONE_LIFETIME: Duration = Duration::from_secs(3);
/// At most this many action rings are kept.
pub const MAX_RINGS: usize = 8;
/// How often the overlay re-raises itself above other windows.
pub const RAISE_INTERVAL: Duration = Duration::from_millis(400);

// 24-bit TrueColor pixels (`0xRRGGBB`), the same palette as the X11 overlay.
/// Panel background.
pub const PANEL: u32 = 0x1e1e1e;
/// Panel border.
pub const PANEL_BORDER: u32 = 0x3c3c3c;
/// Text.
pub const TEXT: u32 = 0xffffff;
/// Dim text.
pub const TEXT_DIM: u32 = 0x9a9a9a;
/// Ring colour.
pub const RING: u32 = 0xff7326;
/// Ring backing.
pub const RING_BACKING: u32 = 0x141414;
/// Confirmation strip background.
pub const CONFIRM_BG: u32 = 0x1a1a1a;
/// Confirmation strip border.
pub const CONFIRM_BORDER: u32 = 0xc8c832;
/// Button fill.
pub const BUTTON: u32 = 0x414141;
/// Button border.
pub const BUTTON_BORDER: u32 = 0x7a7a7a;

/// The companion's status (as `CompanionState.status` in the macOS app).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    /// Nothing is happening.
    Idle,
    /// Listening for a task.
    Listening,
    /// The agent is working.
    Working,
    /// The run finished.
    Done,
}

impl Status {
    /// The status name (`idle`, `listening`, `working`, `done`).
    pub fn as_str(self) -> &'static str {
        match self {
            Status::Idle => "idle",
            Status::Listening => "listening",
            Status::Working => "working",
            Status::Done => "done",
        }
    }

    /// Parse a status name (for `opendive-windows overlay --status`).
    pub fn from_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "idle" => Some(Status::Idle),
            "listening" => Some(Status::Listening),
            "working" => Some(Status::Working),
            "done" => Some(Status::Done),
            _ => None,
        }
    }

    /// The status dot's colour (`0xRRGGBB`).
    pub fn dot(self) -> u32 {
        match self {
            Status::Idle => 0x808080,
            Status::Listening => 0xff4d40,
            Status::Working => 0xff8c26,
            Status::Done => 0x4dd980,
        }
    }
}

/// A rectangle in window-local pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    /// Left edge.
    pub x: i16,
    /// Top edge.
    pub y: i16,
    /// Width.
    pub width: u16,
    /// Height.
    pub height: u16,
}

impl Rect {
    /// True when (`x`, `y`) lies inside the rectangle.
    pub fn contains(&self, x: i16, y: i16) -> bool {
        let x_in = i32::from(x) >= i32::from(self.x)
            && i32::from(x) < i32::from(self.x) + i32::from(self.width);
        let y_in = i32::from(y) >= i32::from(self.y)
            && i32::from(y) < i32::from(self.y) + i32::from(self.height);
        x_in && y_in
    }
}

/// The "Yes, run it" button inside the confirmation strip.
pub const YES_BUTTON: Rect = Rect {
    x: 10,
    y: 56,
    width: 96,
    height: 26,
};
/// The "No" button inside the confirmation strip.
pub const NO_BUTTON: Rect = Rect {
    x: 112,
    y: 56,
    width: 48,
    height: 26,
};

/// Which answer a click at (`x`, `y`) on the confirmation strip is:
/// `Some(true)` for yes, `Some(false)` for no, `None` outside both buttons.
pub fn confirm_hit(x: i16, y: i16) -> Option<bool> {
    if YES_BUTTON.contains(x, y) {
        Some(true)
    } else if NO_BUTTON.contains(x, y) {
        Some(false)
    } else {
        None
    }
}

/// What the run loop tells the overlay (the macOS app's
/// `OverlayController.handle(_:_:)` and `OverlayController` states).
pub trait Overlay {
    /// Show or update the companion strip.
    fn state(&mut self, status: Status, caption: &str, detail: &str);
    /// A command line from the brain: show a ring for `click`/`move`/`double`
    /// and put the line in the companion (`say`/`done` text becomes the
    /// caption). `frame` is the size of the frame the brain saw.
    fn command(&mut self, line: &str, frame: Option<(u32, u32)>);
    /// A rejected line.
    fn rejected(&mut self, code: &str, message: &str);
    /// Show the confirmation strip. `true` when the strip takes the answer:
    /// the caller then polls [`Overlay::poll_answer`] for the click.
    fn confirm(&mut self, line: &str, code: &str, reason: &str) -> bool;
    /// Hide the confirmation strip.
    fn hide_confirm(&mut self);
    /// The click on the confirmation strip, once one happened.
    fn poll_answer(&mut self) -> Option<bool>;
    /// An outcome line (`ran` or the note why not).
    fn outcome(&mut self, line: &str, ran: bool, note: &str);
    /// The run finished: `stop` reason, turns and commands.
    fn finished(&mut self, stop: &str, turns: u32, commands: u32);
    /// Time-based cleanup (rings expire, the companion hides after done).
    /// Call it often: the run loop does it on every read poll (100 ms).
    fn tick(&mut self);
    /// A host asked the run to stop (the tray's "Quit OpenDive"): the run
    /// loop sends `stop.request`, like the Esc×2 kill switch.
    fn stop_requested(&mut self) -> bool {
        false
    }
}

/// The do-nothing overlay: no `--overlay`, or no desktop to draw on. A
/// confirmation is not taken by it (the run loop answers it with
/// `--auto-confirm` or no).
pub struct NoOverlay;

impl Overlay for NoOverlay {
    fn state(&mut self, _status: Status, _caption: &str, _detail: &str) {}
    fn command(&mut self, _line: &str, _frame: Option<(u32, u32)>) {}
    fn rejected(&mut self, _code: &str, _message: &str) {}
    fn confirm(&mut self, _line: &str, _code: &str, _reason: &str) -> bool {
        false
    }
    fn hide_confirm(&mut self) {}
    fn poll_answer(&mut self) -> Option<bool> {
        None
    }
    fn outcome(&mut self, _line: &str, _ran: bool, _note: &str) {}
    fn finished(&mut self, _stop: &str, _turns: u32, _commands: u32) {}
    fn tick(&mut self) {}
}

#[cfg(target_os = "windows")]
pub use crate::win_overlay::WinOverlay;

/// On non-Windows hosts the overlay cannot open: [`WinOverlay::connect`]
/// fails and the run falls back to [`NoOverlay`].
#[cfg(not(target_os = "windows"))]
pub struct WinOverlay;

#[cfg(not(target_os = "windows"))]
impl WinOverlay {
    /// Always fails off Windows (the overlay is a Win32 window).
    pub fn connect() -> Result<Self, String> {
        Err("the overlay needs Windows".to_string())
    }
}

#[cfg(not(target_os = "windows"))]
impl Overlay for WinOverlay {
    fn state(&mut self, _status: Status, _caption: &str, _detail: &str) {}
    fn command(&mut self, _line: &str, _frame: Option<(u32, u32)>) {}
    fn rejected(&mut self, _code: &str, _message: &str) {}
    fn confirm(&mut self, _line: &str, _code: &str, _reason: &str) -> bool {
        false
    }
    fn hide_confirm(&mut self) {}
    fn poll_answer(&mut self) -> Option<bool> {
        None
    }
    fn outcome(&mut self, _line: &str, _ran: bool, _note: &str) {}
    fn finished(&mut self, _stop: &str, _turns: u32, _commands: u32) {}
    fn tick(&mut self) {}
}

/// Where a `click`/`move`/`double X Y` line acts on screen, and the ring's
/// label. `frame` is the size of the frame the brain saw; with none, a
/// 1280 px wide capture is assumed (as the macOS app does).
pub fn ring_point(
    line: &str,
    screen: (u16, u16),
    frame: Option<(u32, u32)>,
) -> Option<(i32, i32, &'static str)> {
    let mut parts = line.split_whitespace();
    let verb = parts.next()?;
    let label = match verb {
        "click" => "click",
        "move" => "move",
        "double" => "double",
        _ => return None,
    };
    let x: f64 = parts.next()?.parse().ok()?;
    let y: f64 = parts.next()?.parse().ok()?;
    let (sw, sh) = (f64::from(screen.0), f64::from(screen.1));
    let (sx, sy) = match frame {
        Some((fw, fh)) if fw > 0 && fh > 0 => (sw / f64::from(fw), sh / f64::from(fh)),
        _ => {
            let scale = sw / 1280.0;
            (scale, scale)
        }
    };
    Some(((x * sx).round() as i32, (y * sy).round() as i32, label))
}

/// Where the companion strip goes for a pointer at `pointer`: up-right of
/// the cursor, flipping left/below near the screen edges (as the macOS app).
pub fn companion_place(pointer: (i16, i16), screen: (u16, u16)) -> (i16, i16) {
    let (px, py) = (i32::from(pointer.0), i32::from(pointer.1));
    let (sw, sh) = (i32::from(screen.0), i32::from(screen.1));
    let (w, h) = (i32::from(COMPANION_WIDTH), i32::from(COMPANION_HEIGHT));
    let mut x = px + 20;
    if x + w > sw - 8 {
        x = px - w - 20;
    }
    let x = x.clamp(8, (sw - w - 8).max(8));
    let mut y = py - h - 20;
    if y < 8 {
        y = py + 20;
    }
    let y = y.clamp(8, (sh - h - 8).max(8));
    (x as i16, y as i16)
}

/// Where the confirmation strip goes for a pointer at `pointer` (as the
/// macOS app: next to the pointer, clamped inside the screen).
pub fn confirm_place(pointer: (i16, i16), screen: (u16, u16)) -> (i16, i16) {
    let (px, py) = (i32::from(pointer.0), i32::from(pointer.1));
    let (sw, sh) = (i32::from(screen.0), i32::from(screen.1));
    let x = (px + 20).clamp(8, (sw - i32::from(CONFIRM_WIDTH) - 8).max(8));
    let y =
        (py - i32::from(CONFIRM_HEIGHT) - 20).clamp(8, (sh - i32::from(CONFIRM_HEIGHT) - 8).max(8));
    (x as i16, y as i16)
}

/// `text` cut to at most `max_chars` characters, with `...` when it did not
/// fit.
pub fn clip(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    if max_chars <= 3 {
        return text.chars().take(max_chars).collect();
    }
    let mut cut: String = text.chars().take(max_chars - 3).collect();
    cut.push_str("...");
    cut
}

/// The quoted text of a `say "..."` or `done "..."` line.
pub fn quoted_text(line: &str, verb: &str) -> Option<String> {
    let prefix = format!("{verb} \"");
    let rest = line.strip_prefix(&prefix)?;
    rest.strip_suffix('"').map(str::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_ring_point_scales_frame_pixels_to_screen_pixels() {
        assert_eq!(
            ring_point("click 40 60", (1280, 800), Some((1280, 800))),
            Some((40, 60, "click"))
        );
        assert_eq!(
            ring_point("click 40 60", (1280, 800), Some((640, 400))),
            Some((80, 120, "click"))
        );
        assert_eq!(
            ring_point("move 40 60", (1280, 800), None),
            Some((40, 60, "move"))
        );
        assert_eq!(
            ring_point("double 10 20", (2560, 1600), None),
            Some((20, 40, "double"))
        );
        assert_eq!(ring_point("say \"hi\"", (1280, 800), None), None);
        assert_eq!(ring_point("click 40", (1280, 800), None), None);
        assert_eq!(ring_point("click a b", (1280, 800), None), None);
        assert_eq!(
            ring_point("click 40 60 70", (1280, 800), None),
            Some((40, 60, "click"))
        );
    }

    #[test]
    fn the_companion_sits_beside_the_pointer_and_flips_at_the_edges() {
        assert_eq!(
            companion_place((400, 300), (1280, 800)),
            (420, 300 - 66 - 20)
        );
        assert_eq!(
            companion_place((1200, 300), (1280, 800)),
            (1200 - 330 - 20, 214)
        );
        assert_eq!(companion_place((400, 50), (1280, 800)), (420, 70));
    }

    #[test]
    fn the_confirm_strip_is_clamped_inside_the_screen() {
        assert_eq!(confirm_place((400, 300), (1280, 800)), (420, 184));
        assert_eq!(confirm_place((1250, 100), (1280, 800)), (1280 - 368, 8));
        assert_eq!(confirm_place((400, 10), (1280, 800)), (420, 8));
    }

    #[test]
    fn confirm_hits_land_on_the_right_button() {
        assert_eq!(confirm_hit(10 + 48, 56 + 13), Some(true));
        assert_eq!(confirm_hit(112 + 24, 56 + 13), Some(false));
        assert_eq!(confirm_hit(5, 5), None);
        assert_eq!(confirm_hit(300, 90), None);
        assert_eq!(confirm_hit(10, 56), Some(true));
        assert_eq!(confirm_hit(105, 81), Some(true));
        assert_eq!(confirm_hit(106, 81), None);
    }

    #[test]
    fn long_text_is_clipped() {
        assert_eq!(clip("hello", 10), "hello");
        assert_eq!(clip("hello world", 8), "hello...");
        assert_eq!(clip("hello", 3), "hel");
    }

    #[test]
    fn a_say_or_done_line_gives_its_quoted_text() {
        assert_eq!(
            quoted_text("say \"Clicking the field\"", "say"),
            Some("Clicking the field".to_string())
        );
        assert_eq!(
            quoted_text("done \"all good\"", "done"),
            Some("all good".to_string())
        );
        assert_eq!(quoted_text("say \"unterminated", "say"), None);
        assert_eq!(quoted_text("click 1 2", "say"), None);
    }

    #[test]
    fn statuses_parse_and_have_distinct_colours() {
        for name in ["idle", "listening", "working", "done"] {
            let status = Status::from_name(name).expect("status");
            assert_eq!(status.as_str(), name);
        }
        assert!(Status::from_name("nope").is_none());
        assert_ne!(Status::Working.dot(), Status::Done.dot());
    }

    #[test]
    fn the_no_overlay_never_takes_a_confirmation() {
        let mut overlay = NoOverlay;
        assert!(!overlay.confirm("click 1 2", "confirm_click", "why"));
        assert_eq!(overlay.poll_answer(), None);
        assert!(!overlay.stop_requested());
    }
}
