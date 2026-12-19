//! The X11 backend: screen capture (`GetImage` on the root window) and input
//! (`XTEST` fake events). Wayland capture lives in [`crate::portal`] +
//! [`crate::wayland`], chosen by [`crate::capture`].

use std::time::{Duration, Instant};

use x11rb::connection::{Connection, RequestConnection};
use x11rb::protocol::xproto::{self, ConnectionExt as _, ImageFormat};
use x11rb::protocol::xtest;
use x11rb::rust_connection::RustConnection;

use crate::frame::Frame;
use crate::keys::{self, Keymap};
use crate::plan::{Button, Step};

/// The longest a single wait slice sleeps before re-checking the stop
/// callback and the deadline.
pub const WAIT_SLICE: Duration = Duration::from_millis(50);

/// How a `wait MS` step ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SleepOutcome {
    /// The whole (clamped) wait elapsed.
    Done,
    /// The stop callback fired before the wait ended.
    Stopped,
    /// The caller's deadline passed before the wait ended.
    Deadline,
}

/// Sleep `ms` (clamped to [`crate::plan::MAX_WAIT_MS`]) in [`WAIT_SLICE`]
/// slices, polling `should_stop` and `deadline` between slices so a long
/// plan wait can never delay the stop switch or the run deadline.
pub fn sleep_interruptible(
    ms: u32,
    deadline: Instant,
    should_stop: &mut dyn FnMut() -> bool,
) -> SleepOutcome {
    let mut remaining = Duration::from_millis(u64::from(crate::plan::clamp_wait_ms(ms)));
    while !remaining.is_zero() {
        if should_stop() {
            return SleepOutcome::Stopped;
        }
        let now = Instant::now();
        if now >= deadline {
            return SleepOutcome::Deadline;
        }
        let slice = remaining.min(WAIT_SLICE).min(deadline - now);
        std::thread::sleep(slice);
        remaining = remaining.saturating_sub(slice);
    }
    if should_stop() {
        SleepOutcome::Stopped
    } else {
        SleepOutcome::Done
    }
}

/// What can go wrong talking to the X server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum X11Error {
    /// No X display (is `DISPLAY` set?).
    Connect(String),
    /// An X request failed.
    Protocol(String),
    /// A pixel format this client cannot convert.
    Unsupported(String),
    /// A `wait` step was interrupted by the stop callback.
    Stopped,
    /// A `wait` step would run past the plan's deadline.
    Deadline,
}

impl std::fmt::Display for X11Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            X11Error::Connect(message) => write!(f, "x11 connect: {message}"),
            X11Error::Protocol(message) => write!(f, "x11 protocol: {message}"),
            X11Error::Unsupported(message) => write!(f, "x11 unsupported: {message}"),
            X11Error::Stopped => write!(f, "x11 stopped"),
            X11Error::Deadline => write!(f, "x11 deadline exceeded"),
        }
    }
}

impl std::error::Error for X11Error {}

fn proto<E: std::fmt::Display>(error: E) -> X11Error {
    X11Error::Protocol(error.to_string())
}

/// An open X11 connection with the screen's root window.
pub struct X11 {
    conn: RustConnection,
    root: xproto::Window,
    /// Screen width in pixels.
    pub width: u16,
    /// Screen height in pixels.
    pub height: u16,
}

impl X11 {
    /// Connect to the display named by `DISPLAY`.
    pub fn connect() -> Result<Self, X11Error> {
        let (conn, screen_num) =
            x11rb::connect(None).map_err(|error| X11Error::Connect(error.to_string()))?;
        let screen = conn
            .setup()
            .roots
            .get(screen_num)
            .ok_or_else(|| X11Error::Connect(format!("screen {screen_num} not in setup")))?;
        let (root, width, height) = (screen.root, screen.width_in_pixels, screen.height_in_pixels);
        Ok(Self {
            conn,
            root,
            width,
            height,
        })
    }

    /// The X connection (for the overlay's drawing requests).
    pub fn conn(&self) -> &RustConnection {
        &self.conn
    }

    /// The screen's root window.
    pub fn root_window(&self) -> xproto::Window {
        self.root
    }

    /// True when the X server offers the XTEST extension (fake input).
    pub fn has_xtest(&self) -> bool {
        matches!(
            self.conn.extension_information(xtest::X11_EXTENSION_NAME),
            Ok(Some(_))
        )
    }

    /// Grab the whole screen as packed RGB.
    pub fn capture(&self) -> Result<Frame, X11Error> {
        let reply = self
            .conn
            .get_image(
                ImageFormat::Z_PIXMAP,
                self.root,
                0,
                0,
                self.width,
                self.height,
                u32::MAX,
            )
            .map_err(proto)?
            .reply()
            .map_err(proto)?;
        let bits_per_pixel = self
            .conn
            .setup()
            .pixmap_formats
            .iter()
            .find(|format| format.depth == reply.depth)
            .map(|format| format.bits_per_pixel)
            .ok_or_else(|| {
                X11Error::Unsupported(format!("no pixmap format for depth {}", reply.depth))
            })?;
        let rgb = bgrx_to_rgb(
            &reply.data,
            usize::from(self.width),
            usize::from(self.height),
            bits_per_pixel,
        )?;
        Ok(Frame {
            width: u32::from(self.width),
            height: u32::from(self.height),
            rgb,
        })
    }

    /// The display's keyboard mapping (keysym → keycode).
    pub fn keymap(&self) -> Result<Keymap, X11Error> {
        let setup = self.conn.setup();
        let count = setup.max_keycode - setup.min_keycode + 1;
        let reply = self
            .conn
            .get_keyboard_mapping(setup.min_keycode, count)
            .map_err(proto)?
            .reply()
            .map_err(proto)?;
        Ok(Keymap::from_mapping(
            setup.min_keycode,
            usize::from(reply.keysyms_per_keycode),
            &reply.keysyms,
        ))
    }

    fn fake(&self, event: u8, detail: u8, x: i16, y: i16) -> Result<(), X11Error> {
        xtest::fake_input(
            &self.conn,
            event,
            detail,
            x11rb::CURRENT_TIME,
            self.root,
            x,
            y,
            0,
        )
        .map_err(proto)?
        .check()
        .map_err(proto)?;
        Ok(())
    }

    fn flush(&self) -> Result<(), X11Error> {
        self.conn.flush().map_err(proto)
    }

    /// Move the pointer to (`x`, `y`) in screen pixels.
    pub fn move_pointer(&self, x: i16, y: i16) -> Result<(), X11Error> {
        self.fake(xproto::MOTION_NOTIFY_EVENT, 0, x, y)?;
        self.flush()
    }

    /// Press or release a mouse button.
    pub fn button(&self, button: Button, down: bool) -> Result<(), X11Error> {
        let event = if down {
            xproto::BUTTON_PRESS_EVENT
        } else {
            xproto::BUTTON_RELEASE_EVENT
        };
        self.fake(event, button.x11_number(), 0, 0)?;
        self.flush()
    }

    /// Press or release a key by X11 keycode.
    pub fn keycode(&self, keycode: u8, down: bool) -> Result<(), X11Error> {
        let event = if down {
            xproto::KEY_PRESS_EVENT
        } else {
            xproto::KEY_RELEASE_EVENT
        };
        self.fake(event, keycode, 0, 0)?;
        self.flush()
    }

    /// Press or release a key by grammar name (`cmd`, `return`, `t`, …).
    pub fn key(&self, name: &str, down: bool, keymap: &Keymap) -> Result<(), X11Error> {
        let sym = keys::keysym(name)
            .ok_or_else(|| X11Error::Unsupported(format!("no X11 keysym for key {name:?}")))?;
        let (keycode, _) = keymap.lookup(sym).ok_or_else(|| {
            X11Error::Unsupported(format!("key {name:?} is not on this keyboard"))
        })?;
        self.keycode(keycode, down)
    }

    /// Type printable ASCII text: each character's keycode, with Shift when
    /// the keysym lives in the shifted column.
    pub fn type_text(&self, text: &str, keymap: &Keymap) -> Result<(), X11Error> {
        let shift = keymap.lookup(0xffe1).map(|(code, _)| code);
        for c in text.chars() {
            let sym = keys::text_keysym(c)
                .ok_or_else(|| X11Error::Unsupported(format!("cannot type character {c:?}")))?;
            let (keycode, needs_shift) = keymap.lookup(sym).ok_or_else(|| {
                X11Error::Unsupported(format!("no keycode for {c:?} on this keyboard"))
            })?;
            if needs_shift {
                let shift = shift.ok_or_else(|| {
                    X11Error::Unsupported("shift key missing from the keyboard map".to_string())
                })?;
                self.keycode(shift, true)?;
            }
            self.keycode(keycode, true)?;
            self.keycode(keycode, false)?;
            if needs_shift {
                let shift = shift.ok_or_else(|| {
                    X11Error::Unsupported("shift key missing from the keyboard map".to_string())
                })?;
                self.keycode(shift, false)?;
            }
        }
        Ok(())
    }

    /// Scroll wheel buttons: X core button 4/5 = up/down, 6/7 = left/right.
    /// Positive `dy` scrolls down, positive `dx` scrolls right (as in the core).
    pub fn scroll(&self, dx: i32, dy: i32) -> Result<(), X11Error> {
        let wheel = |delta: i32, positive: u8, negative: u8| -> Vec<u8> {
            let button = if delta > 0 { positive } else { negative };
            std::iter::repeat_n(button, delta.unsigned_abs().clamp(1, 20) as usize).collect()
        };
        for button in wheel(dy, 5, 4).into_iter().chain(wheel(dx, 7, 6)) {
            self.fake(xproto::BUTTON_PRESS_EVENT, button, 0, 0)?;
            self.fake(xproto::BUTTON_RELEASE_EVENT, button, 0, 0)?;
        }
        self.flush()
    }

    /// Grab `keycode` in every lock-modifier variant (Caps Lock, Num Lock) so
    /// its presses arrive on this connection whatever window has focus — the
    /// client kill switch's Escape.
    pub fn grab_key(&self, keycode: u8) -> Result<(), X11Error> {
        let variants = [
            xproto::ModMask::from(0u16),
            xproto::ModMask::LOCK,
            xproto::ModMask::M2,
            xproto::ModMask::LOCK | xproto::ModMask::M2,
        ];
        for modifiers in variants {
            self.conn
                .grab_key(
                    true,
                    self.root,
                    modifiers,
                    keycode,
                    xproto::GrabMode::ASYNC,
                    xproto::GrabMode::ASYNC,
                )
                .map_err(proto)?
                .check()
                .map_err(proto)?;
        }
        self.flush()
    }

    /// Drain this connection's queued events; the number of presses of
    /// `keycode` since the last call.
    pub fn key_presses(&self, keycode: u8) -> Result<u32, X11Error> {
        let mut count = 0;
        while let Some(event) = self.conn.poll_for_event().map_err(proto)? {
            match event {
                x11rb::protocol::Event::KeyPress(press) if press.detail == keycode => count += 1,
                _ => {}
            }
        }
        Ok(count)
    }

    /// Post one step of an event plan. `deadline` bounds the plan and
    /// `should_stop` interrupts a `wait` between short slices.
    pub fn apply(
        &self,
        step: &Step,
        keymap: &Keymap,
        deadline: Instant,
        should_stop: &mut dyn FnMut() -> bool,
    ) -> Result<(), X11Error> {
        match step {
            Step::Move { x, y } => self.move_pointer(
                i16::try_from(*x).unwrap_or(i16::MAX),
                i16::try_from(*y).unwrap_or(i16::MAX),
            ),
            Step::Down(button) => self.button(*button, true),
            Step::Up(button) => self.button(*button, false),
            Step::Scroll { dx, dy } => self.scroll(*dx, *dy),
            Step::KeyDown(name) => self.key(name, true, keymap),
            Step::KeyUp(name) => self.key(name, false, keymap),
            Step::Type(text) => self.type_text(text, keymap),
            Step::Wait(ms) => match sleep_interruptible(*ms, deadline, should_stop) {
                SleepOutcome::Done => Ok(()),
                SleepOutcome::Stopped => Err(X11Error::Stopped),
                SleepOutcome::Deadline => Err(X11Error::Deadline),
            },
            Step::ReleaseAll => self.flush(),
            Step::NotInput(_) => Ok(()),
        }
    }
}

/// A change-gated X11 frame source for the run loop: at most one grab per
/// interval, dropped by the 64×64 thumbnail gate, downscaled to `max_edge`
/// and encoded as JPEG at quality 70 (as the macOS app does).
pub struct X11Frames {
    x11: X11,
    gate: crate::frame::ChangeGate,
    max_edge: u32,
    quality: u8,
    interval: std::time::Duration,
    next_due: std::time::Instant,
}

impl X11Frames {
    /// Frame source over `x11` at `fps` (at least 0.5), longest edge `max_edge`.
    pub fn new(x11: X11, fps: f32, max_edge: u32) -> Self {
        let fps = f64::from(fps.max(0.5));
        Self {
            x11,
            gate: crate::frame::ChangeGate::new(),
            max_edge,
            quality: 70,
            interval: std::time::Duration::from_secs_f64(1.0 / fps),
            next_due: std::time::Instant::now(),
        }
    }

    /// The X11 connection (for `doctor`-style checks after making a source).
    pub fn x11(&self) -> &X11 {
        &self.x11
    }
}

impl crate::frame::Frames for X11Frames {
    fn poll(&mut self) -> Option<crate::frame::Shot> {
        let now = std::time::Instant::now();
        if now < self.next_due {
            return None;
        }
        self.next_due = now + self.interval;
        let frame = self.x11.capture().ok()?;
        if !self.gate.changed(&frame) {
            return None;
        }
        let scaled = frame.downscale(self.max_edge);
        let jpeg = scaled.jpeg(self.quality).ok()?;
        Some(crate::frame::Shot {
            jpeg,
            width: scaled.width,
            height: scaled.height,
            ts: crate::client::epoch_now(),
        })
    }
}

/// Convert an X11 `ZPixmap` buffer (BGRX24/32, LSB-first) to packed RGB.
pub fn bgrx_to_rgb(
    data: &[u8],
    width: usize,
    height: usize,
    bits_per_pixel: u8,
) -> Result<Vec<u8>, X11Error> {
    let bytes_per_pixel = usize::from(bits_per_pixel / 8);
    let needed = width * height * bytes_per_pixel;
    if bytes_per_pixel == 0 || data.len() < needed {
        return Err(X11Error::Unsupported(format!(
            "{bits_per_pixel} bits per pixel needs {needed} bytes, got {}",
            data.len()
        )));
    }
    let mut rgb = Vec::with_capacity(width * height * 3);
    match bits_per_pixel {
        32 | 24 => {
            for pixel in data[..needed].chunks_exact(bytes_per_pixel) {
                rgb.push(pixel[2]);
                rgb.push(pixel[1]);
                rgb.push(pixel[0]);
            }
        }
        16 => {
            for pixel in data[..needed].as_chunks::<2>().0 {
                let value = u16::from_le_bytes(*pixel);
                let r = (value >> 11) & 0x1f;
                let g = (value >> 5) & 0x3f;
                let b = value & 0x1f;
                rgb.push(((r << 3) | (r >> 2)) as u8);
                rgb.push(((g << 2) | (g >> 4)) as u8);
                rgb.push(((b << 3) | (b >> 2)) as u8);
            }
        }
        other => {
            return Err(X11Error::Unsupported(format!(
                "{other} bits per pixel is not supported"
            )));
        }
    }
    Ok(rgb)
}

impl std::fmt::Debug for X11 {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("X11")
            .field("root", &self.root)
            .field("width", &self.width)
            .field("height", &self.height)
            .finish()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bgrx32_becomes_rgb() {
        let data = [10u8, 20, 30, 0, 40, 50, 60, 255];
        let rgb = bgrx_to_rgb(&data, 2, 1, 32).expect("rgb");
        assert_eq!(rgb, vec![30, 20, 10, 60, 50, 40]);
    }

    #[test]
    fn bgr24_becomes_rgb() {
        let data = [10u8, 20, 30, 40, 50, 60];
        let rgb = bgrx_to_rgb(&data, 2, 1, 24).expect("rgb");
        assert_eq!(rgb, vec![30, 20, 10, 60, 50, 40]);
    }

    #[test]
    fn rgb565_expands() {
        // 0xF800 = pure red in RGB565
        let rgb = bgrx_to_rgb(&[0x00, 0xf8], 1, 1, 16).expect("rgb");
        assert_eq!(rgb, vec![255, 0, 0]);
    }

    #[test]
    fn short_or_odd_formats_are_refused() {
        assert!(matches!(
            bgrx_to_rgb(&[0; 3], 1, 1, 32),
            Err(X11Error::Unsupported(_))
        ));
        assert!(matches!(
            bgrx_to_rgb(&[0; 8], 1, 1, 8),
            Err(X11Error::Unsupported(_))
        ));
    }

    #[test]
    fn sleep_interruptible_clamps_and_stops_promptly() {
        // A stop callback aborts a long wait before the first slice is over.
        let started = Instant::now();
        let outcome = sleep_interruptible(60_000, started + Duration::from_secs(30), &mut || true);
        assert_eq!(outcome, SleepOutcome::Stopped);
        assert!(
            started.elapsed() < Duration::from_millis(500),
            "a stopped wait returns promptly"
        );
        // A deadline in the past aborts at once; a huge wait is clamped.
        let deadline = Instant::now() - Duration::from_millis(1);
        let started = Instant::now();
        let outcome = sleep_interruptible(u32::MAX, deadline, &mut || false);
        assert_eq!(outcome, SleepOutcome::Deadline);
        assert!(started.elapsed() < Duration::from_millis(500));
        // A short wait finishes normally.
        assert_eq!(
            sleep_interruptible(10, Instant::now() + Duration::from_secs(5), &mut || false),
            SleepOutcome::Done
        );
        // A stop that fires between slices cuts the wait short near the slice.
        let mut polls = 0;
        let started = Instant::now();
        let outcome = sleep_interruptible(60_000, started + Duration::from_secs(30), &mut || {
            polls += 1;
            polls > 1
        });
        assert_eq!(outcome, SleepOutcome::Stopped);
        assert!(
            started.elapsed() < Duration::from_millis(1_000),
            "the wait was cut to one slice, not the full minute"
        );
    }
}
