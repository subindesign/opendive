//! The Windows tray icon — the counterpart of the macOS menu-bar item and
//! the Linux StatusNotifierItem: a taskbar notification-area icon
//! (`Shell_NotifyIconW`) with a "Show OpenDive" / separator / "Quit OpenDive"
//! menu and a tooltip carrying the run state.
//!
//! This module holds the platform-neutral pieces — [`TrayEvent`],
//! [`MenuAction`], the [`TrayHost`] trait and [`TrayOverlay`] (which mirrors
//! the run in the icon and turns "Quit OpenDive" into a stop request) — and
//! re-exports the Windows implementation from `win_tray.rs`.

use crate::overlay::{Overlay, Status};

/// The "Show OpenDive" label (the macOS `show` item).
pub const LABEL_SHOW: &str = "Show OpenDive";

/// The "Quit OpenDive" label (the macOS `quit` item).
pub const LABEL_QUIT: &str = "Quit OpenDive";

/// What the tray icon saw.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrayEvent {
    /// A left click on the icon.
    Activate,
    /// A middle click on the icon.
    SecondaryActivate,
    /// A scroll on the icon: positive is up / right.
    Scroll(i32),
    /// A right click on the icon.
    ContextMenu,
    /// A menu item was clicked.
    MenuItem(MenuAction),
}

/// A menu entry that does something.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MenuAction {
    /// "Show OpenDive".
    Show,
    /// "Quit OpenDive".
    Quit,
}

/// What [`TrayOverlay`] needs from a tray implementation (the real Windows
/// icon, or a fake in tests).
pub trait TrayHost {
    /// Update the icon colour and tooltip.
    fn set_state(&self, status: Status, caption: &str, detail: &str);
    /// The events since the last call.
    fn poll(&self) -> Vec<TrayEvent>;
}

/// The icon's edge in pixels (22 px is the usual notification-area size).
pub const ICON_SIZE: i32 = 22;

/// The tray icon as an RGBA byte buffer (`size`×`size`, A, R, G, B — not
/// premultiplied): a ring and a centre dot in `colour` (`0xRRGGBB`, see
/// [`Status::dot`]) on a transparent background, 4×4 supersampled.
pub fn icon_rgba(size: i32, colour: u32) -> Vec<u8> {
    let side = usize::try_from(size.max(1)).unwrap_or(1);
    let red = ((colour >> 16) & 0xff) as u8;
    let green = ((colour >> 8) & 0xff) as u8;
    let blue = (colour & 0xff) as u8;
    let centre = (side as f32 - 1.0) / 2.0;
    let outer = side as f32 * 0.42;
    let inner = side as f32 * 0.26;
    let dot = side as f32 * 0.14;
    let mut bytes = Vec::with_capacity(side * side * 4);
    for y in 0..side {
        for x in 0..side {
            let mut covered = 0u32;
            for sy in 0..4 {
                for sx in 0..4 {
                    let px = x as f32 + (sx as f32 + 0.5) / 4.0 - 0.5;
                    let py = y as f32 + (sy as f32 + 0.5) / 4.0 - 0.5;
                    let distance = ((px - centre).powi(2) + (py - centre).powi(2)).sqrt();
                    if distance <= dot || (distance >= inner && distance <= outer) {
                        covered += 1;
                    }
                }
            }
            let alpha = (covered * 255 / 16) as u8;
            bytes.extend_from_slice(&[alpha, red, green, blue]);
        }
    }
    bytes
}

/// The same icon as a Windows 32-bit DIB buffer: B, G, R, A with
/// premultiplied colour (what `CreateDIBSection` + `CreateIconIndirect`
/// expect for an alpha icon).
pub fn icon_bgra(size: i32, colour: u32) -> Vec<u8> {
    let rgba = icon_rgba(size, colour);
    let mut out = Vec::with_capacity(rgba.len());
    for pixel in rgba.as_chunks::<4>().0 {
        let alpha = u32::from(pixel[0]);
        let premultiply = |channel: u8| ((u32::from(channel) * alpha + 127) / 255) as u8;
        out.extend_from_slice(&[
            premultiply(pixel[3]),
            premultiply(pixel[2]),
            premultiply(pixel[1]),
            pixel[0],
        ]);
    }
    out
}

/// The tooltip text: `status · caption` and ` — detail` when present (the
/// same shape as the Linux tray's tooltip description).
pub fn tooltip(status: Status, caption: &str, detail: &str) -> String {
    let mut text = format!("{} · {caption}", status.as_str());
    if !detail.is_empty() {
        text.push_str(" — ");
        text.push_str(detail);
    }
    text
}

#[cfg(target_os = "windows")]
pub use crate::win_tray::Tray;

/// On non-Windows hosts there is no notification area: [`Tray::connect`]
/// fails and the run continues without a tray icon.
#[cfg(not(target_os = "windows"))]
pub struct Tray;

#[cfg(not(target_os = "windows"))]
impl Tray {
    /// Always fails off Windows (the icon is a `Shell_NotifyIconW` taskbar
    /// icon).
    pub fn connect(_title: &str) -> Result<Self, String> {
        Err("the tray icon needs Windows".to_string())
    }

    /// The icon's taskbar identifier (only meaningful on Windows).
    pub fn icon_id(&self) -> u32 {
        0
    }
}

#[cfg(not(target_os = "windows"))]
impl TrayHost for Tray {
    fn set_state(&self, _status: Status, _caption: &str, _detail: &str) {}
    fn poll(&self) -> Vec<TrayEvent> {
        Vec::new()
    }
}

/// Check the desktop shell for `doctor`: is a taskbar notification area
/// running (`Shell_TrayWnd`)?
#[cfg(target_os = "windows")]
pub fn probe() -> Result<String, String> {
    crate::win_tray::probe()
}

/// Check the tray for `doctor` (non-Windows hosts cannot).
#[cfg(not(target_os = "windows"))]
pub fn probe() -> Result<String, String> {
    Err("the tray icon needs Windows".to_string())
}

/// An overlay that also mirrors the run in the tray icon: the inner overlay
/// draws the companion strip; the tray's "Show OpenDive" (or a left click)
/// re-shows the strip, and "Quit OpenDive" asks the run to stop.
pub struct TrayOverlay {
    inner: Box<dyn Overlay>,
    tray: Box<dyn TrayHost>,
    last: (Status, String, String),
    quit: bool,
}

impl TrayOverlay {
    /// Wrap `inner` with `tray`.
    pub fn new(inner: Box<dyn Overlay>, tray: impl TrayHost + 'static) -> Self {
        Self {
            inner,
            tray: Box::new(tray),
            last: (Status::Idle, String::new(), String::new()),
            quit: false,
        }
    }
}

impl Overlay for TrayOverlay {
    fn state(&mut self, status: Status, caption: &str, detail: &str) {
        self.last = (status, caption.to_string(), detail.to_string());
        self.tray.set_state(status, caption, detail);
        self.inner.state(status, caption, detail);
    }

    fn command(&mut self, line: &str, frame: Option<(u32, u32)>) {
        self.inner.command(line, frame);
    }

    fn rejected(&mut self, code: &str, message: &str) {
        self.inner.rejected(code, message);
    }

    fn confirm(&mut self, line: &str, code: &str, reason: &str) -> bool {
        self.inner.confirm(line, code, reason)
    }

    fn hide_confirm(&mut self) {
        self.inner.hide_confirm();
    }

    fn poll_answer(&mut self) -> Option<bool> {
        self.inner.poll_answer()
    }

    fn outcome(&mut self, line: &str, ran: bool, note: &str) {
        self.inner.outcome(line, ran, note);
    }

    fn finished(&mut self, stop: &str, turns: u32, commands: u32) {
        self.tray.set_state(
            Status::Done,
            &format!("stop: {stop}"),
            &format!("{turns} turns · {commands} commands"),
        );
        self.inner.finished(stop, turns, commands);
    }

    fn tick(&mut self) {
        for event in self.tray.poll() {
            match event {
                TrayEvent::Activate | TrayEvent::MenuItem(MenuAction::Show) => {
                    let (status, caption, detail) =
                        (self.last.0, self.last.1.clone(), self.last.2.clone());
                    self.inner.state(status, &caption, &detail);
                }
                TrayEvent::MenuItem(MenuAction::Quit) => self.quit = true,
                TrayEvent::SecondaryActivate | TrayEvent::Scroll(_) | TrayEvent::ContextMenu => {}
            }
        }
        self.inner.tick();
    }

    fn stop_requested(&mut self) -> bool {
        self.quit
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::rc::Rc;

    #[derive(Default)]
    struct FakeTray {
        states: RefCell<Vec<(Status, String, String)>>,
        events: RefCell<Vec<TrayEvent>>,
    }

    impl TrayHost for Rc<FakeTray> {
        fn set_state(&self, status: Status, caption: &str, detail: &str) {
            self.states
                .borrow_mut()
                .push((status, caption.to_string(), detail.to_string()));
        }
        fn poll(&self) -> Vec<TrayEvent> {
            self.events.borrow_mut().drain(..).collect()
        }
    }

    #[derive(Default)]
    struct Recorder {
        states: Vec<(Status, String, String)>,
    }

    impl Overlay for Rc<RefCell<Recorder>> {
        fn state(&mut self, status: Status, caption: &str, detail: &str) {
            self.borrow_mut()
                .states
                .push((status, caption.to_string(), detail.to_string()));
        }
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

    #[test]
    fn the_icon_is_a_ring_and_a_dot_in_rgba() {
        let bytes = icon_rgba(ICON_SIZE, 0xff8c26);
        assert_eq!(bytes.len(), (ICON_SIZE * ICON_SIZE * 4) as usize);
        // The centre dot is opaque and orange (A, R, G, B).
        let centre = ((ICON_SIZE / 2) * ICON_SIZE + ICON_SIZE / 2) as usize * 4;
        assert_eq!(&bytes[centre..centre + 4], &[255, 0xff, 0x8c, 0x26]);
        // The ring (centre row, near the left edge) is opaque too.
        let ring = ((ICON_SIZE / 2) as usize * ICON_SIZE as usize + 3) * 4;
        assert_eq!(bytes[ring], 255);
        assert_eq!(&bytes[ring..ring + 4], &[255, 0xff, 0x8c, 0x26]);
        // The corners stay transparent.
        assert_eq!(bytes[0], 0);
        assert_eq!(bytes[bytes.len() - 4], 0);
    }

    #[test]
    fn the_bgra_icon_is_premultiplied() {
        let bgra = icon_bgra(ICON_SIZE, 0xff8c26);
        assert_eq!(bgra.len(), (ICON_SIZE * ICON_SIZE * 4) as usize);
        let centre = ((ICON_SIZE / 2) * ICON_SIZE + ICON_SIZE / 2) as usize * 4;
        assert_eq!(&bgra[centre..centre + 4], &[0x26, 0x8c, 0xff, 255]);
        // A fully transparent pixel is all zero (premultiplied).
        assert_eq!(&bgra[0..4], &[0, 0, 0, 0]);
    }

    #[test]
    fn each_status_has_its_own_icon_colour() {
        let centre = |status: Status| {
            let bytes = icon_rgba(ICON_SIZE, status.dot());
            let at = ((ICON_SIZE / 2) * ICON_SIZE + ICON_SIZE / 2) as usize * 4;
            (bytes[at + 1], bytes[at + 2], bytes[at + 3])
        };
        assert_eq!(centre(Status::Working), (0xff, 0x8c, 0x26));
        assert_eq!(centre(Status::Done), (0x4d, 0xd9, 0x80));
        assert_ne!(centre(Status::Idle), centre(Status::Working));
        assert_ne!(centre(Status::Listening), centre(Status::Done));
    }

    #[test]
    fn the_tooltip_carries_the_run_state() {
        assert_eq!(tooltip(Status::Idle, "OpenDive", ""), "idle · OpenDive");
        assert_eq!(
            tooltip(Status::Working, "write an email", ""),
            "working · write an email"
        );
        assert_eq!(
            tooltip(Status::Working, "write an email", "click 40 60"),
            "working · write an email — click 40 60"
        );
    }

    #[test]
    fn the_overlay_mirrors_states_into_the_tray_and_finished_sets_done() {
        let tray = Rc::new(FakeTray::default());
        let inner = Rc::new(RefCell::new(Recorder::default()));
        let mut overlay = TrayOverlay::new(Box::new(inner.clone()), tray.clone());
        overlay.state(Status::Working, "write an email", "click 40 60");
        overlay.finished("done", 2, 3);
        let states = tray.states.borrow();
        assert_eq!(states[0].0, Status::Working);
        assert_eq!(states[1].0, Status::Done);
        assert!(states[1].1.contains("done"));
        assert_eq!(inner.borrow().states.len(), 1);
        assert_eq!(inner.borrow().states[0].1, "write an email");
    }

    #[test]
    fn quit_from_the_menu_requests_a_stop() {
        let tray = Rc::new(FakeTray::default());
        let inner = Rc::new(RefCell::new(Recorder::default()));
        let mut overlay = TrayOverlay::new(Box::new(inner.clone()), tray.clone());
        assert!(!overlay.stop_requested());
        tray.events
            .borrow_mut()
            .push(TrayEvent::MenuItem(MenuAction::Quit));
        overlay.tick();
        assert!(overlay.stop_requested());
    }

    #[test]
    fn show_and_activate_re_show_the_companion() {
        let tray = Rc::new(FakeTray::default());
        let inner = Rc::new(RefCell::new(Recorder::default()));
        let mut overlay = TrayOverlay::new(Box::new(inner.clone()), tray.clone());
        overlay.state(Status::Working, "cap", "detail");
        tray.events.borrow_mut().push(TrayEvent::Activate);
        tray.events
            .borrow_mut()
            .push(TrayEvent::MenuItem(MenuAction::Show));
        overlay.tick();
        assert_eq!(inner.borrow().states.len(), 3, "state + activate + show");
        assert_eq!(inner.borrow().states[2].1, "cap");
        assert!(!overlay.stop_requested());
    }
}
