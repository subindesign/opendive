import AVFoundation
import CoreGraphics
import HotkeyCore
import XCTest

@testable import OpenDive

/// Offline tests for the Settings > Voice parity logic (SET-15..SET-19,
/// SET-21..SET-25) and the SHR-4 open-command-box shortcut rules. No network,
/// no audio device is opened: the pure choices, copy, request builders and
/// rate mappings are pinned here; the views are exercised by `--shot`.
final class SettingsVoiceTests: XCTestCase {
    private func scratchDefaults() -> UserDefaults {
        let suite = "ai.opendive.tests.voice.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    // MARK: SET-15 microphone picker

    func testMicrophoneChoiceResolvesAndLabels() {
        let devices = [
            MicrophoneDevice(id: 1, uid: "built-in", name: "MacBook Microphone"),
            MicrophoneDevice(id: 2, uid: "usb", name: "Studio Mic"),
        ]
        XCTAssertNil(MicrophoneChoice.resolve(uid: nil, in: devices))
        XCTAssertNil(MicrophoneChoice.resolve(uid: "", in: devices))
        XCTAssertEqual(MicrophoneChoice.resolve(uid: "usb", in: devices)?.id, 2)
        XCTAssertNil(MicrophoneChoice.resolve(uid: "gone", in: devices))

        XCTAssertEqual(MicrophoneChoice.label(uid: nil, in: devices), "System default")
        XCTAssertEqual(MicrophoneChoice.label(uid: "usb", in: devices), "Studio Mic")
        XCTAssertEqual(MicrophoneChoice.label(uid: "gone", in: devices), "Not connected (system default)")
    }

    func testMicrophoneOptionsHaveDefaultDevicesAndDisconnectedFallback() {
        let devices = [
            MicrophoneDevice(id: 1, uid: "built-in", name: "MacBook Microphone"),
            MicrophoneDevice(id: 2, uid: "usb", name: "Studio Mic"),
        ]
        let plain = MicrophoneChoice.options(savedUID: "", devices: devices)
        XCTAssertEqual(plain.map(\.uid), ["", "built-in", "usb"])
        XCTAssertEqual(plain.first?.name, "System default")

        // A connected saved device is already a row: no fallback row.
        let connected = MicrophoneChoice.options(savedUID: "usb", devices: devices)
        XCTAssertEqual(connected.map(\.uid), ["", "built-in", "usb"])

        // A saved device that is unplugged stays visible as the fallback row.
        let unplugged = MicrophoneChoice.options(savedUID: "gone", devices: devices)
        XCTAssertEqual(unplugged.map(\.uid), ["", "built-in", "usb", "gone"])
        XCTAssertEqual(unplugged.last?.name, "Not connected (system default)")
    }

    func testVoiceFormatLineAndMicrophoneNote() {
        XCTAssertEqual(SettingsVoiceCopy.formatLine, "24 kHz mono, 40 ms chunks")
        XCTAssertTrue(SettingsVoiceCopy.microphoneNote.contains("falls back to the system default"))
    }

    // MARK: SET-16 / SET-17 / SET-18 copy

    func testVoiceStaysOnThisMacExplanation() {
        let text = SettingsVoiceCopy.voiceLocalExplanation
        XCTAssertTrue(text.contains(SettingsVoiceCopy.localSTTURL))
        XCTAssertTrue(text.contains("never sent to a cloud service"))
        XCTAssertTrue(text.contains("Live mode stays off"))
        XCTAssertEqual(SettingsVoiceCopy.localToggleTitle, "Voice stays on this Mac")
    }

    func testPickedLocalModelNoteNamesTheModel() {
        let note = SettingsVoiceCopy.pickedModelNote(name: "Parakeet v3")
        XCTAssertTrue(note.hasPrefix("Parakeet v3 is picked below, in Speech recognition."))
        XCTAssertTrue(note.contains("even with this switch off"))
    }

    func testLanguagePickerStartsWithDetectAutomatically() {
        XCTAssertEqual(SettingsVoiceCopy.languages.first?.code, "")
        XCTAssertEqual(SettingsVoiceCopy.languages.first?.name, "Detect automatically")
        XCTAssertTrue(SettingsVoiceCopy.languages.contains { $0.code == "en" && $0.name == "English" })
        XCTAssertTrue(SettingsVoiceCopy.languages.contains { $0.code == "ko" && $0.name == "Korean" })
        XCTAssertEqual(SettingsVoiceCopy.languages.count, 12)
    }

    func testSpeechModelNoteChangesWithSelection() {
        XCTAssertEqual(
            SettingsVoiceCopy.speechModelNote(selectedModel: ""),
            SettingsVoiceCopy.cloudSpeechNote)
        XCTAssertEqual(
            SettingsVoiceCopy.speechModelNote(selectedModel: "whisper:small"),
            SettingsVoiceCopy.localSpeechNote)
        XCTAssertTrue(SettingsVoiceCopy.cloudSpeechNote.contains("Download a model below"))
        XCTAssertTrue(SettingsVoiceCopy.localSpeechNote.contains("Live mode stays off"))
        XCTAssertEqual(SettingsVoiceCopy.modelTitle(name: "Whisper Small"), "Whisper Small (on this Mac)")
    }

    func testModelsUnavailableCopy() {
        XCTAssertTrue(SettingsVoiceCopy.noRuntime.contains("local-stt extra"))
        XCTAssertTrue(SettingsVoiceCopy.unsupported.contains("Python 3.12 or 3.13"))
    }

    // MARK: SET-21..SET-25 spoken replies

    func testEngineNoteMatchesEngineAndKeyPresence() {
        XCTAssertEqual(
            SettingsVoiceCopy.engineNote(engine: "system", openAIKeySaved: false),
            "Spoken on this Mac: no key, nothing leaves your computer. The talk keys or Esc stop it at once.")
        XCTAssertEqual(
            SettingsVoiceCopy.engineNote(engine: "system", openAIKeySaved: true),
            "Spoken on this Mac: no key, nothing leaves your computer. The talk keys or Esc stop it at once.")
        XCTAssertEqual(
            SettingsVoiceCopy.engineNote(engine: "openai", openAIKeySaved: true),
            "Each reply's text goes to OpenAI with your OpenAI key and plays as it streams. The talk keys or Esc stop it at once.")
        XCTAssertEqual(
            SettingsVoiceCopy.engineNote(engine: "openai", openAIKeySaved: false),
            "Needs an OpenAI key (Settings > Model). Until then replies are spoken on this Mac.")
    }

    func testSpeechEngineTitlesAndFallback() {
        XCTAssertEqual(SpeechEngineKind.allCases.map(\.rawValue), ["system", "openai"])
        XCTAssertEqual(SpeechEngineKind.system.title, "On this Mac")
        XCTAssertEqual(SpeechEngineKind.openai.title, "OpenAI (cloud)")
        XCTAssertEqual(
            OpenAISpeechRequest.resolvedEngine(selected: "openai", openAIKeySaved: true), .openai)
        XCTAssertEqual(
            OpenAISpeechRequest.resolvedEngine(selected: "openai", openAIKeySaved: false), .system)
        XCTAssertEqual(
            OpenAISpeechRequest.resolvedEngine(selected: "system", openAIKeySaved: true), .system)
        XCTAssertEqual(
            OpenAISpeechRequest.resolvedEngine(selected: "bogus", openAIKeySaved: true), .system)
    }

    func testVoiceOptionsPerEngine() {
        XCTAssertEqual(SpeechReplyVoices.cloudVoices.count, 9)
        XCTAssertTrue(SpeechReplyVoices.cloudVoices.contains("alloy"))
        let system = [
            (id: "voice.a", name: "Alpha (en-US)"),
            (id: "voice.b", name: "Beta (ko-KR)"),
        ]
        XCTAssertEqual(
            SpeechReplyVoices.resolvedVoice("voice.a", engine: .system, systemVoices: system),
            "voice.a")
        XCTAssertNil(
            SpeechReplyVoices.resolvedVoice("voice.a", engine: .openai, systemVoices: system))
        XCTAssertNil(SpeechReplyVoices.resolvedVoice("", engine: .system, systemVoices: system))
        XCTAssertEqual(SpeechReplyVoices.resolvedVoice("nova", engine: .openai), "nova")
        XCTAssertNil(SpeechReplyVoices.resolvedVoice("bogus", engine: .openai))

        let cloud = SpeechReplyVoices.options(engine: .openai)
        XCTAssertEqual(cloud.first?.id, "alloy")
        XCTAssertEqual(cloud.first?.title, "Alloy")
        let local = SpeechReplyVoices.options(engine: .system, systemVoices: system)
        XCTAssertEqual(local.map(\.id), ["voice.a", "voice.b"])
        XCTAssertEqual(local.first?.title, "Alpha (en-US)")
    }

    func testRateSliderMapsToLocalAndCloudScales() {
        XCTAssertEqual(
            SpeechRate.local(0), Float(AVSpeechUtteranceMinimumSpeechRate), accuracy: 0.0001)
        XCTAssertEqual(
            SpeechRate.local(0.5), Float(AVSpeechUtteranceDefaultSpeechRate), accuracy: 0.0001)
        XCTAssertEqual(
            SpeechRate.local(1), Float(AVSpeechUtteranceMaximumSpeechRate), accuracy: 0.0001)
        XCTAssertEqual(SpeechRate.local(-1), SpeechRate.local(0))
        XCTAssertEqual(SpeechRate.local(2), SpeechRate.local(1))

        XCTAssertEqual(SpeechRate.cloud(0.5), 1.0, accuracy: 0.0001)
        XCTAssertEqual(SpeechRate.cloud(0), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SpeechRate.cloud(1), 2.0, accuracy: 0.0001)
        XCTAssertEqual(SpeechRate.cloud(-3), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SpeechRate.cloud(3), 2.0, accuracy: 0.0001)
    }

    func testOpenAIRequestCarriesVoiceAndSpeed() throws {
        let request = try XCTUnwrap(
            OpenAISpeechRequest.request(key: " sk-test ", text: "Hello", voice: "nova", rate: 1.0))
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/audio/speech")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "gpt-4o-mini-tts")
        XCTAssertEqual(body["input"] as? String, "Hello")
        XCTAssertEqual(body["voice"] as? String, "nova")
        XCTAssertEqual(body["response_format"] as? String, "pcm")
        XCTAssertEqual((body["speed"] as? NSNumber)?.doubleValue ?? 0, 2.0, accuracy: 0.0001)

        // No key: no request (the caller falls back to the local voice).
        XCTAssertNil(OpenAISpeechRequest.request(key: "  ", text: "Hello", voice: "nova", rate: 0.5))
        // A voice the cloud does not know falls back to alloy.
        let fallback = try XCTUnwrap(
            OpenAISpeechRequest.request(key: "k", text: "Hi", voice: "bogus", rate: 0.5))
        let fallbackBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(fallback.httpBody)) as? [String: Any])
        XCTAssertEqual(fallbackBody["voice"] as? String, "alloy")
        XCTAssertEqual((fallbackBody["speed"] as? NSNumber)?.doubleValue ?? 0, 1.0, accuracy: 0.0001)
    }

    // MARK: Settings keys and defaults

    func testVoiceKeysAndDefaults() {
        XCTAssertEqual(SettingsKeys.microphoneUID, "opendive.microphoneUID")
        XCTAssertEqual(SettingsKeys.voiceLocal, "opendive.voiceLocal")
        XCTAssertEqual(SettingsKeys.speechModel, "opendive.speechModel")
        XCTAssertEqual(SettingsKeys.voiceEngine, "opendive.voiceEngine")
        XCTAssertEqual(SettingsKeys.speechRate, "opendive.speechRate")
        XCTAssertEqual(SettingsKeys.sttLanguage, "opendive.sttLanguage")
        XCTAssertEqual(SettingsKeys.speechVoice, "opendive.speechVoice")

        let defaults = scratchDefaults()
        XCTAssertFalse(SettingsDefaults.bool(SettingsKeys.voiceLocal, default: false, defaults: defaults))
        XCTAssertEqual(SettingsDefaults.speechRate(in: defaults), 0.5, accuracy: 0.0001)
        defaults.set(2.0, forKey: SettingsKeys.speechRate)
        XCTAssertEqual(SettingsDefaults.speechRate(in: defaults), 1.0, accuracy: 0.0001)
        defaults.set(-1.0, forKey: SettingsKeys.speechRate)
        XCTAssertEqual(SettingsDefaults.speechRate(in: defaults), 0.0, accuracy: 0.0001)
    }

    // MARK: SHR-4 Settings row

    func testOpenShortcutDefaultsToCommandShiftSpaceInItsOwnKeys() {
        XCTAssertEqual(ShortcutStore.openKeyCode, "opendive.openChordKeyCode")
        XCTAssertEqual(ShortcutStore.openModifiers, "opendive.openChordModifiers")
        XCTAssertEqual(ShortcutStore.defaultOpen?.symbol, "⇧⌘Space")
        XCTAssertEqual(ShortcutStore.defaultOpen?.keyCode, 49)
        // ⌘⇧Space itself is not a chord macOS owns, so it is a valid default.
        XCTAssertNil(HotkeySpec.conflict(for: ShortcutStore.defaultOpen!))
    }
}
