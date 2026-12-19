//! Windows Graphics Capture (`Windows.Graphics.Capture`): the primary screen
//! frame source.
//!
//! A Direct3D 11 device (BGRA), a `Direct3D11CaptureFramePool` on the primary
//! monitor (via `IGraphicsCaptureItemInterop::CreateForMonitor`), a capture
//! session, and each new frame's surface copied into a staging texture and
//! mapped to read the BGRA pixels. The pool is free-threaded so `poll` picks
//! up the latest frame without a message loop.
//!
//! The macOS app uses ScreenCaptureKit for the same job; the Linux Wayland
//! path uses the portal + PipeWire.

use windows::Graphics::Capture::{
    Direct3D11CaptureFramePool, GraphicsCaptureItem, GraphicsCaptureSession,
};
use windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;
use windows::Graphics::DirectX::DirectXPixelFormat;
use windows::Graphics::SizeInt32;
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_HARDWARE;
use windows::Win32::Graphics::Direct3D11::{
    D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAP_READ, D3D11_SDK_VERSION,
    D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING, D3D11CreateDevice, ID3D11Device,
    ID3D11DeviceContext, ID3D11Texture2D,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Gdi::{MONITOR_DEFAULTTOPRIMARY, MonitorFromPoint};
use windows::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx};
use windows::Win32::System::WinRT::Direct3D11::{
    CreateDirect3D11DeviceFromDXGIDevice, IDirect3DDxgiInterfaceAccess,
};
use windows::Win32::System::WinRT::Graphics::Capture::IGraphicsCaptureItemInterop;
use windows::core::Interface;

use crate::client::epoch_now;
use crate::frame::{Frame, FramePump, Frames, Layout, Shot};

/// The Windows Graphics Capture frame source.
pub struct WgcFrames {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    pool: Direct3D11CaptureFramePool,
    _session: GraphicsCaptureSession,
    pump: FramePump,
}

impl WgcFrames {
    /// Start a capture session on the primary monitor; fails when the OS has
    /// no Graphics Capture (pre-1903 Windows) or Direct3D 11 is unavailable.
    pub fn open(fps: f32, max_edge: u32) -> Result<Self, String> {
        unsafe { start(fps, max_edge) }
    }

    fn grab(&self) -> Result<Frame, String> {
        unsafe {
            let frame = self
                .pool
                .TryGetNextFrame()
                .map_err(|error| format!("TryGetNextFrame: {error}"))?;
            let surface = frame
                .Surface()
                .map_err(|error| format!("frame.Surface: {error}"))?;
            let access: IDirect3DDxgiInterfaceAccess = surface
                .cast()
                .map_err(|error| format!("IDirect3DDxgiInterfaceAccess: {error}"))?;
            let texture: ID3D11Texture2D = access
                .GetInterface()
                .map_err(|error| format!("GetInterface(ID3D11Texture2D): {error}"))?;
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            texture.GetDesc(&mut desc);
            let (width, height) = (desc.Width, desc.Height);
            if width == 0 || height == 0 {
                return Err("the captured frame is empty".to_string());
            }
            let staging_desc = D3D11_TEXTURE2D_DESC {
                Width: width,
                Height: height,
                MipLevels: 1,
                ArraySize: 1,
                Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                SampleDesc: DXGI_SAMPLE_DESC {
                    Count: 1,
                    Quality: 0,
                },
                Usage: D3D11_USAGE_STAGING,
                BindFlags: 0,
                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                MiscFlags: 0,
            };
            let mut staging: Option<ID3D11Texture2D> = None;
            self.device
                .CreateTexture2D(&staging_desc, None, Some(&mut staging))
                .map_err(|error| format!("CreateTexture2D(staging): {error}"))?;
            let staging =
                staging.ok_or_else(|| "CreateTexture2D gave no staging texture".to_string())?;
            let source: windows::Win32::Graphics::Direct3D11::ID3D11Resource = texture
                .cast()
                .map_err(|error| format!("ID3D11Resource: {error}"))?;
            let dest: windows::Win32::Graphics::Direct3D11::ID3D11Resource = staging
                .cast()
                .map_err(|error| format!("ID3D11Resource: {error}"))?;
            self.context.CopyResource(Some(&dest), Some(&source));
            let mut mapped =
                windows::Win32::Graphics::Direct3D11::D3D11_MAPPED_SUBRESOURCE::default();
            self.context
                .Map(&dest, 0, D3D11_MAP_READ, 0, Some(&mut mapped))
                .map_err(|error| format!("Map(staging): {error}"))?;
            let row_pitch = mapped.RowPitch as usize;
            let data =
                std::slice::from_raw_parts(mapped.pData as *const u8, row_pitch * height as usize);
            let result = Frame::from_words(width, height, row_pitch, Layout::Bgrx, data)
                .ok_or_else(|| "the mapped frame is too small".to_string());
            self.context.Unmap(&dest, 0);
            result
        }
    }
}

unsafe fn start(fps: f32, max_edge: u32) -> Result<WgcFrames, String> {
    let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let mut device: Option<ID3D11Device> = None;
    let mut context: Option<ID3D11DeviceContext> = None;
    unsafe {
        D3D11CreateDevice(
            None,
            D3D_DRIVER_TYPE_HARDWARE,
            windows::Win32::Foundation::HMODULE::default(),
            D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            None,
            D3D11_SDK_VERSION,
            Some(&mut device),
            None,
            Some(&mut context),
        )
    }
    .map_err(|error| format!("D3D11CreateDevice: {error}"))?;
    let device = device.ok_or_else(|| "D3D11CreateDevice gave no device".to_string())?;
    let context = context.ok_or_else(|| "D3D11CreateDevice gave no context".to_string())?;
    let dxgi_device: windows::Win32::Graphics::Dxgi::IDXGIDevice = device
        .cast()
        .map_err(|error| format!("IDXGIDevice: {error}"))?;
    let inspectable = unsafe { CreateDirect3D11DeviceFromDXGIDevice(&dxgi_device) }
        .map_err(|error| format!("CreateDirect3D11DeviceFromDXGIDevice: {error}"))?;
    let direct3d_device: IDirect3DDevice = inspectable
        .cast()
        .map_err(|error| format!("IDirect3DDevice: {error}"))?;

    let interop: IGraphicsCaptureItemInterop =
        windows::core::factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()
            .map_err(|error| format!("IGraphicsCaptureItemInterop: {error}"))?;
    let monitor = unsafe {
        MonitorFromPoint(
            windows::Win32::Foundation::POINT { x: 0, y: 0 },
            MONITOR_DEFAULTTOPRIMARY,
        )
    };
    let item: GraphicsCaptureItem = unsafe { interop.CreateForMonitor(monitor) }
        .map_err(|error| format!("CreateForMonitor: {error}"))?;
    let size: SizeInt32 = item.Size().map_err(|error| format!("item.Size: {error}"))?;
    let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(
        &direct3d_device,
        DirectXPixelFormat::B8G8R8A8UIntNormalized,
        2,
        size,
    )
    .map_err(|error| format!("CreateFreeThreaded: {error}"))?;
    let session = pool
        .CreateCaptureSession(&item)
        .map_err(|error| format!("CreateCaptureSession: {error}"))?;
    let _ = session.SetIsCursorCaptureEnabled(false);
    let _ = session.SetIsBorderRequired(false);
    session
        .StartCapture()
        .map_err(|error| format!("StartCapture: {error}"))?;
    Ok(WgcFrames {
        device,
        context,
        pool,
        _session: session,
        pump: FramePump::new(fps, max_edge),
    })
}

impl Frames for WgcFrames {
    fn poll(&mut self) -> Option<Shot> {
        if !self.pump.due() {
            return None;
        }
        let frame = self.grab().ok()?;
        self.pump.shot(&frame, epoch_now())
    }
}
