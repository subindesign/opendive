//! `SendInput` / `SetCursorPos`: the Windows input layer (V2.2).
//!
//! Mirrors the Linux `x11.rs` posting: mouse moves go to screen pixel
//! coordinates (`mouse.move X Y` is already in screen pixels, as on Linux),
//! clicks/keys/wheel are `SendInput` events, typed text is sent as
//! `KEYEVENTF_UNICODE` units so any character types whatever the layout.

use std::mem::size_of;
use std::time::{Duration, Instant};

use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBD_EVENT_FLAGS, KEYBDINPUT,
    KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE, MOUSE_EVENT_FLAGS,
    MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEDOWN,
    MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_WHEEL,
    MOUSEINPUT, SendInput, VIRTUAL_KEY,
};
use windows::Win32::UI::WindowsAndMessaging::SetCursorPos;

use crate::keys;
use crate::plan::{Button, Step};

fn key_input(vk: u16, scan: u16, flags: u32) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(vk),
                wScan: scan,
                dwFlags: KEYBD_EVENT_FLAGS(flags),
                time: 0,
                dwExtraInfo: 0,
            },
        },
    }
}

fn mouse_input(flags: u32, dx: i32, dy: i32, data: u32) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: data,
                dwFlags: MOUSE_EVENT_FLAGS(flags),
                time: 0,
                dwExtraInfo: 0,
            },
        },
    }
}

fn send(inputs: &[INPUT]) -> Result<(), String> {
    let sent = unsafe { SendInput(inputs, size_of::<INPUT>() as i32) };
    if sent as usize != inputs.len() {
        return Err(format!(
            "SendInput posted {sent} of {} events",
            inputs.len()
        ));
    }
    Ok(())
}

fn send_one(input: INPUT) -> Result<(), String> {
    send(&[input])
}

/// Move the pointer to (`x`, `y`) in screen pixels.
pub fn move_pointer(x: i32, y: i32) -> Result<(), String> {
    if unsafe { SetCursorPos(x, y) }.is_err() {
        return Err(format!("SetCursorPos({x}, {y}) failed"));
    }
    Ok(())
}

fn button_flags(button: Button, down: bool) -> u32 {
    match (button, down) {
        (Button::Left, true) => MOUSEEVENTF_LEFTDOWN.0,
        (Button::Left, false) => MOUSEEVENTF_LEFTUP.0,
        (Button::Right, true) => MOUSEEVENTF_RIGHTDOWN.0,
        (Button::Right, false) => MOUSEEVENTF_RIGHTUP.0,
        (Button::Middle, true) => MOUSEEVENTF_MIDDLEDOWN.0,
        (Button::Middle, false) => MOUSEEVENTF_MIDDLEUP.0,
    }
}

/// Press or release a mouse button.
pub fn button(button: Button, down: bool) -> Result<(), String> {
    send_one(mouse_input(button_flags(button, down), 0, 0, 0))
}

/// Click at (`x`, `y`) with `button`.
pub fn click(x: i16, y: i16, button: Button) -> Result<(), String> {
    move_pointer(i32::from(x), i32::from(y))?;
    self::button(button, true)?;
    self::button(button, false)
}

/// Press or release a key by grammar name (`cmd`, `return`, `t`, …).
pub fn key(name: &str, down: bool) -> Result<(), String> {
    let vk = keys::vk(name).ok_or_else(|| format!("no Windows virtual key for key {name:?}"))?;
    let mut flags = 0u32;
    if keys::needs_extended(vk) {
        flags |= KEYEVENTF_EXTENDEDKEY.0;
    }
    if !down {
        flags |= KEYEVENTF_KEYUP.0;
    }
    send_one(key_input(vk, 0, flags))
}

/// The wheel: positive `dy` scrolls down, positive `dx` scrolls right (as in
/// the core); Windows' `WHEEL_DELTA` is 120 and positive is up.
pub fn scroll(dx: i32, dy: i32) -> Result<(), String> {
    let notches = |delta: i32| delta.unsigned_abs().clamp(1, 20) as i32;
    for _ in 0..notches(dy) {
        let data = if dy > 0 { -120i32 } else { 120i32 } as u32;
        send_one(mouse_input(MOUSEEVENTF_WHEEL.0, 0, 0, data))?;
    }
    for _ in 0..notches(dx) {
        let data = if dx > 0 { 120i32 } else { -120i32 } as u32;
        send_one(mouse_input(MOUSEEVENTF_HWHEEL.0, 0, 0, data))?;
    }
    Ok(())
}

/// Type text: newline/tab as Return/Tab, everything else as
/// `KEYEVENTF_UNICODE` code units (surrogate pairs arrive as two events).
pub fn type_text(text: &str) -> Result<(), String> {
    let mut pending: Vec<INPUT> = Vec::new();
    let flush = |inputs: &mut Vec<INPUT>| -> Result<(), String> {
        if inputs.is_empty() {
            return Ok(());
        }
        let result = send(inputs);
        inputs.clear();
        result
    };
    for c in text.chars() {
        match c {
            '\r' => {}
            '\n' => {
                pending.push(key_input(keys::VK_RETURN, 0, 0));
                pending.push(key_input(keys::VK_RETURN, 0, KEYEVENTF_KEYUP.0));
            }
            '\t' => {
                pending.push(key_input(keys::VK_TAB, 0, 0));
                pending.push(key_input(keys::VK_TAB, 0, KEYEVENTF_KEYUP.0));
            }
            c => {
                let mut units = [0u16; 2];
                for unit in c.encode_utf16(&mut units) {
                    pending.push(key_input(0, *unit, KEYEVENTF_UNICODE.0));
                    pending.push(key_input(0, *unit, KEYEVENTF_UNICODE.0 | KEYEVENTF_KEYUP.0));
                }
            }
        }
        if pending.len() >= 64 {
            flush(&mut pending)?;
        }
    }
    flush(&mut pending)
}

/// Release the modifiers and mouse buttons a plan may have left down.
pub fn release_all() -> Result<(), String> {
    let modifiers = [
        keys::VK_SHIFT,
        keys::VK_LSHIFT,
        keys::VK_RSHIFT,
        keys::VK_CONTROL,
        keys::VK_LCONTROL,
        keys::VK_RCONTROL,
        keys::VK_MENU,
        keys::VK_LMENU,
        keys::VK_RMENU,
        keys::VK_LWIN,
        keys::VK_RWIN,
    ];
    let mut inputs: Vec<INPUT> = modifiers
        .iter()
        .map(|vk| {
            let mut flags = KEYEVENTF_KEYUP.0;
            if keys::needs_extended(*vk) {
                flags |= KEYEVENTF_EXTENDEDKEY.0;
            }
            key_input(*vk, 0, flags)
        })
        .collect();
    for button in [Button::Left, Button::Right, Button::Middle] {
        inputs.push(mouse_input(button_flags(button, false), 0, 0, 0));
    }
    send(&inputs)
}

/// The longest a single wait slice sleeps before re-checking the stop
/// callback and the deadline.
pub const WAIT_SLICE: Duration = Duration::from_millis(50);

/// How a `wait MS` step ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SleepOutcome {
    /// The whole (clamped) wait elapsed.
    Done,
    /// The stop callback fired before the wait ended.
    Stopped,
    /// The caller's deadline passed before the wait ended.
    Deadline,
}

/// Sleep `ms` (clamped to [`crate::plan::MAX_WAIT_MS`]) in [`WAIT_SLICE`]
/// slices, polling `should_stop` and `deadline` between slices so a long
/// plan wait can never delay the stop switch or the run deadline.
pub fn sleep_interruptible(
    ms: u32,
    deadline: Instant,
    should_stop: &mut dyn FnMut() -> bool,
) -> SleepOutcome {
    let mut remaining = Duration::from_millis(u64::from(crate::plan::clamp_wait_ms(ms)));
    while !remaining.is_zero() {
        if should_stop() {
            return SleepOutcome::Stopped;
        }
        let now = Instant::now();
        if now >= deadline {
            return SleepOutcome::Deadline;
        }
        let slice = remaining.min(WAIT_SLICE).min(deadline - now);
        std::thread::sleep(slice);
        remaining = remaining.saturating_sub(slice);
    }
    if should_stop() {
        SleepOutcome::Stopped
    } else {
        SleepOutcome::Done
    }
}

/// Post one step of an event plan. `deadline` bounds the plan and
/// `should_stop` interrupts a `wait` between short slices.
pub fn apply(
    step: &Step,
    deadline: Instant,
    should_stop: &mut dyn FnMut() -> bool,
) -> Result<(), String> {
    match step {
        Step::Move { x, y } => move_pointer(*x, *y),
        Step::Down(button) => self::button(*button, true),
        Step::Up(button) => self::button(*button, false),
        Step::Scroll { dx, dy } => scroll(*dx, *dy),
        Step::KeyDown(name) => key(name, true),
        Step::KeyUp(name) => key(name, false),
        Step::Type(text) => type_text(text),
        Step::Wait(ms) => match sleep_interruptible(*ms, deadline, should_stop) {
            SleepOutcome::Done => Ok(()),
            SleepOutcome::Stopped => Err("stopped".to_string()),
            SleepOutcome::Deadline => Err("deadline exceeded".to_string()),
        },
        Step::ReleaseAll => release_all(),
        Step::NotInput(_) => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sleep_interruptible_clamps_and_stops_promptly() {
        let started = Instant::now();
        let outcome = sleep_interruptible(60_000, started + Duration::from_secs(30), &mut || true);
        assert_eq!(outcome, SleepOutcome::Stopped);
        assert!(started.elapsed() < Duration::from_millis(500));
        let deadline = Instant::now() - Duration::from_millis(1);
        assert_eq!(
            sleep_interruptible(u32::MAX, deadline, &mut || false),
            SleepOutcome::Deadline
        );
        assert_eq!(
            sleep_interruptible(10, Instant::now() + Duration::from_secs(5), &mut || false),
            SleepOutcome::Done
        );
    }
}
