//! The pure decision logic of OpenDive: command grammar, safety gate, event plan.
//!
//! No I/O, no OS calls, no clock — everything here is a deterministic function
//! of its inputs, so it can be exhaustively tested and reused from any binding
//! (Python now, Swift later).

#![forbid(unsafe_code)]

pub mod commands;
pub mod events;
pub mod gate;
pub mod keys;

/// Version of the core crate (`Cargo.toml` is the single source).
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn version_is_not_empty() {
        assert!(!VERSION.is_empty());
    }
}
