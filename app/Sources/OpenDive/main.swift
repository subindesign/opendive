import AppKit
import Foundation

// Selftest: `OpenDive --stt file.wav` transcribes the WAV through VoiceCapture
// (the same path the microphone uses) and prints the text.
let arguments = CommandLine.arguments

// `--exclude-app <bundle id>`: leave an app out of every streamed frame (same
// as OPENDIVE_EXCLUDE_APP); `--stt-language <code>` overrides the STT language
// (same as the Settings field / OPENDIVE_STT_LANGUAGE).
if let index = arguments.firstIndex(of: "--exclude-app"), index + 1 < arguments.count {
    CaptureConfig.excludeApp = arguments[index + 1]
}
if let index = arguments.firstIndex(of: "--stt-language"), index + 1 < arguments.count {
    VoiceCapture.languageOverride = arguments[index + 1]
}
// `--brain-url wss://host:8765` / `--brain-token T`: drive a remote brain instead
// of starting a local `opendive serve` (same as OPENDIVE_BRAIN_URL/TOKEN).
if let index = arguments.firstIndex(of: "--brain-url"), index + 1 < arguments.count {
    BrainModel.remoteBrainURL = BrainModel.sessionURL(arguments[index + 1])
}
if let index = arguments.firstIndex(of: "--brain-token"), index + 1 < arguments.count {
    BrainModel.remoteBrainToken = arguments[index + 1]
}

if arguments.count >= 3, arguments[1] == "--brainurltest" {
    // Prints the WebSocket URL the app would dial for `--brain-url`: the
    // session path is added when missing and `--brain-token` becomes `?token=`.
    let url = BrainModel.sessionURL(arguments[2])
    let tokenIndex = arguments.firstIndex(of: "--brain-token")
    let token = tokenIndex.flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
    if let url {
        print(BrainModel.withToken(url, token: token).absoluteString)
    } else {
        print("invalid")
        exit(1)
    }
    exit(0)
}

if arguments.count >= 3, arguments[1] == "--stt" {
    guard let wav = try? Data(contentsOf: URL(fileURLWithPath: arguments[2])) else {
        print("cannot read \(arguments[2])")
        exit(1)
    }
    let done = DispatchSemaphore(value: 0)
    VoiceCapture.transcribe(wav) { text in
        print(text ?? "")
        done.signal()
    }
    _ = done.wait(timeout: .now() + 30)
    exit(0)
}

if arguments.count >= 3, arguments[1] == "--wavtest" {
    // Writes a one-second 440 Hz tone as a 16 kHz mono WAV, to check wavData.
    var samples = [Float](repeating: 0, count: 16000)
    for i in 0..<samples.count {
        samples[i] = 0.25 * sin(2 * Float.pi * 440 * Float(i) / 16000)
    }
    let data = VoiceCapture.wavData(from: samples)
    try? data.write(to: URL(fileURLWithPath: arguments[2]))
    print("wrote \(data.count) bytes")
    exit(0)
}

if arguments.count >= 3, arguments[1] == "--frametest" {
    // Writes one frame header + payload: the Python server unpacks the same
    // bytes with struct.Struct(">BdI") (kind, ts, seq) to check the wire.
    let header = frameHeader(kind: 1, ts: 1700000000.5, seq: 7)
    do {
        try (header + Data("jpeg-bytes".utf8)).write(to: URL(fileURLWithPath: arguments[2]))
        print("wrote \(header.count + 10) bytes")
    } catch {
        print("cannot write: \(error.localizedDescription)")
        exit(1)
    }
    exit(0)
}

if arguments.contains("--gatetest") {
    // The change gate: an unchanged screen differs by 0, black vs white ≈ 255.
    func grey(_ shade: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        return context.makeImage()!
    }
    let still = ScreenStreamer.difference(
        ScreenStreamer.thumbnail(grey(0)), ScreenStreamer.thumbnail(grey(0)))
    let moved = ScreenStreamer.difference(
        ScreenStreamer.thumbnail(grey(0)), ScreenStreamer.thumbnail(grey(1)))
    print("still \(still) moved \(moved)")
    exit(still == 0 && moved >= 250 ? 0 : 1)
}

// Harnesses (each exits by itself):
//   --self-test DIR          SelfTestRun: offline self-test + result.json
//   --shot NAME [--theme …]  Shots: one window rendered to a PNG
//   --render-onboarding DIR  Shots.renderOnboarding: onboarding pages × themes
//   --overlay-demo           OverlayDemo: every overlay state, offscreen
if arguments.count >= 3, arguments[1] == "--self-test" {
    SelfTestRun.run(outDir: arguments[2])
    exit(1)
}
if let index = arguments.firstIndex(of: "--shot"), index + 1 < arguments.count {
    Shots.run(name: arguments[index + 1], argv: arguments)
    exit(1)
}
if let index = arguments.firstIndex(of: "--render-onboarding"), index + 1 < arguments.count {
    Shots.renderOnboarding(dir: arguments[index + 1])
    exit(1)
}
if arguments.contains("--overlay-demo") {
    OverlayDemo.run(argv: arguments)
    exit(1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)  // Dock icon + the app's own menu bar
app.run()
