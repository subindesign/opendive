//! The Windows client-side executor (V2.2): `computer.execute` → `SendInput`.
//!
//! The Linux client posts event plans with XTEST; Windows' counterpart is
//! [`crate::input`] (`SendInput`), with the Esc×2 kill switch fed by the
//! low-level keyboard hook in [`crate::hook`].

use crate::exec::Executor;
use crate::hook::EscHook;
use crate::input;
use crate::plan::{self, Step};
use std::time::Instant;

/// Posts event plans with `SendInput` and watches Escape twice.
pub struct WinExecutor {
    hook: Option<EscHook>,
}

impl WinExecutor {
    /// Create the executor; the kill switch hook starts in
    /// [`WinExecutor::grab_kill_switch`].
    pub fn connect() -> Result<Self, String> {
        Ok(Self { hook: None })
    }

    /// Install the low-level keyboard hook for the Esc×2 kill switch. Until
    /// this succeeds [`Executor::kill_triggered`] stays false — the run loop
    /// warns instead.
    pub fn grab_kill_switch(&mut self) -> Result<(), String> {
        self.hook = Some(EscHook::start()?);
        Ok(())
    }
}

impl Executor for WinExecutor {
    fn execute(
        &mut self,
        events: &[String],
        deadline: Instant,
        should_stop: &mut dyn FnMut() -> bool,
    ) -> Result<u32, String> {
        if should_stop() || self.kill_triggered() {
            return Err("stopped (Esc twice)".to_string());
        }
        let mut posted = 0;
        for line in events {
            if should_stop() || self.kill_triggered() {
                return Err("stopped (Esc twice)".to_string());
            }
            match plan::parse_line(line) {
                Step::NotInput(_) => continue,
                step => {
                    let mut stop =
                        || should_stop() || self.hook.as_mut().is_some_and(EscHook::kill_triggered);
                    input::apply(&step, deadline, &mut stop)
                        .map_err(|error| format!("{line}: {error}"))?;
                    posted += 1;
                }
            }
        }
        Ok(posted)
    }

    fn kill_triggered(&mut self) -> bool {
        self.hook.as_mut().is_some_and(EscHook::kill_triggered)
    }
}
