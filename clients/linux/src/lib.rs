//! OpenDive's Linux client (V2.1): the same protocol v1 the macOS app speaks.
//!
//! Modules:
//! - [`client`] — the WebSocket session with the brain (session.create, frame
//!   streaming, confirm replies, event printing)
//! - [`x11`] — X11 capture (`GetImage`) and XTEST input, plus [`x11::X11Frames`]
//! - [`portal`] — xdg-desktop-portal ScreenCast: the session-bus handshake that
//!   starts a Wayland capture stream (node id + PipeWire remote fd)
//! - [`wayland`] — the ScreenCast stream's frames over PipeWire (Linux only)
//! - [`capture`] — which capture backend a run uses: `auto` picks the portal on
//!   Wayland and X11 otherwise, with X11 as the fallback
//! - [`atspi`] — the AT-SPI element table (`#N` controls)
//! - [`overlay`] — the X11 overlay: companion strip, action rings, confirm
//!   strip (override-redirect windows drawn with core X11)
//! - [`tray`] — the tray icon: a StatusNotifierItem + dbusmenu menu over the
//!   session D-Bus (the counterpart of the macOS menu-bar item)
//! - [`audio`] — microphone capture (cpal), resampling, RMS silence floor, WAV
//! - [`stt`] — the local speech-to-text POST (qwen3-asr / whisper endpoints)
//! - [`frame`] — downscale, the 64×64 change gate, JPEG
//! - [`plan`] — the brain's event-plan lines → input steps
//! - [`exec`] — the client-side executor: `computer.execute` → XTEST input
//! - [`kill`] — the Esc×2 kill switch detector
//! - [`keys`] — grammar key names → X11 keysyms, keysym → keycode
//! - [`args`] — the command line

#![forbid(unsafe_code)]
#![warn(missing_docs)]

pub mod args;
pub mod atspi;
pub mod audio;
pub mod capture;
pub mod client;
pub mod exec;
pub mod frame;
pub mod keys;
pub mod kill;
pub mod overlay;
pub mod plan;
pub mod portal;
pub mod stt;
pub mod tray;
#[cfg(target_os = "linux")]
pub mod wayland;
pub mod x11;
