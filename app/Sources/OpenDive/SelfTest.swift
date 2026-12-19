import AVFoundation
import AppKit
import ApplicationServices
import CoreGraphics
import DisclosureCore
import Foundation
import SwiftUI

// MARK: - In-app checks (the self-test screen and DIAG-2 extras)

/// One check on this Mac: a grant, the brain path, the provider key or the model.
struct SelfCheckResult: Identifiable, Equatable {
    enum State: String, Equatable {
        case pass
        case fail
        case info
    }

    let id: String
    let title: String
    let detail: String
    let state: State

    var symbol: String {
        switch state {
        case .pass: return "checkmark.circle.fill"
        case .fail: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }
}

/// The checks behind the self-test screen: read-only questions the app can
/// answer about itself without asking a permission, opening a panel or
/// touching the network. `--self-test DIR` uses the same list.
enum SelfTest {
    static let screenTitle = "Screen Recording"
    static let accessibilityTitle = "Accessibility"
    static let microphoneTitle = "Microphone"
    static let brainPathTitle = "Brain path"
    static let providerKeyTitle = "Provider key"
    static let modelTitle = "Model"

    /// The six checks, in the order the screen shows them.
    static func checks(model: BrainModel) -> [SelfCheckResult] {
        [
            screenRecordingCheck(), accessibilityCheck(), microphoneCheck(),
            brainPathCheck(), providerKeyCheck(provider: model.provider),
            modelCheck(provider: model.provider),
        ]
    }

    static func screenRecordingCheck() -> SelfCheckResult {
        let ok = CGPreflightScreenCaptureAccess()
        return SelfCheckResult(
            id: "screen", title: screenTitle,
            detail: ok ? "Granted" : "Not granted — System Settings > Privacy & Security > Screen Recording",
            state: ok ? .pass : .fail)
    }

    static func accessibilityCheck() -> SelfCheckResult {
        let ok = AXIsProcessTrusted()
        return SelfCheckResult(
            id: "accessibility", title: accessibilityTitle,
            detail: ok ? "Granted" : "Not granted — System Settings > Privacy & Security > Accessibility",
            state: ok ? .pass : .fail)
    }

    static func microphoneCheck() -> SelfCheckResult {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return SelfCheckResult(id: "microphone", title: microphoneTitle, detail: "Granted", state: .pass)
        case .notDetermined:
            return SelfCheckResult(
                id: "microphone", title: microphoneTitle,
                detail: "Not asked yet — hold the talk key to allow it", state: .fail)
        case .denied:
            return SelfCheckResult(
                id: "microphone", title: microphoneTitle,
                detail: "Denied — System Settings > Privacy & Security > Microphone", state: .fail)
        case .restricted:
            return SelfCheckResult(
                id: "microphone", title: microphoneTitle, detail: "Restricted on this Mac", state: .fail)
        @unknown default:
            return SelfCheckResult(
                id: "microphone", title: microphoneTitle, detail: "Unknown state", state: .fail)
        }
    }

    /// The `opendive` executable the app would spawn for the brain.
    static func brainPathCheck() -> SelfCheckResult {
        let path = BrainModel.brainPath
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            return SelfCheckResult(
                id: "brainpath", title: brainPathTitle,
                detail: "Missing: \(path) — run the app from the repo or set OPENDIVE_BIN", state: .fail)
        }
        guard fm.isExecutableFile(atPath: path) else {
            return SelfCheckResult(
                id: "brainpath", title: brainPathTitle, detail: "Not executable: \(path)", state: .fail)
        }
        return SelfCheckResult(id: "brainpath", title: brainPathTitle, detail: path, state: .pass)
    }

    /// Whether the chosen provider's key is saved ("saved", "missing" or
    /// "not-needed") — the same question the diagnostic report answers.
    static func keyStatus(provider: String) -> String {
        let vendor = provider.split(separator: ":").first.map(String.init) ?? provider
        if ["chatgpt", "ollama", "fake", "lmstudio", "vllm"].contains(vendor) { return "not-needed" }
        let account = Keychain.accountName(forProvider: provider)
        if Keychain.get(account) != nil || AppEnv.value(account) != nil { return "saved" }
        return "missing"
    }

    /// Whether the chosen provider's key is saved — the same answer the
    /// diagnostic report uses ("saved", "missing" or "not-needed").
    static func providerKeyCheck(provider: String) -> SelfCheckResult {
        let status = keyStatus(provider: provider)
        let account = Keychain.accountName(forProvider: provider)
        switch status {
        case "saved":
            return SelfCheckResult(
                id: "providerkey", title: providerKeyTitle, detail: "\(account) is saved", state: .pass)
        case "not-needed":
            return SelfCheckResult(
                id: "providerkey", title: providerKeyTitle,
                detail: "No key needed for this provider", state: .pass)
        default:
            return SelfCheckResult(
                id: "providerkey", title: providerKeyTitle,
                detail: "\(account) is missing — add it in Settings > Model", state: .fail)
        }
    }

    /// A provider spec is `vendor:model`; the model part may contain colons.
    static func modelCheck(provider: String) -> SelfCheckResult {
        let trimmed = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else {
            return SelfCheckResult(
                id: "model", title: modelTitle, detail: "No model chosen — pick one in Settings > Model",
                state: .fail)
        }
        let vendor = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
        let model = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        guard !vendor.isEmpty, !model.isEmpty else {
            return SelfCheckResult(
                id: "model", title: modelTitle, detail: "The model is incomplete: \(trimmed)", state: .fail)
        }
        return SelfCheckResult(id: "model", title: modelTitle, detail: "\(vendor) · \(model)", state: .pass)
    }
}

/// The self-test screen: "Run self test" re-checks the six facts and lists
/// them. Shown in Settings > About (or the diagnostic report window).
struct SelfTestView: View {
    @EnvironmentObject var model: BrainModel
    @State private var results: [SelfCheckResult]
    @State private var lastRun: Date?
    @State private var copied = false
    /// A dry-run summary line shown under the checks (used by `--self-test`
    /// snapshots and by a full run from this screen).
    private let dryRunNote: String?

    init(presetResults: [SelfCheckResult] = [], dryRunNote: String? = nil) {
        _results = State(initialValue: presetResults)
        self.dryRunNote = dryRunNote
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if results.isEmpty {
                Text("Checks Screen Recording, Accessibility, Microphone, the brain path, the saved provider key and the chosen model. Read-only: nothing is recorded, typed or sent.")
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(results) { row($0) }
                }
            }
            if let dryRunNote {
                Text(dryRunNote)
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Run self test") { run() }
                    .accessibilityLabel("Run self test")
                    .accessibilityHint("Checks the permissions, the brain path, the provider key and the model")
                if !results.isEmpty {
                    Button(copied ? "Copied" : "Copy results") { copy() }
                        .accessibilityLabel("Copy self-test results")
                        .accessibilityHint("Copies the six check results as plain text")
                }
                Spacer(minLength: 0)
                if let lastRun {
                    Text("Checked \(lastRun.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
            }
        }
        .onAppear {
            if results.isEmpty { results = SelfTest.checks(model: model) }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "stethoscope")
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Self test").font(.headline)
            Spacer(minLength: 0)
            let failed = results.filter { $0.state == .fail }.count
            if !results.isEmpty {
                Text(failed == 0 ? "All checks passed" : "\(failed) need attention")
                    .font(.caption.bold())
                    .foregroundStyle(Color(nsColor: .labelColor))
            }
        }
    }

    /// One row. The status word carries the result in plain text (colour is
    /// never the only signal) and the symbol is decorative.
    private func row(_ r: SelfCheckResult) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: r.symbol)
                .foregroundStyle(r.state == .pass ? Color.green : Color.orange)
                .accessibilityHidden(true)
            Text(r.title)
                .font(.caption.bold())
                .foregroundStyle(Color(nsColor: .labelColor))
                .frame(width: 108, alignment: .leading)
            Text(r.detail)
                .font(.caption)
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(2)
                .truncationMode(.middle)
                .help(r.detail)
            Spacer(minLength: 0)
            Text(r.state == .pass ? "OK" : "Needs attention")
                .font(.caption2.bold())
                .foregroundStyle(Color(nsColor: .labelColor))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill((r.state == .pass ? Color.green : Color.orange).opacity(0.18)))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(r.title): \(r.detail). \(r.state == .pass ? "OK" : "Needs attention")")
    }

    private func run() {
        results = SelfTest.checks(model: model)
        lastRun = Date()
        copied = false
        let failed = results.filter { $0.state == .fail }.count
        AppLog.log("self-test: \(results.count - failed)/\(results.count) checks passed")
    }

    private func copy() {
        let lines = results.map { r in
            "\(r.state == .pass ? "[ok]" : r.state == .fail ? "[!]" : "[-]") \(r.title): \(r.detail)"
        }
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(lines.joined(separator: "\n") + "\n", forType: .string)
        copied = true
    }
}

// MARK: - `--self-test DIR` harness

/// `OpenDive --self-test DIR`: proves this copy of the app works on this Mac
/// without touching the user's setup.
///
/// It uses a throwaway defaults suite (plus a volatile argument domain so the
/// shared `BrainModel` reads the scripted `fake:script` provider and dry-run
/// mode, never the user's saved model), renders the onboarding window off
/// screen, starts a dry run of the scripted Demo task against a brain on a
/// free loopback port (or the configured one), waits for it to finish, and
/// writes DIR/result.json, DIR/brain.log and three PNGs. Exits 0 when the
/// dry run finished without executing anything.
///
/// What it never does: read or write the user's settings, read the Keychain
/// into the test (the brain child still gets the normal environment), start a
/// live session, or inject input (dry-run is the only mode used).
enum SelfTestRun {
    static let suite = "ai.opendive.app.selftest"
    static var keep: [AnyObject] = []
    static var started = Date()
    static var result: [String: Any] = [:]
    static var isolated: UserDefaults?

    /// CFBundleShortVersionString of the running app; "?" when unbundled.
    static func appVersion() -> String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }

    static func run(outDir: String, timeout: TimeInterval = 90) {
        let out = URL(fileURLWithPath: outDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        guard let isolated = UserDefaults(suiteName: suite) else { exit(2) }
        isolated.removePersistentDomain(forName: suite)
        SelfTestRun.isolated = isolated

        // Process-local overrides: the app's own BrainModel reads
        // UserDefaults.standard and the process environment, so the volatile
        // argument domain and the environment stand in for the throwaway
        // suite without editing the user's settings on disk.
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        setenv("OPENDIVE_PROVIDER", "fake:script", 1)
        setenv("OPENDIVE_MODE", "dry-run", 1)
        setenv("OPENDIVE_SELFTEST", "1", 1)
        UserDefaults.standard.setVolatileDomain(
            [
                "opendive.provider": "fake:script",
                "opendive.mode": "dry-run",
                // Read as already onboarded so rendering OnboardingView never
                // writes the resume step into the user's defaults.
                "opendive.onboarded": true,
            ],
            forName: UserDefaults.argumentDomain)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let model = BrainModel()
        result = [
            "bundle": Bundle.main.bundlePath,
            "version": appVersion(),
            "defaults_suite": suite,
            "provider": model.provider,
            "mode": model.mode,
            "ok": false,
        ]
        // Constructing the model must not start a brain or a session (only
        // asking for a task may).
        result["brain_before_task"] = model.connection != .idle || model.running
        let gate = disclosureGate()
        result["disclosure_gate_held"] = gate.held
        result["disclosure_accepted_moves_on"] = gate.movesOn

        // The onboarding pages come from the app's own flow (DisclosureCore).
        let onboarding = window(OnboardingView(flow: .walked(to: .agent)).environmentObject(model))
        let disclosure = window(OnboardingView(flow: .walked(to: .share)).environmentObject(model))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            png(onboarding, to: out.appendingPathComponent("onboarding-agent.png"))
            png(disclosure, to: out.appendingPathComponent("onboarding-share.png"))
            started = Date()
            model.run(taskText: "demo")
            poll(model, window: onboarding, out: out, deadline: Date().addingTimeInterval(timeout))
        }
        app.run()
    }

    /// The disclosure gate as the pure flow state machine enforces it: at the
    /// "what is sent" page without consent Continue is refused and nothing may
    /// be sent (no frame, no request); once consent covers everyone, Continue
    /// moves on and sending is allowed.
    static func disclosureGate() -> (held: Bool, movesOn: Bool) {
        let atShare = OnboardingFlow.walked(to: .share)
        let unaccepted = OnboardingFlow.Facts(consentCovered: false, permissionsGranted: true)
        let held =
            !atShare.canContinue(unaccepted) && !atShare.maySend(unaccepted)
            && !atShare.canFinish(unaccepted)
        var flow = atShare
        let accepted = OnboardingFlow.Facts(consentCovered: true, permissionsGranted: true)
        let moved = flow.next(accepted)
        let movesOn = moved && flow.maySend(accepted) && flow.step > .share
        return (held, movesOn)
    }

    static func poll(_ model: BrainModel, window w: NSWindow, out: URL, deadline: Date) {
        if model.running && Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { poll(model, window: w, out: out, deadline: deadline) }
            return
        }
        let seconds = (Date().timeIntervalSince(started) * 10).rounded() / 10
        result["seconds"] = seconds
        result["status"] = model.status
        result["connection"] = model.connection.label
        let log = model.log
        // Dry-run proof: no outcome line may say `✓ ran`.
        let executed = log.contains("✓ ran")
        let planned = log.split(separator: "\n").map(String.init).filter { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return t.hasPrefix("click ") || t.hasPrefix("type ") || t.hasPrefix("press ")
                || t.hasPrefix("say ") || t.hasPrefix("done ") || t.hasPrefix("move ")
        }
        result["dry_run"] = "done"
        result["executed_anything"] = executed
        result["planned"] = planned
        result["turns"] = log.split(separator: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("turn ") }.count
        result["log_tail"] = String(log.suffix(4000))
        // PNG 2: the self-test screen filled with the six checks.
        let checks = SelfTest.checks(model: model)
        let checksWindow = window(
            SelfTestView(
                presetResults: checks,
                dryRunNote: "Dry run: \(model.status) · \(planned.count) planned lines · \(seconds) s"
            ).environmentObject(model))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            png(checksWindow, to: out.appendingPathComponent("selftest.png"))
            // PNG 4: the onboarding window again now that the dry run ended.
            png(w, to: out.appendingPathComponent("dry-run.png"))
            try? log.write(to: out.appendingPathComponent("brain.log"), atomically: true, encoding: .utf8)
            let finished = model.status == "done" && !executed && !planned.isEmpty
            let gate = (result["brain_before_task"] as? Bool) == false
            let disclosure = (result["disclosure_gate_held"] as? Bool) == true
                && (result["disclosure_accepted_moves_on"] as? Bool) == true
            let pngs = ["onboarding-agent.png", "onboarding-share.png", "selftest.png", "dry-run.png"]
                .map { FileManager.default.fileExists(atPath: out.appendingPathComponent($0).path) }
            result["pngs"] = pngs.allSatisfy { $0 }
            result["ok"] = finished && gate && disclosure && pngs.allSatisfy { $0 }
            model.stop()
            UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            SelfTestRun.isolated?.removePersistentDomain(forName: SelfTestRun.suite)
            if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                try? d.write(to: out.appendingPathComponent("result.json"))
                FileHandle.standardOutput.write(d + Data("\n".utf8))
            }
            exit(result["ok"] as? Bool == true ? 0 : 1)
        }
    }

    /// The window, off screen: rendered for the PNGs, never in the user's way.
    static func window<V: View>(_ view: V) -> NSWindow {
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.styleMask = [.titled, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        w.orderFrontRegardless()
        keep.append(w)
        return w
    }

    static func png(_ w: NSWindow, to url: URL) {
        guard let v = w.contentView else { return }
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
