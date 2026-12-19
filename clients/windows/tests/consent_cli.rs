//! The `opendive-windows` binary's consent gate before the first frame:
//! non-interactive without `--yes` refuses (exit non-zero, nothing
//! remembered), `--yes` accepts and remembers the recipients under
//! `OPENDIVE_DATA_DIR`, and an earlier acceptance skips the prompt.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

fn data_dir(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "opendive-windows-cli-consent-{name}-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    dir
}

fn closed_port() -> u16 {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
    listener.local_addr().expect("addr").port()
}

fn run(dir: &Path, url: &str, extra: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_opendive-windows"))
        .args(["run", "--task", "scroll down", "--no-frames", "--url", url])
        .args(extra)
        .env("OPENDIVE_DATA_DIR", dir)
        .stdin(Stdio::null())
        .output()
        .expect("run opendive-windows")
}

fn stored(dir: &Path) -> serde_json::Value {
    serde_json::from_str(
        &std::fs::read_to_string(dir.join("client-consent.json")).expect("consent file"),
    )
    .expect("consent json")
}

#[test]
fn without_a_terminal_or_yes_the_run_refuses_and_remembers_nothing() {
    let dir = data_dir("refuse");
    let url = format!("ws://127.0.0.1:{}", closed_port());
    let out = run(&dir, &url, &["--provider", "openai:gpt-6-luna"]);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "{stderr}");
    assert!(stderr.contains("no screen sent"), "{stderr}");
    assert!(stderr.contains("--yes"), "{stderr}");
    assert!(stderr.contains("no terminal"), "{stderr}");
    assert!(
        !stderr.contains("connect:"),
        "the gate refuses before connecting: {stderr}"
    );
    assert!(!dir.join("client-consent.json").exists());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn yes_accepts_remembers_and_an_earlier_acceptance_skips_the_prompt() {
    let dir = data_dir("yes");
    let url = format!("ws://127.0.0.1:{}", closed_port());

    let out = run(&dir, &url, &["--provider", "openai:gpt-6-luna", "--yes"]);
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(
        out.status.code(),
        Some(1),
        "the dead port fails after consent: {stderr}"
    );
    assert!(
        stdout.contains("consent: accepted with --yes for OpenAI"),
        "{stdout}"
    );
    assert_eq!(stored(&dir)["accepted"], serde_json::json!(["OpenAI"]));

    // The same recipients on the next run: accepted from memory, no prompt
    // (stdin is still not a terminal).
    let out = run(&dir, &url, &["--provider", "openai:gpt-6-luna"]);
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        stdout.contains("consent: accepted on an earlier run for these recipients"),
        "{stdout}"
    );
    assert!(!stdout.contains("consent: accepted with --yes"), "{stdout}");

    // A new company is not covered: refuses non-interactively, file unchanged.
    let out = run(&dir, &url, &["--provider", "anthropic:claude-sonnet-5"]);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "{stderr}");
    assert!(stderr.contains("no screen sent"), "{stderr}");
    assert_eq!(stored(&dir)["accepted"], serde_json::json!(["OpenAI"]));

    // --yes adds it to the remembered set.
    let out = run(
        &dir,
        &url,
        &["--provider", "anthropic:claude-sonnet-5", "--yes"],
    );
    assert_eq!(
        out.status.code(),
        Some(1),
        "the dead port still fails after consent"
    );
    assert_eq!(
        stored(&dir)["accepted"],
        serde_json::json!(["Anthropic", "OpenAI"])
    );
    let _ = std::fs::remove_dir_all(&dir);
}
