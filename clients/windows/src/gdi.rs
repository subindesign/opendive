//! GDI screen capture: `BitBlt` of the screen DC into a top-down 32-bit DIB
//! section (`BGRA`).
//!
//! The fallback behind Windows Graphics Capture (`wgc.rs`): it works on any
//! desktop session (also without DWM composition), at screen resolution.

use std::ffi::c_void;
use std::mem::size_of;

use windows::Win32::Foundation::HWND;
use windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, CAPTUREBLT, CreateCompatibleDC, CreateDIBSection,
    DIB_RGB_COLORS, DeleteDC, DeleteObject, GetDC, HBITMAP, HDC, HGDIOBJ, ReleaseDC, SRCCOPY,
    SelectObject,
};
use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};

use crate::client::epoch_now;
use crate::frame::{Frame, FramePump, Frames, Layout, Shot};

/// Grab the primary screen as packed RGB.
pub fn capture() -> Result<Frame, String> {
    let width = unsafe { GetSystemMetrics(SM_CXSCREEN) };
    let height = unsafe { GetSystemMetrics(SM_CYSCREEN) };
    if width <= 0 || height <= 0 {
        return Err("no primary screen".to_string());
    }
    unsafe {
        let screen: HDC = GetDC(Some(HWND::default()));
        if screen.is_invalid() {
            return Err("GetDC failed".to_string());
        }
        let result = capture_from(screen, width, height);
        ReleaseDC(Some(HWND::default()), screen);
        result
    }
}

unsafe fn capture_from(screen: HDC, width: i32, height: i32) -> Result<Frame, String> {
    unsafe {
        let memory = CreateCompatibleDC(Some(screen));
        if memory.is_invalid() {
            return Err("CreateCompatibleDC failed".to_string());
        }
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width,
                biHeight: -height, // top-down rows
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits: *mut c_void = std::ptr::null_mut();
        let bitmap: HBITMAP =
            match CreateDIBSection(Some(memory), &info, DIB_RGB_COLORS, &mut bits, None, 0) {
                Ok(bitmap) if !bits.is_null() => bitmap,
                Ok(_) => {
                    let _ = DeleteDC(memory);
                    return Err("CreateDIBSection gave no pixels".to_string());
                }
                Err(error) => {
                    let _ = DeleteDC(memory);
                    return Err(format!("CreateDIBSection: {error}"));
                }
            };
        let old = SelectObject(memory, HGDIOBJ(bitmap.0));
        let rop = windows::Win32::Graphics::Gdi::ROP_CODE(SRCCOPY.0 | CAPTUREBLT.0);
        let blt = BitBlt(memory, 0, 0, width, height, Some(screen), 0, 0, rop);
        let frame = match blt {
            Ok(()) => {
                let len = width as usize * height as usize * 4;
                // SAFETY: CreateDIBSection allocated a 32-bit top-down bitmap of
                // width x height pixels at `bits`.
                let data = std::slice::from_raw_parts(bits as *const u8, len);
                Frame::from_words(
                    width as u32,
                    height as u32,
                    width as usize * 4,
                    Layout::Bgrx,
                    data,
                )
                .ok_or_else(|| "the DIB section is too small for the screen".to_string())
            }
            Err(error) => Err(format!("BitBlt: {error}")),
        };
        SelectObject(memory, old);
        let _ = DeleteObject(HGDIOBJ(bitmap.0));
        let _ = DeleteDC(memory);
        frame
    }
}

/// A change-gated GDI frame source for the run loop.
pub struct GdiFrames {
    pump: FramePump,
}

impl GdiFrames {
    /// Frame source over `BitBlt` at `fps` (at least 0.5), longest edge
    /// `max_edge`.
    pub fn open(fps: f32, max_edge: u32) -> Result<Self, String> {
        // Prove the screen DC works now, so `--capture auto` can fall through
        // to the next backend when it does not.
        let _ = capture()?;
        Ok(Self {
            pump: FramePump::new(fps, max_edge),
        })
    }
}

impl Frames for GdiFrames {
    fn poll(&mut self) -> Option<Shot> {
        if !self.pump.due() {
            return None;
        }
        let frame = capture().ok()?;
        self.pump.shot(&frame, epoch_now())
    }
}
