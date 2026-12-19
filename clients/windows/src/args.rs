//! Command-line parsing for `opendive-windows`.

use opendive_protocol::Mode;

use crate::capture::Capture;
use crate::overlay::Status;

/// The default brain URL (`opendive serve`).
pub const DEFAULT_URL: &str = "ws://127.0.0.1:8765";

/// The default capture rate in frames per second.
pub const DEFAULT_FPS: f32 = 2.0;

/// The default longest frame edge in pixels.
pub const DEFAULT_MAX_EDGE: u32 = 1280;

/// The default run timeout in seconds.
pub const DEFAULT_TIMEOUT_S: u64 = 60;

/// Options for `run`.
#[derive(Debug, Clone, PartialEq)]
pub struct RunArgs {
    /// `ws://host:port`, `wss://host:port` or a full session URL.
    pub url: String,
    /// `?token=` for a server started with `--token`.
    pub token: Option<String>,
    /// PEM certificate to trust for `wss://` (`--ca-cert FILE`).
    pub ca_cert: Option<String>,
    /// A parked session id to resume (`--resume ID`).
    pub resume: Option<String>,
    /// The session mode.
    pub mode: Mode,
    /// `vendor:model` for this session.
    pub provider: Option<String>,
    /// Consent to live input (required for `background` and `drive`).
    pub consent: bool,
    /// The task text.
    pub task: String,
    /// Accept the consent disclosure without asking (`--yes`).
    pub yes: bool,
    /// Answer the brain's confirmations with yes (`--auto-confirm`).
    pub auto_confirm: bool,
    /// Capture rate in frames per second.
    pub fps: f32,
    /// Longest frame edge in pixels.
    pub max_edge: u32,
    /// Stream frames (the default); `--no-frames` turns it off.
    pub frames: bool,
    /// Which capture backend (`--capture auto|wgc|gdi`, default auto).
    pub capture: Capture,
    /// Draw the overlay (`--overlay`): companion, rings, confirm strip.
    pub overlay: bool,
    /// Serve the tray icon (`--tray`): taskbar icon + menu.
    pub tray: bool,
    /// Overall timeout in seconds.
    pub timeout_s: u64,
}

impl Default for RunArgs {
    fn default() -> Self {
        Self {
            url: DEFAULT_URL.to_string(),
            token: None,
            ca_cert: None,
            resume: None,
            mode: Mode::DryRun,
            provider: None,
            consent: false,
            task: String::new(),
            yes: false,
            auto_confirm: false,
            fps: DEFAULT_FPS,
            max_edge: DEFAULT_MAX_EDGE,
            frames: true,
            capture: Capture::Auto,
            overlay: false,
            tray: false,
            timeout_s: DEFAULT_TIMEOUT_S,
        }
    }
}

/// What the command line asked for.
#[derive(Debug, Clone, PartialEq)]
pub enum Cli {
    /// `run --task "…"` — one session with the brain.
    Run(RunArgs),
    /// `elements` — print the UI Automation element table.
    Elements {
        /// At most this many elements.
        limit: usize,
    },
    /// `click X Y` — post one SendInput click.
    Click {
        /// Screen x.
        x: i16,
        /// Screen y.
        y: i16,
        /// `left`, `right` or `middle`.
        button: String,
    },
    /// `type "…"` — type text with SendInput.
    Type {
        /// The text.
        text: String,
    },
    /// `exec LINE…` — post event-plan lines with SendInput (the client executor).
    Exec {
        /// The canonical event-plan lines (`mouse.move 10 20`, `type "hi"`, …).
        lines: Vec<String>,
    },
    /// `overlay` — show the companion strip for a few seconds (a drawing check).
    Overlay {
        /// `idle`, `listening`, `working` or `done`.
        status: Status,
        /// The caption text.
        caption: String,
        /// The detail text.
        detail: String,
        /// How long to keep it on screen.
        seconds: f64,
    },
    /// `tray` — serve the tray icon for a few seconds.
    Tray {
        /// The item title (`OpenDive`).
        title: String,
        /// `idle`, `listening`, `working` or `done`: the icon colour.
        status: Status,
        /// The tooltip caption.
        caption: String,
        /// The tooltip detail.
        detail: String,
        /// How long to keep the icon.
        seconds: f64,
    },
    /// `pixel X Y` — print the `#rrggbb` colour at a screen point.
    Pixel {
        /// Screen x.
        x: u16,
        /// Screen y.
        y: u16,
    },
    /// `doctor` — check capture, UIA, the overlay, the tray and input.
    Doctor,
    /// `help` — usage text.
    Help,
}

const USAGE: &str = "\
opendive-windows — the Windows client for the OpenDive brain (protocol v1)

USAGE:
  opendive-windows run --task \"…\" [options]
  opendive-windows elements [--limit N]
  opendive-windows click X Y [--button left|right|middle]
  opendive-windows type \"…\"
  opendive-windows exec LINE [LINE…]
  opendive-windows overlay [--status idle|listening|working|done] [--caption TEXT]
                           [--detail TEXT] [--seconds N]
  opendive-windows tray [--title TEXT] [--status idle|listening|working|done]
                        [--caption TEXT] [--detail TEXT] [--seconds N]
  opendive-windows pixel X Y
  opendive-windows doctor

RUN OPTIONS:
  --url ws://127.0.0.1:8765   brain server URL, ws:// or wss:// (session path added when missing)
  --token T                   ?token= for a server started with --token
  --ca-cert FILE              PEM certificate to trust for wss:// (a private CA)
  --resume ID                 resume a parked session (session.created.session)
  --mode dry-run|guide|background|drive   (default dry-run)
  --provider SPEC             vendor:model for this session (named by the consent screen)
  --consent                   consent to live input (background/drive)
  --yes                       accept the consent disclosure without asking (default: ask
                              once per recipient set)
  --auto-confirm              answer the brain's confirmation requests with yes instead of
                              asking on the overlay strip (default: ask, or no without one)
  --fps N                     capture rate (default 2)
  --max-edge N                longest frame edge in px (default 1280)
  --no-frames                 do not stream screen frames
  --capture auto|wgc|gdi      frame source (default auto: WGC, GDI fallback)
  --overlay                   draw the overlay (companion, rings, confirm strip)
  --tray                      serve the tray icon (taskbar icon + menu)
  --timeout S                 give up after S seconds (default 60)

Before the first frame the client names who receives the screen and task text and asks
for a yes on the terminal (or takes --yes); the accepted recipients are kept in
~/.opendive/client-consent.json (OPENDIVE_DATA_DIR when set). Without a terminal and
without --yes no frame is sent and the run exits non-zero.
";

/// The usage text.
pub fn usage() -> &'static str {
    USAGE
}

fn value<'a>(argv: &'a [String], index: &mut usize, flag: &str) -> Result<&'a str, String> {
    *index += 1;
    argv.get(*index)
        .map(String::as_str)
        .ok_or_else(|| format!("{flag} needs a value"))
}

fn parse_mode(text: &str) -> Result<Mode, String> {
    match text {
        "dry-run" => Ok(Mode::DryRun),
        "guide" => Ok(Mode::Guide),
        "background" => Ok(Mode::Background),
        "drive" => Ok(Mode::Drive),
        other => Err(format!("unknown mode {other:?}")),
    }
}

fn parse_run(argv: &[String]) -> Result<RunArgs, String> {
    let mut args = RunArgs::default();
    let mut index = 0;
    while index < argv.len() {
        let flag = argv[index].as_str();
        match flag {
            "--url" => args.url = value(argv, &mut index, flag)?.to_string(),
            "--token" => args.token = Some(value(argv, &mut index, flag)?.to_string()),
            "--ca-cert" => args.ca_cert = Some(value(argv, &mut index, flag)?.to_string()),
            "--resume" => args.resume = Some(value(argv, &mut index, flag)?.to_string()),
            "--mode" => args.mode = parse_mode(value(argv, &mut index, flag)?)?,
            "--provider" => args.provider = Some(value(argv, &mut index, flag)?.to_string()),
            "--consent" => args.consent = true,
            "--yes" => args.yes = true,
            "--auto-confirm" => args.auto_confirm = true,
            "--fps" => {
                let text = value(argv, &mut index, flag)?;
                args.fps = text
                    .parse::<f32>()
                    .ok()
                    .filter(|fps| *fps > 0.0)
                    .ok_or_else(|| format!("--fps needs a positive number, got {text:?}"))?;
            }
            "--max-edge" => {
                let text = value(argv, &mut index, flag)?;
                args.max_edge = text
                    .parse::<u32>()
                    .map_err(|_| format!("--max-edge needs a number, got {text:?}"))?;
            }
            "--no-frames" => args.frames = false,
            "--capture" => {
                args.capture = Capture::parse(value(argv, &mut index, flag)?)?;
            }
            "--overlay" => args.overlay = true,
            "--tray" => args.tray = true,
            "--timeout" => {
                let text = value(argv, &mut index, flag)?;
                args.timeout_s = text
                    .parse::<u64>()
                    .map_err(|_| format!("--timeout needs seconds, got {text:?}"))?;
            }
            "--task" => args.task = value(argv, &mut index, flag)?.to_string(),
            other if other.starts_with("--") => return Err(format!("unknown option {other:?}")),
            positional => {
                if !args.task.is_empty() {
                    return Err(format!("unexpected argument {positional:?}"));
                }
                args.task = positional.to_string();
            }
        }
        index += 1;
    }
    if args.task.trim().is_empty() {
        return Err("run needs a task: --task \"…\"".to_string());
    }
    Ok(args)
}

fn positive_seconds(text: &str, flag: &str) -> Result<f64, String> {
    text.parse::<f64>()
        .ok()
        .filter(|seconds| *seconds > 0.0)
        .ok_or_else(|| format!("{flag} needs a positive number, got {text:?}"))
}

/// Parse the command line (without the program name).
pub fn parse(argv: &[String]) -> Result<Cli, String> {
    let Some((command, rest)) = argv.split_first() else {
        return Ok(Cli::Help);
    };
    match command.as_str() {
        "run" => Ok(Cli::Run(parse_run(rest)?)),
        "elements" => {
            let mut limit = crate::uia::MAX_ELEMENTS;
            let mut index = 0;
            while index < rest.len() {
                match rest[index].as_str() {
                    "--limit" => {
                        let text = value(rest, &mut index, "--limit")?;
                        limit = text
                            .parse::<usize>()
                            .map_err(|_| format!("--limit needs a number, got {text:?}"))?;
                    }
                    other => return Err(format!("unknown option {other:?}")),
                }
                index += 1;
            }
            Ok(Cli::Elements { limit })
        }
        "click" => {
            let mut positions = Vec::new();
            let mut button = "left".to_string();
            let mut index = 0;
            while index < rest.len() {
                match rest[index].as_str() {
                    "--button" => button = value(rest, &mut index, "--button")?.to_string(),
                    other if other.starts_with("--") => {
                        return Err(format!("unknown option {other:?}"));
                    }
                    positional => positions.push(positional.to_string()),
                }
                index += 1;
            }
            if positions.len() != 2 {
                return Err("click needs X Y".to_string());
            }
            let x = positions[0]
                .parse::<i16>()
                .map_err(|_| format!("click is x needs a number, got {:?}", positions[0]))?;
            let y = positions[1]
                .parse::<i16>()
                .map_err(|_| format!("click is y needs a number, got {:?}", positions[1]))?;
            Ok(Cli::Click { x, y, button })
        }
        "type" => {
            if rest.is_empty() {
                return Err("type needs text".to_string());
            }
            Ok(Cli::Type {
                text: rest.join(" "),
            })
        }
        "exec" => {
            if rest.is_empty() {
                return Err("exec needs at least one event-plan line".to_string());
            }
            Ok(Cli::Exec {
                lines: rest.to_vec(),
            })
        }
        "overlay" => {
            let mut status = Status::Working;
            let mut caption = "OpenDive overlay".to_string();
            let mut detail = String::new();
            let mut seconds = 2.0;
            let mut index = 0;
            while index < rest.len() {
                match rest[index].as_str() {
                    "--status" => {
                        let text = value(rest, &mut index, "--status")?;
                        status = Status::from_name(text)
                            .ok_or_else(|| format!("unknown status {text:?}"))?;
                    }
                    "--caption" => caption = value(rest, &mut index, "--caption")?.to_string(),
                    "--detail" => detail = value(rest, &mut index, "--detail")?.to_string(),
                    "--seconds" => {
                        let text = value(rest, &mut index, "--seconds")?;
                        seconds = positive_seconds(text, "--seconds")?;
                    }
                    other => return Err(format!("unknown option {other:?}")),
                }
                index += 1;
            }
            Ok(Cli::Overlay {
                status,
                caption,
                detail,
                seconds,
            })
        }
        "tray" => {
            let mut title = "OpenDive".to_string();
            let mut status = Status::Working;
            let mut caption = "OpenDive tray".to_string();
            let mut detail = String::new();
            let mut seconds = 2.0;
            let mut index = 0;
            while index < rest.len() {
                match rest[index].as_str() {
                    "--title" => title = value(rest, &mut index, "--title")?.to_string(),
                    "--status" => {
                        let text = value(rest, &mut index, "--status")?;
                        status = Status::from_name(text)
                            .ok_or_else(|| format!("unknown status {text:?}"))?;
                    }
                    "--caption" => caption = value(rest, &mut index, "--caption")?.to_string(),
                    "--detail" => detail = value(rest, &mut index, "--detail")?.to_string(),
                    "--seconds" => {
                        let text = value(rest, &mut index, "--seconds")?;
                        seconds = positive_seconds(text, "--seconds")?;
                    }
                    other => return Err(format!("unknown option {other:?}")),
                }
                index += 1;
            }
            Ok(Cli::Tray {
                title,
                status,
                caption,
                detail,
                seconds,
            })
        }
        "pixel" => {
            if rest.len() != 2 {
                return Err("pixel needs X Y".to_string());
            }
            let x = rest[0]
                .parse::<u16>()
                .map_err(|_| format!("pixel x needs a number, got {:?}", rest[0]))?;
            let y = rest[1]
                .parse::<u16>()
                .map_err(|_| format!("pixel y needs a number, got {:?}", rest[1]))?;
            Ok(Cli::Pixel { x, y })
        }
        "doctor" => Ok(Cli::Doctor),
        "help" | "--help" | "-h" => Ok(Cli::Help),
        other => Err(format!("unknown command {other:?} (try `help`)")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| (*s).to_string()).collect()
    }

    #[test]
    fn no_arguments_is_help() {
        assert_eq!(parse(&[]).expect("cli"), Cli::Help);
        assert_eq!(parse(&args(&["help"])).expect("cli"), Cli::Help);
    }

    #[test]
    fn run_defaults_are_dry_run_on_loopback() {
        let Cli::Run(run) = parse(&args(&["run", "--task", "scroll down"])).expect("cli") else {
            panic!("not a run");
        };
        assert_eq!(run.url, DEFAULT_URL);
        assert_eq!(run.mode, Mode::DryRun);
        assert_eq!(run.fps, DEFAULT_FPS);
        assert!(run.frames);
        assert!(!run.consent);
        assert!(!run.yes);
        assert!(!run.auto_confirm);
        assert_eq!(run.task, "scroll down");
        assert_eq!(run.capture, Capture::Auto);
    }

    #[test]
    fn run_options_parse() {
        let Cli::Run(run) = parse(&args(&[
            "run",
            "--task",
            "open settings",
            "--mode",
            "background",
            "--consent",
            "--url",
            "ws://10.0.0.2:9000",
            "--token",
            "s3cret",
            "--provider",
            "fake:script",
            "--fps",
            "3",
            "--max-edge",
            "1024",
            "--capture",
            "gdi",
            "--timeout",
            "30",
            "--yes",
            "--no-frames",
            "--overlay",
            "--tray",
        ]))
        .expect("cli") else {
            panic!("not a run");
        };
        assert_eq!(run.mode, Mode::Background);
        assert!(run.consent);
        assert_eq!(run.url, "ws://10.0.0.2:9000");
        assert_eq!(run.token.as_deref(), Some("s3cret"));
        assert_eq!(run.provider.as_deref(), Some("fake:script"));
        assert_eq!(run.fps, 3.0);
        assert_eq!(run.max_edge, 1024);
        assert_eq!(run.capture, Capture::Gdi);
        assert_eq!(run.timeout_s, 30);
        assert!(run.yes);
        assert!(
            !run.auto_confirm,
            "--yes is the gate only, not auto-confirm"
        );
        assert!(!run.frames);
        assert!(run.overlay);
        assert!(run.tray);
    }

    #[test]
    fn auto_confirm_is_a_separate_flag_from_yes() {
        let Cli::Run(run) = parse(&args(&["run", "--task", "x", "--auto-confirm"])).expect("cli")
        else {
            panic!("not a run");
        };
        assert!(run.auto_confirm);
        assert!(!run.yes, "--auto-confirm does not accept the consent gate");
        let Cli::Run(run) = parse(&args(&["run", "--task", "x", "--yes"])).expect("cli") else {
            panic!("not a run");
        };
        assert!(run.yes);
        assert!(!run.auto_confirm);
    }

    #[test]
    fn a_positional_task_works_too() {
        let Cli::Run(run) = parse(&args(&["run", "scroll down"])).expect("cli") else {
            panic!("not a run");
        };
        assert_eq!(run.task, "scroll down");
    }

    #[test]
    fn remote_brain_options_parse() {
        let Cli::Run(run) = parse(&args(&[
            "run",
            "--task",
            "scroll down",
            "--url",
            "wss://brain.example.ts.net:8765",
            "--ca-cert",
            "/tmp/ca.pem",
            "--resume",
            "0123456789ab",
        ]))
        .expect("cli") else {
            panic!("not a run");
        };
        assert_eq!(run.url, "wss://brain.example.ts.net:8765");
        assert_eq!(run.ca_cert.as_deref(), Some("/tmp/ca.pem"));
        assert_eq!(run.resume.as_deref(), Some("0123456789ab"));
        let Cli::Run(default) = parse(&args(&["run", "scroll down"])).expect("cli") else {
            panic!("not a run");
        };
        assert!(default.ca_cert.is_none());
        assert!(default.resume.is_none());
    }

    #[test]
    fn run_without_a_task_or_with_bad_options_is_an_error() {
        assert!(parse(&args(&["run"])).is_err());
        assert!(parse(&args(&["run", "--task", "x", "--mode", "turbo"])).is_err());
        assert!(parse(&args(&["run", "--task", "x", "--fps", "0"])).is_err());
        assert!(parse(&args(&["run", "--task", "x", "--bogus"])).is_err());
        assert!(parse(&args(&["run", "--task"])).is_err());
    }

    #[test]
    fn elements_and_click_and_type_parse() {
        assert_eq!(
            parse(&args(&["elements"])).expect("cli"),
            Cli::Elements {
                limit: crate::uia::MAX_ELEMENTS
            }
        );
        assert_eq!(
            parse(&args(&["elements", "--limit", "5"])).expect("cli"),
            Cli::Elements { limit: 5 }
        );
        assert_eq!(
            parse(&args(&["click", "100", "200"])).expect("cli"),
            Cli::Click {
                x: 100,
                y: 200,
                button: "left".into()
            }
        );
        assert_eq!(
            parse(&args(&["click", "1", "2", "--button", "right"])).expect("cli"),
            Cli::Click {
                x: 1,
                y: 2,
                button: "right".into()
            }
        );
        assert_eq!(
            parse(&args(&["type", "hello", "world"])).expect("cli"),
            Cli::Type {
                text: "hello world".into()
            }
        );
        assert!(parse(&args(&["click", "1"])).is_err());
        assert!(parse(&args(&["nope"])).is_err());
    }

    #[test]
    fn exec_takes_one_or_more_plan_lines() {
        assert_eq!(
            parse(&args(&[
                "exec",
                "mouse.move 100 100",
                "mouse.down left",
                "mouse.up left"
            ]))
            .expect("cli"),
            Cli::Exec {
                lines: vec![
                    "mouse.move 100 100".into(),
                    "mouse.down left".into(),
                    "mouse.up left".into()
                ]
            }
        );
        assert!(parse(&args(&["exec"])).is_err());
    }

    #[test]
    fn overlay_and_pixel_parse() {
        assert_eq!(
            parse(&args(&["overlay"])).expect("cli"),
            Cli::Overlay {
                status: Status::Working,
                caption: "OpenDive overlay".into(),
                detail: String::new(),
                seconds: 2.0,
            }
        );
        assert_eq!(
            parse(&args(&[
                "overlay",
                "--status",
                "done",
                "--caption",
                "hi",
                "--detail",
                "d",
                "--seconds",
                "1.5"
            ]))
            .expect("cli"),
            Cli::Overlay {
                status: Status::Done,
                caption: "hi".into(),
                detail: "d".into(),
                seconds: 1.5,
            }
        );
        assert!(parse(&args(&["overlay", "--status", "nope"])).is_err());
        assert!(parse(&args(&["overlay", "--seconds", "0"])).is_err());
        assert_eq!(
            parse(&args(&["pixel", "10", "20"])).expect("cli"),
            Cli::Pixel { x: 10, y: 20 }
        );
        assert!(parse(&args(&["pixel", "10"])).is_err());
        assert!(parse(&args(&["pixel", "x", "20"])).is_err());
    }

    #[test]
    fn tray_parses() {
        assert_eq!(
            parse(&args(&["tray"])).expect("cli"),
            Cli::Tray {
                title: "OpenDive".into(),
                status: Status::Working,
                caption: "OpenDive tray".into(),
                detail: String::new(),
                seconds: 2.0,
            }
        );
        assert_eq!(
            parse(&args(&[
                "tray",
                "--title",
                "OD",
                "--status",
                "done",
                "--caption",
                "hi",
                "--detail",
                "d",
                "--seconds",
                "1.5"
            ]))
            .expect("cli"),
            Cli::Tray {
                title: "OD".into(),
                status: Status::Done,
                caption: "hi".into(),
                detail: "d".into(),
                seconds: 1.5,
            }
        );
        assert!(parse(&args(&["tray", "--status", "nope"])).is_err());
        assert!(parse(&args(&["tray", "--seconds", "0"])).is_err());
        assert!(parse(&args(&["tray", "--bogus"])).is_err());
    }

    #[test]
    fn help_documents_the_consent_gate_and_yes() {
        let usage = usage();
        assert!(
            usage.contains("accept the consent disclosure without asking"),
            "{usage}"
        );
        assert!(usage.contains("Before the first frame"), "{usage}");
        assert!(usage.contains("client-consent.json"), "{usage}");
        assert!(usage.contains("--yes"), "{usage}");
        assert!(usage.contains("--auto-confirm"), "{usage}");
    }
}
