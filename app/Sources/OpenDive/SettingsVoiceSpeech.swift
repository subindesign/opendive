import AVFoundation
import Foundation

// MARK: - Reply engine settings (SET-21..SET-25)

/// SET-21: which voice reads spoken replies out loud.
enum SpeechEngineKind: String, CaseIterable, Identifiable {
    case system  // on-device, default
    case openai  // cloud, optional

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "On this Mac"
        case .openai: return "OpenAI (cloud)"
        }
    }
}

/// SET-22: the voices each engine offers.
enum SpeechReplyVoices {
    /// OpenAI TTS voices (api.openai.com/v1/audio/speech).
    static let cloudVoices = [
        "alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer",
    ]

    /// Installed macOS voices, sorted by language then name: (identifier, "Name (lang)").
    static func systemVoices() -> [(id: String, name: String)] {
        AVSpeechSynthesisVoice.speechVoices()
            .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
            .map { ($0.identifier, "\($0.name) (\($0.language))") }
    }

    /// The stored voice id when it belongs to `engine`; nil (default/automatic)
    /// when empty or from the other engine.
    static func resolvedVoice(
        _ stored: String, engine: SpeechEngineKind,
        systemVoices: [(id: String, name: String)]? = nil
    ) -> String? {
        let value = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        switch engine {
        case .system:
            let list = systemVoices ?? Self.systemVoices()
            return list.contains { $0.id == value } ? value : nil
        case .openai:
            return cloudVoices.contains(value) ? value : nil
        }
    }

    /// The picker rows for an engine: (id, title). "" is the default voice and
    /// has no row here — the view adds "Default" itself.
    static func options(
        engine: SpeechEngineKind, systemVoices: [(id: String, name: String)]? = nil
    ) -> [(id: String, title: String)] {
        switch engine {
        case .system:
            return (systemVoices ?? Self.systemVoices()).map { ($0.id, $0.name) }
        case .openai:
            return cloudVoices.map { ($0, $0.capitalized) }
        }
    }
}

/// SET-23: the 0…1 "Rate" slider in each engine's own scale.
enum SpeechRate {
    /// AVSpeechUtterance rate: 0 → minimum, 0.5 → default, 1 → maximum.
    static func local(_ value: Double) -> Float {
        let clamped = min(1, max(0, value))
        let lo = Double(AVSpeechUtteranceMinimumSpeechRate)
        let hi = Double(AVSpeechUtteranceMaximumSpeechRate)
        return Float(lo + (hi - lo) * clamped)
    }

    /// OpenAI TTS `speed`: 0.5 → 1x, 0 → 0.5x, 1 → 2x (the API takes 0.25…4).
    static func cloud(_ value: Double) -> Double {
        let clamped = min(1, max(0, value))
        return min(4, max(0.25, pow(2, (clamped - 0.5) * 2)))
    }
}

/// SET-21: the OpenAI speech request for one reply (pure, testable off-line).
enum OpenAISpeechRequest {
    static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!
    static let model = "gpt-4o-mini-tts"
    /// 100 ms of PCM16 at 24 kHz: the first chunk played, and each after it.
    static let chunkBytes = 4_800

    /// JSON body: model, input, voice (default alloy), speed from the rate
    /// slider, and raw PCM16 24 kHz mono so chunks play as they stream.
    static func body(text: String, voice: String?, rate: Double) -> Data? {
        let chosen =
            voice.flatMap { SpeechReplyVoices.cloudVoices.contains($0) ? $0 : nil } ?? "alloy"
        let payload: [String: Any] = [
            "model": model,
            "input": text,
            "voice": chosen,
            "speed": SpeechRate.cloud(rate),
            "response_format": "pcm",
        ]
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    static func request(
        key: String, text: String, voice: String?, rate: Double, url: URL = endpoint
    ) -> URLRequest? {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, let body = body(text: text, voice: voice, rate: rate) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    /// The engine that actually speaks: OpenAI only when it is selected and an
    /// OpenAI key is saved; otherwise the on-device voice (SET-21 fallback).
    static func resolvedEngine(selected: String, openAIKeySaved: Bool) -> SpeechEngineKind {
        guard selected == SpeechEngineKind.openai.rawValue, openAIKeySaved else { return .system }
        return .openai
    }
}

// MARK: - Playback

/// Speaks with the Settings > Voice choices: the on-device voice (chosen voice
/// + rate) or OpenAI's streaming TTS, falling back to the on-device voice when
/// the key is missing or the request fails. The Voice tab's "Test voice" uses
/// it directly; the reply path (`SpeechSpeaker`, Speech.swift) can delegate to
/// it so brain replies follow the same engine, voice and rate.
final class SettingsVoiceSpeaker {
    static let shared = SettingsVoiceSpeaker()

    /// Where the OpenAI key comes from (Keychain by default; injectable in tests).
    var openAIKey: () -> String? = { Keychain.get("OPENAI_API_KEY") }
    var log: (String) -> Void = { AppLog.log($0) }

    private let synthesizer = AVSpeechSynthesizer()
    private var generation = 0
    private var task: Task<Void, Never>?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var scheduledBuffers = 0
    private var streamEnded = false
    private var cloudPlaying = false
    private let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)

    var isSpeaking: Bool { synthesizer.isSpeaking || cloudPlaying }

    /// The sentence "Test voice" speaks: Korean for a Korean voice, else English.
    static func sample(voice: String) -> String {
        if let chosen = AVSpeechSynthesisVoice(identifier: voice),
            chosen.language.hasPrefix("ko")
        {
            return "안녕하세요. 오픈다이브입니다."
        }
        return "Hello, this is OpenDive."
    }

    /// Speak `text` with the current Settings choices, cutting off whatever was
    /// still playing. Empty text is ignored.
    func speak(
        _ text: String,
        engine rawEngine: String = SpeechEngineKind.system.rawValue,
        voice: String = "",
        rate: Double = 0.5
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onMain { [weak self] in
            guard let self else { return }
            self.generation += 1
            let token = self.generation
            self.task?.cancel()
            self.task = nil
            self.stopAudio()
            if self.synthesizer.isSpeaking {
                self.synthesizer.stopSpeaking(at: .immediate)
            }
            let key = self.openAIKey()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolved = OpenAISpeechRequest.resolvedEngine(
                selected: rawEngine, openAIKeySaved: !key.isEmpty)
            switch resolved {
            case .system:
                self.speakLocal(trimmed, voice: voice, rate: rate)
            case .openai:
                if !self.startCloud(trimmed, key: key, voice: voice, rate: rate, token: token) {
                    self.speakLocal(trimmed, voice: "", rate: rate)
                }
            }
        }
    }

    /// Cut the current reply at once.
    func stop() {
        onMain { [weak self] in
            guard let self else { return }
            self.generation += 1
            self.task?.cancel()
            self.task = nil
            self.stopAudio()
            if self.synthesizer.isSpeaking {
                self.synthesizer.stopSpeaking(at: .immediate)
            }
        }
    }

    // MARK: On-device

    private func speakLocal(_ text: String, voice: String, rate: Double) {
        let utterance = AVSpeechUtterance(string: text)
        if let id = SpeechReplyVoices.resolvedVoice(voice, engine: .system),
            let chosen = AVSpeechSynthesisVoice(identifier: id)
        {
            utterance.voice = chosen
        } else {
            utterance.voice = SpeechSpeaker.voice(for: text)
        }
        utterance.rate = SpeechRate.local(rate)
        synthesizer.speak(utterance)
    }

    // MARK: Cloud (OpenAI), streamed PCM

    private func startCloud(
        _ text: String, key: String, voice: String, rate: Double, token: Int
    ) -> Bool {
        guard let request = OpenAISpeechRequest.request(
            key: key, text: text, voice: voice, rate: rate),
            let format = pcmFormat
        else { return false }
        let audio = AVAudioEngine()
        let node = AVAudioPlayerNode()
        audio.attach(node)
        audio.connect(node, to: audio.mainMixerNode, format: format)
        do {
            try audio.start()
        } catch {
            log("openai speech: audio engine failed: \(error.localizedDescription)")
            return false
        }
        node.play()
        engine = audio
        player = node
        scheduledBuffers = 0
        streamEnded = false
        cloudPlaying = true
        task = Task { [weak self] in
            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    throw NSError(
                        domain: "OpenAISpeech", code: status,
                        userInfo: [
                            NSLocalizedDescriptionKey: "OpenAI speech returned HTTP \(status)"
                        ])
                }
                var pending = Data()
                for try await byte in bytes {
                    pending.append(byte)
                    if pending.count >= OpenAISpeechRequest.chunkBytes {
                        let chunk = pending
                        pending.removeAll(keepingCapacity: true)
                        await MainActor.run {
                            guard let self, self.isCurrent(token) else { return }
                            self.schedule(chunk, format: format, on: node, audio: audio, token: token)
                        }
                    }
                }
                if !pending.isEmpty {
                    let chunk = pending
                    await MainActor.run {
                        guard let self, self.isCurrent(token) else { return }
                        self.schedule(chunk, format: format, on: node, audio: audio, token: token)
                    }
                }
                await MainActor.run {
                    guard let self, self.isCurrent(token) else { return }
                    self.streamEnded = true
                    self.finishCloudIfDone(token: token)
                    self.task = nil
                }
            } catch {
                if error is CancellationError { return }
                await MainActor.run {
                    guard let self, self.isCurrent(token) else { return }
                    self.log(
                        "openai speech failed, speaking on this Mac: \(error.localizedDescription)")
                    self.stopAudio()
                    self.speakLocal(text, voice: "", rate: rate)
                }
            }
        }
        return true
    }

    private func schedule(
        _ data: Data, format: AVAudioFormat, on node: AVAudioPlayerNode, audio: AVAudioEngine,
        token: Int
    ) {
        let frames = data.count / 2
        guard frames > 0,
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        if let channel = buffer.int16ChannelData?[0] {
            data.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    memcpy(channel, base, frames * MemoryLayout<Int16>.size)
                }
            }
        }
        scheduledBuffers += 1
        node.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.isCurrent(token) else { return }
                self.scheduledBuffers -= 1
                self.finishCloudIfDone(token: token)
            }
        }
    }

    private func finishCloudIfDone(token: Int) {
        guard streamEnded, scheduledBuffers <= 0 else { return }
        cloudPlaying = false
        stopAudio()
    }

    private func stopAudio() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        scheduledBuffers = 0
        streamEnded = false
        cloudPlaying = false
    }

    private func isCurrent(_ token: Int) -> Bool { token == generation }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
