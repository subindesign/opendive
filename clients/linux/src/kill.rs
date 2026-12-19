//! The client kill switch: Esc twice within a window stops a live run.
//!
//! The pure detector ([`EscKill`]) is separate from X11 so it is testable
//! without a display: `X11Executor` grabs Escape in every lock-modifier
//! variant, turns the queued presses into [`EscKill::press`] calls and the run
//! loop sends `stop.request` when it fires.

use std::time::{Duration, Instant};

/// How close together the two Esc presses must be (as the macOS kill switch).
pub const WINDOW: Duration = Duration::from_millis(800);

/// Double-Escape detector: two presses within the window fire once.
#[derive(Debug, Clone)]
pub struct EscKill {
    window: Duration,
    last: Option<Instant>,
    fired: bool,
}

impl Default for EscKill {
    fn default() -> Self {
        Self::new()
    }
}

impl EscKill {
    /// A detector with the default [`WINDOW`].
    pub fn new() -> Self {
        Self::with_window(WINDOW)
    }

    /// A detector with a custom window (tests).
    pub fn with_window(window: Duration) -> Self {
        Self {
            window,
            last: None,
            fired: false,
        }
    }

    /// Record one Escape press at `at`; true when it completes the double press.
    pub fn press(&mut self, at: Instant) -> bool {
        if self.fired {
            return true;
        }
        let double = match self.last {
            Some(last) => at.saturating_duration_since(last) <= self.window,
            None => false,
        };
        if double {
            self.fired = true;
            return true;
        }
        self.last = Some(at);
        false
    }

    /// True once the kill switch fired; it stays fired for the session.
    pub fn fired(&self) -> bool {
        self.fired
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(ms: u64) -> Instant {
        let start = Instant::now();
        start + Duration::from_millis(ms)
    }

    #[test]
    fn one_press_does_not_fire() {
        let mut kill = EscKill::new();
        assert!(!kill.press(at(0)));
        assert!(!kill.fired());
    }

    #[test]
    fn two_presses_within_the_window_fire() {
        let mut kill = EscKill::new();
        assert!(!kill.press(at(0)));
        assert!(kill.press(at(500)));
        assert!(kill.fired());
    }

    #[test]
    fn a_slow_second_press_does_not_fire() {
        let mut kill = EscKill::new();
        assert!(!kill.press(at(0)));
        assert!(!kill.press(at(900)));
        assert!(!kill.fired());
        // the slow press is now the first of a new pair
        assert!(kill.press(at(1200)));
        assert!(kill.fired());
    }

    #[test]
    fn three_slow_presses_never_pair_and_a_fired_kill_stays_fired() {
        let mut kill = EscKill::with_window(Duration::from_millis(100));
        for ms in [0, 300, 600, 900] {
            assert!(!kill.press(at(ms)), "{ms} ms");
        }
        assert!(!kill.fired());
        let mut quick = EscKill::with_window(Duration::from_millis(100));
        assert!(!quick.press(at(0)));
        assert!(quick.press(at(50)));
        assert!(quick.press(at(5000)), "once fired it stays fired");
    }
}
