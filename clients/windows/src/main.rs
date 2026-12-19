//! `opendive-windows` — the Windows client for the OpenDive brain (protocol v1).

use std::io::Write;
use std::process::ExitCode;
use std::time::Duration;

use opendive_client_core::consent::Gate;
use opendive_client_core::disclosure;
use opendive_windows::args::{self, Cli, RunArgs};
use opendive_windows::capture::{self, Capture};
use opendive_windows::client::{self, RunConfig};
use opendive_windows::exec::{Executor, Refusing, WinExecutor};
use opendive_windows::frame::{Frames, Shot};
use opendive_windows::overlay::{NoOverlay, Overlay, Status, WinOverlay};
#[cfg(target_os = "windows")]
use opendive_windows::plan::Button;
use opendive_windows::tray::{self, Tray, TrayEvent, TrayHost, TrayOverlay};
use opendive_windows::uia;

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
            eprintln!("opendive-windows: {message}");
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
            "opendive-windows: {} needs --consent (the brain refuses live without it)",
            args.mode
        );
    }
    // Per-service consent before anything is captured: who receives the
    // screen and task text, asked once per recipient set.
    let recipients = disclosure::recipients(args.provider.as_deref(), None, &args.url);
    let what = if args.frames {
        "your full screen"
    } else {
        "only the text you type (no screen frames)"
    };
    let mut gate = Gate::terminal(args.yes).sharing(disclosure::sharing_line(what, &args.url));
    let accepted = match gate.check(&recipients, &mut |line| println!("{line}")) {
        Ok(accepted) => accepted,
        Err(refusal) => {
            eprintln!("opendive-windows: {refusal}");
            return 1;
        }
    };
    let mut source = if args.frames {
        capture::open(args.capture, args.fps, args.max_edge)
    } else {
        None
    };
    let mut overlay: Box<dyn Overlay> = if args.overlay {
        match WinOverlay::connect() {
            Ok(win_overlay) => Box::new(win_overlay),
            Err(error) => {
                eprintln!("opendive-windows: overlay unavailable ({error}); continuing without it");
                Box::new(NoOverlay)
            }
        }
    } else {
        Box::new(NoOverlay)
    };
    let config = RunConfig {
        url: args.url,
        token: args.token,
        ca_cert: args.ca_cert,
        resume: args.resume,
        mode: args.mode,
        provider: args.provider,
        consent: args.consent,
        consent_recipients: Some(accepted),
        task: args.task,
        auto_confirm: args.auto_confirm,
        timeout: Duration::from_secs(args.timeout_s),
        send_frames: source.is_some(),
    };
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    let mut executor: Box<dyn Executor> = if live && args.consent {
        match WinExecutor::connect() {
            Ok(mut win_executor) => {
                if let Err(error) = win_executor.grab_kill_switch() {
                    eprintln!("opendive-windows: the Esc×2 kill switch is not listening ({error})");
                }
                Box::new(win_executor)
            }
            Err(error) => {
                eprintln!("opendive-windows: live input is unavailable ({error})");
                Box::new(Refusing::new(&format!(
                    "the client has no input backend: {error}"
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
            Err(error) => {
                eprintln!("opendive-windows: tray unavailable ({error}); continuing without it")
            }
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
            eprintln!("opendive-windows: {error}");
            1
        }
    }
}

fn elements(limit: usize) -> u8 {
    match uia::table(limit) {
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
            eprintln!("opendive-windows: {message}");
            1
        }
    }
}

#[cfg(target_os = "windows")]
fn click(x: i16, y: i16, button: &str) -> u8 {
    let Some(button) = Button::from_name(button) else {
        eprintln!("opendive-windows: unknown button {button:?} (left, right, middle)");
        return 2;
    };
    match opendive_windows::input::click(x, y, button) {
        Ok(()) => {
            println!("clicked {x} {y} {}", button.name());
            0
        }
        Err(error) => {
            eprintln!("opendive-windows: {error}");
            1
        }
    }
}

#[cfg(not(target_os = "windows"))]
fn click(_x: i16, _y: i16, _button: &str) -> u8 {
    eprintln!("opendive-windows: SendInput needs Windows");
    1
}

#[cfg(target_os = "windows")]
fn type_text(text: &str) -> u8 {
    match opendive_windows::input::type_text(text) {
        Ok(()) => {
            println!("typed {} chars", text.chars().count());
            0
        }
        Err(error) => {
            eprintln!("opendive-windows: {error}");
            1
        }
    }
}

#[cfg(not(target_os = "windows"))]
fn type_text(_text: &str) -> u8 {
    eprintln!("opendive-windows: SendInput needs Windows");
    1
}

fn exec_lines(lines: &[String]) -> u8 {
    let mut executor = match WinExecutor::connect() {
        Ok(executor) => executor,
        Err(error) => {
            eprintln!("opendive-windows: {error}");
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
            eprintln!("opendive-windows: {note}");
            1
        }
    }
}

/// `overlay` — show the companion strip for a few seconds (a drawing check).
fn overlay_demo(status: Status, caption: &str, detail: &str, seconds: f64) -> u8 {
    let mut overlay = match WinOverlay::connect() {
        Ok(overlay) => overlay,
        Err(error) => {
            eprintln!("opendive-windows: {error}");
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

/// `tray` — serve the tray icon for a few seconds and print the clicks it saw.
fn tray_demo(title: &str, status: Status, caption: &str, detail: &str, seconds: f64) -> u8 {
    let tray = match Tray::connect(title) {
        Ok(tray) => tray,
        Err(error) => {
            eprintln!("opendive-windows: tray: {error}");
            return 1;
        }
    };
    println!("tray: icon {}", tray.icon_id());
    tray.set_state(status, caption, detail);
    let until = std::time::Instant::now() + std::time::Duration::from_secs_f64(seconds);
    while std::time::Instant::now() < until {
        for event in tray.poll() {
            match event {
                TrayEvent::Activate => println!("tray: activated"),
                TrayEvent::SecondaryActivate => println!("tray: secondary"),
                TrayEvent::Scroll(delta) => println!("tray: scroll {delta}"),
                TrayEvent::ContextMenu => println!("tray: context menu"),
                TrayEvent::MenuItem(opendive_windows::tray::MenuAction::Show) => {
                    println!("tray: menu show")
                }
                TrayEvent::MenuItem(opendive_windows::tray::MenuAction::Quit) => {
                    println!("tray: menu quit");
                    return 0;
                }
            }
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    0
}

/// `pixel X Y` — print the `#rrggbb` colour at a screen point.
#[cfg(target_os = "windows")]
fn pixel(x: u16, y: u16) -> u8 {
    let frame = match opendive_windows::gdi::capture() {
        Ok(frame) => frame,
        Err(error) => {
            eprintln!("opendive-windows: {error}");
            return 1;
        }
    };
    if u32::from(x) >= frame.width || u32::from(y) >= frame.height {
        eprintln!(
            "opendive-windows: pixel {x},{y} is off screen ({}x{})",
            frame.width, frame.height
        );
        return 2;
    }
    let offset = (usize::from(y) * frame.width as usize + usize::from(x)) * 3;
    println!(
        "#{:02x}{:02x}{:02x}",
        frame.rgb[offset],
        frame.rgb[offset + 1],
        frame.rgb[offset + 2]
    );
    0
}

#[cfg(not(target_os = "windows"))]
fn pixel(_x: u16, _y: u16) -> u8 {
    eprintln!("opendive-windows: screen capture needs Windows");
    1
}

fn doctor() -> u8 {
    let mut ok = true;
    println!("platform: {}", std::env::consts::OS);
    println!(
        "capture: {} (plan: {})",
        if cfg!(target_os = "windows") {
            "available"
        } else {
            "needs Windows"
        },
        capture::plan(Capture::Auto)
            .iter()
            .map(|backend| backend.name())
            .collect::<Vec<_>>()
            .join(" → ")
    );
    if !cfg!(target_os = "windows") {
        ok = false;
        println!("input: needs Windows (SendInput)");
        println!("hook: needs Windows (WH_KEYBOARD_LL)");
        println!("uia: needs Windows");
        println!("overlay: needs Windows");
        println!("tray: needs Windows");
        println!("stt: none (the Windows client has no voice capture yet)");
        return if ok { 0 } else { 1 };
    }
    println!("input: ok (SendInput)");
    println!("hook: ok (WH_KEYBOARD_LL, Esc×2)");
    match uia::table(uia::MAX_ELEMENTS) {
        Ok(elements) => println!(
            "uia: ok ({} interactive elements on the front window)",
            elements.len()
        ),
        Err(message) => {
            println!("uia: {message}");
            ok = false;
        }
    }
    match WinOverlay::connect() {
        Ok(_) => println!("overlay: ok"),
        Err(error) => {
            println!("overlay: {error}");
            ok = false;
        }
    }
    match tray::probe() {
        Ok(note) => println!("tray: ok ({note})"),
        Err(error) => {
            println!("tray: {error}");
            ok = false;
        }
    }
    if ok { 0 } else { 1 }
}
