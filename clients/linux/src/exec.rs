//! The client-side executor (V2.1): `computer.execute` → X11 input.
//!
//! A session created with `session.create {executor: "client"}` does not have
//! its input posted by the brain: the brain gates and confirms each command,
//! then sends `computer.execute` with the command's event plan, and the client
//! posts the plan where it runs (XTEST) and answers `command.result`.
//!
//! The plan lines are the core's canonical event lines ([`crate::plan`] reads
//! them); lines that are not input (`say`, `done`, …) post nothing. The client
//! kill switch ([`crate::kill::EscKill`]) is polled between steps: a fired
//! switch aborts the plan and the run loop sends `stop.request`.

use std::time::Instant;

use crate::keys::Keymap;
use crate::kill::EscKill;
use crate::plan::{self, Step};
use crate::x11::{X11, X11Error};

/// What the run loop can ask of the client-side executor.
pub trait Executor {
    /// Post one event plan: `Ok(steps)` input steps posted, or `Err(note)`
    /// when the plan did not run (not live, no display, a failed step, the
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
/// no X display to post to. Every plan is refused with its note.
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

/// Posts event plans with XTEST on the X display and watches Escape twice.
pub struct X11Executor {
    x11: X11,
    keymap: Keymap,
    escape: Option<u8>,
    kill: EscKill,
    grabbed: bool,
}

impl X11Executor {
    /// Connect to the X display (`DISPLAY`) and read its keyboard map.
    pub fn connect() -> Result<Self, X11Error> {
        let x11 = X11::connect()?;
        let keymap = x11.keymap()?;
        let escape =
            crate::keys::keysym("escape").and_then(|sym| keymap.lookup(sym).map(|(c, _)| c));
        Ok(Self {
            x11,
            keymap,
            escape,
            kill: EscKill::new(),
            grabbed: false,
        })
    }

    /// Grab Escape (in every lock-modifier variant) so the kill switch hears
    /// it while another window has the keyboard. Until this succeeds
    /// [`Executor::kill_triggered`] stays false — the run loop warns instead.
    pub fn grab_kill_switch(&mut self) -> Result<(), X11Error> {
        let keycode = self
            .escape
            .ok_or_else(|| X11Error::Unsupported("no Escape key on this keyboard".to_string()))?;
        self.x11.grab_key(keycode)?;
        self.grabbed = true;
        Ok(())
    }
}

/// True when the Escape kill switch fired: the local detector or the X
/// server's queued presses (one press within the kill window).
fn poll_kill(x11: &X11, escape: Option<u8>, grabbed: bool, kill: &mut EscKill) -> bool {
    if kill.fired() {
        return true;
    }
    let Some(keycode) = escape else {
        return false;
    };
    if !grabbed {
        return false;
    }
    let presses = match x11.key_presses(keycode) {
        Ok(presses) => presses,
        Err(_) => return false,
    };
    let now = Instant::now();
    for _ in 0..presses {
        if kill.press(now) {
            return true;
        }
    }
    false
}

impl Executor for X11Executor {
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
                    let x11 = &self.x11;
                    let keymap = &self.keymap;
                    let escape = self.escape;
                    let grabbed = self.grabbed;
                    let kill = &mut self.kill;
                    let mut stop = || should_stop() || poll_kill(x11, escape, grabbed, kill);
                    x11.apply(&step, keymap, deadline, &mut stop)
                        .map_err(|error| match error {
                            X11Error::Stopped => "stopped".to_string(),
                            X11Error::Deadline => {
                                format!("{line}: deadline exceeded")
                            }
                            other => format!("{line}: {other}"),
                        })?;
                    posted += 1;
                }
            }
        }
        Ok(posted)
    }

    fn kill_triggered(&mut self) -> bool {
        poll_kill(&self.x11, self.escape, self.grabbed, &mut self.kill)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
            .filter(|line| !matches!(plan::parse_line(line), Step::NotInput(_)))
            .count();
        assert_eq!(input, 4, "move, down, up, wait — say/done are not input");
    }
}
