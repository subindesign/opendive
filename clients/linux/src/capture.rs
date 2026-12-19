//! Which frame source `run --frames` uses: X11 by default on X11 sessions,
//! xdg-desktop-portal ScreenCast (+ PipeWire) on Wayland sessions. X11 stays
//! the fallback when the portal path cannot start, and `--capture` forces a
//! backend.

use crate::frame::Frames;

/// Which capture backend the command line asked for (`--capture`, default
/// `auto`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Capture {
    /// Wayland session → portal; X11 session → X11. The other backend is the
    /// fallback when the first cannot start.
    #[default]
    Auto,
    /// X11 root-window capture (`GetImage`).
    X11,
    /// xdg-desktop-portal ScreenCast over PipeWire (Wayland).
    Wayland,
}

impl Capture {
    /// `auto`, `x11` or `wayland`.
    pub fn parse(text: &str) -> Result<Capture, String> {
        match text {
            "auto" => Ok(Capture::Auto),
            "x11" => Ok(Capture::X11),
            "wayland" => Ok(Capture::Wayland),
            other => Err(format!(
                "unknown capture backend {other:?} (auto, x11, wayland)"
            )),
        }
    }

    /// The flag's spelling.
    pub fn name(self) -> &'static str {
        match self {
            Capture::Auto => "auto",
            Capture::X11 => "x11",
            Capture::Wayland => "wayland",
        }
    }
}

/// Which display server the session runs on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Session {
    /// An X11 session (`DISPLAY`, `XDG_SESSION_TYPE=x11`).
    X11,
    /// A Wayland session (`WAYLAND_DISPLAY` or `XDG_SESSION_TYPE=wayland`).
    Wayland,
    /// No graphical session found in the environment.
    None,
}

impl Session {
    /// The name used in log lines.
    pub fn name(self) -> &'static str {
        match self {
            Session::X11 => "x11",
            Session::Wayland => "wayland",
            Session::None => "none",
        }
    }
}

/// The session from the environment: Wayland wins when both are set
/// (XWayland exports `DISPLAY`, but X11 capture there sees only X clients).
pub fn session(env: &dyn Fn(&str) -> Option<String>) -> Session {
    let set = |key: &str| env(key).is_some_and(|value| !value.is_empty());
    let kind = env("XDG_SESSION_TYPE")
        .unwrap_or_default()
        .to_ascii_lowercase();
    if kind == "wayland" || set("WAYLAND_DISPLAY") {
        Session::Wayland
    } else if kind == "x11" || set("DISPLAY") {
        Session::X11
    } else {
        Session::None
    }
}

/// The concrete backends to try, in order, for `capture` on `session`.
pub fn plan(capture: Capture, session: Session) -> Vec<Capture> {
    match (capture, session) {
        (Capture::X11, _) => vec![Capture::X11],
        (Capture::Wayland, _) => vec![Capture::Wayland],
        (Capture::Auto, Session::Wayland) => vec![Capture::Wayland, Capture::X11],
        (Capture::Auto, Session::X11) => vec![Capture::X11],
        (Capture::Auto, Session::None) => vec![Capture::X11, Capture::Wayland],
    }
}

/// Open the first backend in [`plan`] that starts; `None` when none does (the
/// run then streams no frames).
pub fn open(capture: Capture, fps: f32, max_edge: u32) -> Option<Box<dyn Frames>> {
    let env = |key: &str| std::env::var(key).ok();
    let session = session(&env);
    for backend in plan(capture, session) {
        match open_backend(backend, fps, max_edge) {
            Ok(frames) => {
                eprintln!(
                    "opendive-linux: capture: {} ({})",
                    backend.name(),
                    session.name()
                );
                return Some(frames);
            }
            Err(reason) => eprintln!(
                "opendive-linux: capture: {} unavailable ({reason})",
                backend.name()
            ),
        }
    }
    eprintln!("opendive-linux: no screen to stream; running without frames");
    None
}

fn open_backend(backend: Capture, fps: f32, max_edge: u32) -> Result<Box<dyn Frames>, String> {
    match backend {
        Capture::X11 => {
            let x11 = crate::x11::X11::connect().map_err(|error| error.to_string())?;
            Ok(Box::new(crate::x11::X11Frames::new(x11, fps, max_edge)))
        }
        Capture::Wayland => open_wayland(fps, max_edge),
        Capture::Auto => Err("auto is planned, not opened".to_string()),
    }
}

#[cfg(target_os = "linux")]
fn open_wayland(fps: f32, max_edge: u32) -> Result<Box<dyn Frames>, String> {
    crate::wayland::WaylandFrames::open(fps, max_edge)
        .map(|frames| Box::new(frames) as Box<dyn Frames>)
}

#[cfg(not(target_os = "linux"))]
fn open_wayland(_fps: f32, _max_edge: u32) -> Result<Box<dyn Frames>, String> {
    Err("Wayland capture needs the Linux build".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn env(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let map: HashMap<String, String> = pairs
            .iter()
            .map(|(key, value)| ((*key).to_string(), (*value).to_string()))
            .collect();
        move |key| map.get(key).cloned()
    }

    #[test]
    fn detects_the_session_and_wayland_wins_when_both_are_set() {
        assert_eq!(
            session(&env(&[("XDG_SESSION_TYPE", "wayland"), ("DISPLAY", ":0")])),
            Session::Wayland
        );
        assert_eq!(
            session(&env(&[("WAYLAND_DISPLAY", "wayland-0"), ("DISPLAY", ":0")])),
            Session::Wayland
        );
        assert_eq!(session(&env(&[("DISPLAY", ":0")])), Session::X11);
        assert_eq!(session(&env(&[("XDG_SESSION_TYPE", "x11")])), Session::X11);
        assert_eq!(session(&env(&[("DISPLAY", "")])), Session::None);
    }

    #[test]
    fn auto_uses_the_portal_on_wayland_and_keeps_x11_as_fallback() {
        assert_eq!(
            plan(Capture::Auto, Session::Wayland),
            vec![Capture::Wayland, Capture::X11]
        );
        assert_eq!(plan(Capture::Auto, Session::X11), vec![Capture::X11]);
        assert_eq!(
            plan(Capture::Auto, Session::None),
            vec![Capture::X11, Capture::Wayland]
        );
        assert_eq!(plan(Capture::Wayland, Session::X11), vec![Capture::Wayland]);
        assert_eq!(plan(Capture::X11, Session::Wayland), vec![Capture::X11]);
    }

    #[test]
    fn capture_names_parse_and_print() {
        assert_eq!(Capture::parse("auto"), Ok(Capture::Auto));
        assert_eq!(Capture::parse("x11"), Ok(Capture::X11));
        assert_eq!(Capture::parse("wayland"), Ok(Capture::Wayland));
        assert!(Capture::parse("framebuffer").is_err());
        for capture in [Capture::Auto, Capture::X11, Capture::Wayland] {
            assert_eq!(Capture::parse(capture.name()), Ok(capture));
        }
        assert_eq!(Capture::default(), Capture::Auto);
    }
}
