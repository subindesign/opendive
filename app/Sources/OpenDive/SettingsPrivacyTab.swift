import AppKit
import AVFoundation
import DisclosureCore
import SwiftUI

/// Settings > Privacy: what leaves the Mac (SET-41/42), what the model sees
/// (SET-43), memory (MEM-1/2), notes for one app (NOTES-1/3) and permissions
/// (SET-44). The disclosure lines come from `DisclosureCore` so the wording
/// matches onboarding and the popover.
struct SettingsPrivacyTab: View {
    @EnvironmentObject var model: BrainModel

    @AppStorage(ScreenStreamer.privateAppKey) private var privateApp = ""
    @AppStorage(SettingsKeys.seeSelf) private var seeSelf = false
    @AppStorage(SettingsKeys.memoryEnabled) private var memoryEnabled = true

    @StateObject private var appNotes = AppNotesModel()
    @State private var privateApps: [PrivateAppOption] = []
    @State private var privateModeNote: String?
    @State private var noteApp = ""
    @State private var noteText = ""
    @State private var removeNotesApp: String?
    @State private var memoryEntries: [String] = []
    @State private var micStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)

    /// One running app the "App to share" picker offers.
    struct PrivateAppOption: Identifiable, Equatable {
        let id: String
        let name: String
    }

    /// Running regular apps (not OpenDive itself), one row per bundle id,
    /// sorted by localized name.
    static func runningPrivateApps() -> [PrivateAppOption] {
        let own = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var options: [PrivateAppOption] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                let bundle = app.bundleIdentifier, !bundle.isEmpty,
                app.processIdentifier != own,
                bundle != ownBundle
            else { continue }
            guard seen.insert(bundle).inserted else { continue }
            options.append(PrivateAppOption(id: bundle, name: app.localizedName ?? bundle))
        }
        return options.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func refreshPrivateApps() {
        let options = Self.runningPrivateApps()
        if options != privateApps { privateApps = options }
    }

    /// CON-3: the current sending sentence, the capture description, the
    /// memory sentence and the app-notes recipient line, from the same
    /// `DisclosureCore` source as onboarding and the popover. Whole screen
    /// uses `SettingsDisclosureLinesView`; private mode shows the
    /// `ConsentStatus.settingsLine` status ("Private: Safari only, shared with
    /// OpenAI when you ask" / "Private mode: pick an app to share in
    /// Settings") plus the remaining lines.
    @ViewBuilder
    private var disclosureLines: some View {
        let choice = disclosureChoice
        if choice.capture == .app {
            HStack(alignment: .top, spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                    .padding(.top, 4)
                SettingsNote(
                    ConsentStatus.settingsLine(
                        capture: choice.capture, targetApp: choice.targetApp,
                        recipients: recipients, voiceLocal: voiceLocal))
            }
            SettingsNote(SettingsDisclosure.captureDescription(capture: .app))
            if memoryEnabled {
                SettingsNote(
                    SettingsDisclosure.memorySentence(
                        local: SettingsDisclosure.memoryIsLocal(provider: model.provider)))
            }
            SettingsNote(SettingsDisclosure.appNotesLine(provider: model.provider))
        } else {
            SettingsDisclosureLinesView(
                provider: model.provider,
                liveProvider: model.liveProvider,
                liveOn: model.liveRunning || model.alwaysListen,
                captureMode: .screen,
                targetApp: nil,
                active: false,
                voiceLocal: voiceLocal,
                memoryEnabled: memoryEnabled,
                sttURL: AppEnv.value("OPENDIVE_STT_URL"))
        }
    }

    /// Who receives data while OpenDive runs: the planner, the Live model
    /// while Live is on, and a non-loopback STT endpoint. (The OpenAI key is
    /// not read here: a Keychain query on the UI thread can wait on a system
    /// prompt.)
    private var recipients: [String] {
        ConsentStore.recipients(
            provider: model.provider, liveProvider: model.liveProvider,
            liveOn: model.liveRunning || model.alwaysListen,
            sttURL: AppEnv.value("OPENDIVE_STT_URL"))
    }

    /// True when push-to-talk voice stays on this Mac for those settings.
    private var voiceLocal: Bool {
        ConsentStore.currentVoiceLocal(model: model)
    }

    /// CON-3 / PRIV-1: the capture mode and target app for the Privacy status
    /// lines. Private mode when an app is saved, with its name resolved from
    /// the running apps (nil once it quits, so the line reads "Private mode:
    /// pick an app to share in Settings"). Pure so `ConsentWiringTests` can
    /// pin it.
    static func disclosureTarget(
        privateApp: String, running: [String: String]
    ) -> (capture: CaptureMode, targetApp: String?) {
        let bundle = privateApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else { return (.screen, nil) }
        return (.app, ConsentStatus.targetAppName(bundleID: bundle, running: running))
    }

    private var disclosureChoice: (capture: CaptureMode, targetApp: String?) {
        Self.disclosureTarget(privateApp: privateApp, running: ConsentStatus.runningAppNames())
    }

    private var captureMode: Binding<CaptureMode> {
        Binding(
            get: { privateApp.isEmpty ? .screen : .app },
            set: { mode in
                switch mode {
                case .screen:
                    privateApp = ""
                    privateModeNote = nil
                case .app:
                    refreshPrivateApps()
                    if privateApp.isEmpty {
                        if let first = privateApps.first {
                            privateApp = first.id
                            privateModeNote = nil
                        } else {
                            privateModeNote =
                                "No other app is running. Open the app you want to share, then pick it here."
                        }
                    }
                }
            })
    }

    var body: some View {
        Form {
            Section {
                Picker("Share", selection: captureMode) {
                    Text("Whole screen").tag(CaptureMode.screen)
                    Text("Private mode: one app").tag(CaptureMode.app)
                }
                .frame(width: 300)
                if !privateApp.isEmpty {
                    HStack(spacing: 8) {
                        Picker("App to share", selection: $privateApp) {
                            Text("Pick an app").tag("")
                            ForEach(privateApps) { app in
                                Text(app.name).tag(app.id)
                            }
                            if !privateApp.isEmpty && !privateApps.contains(where: { $0.id == privateApp })
                            {
                                Text("\(privateName(for: privateApp)) (not running)").tag(privateApp)
                            }
                        }
                        .frame(width: 200)
                        Button("Refresh") { refreshPrivateApps() }
                            .controlSize(.small)
                            .help("Re-read the list of running apps")
                    }
                }
                if let note = privateModeNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                disclosureLines
            } header: {
                SettingsSectionHeader("What leaves your Mac")
            }

            Section {
                Toggle(isOn: $seeSelf) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let the model see OpenDive")
                        Text("Off: the companion, pills and popover are hidden from screen capture.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                SettingsNote("Private mode never includes OpenDive's own windows, even when this is on.")
            } header: {
                SettingsSectionHeader("What the model sees")
            }

            Section {
                Toggle(isOn: $memoryEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Remember my recent tasks and preferences")
                        Text(
                            "Kept only on this Mac in ~/.opendive/memory.txt (readable by you alone). "
                                + "A short summary goes to the model you picked with each request, so it "
                                + "plans with your context. Nothing else leaves the Mac."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if memoryEntries.isEmpty {
                    Text("Nothing remembered yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(memoryEntries.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "brain")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text(line)
                                .font(.caption)
                                .lineLimit(2)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
                    }
                }
                Button("Clear memory") {
                    MemoryStore.clear()
                    memoryEntries = MemoryStore.entries()
                }
                .controlSize(.small)
                .disabled(memoryEntries.isEmpty)
            } header: {
                SettingsSectionHeader("Memory")
            }

            Section {
                SettingsNote(
                    "Instructions the model follows in one app only, such as how to sign emails in your "
                        + "mail app. An app's notes are sent only with requests while that app is the one "
                        + "OpenDive works in or the one in front, never for other apps. They never turn "
                        + "confirmations off.")
                SettingsNote(
                    Disclosure.appNotesLine(
                        recipient: Disclosure.notesRecipient(provider: model.provider)))
                ForEach(appNotes.appNames, id: \.self) { name in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(name).font(.caption.weight(.semibold))
                            Text(appNotes.notes[name] ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Button("Remove") { removeNotesApp = name }
                            .controlSize(.small)
                    }
                }
                HStack(spacing: 8) {
                    Picker("App", selection: $noteApp) {
                        Text("Choose a running app").tag("")
                        ForEach(appNotes.choices, id: \.self) { name in
                            Text(name).tag(name)
                        }
                        if !noteApp.isEmpty && !appNotes.choices.contains(noteApp) {
                            Text(noteApp).tag(noteApp)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                    Button("Refresh") {
                        appNotes.refreshChoices()
                        appNotes.refresh()
                    }
                    .controlSize(.small)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    TextField(
                        "Note", text: $noteText,
                        prompt: Text("One line, up to \(AppNotes.maxNoteChars) characters")
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    Button("Add note") {
                        if appNotes.add(app: noteApp, note: noteText) {
                            noteText = ""
                        }
                    }
                    .controlSize(.small)
                    .disabled(
                        noteApp.trimmingCharacters(in: .whitespaces).isEmpty
                            || noteText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let error = appNotes.error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SettingsSectionHeader("Notes for one app")
            }

            Section {
                permissionRow("Screen Recording", ok: model.screenGranted) {
                    openPane(BrainModel.screenPane)
                }
                permissionRow("Accessibility", ok: model.accessibilityGranted) {
                    openPane(BrainModel.accessibilityPane)
                }
                permissionRow(
                    "Microphone", ok: micStatus == .authorized,
                    button: micStatus == .notDetermined ? "Allow" : "Open"
                ) {
                    if micStatus == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in
                            DispatchQueue.main.async { refreshPermissions() }
                        }
                    } else {
                        openPane(BrainModel.microphonePane)
                    }
                }
                SettingsNote(
                    "Permissions are checked again when OpenDive comes to the front. A change may need "
                        + "OpenDive to be reopened.")
            } header: {
                SettingsSectionHeader("Permissions")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(SettingsSwitch())
        .confirmationDialog(
            "Remove all notes for \(removeNotesApp ?? "this app")?",
            isPresented: Binding(
                get: { removeNotesApp != nil },
                set: { if !$0 { removeNotesApp = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove all notes", role: .destructive) {
                if let app = removeNotesApp { appNotes.remove(app: app) }
                removeNotesApp = nil
            }
            Button("Cancel", role: .cancel) { removeNotesApp = nil }
        } message: {
            Text("Every note for this app is deleted. This cannot be undone.")
        }
        .onAppear {
            refreshPrivateApps()
            appNotes.refreshChoices()
            appNotes.refresh()
            memoryEntries = MemoryStore.entries()
            refreshPermissions()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.didLaunchApplicationNotification)
        ) { _ in
            refreshPrivateApps()
            appNotes.refreshChoices()
            refreshPermissions()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.didTerminateApplicationNotification)
        ) { _ in
            refreshPrivateApps()
            appNotes.refreshChoices()
            refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
        { _ in
            refreshPermissions()
        }
    }

    private func privateName(for bundleID: String) -> String {
        if bundleID == Bundle.main.bundleIdentifier { return "OpenDive" }
        if let name = NSWorkspace.shared.runningApplications
            .first(where: { $0.bundleIdentifier == bundleID })?.localizedName
        {
            return name
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
            let bundle = Bundle(url: url)
        {
            let localized =
                (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            if let localized, !localized.isEmpty { return localized }
        }
        return bundleID
    }

    private func refreshPermissions() {
        model.refreshPermissions()
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let entries = MemoryStore.entries()
        if entries != memoryEntries { memoryEntries = entries }
    }

    private func openPane(_ pane: String) {
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }

    private func permissionRow(
        _ name: String, ok: Bool, button: String = "Open", action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 12))
                .foregroundStyle(ok ? Color.green : Color.secondary)
            Text(name)
            Spacer(minLength: 8)
            Button(button, action: action)
                .controlSize(.small)
        }
    }
}
