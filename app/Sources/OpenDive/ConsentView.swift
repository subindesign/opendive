import AppKit
import DisclosureCore
import SwiftUI

/// One running app the consent window offers in "App to share".
struct ConsentAppOption: Identifiable, Equatable {
    let id: String
    let name: String

    /// Running Dock apps other than OpenDive, one per bundle id, sorted by name.
    static func running() -> [ConsentAppOption] {
        let own = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var options: [ConsentAppOption] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                let bundle = app.bundleIdentifier, !bundle.isEmpty,
                app.processIdentifier != own,
                bundle != ownBundle
            else { continue }
            guard seen.insert(bundle).inserted else { continue }
            options.append(ConsentAppOption(id: bundle, name: app.localizedName ?? bundle))
        }
        return options.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}

/// The "Before OpenDive starts" disclosure is shown before the first
/// connection for installs that are onboarded but have no stored consent
/// covering today's recipients, and again when the provider or the Live model
/// adds a company (CON-2, with "New since you last agreed: …").
///
/// "I understand" stores the accepted recipient set through
/// `BrainModel.acceptConsent()` — the same set the brain server checks — and
/// resumes the run / live session / connection that was waiting.
struct ConsentView: View {
    @EnvironmentObject var model: BrainModel
    /// Runs after "I understand" was accepted (the window controller closes
    /// the window here).
    var accepted: () -> Void = {}

    @AppStorage(ScreenStreamer.privateAppKey) private var privateApp = ""
    @State private var captureMode: CaptureMode = ConsentStore.storedCaptureMode()
    @State private var apps: [ConsentAppOption] = []

    private var recipients: [String] { model.consentRecipients }
    private var memoryOn: Bool { SettingsDefaults.memoryEnabled && ConsentStore.memoryOn() }

    /// "New since you last agreed: …" when the accepted set predates a new
    /// company; nil on the first acceptance.
    private var newLine: String? {
        ConsentGate.decide(accepted: ConsentStore.wireRecipients(), recipients: recipients).newLine
    }

    private var sharedAppName: String? {
        guard captureMode == .app, !privateApp.isEmpty else { return nil }
        if let running = apps.first(where: { $0.id == privateApp }) { return running.name }
        return ConsentStatus.targetAppName(
            bundleID: privateApp, running: ConsentStatus.runningAppNames()) ?? privateApp
    }

    private var sendingText: String {
        ConsentStatus.banner(
            capture: captureMode, targetApp: sharedAppName, recipients: recipients, active: false,
            voiceLocal: model.consentVoiceLocal)
    }

    private var canAccept: Bool {
        !(captureMode == .app && privateApp.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                    .resizable()
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                Text("Before OpenDive starts")
                    .font(.system(.title3, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(
                        ConsentGate.disclosureText(
                            recipients: recipients, voiceLocal: model.consentVoiceLocal,
                            memoryOn: memoryOn)
                    )
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    if let newLine {
                        Text(newLine)
                            .font(.system(.callout, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if captureMode == .app {
                        HStack(spacing: 8) {
                            Text("App to share").font(.callout).foregroundStyle(.secondary)
                            Picker("", selection: $privateApp) {
                                Text("Pick an app").tag("")
                                ForEach(apps) { app in
                                    Text(app.name).tag(app.id)
                                }
                                if !privateApp.isEmpty, !apps.contains(where: { $0.id == privateApp })
                                {
                                    Text("\(sharedAppName ?? privateApp) (not running)").tag(privateApp)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 200)
                            .accessibilityLabel("App to share in Private mode")
                            .accessibilityHint("Only this app's windows are sent. The rest is blacked out.")
                        }
                        Text(sendingText + ".")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(Disclosure.privateModeHint + " Turn it on here or later in Settings > Privacy.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 12) {
                Button("I understand") { accept() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canAccept)
                    .accessibilityHint("Agrees to what is sent and to whom. Nothing is sent before this.")
                Button(captureMode == .screen ? "Use Private mode instead" : "Share the whole screen") {
                    let next: CaptureMode = captureMode == .screen ? .app : .screen
                    ConsentStore.setCaptureMode(next)
                    if next == .screen { privateApp = "" }
                    captureMode = next
                    if next == .app { apps = ConsentAppOption.running() }
                }
                .buttonStyle(.link)
                Spacer(minLength: 0)
            }
        }
        .padding(24)
        .frame(width: 480, height: 250, alignment: .topLeading)
        .onAppear {
            captureMode = ConsentStore.storedCaptureMode()
            apps = ConsentAppOption.running()
        }
    }

    private func accept() {
        guard canAccept else { return }
        model.acceptConsent()
        accepted()
    }
}

/// CON-1: hosts `ConsentView` in a reusable 480 x 250 window titled "Before
/// OpenDive starts". AppDelegate wires it to the model:
///
///     model.onNeedsConsent = { [weak self] in
///         ConsentWindowController.shared.onDecline = { [weak self] in
///             self?.model.consentDeclined()
///         }
///         ConsentWindowController.shared.show(model: self.model)
///     }
///
/// Closing the window without "I understand" calls `onDecline` (nothing
/// connects); accepting stores the recipients and closes the window.
final class ConsentWindowController: NSObject, NSWindowDelegate {
    static let shared = ConsentWindowController()

    private var window: NSWindow?
    private var didAccept = false
    /// Called when the window is closed without "I understand".
    var onDecline: (() -> Void)?

    /// Shows the window (or brings the open one forward). `accepted` runs
    /// after "I understand" stored the consent and closed the window.
    func show(model: BrainModel, accepted: (() -> Void)? = nil) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        didAccept = false
        let root = ConsentView(accepted: { [weak self] in
            self?.didAccept = true
            self?.window?.close()
            accepted?()
        }).environmentObject(model)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 250),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        win.title = "Before OpenDive starts"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(rootView: root)
        win.center()
        window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        AppLog.log("consent: window shown")
    }

    /// Close the window programmatically (no decline callback).
    func close() {
        didAccept = true
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win === window else { return }
        window = nil
        let accepted = didAccept
        didAccept = false
        if !accepted {
            AppLog.log("consent: window closed without accepting")
            onDecline?()
        }
    }
}
