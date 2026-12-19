//! The Windows tray icon: `Shell_NotifyIconW` on a hidden window.
//!
//! The counterpart of the macOS menu-bar item and the Linux
//! StatusNotifierItem: a taskbar notification-area icon whose colour is the
//! run [`Status::dot`], a tooltip carrying the run state, a left click
//! (`TrayEvent::Activate`) and a context menu with "Show OpenDive" and
//! "Quit OpenDive" (the macOS menu labels).

use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, Ordering};

use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, CreateBitmap, CreateDIBSection, DIB_RGB_COLORS,
    DeleteObject, HGDIOBJ,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Shell::{
    NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY, NOTIFYICONDATAW,
    Shell_NotifyIconW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreateIconIndirect, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyIcon,
    DestroyMenu, DestroyWindow, DispatchMessageW, FindWindowW, GetCursorPos, GetSystemMetrics,
    HICON, ICONINFO, MF_SEPARATOR, MF_STRING, MSG, PM_REMOVE, PeekMessageW, PostMessageW,
    RegisterClassW, SM_CXSMICON, SetForegroundWindow, TPM_LEFTALIGN, TPM_NONOTIFY, TPM_RETURNCMD,
    TrackPopupMenu, TranslateMessage, WINDOW_EX_STYLE, WM_APP, WM_LBUTTONUP, WM_MBUTTONUP, WM_NULL,
    WM_RBUTTONUP, WNDCLASSW, WS_POPUP,
};
use windows::core::{PCWSTR, w};

use crate::overlay::Status;
use crate::tray::{MenuAction, TrayEvent, TrayHost, icon_bgra, tooltip};

/// The tray callback message (`WM_APP + 1`).
const CALLBACK_MESSAGE: u32 = WM_APP + 1_000;
const TRAY_CLASS: PCWSTR = w!("OpenDiveTray");
const ICON_ID: u32 = 1;

static EVENTS: Mutex<Vec<TrayEvent>> = Mutex::new(Vec::new());
static NEXT_MENU_ACTION: AtomicU32 = AtomicU32::new(1);

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|error| error.into_inner())
}

fn push(event: TrayEvent) {
    lock(&EVENTS).push(event);
}

unsafe extern "system" fn tray_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    if msg == CALLBACK_MESSAGE {
        match lparam.0 as u32 {
            WM_LBUTTONUP => {
                push(TrayEvent::Activate);
                return LRESULT(0);
            }
            WM_MBUTTONUP => {
                push(TrayEvent::SecondaryActivate);
                return LRESULT(0);
            }
            WM_RBUTTONUP => {
                push(TrayEvent::ContextMenu);
                unsafe {
                    show_menu(hwnd);
                }
                return LRESULT(0);
            }
            _ => {}
        }
    }
    unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
}

unsafe fn show_menu(hwnd: HWND) {
    unsafe {
        let Ok(menu) = CreatePopupMenu() else {
            return;
        };
        let show = NEXT_MENU_ACTION.fetch_add(1, Ordering::Relaxed);
        let quit = NEXT_MENU_ACTION.fetch_add(1, Ordering::Relaxed);
        let _ = AppendMenuW(menu, MF_STRING, show as usize, w!("Show OpenDive"));
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
        let _ = AppendMenuW(menu, MF_STRING, quit as usize, w!("Quit OpenDive"));
        let mut point = POINT::default();
        let _ = GetCursorPos(&mut point);
        // The SetForegroundWindow / WM_NULL dance is the documented way to
        // make a tray popup menu dismiss when the user clicks elsewhere.
        let _ = SetForegroundWindow(hwnd);
        let command = TrackPopupMenu(
            menu,
            TPM_LEFTALIGN | TPM_RETURNCMD | TPM_NONOTIFY,
            point.x,
            point.y,
            Some(0),
            hwnd,
            None,
        )
        .0;
        let _ = PostMessageW(Some(hwnd), WM_NULL, WPARAM(0), LPARAM(0));
        let _ = DestroyMenu(menu);
        if command as u32 == show {
            push(TrayEvent::MenuItem(MenuAction::Show));
        } else if command as u32 == quit {
            push(TrayEvent::MenuItem(MenuAction::Quit));
        }
    }
}

fn register_tray_class() -> Result<(), String> {
    let module =
        unsafe { GetModuleHandleW(None) }.map_err(|error| format!("GetModuleHandleW: {error}"))?;
    let class = WNDCLASSW {
        lpfnWndProc: Some(tray_proc),
        hInstance: HINSTANCE(module.0),
        lpszClassName: TRAY_CLASS,
        ..Default::default()
    };
    unsafe { RegisterClassW(&class) };
    Ok(())
}

fn make_icon(status: Status, size: i32) -> Result<HICON, String> {
    let bgra = icon_bgra(size, status.dot());
    let width = size.max(1);
    let info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: width,
            biHeight: -width,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    unsafe {
        let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
        let color = CreateDIBSection(None, &info, DIB_RGB_COLORS, &mut bits, None, 0)
            .map_err(|error| format!("CreateDIBSection: {error}"))?;
        if bits.is_null() {
            let _ = DeleteObject(HGDIOBJ(color.0));
            return Err("CreateDIBSection gave no pixels".to_string());
        }
        std::ptr::copy_nonoverlapping(bgra.as_ptr(), bits as *mut u8, bgra.len());
        let mask = CreateBitmap(width, width, 1, 1, None);
        let icon_info = ICONINFO {
            fIcon: true.into(),
            xHotspot: 0,
            yHotspot: 0,
            hbmMask: mask,
            hbmColor: color,
        };
        let icon =
            CreateIconIndirect(&icon_info).map_err(|error| format!("CreateIconIndirect: {error}"));
        let _ = DeleteObject(HGDIOBJ(mask.0));
        let _ = DeleteObject(HGDIOBJ(color.0));
        icon
    }
}

fn notify_data(hwnd: HWND, icon: HICON, tip: &str) -> NOTIFYICONDATAW {
    let mut data = NOTIFYICONDATAW {
        cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: hwnd,
        uID: ICON_ID,
        uFlags: NIF_MESSAGE | NIF_ICON | NIF_TIP,
        uCallbackMessage: CALLBACK_MESSAGE,
        hIcon: icon,
        ..Default::default()
    };
    let units: Vec<u16> = tip.encode_utf16().take(127).collect();
    for (slot, unit) in data.szTip.iter_mut().zip(units) {
        *slot = unit;
    }
    data
}

/// The taskbar notification-area icon.
pub struct Tray {
    hwnd: HWND,
    icon: Mutex<HICON>,
    icon_size: i32,
}

impl Tray {
    /// Put an icon in the notification area under `title`; fails when the
    /// taskbar does not accept it (`Shell_NotifyIconW` false, e.g. no shell).
    pub fn connect(title: &str) -> Result<Self, String> {
        register_tray_class()?;
        let module = unsafe { GetModuleHandleW(None) }
            .map_err(|error| format!("GetModuleHandleW: {error}"))?;
        let hwnd = unsafe {
            CreateWindowExW(
                WINDOW_EX_STYLE(0),
                TRAY_CLASS,
                w!("opendive-tray"),
                WS_POPUP,
                0,
                0,
                0,
                0,
                None,
                None,
                Some(HINSTANCE(module.0)),
                None,
            )
        }
        .map_err(|error| format!("CreateWindowExW(tray): {error}"))?;
        let icon_size = unsafe { GetSystemMetrics(SM_CXSMICON) }.max(16);
        let icon = make_icon(Status::Idle, icon_size)?;
        let data = notify_data(hwnd, icon, &format!("OpenDive · {}", title));
        if !unsafe { Shell_NotifyIconW(NIM_ADD, &data) }.as_bool() {
            unsafe {
                let _ = DestroyIcon(icon);
                let _ = DestroyWindow(hwnd);
            }
            return Err("Shell_NotifyIconW(NIM_ADD) refused the icon".to_string());
        }
        Ok(Self {
            hwnd,
            icon: Mutex::new(icon),
            icon_size,
        })
    }

    /// The icon's notification-area id (`uID`).
    pub fn icon_id(&self) -> u32 {
        ICON_ID
    }
}

impl TrayHost for Tray {
    fn set_state(&self, status: Status, caption: &str, detail: &str) {
        let Ok(new_icon) = make_icon(status, self.icon_size) else {
            return;
        };
        let mut data = notify_data(self.hwnd, new_icon, &tooltip(status, caption, detail));
        data.uFlags = NIF_ICON | NIF_TIP;
        if unsafe { Shell_NotifyIconW(NIM_MODIFY, &data) }.as_bool() {
            let mut guard = lock(&self.icon);
            let old = std::mem::replace(&mut *guard, new_icon);
            unsafe {
                let _ = DestroyIcon(old);
            }
        } else {
            unsafe {
                let _ = DestroyIcon(new_icon);
            }
        }
    }

    fn poll(&self) -> Vec<TrayEvent> {
        let mut message = MSG::default();
        unsafe {
            while PeekMessageW(&mut message, Some(self.hwnd), 0, 0, PM_REMOVE).as_bool() {
                let _ = TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
        std::mem::take(&mut *lock(&EVENTS))
    }
}

impl Drop for Tray {
    fn drop(&mut self) {
        let data = NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: self.hwnd,
            uID: ICON_ID,
            ..Default::default()
        };
        unsafe {
            let _ = Shell_NotifyIconW(NIM_DELETE, &data);
            let old = *lock(&self.icon);
            let _ = DestroyIcon(old);
            let _ = DestroyWindow(self.hwnd);
        }
    }
}

/// Check the desktop shell for `doctor`: is the taskbar window present?
pub fn probe() -> Result<String, String> {
    let taskbar = unsafe { FindWindowW(w!("Shell_TrayWnd"), PCWSTR::null()) };
    match taskbar {
        Ok(hwnd) if !hwnd.0.is_null() => Ok("taskbar present (Shell_TrayWnd)".to_string()),
        _ => Err(
            "no taskbar window (Shell_TrayWnd); the icon appears once Explorer runs".to_string(),
        ),
    }
}
