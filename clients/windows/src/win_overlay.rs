//! The Windows overlay — the counterpart of the macOS `Overlay.swift` and
//! the Linux `X11Overlay`: topmost, borderless popup windows painted with
//! GDI: the companion strip (status dot, caption, detail) next to the
//! pointer, an action ring for `click`/`move`/`double`, and a clickable
//! confirmation strip.
//!
//! The windows are `WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`;
//! the companion and rings also carry `WS_EX_TRANSPARENT` so clicks pass
//! through them. The run loop's read poll is the message pump ([`pump`] in
//! `tick`), and every update forces a synchronous paint (`UpdateWindow`), so
//! the overlay draws even though the client has no message loop of its own.
//! Coordinates are physical screen pixels; no DPI scaling is applied.

use std::sync::Mutex;
use std::time::Instant;

use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{
    BeginPaint, CreatePen, CreateSolidBrush, DEFAULT_GUI_FONT, DT_LEFT, DT_NOPREFIX, DT_SINGLELINE,
    DeleteObject, DrawTextW, Ellipse, EndPaint, FillRect, FrameRect, GetStockObject, HDC, HGDIOBJ,
    InvalidateRect, PAINTSTRUCT, PS_SOLID, SelectObject, SetBkMode, SetTextColor, TRANSPARENT,
    UpdateWindow,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GetClientRect, GetCursorPos,
    GetSystemMetrics, HWND_TOPMOST, MSG, PM_REMOVE, PeekMessageW, RegisterClassW, SW_HIDE,
    SW_SHOWNOACTIVATE, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_SHOWWINDOW, SetWindowPos,
    ShowWindow, TranslateMessage, WINDOW_EX_STYLE, WM_LBUTTONDOWN, WM_PAINT, WNDCLASSW, WNDPROC,
    WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP,
};
use windows::core::{HSTRING, w};

use crate::overlay::{
    BUTTON, BUTTON_BORDER, COMPANION_HEIGHT, COMPANION_WIDTH, CONFIRM_BG, CONFIRM_BORDER,
    CONFIRM_HEIGHT, CONFIRM_WIDTH, DONE_LIFETIME, MAX_RINGS, NO_BUTTON, Overlay, PANEL,
    PANEL_BORDER, RAISE_INTERVAL, RING, RING_BACKING, RING_HEIGHT, RING_LIFETIME, RING_WIDTH,
    Status, TEXT, TEXT_DIM, YES_BUTTON, clip, companion_place, confirm_hit, confirm_place,
    quoted_text, ring_point,
};

const COMPANION_CLASS: windows::core::PCWSTR = w!("OpenDiveCompanion");
const RING_CLASS: windows::core::PCWSTR = w!("OpenDiveRing");
const CONFIRM_CLASS: windows::core::PCWSTR = w!("OpenDiveConfirm");

const COMPANION_EX: WINDOW_EX_STYLE = WINDOW_EX_STYLE(
    WS_EX_TOPMOST.0 | WS_EX_TOOLWINDOW.0 | WS_EX_NOACTIVATE.0 | WS_EX_TRANSPARENT.0,
);
const RING_EX: WINDOW_EX_STYLE = COMPANION_EX;
const CONFIRM_EX: WINDOW_EX_STYLE =
    WINDOW_EX_STYLE(WS_EX_TOPMOST.0 | WS_EX_TOOLWINDOW.0 | WS_EX_NOACTIVATE.0);

static COMPANION_TEXT: Mutex<(Status, String, String)> =
    Mutex::new((Status::Idle, String::new(), String::new()));
static RING_LABEL: Mutex<String> = Mutex::new(String::new());
static CONFIRM_TEXT: Mutex<(String, String, String)> =
    Mutex::new((String::new(), String::new(), String::new()));
static CONFIRM_ANSWER: Mutex<Option<bool>> = Mutex::new(None);

fn colourref(colour: u32) -> COLORREF {
    COLORREF(((colour & 0xff) << 16) | (colour & 0xff00) | ((colour >> 16) & 0xff))
}

unsafe fn fill(hdc: HDC, x: i32, y: i32, width: i32, height: i32, colour: u32) {
    let brush = unsafe { CreateSolidBrush(colourref(colour)) };
    let rect = RECT {
        left: x,
        top: y,
        right: x + width,
        bottom: y + height,
    };
    unsafe {
        FillRect(hdc, &rect, brush);
        let _ = DeleteObject(HGDIOBJ(brush.0));
    }
}

unsafe fn outline(hdc: HDC, x: i32, y: i32, width: i32, height: i32, colour: u32) {
    let brush = unsafe { CreateSolidBrush(colourref(colour)) };
    let rect = RECT {
        left: x,
        top: y,
        right: x + width,
        bottom: y + height,
    };
    unsafe {
        FrameRect(hdc, &rect, brush);
        let _ = DeleteObject(HGDIOBJ(brush.0));
    }
}

unsafe fn dot(hdc: HDC, x: i32, y: i32, size: i32, colour: u32) {
    unsafe {
        let brush = CreateSolidBrush(colourref(colour));
        let pen = CreatePen(PS_SOLID, 1, colourref(colour));
        let old_brush = SelectObject(hdc, HGDIOBJ(brush.0));
        let old_pen = SelectObject(hdc, HGDIOBJ(pen.0));
        let _ = Ellipse(hdc, x, y, x + size, y + size);
        SelectObject(hdc, old_brush);
        SelectObject(hdc, old_pen);
        let _ = DeleteObject(HGDIOBJ(brush.0));
        let _ = DeleteObject(HGDIOBJ(pen.0));
    }
}

unsafe fn text(hdc: HDC, x: i32, y: i32, value: &str, colour: u32) {
    let mut wide: Vec<u16> = value.encode_utf16().collect();
    let mut rect = RECT {
        left: x,
        top: y,
        right: x + 600,
        bottom: y + 28,
    };
    unsafe {
        SetBkMode(hdc, TRANSPARENT);
        SetTextColor(hdc, colourref(colour));
        let font = GetStockObject(DEFAULT_GUI_FONT);
        let old = SelectObject(hdc, font);
        DrawTextW(
            hdc,
            &mut wide,
            &mut rect,
            DT_LEFT | DT_SINGLELINE | DT_NOPREFIX,
        );
        SelectObject(hdc, old);
    }
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|error| error.into_inner())
}

unsafe extern "system" fn companion_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_PAINT => {
            unsafe {
                let mut ps = PAINTSTRUCT::default();
                let hdc = BeginPaint(hwnd, &mut ps);
                let mut rect = RECT::default();
                let _ = GetClientRect(hwnd, &mut rect);
                fill(hdc, 0, 0, rect.right, rect.bottom, PANEL);
                outline(hdc, 0, 0, rect.right, rect.bottom, PANEL_BORDER);
                let (status, caption, detail) = {
                    let guard = lock(&COMPANION_TEXT);
                    (guard.0, guard.1.clone(), guard.2.clone())
                };
                dot(hdc, 12, 24, 12, status.dot());
                let text_colour = if status == Status::Done {
                    status.dot()
                } else {
                    TEXT
                };
                text(hdc, 30, 14, &clip(&caption, 44), text_colour);
                if !detail.is_empty() {
                    text(hdc, 30, 36, &clip(&detail, 44), TEXT_DIM);
                }
                let _ = EndPaint(hwnd, &ps);
            }
            LRESULT(0)
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}

unsafe extern "system" fn ring_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_PAINT => {
            unsafe {
                let mut ps = PAINTSTRUCT::default();
                let hdc = BeginPaint(hwnd, &mut ps);
                fill(
                    hdc,
                    0,
                    0,
                    i32::from(RING_WIDTH),
                    i32::from(RING_HEIGHT),
                    RING_BACKING,
                );
                // A 44 px ring centred at (36, 26) and a 6 px dot at its centre.
                let pen = CreatePen(PS_SOLID, 3, colourref(RING));
                let old_pen = SelectObject(hdc, HGDIOBJ(pen.0));
                let old_brush = SelectObject(
                    hdc,
                    GetStockObject(windows::Win32::Graphics::Gdi::NULL_BRUSH),
                );
                let _ = Ellipse(hdc, 14, 4, 58, 48);
                SelectObject(hdc, old_brush);
                SelectObject(hdc, old_pen);
                let _ = DeleteObject(HGDIOBJ(pen.0));
                dot(hdc, 33, 23, 6, RING);
                // The label in a dark bar under the ring.
                fill(hdc, 4, 50, i32::from(RING_WIDTH) - 8, 18, PANEL);
                let label = lock(&RING_LABEL).clone();
                text(hdc, 8, 53, &clip(&label, 8), TEXT);
                let _ = EndPaint(hwnd, &ps);
            }
            LRESULT(0)
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}

unsafe extern "system" fn confirm_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_PAINT => {
            unsafe {
                let mut ps = PAINTSTRUCT::default();
                let hdc = BeginPaint(hwnd, &mut ps);
                fill(
                    hdc,
                    0,
                    0,
                    i32::from(CONFIRM_WIDTH),
                    i32::from(CONFIRM_HEIGHT),
                    CONFIRM_BG,
                );
                outline(
                    hdc,
                    0,
                    0,
                    i32::from(CONFIRM_WIDTH),
                    i32::from(CONFIRM_HEIGHT),
                    CONFIRM_BORDER,
                );
                let (line, code, reason) = {
                    let guard = lock(&CONFIRM_TEXT);
                    (guard.0.clone(), guard.1.clone(), guard.2.clone())
                };
                text(hdc, 10, 8, &clip(&format!("Run {line}?"), 46), TEXT);
                text(
                    hdc,
                    10,
                    30,
                    &clip(&format!("{code}: {reason}"), 46),
                    TEXT_DIM,
                );
                for (rect, label) in [(YES_BUTTON, "Yes, run it"), (NO_BUTTON, "No")] {
                    fill(
                        hdc,
                        i32::from(rect.x),
                        i32::from(rect.y),
                        i32::from(rect.width),
                        i32::from(rect.height),
                        BUTTON,
                    );
                    outline(
                        hdc,
                        i32::from(rect.x),
                        i32::from(rect.y),
                        i32::from(rect.width),
                        i32::from(rect.height),
                        BUTTON_BORDER,
                    );
                    text(
                        hdc,
                        i32::from(rect.x) + 8,
                        i32::from(rect.y) + 5,
                        label,
                        TEXT,
                    );
                }
                let _ = EndPaint(hwnd, &ps);
            }
            LRESULT(0)
        }
        WM_LBUTTONDOWN => {
            let x = (lparam.0 & 0xffff) as u16 as i16;
            let y = ((lparam.0 >> 16) & 0xffff) as u16 as i16;
            if let Some(answer) = confirm_hit(x, y) {
                *lock(&CONFIRM_ANSWER) = Some(answer);
            }
            LRESULT(0)
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}

fn register_classes() -> Result<(), String> {
    let module =
        unsafe { GetModuleHandleW(None) }.map_err(|error| format!("GetModuleHandleW: {error}"))?;
    let instance = windows::Win32::Foundation::HINSTANCE(module.0);
    let classes: [(windows::core::PCWSTR, WNDPROC); 3] = [
        (COMPANION_CLASS, Some(companion_proc)),
        (RING_CLASS, Some(ring_proc)),
        (CONFIRM_CLASS, Some(confirm_proc)),
    ];
    for (name, proc) in classes {
        let class = WNDCLASSW {
            lpfnWndProc: proc,
            hInstance: instance,
            lpszClassName: name,
            ..Default::default()
        };
        // A second overlay in the same process collides with the first's
        // class; the existing registration is fine.
        unsafe { RegisterClassW(&class) };
    }
    Ok(())
}

fn create_window(
    class: windows::core::PCWSTR,
    title: &str,
    x: i16,
    y: i16,
    width: i16,
    height: i16,
    ex_style: WINDOW_EX_STYLE,
) -> Result<HWND, String> {
    let title = HSTRING::from(title);
    unsafe {
        CreateWindowExW(
            ex_style,
            class,
            &title,
            WS_POPUP,
            i32::from(x),
            i32::from(y),
            i32::from(width),
            i32::from(height),
            None,
            None,
            None,
            None,
        )
    }
    .map_err(|error| format!("CreateWindowExW: {error}"))
}

fn show_window(hwnd: HWND, x: i16, y: i16, width: u16, height: u16) {
    unsafe {
        let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        let _ = SetWindowPos(
            hwnd,
            Some(HWND_TOPMOST),
            i32::from(x),
            i32::from(y),
            i32::from(width),
            i32::from(height),
            SWP_NOACTIVATE | SWP_SHOWWINDOW,
        );
        let _ = InvalidateRect(Some(hwnd), None, true);
        let _ = UpdateWindow(hwnd);
    }
}

/// Dispatch the queued Win32 messages (confirm clicks, repaints).
fn pump() {
    let mut message = MSG::default();
    unsafe {
        while PeekMessageW(&mut message, None, 0, 0, PM_REMOVE).as_bool() {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
}

fn screen_size() -> (u16, u16) {
    let width = unsafe { GetSystemMetrics(windows::Win32::UI::WindowsAndMessaging::SM_CXSCREEN) };
    let height = unsafe { GetSystemMetrics(windows::Win32::UI::WindowsAndMessaging::SM_CYSCREEN) };
    (width.max(1) as u16, height.max(1) as u16)
}

fn pointer() -> (i16, i16) {
    let mut point = POINT::default();
    let _ = unsafe { GetCursorPos(&mut point) };
    let x = point.x.clamp(i32::from(i16::MIN), i32::from(i16::MAX)) as i16;
    let y = point.y.clamp(i32::from(i16::MIN), i32::from(i16::MAX)) as i16;
    (x, y)
}

/// The Windows overlay: one companion window, up to eight action rings and
/// one confirmation strip.
pub struct WinOverlay {
    companion: HWND,
    companion_shown: bool,
    hide_at: Option<Instant>,
    rings: Vec<(HWND, Instant)>,
    confirm: Option<HWND>,
    last_raise: Instant,
}

impl WinOverlay {
    /// Register the window classes and create the (hidden) companion strip.
    pub fn connect() -> Result<Self, String> {
        register_classes()?;
        let companion = create_window(
            COMPANION_CLASS,
            "opendive-companion",
            0,
            0,
            COMPANION_WIDTH as i16,
            COMPANION_HEIGHT as i16,
            COMPANION_EX,
        )?;
        Ok(Self {
            companion,
            companion_shown: false,
            hide_at: None,
            rings: Vec::new(),
            confirm: None,
            last_raise: Instant::now(),
        })
    }

    fn show_companion(&mut self) {
        let (x, y) = companion_place(pointer(), screen_size());
        show_window(self.companion, x, y, COMPANION_WIDTH, COMPANION_HEIGHT);
        self.companion_shown = true;
    }

    fn show_ring(&mut self, line: &str, frame: Option<(u32, u32)>) {
        let screen = screen_size();
        let Some((px, py, label)) = ring_point(line, screen, frame) else {
            return;
        };
        *lock(&RING_LABEL) = label.to_string();
        let ox = (px - i32::from(RING_WIDTH / 2))
            .clamp(0, (i32::from(screen.0) - i32::from(RING_WIDTH)).max(0)) as i16;
        let oy = (py - 26).clamp(0, (i32::from(screen.1) - i32::from(RING_HEIGHT)).max(0)) as i16;
        match create_window(
            RING_CLASS,
            "opendive-ring",
            ox,
            oy,
            RING_WIDTH as i16,
            RING_HEIGHT as i16,
            RING_EX,
        ) {
            Ok(hwnd) => {
                show_window(hwnd, ox, oy, RING_WIDTH, RING_HEIGHT);
                self.rings.push((hwnd, Instant::now()));
                while self.rings.len() > MAX_RINGS {
                    let (old, _) = self.rings.remove(0);
                    unsafe {
                        let _ = DestroyWindow(old);
                    }
                }
            }
            Err(error) => eprintln!("opendive-windows: ring: {error}"),
        }
    }

    fn show_confirm(&mut self, line: &str, code: &str, reason: &str) -> bool {
        self.hide_confirm();
        *lock(&CONFIRM_TEXT) = (line.to_string(), code.to_string(), reason.to_string());
        let (x, y) = confirm_place(pointer(), screen_size());
        match create_window(
            CONFIRM_CLASS,
            "opendive-confirm",
            x,
            y,
            CONFIRM_WIDTH as i16,
            CONFIRM_HEIGHT as i16,
            CONFIRM_EX,
        ) {
            Ok(hwnd) => {
                show_window(hwnd, x, y, CONFIRM_WIDTH, CONFIRM_HEIGHT);
                self.confirm = Some(hwnd);
                true
            }
            Err(error) => {
                eprintln!("opendive-windows: confirm: {error}");
                false
            }
        }
    }
}

impl Overlay for WinOverlay {
    fn state(&mut self, status: Status, caption: &str, detail: &str) {
        *lock(&COMPANION_TEXT) = (status, caption.to_string(), detail.to_string());
        self.hide_at = None;
        self.show_companion();
    }

    fn command(&mut self, line: &str, frame: Option<(u32, u32)>) {
        {
            let mut guard = lock(&COMPANION_TEXT);
            guard.2 = line.to_string();
            if let Some(text) = quoted_text(line, "say").or_else(|| quoted_text(line, "done")) {
                guard.1 = text;
            }
        }
        self.show_ring(line, frame);
        self.show_companion();
    }

    fn rejected(&mut self, code: &str, message: &str) {
        lock(&COMPANION_TEXT).2 = format!("x {code} — {message}");
        self.show_companion();
    }

    fn confirm(&mut self, line: &str, code: &str, reason: &str) -> bool {
        self.show_confirm(line, code, reason)
    }

    fn hide_confirm(&mut self) {
        if let Some(hwnd) = self.confirm.take() {
            unsafe {
                let _ = DestroyWindow(hwnd);
            }
        }
        *lock(&CONFIRM_ANSWER) = None;
    }

    fn poll_answer(&mut self) -> Option<bool> {
        pump();
        *lock(&CONFIRM_ANSWER)
    }

    fn outcome(&mut self, line: &str, ran: bool, note: &str) {
        self.hide_confirm();
        lock(&COMPANION_TEXT).2 = if ran {
            format!("✓ ran {line}")
        } else if note.is_empty() {
            "✗ not run".to_string()
        } else {
            format!("✗ {note}")
        };
        self.show_companion();
    }

    fn finished(&mut self, stop: &str, turns: u32, commands: u32) {
        self.hide_confirm();
        {
            let mut guard = lock(&COMPANION_TEXT);
            guard.0 = Status::Done;
            guard.2 = format!("stop {stop} · {turns} turns · {commands} commands");
        }
        self.show_companion();
        self.hide_at = Some(Instant::now() + DONE_LIFETIME);
    }

    fn tick(&mut self) {
        pump();
        let now = Instant::now();
        let mut expired = Vec::new();
        self.rings.retain(|(hwnd, at)| {
            if now.duration_since(*at) >= RING_LIFETIME {
                expired.push(*hwnd);
                false
            } else {
                true
            }
        });
        for hwnd in expired {
            unsafe {
                let _ = DestroyWindow(hwnd);
            }
        }
        if let Some(at) = self.hide_at
            && now >= at
        {
            self.hide_at = None;
            if self.companion_shown {
                self.companion_shown = false;
                unsafe {
                    let _ = ShowWindow(self.companion, SW_HIDE);
                }
            }
        }
        if now.duration_since(self.last_raise) >= RAISE_INTERVAL {
            self.last_raise = now;
            if self.companion_shown {
                unsafe {
                    let _ = SetWindowPos(
                        self.companion,
                        Some(HWND_TOPMOST),
                        0,
                        0,
                        0,
                        0,
                        SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
                    );
                }
            }
            if let Some(hwnd) = self.confirm {
                unsafe {
                    let _ = SetWindowPos(
                        hwnd,
                        Some(HWND_TOPMOST),
                        0,
                        0,
                        0,
                        0,
                        SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
                    );
                }
            }
        }
    }
}

impl Drop for WinOverlay {
    fn drop(&mut self) {
        unsafe {
            for (hwnd, _) in &self.rings {
                let _ = DestroyWindow(*hwnd);
            }
            if let Some(hwnd) = self.confirm {
                let _ = DestroyWindow(hwnd);
            }
            let _ = DestroyWindow(self.companion);
        }
    }
}
