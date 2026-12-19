//! Which hosted services the screen, voice and task text go to, computed from
//! the run's configured provider (and speech-to-text endpoint / brain URL).
//!
//! The company table and the spec rules mirror `python/opendive/consent.py`
//! (`company`, `model_company`, `split_spec`, `is_loopback`, `remote_server`,
//! `planner_name`, `recipient`, `stt_recipient`), so the names the consent
//! screen shows are the names the brain server checks in
//! `session.create.consent_recipients`. A vendor the list does not know is
//! named by its own id rather than left out.

/// Named when the run does not say which provider it uses: the brain's own
/// configured provider may be a hosted service, so it is disclosed as unknown
/// (fail closed).
pub const UNKNOWN_PROVIDER: &str =
    "an unknown service (the brain's configured provider; pass --provider to name it)";

/// Specs that send nothing anywhere: the offline checks, the scripted fake,
/// the demo, and the speech models the brain runs itself.
const OFFLINE: &[&str] = &[
    "local",
    "heuristic",
    "none",
    "fake",
    "off",
    "demo",
    "whisper-local",
    "parakeet",
    "canary",
    "whisper",
];

/// The company that receives data for a vendor prefix; None when local or
/// unknown.
pub fn company(vendor: &str) -> Option<&'static str> {
    Some(match vendor.to_ascii_lowercase().as_str() {
        "openrouter" => "OpenRouter",
        "openai" | "openai-responses" | "openai-realtime" | "realtime" => "OpenAI",
        "chatgpt" | "codex" => "OpenAI", // ChatGPT plan: screenshots go to OpenAI via Codex CLI
        "anthropic" | "claude" => "Anthropic",
        "gemini" | "google" | "gemini-live" | "gemini-computer-use" => "Google",
        "deepseek" => "DeepSeek",
        "dashscope" | "qwen" => "Alibaba Cloud",
        "vercel" => "Vercel",
        "ollama-cloud" => "Ollama", // the hosted Ollama service at ollama.com
        "groq" => "Groq",
        _ => return None,
    })
}

/// The company behind a routed model id (`google/...` -> Google); None if
/// unknown.
pub fn model_company(model: &str) -> Option<&'static str> {
    let (prefix, _) = model.split_once('/')?;
    Some(match prefix.to_ascii_lowercase().as_str() {
        "google" => "Google",
        "openai" => "OpenAI",
        "anthropic" => "Anthropic",
        "meta-llama" | "meta" => "Meta",
        "mistralai" | "mistral" => "Mistral",
        "qwen" => "Alibaba Cloud",
        "x-ai" | "xai" => "xAI",
        "deepseek" => "DeepSeek",
        "moonshotai" => "Moonshot AI",
        "z-ai" => "Zhipu AI",
        "amazon" => "Amazon",
        "microsoft" => "Microsoft",
        "cohere" => "Cohere",
        _ => return None,
    })
}

/// Split `vendor:model` on the FIRST colon (model ids may contain colons);
/// the vendor is lowercased and both sides trimmed.
pub fn split_spec(spec: &str) -> (String, String) {
    let trimmed = spec.trim();
    match trimmed.split_once(':') {
        Some((vendor, rest)) => (vendor.trim().to_ascii_lowercase(), rest.trim().to_string()),
        None => (trimmed.to_ascii_lowercase(), String::new()),
    }
}

/// True for localhost and loopback addresses (127.0.0.0/8, ::1).
pub fn is_loopback(host: &str) -> bool {
    let h = host.trim().to_ascii_lowercase();
    let h = h.trim_matches(['[', ']']);
    if h == "localhost" || h == "::1" || h == "0:0:0:0:0:0:0:1" {
        return true;
    }
    let parts: Vec<&str> = h.split('.').collect();
    if parts.len() != 4 || parts[0] != "127" {
        return false;
    }
    parts
        .iter()
        .all(|part| part.parse::<u16>().is_ok_and(|n| n <= 255))
}

/// The host of `url` (scheme, credentials, port and IPv6 brackets dropped);
/// empty when the string has no authority (like Python's `urlsplit.hostname`).
fn url_host(url: &str) -> &str {
    let trimmed = url.trim();
    let rest = match trimmed.split_once("://") {
        Some((_, rest)) => rest,
        None => match trimmed.strip_prefix("//") {
            Some(rest) => rest,
            None => return "",
        },
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let authority = authority.rsplit_once('@').map_or(authority, |(_, a)| a);
    if let Some(v6) = authority.strip_prefix('[') {
        return v6.split(']').next().unwrap_or("");
    }
    authority.split(':').next().unwrap_or("")
}

fn self_hosted(vendor: &str) -> Option<&'static str> {
    Some(match vendor {
        "ollama" => "Ollama",
        "lmstudio" => "LM Studio",
        "vllm" => "vLLM",
        "openai-compatible" => "model",
        _ => return None,
    })
}

/// `the <label> server at <host>`; None for no address or a loopback one.
pub fn remote_server(base_url: Option<&str>, label: &str) -> Option<String> {
    let raw = base_url.unwrap_or("").trim();
    if raw.is_empty() {
        return None;
    }
    let host = url_host(raw);
    if host.is_empty() {
        return Some(format!("the {label} server at {raw}"));
    }
    if is_loopback(host) {
        None
    } else {
        Some(format!("the {label} server at {host}"))
    }
}

/// The planner's recipient: `OpenAI`, `OpenRouter (Google model)`; None when
/// it runs on this computer (offline spec, loopback / default self-hosted
/// server). A vendor this list does not know is named by its own id.
pub fn planner_name(provider: &str, base_url: Option<&str>) -> Option<String> {
    let spec = provider.trim();
    if spec.is_empty() {
        return None;
    }
    let (vendor, model) = split_spec(spec);
    if OFFLINE.contains(&vendor.as_str()) {
        return None;
    }
    if let Some(label) = self_hosted(&vendor) {
        return remote_server(base_url, label);
    }
    let name = match company(&vendor) {
        Some(name) => name.to_string(),
        None => vendor,
    };
    match model_company(&model) {
        Some(routed) if routed != name => Some(format!("{name} ({routed} model)")),
        _ => Some(name),
    }
}

/// Who a brain spec sends data to; None when it runs on this computer.
pub fn recipient(spec: &str, base_url: Option<&str>) -> Option<String> {
    let raw = spec.trim();
    if raw.is_empty() {
        return None;
    }
    let (vendor, rest) = split_spec(raw);
    if OFFLINE.contains(&vendor.as_str()) {
        return None;
    }
    if vendor == "structured" {
        return recipient(&rest, base_url);
    }
    if (vendor == "jev" || vendor == "typesafe")
        && rest.to_ascii_lowercase().starts_with("openrouter:")
    {
        return Some("OpenRouter".into());
    }
    if let Some(label) = self_hosted(&vendor) {
        return remote_server(base_url, label);
    }
    let name = match company(&vendor) {
        Some(name) => name.to_string(),
        None => vendor,
    };
    match model_company(&rest) {
        Some(routed) if routed != name => Some(format!("{name} ({routed} model)")),
        _ => Some(name),
    }
}

/// Who receives voice audio; None when speech becomes text on this computer.
pub fn stt_recipient(spec: &str) -> Option<String> {
    let raw = spec.trim();
    if raw.is_empty() {
        return None;
    }
    let lower = raw.to_ascii_lowercase();
    if lower.starts_with("openai-stt") {
        return Some("OpenAI".into());
    }
    if lower.starts_with("gemini-stt") {
        return Some("Google".into());
    }
    if lower.starts_with("deepseek-stt") {
        return Some("DeepSeek".into());
    }
    if OFFLINE.contains(&lower.as_str()) {
        return None;
    }
    let host = url_host(raw);
    if !host.is_empty() {
        return if is_loopback(host) {
            None
        } else {
            Some(format!("the speech-to-text server at {host}"))
        };
    }
    Some(format!("the speech-to-text server at {raw}"))
}

/// The brain itself, when `brain_url` is not on this computer: the screen
/// goes to that machine before any model sees it.
pub fn brain_recipient(brain_url: &str) -> Option<String> {
    let host = url_host(brain_url);
    (!host.is_empty() && !is_loopback(host)).then(|| format!("the brain at {host}"))
}

fn push_unique(out: &mut Vec<String>, name: Option<String>) {
    if let Some(name) = name
        && !out.contains(&name)
    {
        out.push(name);
    }
}

/// The services a run sends the screen, voice and task text to, in the order
/// planner, speech-to-text, brain, once each. Empty when everything stays on
/// this computer.
pub fn recipients(provider: Option<&str>, stt_url: Option<&str>, brain_url: &str) -> Vec<String> {
    let mut out = Vec::new();
    match provider.map(str::trim).filter(|spec| !spec.is_empty()) {
        Some(spec) => push_unique(&mut out, planner_name(spec, None)),
        None => push_unique(&mut out, Some(UNKNOWN_PROVIDER.to_string())),
    }
    push_unique(&mut out, stt_url.and_then(stt_recipient));
    push_unique(&mut out, brain_recipient(brain_url));
    out
}

/// Shown once the user said yes: what is shared, with whom, and how to stop.
pub fn sharing_line(what: &str, brain_url: &str) -> String {
    format!(
        "OpenDive is sharing {what} with the brain at {} until this run ends. \
         Press Esc twice to stop everything.",
        brain_url.trim()
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn company_table_covers_every_provider() {
        assert_eq!(company("openai"), Some("OpenAI"));
        assert_eq!(company("openai-realtime"), Some("OpenAI"));
        assert_eq!(company("chatgpt"), Some("OpenAI"));
        assert_eq!(company("codex"), Some("OpenAI"));
        assert_eq!(company("anthropic"), Some("Anthropic"));
        assert_eq!(company("gemini"), Some("Google"));
        assert_eq!(company("gemini-live"), Some("Google"));
        assert_eq!(company("gemini-computer-use"), Some("Google"));
        assert_eq!(company("openrouter"), Some("OpenRouter"));
        assert_eq!(company("deepseek"), Some("DeepSeek"));
        assert_eq!(company("ollama-cloud"), Some("Ollama"));
        assert_eq!(company("vercel"), Some("Vercel"));
        assert_eq!(company("qwen"), Some("Alibaba Cloud"));
        assert_eq!(company("groq"), Some("Groq"));
        // Local / offline vendors name nobody.
        for vendor in [
            "ollama", "lmstudio", "vllm", "fake", "local", "off", "someco",
        ] {
            assert_eq!(company(vendor), None, "{vendor}");
        }
    }

    #[test]
    fn model_company_reads_routed_ids() {
        assert_eq!(model_company("google/gemini-2.5-flash"), Some("Google"));
        assert_eq!(model_company("anthropic/claude-haiku-5"), Some("Anthropic"));
        assert_eq!(model_company("meta-llama/llama-4"), Some("Meta"));
        assert_eq!(model_company("qwen/qwen3"), Some("Alibaba Cloud"));
        assert_eq!(model_company("gpt-6-luna"), None);
        assert_eq!(model_company("someone-new/model"), None);
    }

    #[test]
    fn split_spec_splits_on_the_first_colon() {
        assert_eq!(
            split_spec("ollama-cloud:deepseek-v4.1-flash:1214"),
            (
                "ollama-cloud".to_string(),
                "deepseek-v4.1-flash:1214".to_string()
            )
        );
        assert_eq!(
            split_spec("OpenAI:gpt-6-luna"),
            ("openai".to_string(), "gpt-6-luna".to_string())
        );
        assert_eq!(split_spec("fake"), ("fake".to_string(), String::new()));
    }

    #[test]
    fn planner_name_for_every_provider() {
        assert_eq!(
            planner_name("openai:gpt-6-luna", None).as_deref(),
            Some("OpenAI")
        );
        assert_eq!(
            planner_name("anthropic:claude-sonnet-5", None).as_deref(),
            Some("Anthropic")
        );
        assert_eq!(
            planner_name("gemini:gemini-2.5-flash", None).as_deref(),
            Some("Google")
        );
        assert_eq!(
            planner_name("deepseek:deepseek-chat", None).as_deref(),
            Some("DeepSeek")
        );
        assert_eq!(
            planner_name("openrouter:google/gemini-2.5-flash", None).as_deref(),
            Some("OpenRouter (Google model)")
        );
        assert_eq!(
            planner_name("chatgpt:gpt-5", None).as_deref(),
            Some("OpenAI")
        );
        assert_eq!(
            planner_name("ollama-cloud:deepseek-v4.1-flash:1214", None).as_deref(),
            Some("Ollama")
        );
        assert_eq!(
            planner_name("qwen:qwen-omni-turbo", None).as_deref(),
            Some("Alibaba Cloud")
        );
        // Local servers stay on this Mac at their default / loopback address.
        assert_eq!(planner_name("ollama:qwen3-vl:4b-instruct", None), None);
        assert_eq!(planner_name("fake:script", None), None);
        assert_eq!(
            planner_name(
                "ollama:qwen3-vl:4b-instruct",
                Some("http://gpu-box.lan:11434/v1")
            )
            .as_deref(),
            Some("the Ollama server at gpu-box.lan")
        );
        assert_eq!(
            planner_name("lmstudio:x", Some("http://192.168.1.20:1234/v1")).as_deref(),
            Some("the LM Studio server at 192.168.1.20")
        );
        assert_eq!(
            planner_name("vllm:llama", Some("http://gpu-box.lan:8000/v1")).as_deref(),
            Some("the vLLM server at gpu-box.lan")
        );
        assert_eq!(
            planner_name("ollama:x", Some("http://127.0.0.1:11434/v1")),
            None
        );
        // Unknown vendors are named by id, never left out.
        assert_eq!(
            planner_name("someco:model", None).as_deref(),
            Some("someco")
        );
        assert_eq!(planner_name("", None), None);
    }

    #[test]
    fn recipient_specs_and_decider() {
        assert_eq!(
            recipient("openai:gpt-6-luna", None).as_deref(),
            Some("OpenAI")
        );
        assert_eq!(
            recipient("structured:openrouter:google/gemini-2.5-flash", None).as_deref(),
            Some("OpenRouter (Google model)")
        );
        assert_eq!(
            recipient("jev:openrouter:typesafe/jev-1.14", None).as_deref(),
            Some("OpenRouter")
        );
        assert_eq!(recipient("heuristic", None), None);
        assert_eq!(recipient("off", None), None);
        assert_eq!(recipient("someco:model", None).as_deref(), Some("someco"));
        assert_eq!(recipient("ollama:qwen3", None), None);
        assert_eq!(
            recipient("ollama:qwen3", Some("http://gpu-box.lan:11434/v1")).as_deref(),
            Some("the Ollama server at gpu-box.lan")
        );
        assert_eq!(
            recipient("nemotron", None).as_deref(),
            Some("nemotron"),
            "unknown here: named by id"
        );
    }

    #[test]
    fn speech_to_text_recipient_names_hosted_servers_only() {
        assert_eq!(stt_recipient(""), None);
        assert_eq!(
            stt_recipient("http://127.0.0.1:8001/v1/audio/transcriptions"),
            None
        );
        assert_eq!(
            stt_recipient("http://localhost:8014/v1/audio/transcriptions"),
            None
        );
        assert_eq!(stt_recipient("whisper-local"), None);
        assert_eq!(stt_recipient("openai-stt").as_deref(), Some("OpenAI"));
        assert_eq!(
            stt_recipient("openai-stt:whisper-1").as_deref(),
            Some("OpenAI")
        );
        assert_eq!(stt_recipient("gemini-stt").as_deref(), Some("Google"));
        assert_eq!(stt_recipient("deepseek-stt").as_deref(), Some("DeepSeek"));
        assert_eq!(
            stt_recipient("https://stt.example.com/v1/audio/transcriptions").as_deref(),
            Some("the speech-to-text server at stt.example.com")
        );
    }

    #[test]
    fn recipients_assemble_planner_stt_and_remote_brain() {
        assert_eq!(
            recipients(
                Some("anthropic:claude-sonnet-5"),
                None,
                "ws://127.0.0.1:8765"
            ),
            ["Anthropic"]
        );
        assert_eq!(
            recipients(
                Some("openrouter:google/gemini-2.5-flash"),
                Some("https://stt.example.com/v1/audio/transcriptions"),
                "ws://gpu-box.lan:8765"
            ),
            [
                "OpenRouter (Google model)",
                "the speech-to-text server at stt.example.com",
                "the brain at gpu-box.lan"
            ]
        );
        // No --provider: the brain's configured provider is unknown, so it is
        // named rather than assumed local (fail closed).
        assert_eq!(
            recipients(None, None, "ws://127.0.0.1:8765"),
            [UNKNOWN_PROVIDER]
        );
        assert!(
            recipients(Some("fake:script"), None, "ws://localhost:8765").is_empty(),
            "offline runs name nobody"
        );
        assert!(
            recipients(
                Some("ollama:qwen3"),
                Some("http://127.0.0.1:8001/v1/audio/transcriptions"),
                "ws://127.0.0.1:8765"
            )
            .is_empty(),
            "loopback self-hosted servers stay on this computer"
        );
        assert_eq!(
            recipients(
                Some("openai:gpt-6-luna"),
                Some("openai-stt"),
                "ws://127.0.0.1:8765"
            ),
            ["OpenAI"],
            "one company once"
        );
    }

    #[test]
    fn a_brain_on_another_machine_is_a_recipient() {
        assert_eq!(
            brain_recipient("ws://gpu-box.lan:8765/v1/session").as_deref(),
            Some("the brain at gpu-box.lan")
        );
        assert_eq!(brain_recipient("ws://127.0.0.1:8765/v1/session"), None);
        assert_eq!(brain_recipient("ws://[::1]:8765/v1/session"), None);
        assert_eq!(brain_recipient("ws://localhost:8765/v1/session"), None);
        assert_eq!(
            brain_recipient("wss://brain.example.ts.net:8765").as_deref(),
            Some("the brain at brain.example.ts.net")
        );
        assert_eq!(brain_recipient(""), None);
    }

    #[test]
    fn the_sharing_line_names_what_and_how_to_stop() {
        let line = sharing_line("your full screen", "ws://127.0.0.1:8765");
        assert!(line.contains("your full screen"), "{line}");
        assert!(line.contains("ws://127.0.0.1:8765"), "{line}");
        assert!(line.contains("Esc twice"), "{line}");
    }
}
