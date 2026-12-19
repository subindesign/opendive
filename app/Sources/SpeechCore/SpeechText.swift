import Foundation

/// Pure text logic for spoken replies (TTS): which `computer.commands` lines
/// are spoken, what text they carry, and which language that text is in.
/// No AVFoundation and no audio here, so it can be tested offline.
public enum SpeechText {
    /// The verbs whose text is spoken aloud: `say "..."` and `done "..."`.
    public static let spokenVerbs: Set<String> = ["say", "done"]

    /// Longest spoken reply, in characters: a sentence or two, not a paragraph.
    public static let maxChars = 300

    /// The text to speak for one command line, or nil when the line is not a
    /// spoken reply (`click`, `type`, `press`, `scroll`, `wait`, ...), carries
    /// no text (a bare `done`, `""`), or is empty once trimmed.
    ///
    /// `say "..."` / `done "..."` are the canonical grammar lines from the
    /// Rust core; the escapes it writes (`\"`, `\'`, `\\`, `\n`, `\t`) are
    /// resolved the way its `unquote` does. A single-quoted or unquoted tail
    /// is accepted too, mirroring the core's parser.
    public static func extract(from line: String, maxChars: Int = SpeechText.maxChars) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let split = trimmed.firstIndex(where: { $0.isWhitespace }) else { return nil }
        let token = trimmed[..<split]
        let verb = (token.hasSuffix(":") ? token.dropLast() : token).lowercased()
        guard spokenVerbs.contains(verb) else { return nil }

        var rest = trimmed[split...].trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.hasPrefix(":") {
            rest = rest.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let first = rest.first else { return nil }

        var text: String
        if first == "\"" || first == "'" {
            guard rest.count >= 2, rest.last == first else { return nil }
            text = unescape(String(rest.dropFirst().dropLast()))
        } else {
            text = rest
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let limit = max(0, maxChars)
        if text.count > limit {
            text = String(text.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? nil : text
    }

    /// True when `text` contains Hangul (syllables, Jamo or compatibility
    /// Jamo) — the signal to speak Korean instead of English.
    public static func containsHangul(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0xAC00...0xD7A3, 0x1100...0x11FF, 0x3130...0x318F,
                0xA960...0xA97F, 0xD7B0...0xD7FF:
                return true
            default:
                return false
            }
        }
    }

    /// `ko` for Hangul text, `en` otherwise.
    public static func languageCode(for text: String) -> String {
        containsHangul(text) ? "ko" : "en"
    }

    /// Resolve the escapes `quote()` writes: `\n`, `\t`, `\"`, `\'`, `\\`.
    /// Any other `\x` (and a trailing `\`) is kept as-is.
    private static func unescape(_ inner: String) -> String {
        var out = String()
        out.reserveCapacity(inner.count)
        var iterator = inner.makeIterator()
        while let character = iterator.next() {
            guard character == "\\" else {
                out.append(character)
                continue
            }
            guard let next = iterator.next() else {
                out.append("\\")
                break
            }
            switch next {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "\"", "'", "\\": out.append(next)
            default:
                out.append("\\")
                out.append(next)
            }
        }
        return out
    }
}
