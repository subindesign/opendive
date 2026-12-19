//! The X11 overlay — the Linux counterpart of the macOS app's
//! `app/Sources/OpenDive/Overlay.swift`: an override-redirect companion strip
//! (status dot, caption, detail) that sits next to the pointer, an action
//! ring where a `click`/`move`/`double` line is about to act, and a clickable
//! confirmation strip.
//!
//! Everything is drawn with core X11 requests on the client's own connection
//! (a core font for text, filled rectangles and arcs for the rest), so the
//! client stays toolkit-free: no GTK, no cairo. Colours are 24-bit TrueColor
//! pixel values (`0xRRGGBB`), as on a normal X11 desktop and on Xvfb.

use std::time::{Duration, Instant};

use x11rb::connection::Connection;
use x11rb::protocol::Event;
use x11rb::protocol::xproto::{
    self, Arc, AtomEnum, ChangeGCAux, ConfigureWindowAux, ConnectionExt as _, CreateGCAux,
    CreateWindowAux, EventMask, ImageFormat, PropMode, Rectangle, StackMode, WindowClass,
};
use x11rb::wrapper::ConnectionExt as _;

use crate::x11::{X11, X11Error};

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
const MAX_RINGS: usize = 8;
/// How often the overlay re-raises itself above other windows.
const RAISE_INTERVAL: Duration = Duration::from_millis(400);

// 24-bit TrueColor pixels (`0xRRGGBB`).
const PANEL: u32 = 0x1e1e1e;
const PANEL_BORDER: u32 = 0x3c3c3c;
const TEXT: u32 = 0xffffff;
const TEXT_DIM: u32 = 0x9a9a9a;
const RING: u32 = 0xff7326;
const RING_BACKING: u32 = 0x141414;
const CONFIRM_BG: u32 = 0x1a1a1a;
const CONFIRM_BORDER: u32 = 0xc8c832;
const BUTTON: u32 = 0x414141;
const BUTTON_BORDER: u32 = 0x7a7a7a;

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

    /// Parse a status name (for `opendive-linux overlay --status`).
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

/// The do-nothing overlay: no `--overlay`, or no X display. A confirmation
/// is not taken by it (the run loop answers it with `--auto-confirm` or no).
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

/// The fields of one override-redirect window the overlay creates.
struct WindowSpec<'a> {
    title: &'a str,
    x: i16,
    y: i16,
    width: u16,
    height: u16,
    background: u32,
    events: EventMask,
}

struct Ring {
    window: xproto::Window,
    at: Instant,
}

struct Grab {
    depth: u8,
    data: Vec<u8>,
}

/// The X11 overlay: one connection, one GC, a core font, and at most one
/// companion strip, eight action rings and one confirmation strip on screen.
pub struct X11Overlay {
    x11: X11,
    gc: xproto::Gcontext,
    font: Option<xproto::Font>,
    font_name: Option<&'static str>,
    char_width: i16,
    ascent: i16,
    companion: Option<xproto::Window>,
    companion_shown: bool,
    status: Status,
    caption: String,
    detail: String,
    hide_at: Option<Instant>,
    rings: Vec<Ring>,
    confirm: Option<xproto::Window>,
    answer: Option<bool>,
    last_raise: Instant,
}

impl X11Overlay {
    /// Connect to the display named by `DISPLAY` and open a core font.
    pub fn connect() -> Result<Self, X11Error> {
        let x11 = X11::connect()?;
        let (font, font_name, char_width, ascent) = open_core_font(x11.conn())?;
        let gc = x11.conn().generate_id().map_err(proto)?;
        let mut aux = CreateGCAux::new()
            .foreground(PANEL)
            .background(PANEL)
            .line_width(1u32);
        if let Some(fid) = font {
            aux = aux.font(fid);
        }
        x11.conn()
            .create_gc(gc, x11.root_window(), &aux)
            .map_err(proto)?;
        x11.conn().flush().map_err(proto)?;
        Ok(Self {
            x11,
            gc,
            font,
            font_name,
            char_width,
            ascent,
            companion: None,
            companion_shown: false,
            status: Status::Idle,
            caption: String::new(),
            detail: String::new(),
            hide_at: None,
            rings: Vec::new(),
            confirm: None,
            answer: None,
            last_raise: Instant::now(),
        })
    }

    /// The core font's name, when one was opened (`fixed`, `6x13`, `9x15`).
    pub fn font(&self) -> Option<&str> {
        self.font_name
    }

    /// The companion window's id, once it exists.
    pub fn companion_window(&self) -> Option<u32> {
        self.companion
    }

    /// The confirmation strip's window id while it is up.
    pub fn confirm_window(&self) -> Option<u32> {
        self.confirm
    }

    /// The action ring window ids on screen.
    pub fn ring_windows(&self) -> Vec<u32> {
        self.rings.iter().map(|ring| ring.window).collect()
    }

    fn create_window(&self, spec: &WindowSpec<'_>) -> Result<xproto::Window, X11Error> {
        let conn = self.x11.conn();
        let wid = conn.generate_id().map_err(proto)?;
        let aux = CreateWindowAux::new()
            .background_pixel(spec.background)
            .override_redirect(1)
            .event_mask(spec.events)
            .border_pixel(0);
        conn.create_window(
            x11rb::COPY_DEPTH_FROM_PARENT,
            wid,
            self.x11.root_window(),
            spec.x,
            spec.y,
            spec.width,
            spec.height,
            0,
            WindowClass::COPY_FROM_PARENT,
            x11rb::COPY_FROM_PARENT,
            &aux,
        )
        .map_err(proto)?;
        conn.change_property8(
            PropMode::REPLACE,
            wid,
            AtomEnum::WM_NAME,
            AtomEnum::STRING,
            spec.title.as_bytes(),
        )
        .map_err(proto)?;
        Ok(wid)
    }

    fn raise(&self, win: xproto::Window) -> Result<(), X11Error> {
        self.x11
            .conn()
            .configure_window(win, &ConfigureWindowAux::new().stack_mode(StackMode::ABOVE))
            .map_err(proto)?;
        Ok(())
    }

    fn flush(&self) -> Result<(), X11Error> {
        self.x11.conn().flush().map_err(proto)
    }

    fn set_fg(&self, colour: u32) -> Result<(), X11Error> {
        self.x11
            .conn()
            .change_gc(
                self.gc,
                &ChangeGCAux::new().foreground(colour).line_width(1u32),
            )
            .map_err(proto)?;
        Ok(())
    }

    fn fill(
        &self,
        win: xproto::Window,
        x: i16,
        y: i16,
        width: u16,
        height: u16,
        colour: u32,
    ) -> Result<(), X11Error> {
        self.set_fg(colour)?;
        self.x11
            .conn()
            .poly_fill_rectangle(
                win,
                self.gc,
                &[Rectangle {
                    x,
                    y,
                    width,
                    height,
                }],
            )
            .map_err(proto)?;
        Ok(())
    }

    fn outline(
        &self,
        win: xproto::Window,
        x: i16,
        y: i16,
        width: u16,
        height: u16,
        colour: u32,
    ) -> Result<(), X11Error> {
        // PolyRectangle draws along x + width and y + height: keep the last
        // pixel inside the window.
        let rect = Rectangle {
            x,
            y,
            width: width.saturating_sub(1),
            height: height.saturating_sub(1),
        };
        self.set_fg(colour)?;
        self.x11
            .conn()
            .poly_rectangle(win, self.gc, &[rect])
            .map_err(proto)?;
        Ok(())
    }

    fn text(
        &self,
        win: xproto::Window,
        x: i16,
        baseline: i16,
        text: &str,
        colour: u32,
    ) -> Result<(), X11Error> {
        if self.font.is_none() {
            return Ok(());
        }
        self.set_fg(colour)?;
        self.x11
            .conn()
            .image_text8(win, self.gc, x, baseline, &latin1(text))
            .map_err(proto)?;
        Ok(())
    }

    /// How many font characters fit in `width` pixels.
    fn line_chars(&self, width: u16) -> usize {
        let char_width = self.char_width.max(1) as u16;
        usize::from((width / char_width).max(1))
    }

    fn pointer(&self) -> (i16, i16) {
        self.x11
            .conn()
            .query_pointer(self.x11.root_window())
            .ok()
            .and_then(|cookie| cookie.reply().ok())
            .map(|reply| (reply.root_x, reply.root_y))
            .unwrap_or((self.x11.width as i16 / 2, self.x11.height as i16 / 2))
    }

    fn grab(&self, x: i16, y: i16, width: u16, height: u16) -> Result<Grab, X11Error> {
        let reply = self
            .x11
            .conn()
            .get_image(
                ImageFormat::Z_PIXMAP,
                self.x11.root_window(),
                x,
                y,
                width,
                height,
                u32::MAX,
            )
            .map_err(proto)?
            .reply()
            .map_err(proto)?;
        Ok(Grab {
            depth: reply.depth,
            data: reply.data,
        })
    }

    /// Place the companion next to the pointer, (re)paint it and raise it.
    fn show_companion(&mut self) -> Result<(), X11Error> {
        let (x, y) = companion_place(self.pointer(), (self.x11.width, self.x11.height));
        let win = match self.companion {
            Some(win) => {
                self.x11
                    .conn()
                    .configure_window(
                        win,
                        &ConfigureWindowAux::new().x(i32::from(x)).y(i32::from(y)),
                    )
                    .map_err(proto)?;
                win
            }
            None => {
                let win = self.create_window(&WindowSpec {
                    title: "opendive-companion",
                    x,
                    y,
                    width: COMPANION_WIDTH,
                    height: COMPANION_HEIGHT,
                    background: PANEL,
                    events: EventMask::NO_EVENT,
                })?;
                self.companion = Some(win);
                win
            }
        };
        if !self.companion_shown {
            self.x11.conn().map_window(win).map_err(proto)?;
            self.companion_shown = true;
        }
        self.raise(win)?;
        self.paint_companion()?;
        self.flush()
    }

    fn paint_companion(&self) -> Result<(), X11Error> {
        let Some(win) = self.companion else {
            return Ok(());
        };
        self.fill(win, 0, 0, COMPANION_WIDTH, COMPANION_HEIGHT, PANEL)?;
        self.outline(win, 0, 0, COMPANION_WIDTH, COMPANION_HEIGHT, PANEL_BORDER)?;
        // The status dot: an 8 px circle at (13, 15).
        self.x11
            .conn()
            .change_gc(
                self.gc,
                &ChangeGCAux::new()
                    .foreground(self.status.dot())
                    .line_width(1u32),
            )
            .map_err(proto)?;
        self.x11
            .conn()
            .poly_fill_arc(
                win,
                self.gc,
                &[Arc {
                    x: 13,
                    y: 15,
                    width: 8,
                    height: 8,
                    angle1: 0,
                    angle2: 360 * 64,
                }],
            )
            .map_err(proto)?;
        let max_chars = self.line_chars(COMPANION_WIDTH - 40);
        let (caption, colour) = if self.caption.is_empty() {
            (self.status.as_str(), TEXT_DIM)
        } else {
            (self.caption.as_str(), TEXT)
        };
        self.text(win, 30, 23, &clip(caption, max_chars), colour)?;
        if !self.detail.is_empty() {
            self.text(win, 30, 41, &clip(&self.detail, max_chars), TEXT_DIM)?;
        }
        Ok(())
    }

    /// Show the action ring for a `click`/`move`/`double X Y` line.
    fn show_ring(&mut self, line: &str, frame: Option<(u32, u32)>) -> Result<(), X11Error> {
        let Some((px, py, label)) = ring_point(line, (self.x11.width, self.x11.height), frame)
        else {
            return Ok(());
        };
        let screen_w = i32::from(self.x11.width);
        let screen_h = i32::from(self.x11.height);
        let ox =
            (px - i32::from(RING_WIDTH / 2)).clamp(0, (screen_w - i32::from(RING_WIDTH)).max(0));
        let oy = (py - 26).clamp(0, (screen_h - i32::from(RING_HEIGHT)).max(0));
        let win = self.create_window(&WindowSpec {
            title: "opendive-ring",
            x: ox as i16,
            y: oy as i16,
            width: RING_WIDTH,
            height: RING_HEIGHT,
            background: RING_BACKING,
            events: EventMask::NO_EVENT,
        })?;
        // Snapshot the screen behind the ring so it reads as a HUD without a
        // compositor (best effort: the dark backing stays when the grab fails).
        if let Ok(shot) = self.grab(ox as i16, oy as i16, RING_WIDTH, RING_HEIGHT) {
            let _ = self.x11.conn().put_image(
                ImageFormat::Z_PIXMAP,
                win,
                self.gc,
                RING_WIDTH,
                RING_HEIGHT,
                0,
                0,
                0,
                shot.depth,
                &shot.data,
            );
        }
        // Ring: a 44 px circle centred at (36, 26) and a 6 px dot at its centre.
        self.x11
            .conn()
            .change_gc(
                self.gc,
                &ChangeGCAux::new().foreground(RING).line_width(3u32),
            )
            .map_err(proto)?;
        self.x11
            .conn()
            .poly_arc(
                win,
                self.gc,
                &[Arc {
                    x: 14,
                    y: 4,
                    width: 44,
                    height: 44,
                    angle1: 0,
                    angle2: 360 * 64,
                }],
            )
            .map_err(proto)?;
        self.x11
            .conn()
            .change_gc(
                self.gc,
                &ChangeGCAux::new().foreground(RING).line_width(1u32),
            )
            .map_err(proto)?;
        self.x11
            .conn()
            .poly_fill_arc(
                win,
                self.gc,
                &[Arc {
                    x: 33,
                    y: 23,
                    width: 6,
                    height: 6,
                    angle1: 0,
                    angle2: 360 * 64,
                }],
            )
            .map_err(proto)?;
        // The label in a dark bar under the ring.
        self.fill(win, 4, 50, RING_WIDTH - 8, 18, PANEL)?;
        let text_width = label.chars().count() as i16 * self.char_width;
        let tx = (RING_WIDTH as i16 - text_width) / 2;
        let baseline = 50 + 2 + self.ascent;
        let max_chars = self.line_chars(RING_WIDTH - 8);
        self.text(win, tx, baseline, &clip(label, max_chars), TEXT)?;
        self.x11.conn().map_window(win).map_err(proto)?;
        self.raise(win)?;
        self.flush()?;
        self.rings.push(Ring {
            window: win,
            at: Instant::now(),
        });
        while self.rings.len() > MAX_RINGS {
            let old = self.rings.remove(0);
            let _ = self.x11.conn().destroy_window(old.window);
        }
        Ok(())
    }

    /// Show the confirmation strip next to the pointer.
    fn show_confirm(&mut self, line: &str, code: &str, reason: &str) -> Result<(), X11Error> {
        self.hide_confirm();
        let (x, y) = confirm_place(self.pointer(), (self.x11.width, self.x11.height));
        let win = self.create_window(&WindowSpec {
            title: "opendive-confirm",
            x,
            y,
            width: CONFIRM_WIDTH,
            height: CONFIRM_HEIGHT,
            background: CONFIRM_BG,
            events: EventMask::BUTTON_PRESS,
        })?;
        self.confirm = Some(win);
        self.answer = None;
        self.fill(win, 0, 0, CONFIRM_WIDTH, CONFIRM_HEIGHT, CONFIRM_BG)?;
        self.outline(win, 0, 0, CONFIRM_WIDTH, CONFIRM_HEIGHT, CONFIRM_BORDER)?;
        let max_chars = self.line_chars(CONFIRM_WIDTH - 20);
        self.text(win, 10, 22, &clip(&format!("Run {line}?"), max_chars), TEXT)?;
        self.text(
            win,
            10,
            40,
            &clip(&format!("{code}: {reason}"), max_chars),
            TEXT_DIM,
        )?;
        for (rect, label) in [(YES_BUTTON, "Yes, run it"), (NO_BUTTON, "No")] {
            self.fill(win, rect.x, rect.y, rect.width, rect.height, BUTTON)?;
            self.outline(win, rect.x, rect.y, rect.width, rect.height, BUTTON_BORDER)?;
            let text_width = label.chars().count() as i16 * self.char_width;
            let tx = rect.x + (rect.width as i16 - text_width) / 2;
            let ty = rect.y + 6 + self.ascent;
            self.text(win, tx, ty, label, TEXT)?;
        }
        self.x11.conn().map_window(win).map_err(proto)?;
        self.raise(win)?;
        self.flush()
    }
}

impl Overlay for X11Overlay {
    fn state(&mut self, status: Status, caption: &str, detail: &str) {
        self.status = status;
        self.caption = caption.to_string();
        self.detail = detail.to_string();
        self.hide_at = None;
        let _ = self.show_companion();
    }

    fn command(&mut self, line: &str, frame: Option<(u32, u32)>) {
        self.detail = line.to_string();
        if let Some(text) = quoted_text(line, "say").or_else(|| quoted_text(line, "done")) {
            self.caption = text;
        }
        let _ = self.show_ring(line, frame);
        let _ = self.show_companion();
    }

    fn rejected(&mut self, code: &str, message: &str) {
        self.detail = format!("✗ {code} — {message}");
        let _ = self.show_companion();
    }

    fn confirm(&mut self, line: &str, code: &str, reason: &str) -> bool {
        self.show_confirm(line, code, reason).is_ok()
    }

    fn hide_confirm(&mut self) {
        if let Some(win) = self.confirm.take() {
            let _ = self.x11.conn().destroy_window(win);
            let _ = self.x11.conn().flush();
        }
        self.answer = None;
    }

    fn poll_answer(&mut self) -> Option<bool> {
        while let Ok(Some(event)) = self.x11.conn().poll_for_event() {
            if let Event::ButtonPress(press) = event
                && Some(press.event) == self.confirm
            {
                self.answer = confirm_hit(press.event_x, press.event_y);
            }
        }
        self.answer
    }

    fn outcome(&mut self, line: &str, ran: bool, note: &str) {
        self.hide_confirm();
        self.detail = if ran {
            format!("✓ ran {line}")
        } else if note.is_empty() {
            "✗ not run".to_string()
        } else {
            format!("✗ {note}")
        };
        let _ = self.show_companion();
    }

    fn finished(&mut self, stop: &str, turns: u32, commands: u32) {
        self.hide_confirm();
        self.status = Status::Done;
        self.detail = format!("stop {stop} · {turns} turns · {commands} commands");
        let _ = self.show_companion();
        self.hide_at = Some(Instant::now() + DONE_LIFETIME);
    }

    fn tick(&mut self) {
        let now = Instant::now();
        let mut expired = Vec::new();
        self.rings.retain(|ring| {
            if now.duration_since(ring.at) >= RING_LIFETIME {
                expired.push(ring.window);
                false
            } else {
                true
            }
        });
        for win in expired {
            let _ = self.x11.conn().destroy_window(win);
        }
        if let Some(at) = self.hide_at
            && now >= at
        {
            self.hide_at = None;
            if self.companion_shown
                && let Some(win) = self.companion
            {
                self.companion_shown = false;
                let _ = self.x11.conn().unmap_window(win);
            }
        }
        if now.duration_since(self.last_raise) >= RAISE_INTERVAL {
            self.last_raise = now;
            // The confirmation strip stays above the companion.
            if self.companion_shown
                && let Some(win) = self.companion
            {
                let _ = self.raise(win);
            }
            if let Some(win) = self.confirm {
                let _ = self.raise(win);
            }
        }
        let _ = self.flush();
    }
}

impl Drop for X11Overlay {
    fn drop(&mut self) {
        let conn = self.x11.conn();
        for ring in &self.rings {
            let _ = conn.destroy_window(ring.window);
        }
        for win in [self.companion, self.confirm].into_iter().flatten() {
            let _ = conn.destroy_window(win);
        }
        if let Some(font) = self.font {
            let _ = conn.close_font(font);
        }
        let _ = conn.free_gc(self.gc);
        let _ = conn.flush();
    }
}

fn proto<E: std::fmt::Display>(error: E) -> X11Error {
    X11Error::Protocol(error.to_string())
}

/// Open the first core font that exists (`fixed` is 6x13 on a stock X
/// server). Returns the font, its name, the character width and the ascent;
/// with no font at all the overlay still draws its shapes and no text.
type CoreFont = (Option<xproto::Font>, Option<&'static str>, i16, i16);

fn open_core_font(conn: &x11rb::rust_connection::RustConnection) -> Result<CoreFont, X11Error> {
    for name in ["fixed", "6x13", "9x15"] {
        let fid = conn.generate_id().map_err(proto)?;
        let cookie = conn.open_font(fid, name.as_bytes()).map_err(proto)?;
        if cookie.check().is_err() {
            continue;
        }
        let (char_width, ascent) = match conn.query_font(fid).map_err(proto)?.reply() {
            Ok(reply) => (
                reply.max_bounds.character_width.max(1),
                reply.font_ascent.max(1),
            ),
            Err(_) => (6, 11),
        };
        return Ok((Some(fid), Some(name), char_width, ascent));
    }
    Ok((None, None, 6, 11))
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

/// Text as bytes a core X11 font can draw (ISO-8859-1; a few symbols are
/// transliterated, anything else becomes `?`).
pub fn latin1(text: &str) -> Vec<u8> {
    text.chars()
        .map(|c| match c {
            '✓' => b'+',
            '✗' => b'x',
            '—' => b'-',
            '\t' => b' ',
            c if (' '..='~').contains(&c) => c as u8,
            c if (0xa0..=0xff).contains(&(c as u32)) => c as u8,
            _ => b'?',
        })
        .collect()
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
    fn long_text_is_clipped_and_symbols_are_transliterated() {
        assert_eq!(clip("hello", 10), "hello");
        assert_eq!(clip("hello world", 8), "hello...");
        assert_eq!(clip("hello", 3), "hel");
        assert_eq!(
            latin1("✓ ran · ok"),
            vec![b'+', b' ', b'r', b'a', b'n', b' ', 0xb7, b' ', b'o', b'k']
        );
        assert_eq!(latin1("한"), vec![b'?']);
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
}
