//! Microphone capture (cpal), resampling and WAV — the counterpart of the
//! macOS app's `Voice.swift`: capture, mix to mono, 16 kHz, an RMS floor
//! (whisper hallucinates on silence), and an in-memory 16-bit WAV for the
//! local STT server ([`crate::stt`]).
//!
//! The capture path is cpal (ALSA on Linux, CoreAudio on macOS); the DSP here
//! (channel mix, linear resample, RMS, WAV encode/decode) is plain Rust and
//! unit-tested.

use std::fmt;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, Sample, SampleFormat, SizedSample};

/// The rate the STT servers expect: 16 kHz mono.
pub const TARGET_RATE: u32 = 16_000;

/// Root-mean-square floor below which audio counts as silence (the macOS
/// app's `VoiceCapture.silenceRMS`).
pub const SILENCE_RMS: f32 = 0.004;

/// How often a partial snapshot is offered while recording.
pub const PARTIAL_EVERY: Duration = Duration::from_millis(600);

/// At least this many 16 kHz samples (0.5 s) before a partial snapshot is
/// worth a transcription request.
pub const MIN_PARTIAL_SAMPLES: usize = 8_000;

/// Under this many 16 kHz samples (0.25 s) — the macOS app's
/// `data.count > 4000` — a recording is too short to hold speech.
pub const MIN_FINAL_SAMPLES: usize = 4_000;

/// What can go wrong opening or reading the microphone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AudioError {
    /// No input device, or `--device` / `--voice-device` matched none.
    NoDevice(String),
    /// The device refused the stream or its configuration.
    Stream(String),
}

impl fmt::Display for AudioError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            AudioError::NoDevice(message) => write!(f, "no input device: {message}"),
            AudioError::Stream(message) => write!(f, "audio stream: {message}"),
        }
    }
}

impl std::error::Error for AudioError {}

/// Root-mean-square level of the samples (`0.0` for none).
pub fn rms(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let sum: f32 = samples.iter().map(|sample| sample * sample).sum();
    (sum / samples.len() as f32).sqrt()
}

/// Mix interleaved channels down to mono (a trailing partial frame is
/// ignored).
pub fn to_mono(interleaved: &[f32], channels: usize) -> Vec<f32> {
    if channels <= 1 {
        return interleaved.to_vec();
    }
    interleaved
        .chunks_exact(channels)
        .map(|frame| frame.iter().sum::<f32>() / channels as f32)
        .collect()
}

/// Linear-interpolation resample between two rates.
pub fn resample(samples: &[f32], from: u32, to: u32) -> Vec<f32> {
    if samples.is_empty() || from == 0 || to == 0 {
        return Vec::new();
    }
    if from == to {
        return samples.to_vec();
    }
    let ratio = f64::from(from) / f64::from(to);
    let out_len = ((samples.len() as u64 * u64::from(to)) / u64::from(from)).max(1) as usize;
    let last = samples.len() - 1;
    let mut out = Vec::with_capacity(out_len);
    for i in 0..out_len {
        let pos = i as f64 * ratio;
        let index = pos.floor() as usize;
        let frac = (pos - index as f64) as f32;
        let a = samples[index.min(last)];
        let b = samples[(index + 1).min(last)];
        out.push(a + (b - a) * frac);
    }
    out
}

/// 16-bit mono PCM WAV, in memory, with the same header layout as
/// `VoiceCapture.wavData` in the macOS app.
pub fn wav_bytes(samples: &[f32], sample_rate: u32) -> Vec<u8> {
    let data_len = samples.len() as u32 * 2;
    let mut out = Vec::with_capacity(44 + samples.len() * 2);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data_len).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&1u16.to_le_bytes()); // mono
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&(sample_rate * 2).to_le_bytes()); // byte rate
    out.extend_from_slice(&2u16.to_le_bytes()); // block align
    out.extend_from_slice(&16u16.to_le_bytes()); // bits per sample
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    for sample in samples {
        let clamped = sample.clamp(-1.0, 1.0);
        let pcm = (clamped * 32767.0).round() as i16;
        out.extend_from_slice(&pcm.to_le_bytes());
    }
    out
}

/// A decoded WAV file: interleaved samples (call [`Wav::mono`] for mono).
#[derive(Debug, Clone, PartialEq)]
pub struct Wav {
    /// Samples per second.
    pub sample_rate: u32,
    /// Interleaved channel count.
    pub channels: u16,
    /// Interleaved samples (`channels` values per frame, `-1.0..=1.0`).
    pub samples: Vec<f32>,
}

impl Wav {
    /// The mono mix of the file.
    pub fn mono(&self) -> Vec<f32> {
        to_mono(&self.samples, usize::from(self.channels))
    }
}

/// Decode a RIFF/WAVE file (16-bit PCM or 32-bit float, any rate/channels —
/// what `voice --wav FILE` accepts).
pub fn parse_wav(bytes: &[u8]) -> Result<Wav, String> {
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err("not a RIFF/WAVE file".to_string());
    }
    let mut pos = 12;
    let mut fmt: Option<(u16, u16, u32, u16)> = None;
    let mut data: Option<&[u8]> = None;
    while pos + 8 <= bytes.len() {
        let id = &bytes[pos..pos + 4];
        let size = u32::from_le_bytes([
            bytes[pos + 4],
            bytes[pos + 5],
            bytes[pos + 6],
            bytes[pos + 7],
        ]) as usize;
        let start = pos + 8;
        let end = start.saturating_add(size).min(bytes.len());
        match id {
            b"fmt " => {
                if end - start < 16 {
                    return Err("fmt chunk is too short".to_string());
                }
                let format = u16::from_le_bytes([bytes[start], bytes[start + 1]]);
                let channels = u16::from_le_bytes([bytes[start + 2], bytes[start + 3]]);
                let rate = u32::from_le_bytes([
                    bytes[start + 4],
                    bytes[start + 5],
                    bytes[start + 6],
                    bytes[start + 7],
                ]);
                let bits = u16::from_le_bytes([bytes[start + 14], bytes[start + 15]]);
                fmt = Some((format, channels, rate, bits));
            }
            b"data" => data = Some(&bytes[start..end]),
            _ => {}
        }
        pos = start.saturating_add(size).saturating_add(size & 1);
    }
    let (format, channels, rate, bits) = fmt.ok_or_else(|| "no fmt chunk".to_string())?;
    if channels == 0 || rate == 0 {
        return Err("fmt chunk has no channels or sample rate".to_string());
    }
    let data = data.ok_or_else(|| "no data chunk".to_string())?;
    let samples: Vec<f32> = match (format, bits) {
        (1, 16) => data
            .as_chunks::<2>()
            .0
            .iter()
            .map(|pair| f32::from(i16::from_le_bytes(*pair)) / 32768.0)
            .collect(),
        (3, 32) => data
            .as_chunks::<4>()
            .0
            .iter()
            .map(|quad| f32::from_le_bytes(*quad))
            .collect(),
        _ => {
            return Err(format!(
                "unsupported WAV encoding (format {format}, {bits} bits): use 16-bit PCM or 32-bit float"
            ));
        }
    };
    Ok(Wav {
        sample_rate: rate,
        channels,
        samples,
    })
}

/// One input device, as `voice --devices` and `doctor` show it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InputDevice {
    /// Stable id (`alsa:default`, …).
    pub id: String,
    /// Human-readable name.
    pub name: String,
    /// True for the host's default input device.
    pub default: bool,
}

impl fmt::Display for InputDevice {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{} · {}{}",
            self.id,
            self.name,
            if self.default { " (default)" } else { "" }
        )
    }
}

/// The host's input devices; the default input device is always included.
pub fn input_devices() -> Result<Vec<InputDevice>, AudioError> {
    let host = cpal::default_host();
    let default_id = host
        .default_input_device()
        .and_then(|device| device.id().ok())
        .map(|id| id.to_string());
    let devices = host
        .devices()
        .map_err(|error| AudioError::Stream(format!("enumerate: {error}")))?;
    let mut out = Vec::new();
    for device in devices {
        let id = device.id().map(|id| id.to_string()).unwrap_or_default();
        let default = default_id.as_deref() == Some(id.as_str());
        if !device.supports_input() && !default {
            continue;
        }
        let name = device
            .description()
            .map(|description| description.name().to_string())
            .unwrap_or_else(|_| id.clone());
        out.push(InputDevice { id, name, default });
    }
    if let Some(id) = default_id
        && !out.iter().any(|device| device.default)
    {
        out.push(InputDevice {
            id,
            name: "default".to_string(),
            default: true,
        });
    }
    Ok(out)
}

/// Resolve a `--device` / `--voice-device` choice: `None` (or `"default"`)
/// is the host default; anything else matches a device id, its suffix after
/// `:`, its name (case-insensitive substring).
fn open_device(choice: Option<&str>) -> Result<(cpal::Device, String), AudioError> {
    let host = cpal::default_host();
    if let Some(choice) = choice
        .map(str::trim)
        .filter(|c| !c.is_empty() && *c != "default")
    {
        let devices = host
            .devices()
            .map_err(|error| AudioError::Stream(format!("enumerate: {error}")))?;
        let needle = choice.to_ascii_lowercase();
        for device in devices {
            let id = device.id().map(|id| id.to_string()).unwrap_or_default();
            let name = device
                .description()
                .map(|description| description.name().to_string())
                .unwrap_or_default();
            let matches = id == choice
                || id.rsplit(':').next() == Some(choice)
                || name.eq_ignore_ascii_case(choice)
                || name.to_ascii_lowercase().contains(&needle);
            if !matches {
                continue;
            }
            if !device.supports_input() {
                return Err(AudioError::NoDevice(format!(
                    "{choice:?} is not an input device (try `voice --devices`)"
                )));
            }
            return Ok((device, format!("{id} {name}").trim().to_string()));
        }
        return Err(AudioError::NoDevice(format!(
            "{choice:?} matched no input device (try `voice --devices`)"
        )));
    }
    let device = host
        .default_input_device()
        .ok_or_else(|| AudioError::NoDevice("the host has no default input device".to_string()))?;
    let name = device
        .description()
        .map(|description| description.name().to_string())
        .unwrap_or_else(|_| "default".to_string());
    Ok((device, name))
}

/// One recording: 16 kHz mono samples plus what the device delivered.
#[derive(Debug, Clone)]
pub struct Recording {
    /// 16 kHz mono samples.
    pub samples: Vec<f32>,
    /// The device that was opened (its name).
    pub device: String,
    /// The device's own sample rate before resampling.
    pub rate: u32,
    /// The device's channel count before the mono mix.
    pub channels: u16,
}

/// Record for `duration` from `device` (the default input device when
/// `None`), calling `on_partial` with a 16 kHz snapshot every
/// [`PARTIAL_EVERY`] while the audio is above the silence floor.
pub fn record(
    device: Option<&str>,
    duration: Duration,
    on_partial: &mut dyn FnMut(&[f32]),
) -> Result<Recording, AudioError> {
    let (device, label) = open_device(device)?;
    let supported = device
        .default_input_config()
        .map_err(|error| AudioError::Stream(format!("{label}: {error}")))?;
    let rate = supported.sample_rate();
    let channels = supported.channels();
    let buffer: Arc<Mutex<Vec<f32>>> = Arc::new(Mutex::new(Vec::new()));
    let failure: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let sink = Arc::clone(&buffer);
    let slot = Arc::clone(&failure);
    let error_fn = move |error: cpal::Error| {
        if let Ok(mut slot) = slot.lock()
            && slot.is_none()
        {
            *slot = Some(error.to_string());
        }
    };
    let stream = build_stream(&device, &supported, sink, error_fn)
        .map_err(|error| AudioError::Stream(format!("{label}: {error}")))?;
    stream
        .play()
        .map_err(|error| AudioError::Stream(format!("{label}: {error}")))?;
    let start = Instant::now();
    let deadline = start + duration;
    let mut next_partial = start + PARTIAL_EVERY;
    loop {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        if now >= next_partial {
            next_partial = now + PARTIAL_EVERY;
            let mono = snapshot(&buffer, usize::from(channels));
            let at_target = resample(&mono, rate, TARGET_RATE);
            if at_target.len() >= MIN_PARTIAL_SAMPLES && rms(&at_target) >= SILENCE_RMS {
                on_partial(&at_target);
            }
        }
        let nap = deadline
            .saturating_duration_since(now)
            .min(Duration::from_millis(50));
        std::thread::sleep(nap);
    }
    drop(stream);
    if let Some(message) = failure.lock().ok().and_then(|slot| slot.clone()) {
        return Err(AudioError::Stream(format!("{label}: {message}")));
    }
    let mono = snapshot(&buffer, usize::from(channels));
    let samples = resample(&mono, rate, TARGET_RATE);
    Ok(Recording {
        samples,
        device: label,
        rate,
        channels,
    })
}

fn snapshot(buffer: &Arc<Mutex<Vec<f32>>>, channels: usize) -> Vec<f32> {
    let raw = buffer.lock().map(|raw| raw.clone()).unwrap_or_default();
    to_mono(&raw, channels)
}

fn build_stream(
    device: &cpal::Device,
    supported: &cpal::SupportedStreamConfig,
    sink: Arc<Mutex<Vec<f32>>>,
    error_fn: impl FnMut(cpal::Error) + Send + 'static,
) -> Result<cpal::Stream, String> {
    let config = supported.config();
    match supported.sample_format() {
        SampleFormat::F32 => build_typed::<f32>(device, config, sink, error_fn),
        SampleFormat::F64 => build_typed::<f64>(device, config, sink, error_fn),
        SampleFormat::I16 => build_typed::<i16>(device, config, sink, error_fn),
        SampleFormat::U16 => build_typed::<u16>(device, config, sink, error_fn),
        SampleFormat::I32 => build_typed::<i32>(device, config, sink, error_fn),
        SampleFormat::I8 => build_typed::<i8>(device, config, sink, error_fn),
        SampleFormat::U8 => build_typed::<u8>(device, config, sink, error_fn),
        other => Err(format!("unsupported sample format {other}")),
    }
}

fn build_typed<T>(
    device: &cpal::Device,
    config: cpal::StreamConfig,
    sink: Arc<Mutex<Vec<f32>>>,
    error_fn: impl FnMut(cpal::Error) + Send + 'static,
) -> Result<cpal::Stream, String>
where
    T: SizedSample,
    f32: Sample + FromSample<T>,
{
    device
        .build_input_stream::<T, _, _>(
            config,
            move |data: &[T], _: &cpal::InputCallbackInfo| {
                if let Ok(mut sink) = sink.lock() {
                    sink.extend(data.iter().map(|sample| f32::from_sample(*sample)));
                }
            },
            error_fn,
            Some(Duration::from_secs(5)),
        )
        .map_err(|error| error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(count: usize, rate: u32, hz: f32, amplitude: f32) -> Vec<f32> {
        (0..count)
            .map(|i| amplitude * (2.0 * std::f32::consts::PI * hz * i as f32 / rate as f32).sin())
            .collect()
    }

    #[test]
    fn rms_is_zero_for_silence_and_the_amplitude_for_a_square_wave() {
        assert_eq!(rms(&[]), 0.0);
        assert_eq!(rms(&[0.0; 100]), 0.0);
        let half_scale = vec![0.5_f32; 64];
        assert!((rms(&half_scale) - 0.5).abs() < 1e-6);
        let sine = tone(16_000, 16_000, 440.0, 0.25);
        let level = rms(&sine);
        assert!((level - 0.25 / 2.0_f32.sqrt()).abs() < 0.01, "rms {level}");
        assert!(level > SILENCE_RMS);
    }

    #[test]
    fn to_mono_averages_frames_and_ignores_a_trailing_partial_frame() {
        assert_eq!(to_mono(&[1.0, 2.0], 1), vec![1.0, 2.0]);
        assert_eq!(to_mono(&[1.0, 0.0, 0.0, 1.0], 2), vec![0.5, 0.5]);
        assert_eq!(to_mono(&[1.0, 0.0, 0.0, 1.0, 9.0], 2), vec![0.5, 0.5]);
        assert_eq!(to_mono(&[0.0; 0], 2), Vec::<f32>::new());
    }

    #[test]
    fn resample_keeps_identity_and_rate_ratios() {
        let input = vec![0.1_f32, -0.2, 0.3, -0.4, 0.5];
        assert_eq!(resample(&input, 16_000, 16_000), input);
        assert!(resample(&[], 48_000, 16_000).is_empty());
        assert_eq!(resample(&input, 48_000, 16_000).len(), 1);
        let up = resample(&input, 8_000, 16_000);
        assert_eq!(up.len(), 10);
        assert_eq!(up[0], 0.1);
        assert!(
            (up[1] - (input[0] + input[1]) / 2.0).abs() < 1e-6,
            "{:?}",
            up[1]
        );
        assert_eq!(up[2], input[1]);
        assert_eq!(up[9], input[4]);

        // A 440 Hz tone at 48 kHz stays ~440 Hz at 16 kHz with its amplitude.
        let at48 = tone(48_000, 48_000, 440.0, 0.3);
        let at16 = resample(&at48, 48_000, 16_000);
        assert_eq!(at16.len(), 16_000);
        let level = rms(&at16);
        assert!((level - 0.3 / 2.0_f32.sqrt()).abs() < 0.01, "rms {level}");
        // Zero crossings: ~2 per cycle of 440 Hz in one second.
        let crossings = at16
            .windows(2)
            .filter(|pair| (pair[0] < 0.0) != (pair[1] < 0.0))
            .count();
        assert!((crossings as i32 - 880).abs() <= 4, "crossings {crossings}");
    }

    #[test]
    fn wav_bytes_writes_the_voice_swift_header_and_clamps() {
        let samples = vec![0.0_f32, 0.5, -0.5, 1.5, -1.5];
        let wav = wav_bytes(&samples, 16_000);
        assert_eq!(wav.len(), 44 + samples.len() * 2);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(
            u32::from_le_bytes(wav[4..8].try_into().expect("len")),
            36 + 10
        );
        assert_eq!(&wav[8..16], b"WAVEfmt ");
        assert_eq!(u32::from_le_bytes(wav[16..20].try_into().expect("len")), 16);
        assert_eq!(u16::from_le_bytes(wav[20..22].try_into().expect("len")), 1);
        assert_eq!(u16::from_le_bytes(wav[22..24].try_into().expect("len")), 1);
        assert_eq!(
            u32::from_le_bytes(wav[24..28].try_into().expect("len")),
            16_000
        );
        assert_eq!(
            u32::from_le_bytes(wav[28..32].try_into().expect("len")),
            32_000
        );
        assert_eq!(u16::from_le_bytes(wav[32..34].try_into().expect("len")), 2);
        assert_eq!(u16::from_le_bytes(wav[34..36].try_into().expect("len")), 16);
        assert_eq!(&wav[36..40], b"data");
        assert_eq!(u32::from_le_bytes(wav[40..44].try_into().expect("len")), 10);
        let pcm: Vec<i16> = wav[44..]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|pair| i16::from_le_bytes(*pair))
            .collect();
        assert_eq!(pcm, vec![0, 16384, -16384, 32767, -32767]);
    }

    #[test]
    fn parse_wav_round_trips_and_reads_float_and_skips_chunks() {
        let samples = vec![0.0_f32, 0.25, -0.25, 0.5];
        let wav = parse_wav(&wav_bytes(&samples, 16_000)).expect("wav");
        assert_eq!(wav.sample_rate, 16_000);
        assert_eq!(wav.channels, 1);
        assert_eq!(wav.samples.len(), samples.len());
        for (got, want) in wav.samples.iter().zip(&samples) {
            assert!((got - want).abs() < 1.0 / 16_000.0, "{got} vs {want}");
        }

        // A LIST chunk before data is skipped, and 32-bit float decodes.
        let mut file = Vec::new();
        file.extend_from_slice(b"RIFF");
        file.extend_from_slice(&0u32.to_le_bytes());
        file.extend_from_slice(b"WAVE");
        file.extend_from_slice(b"LIST");
        file.extend_from_slice(&3u32.to_le_bytes());
        file.extend_from_slice(b"abc\x00"); // size 3 + pad
        file.extend_from_slice(b"fmt ");
        file.extend_from_slice(&16u32.to_le_bytes());
        file.extend_from_slice(&3u16.to_le_bytes()); // float
        file.extend_from_slice(&2u16.to_le_bytes()); // stereo
        file.extend_from_slice(&8_000u32.to_le_bytes());
        file.extend_from_slice(&32_000u32.to_le_bytes());
        file.extend_from_slice(&8u16.to_le_bytes());
        file.extend_from_slice(&32u16.to_le_bytes());
        file.extend_from_slice(b"data");
        file.extend_from_slice(&16u32.to_le_bytes());
        for value in [0.0_f32, 0.5, -0.5, 1.0] {
            file.extend_from_slice(&value.to_le_bytes());
        }
        let parsed = parse_wav(&file).expect("float wav");
        assert_eq!(parsed.sample_rate, 8_000);
        assert_eq!(parsed.channels, 2);
        assert_eq!(parsed.samples.len(), 4);
        assert_eq!(parsed.mono(), vec![0.25, 0.25]);
    }

    #[test]
    fn parse_wav_refuses_garbage_and_unsupported_encodings() {
        assert!(parse_wav(b"not a wav").is_err());
        assert!(parse_wav(b"RIFF\x00\x00\x00\x00WAVE").is_err());
        let mut wav = wav_bytes(&[0.5; 8], 16_000);
        // 24-bit PCM (format 1, 24 bits) is refused with a clear message.
        wav[34] = 24;
        let error = parse_wav(&wav).expect_err("24-bit");
        assert!(error.contains("16-bit PCM"), "{error}");
    }
}
