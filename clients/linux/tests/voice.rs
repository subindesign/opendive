//! `voice --wav` against a stand-in STT server on loopback — no network, no
//! microphone, no model. The real capture path (cpal over ALSA) is exercised
//! by the smoke container, where an ALSA `file` plugin feeds a synthetic
//! tone (`scripts/linux_smoke.sh`, `smoke/asoundrc`).

use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use opendive_linux::audio;

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

/// A stand-in STT server: answers every POST with `{"text": ...}` and keeps
/// the raw request (head + multipart body).
struct Stub {
    url: String,
    requests: Arc<Mutex<Vec<Vec<u8>>>>,
    stop: Arc<AtomicBool>,
}

impl Stub {
    fn start(text: &'static str) -> Stub {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("addr").port();
        listener.set_nonblocking(true).expect("nonblocking");
        let requests: Arc<Mutex<Vec<Vec<u8>>>> = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let kept = Arc::clone(&requests);
        let flag = Arc::clone(&stop);
        thread::spawn(move || {
            while !flag.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
                        let mut raw = Vec::new();
                        let mut buffer = [0u8; 4096];
                        let mut expected: Option<usize> = None;
                        loop {
                            match stream.read(&mut buffer) {
                                Ok(0) | Err(_) => break,
                                Ok(count) => {
                                    raw.extend_from_slice(&buffer[..count]);
                                    if expected.is_none()
                                        && let Some(sep) = find(&raw, b"\r\n\r\n")
                                    {
                                        let head = String::from_utf8_lossy(&raw[..sep])
                                            .to_ascii_lowercase();
                                        let length = head
                                            .lines()
                                            .find_map(|line| {
                                                line.strip_prefix("content-length:").and_then(
                                                    |value| value.trim().parse::<usize>().ok(),
                                                )
                                            })
                                            .unwrap_or(0);
                                        expected = Some(sep + 4 + length);
                                    }
                                    if let Some(total) = expected
                                        && raw.len() >= total
                                    {
                                        break;
                                    }
                                }
                            }
                        }
                        kept.lock().expect("lock").push(raw);
                        let reply = format!("{{\"text\":\"{text}\"}}");
                        let head = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            reply.len()
                        );
                        let _ = stream.write_all(head.as_bytes());
                        let _ = stream.write_all(reply.as_bytes());
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(10));
                    }
                    Err(_) => break,
                }
            }
        });
        Stub {
            url: format!("http://127.0.0.1:{port}/v1/audio/transcriptions"),
            requests,
            stop,
        }
    }

    fn take(&self) -> Vec<Vec<u8>> {
        std::mem::take(&mut *self.requests.lock().expect("lock"))
    }
}

impl Drop for Stub {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

fn tone(count: usize) -> Vec<f32> {
    (0..count)
        .map(|i| 0.25 * (2.0 * std::f32::consts::PI * 440.0 * i as f32 / 16_000.0).sin())
        .collect()
}

fn fixture(name: &str, bytes: &[u8]) -> PathBuf {
    let path = std::env::temp_dir().join(format!("opendive-voice-{}-{name}", std::process::id()));
    std::fs::write(&path, bytes).expect("write fixture");
    path
}

static VOICE_DIR_SEQ: AtomicUsize = AtomicUsize::new(0);

fn scratch(tag: &str) -> PathBuf {
    let seq = VOICE_DIR_SEQ.fetch_add(1, Ordering::Relaxed);
    let dir =
        std::env::temp_dir().join(format!("opendive-voice-{tag}-{}-{seq}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    dir
}

fn voice(args: &[&str]) -> std::process::Output {
    let dir = scratch("consent");
    let output = Command::new(env!("CARGO_BIN_EXE_opendive-linux"))
        .arg("voice")
        .args(args)
        .arg("--yes")
        .env("OPENDIVE_DATA_DIR", &dir)
        .stdin(std::process::Stdio::null())
        .output()
        .expect("run opendive-linux voice");
    let _ = std::fs::remove_dir_all(&dir);
    output
}

#[test]
fn voice_refuses_without_consent_before_recording_or_transcribing() {
    let stub = Stub::start("should never be called");
    let dir = scratch("refuse");
    let wav = fixture("consent.wav", &audio::wav_bytes(&tone(9_600), 16_000));
    let output = Command::new(env!("CARGO_BIN_EXE_opendive-linux"))
        .args([
            "voice",
            "--wav",
            wav.to_str().expect("path"),
            "--stt-url",
            &stub.url,
        ])
        .env("OPENDIVE_DATA_DIR", &dir)
        .stdin(std::process::Stdio::null())
        .output()
        .expect("run opendive-linux voice");
    let _ = std::fs::remove_file(&wav);
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();
    assert_eq!(output.status.code(), Some(1), "{stderr}");
    assert!(stderr.contains("no screen sent"), "{stderr}");
    assert!(stderr.contains("--yes"), "{stderr}");
    assert!(
        !dir.join("client-consent.json").exists(),
        "a refused voice command remembers nothing"
    );
    assert!(
        stub.take().is_empty(),
        "no audio reached the STT server before consent"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn voice_wav_transcribes_through_the_stub_server() {
    let stub = Stub::start("open the pod bay doors");
    let wav = audio::wav_bytes(&tone(9_600), 16_000);
    let path = fixture("tone.wav", &wav);
    let output = voice(&[
        "--wav",
        path.to_str().expect("path"),
        "--stt-url",
        &stub.url,
        "--stt-language",
        "ko",
    ]);
    let _ = std::fs::remove_file(&path);
    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();
    assert!(
        output.status.success(),
        "exit {:?}: {stderr}",
        output.status.code()
    );
    assert!(stdout.contains("voice: open the pod bay doors"), "{stdout}");
    let requests = stub.take();
    assert_eq!(requests.len(), 1, "one transcription request");
    let request = &requests[0];
    assert!(
        find(request, b"POST /v1/audio/transcriptions HTTP/1.1").is_some(),
        "the request line"
    );
    assert!(
        find(
            request,
            b"Content-Type: multipart/form-data; boundary=----opendive"
        )
        .is_some(),
        "the multipart content type"
    );
    assert!(
        find(request, b"name=\"file\"; filename=\"audio.wav\"").is_some(),
        "the audio.wav field"
    );
    assert!(
        find(request, b"name=\"model\"\r\n\r\nwhisper-small").is_some(),
        "the model field (not port 8001 -> whisper-small)"
    );
    assert!(
        find(request, b"name=\"language\"\r\n\r\nko").is_some(),
        "the language field"
    );
    assert!(
        find(request, b"RIFF").is_some() && find(request, b"WAVEfmt ").is_some(),
        "the WAV travelled in the body"
    );
}

#[test]
fn voice_wav_silence_and_short_clips_skip_the_stt_server() {
    let stub = Stub::start("should never be called");
    let silence = fixture("silence.wav", &audio::wav_bytes(&vec![0.0; 9_600], 16_000));
    let output = voice(&[
        "--wav",
        silence.to_str().expect("path"),
        "--stt-url",
        &stub.url,
    ]);
    let _ = std::fs::remove_file(&silence);
    assert!(output.status.success(), "exit {:?}", output.status.code());
    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    assert!(
        stdout.contains("voice: silence (rms 0.0000 < 0.004)"),
        "{stdout}"
    );

    // A loud but too-short clip (< 0.25 s) is silence too.
    let short = fixture("short.wav", &audio::wav_bytes(&tone(1_000), 16_000));
    let output = voice(&[
        "--wav",
        short.to_str().expect("path"),
        "--stt-url",
        &stub.url,
    ]);
    let _ = std::fs::remove_file(&short);
    assert!(output.status.success(), "exit {:?}", output.status.code());
    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    assert!(stdout.contains("voice: silence (rms "), "{stdout}");
    assert!(stub.take().is_empty(), "no request for silent audio");
}

#[test]
fn voice_wav_resamples_other_rates_and_refuses_garbage() {
    let stub = Stub::start("forty eight thousand");
    // 48 kHz stereo float WAV -> mono 16 kHz before the POST.
    let samples = tone(24_000);
    let mut file = Vec::new();
    file.extend_from_slice(b"RIFF");
    file.extend_from_slice(&0u32.to_le_bytes());
    file.extend_from_slice(b"WAVE");
    file.extend_from_slice(b"fmt ");
    file.extend_from_slice(&16u32.to_le_bytes());
    file.extend_from_slice(&3u16.to_le_bytes()); // float
    file.extend_from_slice(&2u16.to_le_bytes()); // stereo
    file.extend_from_slice(&24_000u32.to_le_bytes());
    file.extend_from_slice(&(24_000u32 * 8).to_le_bytes());
    file.extend_from_slice(&8u16.to_le_bytes());
    file.extend_from_slice(&32u16.to_le_bytes());
    file.extend_from_slice(b"data");
    file.extend_from_slice(&(samples.len() as u32 * 8).to_le_bytes());
    for sample in &samples {
        file.extend_from_slice(&sample.to_le_bytes());
        file.extend_from_slice(&sample.to_le_bytes());
    }
    let path = fixture("stereo48.wav", &file);
    let output = voice(&[
        "--wav",
        path.to_str().expect("path"),
        "--stt-url",
        &stub.url,
    ]);
    let _ = std::fs::remove_file(&path);
    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    assert!(output.status.success(), "exit {:?}", output.status.code());
    assert!(stdout.contains("voice: forty eight thousand"), "{stdout}");
    let requests = stub.take();
    assert_eq!(requests.len(), 1);
    let request = &requests[0];
    // The WAV header in the body says 16000 Hz mono 16-bit.
    let riff = find(request, b"RIFF").expect("RIFF in body");
    let wav = &request[riff..];
    assert_eq!(
        u32::from_le_bytes(wav[24..28].try_into().expect("len")),
        16_000
    );
    assert_eq!(u16::from_le_bytes(wav[22..24].try_into().expect("len")), 1);
    assert_eq!(u16::from_le_bytes(wav[34..36].try_into().expect("len")), 16);

    let garbage = fixture("garbage.wav", b"not a wav");
    let output = voice(&[
        "--wav",
        garbage.to_str().expect("path"),
        "--stt-url",
        &stub.url,
    ]);
    let _ = std::fs::remove_file(&garbage);
    assert_eq!(output.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();
    assert!(stderr.contains("not a RIFF/WAVE file"), "{stderr}");
}

#[test]
fn voice_wav_reports_an_unreachable_stt_server() {
    let dead = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = dead.local_addr().expect("addr").port();
    drop(dead);
    let path = fixture("tone-dead.wav", &audio::wav_bytes(&tone(9_600), 16_000));
    let output = voice(&[
        "--wav",
        path.to_str().expect("path"),
        "--stt-url",
        &format!("http://127.0.0.1:{port}/v1/audio/transcriptions"),
    ]);
    let _ = std::fs::remove_file(&path);
    assert_eq!(output.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();
    assert!(stderr.contains("stt connect"), "{stderr}");
}
