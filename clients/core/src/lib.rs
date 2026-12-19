//! Shared pieces of the OpenDive Linux and Windows clients: the consent gate
//! before the first frame, the recipient disclosure it names (kept in step
//! with `python/opendive/consent.py`), and the `session.create` wire helper
//! that carries the accepted set as `consent_recipients`.
//!
//! Both desktop
//! clients must ask the same question and send the same fields.

#![forbid(unsafe_code)]
#![warn(missing_docs)]

pub mod consent;
pub mod disclosure;
pub mod wire;
