//! OpenDive's Windows client (V2.2): the same protocol v1 the macOS app and
//! the Linux client speak.
//!
//! Modules:
//! - [`client`] — the WebSocket session with the brain (session.create, frame
//!   streaming, confirm replies, event printing)
//! - [`frame`] — downscale, the 64×64 change gate, JPEG, the frame pump
//! - [`plan`] — the brain's event-plan lines → input steps
//! - [`keys`] — grammar key names → Windows virtual-key codes, UTF-16 typing
//! - [`kill`] — the Esc×2 kill switch detector
//! - [`capture`] — which capture backend a run uses (`auto`: WGC, GDI fallback)
//! - [`exec`] — the client-side executor: `computer.execute` → `SendInput`
//! - [`overlay`] — the overlay model: companion strip, action rings, confirm
//!   strip (drawn by `win_overlay.rs` on Windows)
//! - [`tray`] — the tray icon model and wrapper (`win_tray.rs` on Windows)
//! - [`uia`] — the UI Automation element table (frontmost window, `#N` controls)
//! - [`args`] — the command line
//!
//! The Win32-facing modules (`input`, `hook`, `win_exec`, `wgc`, `gdi`,
//! `win_overlay`, `win_tray`) are `cfg(target_os = "windows")`: on a
//! macOS/Linux host the crate still compiles and its pure logic is tested,
//! and every Windows-only entry point fails loudly instead of pretending.
//! They are where `unsafe` lives (Win32 calls); the pure modules above stay
//! safe and `#![forbid(unsafe_code)]` applies to them via the lint below.

#![warn(missing_docs)]
#![deny(unsafe_op_in_unsafe_fn)]

pub mod args;
pub mod capture;
pub mod client;
pub mod exec;
pub mod frame;
pub mod keys;
pub mod kill;
pub mod overlay;
pub mod plan;
pub mod tray;
pub mod uia;

#[cfg(target_os = "windows")]
pub mod gdi;
#[cfg(target_os = "windows")]
pub mod hook;
#[cfg(target_os = "windows")]
pub mod input;
#[cfg(target_os = "windows")]
pub mod wgc;
#[cfg(target_os = "windows")]
pub mod win_exec;
#[cfg(target_os = "windows")]
pub mod win_overlay;
#[cfg(target_os = "windows")]
pub mod win_tray;
