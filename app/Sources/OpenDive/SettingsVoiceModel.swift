import CoreAudio
import Foundation

// MARK: - Microphone (SET-15)

/// One audio input device as Core Audio lists it. Listing devices never opens
/// one (settings only stores the chosen UID).
struct MicrophoneDevice: Identifiable, Equatable {
    let id: UInt32  // AudioDeviceID
    let uid: String
    let name: String
}

/// SET-15: the microphone picker's options, resolution and labels.
enum MicrophoneChoice {
    static let systemDefaultLabel = "System default"
    static let disconnectedLabel = "Not connected (system default)"

    /// The device to open: the saved one when it is connected, else nil
    /// (system default).
    static func resolve(uid: String?, in devices: [MicrophoneDevice]) -> MicrophoneDevice? {
        guard let uid, !uid.isEmpty else { return nil }
        return devices.first { $0.uid == uid }
    }

    /// What the picker shows for the saved choice.
    static func label(uid: String?, in devices: [MicrophoneDevice]) -> String {
        guard let uid, !uid.isEmpty else { return systemDefaultLabel }
        return resolve(uid: uid, in: devices)?.name ?? disconnectedLabel
    }

    /// The picker rows: System default, every connected input, and — only when
    /// the saved device is unplugged — the "Not connected (system default)" row
    /// so the stored choice stays visible and the Picker's tag is valid.
    static func options(
        savedUID: String, devices: [MicrophoneDevice]
    ) -> [(uid: String, name: String)] {
        var out: [(uid: String, name: String)] = [("", systemDefaultLabel)]
        out += devices.map { ($0.uid, $0.name) }
        if !savedUID.isEmpty, resolve(uid: savedUID, in: devices) == nil {
            out.append((savedUID, disconnectedLabel))
        }
        return out
    }
}

/// SET-15: lists Core Audio input devices (and only input devices).
enum AudioInputDevices {
    static func all() -> [MicrophoneDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0
        else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        var out: [MicrophoneDevice] = []
        for id in ids where hasInput(id) {
            guard let uid = string(id, kAudioDevicePropertyDeviceUID),
                let name = string(id, kAudioDevicePropertyDeviceNameCFString)
            else { continue }
            out.append(MicrophoneDevice(id: id, uid: uid, name: name))
        }
        return out.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// True when the device has at least one input stream.
    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0
        else { return false }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else {
            return false
        }
        let list = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    private static func string(
        _ id: AudioDeviceID, _ selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        guard status == noErr, let cf = value?.takeRetainedValue() else { return nil }
        return cf as String
    }
}

// MARK: - Voice settings copy (SET-15..SET-19, SET-25)

/// Voice tab copy, collected here for testing.
enum SettingsVoiceCopy {
    // Microphone
    static let formatLine = "24 kHz mono, 40 ms chunks"
    static let microphoneNote =
        "The microphone opens while you hold the talk keys, and stays open while Live is on. "
        + "A chosen microphone that is unplugged falls back to the system default."

    // Voice stays on this Mac
    static let localToggleTitle = "Voice stays on this Mac"
    /// OpenDive's preferred local speech server (Qwen3-ASR on 8001, whisper on
    /// 8014 as fallback) — the same endpoint VoiceCapture tries first.
    static let localSTTURL = "http://127.0.0.1:8001/v1/audio/transcriptions"
    static let voiceLocalExplanation =
        "Your speech is turned into text by a speech server on this Mac (\(localSTTURL)), never "
        + "sent to a cloud service. The text of your request still goes to the model you picked. "
        + "Live mode stays off while this is on, because it streams your voice to its model."

    /// Shown when a local model is picked below: the model wins over the switch.
    static func pickedModelNote(name: String) -> String {
        "\(name) is picked below, in Speech recognition. Live mode stays off while it is, "
            + "even with this switch off."
    }

    // Language (SET-17)
    static let languages: [(code: String, name: String)] = [
        ("", "Detect automatically"), ("en", "English"), ("es", "Spanish"), ("fr", "French"),
        ("de", "German"), ("pt", "Portuguese (Brazil)"), ("ar", "Arabic"), ("hi", "Hindi"),
        ("zh", "Chinese"), ("ja", "Japanese"), ("ko", "Korean"), ("ru", "Russian"),
    ]
    static let languageNote =
        "The language you speak. It goes to speech to text and tells the model how to read your "
        + "request. Applies to push to talk and the live session."

    // Understand speech with (SET-18)
    static let cloudSpeechNote =
        "Your voice goes to a cloud service. Download a model below (from Hugging Face) to "
        + "transcribe on this Mac instead, with no key."
    static let localSpeechNote =
        "Used for the talk keys. Your voice stays on this Mac; the text of what you say still goes "
        + "to your model. Live mode stays off while a model here is in use, because it streams "
        + "your voice to its model."

    static func speechModelNote(selectedModel: String) -> String {
        selectedModel.isEmpty ? cloudSpeechNote : localSpeechNote
    }

    /// The picker row for a local model: "<name> (on this Mac)".
    static func modelTitle(name: String) -> String { "\(name) (on this Mac)" }

    // Models on this Mac (SET-19)
    static let loadingModels = "Looking for on-device speech models…"
    static let noRuntime =
        "On-device speech is not part of this install: the local-stt extra (onnx-asr, onnxruntime, "
        + "numpy) is missing. You can still use the cloud."
    static let unsupported =
        "On-device speech needs Python 3.12 or 3.13 in this brain. You can still use the cloud."

    // Spoken replies (SET-25)
    static let speakRepliesDetail =
        "Off by default. Answers are always written on screen; this reads them out loud too."
    static func engineNote(engine: String, openAIKeySaved: Bool) -> String {
        if engine != SpeechEngineKind.openai.rawValue {
            return "Spoken on this Mac: no key, nothing leaves your computer. The talk keys or Esc "
                + "stop it at once."
        }
        return openAIKeySaved
            ? "Each reply's text goes to OpenAI with your OpenAI key and plays as it streams. The "
                + "talk keys or Esc stop it at once."
            : "Needs an OpenAI key (Settings > Model). Until then replies are spoken on this Mac."
    }
}
