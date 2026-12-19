import AVFoundation
import Foundation
import Speech

/// Why the on-device speech fallback refused or heard nothing.
enum OnDeviceSpeechError: Error, Equatable {
    /// macOS cannot recognize this language on this Mac (never sent to a server).
    case notOnDevice
    /// Speech Recognition permission is missing or was denied.
    case notAuthorized
    /// There was no audio to recognize.
    case noAudio
    /// The recognizer finished without hearing any words.
    case nothingHeard
    /// `cancel()` ended the request.
    case cancelled
}

/// Push to talk's last speech path: Apple's speech recognizer, on this Mac only.
///
/// The brain tries the configured speech-to-text first, then a speech model
/// downloaded on this computer (`audio/local_speech.py`). When neither can
/// transcribe (no key, voice kept local, model not ready, the service failed),
/// the app transcribes its own copy of the recording here.
/// `requiresOnDeviceRecognition` is always set, and a language macOS cannot
/// recognize on device is never sent to Apple's servers instead.
enum SpeechFallback {
    /// The paths in the order they are tried. The first two run in the brain.
    enum Path: String, CaseIterable {
        case configured, downloadedLocal, appleOnDevice, setUp
    }

    static let order: [Path] = [.configured, .downloadedLocal, .appleOnDevice, .setUp]

    /// Said once per session the first time Apple's speech is used.
    static let notice =
        "Using Apple's on-device speech until your speech setting works (Settings > Voice)."

    /// The most audio kept for the fallback: the brain's own cap (120 s at 24 kHz PCM16).
    static let maxBytes = 120 * 24_000 * 2

    /// The language to recognize: the one set in Settings > Voice, else the Mac's own.
    static func locale(voiceLanguage: String) -> Locale {
        let trimmed = voiceLanguage.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? Locale.current : Locale(identifier: trimmed)
    }

    /// The paths that can run right now, in order: the configured speech
    /// setting first, then a speech model downloaded on this computer, then
    /// Apple's recognizer when macOS can do this language on device and
    /// Speech Recognition is allowed, and always the setup hint last.
    static func availablePaths(
        configuredReady: Bool,
        localReady: Bool,
        onDeviceSupported: Bool,
        authorized: Bool
    ) -> [Path] {
        var paths: [Path] = []
        if configuredReady { paths.append(.configured) }
        if localReady { paths.append(.downloadedLocal) }
        if onDeviceSupported && authorized { paths.append(.appleOnDevice) }
        paths.append(.setUp)
        return paths
    }

    /// The next path to try after `failed` ones: nil when nothing is left.
    static func next(
        after failed: [Path],
        configuredReady: Bool,
        localReady: Bool,
        onDeviceSupported: Bool,
        authorized: Bool
    ) -> Path? {
        availablePaths(
            configuredReady: configuredReady, localReady: localReady,
            onDeviceSupported: onDeviceSupported, authorized: authorized
        ).first { !failed.contains($0) }
    }

    /// True when only the setup hint is left: every earlier path failed or
    /// could not run.
    static func needsSetup(
        after failed: [Path],
        configuredReady: Bool,
        localReady: Bool,
        onDeviceSupported: Bool,
        authorized: Bool
    ) -> Bool {
        next(
            after: failed, configuredReady: configuredReady, localReady: localReady,
            onDeviceSupported: onDeviceSupported, authorized: authorized
        ) == .setUp
    }
}

/// Says `SpeechFallback.notice` once per session: the first call returns the
/// notice, every later call nil.
struct OnDeviceNoticeGate {
    private(set) var said = false

    mutating func take() -> String? {
        guard !said else { return nil }
        said = true
        return SpeechFallback.notice
    }
}

/// `SFSpeechRecognizer` wrapped for the fallback: one utterance of recorded
/// mono PCM16 at a time, callbacks on `callbackQueue` (main by default), on
/// device only.
final class OnDeviceSpeech {
    typealias TranscriptHandler = (String) -> Void
    typealias Completion = (Result<String, Error>) -> Void

    /// Called on the callback queue with each transcript: partials when
    /// requested and, on success, the final text.
    var onTranscript: TranscriptHandler?

    /// Where `onTranscript` and `completion` run. Main by default (the app
    /// updates its overlay from them); callers that block the main thread
    /// (the `--stt` selftest) pass their own queue.
    private let callbackQueue: DispatchQueue

    /// - Parameter callbackQueue: queue for `onTranscript` / `completion`
    ///   (default `.main`).
    init(callbackQueue: DispatchQueue = .main) {
        self.callbackQueue = callbackQueue
    }

    private let lock = NSLock()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var completion: Completion?
    private var finished = true

    // MARK: - Authorization and capability

    /// The current Speech Recognition permission.
    static func authorizationStatus() -> SFSpeechRecognizerAuthorizationStatus {
        SFSpeechRecognizer.authorizationStatus()
    }

    /// Ask macOS for Speech Recognition permission (it asks once; afterwards
    /// the stored answer is returned). `completion` runs on `queue` (main by
    /// default).
    static func requestAuthorization(
        queue: DispatchQueue = .main,
        _ completion: @escaping (Bool) -> Void
    ) {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            queue.async { completion(true) }
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { status in
                queue.async { completion(status == .authorized) }
            }
        default:
            queue.async { completion(false) }
        }
    }

    /// Whether macOS can recognize `locale` on this Mac without the network.
    static func supportsOnDevice(_ locale: Locale) -> Bool {
        SFSpeechRecognizer(locale: locale)?.supportsOnDeviceRecognition ?? false
    }

    /// The request used for every utterance: on device, never a server.
    static func makeRequest(partialResults: Bool = false) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = partialResults
        return request
    }

    /// Little-endian mono PCM16 to a buffer the recognizer takes.
    static func buffer(_ pcm: Data, sampleRate: Double = 16_000) -> AVAudioPCMBuffer? {
        let frames = pcm.count / 2
        guard frames > 0,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true
              ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)
              ),
              let destination = buffer.int16ChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            for index in 0..<frames {
                destination[index] = Int16(
                    littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                )
            }
        }
        return buffer
    }

    // MARK: - Transcription

    /// Transcribe recorded mono PCM16 on this Mac. Refuses with `.notOnDevice`
    /// or `.notAuthorized` rather than using Apple's servers. `onTranscript`
    /// and `completion` run on the callback queue (main unless one was passed
    /// to `init`); `completion` fires exactly once.
    func transcribe(
        pcm: Data,
        sampleRate: Double = 16_000,
        locale: Locale = Locale.current,
        partialResults: Bool = false,
        onTranscript: TranscriptHandler? = nil,
        completion: @escaping Completion
    ) {
        cancel()
        guard let recognizer = SFSpeechRecognizer(locale: locale),
              recognizer.supportsOnDeviceRecognition
        else {
            deliver { completion(.failure(OnDeviceSpeechError.notOnDevice)) }
            return
        }
        guard Self.authorizationStatus() == .authorized else {
            deliver { completion(.failure(OnDeviceSpeechError.notAuthorized)) }
            return
        }
        guard let buffer = Self.buffer(pcm, sampleRate: sampleRate) else {
            deliver { completion(.failure(OnDeviceSpeechError.noAudio)) }
            return
        }
        let request = Self.makeRequest(partialResults: partialResults)
        lock.lock()
        self.recognizer = recognizer
        self.request = request
        self.completion = completion
        self.onTranscript = onTranscript
        finished = false
        lock.unlock()
        request.append(buffer)
        request.endAudio()
        let started = recognizer.recognitionTask(with: request) { [weak self] result, error in
            self?.handle(result: result, error: error)
        }
        lock.lock()
        if finished {
            // finish()/cancel() ran before the task came back: drop it.
            lock.unlock()
            started.cancel()
        } else {
            task = started
            lock.unlock()
        }
    }

    /// Stop the running request without a transcript. The cancelled utterance's
    /// completion receives `.failure(OnDeviceSpeechError.cancelled)`, once, on
    /// the callback queue. Safe to call when nothing is running.
    func cancel() {
        lock.lock()
        let wasRunning = !finished
        finished = true
        let pending = completion
        let runningTask = task
        let runningRequest = request
        completion = nil
        onTranscript = nil
        task = nil
        request = nil
        recognizer = nil
        lock.unlock()
        runningTask?.cancel()
        runningRequest?.endAudio()
        if wasRunning, let pending {
            deliver { pending(.failure(OnDeviceSpeechError.cancelled)) }
        }
    }

    // MARK: - Private

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        guard let result else { return }
        let text = result.bestTranscription.formattedString
        if result.isFinal {
            if text.isEmpty {
                finish(.failure(OnDeviceSpeechError.nothingHeard))
            } else {
                emit(text)
                finish(.success(text))
            }
        } else if !text.isEmpty {
            emit(text)
        }
    }

    private func emit(_ text: String) {
        lock.lock()
        let callback = onTranscript
        lock.unlock()
        guard let callback else { return }
        deliver { callback(text) }
    }

    private func finish(_ result: Result<String, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let pending = completion
        completion = nil
        onTranscript = nil
        task = nil
        request = nil
        recognizer = nil
        lock.unlock()
        guard let pending else { return }
        deliver { pending(result) }
    }

    private func deliver(_ block: @escaping () -> Void) {
        callbackQueue.async(execute: block)
    }
}
