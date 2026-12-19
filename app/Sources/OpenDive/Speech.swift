import AVFoundation
import Foundation
import SpeechCore

/// Spoken replies (TTS): the reply path's front door.
///
/// It reads the Settings > Voice choices — engine (`opendive.voiceEngine`),
/// voice (`opendive.speechVoice`) and rate (`opendive.speechRate`) — and hands
/// the text to `SettingsVoiceSpeaker`: the on-device `AVSpeechSynthesizer`
/// voice (language picked by Hangul detection when no voice is pinned), or
/// OpenAI's streaming TTS when that engine is chosen and an OpenAI key is saved
/// (falling back to the on-device voice when there is no key or the request
/// fails).
final class SpeechSpeaker {
    /// Shared with `ContentView` (`@AppStorage`) and the `computer.commands` gate.
    static let speakRepliesKey = "opendive.speakReplies"
    static let voiceKey = "opendive.speechVoice"

    static let shared = SpeechSpeaker()

    /// The Settings > Voice choices a reply is spoken with.
    struct ReplySettings: Equatable {
        let engine: SpeechEngineKind
        let voice: String
        let rate: Double
    }

    init() {}

    /// Whether a reply is playing: the on-device voice or the streaming cloud
    /// playback.
    var isSpeaking: Bool { SettingsVoiceSpeaker.shared.isSpeaking }

    /// Speak `text`, cutting off a reply that is still playing: the newest
    /// reply wins. Empty text is ignored.
    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let settings = SpeechSpeaker.replySettings()
        SettingsVoiceSpeaker.shared.speak(
            trimmed,
            engine: settings.engine.rawValue,
            voice: settings.voice,
            rate: settings.rate)
    }

    /// Cut the current reply at once (talk key, Stop, Esc×2, new task, quit).
    func stop() {
        SettingsVoiceSpeaker.shared.stop()
    }

    /// The spoken-reply settings from `opendive.voiceEngine`,
    /// `opendive.speechVoice` and `opendive.speechRate`. A stored voice that
    /// belongs to the other engine is dropped so each engine uses its own
    /// default voice instead of a stale pick.
    static func replySettings(defaults: UserDefaults = .standard) -> ReplySettings {
        let engine = SettingsDefaults.voiceEngine(in: defaults)
        let stored = (defaults.string(forKey: voiceKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let voice: String
        switch engine {
        case .system:
            // A cloud voice name (alloy, nova, ...) is not a system voice id.
            voice = SpeechReplyVoices.cloudVoices.contains(stored) ? "" : stored
        case .openai:
            voice = SpeechReplyVoices.cloudVoices.contains(stored) ? stored : ""
        }
        return ReplySettings(
            engine: engine, voice: voice, rate: SettingsDefaults.speechRate(in: defaults))
    }

    /// The voice for `text`: the pinned voice when it is installed, else a
    /// Korean voice for Hangul text, else an English voice.
    static func voice(
        for text: String, defaults: UserDefaults = .standard
    ) -> AVSpeechSynthesisVoice? {
        let stored = (defaults.string(forKey: voiceKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stored.isEmpty, let pinned = AVSpeechSynthesisVoice(identifier: stored) {
            return pinned
        }
        let language = SpeechText.languageCode(for: text)  // "ko" | "en"
        let preferred = language == "ko" ? "ko-KR" : "en-US"
        let installed = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language == preferred || $0.language.hasPrefix(language + "-")
        }
        if let exact = installed.first(where: { $0.language == preferred }) { return exact }
        if let any = installed.first { return any }
        return AVSpeechSynthesisVoice(language: preferred)
    }
}
