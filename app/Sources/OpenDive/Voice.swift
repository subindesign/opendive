import AVFoundation
import AudioToolbox
import DisclosureCore
import Foundation

/// Pure push-to-talk STT policy: which transcription endpoints may be tried
/// and whether Settings pins voice to this Mac (SET-16).
enum VoiceCapturePolicy {
    /// The local speech servers the app tries by default: Qwen3-ASR on 8001
    /// (better Korean), then whisper on 8014.
    static let localEndpoints = [
        "http://127.0.0.1:8001/v1/audio/transcriptions",
        "http://127.0.0.1:8014/v1/audio/transcriptions",
    ]

    /// True when `endpoint` points at this Mac (localhost or a loopback IP).
    /// Anything else — a cloud URL, a LAN host, an unparseable string — is
    /// not local.
    static func isLoopback(_ endpoint: String) -> Bool {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URL(string: trimmed)?.host, !host.isEmpty else { return false }
        return Disclosure.isLoopback(host: host)
    }

    /// The STT endpoints in the order they are tried. `custom`
    /// (`OPENDIVE_STT_URL`) comes first when allowed; with `localOnly` a
    /// custom endpoint that is not on this Mac is dropped, so push-to-talk
    /// never contacts a cloud STT service while voice stays local.
    static func endpoints(custom: String?, localOnly: Bool) -> [String] {
        var out: [String] = []
        let customTrimmed = (custom ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !customTrimmed.isEmpty, !localOnly || isLoopback(customTrimmed) {
            out.append(customTrimmed)
        }
        for fallback in localEndpoints where !out.contains(fallback) {
            out.append(fallback)
        }
        return out
    }

    /// True when Settings keeps voice on this Mac: the "Voice stays on this
    /// Mac" switch (`opendive.voiceLocal`) or a speech model picked to run
    /// here (`opendive.speechModel`).
    static func localOnly(defaults: UserDefaults = .standard) -> Bool {
        SettingsDefaults.voiceLocal(in: defaults) || !SettingsDefaults.speechModel(in: defaults).isEmpty
    }

    /// What push-to-talk uses after every STT endpoint failed.
    enum Fallback: Equatable {
        /// Apple's speech recognizer on this Mac, on device only.
        case appleOnDevice
        /// Nothing left: the recording stays untranscribed.
        case none
    }

    /// One push-to-talk transcription plan: the endpoints to try in order
    /// and whether Apple's on-device recognizer may catch a miss.
    struct Plan: Equatable {
        let endpoints: [String]
        let onDeviceFallback: Bool
    }

    /// True when `custom` names an endpoint that is not on this Mac: a cloud
    /// (or LAN) speech service configured through `OPENDIVE_STT_URL`.
    /// Anything unparseable counts here too (like `isLoopback`), so the
    /// fallback policy stays conservative.
    static func isCloudEndpoint(_ custom: String?) -> Bool {
        let trimmed = (custom ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !isLoopback(trimmed)
    }

    /// Apple's on-device speech may transcribe a recording the endpoints
    /// could not when voice stays on this Mac (`localOnly`: the switch or a
    /// picked local speech model, which already dropped a cloud custom URL)
    /// or when no cloud STT endpoint is configured at all. A configured cloud
    /// endpoint with `localOnly` off keeps the existing path: its failure is
    /// reported, not quietly switched to Apple's recognizer.
    static func allowsOnDeviceFallback(custom: String?, localOnly: Bool) -> Bool {
        localOnly || !isCloudEndpoint(custom)
    }

    /// The decision after every endpoint produced no text. Apple's speech
    /// runs only when the policy allows it, macOS can recognize the language
    /// on this Mac, and Speech Recognition is authorized; a language without
    /// on-device support is never sent to Apple's servers instead.
    static func fallbackAfterEndpoints(
        custom: String?,
        localOnly: Bool,
        onDeviceSupported: Bool,
        authorized: Bool
    ) -> Fallback {
        guard allowsOnDeviceFallback(custom: custom, localOnly: localOnly),
              onDeviceSupported, authorized
        else { return .none }
        return .appleOnDevice
    }

    /// The push-to-talk plan for these settings: the existing endpoint chain
    /// stays first, then Apple's on-device recognizer when the policy allows.
    static func plan(custom: String?, localOnly: Bool) -> Plan {
        Plan(
            endpoints: endpoints(custom: custom, localOnly: localOnly),
            onDeviceFallback: allowsOnDeviceFallback(custom: custom, localOnly: localOnly))
    }

    /// Raw mono PCM16 from a WAV file's `data` chunk (the app records 16 kHz
    /// mono PCM16). Nil when `wav` is not RIFF/WAVE or has no audio, so
    /// nothing is guessed at or handed to a recognizer as garbage.
    static func pcm16(fromWav wav: Data) -> Data? {
        let base = wav.startIndex
        guard wav.count >= 12 else { return nil }
        func ascii(_ offset: Int, _ length: Int) -> String? {
            let start = base + offset
            guard offset + length <= wav.count else { return nil }
            return String(bytes: wav[start..<(start + length)], encoding: .ascii)
        }
        func uint32(_ offset: Int) -> UInt32? {
            guard offset + 4 <= wav.count else { return nil }
            let i = base + offset
            return UInt32(wav[i]) | UInt32(wav[i + 1]) << 8 | UInt32(wav[i + 2]) << 16
                | UInt32(wav[i + 3]) << 24
        }
        guard ascii(0, 4) == "RIFF", ascii(8, 4) == "WAVE" else { return nil }
        var offset = 12
        while offset + 8 <= wav.count {
            guard let id = ascii(offset, 4), let declared = uint32(offset + 4) else { return nil }
            let payload = offset + 8
            let size = Int(declared)
            if id == "data" {
                let end = min(payload + size, wav.count)
                guard end > payload else { return nil }
                return wav.subdata(in: (base + payload)..<(base + end))
            }
            let next = payload + size + (size % 2)
            guard next > offset else { return nil }
            offset = next
        }
        return nil
    }
}

/// Records the microphone while the talk key is held and asks the local
/// STT servers (127.0.0.1:8001, then 8014) for a partial transcript every
/// ~0.6 s and a final one on release. When every configured endpoint fails
/// and the policy allows it, Apple's on-device speech (`OnDeviceSpeech`)
/// transcribes the recording instead — never a server.
final class VoiceCapture {
    var onPartial: ((String) -> Void)?
    /// Normalised microphone level 0...1 from the audio callback (overlay rings).
    var onLevel: ((Float) -> Void)?
    /// Called once per session, on the main queue, the first time Apple's
    /// on-device speech transcribes a recording: `SpeechFallback.notice`.
    var onNotice: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false
    )!
    private var samples: [Float] = []
    private var timer: Timer?
    private var inFlight = false
    private var running = false
    private let lock = NSLock()
    /// Apple's recognizer for the final recording (`--stt` uses it too).
    private static let onDeviceFinal = OnDeviceSpeech(
        callbackQueue: DispatchQueue.global(qos: .userInitiated))
    /// A separate recognizer for partial previews, so a late preview can
    /// never cancel the final transcription when the key is released.
    private static let onDevicePartial = OnDeviceSpeech(
        callbackQueue: DispatchQueue.global(qos: .userInitiated))
    private static let noticeLock = NSLock()
    private static var noticeGate = OnDeviceNoticeGate()

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { done(granted) }
        }
    }

    func start() throws {
        lock.lock()
        samples = []
        lock.unlock()
        VoiceCapture.onDevicePartial.cancel()
        let input = engine.inputNode
        // SET-15: open the microphone picked in Settings (opendive.microphoneUID)
        // before the tap's format is read; an unplugged pick falls back to the
        // system default.
        VoiceCapture.configureMicrophone(input)
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.append(buffer)
        }
        engine.prepare()
        try engine.start()
        running = true
        inFlight = false
        let t = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in self?.firePartial() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// SET-15: the input device to open for the saved UID: the connected
    /// device, else nil (system default). Pure; tests pin the fallback.
    static func microphoneDevice(
        savedUID: String, devices: [MicrophoneDevice]
    ) -> MicrophoneDevice? {
        MicrophoneChoice.resolve(uid: savedUID, in: devices)
    }

    /// Point the capture engine's input audio unit at the chosen Core Audio
    /// device (`kAudioOutputUnitProperty_CurrentDevice`). No saved device (or
    /// one that is not connected) leaves the system default in place.
    @discardableResult
    static func configureMicrophone(
        _ input: AVAudioInputNode,
        uid: String = SettingsDefaults.microphoneUID,
        devices: [MicrophoneDevice] = AudioInputDevices.all()
    ) -> Bool {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let device = microphoneDevice(savedUID: trimmed, devices: devices) else {
            if !trimmed.isEmpty {
                AppLog.log("mic: saved microphone not connected — using system default")
            }
            return false
        }
        guard let unit = input.audioUnit else {
            AppLog.log("mic: no input audio unit — using system default")
            return false
        }
        var deviceID = device.id
        let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            AppLog.log(
                "mic: could not select \(device.name) (OSStatus \(status)) — using system default")
            return false
        }
        AppLog.log("mic: \(device.name) (\(device.uid))")
        return true
    }

    func stop(_ completion: @escaping (String) -> Void) {
        guard running else {
            completion("")
            return
        }
        running = false
        timer?.invalidate()
        timer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        VoiceCapture.onDevicePartial.cancel()
        let data = snapshot()
        let level = VoiceCapture.rms(data)
        onLevel?(0)
        AppLog.log("voice stop: \(data.count) samples, rms \(String(format: "%.4f", level))")
        guard data.count > 4000, level >= VoiceCapture.silenceRMS else {
            completion("")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let wav = VoiceCapture.wavData(from: data)
            VoiceCapture.transcribe(
                wav,
                recognizer: VoiceCapture.onDeviceFinal,
                notice: { [weak self] text in self?.onNotice?(text) }
            ) { text in
                DispatchQueue.main.async { completion(text ?? "") }
            }
        }
    }

    /// Abort recording without transcribing (kill switch).
    func cancel() {
        guard running else { return }
        running = false
        timer?.invalidate()
        timer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        VoiceCapture.onDevicePartial.cancel()
        VoiceCapture.onDeviceFinal.cancel()
        lock.lock()
        samples = []
        lock.unlock()
        onLevel?(0)
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        guard let converter = AVAudioConverter(from: buffer.format, to: target) else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var error: NSError?
        var used = false
        let inputBlock: AVAudioConverterInputBlock = { _, status in
            if used {
                status.pointee = .noDataNow
                return nil
            }
            used = true
            status.pointee = .haveData
            return buffer
        }
        converter.convert(to: out, error: &error, withInputFrom: inputBlock)
        guard error == nil, let channel = out.floatChannelData?[0], out.frameLength > 0 else { return }
        let count = Int(out.frameLength)
        lock.lock()
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
        lock.unlock()
        // Voice level for the overlay's listening rings (audio thread → main).
        let level = VoiceCapture.level(rms: VoiceCapture.rms(Array(
            UnsafeBufferPointer(start: channel, count: count))))
        let callback = onLevel
        DispatchQueue.main.async { callback?(level) }
    }

    private func snapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    /// Root-mean-square level; whisper hallucinates on silence, so anything
    /// under this floor is treated as no speech.
    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return sqrt(sum / Float(samples.count))
    }

    static let silenceRMS: Float = 0.004

    /// Map a raw RMS to 0...1 for the listening rings: silence floor → 0,
    /// -45 dB → 0, -12 dB → 1 (log scale, so quiet speech still moves them).
    static func level(rms: Float) -> Float {
        guard rms > silenceRMS else { return 0 }
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 45) / 33))
    }

    private func firePartial() {
        guard running, !inFlight else { return }
        let data = snapshot()
        guard data.count > 8000 else { return }  // at least half a second of audio
        guard VoiceCapture.rms(data) >= VoiceCapture.silenceRMS else { return }
        inFlight = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let wav = VoiceCapture.wavData(from: data)
            VoiceCapture.transcribe(
                wav,
                recognizer: VoiceCapture.onDevicePartial,
                notice: { [weak self] text in self?.onNotice?(text) }
            ) { text in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.inFlight = false
                    if self.running, let text, !text.isEmpty { self.onPartial?(text) }
                }
            }
        }
    }

    /// 16 kHz mono 16-bit PCM WAV, in memory.
    static func wavData(from samples: [Float], sampleRate: Int = 16000) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        let dataSize = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(little(UInt32(36) + dataSize))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        data.append(little(UInt32(16)))
        data.append(little(UInt16(1)))  // PCM
        data.append(little(UInt16(1)))  // mono
        data.append(little(UInt32(sampleRate)))
        data.append(little(UInt32(sampleRate * 2)))
        data.append(little(UInt16(2)))
        data.append(little(UInt16(16)))
        data.append(contentsOf: Array("data".utf8))
        data.append(little(dataSize))
        var pcm = [Int16](repeating: 0, count: samples.count)
        for (index, sample) in samples.enumerated() {
            let clamped = max(-1.0, min(1.0, sample))
            pcm[index] = Int16(clamped * 32767.0)
        }
        pcm.withUnsafeBufferPointer { pointer in
            data.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(pointer.baseAddress!).assumingMemoryBound(to: UInt8.self),
                count: pointer.count * 2
            ))
        }
        return data
    }

    private static func little<T: FixedWidthInteger>(_ value: T) -> Data {
        var v = value.littleEndian
        return withUnsafeBytes(of: &v) { Data($0) }
    }

    /// Language code sent to the STT server (`ko`, `en`, …): the Settings
    /// field first, then `OPENDIVE_STT_LANGUAGE`.
    static var language: String? {
        if let override = languageOverride, !override.isEmpty { return override }
        let stored = UserDefaults.standard.string(forKey: "opendive.sttLanguage")?
            .trimmingCharacters(in: .whitespaces)
        if let stored, !stored.isEmpty { return stored }
        return AppEnv.value("OPENDIVE_STT_LANGUAGE")
    }

    /// `--stt-language <code>` on the command line (selftest runs).
    static var languageOverride: String?

    /// Where to send audio: OPENDIVE_STT_URL (env or ~/.opendive/.env) first,
    /// then the Qwen3-ASR server on 8001 (better Korean), then whisper on
    /// 8014. While "Voice stays on this Mac" is on (or a local speech model is
    /// picked) a custom endpoint is kept only when it is on this Mac, so a
    /// cloud STT URL is never contacted.
    static var candidateEndpoints: [String] {
        VoiceCapturePolicy.endpoints(
            custom: AppEnv.value("OPENDIVE_STT_URL"),
            localOnly: VoiceCapturePolicy.localOnly())
    }

    /// The push-to-talk transcription used by `--stt`: the STT endpoints in
    /// their existing order first, then — when the policy allows and none
    /// returned text — Apple's on-device recognizer (never a server).
    static func transcribe(_ wav: Data, completion: @escaping (String?) -> Void) {
        transcribe(wav, recognizer: onDeviceFinal, notice: nil, completion: completion)
    }

    /// The full transcription chain. `notice` runs once per session on the
    /// main queue with `SpeechFallback.notice` the first time Apple's speech
    /// actually transcribes a recording.
    private static func transcribe(
        _ wav: Data,
        recognizer: OnDeviceSpeech,
        notice: ((String) -> Void)?,
        completion: @escaping (String?) -> Void
    ) {
        let custom = AppEnv.value("OPENDIVE_STT_URL")
        let plan = VoiceCapturePolicy.plan(
            custom: custom, localOnly: VoiceCapturePolicy.localOnly())
        attempt(wav: wav, endpoints: plan.endpoints) { text in
            if let text {
                completion(text)
                return
            }
            guard plan.onDeviceFallback else {
                AppLog.log(
                    "stt: endpoints failed; Apple on-device fallback off (cloud endpoint configured)")
                completion(nil)
                return
            }
            transcribeOnDevice(
                wav: wav, recognizer: recognizer, notice: notice, completion: completion)
        }
    }

    /// `SpeechFallback.notice` the first time Apple's on-device speech
    /// transcribes something in this session, then nil.
    static func takeOnDeviceNotice() -> String? {
        noticeLock.lock()
        defer { noticeLock.unlock() }
        return noticeGate.take()
    }

    /// False when the app's Info.plist has no Speech Recognition usage
    /// description: macOS stops an app that asks without one, so the fallback
    /// fails closed (logged) instead of crashing.
    static func speechUsageDescriptionPresent(in bundle: Bundle = .main) -> Bool {
        let text =
            bundle.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") as? String
        return !(text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Apple's speech recognizer on this Mac for a recording the endpoint
    /// chain could not transcribe. Never contacts a server: `OnDeviceSpeech`
    /// sets `requiresOnDeviceRecognition` and refuses a language macOS cannot
    /// recognize on device. Asks Speech Recognition permission once when it
    /// is still undecided.
    private static func transcribeOnDevice(
        wav: Data,
        recognizer: OnDeviceSpeech,
        notice: ((String) -> Void)?,
        completion: @escaping (String?) -> Void
    ) {
        guard speechUsageDescriptionPresent() else {
            AppLog.log(
                "stt: Apple on-device skipped — NSSpeechRecognitionUsageDescription missing from Info.plist"
            )
            completion(nil)
            return
        }
        guard let pcm = VoiceCapturePolicy.pcm16(fromWav: wav), !pcm.isEmpty else {
            AppLog.log("stt: Apple on-device skipped — no audio in the recording")
            completion(nil)
            return
        }
        let locale = SpeechFallback.locale(voiceLanguage: VoiceCapture.language ?? "")
        guard OnDeviceSpeech.supportsOnDevice(locale) else {
            AppLog.log("stt: Apple on-device unavailable for \(locale.identifier)")
            completion(nil)
            return
        }
        let run = {
            // Keep the fallback bounded like the brain's own cap (120 s).
            let limit = SpeechFallback.maxBytes - (SpeechFallback.maxBytes % 2)
            let audio = pcm.count > limit ? Data(pcm.prefix(limit)) : pcm
            recognizer.transcribe(pcm: audio, sampleRate: 16_000, locale: locale) { result in
                switch result {
                case .success(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        completion(nil)
                        return
                    }
                    AppLog.log("stt: Apple on-device → \(trimmed.prefix(60))")
                    if let said = takeOnDeviceNotice() {
                        AppLog.log("stt: \(said)")
                        if let notice { DispatchQueue.main.async { notice(said) } }
                    }
                    completion(trimmed)
                case .failure(let error):
                    AppLog.log("stt: Apple on-device failed: \(error)")
                    completion(nil)
                }
            }
        }
        switch OnDeviceSpeech.authorizationStatus() {
        case .authorized:
            run()
        case .notDetermined:
            OnDeviceSpeech.requestAuthorization(
                queue: DispatchQueue.global(qos: .userInitiated)
            ) { granted in
                if granted {
                    run()
                } else {
                    AppLog.log("stt: Apple on-device not authorized")
                    completion(nil)
                }
            }
        default:
            AppLog.log("stt: Apple on-device not authorized")
            completion(nil)
        }
    }

    private static func attempt(
        wav: Data,
        endpoints: [String],
        completion: @escaping (String?) -> Void
    ) {
        guard let endpoint = endpoints.first else {
            completion(nil)
            return
        }
        let rest = Array(endpoints.dropFirst())
        guard let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else {
            // An unparseable custom endpoint must not stop the local defaults
            // or the on-device fallback from running.
            attempt(wav: wav, endpoints: rest, completion: completion)
            return
        }
        transcribeOnce(wav: wav, url: url) { text in
            if let text {
                completion(text)
            } else {
                attempt(wav: wav, endpoints: rest, completion: completion)
            }
        }
    }

    private static func transcribeOnce(
        wav: Data,
        url: URL,
        completion: @escaping (String?) -> Void
    ) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let boundary = "----opendive\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        let model = url.port == 8001 ? "qwen3-asr" : "whisper-small"
        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n\(model)\r\n".data(using: .utf8)!)
        if let language = VoiceCapture.language {
            body.append("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n\(language)\r\n".data(using: .utf8)!)
        }
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body
        URLSession.shared.dataTask(with: request) { data, _, _ in
            guard let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = object["text"] as? String
            else {
                completion(nil)
                return
            }
            AppLog.log("stt: \(url.port.map(String.init) ?? url.absoluteString) → \(text.prefix(60))")
            completion(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }.resume()
    }
}
