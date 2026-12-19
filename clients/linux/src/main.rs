//! `opendive-linux` — the Linux client for the OpenDive brain (protocol v1).

use std::io::Write;
use std::process::ExitCode;
use std::time::Duration;

use opendive_client_core::consent::Gate;
use opendive_client_core::disclosure;
use opendive_linux::args::{self, Cli, RunArgs};
use opendive_linux::atspi;
use opendive_linux::audio;
use opendive_linux::capture::{self, Capture, Session};
use opendive_linux::client::{self, RunConfig};
use opendive_linux::exec::{Executor, Refusing, X11Executor};
use opendive_linux::frame::{Frames, Shot};
use opendive_linux::overlay::{NoOverlay, Overlay, Status, X11Overlay};
use opendive_linux::plan::Button;
use opendive_linux::portal;
use opendive_linux::stt;
use opendive_linux::tray::{MenuAction, Tray, TrayEvent, TrayOverlay};
use opendive_linux::x11::X11;

/// A frame source that never has a frame (when capture is off or unavailable).
struct NoFrames;

impl Frames for NoFrames {
    fn poll(&mut self) -> Option<Shot> {
        None
    }
}

fn main() -> ExitCode {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    let cli = match args::parse(&argv) {
        Ok(cli) => cli,
        Err(message) => {
            eprintln!("opendive-linux: {message}");
            return ExitCode::from(2);
        }
    };
    let code = match cli {
        Cli::Help => {
            print!("{}", args::usage());
            0
        }
        Cli::Run(run_args) => run(run_args),
        Cli::Elements { limit } => elements(limit),
        Cli::Click { x, y, button } => click(x, y, &button),
        Cli::Type { text } => type_text(&text),
        Cli::Exec { lines } => exec_lines(&lines),
        Cli::Overlay {
            status,
            caption,
            detail,
            seconds,
        } => overlay_demo(status, &caption, &detail, seconds),
        Cli::Tray {
            title,
            status,
            caption,
            detail,
            seconds,
        } => tray_demo(&title, status, &caption, &detail, seconds),
        Cli::Voice {
            seconds,
            device,
            language,
            url,
            wav,
            devices,
            yes,
        } => voice_command(
            seconds,
            device.as_deref(),
            language.as_deref(),
            url.as_deref(),
            wav.as_deref(),
            devices,
            yes,
        ),
        Cli::Pixel { x, y } => pixel(x, y),
        Cli::Doctor => doctor(),
    };
    ExitCode::from(code)
}

fn run(args: RunArgs) -> u8 {
    let live = matches!(
        args.mode,
        opendive_protocol::Mode::Background | opendive_protocol::Mode::Drive
    );
    if live && !args.consent {
        eprintln!(
            "opendive-linux: {} needs --consent (the brain refuses live without it)",
            args.mode
        );
    }
    // Per-service consent before anything is captured: who receives the
    // screen, voice and task text, asked once per recipient set.
    let stt_url = if args.voice {
        args.stt_url
            .clone()
            .or_else(|| stt::env_value("OPENDIVE_STT_URL"))
    } else {
        None
    };
    let recipients =
        disclosure::recipients(args.provider.as_deref(), stt_url.as_deref(), &args.url);
    let what = if args.frames {
        "your full screen"
    } else {
        "only the text you type (no screen frames)"
    };
    let mut gate = Gate::terminal(args.yes).sharing(disclosure::sharing_line(what, &args.url));
    let accepted = match gate.check(&recipients, &mut |line| println!("{line}")) {
        Ok(accepted) => accepted,
        Err(refusal) => {
            eprintln!("opendive-linux: {refusal}");
            return 1;
        }
    };
    let mut source = if args.frames {
        capture::open(args.capture, args.fps, args.max_edge)
    } else {
        None
    };
    let mut overlay: Box<dyn Overlay> = if args.overlay {
        match X11Overlay::connect() {
            Ok(x11_overlay) => Box::new(x11_overlay),
            Err(error) => {
                eprintln!(
                    "opendive-linux: overlay needs an X display ({error}); continuing without it"
                );
                Box::new(NoOverlay)
            }
        }
    } else {
        Box::new(NoOverlay)
    };
    let mut task = args.task.clone();
    if args.voice {
        let recording = {
            overlay.state(Status::Listening, "Listening…", "");
            let mut on_partial = |partial: &[f32]| {
                let text = transcribe_samples(
                    partial,
                    args.stt_url.as_deref(),
                    args.stt_language.as_deref(),
                )
                .unwrap_or_default();
                overlay.state(
                    Status::Listening,
                    if text.is_empty() {
                        "Listening…"
                    } else {
                        &text
                    },
                    "",
                );
            };
            audio::record(
                args.voice_device.as_deref(),
                Duration::from_secs_f64(args.voice_seconds),
                &mut on_partial,
            )
        };
        let recording = match recording {
            Ok(recording) => recording,
            Err(error) => {
                eprintln!("opendive-linux: {error}");
                return 1;
            }
        };
        let level = audio::rms(&recording.samples);
        if recording.samples.len() < audio::MIN_FINAL_SAMPLES || level < audio::SILENCE_RMS {
            eprintln!(
                "opendive-linux: no speech recognised (rms {level:.4} < {:.3})",
                audio::SILENCE_RMS
            );
            return 1;
        }
        match transcribe_samples(
            &recording.samples,
            args.stt_url.as_deref(),
            args.stt_language.as_deref(),
        ) {
            Ok(text) => {
                println!("voice: {text}");
                overlay.state(Status::Working, &text, "sending…");
                task = text;
            }
            Err(error) => {
                eprintln!("opendive-linux: voice: {error}");
                return 1;
            }
        }
    }
    let config = RunConfig {
        url: args.url,
        token: args.token,
        ca_cert: args.ca_cert,
        resume: args.resume,
        mode: args.mode,
        provider: args.provider,
        consent: args.consent,
        consent_recipients: Some(accepted),
        task,
        auto_confirm: args.auto_confirm,
        timeout: Duration::from_secs(args.timeout_s),
        send_frames: source.is_some(),
    };
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    let mut executor: Box<dyn Executor> = if live && args.consent {
        match X11Executor::connect() {
            Ok(mut x11_executor) => {
                if let Err(error) = x11_executor.grab_kill_switch() {
                    eprintln!("opendive-linux: the Esc×2 kill switch is not listening ({error})");
                }
                Box::new(x11_executor)
            }
            Err(error) => {
                eprintln!("opendive-linux: live input needs an X display ({error})");
                Box::new(Refusing::new(&format!(
                    "the client has no X display: {error}"
                )))
            }
        }
    } else {
        Box::new(Refusing::new(
            "not a live session: this client only posts input in background/drive with --consent",
        ))
    };
    let frames: &mut dyn Frames = match source.as_mut() {
        Some(frames) => frames.as_mut(),
        None => &mut NoFrames,
    };
    if args.tray {
        match Tray::connect("OpenDive") {
            Ok(tray) => overlay = Box::new(TrayOverlay::new(overlay, tray)),
            Err(error) => eprintln!(
                "opendive-linux: tray needs a session bus ({error}); continuing without it"
            ),
        }
    }
    let result = client::run(
        &config,
        frames,
        executor.as_mut(),
        overlay.as_mut(),
        &mut out,
    );
    match result {
        Ok(_) => 0,
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            1
        }
    }
}

fn elements(limit: usize) -> u8 {
    match atspi::table(limit) {
        Ok(elements) => {
            let stdout = std::io::stdout();
            let mut out = stdout.lock();
            for element in &elements {
                let _ = writeln!(out, "{}", element.line());
            }
            if elements.is_empty() {
                println!("no interactive elements");
            }
            0
        }
        Err(message) => {
            eprintln!("opendive-linux: {message}");
            1
        }
    }
}

fn click(x: i16, y: i16, button: &str) -> u8 {
    let Some(button) = Button::from_name(button) else {
        eprintln!("opendive-linux: unknown button {button:?} (left, right, middle)");
        return 2;
    };
    let x11 = match X11::connect() {
        Ok(x11) => x11,
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            return 1;
        }
    };
    let result = x11
        .move_pointer(x, y)
        .and_then(|()| x11.button(button, true))
        .and_then(|()| x11.button(button, false));
    match result {
        Ok(()) => {
            println!("clicked {x} {y} {}", button.name());
            0
        }
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            1
        }
    }
}

fn type_text(text: &str) -> u8 {
    let x11 = match X11::connect() {
        Ok(x11) => x11,
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            return 1;
        }
    };
    let keymap = match x11.keymap() {
        Ok(keymap) => keymap,
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            return 1;
        }
    };
    match x11.type_text(text, &keymap) {
        Ok(()) => {
            println!("typed {} chars", text.chars().count());
            0
        }
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            1
        }
    }
}

fn exec_lines(lines: &[String]) -> u8 {
    let mut executor = match X11Executor::connect() {
        Ok(executor) => executor,
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            return 1;
        }
    };
    let deadline = std::time::Instant::now() + Duration::from_secs(60);
    match executor.execute(lines, deadline, &mut || false) {
        Ok(steps) => {
            println!("posted {steps} input steps");
            0
        }
        Err(note) => {
            eprintln!("opendive-linux: {note}");
            1
        }
    }
}

/// `overlay` — show the companion strip for a few seconds (a drawing check).
fn overlay_demo(status: Status, caption: &str, detail: &str, seconds: f64) -> u8 {
    let mut overlay = match X11Overlay::connect() {
        Ok(overlay) => overlay,
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            return 1;
        }
    };
    overlay.state(status, caption, detail);
    let until = std::time::Instant::now() + std::time::Duration::from_secs_f64(seconds);
    while std::time::Instant::now() < until {
        overlay.tick();
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    0
}

/// `tray` — serve the tray icon for a few seconds and print the clicks it saw
/// (a presence check; the smoke's StatusNotifierWatcher clicks it).
fn tray_demo(title: &str, status: Status, caption: &str, detail: &str, seconds: f64) -> u8 {
    let tray = match Tray::connect(title) {
        Ok(tray) => tray,
        Err(error) => {
            eprintln!("opendive-linux: tray: {error}");
            return 1;
        }
    };
    println!(
        "tray: {} · {}",
        tray.bus_name(),
        if tray.registered() {
            "registered"
        } else {
            "no StatusNotifierWatcher"
        }
    );
    tray.set_state(status, caption, detail);
    let until = std::time::Instant::now() + std::time::Duration::from_secs_f64(seconds);
    while std::time::Instant::now() < until {
        for event in tray.poll() {
            match event {
                TrayEvent::Activate => println!("tray: activated"),
                TrayEvent::SecondaryActivate => println!("tray: secondary"),
                TrayEvent::Scroll(delta) => println!("tray: scroll {delta}"),
                TrayEvent::ContextMenu => println!("tray: context menu"),
                TrayEvent::MenuItem(MenuAction::Show) => println!("tray: menu show"),
                TrayEvent::MenuItem(MenuAction::Quit) => {
                    println!("tray: menu quit");
                    return 0;
                }
            }
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    0
}

/// `voice` — record (or read `--wav`) and print the transcript; `--devices`
/// lists the input devices.
fn voice_command(
    seconds: f64,
    device: Option<&str>,
    language: Option<&str>,
    url: Option<&str>,
    wav_path: Option<&str>,
    devices: bool,
    yes: bool,
) -> u8 {
    if devices {
        return match audio::input_devices() {
            Ok(devices) if devices.is_empty() => {
                println!("no input devices");
                1
            }
            Ok(devices) => {
                for device in &devices {
                    println!("device: {device}");
                }
                0
            }
            Err(error) => {
                eprintln!("opendive-linux: voice: {error}");
                1
            }
        };
    }
    // The same consent gate as `run`, before the microphone or a WAV file is
    // read and before anything goes to the speech-to-text server.
    let stt_spec = url
        .map(str::to_string)
        .or_else(|| stt::env_value("OPENDIVE_STT_URL"));
    let mut recipients = Vec::new();
    if let Some(name) = stt_spec.as_deref().and_then(disclosure::stt_recipient) {
        recipients.push(name);
    }
    let mut gate = Gate::terminal(yes);
    if let Err(refusal) = gate.check(&recipients, &mut |line| println!("{line}")) {
        eprintln!("opendive-linux: {refusal}");
        return 1;
    }
    let samples = match wav_path {
        Some(path) => match std::fs::read(path) {
            Ok(bytes) => match audio::parse_wav(&bytes) {
                Ok(wav) => audio::resample(&wav.mono(), wav.sample_rate, audio::TARGET_RATE),
                Err(error) => {
                    eprintln!("opendive-linux: voice: {path}: {error}");
                    return 1;
                }
            },
            Err(error) => {
                eprintln!("opendive-linux: voice: {path}: {error}");
                return 1;
            }
        },
        None => {
            let mut on_partial = |partial: &[f32]| {
                if let Ok(text) = transcribe_samples(partial, url, language)
                    && !text.is_empty()
                {
                    println!("partial: {text}");
                }
            };
            match audio::record(device, Duration::from_secs_f64(seconds), &mut on_partial) {
                Ok(recording) => recording.samples,
                Err(error) => {
                    eprintln!("opendive-linux: voice: {error}");
                    return 1;
                }
            }
        }
    };
    let level = audio::rms(&samples);
    if samples.len() < audio::MIN_FINAL_SAMPLES || level < audio::SILENCE_RMS {
        println!(
            "voice: silence (rms {level:.4} < {:.3})",
            audio::SILENCE_RMS
        );
        return 0;
    }
    match transcribe_samples(&samples, url, language) {
        Ok(text) => {
            println!("voice: {text}");
            0
        }
        Err(error) => {
            eprintln!("opendive-linux: voice: {error}");
            1
        }
    }
}

/// 16 kHz samples → 16-bit WAV → the first endpoint that answers.
fn transcribe_samples(
    samples: &[f32],
    url: Option<&str>,
    language: Option<&str>,
) -> Result<String, String> {
    let wav = audio::wav_bytes(samples, audio::TARGET_RATE);
    let endpoints = stt::endpoints(url);
    let language = stt::language(language);
    stt::transcribe(&wav, &endpoints, language.as_deref(), stt::REQUEST_TIMEOUT)
        .map(|transcript| transcript.text)
        .map_err(|error| error.to_string())
}

/// `pixel X Y` — print the `#rrggbb` colour at a screen point.
fn pixel(x: u16, y: u16) -> u8 {
    let x11 = match X11::connect() {
        Ok(x11) => x11,
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            return 1;
        }
    };
    let frame = match x11.capture() {
        Ok(frame) => frame,
        Err(error) => {
            eprintln!("opendive-linux: {error}");
            return 1;
        }
    };
    if x >= x11.width || y >= x11.height {
        eprintln!(
            "opendive-linux: pixel {x},{y} is off screen ({}x{})",
            x11.width, x11.height
        );
        return 2;
    }
    let offset = (usize::from(y) * usize::from(x11.width) + usize::from(x)) * 3;
    println!(
        "#{:02x}{:02x}{:02x}",
        frame.rgb[offset],
        frame.rgb[offset + 1],
        frame.rgb[offset + 2]
    );
    0
}

fn doctor() -> u8 {
    let mut ok = true;
    let env = |key: &str| std::env::var(key).ok();
    let session = capture::session(&env);
    println!(
        "session: {} (capture auto: {})",
        session.name(),
        capture::plan(Capture::Auto, session)
            .iter()
            .map(|backend| backend.name())
            .collect::<Vec<_>>()
            .join(" → ")
    );
    match X11::connect() {
        Ok(x11) => {
            println!("x11: ok ({}x{})", x11.width, x11.height);
            if x11.has_xtest() {
                println!("xtest: ok");
            } else {
                println!("xtest: missing");
                ok = false;
            }
        }
        Err(error) => {
            println!("x11: {error}");
            // On a Wayland session X11 is only the fallback, not required.
            if session != Session::Wayland {
                ok = false;
            }
        }
    }
    match portal::probe() {
        Ok(note) => println!("wayland: ok ({note})"),
        Err(error) => println!("wayland: {error}"),
    }
    match atspi::applications() {
        Ok(count) => println!("at-spi: ok ({count} applications)"),
        Err(message) => {
            println!("at-spi: {message}");
            ok = false;
        }
    }
    match X11Overlay::connect() {
        Ok(overlay) => println!("overlay: ok (font {})", overlay.font().unwrap_or("none")),
        Err(error) => {
            println!("overlay: {error}");
            ok = false;
        }
    }
    match opendive_linux::tray::probe() {
        Ok(note) => println!("tray: ok ({note})"),
        Err(error) => {
            println!("tray: {error}");
            ok = false;
        }
    }
    match audio::input_devices() {
        Ok(devices) if devices.is_empty() => {
            println!("audio: no input device");
            ok = false;
        }
        Ok(devices) => {
            let default = devices
                .iter()
                .find(|device| device.default)
                .unwrap_or(&devices[0]);
            println!(
                "audio: ok ({} input device(s); default {})",
                devices.len(),
                default.id
            );
        }
        Err(error) => {
            println!("audio: {error}");
            ok = false;
        }
    }
    let endpoints = stt::endpoints(None);
    println!(
        "stt: ok ({} endpoint(s): {})",
        endpoints.len(),
        endpoints.join(" ")
    );
    if ok { 0 } else { 1 }
}
