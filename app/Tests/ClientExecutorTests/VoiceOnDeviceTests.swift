import Foundation
import XCTest

@testable import OpenDive

/// Offline tests for the push-to-talk speech fallback: the endpoint/Apple
/// on-device decision (`VoiceCapturePolicy`), the once-per-session notice,
/// WAV → PCM extraction and the on-device request/buffer builders. No
/// microphone, no speech recognition and no network are exercised.
final class VoiceOnDeviceTests: XCTestCase {
    private let local = "http://127.0.0.1:8001/v1/audio/transcriptions"
    private let whisper = "http://127.0.0.1:8014/v1/audio/transcriptions"
    private let cloud = "https://api.openai.com/v1/audio/transcriptions"
    private let customLocal = "http://localhost:9000/v1/audio/transcriptions"

    // MARK: Endpoint / fallback decision

    func testPlanKeepsTheExistingChainFirstAndAllowsAppleWithoutACloudEndpoint() {
        // Default setup: the two local servers first, Apple may catch a miss.
        XCTAssertEqual(
            VoiceCapturePolicy.plan(custom: nil, localOnly: false),
            VoiceCapturePolicy.Plan
                .init(endpoints: [local, whisper], onDeviceFallback: true))
        // A whitespace-only custom URL is not an endpoint.
        XCTAssertEqual(
            VoiceCapturePolicy.plan(custom: "   ", localOnly: false),
            VoiceCapturePolicy.Plan
                .init(endpoints: [local, whisper], onDeviceFallback: true))
        // Voice stays on this Mac with no custom URL: same local chain.
        XCTAssertEqual(
            VoiceCapturePolicy.plan(custom: "", localOnly: true),
            VoiceCapturePolicy.Plan
                .init(endpoints: [local, whisper], onDeviceFallback: true))
        // A loopback custom URL is not a cloud endpoint: kept first, Apple
        // remains allowed after it fails.
        XCTAssertEqual(
            VoiceCapturePolicy.plan(custom: customLocal, localOnly: false),
            VoiceCapturePolicy.Plan
                .init(endpoints: [customLocal, local, whisper], onDeviceFallback: true))
        XCTAssertEqual(
            VoiceCapturePolicy.plan(custom: customLocal, localOnly: true),
            VoiceCapturePolicy.Plan
                .init(endpoints: [customLocal, local, whisper], onDeviceFallback: true))
    }

    func testConfiguredCloudEndpointKeepsTheExistingPathWithoutAppleFallback() {
        // Cloud STT configured, voice not local: the cloud URL stays first
        // (the existing path) and Apple is not used behind the user's choice.
        XCTAssertEqual(
            VoiceCapturePolicy.plan(custom: cloud, localOnly: false),
            VoiceCapturePolicy.Plan
                .init(endpoints: [cloud, local, whisper], onDeviceFallback: false))
        // LAN host is not on this Mac either: treated like a cloud endpoint.
        let lan = "http://192.168.1.20:8001/v1/audio/transcriptions"
        XCTAssertEqual(
            VoiceCapturePolicy.plan(custom: lan, localOnly: false),
            VoiceCapturePolicy.Plan
                .init(endpoints: [lan, local, whisper], onDeviceFallback: false))
    }

    func testVoiceLocalDropsTheCloudEndpointAndThenAllowsApple() {
        // "Voice stays on this Mac" (or a picked local model): the cloud URL
        // is never tried, the local servers are, then Apple on-device.
        XCTAssertEqual(
            VoiceCapturePolicy.plan(custom: cloud, localOnly: true),
            VoiceCapturePolicy.Plan
                .init(endpoints: [local, whisper], onDeviceFallback: true))
    }

    func testCloudEndpointDetection() {
        XCTAssertFalse(VoiceCapturePolicy.isCloudEndpoint(nil))
        XCTAssertFalse(VoiceCapturePolicy.isCloudEndpoint(""))
        XCTAssertFalse(VoiceCapturePolicy.isCloudEndpoint("  \n "))
        XCTAssertFalse(
            VoiceCapturePolicy.isCloudEndpoint("http://127.0.0.1:8001/v1/audio/transcriptions"))
        XCTAssertFalse(VoiceCapturePolicy.isCloudEndpoint(customLocal))
        XCTAssertFalse(
            VoiceCapturePolicy.isCloudEndpoint("http://[::1]:8001/v1/audio/transcriptions"))
        XCTAssertTrue(VoiceCapturePolicy.isCloudEndpoint(cloud))
        XCTAssertTrue(
            VoiceCapturePolicy.isCloudEndpoint("http://192.168.1.20:8001/v1/audio/transcriptions"))
        // Anything not on this Mac (including an unparseable value) counts as
        // remote: the policy stays conservative.
        XCTAssertTrue(VoiceCapturePolicy.isCloudEndpoint("not a url"))
    }

    func testFallbackAfterEndpointsObeysPolicySupportAndPermission() {
        // No cloud endpoint, supported and authorized: Apple on-device runs.
        XCTAssertEqual(
            VoiceCapturePolicy.fallbackAfterEndpoints(
                custom: nil, localOnly: false, onDeviceSupported: true, authorized: true),
            .appleOnDevice)
        // A language macOS cannot recognize on device never goes to a server.
        XCTAssertEqual(
            VoiceCapturePolicy.fallbackAfterEndpoints(
                custom: nil, localOnly: false, onDeviceSupported: false, authorized: true),
            .none)
        // No Speech Recognition permission: nothing happens here.
        XCTAssertEqual(
            VoiceCapturePolicy.fallbackAfterEndpoints(
                custom: nil, localOnly: false, onDeviceSupported: true, authorized: false),
            .none)
        // Cloud STT configured without localOnly: keep the existing path.
        XCTAssertEqual(
            VoiceCapturePolicy.fallbackAfterEndpoints(
                custom: cloud, localOnly: false, onDeviceSupported: true, authorized: true),
            .none)
        // Voice local overrides the cloud URL (which is already dropped).
        XCTAssertEqual(
            VoiceCapturePolicy.fallbackAfterEndpoints(
                custom: cloud, localOnly: true, onDeviceSupported: true, authorized: true),
            .appleOnDevice)
        // A loopback custom endpoint without localOnly still allows Apple.
        XCTAssertEqual(
            VoiceCapturePolicy.fallbackAfterEndpoints(
                custom: customLocal, localOnly: false, onDeviceSupported: true, authorized: true),
            .appleOnDevice)
    }

    // MARK: Notice and locale

    func testOnDeviceNoticeIsSaidOncePerSession() {
        var gate = OnDeviceNoticeGate()
        XCTAssertEqual(gate.take(), SpeechFallback.notice)
        XCTAssertNil(gate.take())
        XCTAssertNil(gate.take())
        // A new session says it again.
        var nextSession = OnDeviceNoticeGate()
        XCTAssertEqual(nextSession.take(), SpeechFallback.notice)
        XCTAssertEqual(
            SpeechFallback.notice,
            "Using Apple's on-device speech until your speech setting works (Settings > Voice).")
    }

    func testLocaleComesFromVoiceLanguageElseTheMac() {
        XCTAssertEqual(SpeechFallback.locale(voiceLanguage: "ko").identifier, "ko")
        XCTAssertEqual(SpeechFallback.locale(voiceLanguage: " en ").identifier, "en")
        XCTAssertEqual(SpeechFallback.locale(voiceLanguage: ""), Locale.current)
        XCTAssertEqual(SpeechFallback.locale(voiceLanguage: "   "), Locale.current)
    }

    // MARK: On-device request and audio

    func testOnDeviceRequestIsAlwaysOnDevice() {
        let final = OnDeviceSpeech.makeRequest()
        XCTAssertTrue(final.requiresOnDeviceRecognition)
        XCTAssertFalse(final.shouldReportPartialResults)

        let partial = OnDeviceSpeech.makeRequest(partialResults: true)
        XCTAssertTrue(partial.requiresOnDeviceRecognition)
        XCTAssertTrue(partial.shouldReportPartialResults)
    }

    func testOnDeviceBufferConvertsLittleEndianPCM16() throws {
        // 1, -2, 300 in little-endian Int16.
        let pcm = Data([0x01, 0x00, 0xFE, 0xFF, 0x2C, 0x01])
        let buffer = try XCTUnwrap(OnDeviceSpeech.buffer(pcm))
        XCTAssertEqual(buffer.format.sampleRate, 16_000, accuracy: 0.0001)
        XCTAssertEqual(buffer.format.channelCount, 1)
        XCTAssertEqual(buffer.frameLength, 3)
        let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
        XCTAssertEqual([samples[0], samples[1], samples[2]], [1, -2, 300])

        // A different sample rate is applied to the buffer format.
        let other = try XCTUnwrap(OnDeviceSpeech.buffer(pcm, sampleRate: 24_000))
        XCTAssertEqual(other.format.sampleRate, 24_000, accuracy: 0.0001)
        // No audio: refused, not a zero-frame buffer.
        XCTAssertNil(OnDeviceSpeech.buffer(Data()))
        XCTAssertNil(OnDeviceSpeech.buffer(Data([0x01])))
    }

    func testPcm16FromWavExtractsTheDataChunk() throws {
        let samples: [Float] = [0, 0.5, -0.5, 1.0, -1.0]
        let wav = VoiceCapture.wavData(from: samples)
        let pcm = try XCTUnwrap(VoiceCapturePolicy.pcm16(fromWav: wav))
        XCTAssertEqual(pcm.count, samples.count * 2)
        let values: [Int16] = stride(from: 0, to: pcm.count, by: 2).map { index in
            let raw = UInt16(pcm[pcm.startIndex + index])
                | UInt16(pcm[pcm.startIndex + index + 1]) << 8
            return Int16(bitPattern: raw)
        }
        XCTAssertEqual(values, [0, 16383, -16383, 32767, -32767])

        // Not a WAV / no audio: nothing is handed to the recognizer.
        XCTAssertNil(VoiceCapturePolicy.pcm16(fromWav: Data()))
        XCTAssertNil(VoiceCapturePolicy.pcm16(fromWav: Data("not a wav file at all".utf8)))
        XCTAssertNil(
            VoiceCapturePolicy.pcm16(
                fromWav: Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVE".utf8)))
    }

    func testPcm16FromWavWalksPastOtherChunks() throws {
        var wav = Data("RIFF".utf8)
        wav.append(contentsOf: [0, 0, 0, 0])  // size (not read)
        wav.append(Data("WAVE".utf8))
        wav.append(Data("LIST".utf8))
        wav.append(contentsOf: [4, 0, 0, 0])  // 4-byte payload
        wav.append(Data("junk".utf8))
        wav.append(Data("data".utf8))
        wav.append(contentsOf: [4, 0, 0, 0])
        wav.append(Data([0x2C, 0x01, 0xFE, 0xFF]))  // 300, -2

        let pcm = try XCTUnwrap(VoiceCapturePolicy.pcm16(fromWav: wav))
        XCTAssertEqual([UInt8](pcm), [0x2C, 0x01, 0xFE, 0xFF])
    }

    // MARK: Usage description guard

    func testSpeechUsageDescriptionCheckFailsClosedWhenMissing() throws {
        let base = FileManager.default.temporaryDirectory
        let plistHeader = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" \
            "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            """
        func makeBundle(_ plist: String) throws -> Bundle {
            // A fresh path per bundle: CFBundle caches an Info.plist per path.
            let root = base.appendingPathComponent("VoiceOnDeviceTests-\(UUID().uuidString).bundle")
            let contents = root.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try plist.write(
                to: contents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            return try XCTUnwrap(Bundle(path: root.path))
        }

        let withoutKey = try makeBundle(plistHeader + "</dict></plist>")
        XCTAssertFalse(VoiceCapture.speechUsageDescriptionPresent(in: withoutKey))

        let withKey = try makeBundle(
            plistHeader
                + "<key>NSSpeechRecognitionUsageDescription</key><string>Test use.</string>"
                + "</dict></plist>")
        XCTAssertTrue(VoiceCapture.speechUsageDescriptionPresent(in: withKey))

        // An empty / whitespace description counts as missing.
        let blank = try makeBundle(
            plistHeader
                + "<key>NSSpeechRecognitionUsageDescription</key><string>   </string>"
                + "</dict></plist>")
        XCTAssertFalse(VoiceCapture.speechUsageDescriptionPresent(in: blank))
    }
}
