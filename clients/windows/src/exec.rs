//! The client-side executor (V2.2): `computer.execute` → Windows input.
//!
//! A session created with `session.create {executor: "client"}` does not have
//! its input posted by the brain: the brain gates and confirms each command,
//! then sends `computer.execute` with the command's event plan, and the client
//! posts the plan where it runs (`SendInput` on Windows) and answers
//! `command.result`.
//!
//! The plan lines are the core's canonical event lines ([`crate::plan`] reads
//! them); lines that are not input (`say`, `done`, …) post nothing. The client
//! kill switch ([`crate::kill::EscKill`], fed by the low-level keyboard hook
//! in `hook.rs`) is polled between steps: a fired switch aborts the plan and
//! the run loop sends `stop.request`.

use std::time::Instant;

/// What the run loop can ask of the client-side executor.
pub trait Executor {
    /// Post one event plan: `Ok(steps)` input steps posted, or `Err(note)`
    /// when the plan did not run (not live, no desktop, a failed step, the
    /// stop switch, the deadline).
    ///
    /// `deadline` bounds the whole plan and `should_stop` is polled between
    /// steps and while a `wait` sleeps so a slow plan can never block a stop.
    fn execute(
        &mut self,
        events: &[String],
        deadline: Instant,
        should_stop: &mut dyn FnMut() -> bool,
    ) -> Result<u32, String>;

    /// True once the kill switch fired (Esc twice) in this session.
    fn kill_triggered(&mut self) -> bool;
}

/// An executor that posts nothing: dry-run sessions, and a live session with
/// no desktop to post to. Every plan is refused with its note.
pub struct Refusing {
    note: String,
}

impl Refusing {
    /// Refuses every plan with `note`.
    pub fn new(note: &str) -> Self {
        Self {
            note: note.to_string(),
        }
    }
}

impl Executor for Refusing {
    fn execute(
        &mut self,
        _events: &[String],
        _deadline: Instant,
        _should_stop: &mut dyn FnMut() -> bool,
    ) -> Result<u32, String> {
        Err(self.note.clone())
    }

    fn kill_triggered(&mut self) -> bool {
        false
    }
}

#[cfg(target_os = "windows")]
pub use crate::win_exec::WinExecutor;

/// On non-Windows hosts there is no `SendInput`: [`WinExecutor::connect`]
/// fails and a live run refuses with its note instead of posting anything.
#[cfg(not(target_os = "windows"))]
pub struct WinExecutor;

#[cfg(not(target_os = "windows"))]
impl WinExecutor {
    /// Always fails off Windows (input is posted with `SendInput`).
    pub fn connect() -> Result<Self, String> {
        Err("SendInput needs Windows".to_string())
    }

    /// The kill switch is the Windows keyboard hook; unavailable here.
    pub fn grab_kill_switch(&mut self) -> Result<(), String> {
        Err("the Esc×2 hook needs Windows".to_string())
    }
}

#[cfg(not(target_os = "windows"))]
impl Executor for WinExecutor {
    fn execute(
        &mut self,
        _events: &[String],
        _deadline: Instant,
        _should_stop: &mut dyn FnMut() -> bool,
    ) -> Result<u32, String> {
        Err("SendInput needs Windows".to_string())
    }

    fn kill_triggered(&mut self) -> bool {
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::plan;

    #[test]
    fn a_refusing_executor_posts_nothing_and_explains() {
        let mut refusing = Refusing::new("not a live session");
        let events = vec!["mouse.move 10 20".to_string()];
        let deadline = Instant::now() + std::time::Duration::from_secs(5);
        assert_eq!(
            refusing.execute(&events, deadline, &mut || false),
            Err("not a live session".to_string())
        );
        assert!(!refusing.kill_triggered());
    }

    #[test]
    fn a_plan_only_counts_its_input_lines() {
        let events: Vec<String> = [
            "mouse.move 40 60",
            "mouse.down left",
            "mouse.up left",
            "say \"hi\"",
            "wait 100",
            "done",
        ]
        .iter()
        .map(|line| line.to_string())
        .collect();
        let input = events
            .iter()
            .filter(|line| !matches!(plan::parse_line(line), plan::Step::NotInput(_)))
            .count();
        assert_eq!(input, 4, "move, down, up, wait — say/done are not input");
    }
}
