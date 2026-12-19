//! Key names for the command grammar: canonical names, aliases and chord parsing.
//!
//! Only names live here. Key *codes* (name → virtual key) belong to the
//! executor, not to the pure core.

/// Every single-character key the grammar accepts, as one string.
const SINGLE: &str = "abcdefghijklmnopqrstuvwxyz0123456789=+-[]';\\,./`";

/// Named keys and modifiers, in canonical form.
const NAMED: &[&str] = &[
    "return",
    "tab",
    "space",
    "delete",
    "escape",
    "forwarddelete",
    "home",
    "end",
    "pageup",
    "pagedown",
    "left",
    "right",
    "up",
    "down",
    "help",
    "capslock",
    "f1",
    "f2",
    "f3",
    "f4",
    "f5",
    "f6",
    "f7",
    "f8",
    "f9",
    "f10",
    "f11",
    "f12",
    "volumeup",
    "volumedown",
    "mute",
    "cmd",
    "shift",
    "option",
    "control",
    "fn",
    "rightcmd",
    "rightshift",
    "rightoption",
    "rightcontrol",
];

/// Alias → canonical name, for the names models actually write.
const ALIASES: &[(&str, &str)] = &[
    ("command", "cmd"),
    ("meta", "cmd"),
    ("super", "cmd"),
    ("win", "cmd"),
    ("⌘", "cmd"),
    ("rightwin", "rightcmd"),
    ("rightalt", "rightoption"),
    ("rightctrl", "rightcontrol"),
    ("alt", "option"),
    ("opt", "option"),
    ("⌥", "option"),
    ("ctrl", "control"),
    ("ctl", "control"),
    ("⌃", "control"),
    ("⇧", "shift"),
    ("enter", "return"),
    ("ret", "return"),
    ("↩", "return"),
    ("esc", "escape"),
    ("backspace", "delete"),
    ("bksp", "delete"),
    ("del", "forwarddelete"),
    ("pgup", "pageup"),
    ("pgdn", "pagedown"),
    ("page_up", "pageup"),
    ("page_down", "pagedown"),
    ("arrowleft", "left"),
    ("arrowright", "right"),
    ("arrowup", "up"),
    ("arrowdown", "down"),
    ("spacebar", "space"),
    ("minus", "-"),
    ("equal", "="),
    ("equals", "="),
    ("comma", ","),
    ("period", "."),
    ("slash", "/"),
    ("backslash", "\\"),
    ("semicolon", ";"),
    ("quote", "'"),
    ("backtick", "`"),
    ("grave", "`"),
    ("plus", "+"),
];

/// Is this canonical name a modifier (a key that can be held as part of a chord)?
pub fn is_modifier(name: &str) -> bool {
    matches!(
        name,
        "shift"
            | "control"
            | "option"
            | "cmd"
            | "fn"
            | "rightshift"
            | "rightcontrol"
            | "rightoption"
            | "rightcmd"
    )
}

/// The canonical key name, or `None` when the name is not a key we know.
pub fn normalize_key(name: &str) -> Option<String> {
    let k = name.trim().to_lowercase();
    if k.is_empty() {
        return None;
    }
    let mapped = match ALIASES.iter().find(|(from, _)| *from == k) {
        Some((_, to)) => *to,
        None => k.as_str(),
    };
    if mapped.chars().count() == 1 && SINGLE.contains(mapped) {
        return Some(mapped.to_string());
    }
    if NAMED.contains(&mapped) {
        return Some(mapped.to_string());
    }
    None
}

/// `"cmd+shift+t"` → `["cmd", "shift", "t"]`; `None` if any key is unknown.
///
/// `"cmd++"` means cmd and `"+"` (a trailing `++` is the plus key).
pub fn parse_combo(combo: &str) -> Option<Vec<String>> {
    let text: String = combo.chars().filter(|c| !c.is_whitespace()).collect();
    if text.is_empty() || text == "+" {
        return None;
    }
    let (body, plus_tail) = match text.strip_suffix("++") {
        Some(body) => (body, true),
        None => (text.as_str(), false),
    };
    let mut keys = Vec::new();
    for part in body.split('+') {
        if part.is_empty() {
            return None;
        }
        keys.push(normalize_key(part)?);
    }
    if plus_tail {
        keys.push("+".to_string());
    }
    if keys.is_empty() { None } else { Some(keys) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aliases_resolve_to_canonical_names() {
        assert_eq!(normalize_key("Command").as_deref(), Some("cmd"));
        assert_eq!(normalize_key("esc").as_deref(), Some("escape"));
        assert_eq!(normalize_key("Enter").as_deref(), Some("return"));
        assert_eq!(normalize_key("⌘").as_deref(), Some("cmd"));
        assert_eq!(normalize_key("plus").as_deref(), Some("+"));
        assert_eq!(normalize_key("T").as_deref(), Some("t"));
        assert_eq!(normalize_key("nope"), None);
    }

    #[test]
    fn combos_keep_order_and_expand_the_plus_key() {
        assert_eq!(
            parse_combo("cmd+shift+t"),
            Some(vec!["cmd".into(), "shift".into(), "t".into()])
        );
        assert_eq!(parse_combo("cmd++"), Some(vec!["cmd".into(), "+".into()]));
        assert_eq!(parse_combo("cmd+"), None);
        assert_eq!(parse_combo("+"), None);
        assert_eq!(parse_combo("cmd bogus"), None);
    }

    #[test]
    fn modifiers_are_known() {
        assert!(is_modifier("cmd"));
        assert!(!is_modifier("return"));
    }
}
