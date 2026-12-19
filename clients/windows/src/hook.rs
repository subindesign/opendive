//! The Windows low-level keyboard hook (`WH_KEYBOARD_LL`): Escape presses
//! arrive while any window has focus and feed the Esc×2 kill switch.
//!
//! The Linux client grabs Escape on the X server; Windows' counterpart is a
//! global low-level hook on its own thread with a message loop. Each
//! `WM_KEYDOWN` of Escape is sent over a channel to [`EscHook`], whose
//! `kill_triggered` feeds the pure [`EscKill`] detector.

use std::sync::Mutex;
use std::sync::mpsc::{self, Receiver, Sender};
use std::time::Duration;

use windows::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::UI::Input::KeyboardAndMouse::VK_ESCAPE;
use windows::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, DispatchMessageW, GetMessageW, KBDLLHOOKSTRUCT, MSG, PostThreadMessageW,
    SetWindowsHookExW, TranslateMessage, WH_KEYBOARD_LL, WM_KEYDOWN, WM_QUIT,
};

use crate::kill::EscKill;

/// Where the hook callback (an `extern "system"` function with no state)
/// sends its presses.
static PRESSES: Mutex<Option<Sender<()>>> = Mutex::new(None);

unsafe extern "system" fn keyboard_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 && wparam.0 as u32 == WM_KEYDOWN {
        // SAFETY: the hook contract gives a KBDLLHOOKSTRUCT pointer as lparam.
        let info = unsafe { &*(lparam.0 as *const KBDLLHOOKSTRUCT) };
        if info.vkCode == u32::from(VK_ESCAPE.0) {
            let guard = PRESSES.lock().unwrap_or_else(|error| error.into_inner());
            if let Some(sender) = guard.as_ref() {
                let _ = sender.send(());
            }
        }
    }
    unsafe { CallNextHookEx(None, code, wparam, lparam) }
}

/// The Esc×2 kill switch: a global keyboard hook on a dedicated thread.
pub struct EscHook {
    presses: Receiver<()>,
    kill: EscKill,
    thread_id: Option<u32>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl EscHook {
    /// Install the low-level keyboard hook; fails when Windows refuses it.
    pub fn start() -> Result<Self, String> {
        let (sender, presses) = mpsc::channel();
        *PRESSES.lock().unwrap_or_else(|error| error.into_inner()) = Some(sender);
        let (ready_sender, ready) = mpsc::channel::<Result<u32, String>>();
        let thread = std::thread::spawn(move || {
            let hook = unsafe { SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard_proc), None, 0) };
            let hook = match hook {
                Ok(hook) => hook,
                Err(error) => {
                    let _ = ready_sender.send(Err(format!("SetWindowsHookExW: {error}")));
                    return;
                }
            };
            let thread_id = unsafe { GetCurrentThreadId() };
            let _ = ready_sender.send(Ok(thread_id));
            let mut message = MSG::default();
            // SAFETY: a standard Win32 message loop; GetMessageW returns 0 on
            // WM_QUIT and a negative value on error.
            while unsafe { GetMessageW(&mut message, None, 0, 0) }.as_bool() {
                unsafe {
                    let _ = TranslateMessage(&message);
                    DispatchMessageW(&message);
                }
            }
            unsafe {
                let _ = windows::Win32::UI::WindowsAndMessaging::UnhookWindowsHookEx(hook);
            }
        });
        match ready.recv_timeout(Duration::from_secs(2)) {
            Ok(Ok(thread_id)) => Ok(Self {
                presses,
                kill: EscKill::new(),
                thread_id: Some(thread_id),
                thread: Some(thread),
            }),
            Ok(Err(error)) => Err(error),
            Err(error) => Err(format!("the keyboard hook did not start: {error}")),
        }
    }

    /// Drain the Escape presses the hook saw; true once two arrived within
    /// the kill window.
    pub fn kill_triggered(&mut self) -> bool {
        while self.presses.try_recv().is_ok() {
            if self.kill.press(std::time::Instant::now()) {
                return true;
            }
        }
        self.kill.fired()
    }
}

impl Drop for EscHook {
    fn drop(&mut self) {
        // Drop the sender so the callback can no longer reach us, then post
        // WM_QUIT to the hook thread so it runs UnhookWindowsHookEx and exits;
        // join it so the hook is gone before this returns.
        *PRESSES.lock().unwrap_or_else(|error| error.into_inner()) = None;
        if let Some(thread_id) = self.thread_id.take()
            && let Some(thread) = self.thread.take()
            // SAFETY: PostThreadMessageW only queues WM_QUIT on a valid thread.
            && unsafe { PostThreadMessageW(thread_id, WM_QUIT, WPARAM(0), LPARAM(0)) }.is_ok()
        {
            let _ = thread.join();
        }
    }
}
