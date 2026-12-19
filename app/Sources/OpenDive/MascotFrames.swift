import AppKit
import SwiftUI

/// Plays the bundled Maltipoo animation: 224 px PNG frames at 2× for a 112 pt
/// sprite, 25 fps, looping without repeating the last frame.
///   Listening: frames 000–119 (4.8 s)   Working: frames 000–089 (3.6 s)
final class MascotFramesNSView: NSView {
    static let fps: Double = 25
    private static let listeningCount = 120
    private static let workingCount = 90

    private var listening: [NSImage] = []
    private var working: [NSImage] = []
    private(set) var mood: MascotMood = .listening
    var reduceMotion = false

    private var started = ProcessInfo.processInfo.systemUptime
    private var timer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        load()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(frame:)") }

    private func load() {
        guard let root = Self.framesRoot() else { return }
        listening = Self.load(root.appendingPathComponent("Listening"), count: Self.listeningCount)
        working = Self.load(root.appendingPathComponent("Working"), count: Self.workingCount)
    }

    /// `Contents/Resources/Frames` in the app bundle, or the source tree's
    /// `app/Resources/Frames` when running unbundled (`swift run`).
    static func framesRoot() -> URL? {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("Frames"))
        }
        candidates.append(
            URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/Frames"))
        return candidates.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("Listening").path)
        }
    }

    private static func load(_ directory: URL, count: Int) -> [NSImage] {
        (0..<count).compactMap { index in
            NSImage(contentsOf: directory.appendingPathComponent(String(format: "%03d.png", index)))
        }
    }

    func setMood(_ mood: MascotMood) {
        guard mood != self.mood else { return }
        self.mood = mood
        started = ProcessInfo.processInfo.systemUptime
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        timer?.invalidate()
        guard window != nil else { return }
        let timer = Timer(timeInterval: 1.0 / Self.fps, repeats: true) { [weak self] _ in
            guard let self, !self.reduceMotion else { return }
            self.needsDisplay = true
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    override func draw(_ dirtyRect: NSRect) {
        let frames = mood == .listening ? listening : working
        guard !frames.isEmpty else { return }
        let index: Int
        if reduceMotion {
            index = 0
        } else {
            let seconds = ProcessInfo.processInfo.systemUptime - started
            index = Int(seconds * Self.fps) % frames.count
        }
        let image = frames[index]
        // The sprite is 112 pt drawn from the top of a 105 pt view: the bottom
        // 7 pt of the paws is clipped, so the paws rest on the pill's edge.
        image.draw(in: NSRect(x: 0, y: bounds.height - 112, width: 112, height: 112))
    }
}

/// SwiftUI wrapper: a 112 × 105 pt view (112 minus the clipped paw bottoms).
struct MascotFramesView: NSViewRepresentable {
    var mood: MascotMood
    var reduceMotion: Bool

    func makeNSView(context: Context) -> MascotFramesNSView {
        let view = MascotFramesNSView(frame: NSRect(x: 0, y: 0, width: 112, height: 105))
        view.reduceMotion = reduceMotion
        view.setMood(mood)
        return view
    }

    func updateNSView(_ view: MascotFramesNSView, context: Context) {
        view.reduceMotion = reduceMotion
        view.setMood(mood)
    }
}
