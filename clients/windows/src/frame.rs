//! Frames: RGB pixels → downscale → 64×64 greyscale thumbnail gate → JPEG.
//!
//! The change gate mirrors the macOS app, the Linux client and the Python
//! brain: a 64×64 greyscale thumbnail, mean absolute difference ≥ 1.5 keeps
//! the frame. Windows capture (Graphics Capture and GDI) delivers BGRA, read
//! through [`Frame::from_words`] with [`Layout::Bgrx`].

/// Thumbnail edge in pixels (the change gate's comparison grid).
pub const THUMB_EDGE: usize = 64;

/// Mean absolute difference (0–255) at or above which a frame counts as changed.
pub const THRESHOLD: f32 = 1.5;

/// One screen frame as packed RGB (`width * height * 3` bytes).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    /// Width in pixels.
    pub width: u32,
    /// Height in pixels.
    pub height: u32,
    /// Packed RGB, three bytes per pixel, row-major.
    pub rgb: Vec<u8>,
}

impl Frame {
    /// A frame, when `rgb` really holds `width * height * 3` bytes.
    pub fn new(width: u32, height: u32, rgb: Vec<u8>) -> Option<Self> {
        let expected = width as usize * height as usize * 3;
        if width == 0 || height == 0 || rgb.len() != expected {
            return None;
        }
        Some(Self { width, height, rgb })
    }

    /// A flat colour frame (tests, and the first frame before any capture).
    pub fn solid(width: u32, height: u32, rgb: [u8; 3]) -> Self {
        let mut pixels = Vec::with_capacity(width as usize * height as usize * 3);
        for _ in 0..width as usize * height as usize {
            pixels.extend_from_slice(&rgb);
        }
        Self {
            width,
            height,
            rgb: pixels,
        }
    }

    /// Scale down so the longest edge is at most `max_edge` (no-op when it
    /// already fits, or `max_edge` is 0). Nearest-neighbour sampling.
    pub fn downscale(&self, max_edge: u32) -> Self {
        let longest = self.width.max(self.height);
        if max_edge == 0 || longest <= max_edge {
            return self.clone();
        }
        let scale = max_edge as f64 / longest as f64;
        let width = ((self.width as f64 * scale).round() as u32).max(1);
        let height = ((self.height as f64 * scale).round() as u32).max(1);
        let mut rgb = Vec::with_capacity(width as usize * height as usize * 3);
        for y in 0..height {
            let sy = (y as u64 * self.height as u64 / height as u64) as u32;
            for x in 0..width {
                let sx = (x as u64 * self.width as u64 / width as u64) as u32;
                let i = (sy as usize * self.width as usize + sx as usize) * 3;
                rgb.extend_from_slice(&self.rgb[i..i + 3]);
            }
        }
        Self { width, height, rgb }
    }

    /// The 64×64 greyscale thumbnail used by the change gate.
    pub fn thumbnail(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(THUMB_EDGE * THUMB_EDGE);
        for ty in 0..THUMB_EDGE {
            let sy = (ty as u64 * self.height as u64 / THUMB_EDGE as u64) as usize;
            for tx in 0..THUMB_EDGE {
                let sx = (tx as u64 * self.width as u64 / THUMB_EDGE as u64) as usize;
                let i = (sy * self.width as usize + sx) * 3;
                let (r, g, b) = (
                    u32::from(self.rgb[i]),
                    u32::from(self.rgb[i + 1]),
                    u32::from(self.rgb[i + 2]),
                );
                out.push(((299 * r + 587 * g + 114 * b) / 1000) as u8);
            }
        }
        out
    }

    /// Encode as JPEG at `quality` (1–100).
    pub fn jpeg(&self, quality: u8) -> Result<Vec<u8>, jpeg_encoder::EncodingError> {
        let mut out = Vec::new();
        let encoder = jpeg_encoder::Encoder::new(&mut out, quality);
        encoder.encode(
            &self.rgb,
            self.width as u16,
            self.height as u16,
            jpeg_encoder::ColorType::Rgb,
        )?;
        Ok(out)
    }
}

/// The byte order of a 32-bit-per-pixel surface (BGRx is what GDI and
/// Graphics Capture deliver on Windows).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Layout {
    /// Bytes of a pixel are B, G, R, x (little-endian `BGRx` / `BGRA`).
    Bgrx,
    /// Bytes of a pixel are R, G, B, x (little-endian `RGBx` / `RGBA`).
    Rgbx,
}

impl Frame {
    /// One frame from a 32-bit-per-pixel buffer, `stride` bytes per row (the
    /// alpha byte ignored). `None` when the buffer is too short for
    /// `width` × `height` (or `stride` cannot hold a row).
    pub fn from_words(
        width: u32,
        height: u32,
        stride: usize,
        layout: Layout,
        data: &[u8],
    ) -> Option<Self> {
        if width == 0 || height == 0 {
            return None;
        }
        let row = width as usize * 4;
        if stride < row {
            return None;
        }
        let end = stride.checked_mul(height as usize - 1)?.checked_add(row)?;
        if data.len() < end {
            return None;
        }
        let mut rgb = Vec::with_capacity(width as usize * height as usize * 3);
        for y in 0..height as usize {
            let start = y * stride;
            for pixel in data[start..start + row].as_chunks::<4>().0 {
                match layout {
                    Layout::Bgrx => rgb.extend_from_slice(&[pixel[2], pixel[1], pixel[0]]),
                    Layout::Rgbx => rgb.extend_from_slice(&[pixel[0], pixel[1], pixel[2]]),
                }
            }
        }
        Some(Self { width, height, rgb })
    }
}

/// One captured JPEG frame, ready to stream as `media.frame.meta` + `>BdI`.
#[derive(Debug, Clone, PartialEq)]
pub struct Shot {
    /// JPEG bytes.
    pub jpeg: Vec<u8>,
    /// Frame width in pixels (after downscaling).
    pub width: u32,
    /// Frame height in pixels (after downscaling).
    pub height: u32,
    /// Capture time, epoch seconds.
    pub ts: f64,
}

/// A source of changed frames for the run loop.
pub trait Frames {
    /// A new changed frame when one is due, else `None`. Called in a poll loop.
    fn poll(&mut self) -> Option<Shot>;
}

/// The change gate: remembers the last kept frame's thumbnail.
#[derive(Debug, Clone)]
pub struct ChangeGate {
    threshold: f32,
    previous: Option<Vec<u8>>,
}

impl ChangeGate {
    /// A gate at the default threshold ([`THRESHOLD`]).
    pub fn new() -> Self {
        Self::with_threshold(THRESHOLD)
    }

    /// A gate with a custom mean-difference threshold.
    pub fn with_threshold(threshold: f32) -> Self {
        Self {
            threshold,
            previous: None,
        }
    }

    /// True when `frame` differs from the last kept frame by at least the
    /// threshold (the first frame always counts).
    pub fn changed(&mut self, frame: &Frame) -> bool {
        let thumb = frame.thumbnail();
        let changed = match &self.previous {
            None => true,
            Some(previous) => {
                let total: u32 = previous
                    .iter()
                    .zip(thumb.iter())
                    .map(|(a, b)| u32::from((i16::from(*a) - i16::from(*b)).unsigned_abs()))
                    .sum();
                let mean = total as f32 / previous.len() as f32;
                mean >= self.threshold
            }
        };
        if changed {
            self.previous = Some(thumb);
        }
        changed
    }
}

impl Default for ChangeGate {
    fn default() -> Self {
        Self::new()
    }
}

/// A frame source's timing: at most one shot per `1 / fps`, with a change
/// gate, downscale and JPEG at quality 70. Shared by the WGC and GDI sources.
#[derive(Debug, Clone)]
pub struct FramePump {
    gate: ChangeGate,
    max_edge: u32,
    quality: u8,
    interval: std::time::Duration,
    next_due: std::time::Instant,
}

impl FramePump {
    /// A pump at `fps` (at least 0.5), longest edge `max_edge`, JPEG 70.
    pub fn new(fps: f32, max_edge: u32) -> Self {
        let fps = f64::from(fps.max(0.5));
        Self {
            gate: ChangeGate::new(),
            max_edge,
            quality: 70,
            interval: std::time::Duration::from_secs_f64(1.0 / fps),
            next_due: std::time::Instant::now(),
        }
    }

    /// True when this poll is due (and arms the next one).
    pub fn due(&mut self) -> bool {
        let now = std::time::Instant::now();
        if now < self.next_due {
            return false;
        }
        self.next_due = now + self.interval;
        true
    }

    /// Gate → downscale → JPEG → [`Shot`] (`None` when unchanged).
    pub fn shot(&mut self, frame: &Frame, ts: f64) -> Option<Shot> {
        if !self.gate.changed(frame) {
            return None;
        }
        let scaled = frame.downscale(self.max_edge);
        let jpeg = scaled.jpeg(self.quality).ok()?;
        Some(Shot {
            jpeg,
            width: scaled.width,
            height: scaled.height,
            ts,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn checker(width: u32, height: u32) -> Frame {
        let mut rgb = Vec::with_capacity(width as usize * height as usize * 3);
        for y in 0..height {
            for x in 0..width {
                if (x / 4 + y / 4) % 2 == 0 {
                    rgb.extend_from_slice(&[255, 255, 255]);
                } else {
                    rgb.extend_from_slice(&[0, 0, 0]);
                }
            }
        }
        Frame::new(width, height, rgb).expect("checker frame")
    }

    #[test]
    fn a_frame_needs_exactly_width_times_height_times_three_bytes() {
        assert!(Frame::new(2, 2, vec![0; 12]).is_some());
        assert!(Frame::new(2, 2, vec![0; 11]).is_none());
        assert!(Frame::new(0, 2, vec![]).is_none());
    }

    #[test]
    fn downscale_keeps_aspect_and_fits_max_edge() {
        let frame = checker(1920, 1080);
        let small = frame.downscale(1280);
        assert_eq!((small.width, small.height), (1280, 720));
        assert_eq!(small.rgb.len(), 1280 * 720 * 3);
        let same = checker(800, 600).downscale(1280);
        assert_eq!((same.width, same.height), (800, 600));
        let square = checker(100, 100).downscale(50);
        assert_eq!((square.width, square.height), (50, 50));
    }

    #[test]
    fn thumbnail_is_64_by_64_greyscale() {
        let white = Frame::solid(320, 200, [255, 255, 255]);
        let thumb = white.thumbnail();
        assert_eq!(thumb.len(), 64 * 64);
        assert!(thumb.iter().all(|v| *v == 255));
        let red = Frame::solid(10, 10, [255, 0, 0]);
        assert_eq!(red.thumbnail()[0], 76); // 299 * 255 / 1000
    }

    #[test]
    fn the_gate_keeps_the_first_frame_and_drops_an_identical_one() {
        let mut gate = ChangeGate::new();
        let frame = checker(320, 200);
        assert!(gate.changed(&frame));
        assert!(!gate.changed(&frame));
        assert!(!gate.changed(&frame.clone()));
    }

    #[test]
    fn the_gate_keeps_a_visibly_different_frame() {
        let mut gate = ChangeGate::new();
        assert!(gate.changed(&Frame::solid(320, 200, [0, 0, 0])));
        assert!(gate.changed(&Frame::solid(320, 200, [255, 255, 255])));
        // A 1-level change is below 1.5: dropped.
        assert!(!gate.changed(&Frame::solid(320, 200, [254, 254, 254])));
    }

    #[test]
    fn jpeg_encoding_yields_a_jpeg_marker() {
        let frame = checker(64, 48);
        let jpeg = frame.jpeg(70).expect("jpeg");
        assert_eq!(&jpeg[..3], &[0xff, 0xd8, 0xff]);
        assert!(jpeg.len() > 100);
    }

    #[test]
    fn words_become_rgb_in_either_layout() {
        // Two pixels: BGRx 10,20,30,x then 40,50,60,x.
        let bgrx = [10u8, 20, 30, 0, 40, 50, 60, 255];
        let frame = Frame::from_words(2, 1, 8, Layout::Bgrx, &bgrx).expect("bgrx");
        assert_eq!((frame.width, frame.height), (2, 1));
        assert_eq!(frame.rgb, vec![30, 20, 10, 60, 50, 40]);
        let rgbx = [10u8, 20, 30, 0, 40, 50, 60, 255];
        let frame = Frame::from_words(2, 1, 8, Layout::Rgbx, &rgbx).expect("rgbx");
        assert_eq!(frame.rgb, vec![10, 20, 30, 40, 50, 60]);
    }

    #[test]
    fn words_honour_the_stride_and_refuse_short_buffers() {
        // 2x2, stride 12 (4 bytes of padding per row).
        let mut data = vec![0u8; 24];
        data[0..4].copy_from_slice(&[1, 2, 3, 0]);
        data[12..16].copy_from_slice(&[4, 5, 6, 0]);
        let frame = Frame::from_words(2, 2, 12, Layout::Bgrx, &data).expect("strided");
        assert_eq!(frame.rgb[0..3], [3, 2, 1]);
        assert_eq!(frame.rgb[6..9], [6, 5, 4]);
        assert!(Frame::from_words(2, 2, 12, Layout::Bgrx, &data[..15]).is_none());
        assert!(Frame::from_words(2, 2, 4, Layout::Bgrx, &data).is_none());
        assert!(Frame::from_words(0, 2, 8, Layout::Bgrx, &data).is_none());
    }

    #[test]
    fn the_pump_gates_downscales_and_timestamps() {
        let mut pump = FramePump::new(2.0, 100);
        assert!(pump.due());
        assert!(
            !pump.due(),
            "the second poll in the same instant is not due"
        );
        let frame = checker(200, 100);
        let shot = pump.shot(&frame, 12.5).expect("first shot");
        assert_eq!((shot.width, shot.height), (100, 50));
        assert_eq!(shot.ts, 12.5);
        assert_eq!(&shot.jpeg[..3], &[0xff, 0xd8, 0xff]);
        assert!(pump.shot(&frame, 13.0).is_none(), "unchanged: gated");
    }
}
