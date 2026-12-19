//! Local speech-to-text — the same multipart POST the macOS app's
//! `Voice.swift` sends: the WAV plus `model` and an optional `language` to
//! the STT servers on 127.0.0.1 (qwen3-asr on 8001, whisper on 8014), with
//! `OPENDIVE_STT_URL` / `OPENDIVE_STT_LANGUAGE` honoured from the process
//! environment or `~/.opendive/.env`.
//!
//! The HTTP is a small `http://` POST over `std::net::TcpStream` (the STT
//! servers are local); no vendor SDK, no extra dependency.

use std::fmt;
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// The two local STT servers, in the macOS app's fallback order: Qwen3-ASR
/// (better Korean) then whisper.
pub const DEFAULT_ENDPOINTS: [&str; 2] = [
    "http://127.0.0.1:8001/v1/audio/transcriptions",
    "http://127.0.0.1:8014/v1/audio/transcriptions",
];

/// How long one transcription request may take.
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

/// The largest STT response body accepted (a transcript is a few KB of
/// JSON); a crafted chunked response cannot make the client allocate or
/// copy without bound.
pub const MAX_RESPONSE_BYTES: usize = 8 * 1024 * 1024;

/// How much room the HTTP head may take on top of the body cap.
const MAX_HEAD_BYTES: usize = 64 * 1024;

/// What can go wrong with a transcription.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SttError {
    /// A bad `--stt-url` (only `http://` is spoken; these servers are local).
    Url(String),
    /// The connection failed or timed out.
    Connect(String),
    /// The server answered a non-2xx status.
    Status(u16, String),
    /// No endpoint returned any text (or none was reachable and the server
    /// said nothing).
    Empty(String),
}

impl fmt::Display for SttError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SttError::Url(message) => write!(f, "stt url: {message}"),
            SttError::Connect(message) => write!(f, "stt connect: {message}"),
            SttError::Status(code, snippet) => {
                write!(f, "stt status {code}: {snippet}")
            }
            SttError::Empty(message) => write!(f, "stt: {message}"),
        }
    }
}

impl std::error::Error for SttError {}

/// One transcription: the text and the endpoint that produced it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Transcript {
    /// The trimmed transcript.
    pub text: String,
    /// The endpoint that answered.
    pub endpoint: String,
}

/// Parse `KEY=VALUE` lines (comments and blank lines skipped, quotes
/// stripped), the macOS `AppEnv` format.
pub fn parse_dotenv(text: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for raw in text.lines() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim().to_string();
        let mut value = value.trim().to_string();
        if value.len() >= 2
            && ((value.starts_with('"') && value.ends_with('"'))
                || (value.starts_with('\'') && value.ends_with('\'')))
        {
            value = value[1..value.len() - 1].to_string();
        }
        out.push((key, value));
    }
    out
}

/// `~/.opendive/.env` (empty when the file is missing).
pub fn dotenv() -> Vec<(String, String)> {
    let Some(home) = std::env::var_os("HOME") else {
        return Vec::new();
    };
    let path: PathBuf = PathBuf::from(home).join(".opendive/.env");
    match std::fs::read_to_string(path) {
        Ok(text) => parse_dotenv(&text),
        Err(_) => Vec::new(),
    }
}

/// A setting from the process environment first, then `~/.opendive/.env`
/// (empty values ignored).
pub fn env_value(key: &str) -> Option<String> {
    if let Ok(value) = std::env::var(key)
        && !value.is_empty()
    {
        return Some(value);
    }
    dotenv()
        .into_iter()
        .find(|(name, value)| name == key && !value.is_empty())
        .map(|(_, value)| value)
}

/// The endpoints to try: an explicit `--stt-url` first, else
/// `OPENDIVE_STT_URL`, else the two local servers.
pub fn endpoints(override_url: Option<&str>) -> Vec<String> {
    if let Some(url) = override_url.map(str::trim).filter(|url| !url.is_empty()) {
        return vec![url.to_string()];
    }
    let mut out = Vec::new();
    if let Some(custom) = env_value("OPENDIVE_STT_URL") {
        out.push(custom.trim().to_string());
    }
    for fallback in DEFAULT_ENDPOINTS {
        if !out.iter().any(|endpoint| endpoint == fallback) {
            out.push(fallback.to_string());
        }
    }
    out
}

/// The language code sent with the request: `--stt-language` first, then
/// `OPENDIVE_STT_LANGUAGE`.
pub fn language(override_language: Option<&str>) -> Option<String> {
    if let Some(language) = override_language
        .map(str::trim)
        .filter(|language| !language.is_empty())
    {
        return Some(language.to_string());
    }
    env_value("OPENDIVE_STT_LANGUAGE")
        .map(|language| language.trim().to_string())
        .filter(|language| !language.is_empty())
}

/// Split an `http://host[:port][/path]` URL (the local STT servers speak
/// plain HTTP).
pub fn parse_url(url: &str) -> Result<(String, u16, String), SttError> {
    let trimmed = url.trim();
    let Some(rest) = trimmed.strip_prefix("http://") else {
        return Err(SttError::Url(format!(
            "{url:?} must start with http:// (the STT servers are local)"
        )));
    };
    let (authority, path) = match rest.split_once('/') {
        Some((authority, path)) => (authority, format!("/{path}")),
        None => (rest, "/".to_string()),
    };
    if authority.is_empty() {
        return Err(SttError::Url(format!("{url:?} has no host")));
    }
    let (host, port) = match authority.rsplit_once(':') {
        Some((host, port)) => {
            let port = port
                .parse::<u16>()
                .map_err(|_| SttError::Url(format!("{url:?} has a bad port {port:?}")))?;
            (host.to_string(), port)
        }
        None => (authority.to_string(), 80),
    };
    if host.is_empty() {
        return Err(SttError::Url(format!("{url:?} has no host")));
    }
    Ok((host, port, path))
}

/// The `model` field the macOS app sends: `qwen3-asr` on port 8001, else
/// `whisper-small`.
pub fn model_for(endpoint: &str) -> &'static str {
    match parse_url(endpoint) {
        Ok((_, 8001, _)) => "qwen3-asr",
        _ => "whisper-small",
    }
}

/// One multipart/form-data body: `audio.wav`, `model`, optional `language` —
/// the fields `VoiceCapture.transcribeOnce` sends.
pub fn multipart(boundary: &str, wav: &[u8], model: &str, language: Option<&str>) -> Vec<u8> {
    let mut body = Vec::with_capacity(wav.len() + 512);
    body.extend_from_slice(
        format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
        )
        .as_bytes(),
    );
    body.extend_from_slice(wav);
    body.extend_from_slice(
        format!(
            "\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n{model}\r\n"
        )
        .as_bytes(),
    );
    if let Some(language) = language {
        body.extend_from_slice(
            format!(
                "--{boundary}\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n{language}\r\n"
            )
            .as_bytes(),
        );
    }
    body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());
    body
}

fn boundary() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    format!("----opendive{nanos:x}")
}

/// The `text` field of an STT response (`{"text": "..."}`); empty or
/// missing → `None`.
pub fn parse_text(body: &[u8]) -> Option<String> {
    let value: serde_json::Value = serde_json::from_slice(body).ok()?;
    let text = value.get("text")?.as_str()?.trim().to_string();
    if text.is_empty() { None } else { Some(text) }
}

fn snippet(body: &[u8]) -> String {
    let text = String::from_utf8_lossy(body);
    let trimmed = text.trim();
    let cut: String = trimmed.chars().take(160).collect();
    if cut.is_empty() {
        "(empty body)".to_string()
    } else {
        cut
    }
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

fn dechunk(body: &[u8]) -> Result<Vec<u8>, SttError> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    loop {
        // A missing CRLF after the last chunk leaves `pos` past the end;
        // never slice out of bounds on a truncated or crafted response.
        if pos > body.len() {
            return Err(SttError::Empty("truncated chunked response".to_string()));
        }
        let Some(rel) = find(&body[pos..], b"\r\n") else {
            return Err(SttError::Empty("bad chunked response".to_string()));
        };
        let line = String::from_utf8_lossy(&body[pos..pos + rel]);
        let size_text = line.split(';').next().unwrap_or("").trim();
        let size = usize::from_str_radix(size_text, 16)
            .map_err(|_| SttError::Empty("bad chunk size".to_string()))?;
        pos = pos
            .checked_add(rel)
            .and_then(|at| at.checked_add(2))
            .filter(|at| *at <= body.len())
            .ok_or_else(|| SttError::Empty("truncated chunked response".to_string()))?;
        if size == 0 {
            // Anything after the terminating chunk (trailers or stray
            // bytes) is ignored.
            break;
        }
        let total = out
            .len()
            .checked_add(size)
            .filter(|total| *total <= MAX_RESPONSE_BYTES)
            .ok_or_else(|| SttError::Empty("STT response too large".to_string()))?;
        let end = pos
            .checked_add(size)
            .ok_or_else(|| SttError::Empty("STT response too large".to_string()))?;
        if end > body.len() {
            return Err(SttError::Empty("truncated chunked response".to_string()));
        }
        out.reserve(total - out.len());
        out.extend_from_slice(&body[pos..end]);
        pos = end
            .checked_add(2)
            .ok_or_else(|| SttError::Empty("truncated chunked response".to_string()))?;
    }
    Ok(out)
}

/// Split an HTTP/1.1 response into (status, lowercased head, body).
fn split_response(raw: &[u8]) -> Result<(u16, String, Vec<u8>), SttError> {
    let Some(sep) = find(raw, b"\r\n\r\n") else {
        return Err(SttError::Empty("no HTTP response".to_string()));
    };
    let head = String::from_utf8_lossy(&raw[..sep]).to_string();
    let body = &raw[sep + 4..];
    let status = head
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .and_then(|code| code.parse::<u16>().ok())
        .ok_or_else(|| SttError::Empty("bad HTTP status line".to_string()))?;
    let lower = head.to_ascii_lowercase();
    let body = if lower.contains("transfer-encoding: chunked") {
        dechunk(body)?
    } else if let Some(length) = lower.lines().find_map(|line| {
        line.strip_prefix("content-length:")
            .and_then(|value| value.trim().parse::<usize>().ok())
    }) {
        if length > MAX_RESPONSE_BYTES {
            return Err(SttError::Empty("STT response too large".to_string()));
        }
        body[..length.min(body.len())].to_vec()
    } else {
        if body.len() > MAX_RESPONSE_BYTES {
            return Err(SttError::Empty("STT response too large".to_string()));
        }
        body.to_vec()
    };
    Ok((status, lower, body))
}

/// POST `body` to an `http://` URL and return the body of a 2xx response.
pub fn post(
    url: &str,
    content_type: &str,
    body: &[u8],
    timeout: Duration,
) -> Result<Vec<u8>, SttError> {
    let (host, port, path) = parse_url(url)?;
    let addr = (host.as_str(), port)
        .to_socket_addrs()
        .map_err(|error| SttError::Connect(format!("{host}:{port}: {error}")))?
        .next()
        .ok_or_else(|| SttError::Connect(format!("{host}:{port}: no address")))?;
    let mut stream = TcpStream::connect_timeout(&addr, timeout.min(Duration::from_secs(5)))
        .map_err(|error| SttError::Connect(format!("{addr}: {error}")))?;
    stream
        .set_read_timeout(Some(timeout))
        .map_err(|error| SttError::Connect(format!("{addr}: {error}")))?;
    stream
        .set_write_timeout(Some(timeout))
        .map_err(|error| SttError::Connect(format!("{addr}: {error}")))?;
    let head = format!(
        "POST {path} HTTP/1.1\r\nHost: {host}:{port}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream
        .write_all(head.as_bytes())
        .and_then(|()| stream.write_all(body))
        .map_err(|error| SttError::Connect(format!("{addr}: {error}")))?;
    // Read at most one byte over the cap so an oversized response is noticed
    // instead of buffered without bound.
    let limit = MAX_RESPONSE_BYTES
        .checked_add(MAX_HEAD_BYTES)
        .ok_or_else(|| SttError::Empty("STT response too large".to_string()))?;
    let mut raw = Vec::new();
    let mut reader = std::io::Read::take(&mut stream, (limit + 1) as u64);
    reader
        .read_to_end(&mut raw)
        .map_err(|error| SttError::Connect(format!("{addr}: {error}")))?;
    if raw.len() > limit {
        return Err(SttError::Empty("STT response too large".to_string()));
    }
    let (status, _, body) = split_response(&raw)?;
    if !(200..300).contains(&status) {
        return Err(SttError::Status(status, snippet(&body)));
    }
    Ok(body)
}

/// One multipart request against one endpoint.
pub fn transcribe_once(
    endpoint: &str,
    wav: &[u8],
    language: Option<&str>,
    timeout: Duration,
) -> Result<String, SttError> {
    let boundary = boundary();
    let body = multipart(&boundary, wav, model_for(endpoint), language);
    let content_type = format!("multipart/form-data; boundary={boundary}");
    let response = post(endpoint, &content_type, &body, timeout)?;
    parse_text(&response).ok_or_else(|| SttError::Empty("no text in the response".to_string()))
}

/// Try each endpoint in order; the first non-empty transcript wins.
pub fn transcribe(
    wav: &[u8],
    endpoints: &[String],
    language: Option<&str>,
    timeout: Duration,
) -> Result<Transcript, SttError> {
    if endpoints.is_empty() {
        return Err(SttError::Url("no STT endpoint".to_string()));
    }
    let mut last: Option<SttError> = None;
    for endpoint in endpoints {
        match transcribe_once(endpoint, wav, language, timeout) {
            Ok(text) => {
                return Ok(Transcript {
                    text,
                    endpoint: endpoint.clone(),
                });
            }
            Err(error) => last = Some(error),
        }
    }
    Err(last.unwrap_or_else(|| SttError::Empty("no endpoint answered".to_string())))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::sync::mpsc;
    use std::thread;

    /// Read one whole HTTP request (headers + the Content-Length body) before
    /// the stub answers: closing the stream while the client is still writing
    /// resets the connection (the flaky `Connection reset by peer`).
    fn drain_request(stream: &mut std::net::TcpStream) {
        let mut raw = Vec::new();
        let mut buffer = [0u8; 4096];
        let mut expected: Option<usize> = None;
        loop {
            match stream.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    raw.extend_from_slice(&buffer[..n]);
                    if expected.is_none()
                        && let Some(sep) = find(&raw, b"\r\n\r\n")
                    {
                        let head = String::from_utf8_lossy(&raw[..sep]).to_ascii_lowercase();
                        let length = head
                            .lines()
                            .find_map(|line| {
                                line.strip_prefix("content-length:")
                                    .and_then(|v| v.trim().parse::<usize>().ok())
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
    }

    #[test]
    fn parse_dotenv_reads_key_value_lines_and_strips_quotes() {
        let parsed = parse_dotenv(
            "# comment\n\nOPENDIVE_STT_URL=http://127.0.0.1:9000/x\nOPENDIVE_STT_LANGUAGE = \"ko\"\nOTHER='v'\nnot a line\n",
        );
        assert_eq!(
            parsed,
            vec![
                (
                    "OPENDIVE_STT_URL".to_string(),
                    "http://127.0.0.1:9000/x".to_string()
                ),
                ("OPENDIVE_STT_LANGUAGE".to_string(), "ko".to_string()),
                ("OTHER".to_string(), "v".to_string()),
            ]
        );
    }

    #[test]
    fn parse_url_splits_host_port_and_path() {
        assert_eq!(
            parse_url("http://127.0.0.1:8001/v1/audio/transcriptions").expect("url"),
            (
                "127.0.0.1".to_string(),
                8001,
                "/v1/audio/transcriptions".to_string()
            )
        );
        assert_eq!(
            parse_url("http://localhost/x").expect("url"),
            ("localhost".to_string(), 80, "/x".to_string())
        );
        assert_eq!(
            parse_url("http://localhost").expect("url"),
            ("localhost".to_string(), 80, "/".to_string())
        );
        assert!(parse_url("https://example.com/x").is_err());
        assert!(parse_url("http://:8001/x").is_err());
        assert!(parse_url("http://h:notaport/x").is_err());
    }

    #[test]
    fn model_for_matches_the_macos_app() {
        assert_eq!(
            model_for("http://127.0.0.1:8001/v1/audio/transcriptions"),
            "qwen3-asr"
        );
        assert_eq!(
            model_for("http://127.0.0.1:8014/v1/audio/transcriptions"),
            "whisper-small"
        );
        assert_eq!(
            model_for("http://127.0.0.1:9999/v1/audio/transcriptions"),
            "whisper-small"
        );
    }

    #[test]
    fn multipart_carries_the_wav_model_and_optional_language() {
        let wav = b"RIFF....WAVEdata";
        let body = multipart("----opendiveabc", wav, "qwen3-asr", Some("ko"));
        let text = String::from_utf8_lossy(&body);
        assert!(text.starts_with("------opendiveabc\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n"));
        assert!(find(&body, wav).is_some());
        assert!(text.contains("\r\n------opendiveabc\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nqwen3-asr\r\n"));
        assert!(text.contains(
            "------opendiveabc\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nko\r\n"
        ));
        assert!(text.ends_with("------opendiveabc--\r\n"));

        let without = multipart("----opendiveabc", wav, "whisper-small", None);
        let text = String::from_utf8_lossy(&without);
        assert!(text.contains("name=\"model\"\r\n\r\nwhisper-small\r\n"));
        assert!(!text.contains("name=\"language\""));
        assert!(!text.contains("qwen3-asr"));
    }

    #[test]
    fn parse_text_reads_and_trims_the_text_field() {
        assert_eq!(
            parse_text(br#"{"text": "  open the pod bay doors \n"}"#),
            Some("open the pod bay doors".to_string())
        );
        assert_eq!(parse_text(br#"{"text": "   "}"#), None);
        assert_eq!(parse_text(br#"{"error": "nope"}"#), None);
        assert_eq!(parse_text(b"not json"), None);
        assert_eq!(parse_text(br#"{"text": 7}"#), None);
    }

    #[test]
    fn split_response_handles_content_length_chunked_and_statuses() {
        let (status, _, body) =
            split_response(b"HTTP/1.1 200 OK\r\nContent-Length: 13\r\n\r\n{\"text\":\"hi\"}")
                .expect("split");
        assert_eq!(status, 200);
        assert_eq!(body, b"{\"text\":\"hi\"}");

        let (status, _, body) = split_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n6\r\n{\"text\r\n7\r\n\":\"ok\"}\r\n0\r\n\r\n",
        )
        .expect("chunked");
        assert_eq!(status, 200);
        assert_eq!(body, b"{\"text\":\"ok\"}");

        let (status, _, body) =
            split_response(b"HTTP/1.0 503 Service Unavailable\r\n\r\nbusy").expect("status");
        assert_eq!(status, 503);
        assert_eq!(body, b"busy");
        assert!(split_response(b"garbage").is_err());
        assert!(split_response(b"NOT HTTP\r\n\r\nx").is_err());
    }

    #[test]
    fn dechunk_handles_a_trailing_chunk_terminator_and_trailing_bytes() {
        // The terminal zero chunk closes the body; a trailing chunk (with or
        // without trailers after it) must not be parsed as another chunk.
        assert_eq!(
            dechunk(b"6\r\n{\"text\r\n7\r\n\":\"ok\"}\r\n0\r\n\r\n").expect("body"),
            b"{\"text\":\"ok\"}"
        );
        assert_eq!(
            dechunk(b"5\r\nhello\r\n0\r\nX-Trailer: 1\r\n\r\n").expect("trailer"),
            b"hello"
        );
        // A chunk that is not followed by its CRLF (truncated trailing chunk)
        // is an error, never a panic or an out-of-bounds slice.
        for truncated in [&b"5\r\nhello"[..], &b"5\r\nhello\r\n"[..], &b"5\r\nhel"[..]] {
            let error = dechunk(truncated).expect_err("truncated chunked body");
            assert!(matches!(error, SttError::Empty(_)), "{error:?}");
        }
    }

    #[test]
    fn dechunk_rejects_a_huge_chunk_size_without_panicking() {
        // Size overflows usize on 32-bit (and would panic on `pos + size`);
        // an oversized size must be a clean error, not a panic.
        for huge in [
            &b"ffffffffffffffff\r\nx"[..],
            &b"100000000000000000000\r\nx"[..],
        ] {
            let error = dechunk(huge).expect_err("huge chunk size");
            assert!(matches!(error, SttError::Empty(_)), "{error:?}");
        }
        // A chunk size that fits usize but exceeds the response cap is
        // refused before any allocation.
        let over = format!("{:x}\r\n", MAX_RESPONSE_BYTES + 1);
        let error = dechunk(over.as_bytes()).expect_err("over the cap");
        assert!(
            error.to_string().contains("too large"),
            "unexpected error: {error}"
        );
        // The cap also applies across several chunks that each fit.
        let half = MAX_RESPONSE_BYTES / 2 + 1;
        let chunk = format!("{:x}\r\n", half);
        let mut body = Vec::new();
        body.extend_from_slice(chunk.as_bytes());
        body.extend(std::iter::repeat_n(b'a', half));
        body.extend_from_slice(b"\r\n");
        body.extend_from_slice(chunk.as_bytes());
        let error = dechunk(&body).expect_err("over the cap");
        assert!(
            error.to_string().contains("too large"),
            "unexpected error: {error}"
        );
    }

    /// A one-shot stand-in STT server on loopback: records the request and
    /// answers `reply`.
    fn stub_server(reply: &'static [u8]) -> (u16, mpsc::Receiver<(String, String, Vec<u8>)>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("addr").port();
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut raw = Vec::new();
                let mut buffer = [0u8; 4096];
                let mut expected: Option<usize> = None;
                loop {
                    match stream.read(&mut buffer) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            raw.extend_from_slice(&buffer[..n]);
                            if expected.is_none()
                                && let Some(sep) = find(&raw, b"\r\n\r\n")
                            {
                                let head =
                                    String::from_utf8_lossy(&raw[..sep]).to_ascii_lowercase();
                                let length = head
                                    .lines()
                                    .find_map(|line| {
                                        line.strip_prefix("content-length:")
                                            .and_then(|v| v.trim().parse::<usize>().ok())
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
                let sep = find(&raw, b"\r\n\r\n").unwrap_or(raw.len());
                let head = String::from_utf8_lossy(&raw[..sep]).to_string();
                let body = raw[sep + 4..].to_vec();
                let _ = tx.send((head, String::from_utf8_lossy(&body).to_string(), body));
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    reply.len()
                );
                let _ = stream.write_all(response.as_bytes());
                let _ = stream.write_all(reply);
            }
        });
        (port, rx)
    }

    #[test]
    fn transcribe_posts_multipart_and_falls_back_to_the_next_endpoint() {
        // A dead first endpoint (nothing listening) falls through to the stub.
        let dead = TcpListener::bind("127.0.0.1:0").expect("bind");
        let dead_port = dead.local_addr().expect("addr").port();
        drop(dead);
        let (port, rx) = stub_server(br#"{"text":"open the pod bay doors"}"#);
        let wav = crate::audio::wav_bytes(&[0.1, -0.1, 0.2], 16_000);
        let endpoints = vec![
            format!("http://127.0.0.1:{dead_port}/v1/audio/transcriptions"),
            format!("http://127.0.0.1:{port}/v1/audio/transcriptions"),
        ];
        let transcript =
            transcribe(&wav, &endpoints, Some("ko"), Duration::from_secs(5)).expect("transcript");
        assert_eq!(transcript.text, "open the pod bay doors");
        assert_eq!(transcript.endpoint, endpoints[1]);
        let (head, text, body) = rx.recv_timeout(Duration::from_secs(5)).expect("request");
        assert!(
            head.starts_with("POST /v1/audio/transcriptions HTTP/1.1"),
            "{head}"
        );
        assert!(
            head.contains("Content-Type: multipart/form-data; boundary=----opendive"),
            "{head}"
        );
        assert!(
            head.contains(&format!("Content-Length: {}", body.len())),
            "{head}"
        );
        assert!(
            text.contains("name=\"model\"\r\n\r\nwhisper-small"),
            "{text}"
        );
        assert!(text.contains("name=\"language\"\r\n\r\nko"), "{text}");
        assert!(find(&body, &wav).is_some(), "the WAV travelled verbatim");
    }

    #[test]
    fn transcribe_reports_status_errors_and_empty_answers() {
        let (port, rx) = stub_server(b"no");
        let _ = rx;
        // The stub answers 200 with a non-JSON body -> Empty.
        let endpoint = format!("http://127.0.0.1:{port}/v1/audio/transcriptions");
        let error =
            transcribe(&[0u8; 4], &[endpoint], None, Duration::from_secs(5)).expect_err("empty");
        assert!(matches!(error, SttError::Empty(_)), "{error:?}");

        // A non-2xx answer becomes Status with a body snippet.
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("addr").port();
        thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                drain_request(&mut stream);
                let _ = stream.write_all(
                    b"HTTP/1.1 422 Unprocessable Entity\r\nContent-Length: 11\r\nConnection: close\r\n\r\nbad request",
                );
            }
        });
        let error = transcribe(
            &[0u8; 4],
            &[format!("http://127.0.0.1:{port}/v1/audio/transcriptions")],
            None,
            Duration::from_secs(5),
        )
        .expect_err("status");
        assert!(matches!(error, SttError::Status(422, _)), "{error:?}");
        assert!(error.to_string().contains("bad request"), "{error}");
    }

    #[test]
    fn transcribe_with_no_endpoints_is_an_error() {
        let error = transcribe(&[0u8; 4], &[], None, Duration::from_secs(1)).expect_err("none");
        assert!(matches!(error, SttError::Url(_)), "{error:?}");
    }
}
