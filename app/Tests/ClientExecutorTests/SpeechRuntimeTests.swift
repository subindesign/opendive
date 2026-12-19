import XCTest

@testable import OpenDive

/// Offline tests for the speech runtime wiring: the Settings > Voice choices
/// the reply path speaks with (engine / voice / rate), the push-to-talk STT
/// endpoint policy (`opendive.voiceLocal`), the microphone pick's fallback,
/// the local-voice flag in ConsentStore and the env passed to brain children.
/// No network, no audio device is opened and no speech is synthesised.
final class SpeechRuntimeTests: XCTestCase {
    private func scratchDefaults() -> UserDefaults {
        let suite = "ai.opendive.tests.speechruntime.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    // MARK: Spoken replies — SettingsVoiceSpeaker inputs

    func testReplySettingsReadEngineVoiceAndRate() {
        let defaults = scratchDefaults()
        let fresh = SpeechSpeaker.replySettings(defaults: defaults)
        XCTAssertEqual(fresh.engine, .system)
        XCTAssertEqual(fresh.voice, "")
        XCTAssertEqual(fresh.rate, 0.5, accuracy: 0.0001)

        defaults.set("openai", forKey: SettingsKeys.voiceEngine)
        defaults.set("nova", forKey: SettingsKeys.speechVoice)
        defaults.set(0.75, forKey: SettingsKeys.speechRate)
        let cloud = SpeechSpeaker.replySettings(defaults: defaults)
        XCTAssertEqual(cloud.engine, .openai)
        XCTAssertEqual(cloud.voice, "nova")
        XCTAssertEqual(cloud.rate, 0.75, accuracy: 0.0001)

        // Rate is clamped to 0...1 like the slider.
        defaults.set(2.0, forKey: SettingsKeys.speechRate)
        XCTAssertEqual(SpeechSpeaker.replySettings(defaults: defaults).rate, 1.0, accuracy: 0.0001)
        defaults.set(-1.0, forKey: SettingsKeys.speechRate)
        XCTAssertEqual(SpeechSpeaker.replySettings(defaults: defaults).rate, 0.0, accuracy: 0.0001)
    }

    func testReplySettingsDropAVoiceFromTheOtherEngine() {
        let defaults = scratchDefaults()
        // OpenAI engine keeps a cloud voice and drops a system voice id.
        defaults.set("openai", forKey: SettingsKeys.voiceEngine)
        defaults.set("com.apple.voice.compact.en-US.Samantha", forKey: SettingsKeys.speechVoice)
        XCTAssertEqual(SpeechSpeaker.replySettings(defaults: defaults).voice, "")
        defaults.set("shimmer", forKey: SettingsKeys.speechVoice)
        XCTAssertEqual(SpeechSpeaker.replySettings(defaults: defaults).voice, "shimmer")

        // System engine keeps an installed-voice id and drops a cloud voice name.
        defaults.set("system", forKey: SettingsKeys.voiceEngine)
        defaults.set("nova", forKey: SettingsKeys.speechVoice)
        XCTAssertEqual(SpeechSpeaker.replySettings(defaults: defaults).voice, "")
        defaults.set("com.apple.voice.compact.ko-KR.Yuna", forKey: SettingsKeys.speechVoice)
        XCTAssertEqual(
            SpeechSpeaker.replySettings(defaults: defaults).voice,
            "com.apple.voice.compact.ko-KR.Yuna")

        // An unknown engine value falls back to the on-device voice.
        defaults.set("bogus", forKey: SettingsKeys.voiceEngine)
        XCTAssertEqual(SpeechSpeaker.replySettings(defaults: defaults).engine, .system)
    }

    func testSettingsDefaultsReadExplicitStore() {
        let defaults = scratchDefaults()
        XCTAssertEqual(SettingsDefaults.voiceEngine(in: defaults), .system)
        XCTAssertEqual(SettingsDefaults.speechModel(in: defaults), "")
        XCTAssertFalse(SettingsDefaults.voiceLocal(in: defaults))

        defaults.set(" openai ", forKey: SettingsKeys.voiceEngine)
        defaults.set(" whisper:small ", forKey: SettingsKeys.speechModel)
        defaults.set(true, forKey: SettingsKeys.voiceLocal)
        XCTAssertEqual(SettingsDefaults.voiceEngine(in: defaults), .openai)
        XCTAssertEqual(SettingsDefaults.speechModel(in: defaults), "whisper:small")
        XCTAssertTrue(SettingsDefaults.voiceLocal(in: defaults))
    }

    // MARK: Push-to-talk STT endpoints (SET-16 voiceLocal)

    func testLoopbackDetection() {
        XCTAssertTrue(VoiceCapturePolicy.isLoopback("http://127.0.0.1:8001/v1/audio/transcriptions"))
        XCTAssertTrue(VoiceCapturePolicy.isLoopback("http://127.0.0.2:8014/v1/audio/transcriptions"))
        XCTAssertTrue(VoiceCapturePolicy.isLoopback("http://localhost:8001/v1/audio/transcriptions"))
        XCTAssertTrue(VoiceCapturePolicy.isLoopback("http://[::1]:8001/v1/audio/transcriptions"))
        XCTAssertFalse(VoiceCapturePolicy.isLoopback("https://api.openai.com/v1/audio/transcriptions"))
        XCTAssertFalse(VoiceCapturePolicy.isLoopback("http://192.168.1.20:8001/v1/audio/transcriptions"))
        XCTAssertFalse(VoiceCapturePolicy.isLoopback(""))
        XCTAssertFalse(VoiceCapturePolicy.isLoopback("not a url"))
    }

    func testLocalOnlyDropsACloudSTTEndpoint() {
        let cloud = "https://api.openai.com/v1/audio/transcriptions"
        let local = "http://127.0.0.1:8001/v1/audio/transcriptions"
        let whisper = "http://127.0.0.1:8014/v1/audio/transcriptions"

        // Voice stays local: the cloud custom URL is never tried.
        XCTAssertEqual(
            VoiceCapturePolicy.endpoints(custom: cloud, localOnly: true), [local, whisper])
        // A loopback custom URL is still allowed and goes first.
        let customLocal = "http://localhost:9000/v1/audio/transcriptions"
        XCTAssertEqual(
            VoiceCapturePolicy.endpoints(custom: customLocal, localOnly: true),
            [customLocal, local, whisper])
        // Default (not local-only): the custom URL is tried first.
        XCTAssertEqual(
            VoiceCapturePolicy.endpoints(custom: cloud, localOnly: false), [cloud, local, whisper])
        // No custom URL: just the local servers, no duplicates.
        XCTAssertEqual(VoiceCapturePolicy.endpoints(custom: nil, localOnly: false), [local, whisper])
        XCTAssertEqual(VoiceCapturePolicy.endpoints(custom: "  ", localOnly: true), [local, whisper])
        XCTAssertEqual(
            VoiceCapturePolicy.endpoints(custom: local, localOnly: true), [local, whisper])
    }

    func testLocalOnlyFollowsSwitchOrPickedModel() {
        let defaults = scratchDefaults()
        XCTAssertFalse(VoiceCapturePolicy.localOnly(defaults: defaults))
        defaults.set(true, forKey: SettingsKeys.voiceLocal)
        XCTAssertTrue(VoiceCapturePolicy.localOnly(defaults: defaults))
        defaults.set(false, forKey: SettingsKeys.voiceLocal)
        XCTAssertFalse(VoiceCapturePolicy.localOnly(defaults: defaults))
        defaults.set("parakeet:v3", forKey: SettingsKeys.speechModel)
        XCTAssertTrue(VoiceCapturePolicy.localOnly(defaults: defaults))
        defaults.set("   ", forKey: SettingsKeys.speechModel)
        XCTAssertFalse(VoiceCapturePolicy.localOnly(defaults: defaults))
    }

    // MARK: Microphone pick (SET-15)

    func testMicrophoneDeviceResolvesOrFallsBackToSystemDefault() {
        let devices = [
            MicrophoneDevice(id: 1, uid: "built-in", name: "MacBook Microphone"),
            MicrophoneDevice(id: 2, uid: "usb", name: "Studio Mic"),
        ]
        XCTAssertNil(VoiceCapture.microphoneDevice(savedUID: "", devices: devices))
        XCTAssertEqual(VoiceCapture.microphoneDevice(savedUID: "usb", devices: devices)?.id, 2)
        XCTAssertNil(VoiceCapture.microphoneDevice(savedUID: "gone", devices: devices))
    }

    // MARK: ConsentStore local-voice flag

    func testVoiceIsLocalCountsSwitchAndPickedModel() {
        let cloudSTT = "https://api.openai.com/v1/audio/transcriptions"
        let localSTT = "http://127.0.0.1:8001/v1/audio/transcriptions"
        let remoteLive = "gemini-live:gemini-4-live"

        // The switch alone keeps voice local even with a cloud STT URL set.
        XCTAssertTrue(
            ConsentStore.voiceIsLocal(
                voiceLocal: true, localModelPicked: false, liveProvider: remoteLive,
                liveOn: false, sttURL: cloudSTT))
        // A picked local speech model does the same.
        XCTAssertTrue(
            ConsentStore.voiceIsLocal(
                voiceLocal: false, localModelPicked: true, liveProvider: remoteLive,
                liveOn: false, sttURL: cloudSTT))
        // Neither: the disclosure rule decides.
        XCTAssertFalse(
            ConsentStore.voiceIsLocal(
                voiceLocal: false, localModelPicked: false, liveProvider: remoteLive,
                liveOn: false, sttURL: cloudSTT))
        XCTAssertTrue(
            ConsentStore.voiceIsLocal(
                voiceLocal: false, localModelPicked: false, liveProvider: remoteLive,
                liveOn: false, sttURL: localSTT))
        XCTAssertTrue(
            ConsentStore.voiceIsLocal(
                voiceLocal: false, localModelPicked: false, liveProvider: remoteLive,
                liveOn: false, sttURL: nil))
        // Live streaming to a cloud model sends voice off this Mac.
        XCTAssertFalse(
            ConsentStore.voiceIsLocal(
                voiceLocal: false, localModelPicked: false, liveProvider: remoteLive,
                liveOn: true, sttURL: nil))
        XCTAssertFalse(
            ConsentStore.voiceIsLocal(
                voiceLocal: true, localModelPicked: false, liveProvider: remoteLive,
                liveOn: true, sttURL: nil))
        // A live model that runs on this Mac still leaves voice here.
        XCTAssertTrue(
            ConsentStore.voiceIsLocal(
                voiceLocal: true, localModelPicked: false, liveProvider: "fake:script",
                liveOn: true, sttURL: nil))
    }

    // MARK: Brain child environment

    func testSpeechEnvironmentCarriesPickedModelAndLanguage() {
        let defaults = scratchDefaults()
        XCTAssertTrue(BrainModel.speechEnvironment(defaults: defaults).isEmpty)

        defaults.set("parakeet:v3", forKey: SettingsKeys.speechModel)
        defaults.set(" ko ", forKey: SettingsKeys.sttLanguage)
        XCTAssertEqual(
            BrainModel.speechEnvironment(defaults: defaults),
            ["OPENDIVE_SPEECH_MODEL": "parakeet:v3", "OPENDIVE_SPEECH_LANGUAGE": "ko"])

        defaults.set("", forKey: SettingsKeys.speechModel)
        defaults.set("   ", forKey: SettingsKeys.sttLanguage)
        XCTAssertTrue(BrainModel.speechEnvironment(defaults: defaults).isEmpty)
    }
}
