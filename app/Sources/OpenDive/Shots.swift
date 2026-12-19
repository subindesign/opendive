import AppKit
import DisclosureCore
import SwiftUI

/// `OpenDive --shot NAME [--theme light|dark] [--out PATH]` and
/// `OpenDive --render-onboarding DIR`: render one surface with sample data
/// so a design can be checked (and visually regressed) without a brain, a
/// microphone or a prompt.
///
/// The process runs with the scripted `fake:script` provider in dry-run mode
/// and a volatile argument domain, so no saved settings are changed and no
/// live session can start. `--shot` writes the PNG itself (offscreen
/// `cacheDisplay`) AND keeps the window on screen for a few seconds, printing
/// `window <number> <x>,<y>,<w>,<h>` (and, with `--frame-file PATH`, the
/// window number) so `screencapture -l` can grab only that window.
enum Shots {
    static var keep: [AnyObject] = []
    static let sampleSuite = "ai.opendive.app.shots"
    static let names = ["popover", "onboarding", "settings", "history", "selftest"]

    // MARK: Entry points

    /// `--shot NAME` with the app's own arguments.
    static func run(name: String, argv: [String]) {
        isolate()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let theme = option("--theme", in: argv) == "dark" ? "dark" : "light"
        app.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
        let outPath = option("--out", in: argv)
        let frameFile = option("--frame-file", in: argv)
        let model = sample()
        let window: NSWindow
        let outName = "\(name)-\(theme)"
        switch name {
        case "popover":
            window = borderlessWindow(
                PopoverView().environmentObject(model)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)))
        case "onboarding", "onboarding-agent", "onboarding-share", "onboarding-permissions",
            "onboarding-voice", "onboarding-practice":
            let step = step(named: name)
            window = titledWindow(
                OnboardingView(flow: .walked(to: step)).environmentObject(model),
                size: NSSize(width: 720, height: 700), title: "OpenDive")
        case "settings":
            window = titledWindow(SettingsView().environmentObject(model), size: NSSize(width: 560, height: 460), title: "OpenDive Settings")
        case "history":
            window = titledWindow(HistoryView().environmentObject(model), size: NSSize(width: 780, height: 520), title: "OpenDive History")
        case "selftest":
            window = titledWindow(
                SelfTestView(presetResults: SelfTest.checks(model: model), dryRunNote: "Dry run: done · 5 planned lines · 1.4 s")
                    .environmentObject(model)
                    .padding(16)
                    .frame(width: 520, alignment: .leading)
                    .background(Color(nsColor: .windowBackgroundColor)),
                size: NSSize(width: 520, height: 300), title: "OpenDive Self Test")
        default:
            FileHandle.standardError.write(Data("unknown shot '\(name)' (try \(names.joined(separator: ", ")))\n".utf8))
            exit(2)
        }
        show(window, frameFile: frameFile)
        let out = outPath.map { URL(fileURLWithPath: $0) } ?? defaultOutput(outName)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            png(window, to: out)
            print("shot \(out.path)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { exit(0) }
        app.run()
    }

    /// `--render-onboarding DIR`: every onboarding page in light and dark
    /// (`onboarding-<page>-<theme>.png`), then exits 0 when all files exist.
    static func renderOnboarding(dir: String) {
        isolate()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let outDir = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let model = sample()
        let window = titledWindow(
            OnboardingView(flow: .walked(to: .agent)).environmentObject(model),
            size: NSSize(width: 720, height: 700), title: "OpenDive")
        show(window)
        var jobs: [(step: OnboardingStep, theme: String)] = []
        for theme in ["light", "dark"] {
            for step in OnboardingStep.allCases { jobs.append((step, theme)) }
        }
        var written: [String] = []
        func next(_ index: Int) {
            guard index < jobs.count else {
                let missing = written.filter { !FileManager.default.fileExists(atPath: $0) }
                print("rendered \(written.count) files into \(outDir.path)")
                exit(missing.isEmpty && written.count == jobs.count ? 0 : 1)
            }
            let job = jobs[index]
            app.appearance = NSAppearance(named: job.theme == "dark" ? .darkAqua : .aqua)
            window.contentViewController = NSHostingController(
                rootView: OnboardingView(flow: .walked(to: job.step)).environmentObject(model))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let url = outDir.appendingPathComponent("onboarding-\(job.step.key)-\(job.theme).png")
                png(window, to: url)
                written.append(url.path)
                next(index + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { next(0) }
        app.run()
    }

    // MARK: Sample state

    /// Process-local overrides so the shared `BrainModel` reads the scripted
    /// provider and dry-run mode and never asks the network for updates.
    static func isolate() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        setenv("OPENDIVE_PROVIDER", "fake:script", 1)
        setenv("OPENDIVE_MODE", "dry-run", 1)
        UserDefaults.standard.setVolatileDomain(
            [
                "opendive.provider": "fake:script",
                "opendive.mode": "dry-run",
                "opendive.autoStartBrain": true,
                "opendive.updateDaily": false,
                // Read as already onboarded so rendering OnboardingView never
                // writes the resume step into the user's defaults.
                "opendive.onboarded": true,
            ], forName: UserDefaults.argumentDomain)
    }

    /// The model with sample values shaped like a connected, up-to-date
    /// session with an update waiting. Nothing is saved: the fields are only
    /// published values in memory.
    static func sample() -> BrainModel {
        let model = BrainModel()
        model.provider = "fake:script"
        model.mode = "dry-run"
        model.connection = .connected
        model.status = "ready"
        model.task = "Search for Jev"
        model.update = UpdateCheck(
            current: "0.1.0", latest: "0.2.0", available: true,
            url: "https://github.com/subindesign/opendive/releases", error: nil)
        model.accessibilityGranted = true
        model.screenGranted = true
        model.micGranted = true
        return model
    }

    // MARK: Windows and PNGs

    static func borderlessWindow<V: View>(_ view: V) -> NSWindow {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let w = NSWindow(
            contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.contentView = host
        return w
    }

    /// The app's hidden-titlebar window shape (720×700 onboarding, 560×460
    /// Settings, 780×520 History), off screen until `show`.
    static func titledWindow<V: View>(_ view: V, size: NSSize, title: String) -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        w.title = title
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.contentViewController = NSHostingController(rootView: view)
        return w
    }

    static func show(_ w: NSWindow, frameFile: String? = nil) {
        w.level = .floating
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.center()
        w.orderFrontRegardless()
        keep.append(w)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let mainH = CGDisplayBounds(CGMainDisplayID()).height
            let f = w.frame
            let s = String(format: "%.0f,%.0f,%.0f,%.0f", f.minX, mainH - f.maxY, f.width, f.height)
            if let frameFile {
                try? String(w.windowNumber).write(toFile: frameFile, atomically: true, encoding: .utf8)
            }
            print("window \(w.windowNumber) \(s)")
        }
    }

    static func png(_ w: NSWindow, to url: URL) {
        guard let v = w.contentView else { return }
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// `--out` or `<cwd>/OpenDive-shot-<name>-<theme>.png`.
    static func defaultOutput(_ name: String) -> URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("OpenDive-shot-\(name).png")
    }

    static func option(_ flag: String, in argv: [String]) -> String? {
        guard let i = argv.firstIndex(of: flag), i + 1 < argv.count else { return nil }
        return argv[i + 1]
    }

    static func step(named name: String) -> OnboardingStep {
        switch name.replacingOccurrences(of: "onboarding-", with: "") {
        case "share": return .share
        case "permissions": return .permissions
        case "voice": return .voice
        case "practice": return .practice
        default: return .agent
        }
    }
}
