//! Which frame source `run --frames` uses: Windows Graphics Capture (WGC)
//! first, GDI `BitBlt` as the fallback, and `--capture` forces a backend.
//!
//! WGC (`wgc.rs`, Windows only) is the modern per-monitor capture: a Direct3D
//! 11 device, a `Direct3D11CaptureFramePool` and a staging texture read back
//! to BGRA. GDI (`gdi.rs`, Windows only) is the classic `BitBlt` of the screen
//! DC into a 32-bit DIB section — it works on any desktop, including a
//! session without a compositor.

use crate::frame::Frames;

/// Which capture backend the command line asked for (`--capture`, default
/// `auto`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Capture {
    /// WGC first, GDI as the fallback when WGC cannot start.
    #[default]
    Auto,
    /// Windows Graphics Capture (`Windows.Graphics.Capture`).
    Wgc,
    /// GDI screen capture (`BitBlt` from the screen DC).
    Gdi,
}

impl Capture {
    /// `auto`, `wgc` or `gdi`.
    pub fn parse(text: &str) -> Result<Capture, String> {
        match text {
            "auto" => Ok(Capture::Auto),
            "wgc" => Ok(Capture::Wgc),
            "gdi" => Ok(Capture::Gdi),
            other => Err(format!(
                "unknown capture backend {other:?} (auto, wgc, gdi)"
            )),
        }
    }

    /// The flag's spelling.
    pub fn name(self) -> &'static str {
        match self {
            Capture::Auto => "auto",
            Capture::Wgc => "wgc",
            Capture::Gdi => "gdi",
        }
    }
}

/// The concrete backends to try, in order, for `capture`.
pub fn plan(capture: Capture) -> Vec<Capture> {
    match capture {
        Capture::Auto => vec![Capture::Wgc, Capture::Gdi],
        Capture::Wgc => vec![Capture::Wgc],
        Capture::Gdi => vec![Capture::Gdi],
    }
}

/// Open the first backend in [`plan`] that starts; `None` when none does (the
/// run then streams no frames).
pub fn open(capture: Capture, fps: f32, max_edge: u32) -> Option<Box<dyn Frames>> {
    for backend in plan(capture) {
        match open_backend(backend, fps, max_edge) {
            Ok(frames) => {
                eprintln!("opendive-windows: capture: {}", backend.name());
                return Some(frames);
            }
            Err(reason) => eprintln!(
                "opendive-windows: capture: {} unavailable ({reason})",
                backend.name()
            ),
        }
    }
    eprintln!("opendive-windows: no screen to stream; running without frames");
    None
}

#[cfg(target_os = "windows")]
fn open_backend(backend: Capture, fps: f32, max_edge: u32) -> Result<Box<dyn Frames>, String> {
    match backend {
        Capture::Wgc => crate::wgc::WgcFrames::open(fps, max_edge)
            .map(|frames| Box::new(frames) as Box<dyn Frames>),
        Capture::Gdi => crate::gdi::GdiFrames::open(fps, max_edge)
            .map(|frames| Box::new(frames) as Box<dyn Frames>),
        Capture::Auto => Err("auto is planned, not opened".to_string()),
    }
}

#[cfg(not(target_os = "windows"))]
fn open_backend(_backend: Capture, _fps: f32, _max_edge: u32) -> Result<Box<dyn Frames>, String> {
    Err("screen capture needs Windows".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_tries_wgc_first_and_keeps_gdi_as_the_fallback() {
        assert_eq!(plan(Capture::Auto), vec![Capture::Wgc, Capture::Gdi]);
        assert_eq!(plan(Capture::Wgc), vec![Capture::Wgc]);
        assert_eq!(plan(Capture::Gdi), vec![Capture::Gdi]);
    }

    #[test]
    fn capture_names_parse_and_print() {
        assert_eq!(Capture::parse("auto"), Ok(Capture::Auto));
        assert_eq!(Capture::parse("wgc"), Ok(Capture::Wgc));
        assert_eq!(Capture::parse("gdi"), Ok(Capture::Gdi));
        assert!(Capture::parse("x11").is_err());
        for capture in [Capture::Auto, Capture::Wgc, Capture::Gdi] {
            assert_eq!(Capture::parse(capture.name()), Ok(capture));
        }
        assert_eq!(Capture::default(), Capture::Auto);
    }
}
