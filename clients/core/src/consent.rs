//! Consent before the first frame of a real run. The user sees who receives the
//! screen, voice and text, and says yes before anything is captured. The
//! answer is kept per set of recipients in `~/.opendive/client-consent.json`:
//! a run whose recipients were all accepted before goes ahead, a new one
//! (another model, a hosted safety check) asks again. Everything staying on
//! this computer still needs the first yes.
//!
//! `--yes` accepts the recipients on the command line without asking.

use std::collections::BTreeSet;
use std::ffi::OsString;
use std::io::{BufRead, IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

/// The file the accepted recipients live in, under the OpenDive data dir.
pub const FILE: &str = "client-consent.json";

/// Shows the question and reads the answer; None when no one can answer.
pub type Ask = Box<dyn FnMut(&str) -> Option<String>>;

/// Proof that the user (or `--yes`) accepted a set of recipients. Only
/// [`Gate::check`] can construct one (the fields are private), so a run
/// config that carries an `Accepted` cannot have skipped the consent gate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Accepted {
    recipients: Vec<String>,
}

impl Accepted {
    /// The accepted recipient names, sorted.
    pub fn recipients(&self) -> &[String] {
        &self.recipients
    }

    /// Take the accepted recipient names.
    pub fn into_recipients(self) -> Vec<String> {
        self.recipients
    }
}

/// Names the recipients and asks for a yes, once per recipient set.
pub struct Gate {
    /// Where the accepted set is kept. None: nothing is remembered (no home).
    path: Option<PathBuf>,
    /// `--yes`: the user accepted on the command line.
    yes: bool,
    /// Shows the question and reads the answer. None: no one can answer
    /// (no terminal, end of input).
    ask: Ask,
    /// What is shared and how to stop, printed once the user said yes.
    sharing: Option<String>,
}

#[derive(Serialize, Deserialize, Default)]
struct Stored {
    accepted: BTreeSet<String>,
}

impl Gate {
    /// A gate keeping its accepted set in `path` (`None`: nothing remembered).
    pub fn new(path: Option<PathBuf>, yes: bool, ask: Ask) -> Self {
        Gate {
            path,
            yes,
            ask,
            sharing: None,
        }
    }

    /// Print `line` (what is shared, how to stop) after the yes, not before
    /// the question.
    pub fn sharing(mut self, line: String) -> Self {
        self.sharing = Some(line);
        self
    }

    /// The gate of a real run in a terminal: `~/.opendive/client-consent.json`,
    /// the question on stderr and the answer from stdin.
    pub fn terminal(yes: bool) -> Self {
        Gate::new(default_path(), yes, Box::new(ask_terminal))
    }

    /// The recipients accepted so far; None before the first yes. A symlink,
    /// non-file, or consent directory that is not private (0700, owned by the
    /// current user) is no yes (fail closed).
    fn accepted(&self) -> Option<BTreeSet<String>> {
        let path = self.path.as_ref()?;
        if let Some(dir) = path.parent().filter(|dir| !dir.as_os_str().is_empty()) {
            verify_private_dir(dir).ok()?;
        }
        let meta = std::fs::symlink_metadata(path).ok()?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return None;
        }
        let text = std::fs::read_to_string(path).ok()?;
        serde_json::from_str::<Stored>(&text)
            .ok()
            .map(|s| s.accepted)
    }

    fn remember(&self, accepted: BTreeSet<String>) -> Result<(), String> {
        let Some(path) = &self.path else {
            return Ok(());
        };
        if let Some(dir) = path.parent() {
            create_private_dir(dir)
                .map_err(|e| format!("cannot keep the consent in {}: {e}", dir.display()))?;
        }
        let text = serde_json::to_string_pretty(&Stored { accepted })
            .expect("a set of strings serializes");
        write_private_file(path, &text)
            .map_err(|e| format!("cannot keep the consent in {}: {e}", path.display()))
    }

    /// Ok with the accepted set (every recipient accepted so far, sorted;
    /// this is what `session.create.consent_recipients` carries) once the user
    /// accepted every name in `recipients` (now or on an earlier run); an
    /// error, and no frame, otherwise. `output` gets the line that says which
    /// way it went.
    pub fn check(
        &mut self,
        recipients: &[String],
        output: &mut dyn FnMut(String),
    ) -> Result<Accepted, String> {
        let before = self.accepted();
        let new: Vec<&String> = recipients
            .iter()
            .filter(|r| !before.as_ref().is_some_and(|a| a.contains(*r)))
            .collect();
        if before.is_some() && new.is_empty() {
            output("consent: accepted on an earlier run for these recipients".into());
            output_sharing(&self.sharing, output);
            return Ok(Accepted {
                recipients: before
                    .map(|set| set.into_iter().collect())
                    .unwrap_or_default(),
            });
        }
        let whom = if recipients.is_empty() {
            "the brain on this computer; it names no hosted service".to_string()
        } else {
            recipients.join(", ")
        };
        if self.yes {
            output(format!("consent: accepted with --yes for {whom}"));
        } else {
            let changed = if before.is_some() {
                let names: Vec<&str> = new.iter().map(|s| s.as_str()).collect();
                format!(
                    " The recipients changed since you last accepted: {} is new.",
                    names.join(", ")
                )
            } else {
                String::new()
            };
            let question = format!(
                "OpenDive sends your screen, your voice and the text you type to {whom}, \
                 while this run lasts.{changed} No screen is sent before you accept. \
                 Press Enter to accept, or type n and Enter to stop: "
            );
            let answer = (self.ask)(&question);
            let yes = answer.as_deref().is_some_and(|a| {
                let a = a.trim().to_ascii_lowercase();
                a.is_empty() || a == "y" || a == "yes"
            });
            if !yes {
                return Err(match answer {
                    None => {
                        "no screen sent: OpenDive needs your yes before the first frame, and no \
                             one could answer (no terminal). Run it in a terminal, or add --yes to \
                             accept the recipients it names (confirmations still need \
                             --auto-confirm)."
                            .into()
                    }
                    Some(_) => "no screen sent: you did not accept".into(),
                });
            }
            output(format!("consent: accepted for {whom}"));
        }
        let mut accepted = before.unwrap_or_default();
        accepted.extend(recipients.iter().cloned());
        self.remember(accepted.clone())?;
        output_sharing(&self.sharing, output);
        Ok(Accepted {
            recipients: accepted.into_iter().collect(),
        })
    }
}

fn output_sharing(sharing: &Option<String>, output: &mut dyn FnMut(String)) {
    if let Some(line) = sharing {
        output(line.clone());
    }
}

/// `~/.opendive/client-consent.json`: `OPENDIVE_DATA_DIR` when set, else the
/// user's home with USERPROFILE first on Windows (a HOME set by Git Bash or
/// MSYS may point elsewhere) and HOME first everywhere else.
pub fn default_path() -> Option<PathBuf> {
    default_path_from(
        std::env::var_os("OPENDIVE_DATA_DIR"),
        std::env::var_os("HOME"),
        std::env::var_os("USERPROFILE"),
        cfg!(windows),
    )
}

fn default_path_from(
    data_dir: Option<OsString>,
    home: Option<OsString>,
    userprofile: Option<OsString>,
    windows: bool,
) -> Option<PathBuf> {
    if let Some(dir) = data_dir.filter(|dir| !dir.is_empty()) {
        return Some(PathBuf::from(dir).join(FILE));
    }
    let order = if windows {
        [userprofile, home]
    } else {
        [home, userprofile]
    };
    let home = order.into_iter().flatten().find(|dir| !dir.is_empty())?;
    Some(Path::new(&home).join(".opendive").join(FILE))
}

/// The current effective user id on Unix. `/proc/self/status` first (Linux),
/// then the system `id -u` by absolute path (macOS, BSDs); an error when it
/// cannot be determined (the caller then refuses to trust the directory).
#[cfg(unix)]
fn current_euid() -> std::io::Result<u32> {
    if let Ok(status) = std::fs::read_to_string("/proc/self/status") {
        for line in status.lines() {
            if let Some(rest) = line.strip_prefix("Uid:")
                && let Some(euid) = rest.split_whitespace().nth(1)
                && let Ok(uid) = euid.parse::<u32>()
            {
                return Ok(uid);
            }
        }
    }
    for program in ["/usr/bin/id", "/bin/id"] {
        if let Ok(output) = std::process::Command::new(program).arg("-u").output()
            && output.status.success()
            && let Ok(uid) = String::from_utf8_lossy(&output.stdout)
                .trim()
                .parse::<u32>()
        {
            return Ok(uid);
        }
    }
    Err(std::io::Error::other(
        "cannot determine the current effective user id",
    ))
}

/// Check an existing directory is a real directory (not a symlink) owned by
/// the current user with mode 0700 (Unix); Err otherwise.
fn verify_private_dir(dir: &Path) -> std::io::Result<()> {
    let meta = std::fs::symlink_metadata(dir)?;
    if meta.file_type().is_symlink() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!("{} is a symlink; refusing to use it", dir.display()),
        ));
    }
    if !meta.is_dir() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::AlreadyExists,
            format!("{} is not a directory", dir.display()),
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        let euid = current_euid()?;
        if meta.uid() != euid {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                format!(
                    "{} is owned by uid {}, not the current user (uid {euid})",
                    dir.display(),
                    meta.uid()
                ),
            ));
        }
        let mode = meta.permissions().mode() & 0o7777;
        if mode != 0o700 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                format!(
                    "{} has mode {mode:04o}, not 0700; refusing to keep consent in it",
                    dir.display()
                ),
            ));
        }
    }
    Ok(())
}

/// A private directory for the consent file: an existing directory must be
/// owned by the current user and mode 0700, and a symlink or non-directory is
/// refused; a missing one is created 0700.
fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    match std::fs::symlink_metadata(dir) {
        Ok(_) => verify_private_dir(dir),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                std::fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(dir)?;
            }
            #[cfg(not(unix))]
            {
                std::fs::create_dir_all(dir)?;
            }
            verify_private_dir(dir)
        }
        Err(error) => Err(error),
    }
}

/// Atomically replace `path` with `text` (0600 on Unix): write a new file in
/// the same directory with `create_new` (O_EXCL, so a planted symlink cannot
/// be followed), sync it, then rename over `path`. A symlink or directory at
/// `path` is refused.
fn write_private_file(path: &Path, text: &str) -> std::io::Result<()> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                format!(
                    "{} is a symlink; refusing to write through it",
                    path.display()
                ),
            ));
        }
        Ok(meta) if meta.is_dir() => {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                format!("{} is a directory", path.display()),
            ));
        }
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or(FILE);
    for attempt in 0..16u32 {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let tmp = dir.join(format!(
            ".{name}.tmp-{}-{nanos}-{attempt}",
            std::process::id()
        ));
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        match options.open(&tmp) {
            Ok(mut file) => {
                let written = file
                    .write_all(text.as_bytes())
                    .and_then(|()| file.sync_all());
                drop(file);
                if let Err(error) = written {
                    let _ = std::fs::remove_file(&tmp);
                    return Err(error);
                }
                #[cfg(windows)]
                let renamed = {
                    // Windows rename does not replace an existing file.
                    let _ = std::fs::remove_file(path);
                    std::fs::rename(&tmp, path)
                };
                #[cfg(not(windows))]
                let renamed = std::fs::rename(&tmp, path);
                if let Err(error) = renamed {
                    let _ = std::fs::remove_file(&tmp);
                    return Err(error);
                }
                return Ok(());
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists && attempt + 1 < 16 => {
                continue;
            }
            Err(error) => return Err(error),
        }
    }
    Err(std::io::Error::other(format!(
        "could not create a temporary consent file in {}",
        dir.display()
    )))
}

/// The question on stderr, the answer from stdin; None when stdin is not a
/// terminal (a menu entry, a pipe) or at end of input.
fn ask_terminal(question: &str) -> Option<String> {
    let stdin = std::io::stdin();
    if !stdin.is_terminal() {
        return None;
    }
    eprint!("{question}");
    let _ = std::io::stderr().flush();
    let mut line = String::new();
    match stdin.lock().read_line(&mut line) {
        Ok(0) | Err(_) => None,
        Ok(_) => Some(line),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::rc::Rc;

    fn dir(name: &str) -> PathBuf {
        let d =
            std::env::temp_dir().join(format!("opendive-consent-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    fn names(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    /// A gate that answers `answers` in order and records each question.
    fn gate(path: &Path, yes: bool, answers: &[Option<&str>]) -> (Gate, Rc<RefCell<Vec<String>>>) {
        let asked = Rc::new(RefCell::new(Vec::new()));
        let log = asked.clone();
        let mut answers: Vec<Option<String>> =
            answers.iter().map(|a| a.map(String::from)).collect();
        answers.reverse();
        let ask = Box::new(move |q: &str| {
            log.borrow_mut().push(q.to_string());
            answers.pop().flatten()
        });
        (Gate::new(Some(path.to_path_buf()), yes, ask), asked)
    }

    #[test]
    fn enter_accepts_once_per_recipient_set_and_a_new_company_asks_again() {
        let d = dir("sets");
        let path = d.join(".opendive").join(FILE);
        let mut out = Vec::new();
        let (mut g, asked) = gate(&path, false, &[Some("\n"), Some("")]);
        let accepted = g
            .check(&names(&["Anthropic"]), &mut |l| out.push(l))
            .unwrap();
        assert_eq!(accepted.recipients(), names(&["Anthropic"]).as_slice());
        assert_eq!(asked.borrow().len(), 1);
        assert!(
            asked.borrow()[0].contains("to Anthropic"),
            "{:?}",
            asked.borrow()
        );
        // The same set on a later run: no question.
        let accepted = g
            .check(&names(&["Anthropic"]), &mut |l| out.push(l))
            .unwrap();
        assert_eq!(accepted.recipients(), names(&["Anthropic"]).as_slice());
        assert_eq!(asked.borrow().len(), 1);
        // A hosted safety check adds OpenAI: ask again, naming what is new.
        let accepted = g
            .check(&names(&["Anthropic", "OpenAI"]), &mut |l| out.push(l))
            .unwrap();
        assert_eq!(
            accepted.recipients(),
            names(&["Anthropic", "OpenAI"]).as_slice()
        );
        assert_eq!(asked.borrow().len(), 2);
        assert!(
            asked.borrow()[1].contains("OpenAI is new"),
            "{:?}",
            asked.borrow()
        );
        // A subset of what was accepted is covered; the accepted set stays whole.
        let accepted = g.check(&names(&["OpenAI"]), &mut |l| out.push(l)).unwrap();
        assert_eq!(
            accepted.recipients(),
            names(&["Anthropic", "OpenAI"]).as_slice()
        );
        assert_eq!(asked.borrow().len(), 2);
        assert!(
            out[0].starts_with("consent: accepted for Anthropic"),
            "{out:?}"
        );
        assert!(out[1].contains("earlier run"), "{out:?}");
        let stored = std::fs::read_to_string(&path).unwrap();
        assert!(
            stored.contains("Anthropic") && stored.contains("OpenAI"),
            "{stored}"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(path.parent().unwrap())
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o077, 0, "~/.opendive stays private");
        }
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn no_answer_or_a_no_sends_nothing_and_remembers_nothing() {
        let d = dir("refuse");
        let path = d.join(FILE);
        let (mut g, _) = gate(&path, false, &[None, Some("n\n")]);
        let err = g.check(&names(&["OpenAI"]), &mut |_| {}).unwrap_err();
        assert!(
            err.starts_with("no screen sent") && err.contains("--yes"),
            "{err}"
        );
        let err = g.check(&names(&["OpenAI"]), &mut |_| {}).unwrap_err();
        assert_eq!(err, "no screen sent: you did not accept");
        assert!(!path.exists());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn everything_local_still_needs_the_first_yes() {
        let d = dir("local");
        let path = d.join(FILE);
        let (mut g, asked) = gate(&path, false, &[None]);
        assert!(g.check(&[], &mut |_| {}).is_err());
        assert!(asked.borrow()[0].contains("names no hosted service"));
        let (mut g, _) = gate(&path, false, &[Some("y\n")]);
        assert!(g.check(&[], &mut |_| {}).unwrap().recipients().is_empty());
        let (mut g, asked) = gate(&path, false, &[]);
        assert!(g.check(&[], &mut |_| {}).unwrap().recipients().is_empty());
        assert!(asked.borrow().is_empty(), "accepted once");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn yes_on_the_command_line_accepts_without_asking_and_is_kept() {
        let d = dir("yes");
        let path = d.join(FILE);
        let (mut g, asked) = gate(&path, true, &[]);
        let mut out = Vec::new();
        let accepted = g.check(&names(&["Google"]), &mut |l| out.push(l)).unwrap();
        assert_eq!(accepted.recipients(), names(&["Google"]).as_slice());
        assert!(asked.borrow().is_empty());
        assert_eq!(out, ["consent: accepted with --yes for Google"]);
        let (mut g, asked) = gate(&path, false, &[]);
        assert_eq!(
            g.check(&names(&["Google"]), &mut |_| {})
                .unwrap()
                .recipients(),
            names(&["Google"]).as_slice()
        );
        assert!(asked.borrow().is_empty());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_corrupt_consent_file_asks_again_and_is_replaced() {
        let d = dir("corrupt");
        let path = d.join(FILE);
        std::fs::create_dir_all(&d).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        std::fs::write(&path, b"{not json").unwrap();
        let (mut g, asked) = gate(&path, false, &[None]);
        assert!(g.check(&names(&["OpenAI"]), &mut |_| {}).is_err());
        assert_eq!(asked.borrow().len(), 1, "an unreadable file is no yes");
        let (mut g, _) = gate(&path, false, &[Some("")]);
        g.check(&names(&["OpenAI"]), &mut |_| {}).unwrap();
        let (mut g, asked) = gate(&path, false, &[]);
        g.check(&names(&["OpenAI"]), &mut |_| {}).unwrap();
        assert!(asked.borrow().is_empty(), "the new yes replaced it");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn the_sharing_line_comes_after_the_yes_only() {
        let d = dir("sharing");
        let path = d.join(FILE);
        let mut out = Vec::new();
        let (g, asked) = gate(&path, false, &[None, Some("")]);
        let mut g = g.sharing("OpenDive is sharing your full screen".into());
        assert!(g.check(&names(&["OpenAI"]), &mut |l| out.push(l)).is_err());
        assert!(out.is_empty(), "{out:?}");
        assert!(asked.borrow()[0].contains("No screen is sent before you accept"));
        g.check(&names(&["OpenAI"]), &mut |l| out.push(l)).unwrap();
        assert_eq!(
            out,
            [
                "consent: accepted for OpenAI",
                "OpenDive is sharing your full screen"
            ]
        );
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn the_consent_file_is_written_atomically_with_private_mode() {
        let d = dir("atomic");
        let path = d.join(FILE);
        let (mut g, _) = gate(&path, true, &[]);
        g.check(&names(&["OpenAI"]), &mut |_| {}).unwrap();
        let meta = std::fs::metadata(&path).unwrap();
        assert!(meta.is_file());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                meta.permissions().mode() & 0o777,
                0o600,
                "the consent file stays private"
            );
        }
        let stored: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(stored["accepted"], serde_json::json!(["OpenAI"]));
        let left: Vec<String> = std::fs::read_dir(&d)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            left,
            vec![FILE.to_string()],
            "the atomic write leaves no temporary file behind"
        );
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn an_existing_directory_with_open_permissions_is_refused() {
        use std::os::unix::fs::PermissionsExt;
        let d = dir("open-dir");
        std::fs::create_dir_all(&d).unwrap();
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = d.join(FILE);
        let (mut g, _) = gate(&path, true, &[]);
        let err = g.check(&names(&["OpenAI"]), &mut |_| {}).unwrap_err();
        assert!(err.contains("0700"), "{err}");
        assert!(
            !path.exists(),
            "nothing is written into an unsafe directory"
        );
        // A planted consent file in an open directory is not trusted either:
        // the gate asks again instead of accepting from memory.
        std::fs::write(&path, b"{\"accepted\":[\"OpenAI\"]}").unwrap();
        let (mut g, asked) = gate(&path, false, &[None]);
        let err = g.check(&names(&["OpenAI"]), &mut |_| {}).unwrap_err();
        assert!(err.starts_with("no screen sent"), "{err}");
        assert_eq!(asked.borrow().len(), 1, "a planted file is no yes");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_symlink_at_the_consent_path_is_refused() {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        let base = dir("symlink-file");
        let dir_path = base.join("private");
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&dir_path)
            .unwrap();
        let target = base.join("target.json");
        std::fs::write(&target, b"{\"accepted\":[\"Anthropic\"]}").unwrap();
        let path = dir_path.join(FILE);
        std::os::unix::fs::symlink(&target, &path).unwrap();
        let (mut g, _) = gate(&path, true, &[]);
        let err = g.check(&names(&["OpenAI"]), &mut |_| {}).unwrap_err();
        assert!(err.contains("symlink"), "{err}");
        assert_eq!(
            std::fs::read_to_string(&target).unwrap(),
            "{\"accepted\":[\"Anthropic\"]}",
            "the symlink target is never written"
        );
        assert_eq!(
            std::fs::symlink_metadata(&path)
                .unwrap()
                .permissions()
                .mode()
                & 0o170000,
            0o120000,
            "the symlink itself is still a symlink"
        );
        std::fs::remove_dir_all(&base).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_symlinked_consent_directory_is_refused() {
        use std::os::unix::fs::DirBuilderExt;
        let base = dir("symlink-dir");
        let real = base.join("real");
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&real)
            .unwrap();
        let link = base.join("link");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let path = link.join(FILE);
        let (mut g, _) = gate(&path, true, &[]);
        let err = g.check(&names(&["OpenAI"]), &mut |_| {}).unwrap_err();
        assert!(err.contains("symlink"), "{err}");
        assert!(
            !real.join(FILE).exists(),
            "nothing is written through the link"
        );
        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn the_consent_path_uses_the_data_dir_then_the_home_dir() {
        let data = default_path_from(
            Some(OsString::from("/tmp/opendive-data")),
            Some(OsString::from("/home/u")),
            None,
            false,
        );
        assert_eq!(
            data,
            Some(PathBuf::from("/tmp/opendive-data").join(FILE)),
            "OPENDIVE_DATA_DIR wins"
        );
        assert_eq!(
            default_path_from(
                Some(OsString::new()),
                Some(OsString::from("/home/u")),
                Some(OsString::from("/profiles/u")),
                false,
            ),
            Some(PathBuf::from("/home/u/.opendive").join(FILE)),
            "HOME first on Unix; an empty data dir is ignored"
        );
        assert_eq!(
            default_path_from(
                None,
                Some(OsString::from("/home/u")),
                Some(OsString::from("/profiles/u")),
                true,
            ),
            Some(PathBuf::from("/profiles/u/.opendive").join(FILE)),
            "USERPROFILE first on Windows"
        );
        assert_eq!(
            default_path_from(None, None, None, false),
            None,
            "no home: nothing is remembered"
        );
    }
}
