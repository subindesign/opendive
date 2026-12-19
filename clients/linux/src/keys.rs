//! The grammar's canonical key names → X11 keysyms, and keysym → keycode
//! lookup over a keyboard mapping (for `type "..."`).

/// X11 keysym for a canonical key name from `opendive-core::keys`
/// (`return`, `cmd`, `shift`, `f1`, `a`, `+`, …). `None` for names X11 has
/// no key for (`fn`).
pub fn keysym(name: &str) -> Option<u32> {
    let name = name.trim().to_lowercase();
    if name.is_empty() {
        return None;
    }
    if name.chars().count() == 1 {
        let c = name.chars().next()?;
        return single_keysym(c);
    }
    NAMED
        .iter()
        .find(|(key, _)| *key == name)
        .map(|(_, sym)| *sym)
}

/// X11 keysym for one character of typed text: printable ASCII as its own
/// code point, newline = Return, tab = Tab. Anything else is `None`.
pub fn text_keysym(c: char) -> Option<u32> {
    match c {
        '\n' => Some(0xff0d),
        '\t' => Some(0xff09),
        c if (' '..='~').contains(&c) => Some(c as u32),
        _ => None,
    }
}

fn single_keysym(c: char) -> Option<u32> {
    if (' '..='~').contains(&c) {
        Some(c as u32)
    } else {
        None
    }
}

/// Named keys (canonical grammar names) and their X11 keysyms.
const NAMED: &[(&str, u32)] = &[
    ("return", 0xff0d),
    ("tab", 0xff09),
    ("space", 0x0020),
    ("delete", 0xff08), // the grammar's `delete` is BackSpace
    ("escape", 0xff1b),
    ("forwarddelete", 0xffff),
    ("home", 0xff50),
    ("end", 0xff57),
    ("pageup", 0xff55),
    ("pagedown", 0xff56),
    ("left", 0xff51),
    ("right", 0xff53),
    ("up", 0xff52),
    ("down", 0xff54),
    ("help", 0xff6a),
    ("capslock", 0xffe5),
    ("f1", 0xffbe),
    ("f2", 0xffbf),
    ("f3", 0xffc0),
    ("f4", 0xffc1),
    ("f5", 0xffc2),
    ("f6", 0xffc3),
    ("f7", 0xffc4),
    ("f8", 0xffc5),
    ("f9", 0xffc6),
    ("f10", 0xffc7),
    ("f11", 0xffc8),
    ("f12", 0xffc9),
    ("volumeup", 0x1008_ff13),
    ("volumedown", 0x1008_ff11),
    ("mute", 0x1008_ff12),
    ("cmd", 0xffeb), // Super_L
    ("rightcmd", 0xffec),
    ("shift", 0xffe1),
    ("rightshift", 0xffe2),
    ("option", 0xffe9), // Alt_L
    ("rightoption", 0xffea),
    ("control", 0xffe3),
    ("rightcontrol", 0xffe4),
];

/// keysym → (keycode, needs shift), built from `GetKeyboardMapping`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Keymap {
    entries: Vec<(u32, u8, bool)>,
}

impl Keymap {
    /// Build a keymap from the raw `GetKeyboardMapping` reply: `min_keycode`
    /// plus a flat `keysyms` array of `per_keycode` columns per keycode.
    /// Columns past the second (AltGr, …) are ignored.
    pub fn from_mapping(min_keycode: u8, per_keycode: usize, keysyms: &[u32]) -> Self {
        let mut entries = Vec::new();
        if per_keycode == 0 {
            return Self { entries };
        }
        for (index, chunk) in keysyms.chunks(per_keycode).enumerate() {
            let keycode = usize::from(min_keycode) + index;
            if keycode > usize::from(u8::MAX) {
                break;
            }
            let keycode = keycode as u8;
            for (column, sym) in chunk.iter().enumerate() {
                if *sym == 0 || column > 1 {
                    continue;
                }
                entries.push((*sym, keycode, column == 1));
            }
        }
        Self { entries }
    }

    /// The keycode and whether Shift is needed to type `sym`.
    pub fn lookup(&self, sym: u32) -> Option<(u8, bool)> {
        if let Some((_, keycode, _)) = self
            .entries
            .iter()
            .find(|(s, _, shift)| *s == sym && !*shift)
        {
            return Some((*keycode, false));
        }
        self.entries
            .iter()
            .find(|(s, _, _)| *s == sym)
            .map(|(_, keycode, shift)| (*keycode, *shift))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn named_keys_map_to_x11_keysyms() {
        assert_eq!(keysym("return"), Some(0xff0d));
        assert_eq!(keysym("escape"), Some(0xff1b));
        assert_eq!(keysym("cmd"), Some(0xffeb));
        assert_eq!(keysym("shift"), Some(0xffe1));
        assert_eq!(keysym("option"), Some(0xffe9));
        assert_eq!(keysym("control"), Some(0xffe3));
        assert_eq!(keysym("f12"), Some(0xffc9));
        assert_eq!(keysym("a"), Some(0x61));
        assert_eq!(keysym("+"), Some(0x2b));
        assert_eq!(keysym("RETURN"), Some(0xff0d));
        assert_eq!(keysym("fn"), None);
        assert_eq!(keysym("nonsense"), None);
    }

    #[test]
    fn text_keysyms_cover_ascii_and_whitespace() {
        assert_eq!(text_keysym('a'), Some(0x61));
        assert_eq!(text_keysym('!'), Some(0x21));
        assert_eq!(text_keysym('\n'), Some(0xff0d));
        assert_eq!(text_keysym('é'), None);
    }

    /// A 2-column US layout for a handful of keycodes.
    fn us_keymap() -> Keymap {
        // keycodes 8..=11: a/A, 1/!, minus/underscore, equal/plus
        let keysyms = [
            0x61, 0x41, // a A
            0x31, 0x21, // 1 !
            0x2d, 0x5f, // - _
            0x3d, 0x2b, // = +
        ];
        Keymap::from_mapping(8, 2, &keysyms)
    }

    #[test]
    fn lookup_prefers_unshifted_then_shifted() {
        let keymap = us_keymap();
        assert_eq!(keymap.lookup(0x61), Some((8, false)));
        assert_eq!(keymap.lookup(0x41), Some((8, true)));
        assert_eq!(keymap.lookup(0x31), Some((9, false)));
        assert_eq!(keymap.lookup(0x21), Some((9, true)));
        assert_eq!(keymap.lookup(0x2b), Some((11, true)));
        assert_eq!(keymap.lookup(0x99), None);
    }
}
