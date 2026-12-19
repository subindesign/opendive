//! The grammar's canonical key names → Windows virtual-key codes, and the
//! US-layout character map for `vk_for_char` (tests and the `exec`/`type`
//! helpers). The Windows input module posts these with `SendInput`.

/// Windows virtual-key codes used by the grammar's key names.
pub const VK_BACK: u16 = 0x08;
/// Tab.
pub const VK_TAB: u16 = 0x09;
/// Return / Enter.
pub const VK_RETURN: u16 = 0x0D;
/// Shift (generic).
pub const VK_SHIFT: u16 = 0x10;
/// Control (generic).
pub const VK_CONTROL: u16 = 0x11;
/// Alt / Option (generic).
pub const VK_MENU: u16 = 0x12;
/// Caps Lock.
pub const VK_CAPITAL: u16 = 0x14;
/// Escape.
pub const VK_ESCAPE: u16 = 0x1B;
/// Space.
pub const VK_SPACE: u16 = 0x20;
/// Page Up.
pub const VK_PRIOR: u16 = 0x21;
/// Page Down.
pub const VK_NEXT: u16 = 0x22;
/// End.
pub const VK_END: u16 = 0x23;
/// Home.
pub const VK_HOME: u16 = 0x24;
/// Left arrow.
pub const VK_LEFT: u16 = 0x25;
/// Up arrow.
pub const VK_UP: u16 = 0x26;
/// Right arrow.
pub const VK_RIGHT: u16 = 0x27;
/// Down arrow.
pub const VK_DOWN: u16 = 0x28;
/// Delete (forward delete).
pub const VK_DELETE: u16 = 0x2E;
/// Left Windows key (the grammar's `cmd`).
pub const VK_LWIN: u16 = 0x5B;
/// Right Windows key (`rightcmd`).
pub const VK_RWIN: u16 = 0x5C;
/// Volume mute.
pub const VK_VOLUME_MUTE: u16 = 0xAD;
/// Volume down.
pub const VK_VOLUME_DOWN: u16 = 0xAE;
/// Volume up.
pub const VK_VOLUME_UP: u16 = 0xAF;
/// Left Shift.
pub const VK_LSHIFT: u16 = 0xA0;
/// Right Shift.
pub const VK_RSHIFT: u16 = 0xA1;
/// Left Control.
pub const VK_LCONTROL: u16 = 0xA2;
/// Right Control.
pub const VK_RCONTROL: u16 = 0xA3;
/// Left Alt.
pub const VK_LMENU: u16 = 0xA4;
/// Right Alt.
pub const VK_RMENU: u16 = 0xA5;

/// Named keys (canonical grammar names) and their virtual-key codes.
const NAMED: &[(&str, u16)] = &[
    ("return", VK_RETURN),
    ("tab", VK_TAB),
    ("space", VK_SPACE),
    ("delete", VK_BACK), // the grammar's `delete` is BackSpace
    ("escape", VK_ESCAPE),
    ("forwarddelete", VK_DELETE),
    ("home", VK_HOME),
    ("end", VK_END),
    ("pageup", VK_PRIOR),
    ("pagedown", VK_NEXT),
    ("left", VK_LEFT),
    ("right", VK_RIGHT),
    ("up", VK_UP),
    ("down", VK_DOWN),
    ("capslock", VK_CAPITAL),
    ("f1", 0x70),
    ("f2", 0x71),
    ("f3", 0x72),
    ("f4", 0x73),
    ("f5", 0x74),
    ("f6", 0x75),
    ("f7", 0x76),
    ("f8", 0x77),
    ("f9", 0x78),
    ("f10", 0x79),
    ("f11", 0x7A),
    ("f12", 0x7B),
    ("volumeup", VK_VOLUME_UP),
    ("volumedown", VK_VOLUME_DOWN),
    ("mute", VK_VOLUME_MUTE),
    ("cmd", VK_LWIN),
    ("rightcmd", VK_RWIN),
    ("shift", VK_SHIFT),
    ("rightshift", VK_RSHIFT),
    ("option", VK_MENU),
    ("rightoption", VK_RMENU),
    ("control", VK_CONTROL),
    ("rightcontrol", VK_RCONTROL),
];

/// The virtual-key code for a canonical key name from `opendive-core::keys`
/// (`return`, `cmd`, `shift`, `f1`, `a`, `+`, …). `None` for names Windows
/// has no key for (`fn`, `help`).
pub fn vk(name: &str) -> Option<u16> {
    let name = name.trim().to_lowercase();
    if name.is_empty() {
        return None;
    }
    if name.chars().count() == 1 {
        let c = name.chars().next()?;
        return vk_for_char(c).map(|(vk, _)| vk);
    }
    NAMED
        .iter()
        .find(|(key, _)| *key == name)
        .map(|(_, code)| *code)
}

/// The virtual-key code and whether Shift is needed to type `c` on a US
/// keyboard layout. Printable ASCII only; `None` for anything else (the
/// Windows input layer sends arbitrary text with `KEYEVENTF_UNICODE`).
pub fn vk_for_char(c: char) -> Option<(u16, bool)> {
    let code = match c {
        'a'..='z' => (c as u16) - 32,
        'A'..='Z' => return Some((c as u16, true)),
        '0'..='9' => c as u16,
        ' ' => return Some((VK_SPACE, false)),
        '-' => 0xBD,
        '=' => 0xBB,
        '[' => 0xDB,
        ']' => 0xDD,
        '\\' => 0xDC,
        ';' => 0xBA,
        '\'' => 0xDE,
        ',' => 0xBC,
        '.' => 0xBE,
        '/' => 0xBF,
        '`' => 0xC0,
        _ => return shifted_char(c),
    };
    Some((code, false))
}

fn shifted_char(c: char) -> Option<(u16, bool)> {
    let code = match c {
        '!' => 0x31,
        '@' => 0x32,
        '#' => 0x33,
        '$' => 0x34,
        '%' => 0x35,
        '^' => 0x36,
        '&' => 0x37,
        '*' => 0x38,
        '(' => 0x39,
        ')' => 0x30,
        '_' => 0xBD,
        '+' => 0xBB,
        '{' => 0xDB,
        '}' => 0xDD,
        '|' => 0xDC,
        ':' => 0xBA,
        '"' => 0xDE,
        '<' => 0xBC,
        '>' => 0xBE,
        '?' => 0xBF,
        '~' => 0xC0,
        _ => return None,
    };
    Some((code, true))
}

/// True when the key needs `KEYEVENTF_EXTENDEDKEY` in `SendInput` (the
/// navigation cluster, right Ctrl/Alt, the Windows keys, Num Lock, Divide).
pub fn needs_extended(vk: u16) -> bool {
    matches!(
        vk,
        VK_PRIOR
            | VK_NEXT
            | VK_END
            | VK_HOME
            | VK_LEFT
            | VK_UP
            | VK_RIGHT
            | VK_DOWN
            | 0x2D // Insert
            | VK_DELETE
            | VK_LWIN
            | VK_RWIN
            | VK_RMENU
            | VK_RCONTROL
            | 0x6F // Divide
            | 0x90 // Num Lock
            | VK_VOLUME_MUTE
            | VK_VOLUME_DOWN
            | VK_VOLUME_UP
            | 0xB0 // Media Next Track
            | 0xB1 // Media Prev Track
            | 0xB2 // Media Stop
            | 0xB3 // Media Play/Pause
    )
}

/// A text's UTF-16 code units (`KEYEVENTF_UNICODE` sends one unit per key
/// event; a surrogate pair arrives as two).
pub fn utf16_units(text: &str) -> Vec<u16> {
    text.encode_utf16().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn named_keys_map_to_virtual_key_codes() {
        assert_eq!(vk("return"), Some(VK_RETURN));
        assert_eq!(vk("escape"), Some(VK_ESCAPE));
        assert_eq!(vk("cmd"), Some(VK_LWIN));
        assert_eq!(vk("shift"), Some(VK_SHIFT));
        assert_eq!(vk("option"), Some(VK_MENU));
        assert_eq!(vk("control"), Some(VK_CONTROL));
        assert_eq!(vk("delete"), Some(VK_BACK));
        assert_eq!(vk("forwarddelete"), Some(VK_DELETE));
        assert_eq!(vk("f12"), Some(0x7B));
        assert_eq!(vk("volumeup"), Some(VK_VOLUME_UP));
        assert_eq!(vk("a"), Some(0x41));
        assert_eq!(vk("+"), Some(0xBB));
        assert_eq!(vk("RETURN"), Some(VK_RETURN));
        assert_eq!(vk("fn"), None);
        assert_eq!(vk("nonsense"), None);
        assert_eq!(vk(""), None);
    }

    #[test]
    fn characters_carry_their_shift_flag() {
        assert_eq!(vk_for_char('a'), Some((0x41, false)));
        assert_eq!(vk_for_char('A'), Some((0x41, true)));
        assert_eq!(vk_for_char('1'), Some((0x31, false)));
        assert_eq!(vk_for_char('!'), Some((0x31, true)));
        assert_eq!(vk_for_char('+'), Some((0xBB, true)));
        assert_eq!(vk_for_char('='), Some((0xBB, false)));
        assert_eq!(vk_for_char(' '), Some((VK_SPACE, false)));
        assert_eq!(vk_for_char('\n'), None);
        assert_eq!(vk_for_char('é'), None);
    }

    #[test]
    fn navigation_keys_are_extended() {
        assert!(needs_extended(VK_LEFT));
        assert!(needs_extended(VK_DELETE));
        assert!(needs_extended(VK_LWIN));
        assert!(needs_extended(VK_RCONTROL));
        assert!(!needs_extended(0x41));
        assert!(!needs_extended(VK_RETURN));
    }

    #[test]
    fn text_becomes_utf16_units() {
        assert_eq!(utf16_units("hi"), vec![0x68, 0x69]);
        assert_eq!(utf16_units("가"), vec![0xAC00]);
        assert_eq!(utf16_units("😀").len(), 2, "a surrogate pair is two units");
    }
}
