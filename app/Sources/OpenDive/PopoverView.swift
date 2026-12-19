import AppKit
import Combine
import DisclosureCore
import HotkeyCore
import SwiftUI

extension Notification.Name {
    /// Posted by Settings > About's "Open report…" button: AppDelegate shows
    /// the diagnostic report window.
    static let opendiveOpenReport = Notification.Name("opendive.openReport")
}

/// Carries the activity section's natural height so POP-15 can cap the
/// popover and scroll only the answer/steps/Recent region.
private struct PopoverActivityHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Menu-bar popover: ask, talk, pick a mode, watch the steps (Now), read the
/// answer (Answer), see what ran before (Recent), check permissions, and jump
/// to History / Settings / Quit. Width 360 (POP-1 … POP-15, ANS-1/2, OV-9).
struct PopoverView: View {
    @EnvironmentObject var model: BrainModel
    var openWindow: () -> Void = {}
    var openSettings: () -> Void = {}
    var openHistory: () -> Void = {}
    var openReport: () -> Void = {}
    /// The tallest the box may be on the screen it opens on; nil for previews
    /// and `--shot` renders (POP-15).
    var maximumHeight: CGFloat? = PopoverView.screenHeightCap()
    /// OV-9: hide the popover before Insert types. The default deactivates the
    /// app, which closes a transient popover and gives focus back to the last app.
    var closePopover: () -> Void = { NSApp.deactivate() }

    @StateObject private var activity = PopoverActivity.shared
    @StateObject private var offerLoader = ModelOfferLoader()
    @ObservedObject private var openShortcut = OpenShortcutState.shared
    @State private var copiedReport = false
    @State private var hotkeySymbol = HotkeySpec.current().symbol
    @State private var shortcutConflict = PopoverView.conflictNote(HotkeySpec.current())
    @State private var movedNote: String?
    /// POP-4: the model offer while the selected provider cannot do real work.
    @State private var modelOffer: ModelOffer.Offer?
    @State private var activityHeight: CGFloat = 0
    @State private var driveAllowed = SettingsDefaults.driveConsent
    @State private var didAttach = false
    /// POP-3 / PRIV-1: the private-mode target app (observed so the banner
    /// re-renders when Settings > Privacy changes it). Read through
    /// `BrainModel.privateAppBundleID` for the trimmed value.
    @AppStorage(ScreenStreamer.privateAppKey) private var privateApp = ""
    /// Running Dock apps for the `Private: <App>` wording; refreshed when an
    /// app launches or quits while the popover is open.
    @State private var runningApps: [String: String] = ConsentStatus.runningAppNames()

    /// Last talk shortcut this popover saw, so a change made in Settings shows
    /// the dismissable "now using" note (POP-7).
    static let lastHotkeyKey = "opendive.popover.lastHotkey"

    /// The screen's visible height less the menu bar and a margin (SH-4 /
    /// POP-15: `CommandBox.maxHeight`); the activity section scrolls when the
    /// content is taller.
    static func screenHeightCap() -> CGFloat? {
        guard let screen = NSScreen.main else { return nil }
        return CommandBox.maxHeight(visibleFrame: screen.visibleFrame)
    }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
            if model.connection == .connected {
                sendingBanner.padding(.horizontal, 14).padding(.bottom, 10)
            }
            if let update = model.update, update.available {
                updateNotice(update).padding(.horizontal, 14).padding(.bottom, 10)
            }
            if model.connection == .notReachable, let reason = model.connectionReason {
                brainProblem(reason).padding(.horizontal, 14).padding(.bottom, 10)
            }
            if let offer = modelOffer {
                modelOfferBanner(offer).padding(.horizontal, 14).padding(.bottom, 10)
            }
            askField.padding(.horizontal, 14)
            talkHint.padding(.horizontal, 14).padding(.top, 6)
            if let note = movedNote ?? shortcutConflict {
                shortcutNotice(note, dismissable: movedNote != nil)
                    .padding(.horizontal, 14).padding(.top, 6)
            }
            if let problem = openShortcut.problem {
                openShortcutNotice(problem).padding(.horizontal, 14).padding(.top, 6)
            }
            modeSection.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 10)
            permissionsRow.padding(.horizontal, 14).padding(.bottom, 10)
            if maximumHeight != nil {
                // Its natural height until the screen runs out; then only the
                // Answer, the steps and Recent scroll, and the controls stay.
                ScrollView {
                    activitySection
                        .background(
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: PopoverActivityHeightKey.self,
                                    value: geometry.size.height)
                            })
                }
                .frame(
                    idealHeight: activityHeight > 0 ? activityHeight : nil,
                    maxHeight: activityHeight > 0 ? activityHeight : nil
                )
                .scrollBounceBehavior(.basedOnSize)
                .onPreferenceChange(PopoverActivityHeightKey.self) { height in
                    activityHeight = height
                }
            } else {
                activitySection
            }
            Divider()
            moreActions.padding(.horizontal, 14).padding(.top, 8)
            footer.padding(.horizontal, 14).padding(.vertical, 9)
        }
        .frame(width: 360)
        .frame(maxHeight: maximumHeight)
        .fixedSize(horizontal: false, vertical: true)
        .onReceive(NotificationCenter.default.publisher(for: HotkeySpec.didChangeNotification)) { _ in
            hotkeyDidChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            refreshDefaults()
        }
        .onChange(of: model.provider) { _, _ in refreshModelOffer() }
        .onChange(of: offerLoader.chatgpt) { _, _ in refreshModelOffer() }
        .onChange(of: offerLoader.firstModel) { _, _ in refreshModelOffer() }
        .onAppear {
            if !didAttach {
                didAttach = true
                activity.attach(to: model)
            }
            rememberHotkey()
            refreshDefaults()
            refreshModelOffer()
            runningApps = ConsentStatus.runningAppNames()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.didLaunchApplicationNotification)
        ) { _ in
            runningApps = ConsentStatus.runningAppNames()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.didTerminateApplicationNotification)
        ) { _ in
            runningApps = ConsentStatus.runningAppNames()
        }
    }

    /// A hosting controller that resizes the popover with its content
    /// (POP-15 / SH-4). AppDelegate can use it instead of a bare
    /// `NSHostingController`:
    /// `pop.contentViewController = PopoverView(...).makeController(model: model)`.
    /// It adds `.environmentObject(model)` itself.
    func makeController(model: BrainModel) -> NSHostingController<AnyView> {
        let host = NSHostingController(rootView: AnyView(self.environmentObject(model)))
        host.sizingOptions = [.preferredContentSize]
        host.view.setFrameSize(host.preferredContentSize)
        return host
    }

    // MARK: Sending banner (POP-3 / PRIV-1)

    /// POP-3 / PRIV-1: the one-line sending status under the header — a
    /// green dot plus `ConsentStatus.banner` (whole-screen or private-mode
    /// wording, "Private mode: pick an app" once the target has quit, and
    /// "Sending …" while a task, Live or a consent wait is active). Hidden
    /// unless the brain is connected.
    private var sendingBanner: some View {
        HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(PopoverStyle.done)
                .frame(width: 6, height: 6)
                .padding(.top, 4)
            Text(sendingText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Sending status: \(sendingText)")
    }

    private var sendingText: String {
        PopoverView.sendingBannerText(
            provider: model.provider,
            liveProvider: model.liveProvider,
            liveOn: model.liveRunning || model.alwaysListen,
            active: model.running || model.liveRunning || model.awaitingConsent,
            privateBundle: BrainModel.privateAppBundleID,
            running: runningApps,
            sttURL: AppEnv.value("OPENDIVE_STT_URL"),
            voiceLocal: model.consentVoiceLocal)
    }

    /// The POP-3 inputs in one pure function, so `ConsentWiringTests` pins
    /// the recipient / private-mode wiring without a window.
    static func sendingBannerText(
        provider: String, liveProvider: String, liveOn: Bool, active: Bool,
        privateBundle: String, running: [String: String], sttURL: String?, voiceLocal: Bool
    ) -> String {
        let capture: CaptureMode = privateBundle.isEmpty ? .screen : .app
        let targetApp: String? =
            capture == .app
            ? ConsentStatus.targetAppName(bundleID: privateBundle, running: running) : nil
        let recipients = ConsentStore.recipients(
            provider: provider, liveProvider: liveProvider, liveOn: liveOn, sttURL: sttURL)
        return ConsentStatus.banner(
            capture: capture, targetApp: targetApp, recipients: recipients, active: active,
            voiceLocal: voiceLocal)
    }

    // MARK: Header (POP-1)

    private var header: some View {
        HStack(spacing: 8) {
            mark
            Text("OpenDive").font(.headline)
            Spacer(minLength: 6)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let status = headerStatus(now: context.date)
                HStack(spacing: 5) {
                    Circle().fill(status.color).frame(width: 6, height: 6)
                    Text(status.word).font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Status: \(status.word)")
                .help(model.connectionReason ?? "Brain: \(model.connection.label)")
            }
            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
        }
        .frame(height: 24)
    }

    private var mark: some View {
        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [Color.accentColor, Color.accentColor.opacity(0.7)],
                    startPoint: .top, endPoint: .bottom)
            )
            .frame(width: 16, height: 16)
            .overlay(
                Image(systemName: "water.waves")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
            )
            .accessibilityHidden(true)
    }

    /// One word from the activity enum, plus the "Not connected / Connecting /
    /// Not reachable" connection words, with the dot colour for each.
    private func headerStatus(now: Date) -> (word: String, color: Color) {
        switch model.connection {
        case .idle:
            return ("Not connected", Color.gray)
        case .connecting:
            return ("Connecting", Color.yellow)
        case .notReachable:
            return ("Not reachable", PopoverStyle.failed)
        case .connected:
            let waiting = model.pendingConfirm != nil
            let resolved = MenuBarActivity.resolve(
                connection: .connected, running: model.running, listening: model.listening,
                liveRunning: model.liveRunning, waiting: waiting,
                hasSteps: activity.current?.hasSteps ?? waiting, status: model.status)
            switch resolved {
            case .waiting: return ("Waiting", PopoverStyle.waiting)
            case .thinking: return ("Thinking", PopoverStyle.active)
            case .working: return ("Working", PopoverStyle.active)
            case .listening: return ("Listening", PopoverStyle.active)
            case .paused: return ("Paused", PopoverStyle.waiting)
            case .failed: return ("Error", PopoverStyle.failed)
            case .done:
                if let until = activity.doneUntil, now >= until {
                    return ("Ready", PopoverStyle.done)
                }
                return ("Done", PopoverStyle.done)
            case .idle:
                return ("Ready", PopoverStyle.done)
            }
        }
    }

    // MARK: Notices

    private func updateNotice(_ update: UpdateCheck) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor)
            Text("OpenDive \(update.latest ?? "?") is available")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Download…") {
                if let link = update.url, let url = URL(string: link) {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(PopoverLinkButton())
            Button("Later") { model.update = nil }
                .buttonStyle(PopoverLinkButton())
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.15)))
    }

    /// Why the brain is not there, in plain words, with a retry (POP-2).
    private func brainProblem(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(PopoverStyle.waiting)
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button("Retry") { model.retryConnection() }
                .buttonStyle(PopoverLinkButton())
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Model offer banner (POP-4)

    /// The selected model cannot do real work (the Demo model, or no key):
    /// say so plainly and offer one click to a model that can, plus
    /// "Other models" opening Settings > Model.
    private func modelOfferBanner(_ offer: ModelOffer.Offer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(PopoverStyle.waiting)
                Text(offer.note)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 10) {
                Button(offer.title) {
                    if !acceptModelOffer(offer) { openSettings() }
                }
                .buttonStyle(PopoverPrimaryButton())
                if offer.provider != nil {
                    Button("Other models") { openSettings() }
                        .buttonStyle(PopoverLinkButton())
                        .help("Pick another model in Settings > Model")
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: PopoverStyle.cardRadius, style: .continuous)
                .fill(PopoverStyle.cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: PopoverStyle.cardRadius, style: .continuous)
                .stroke(PopoverStyle.waiting.opacity(0.6), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model warning: \(offer.note)")
    }

    /// Re-derive the offer from the selected provider, the saved-key state and
    /// the brain's accounts / first-model answers.
    private func refreshModelOffer() {
        let offer = ModelOffer.offer(
            provider: model.provider, chatgpt: offerLoader.chatgpt,
            keySaved: ModelOffer.keyIsSaved,
            firstModel: offerLoader.firstModel, firstReason: offerLoader.firstReason)
        if offer != modelOffer { modelOffer = offer }
        if offer != nil { offerLoader.refreshIfNeeded() }
    }

    /// The banner's primary button. Returns false when there is nothing to
    /// switch to (the caller opens Settings > Model). A provider whose
    /// company is not in the accepted disclosure asks first; accepting
    /// switches the provider and stores the new accepted company.
    @discardableResult
    private func acceptModelOffer(_ offer: ModelOffer.Offer) -> Bool {
        guard let provider = offer.provider else { return false }
        let recipients = ConsentStore.recipients(
            provider: provider, liveProvider: model.liveProvider,
            liveOn: model.liveRunning || model.alwaysListen,
            sttURL: AppEnv.value("OPENDIVE_STT_URL"))
        let consent = ConsentStore.load()
        let missing = ModelOffer.missingConsent(recipients: recipients, accepted: consent.accepted)
        if !missing.isEmpty {
            let question = ModelOffer.confirmation(provider: provider, missing: missing)
            guard confirmSwitch(title: question.title, message: question.message) else {
                return true  // the user kept the current model
            }
            ConsentStore.accept(recipients)
        }
        if model.provider != provider { model.provider = provider }
        refreshModelOffer()
        return true
    }

    /// Safe default is Cancel (Return keeps the current model).
    private func confirmSwitch(title: String, message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Switch")
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: Ask field + hints (POP-5, POP-6, POP-7)

    private var askField: some View {
        HStack(spacing: 8) {
            Button {
                model.toggleTalk()
            } label: {
                ZStack {
                    Circle().fill(model.listening ? PopoverStyle.failed : Color.clear)
                    Circle().stroke(
                        model.listening ? Color.clear : Color.accentColor, lineWidth: 1.2)
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(model.listening ? Color.white : Color.accentColor)
                }
                .frame(width: 28, height: 28)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(model.running)
            .help(model.listening ? "Stop talking" : "Talk: hold \(hotkeySymbol) anywhere")
            .accessibilityLabel(model.listening ? "Stop talking" : "Talk")
            TextField("Ask OpenDive to do something", text: $model.task)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .disabled(model.running)
                .onSubmit { submitTask() }
            Button("Run") { submitTask() }
                .controlSize(.small)
                .disabled(model.running || model.task.trimmingCharacters(in: .whitespaces).isEmpty)
                .help("Run the task (Return)")
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
    }

    /// Return or Run submits the field and clears it.
    private func submitTask() {
        let text = model.task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.running, !text.isEmpty else { return }
        model.start()
        model.task = ""
    }

    /// The talk shortcut in words, right under the field, plus the instant
    /// commands that need no model.
    private var talkHint: some View {
        HStack(spacing: 6) {
            Text("Hold").font(.caption).foregroundStyle(.secondary)
            Keycap(text: hotkeySymbol)
            Text("to talk from any app").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text("Instant: “scroll down”")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(PopoverCopy.instantHelp)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Talk shortcut: hold \(hotkeySymbol), from any app")
    }

    /// POP-7: the chosen talk chord is held by macOS (warning + Change), or
    /// it was just changed (dismissable "now using" note + OK).
    private func shortcutNotice(_ note: String, dismissable: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "keyboard")
                .font(.system(size: 10))
                .foregroundStyle(PopoverStyle.waiting)
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if dismissable {
                Button("OK") { movedNote = nil }
                    .buttonStyle(PopoverLinkButton())
            } else {
                Button("Change") { openSettings() }
                    .buttonStyle(PopoverLinkButton())
                    .help("Change the talk shortcut in Settings > Shortcuts")
            }
        }
    }

    /// SHR-4: why the "Open the command box" shortcut does not work on this
    /// Mac (same `OpenShortcutState` the AppDelegate and Settings read).
    private func openShortcutNotice(_ note: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "keyboard")
                .font(.system(size: 10))
                .foregroundStyle(PopoverStyle.waiting)
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Change") { openSettings() }
                .buttonStyle(PopoverLinkButton())
                .help("Change the open shortcut in Settings > Shortcuts")
        }
    }

    static func conflictNote(_ spec: HotkeySpec) -> String? {
        guard let conflict = HotkeySpec.conflict(for: spec) else { return nil }
        if spec.keyCode == 49, HotkeySpec.normalize(spec.flags) == .maskControl {
            return "⌃Space also switches the keyboard input source on this Mac. Pick another shortcut, for example ⌃⇧Space."
        }
        return "\(spec.symbol) is used by macOS (\(conflict.name)). Pick another shortcut."
    }

    private func hotkeyDidChange() {
        let spec = HotkeySpec.current()
        let previous = hotkeySymbol
        hotkeySymbol = spec.symbol
        shortcutConflict = PopoverView.conflictNote(spec)
        if previous != spec.symbol {
            movedNote = "Now using \(spec.symbol) to talk."
            UserDefaults.standard.set(spec.symbol, forKey: Self.lastHotkeyKey)
        }
    }

    private func rememberHotkey() {
        let spec = HotkeySpec.current()
        hotkeySymbol = spec.symbol
        shortcutConflict = PopoverView.conflictNote(spec)
        let stored = UserDefaults.standard.string(forKey: Self.lastHotkeyKey)
        if let stored, !stored.isEmpty, stored != spec.symbol {
            movedNote = "Now using \(spec.symbol) to talk."
        }
        if stored != spec.symbol {
            UserDefaults.standard.set(spec.symbol, forKey: Self.lastHotkeyKey)
        }
    }

    // MARK: Mode + Live (POP-9, POP-10)

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            liveToggle.padding(.bottom, 3)
            ModeSegmentsView(mode: $model.mode, driveAllowed: driveAllowed)
            Text(PopoverCopy.modeNote(mode: model.mode, provider: model.provider))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .animation(.easeInOut(duration: 0.15), value: model.mode)
        }
    }

    private var liveToggle: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(model.liveRunning ? PopoverStyle.active : Color.secondary.opacity(0.5))
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text("Live").font(.system(size: 12, weight: .medium))
                Text(model.liveRunning ? "Listening and watching" : "Talk while it watches and acts")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Toggle(
                "",
                isOn: Binding(
                    get: { model.liveRunning },
                    set: { on in
                        if on { model.startLive() } else { model.stopLive() }
                    })
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .accessibilityLabel("Live mode")
            .help("Always-on voice + screen session")
        }
    }

    // MARK: Permissions (empty / missing states)

    private var permissionsRow: some View {
        HStack(spacing: 10) {
            permChip("Access", "Accessibility", model.accessibilityGranted, BrainModel.accessibilityPane)
            permChip("Screen", "Screen Recording", model.screenGranted, BrainModel.screenPane)
            permChip("Mic", "Microphone", model.micGranted, BrainModel.microphonePane)
            Spacer(minLength: 0)
        }
    }

    private func permChip(_ short: String, _ name: String, _ granted: Bool, _ pane: String) -> some View {
        Button {
            if !granted, let url = URL(string: pane) { NSWorkspace.shared.open(url) }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                Text(short)
            }
            .font(.system(size: 10))
            .foregroundStyle(granted ? PopoverStyle.done : PopoverStyle.waiting)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(granted ? "\(name): granted" : "\(name): missing — click to open System Settings")
        .accessibilityLabel(granted ? "\(name): granted" : "\(name): missing")
    }

    // MARK: Activity (Answer, Now, Recent)

    private var activitySection: some View {
        VStack(spacing: 0) {
            if let answer = activity.answer {
                Divider()
                PopoverAnswerCard(
                    answer: answer,
                    dismiss: { activity.dismissAnswer() },
                    copy: { activity.copyAnswer() },
                    insert: { activity.insertAnswer(model: model, closePopover: closePopover) },
                    copyReport: { activity.copyReport(from: model) }
                )
                .padding(14)
            }
            if let run = activity.current {
                Divider()
                PopoverNowCard(
                    run: run,
                    waitingDeadline: activity.waitingDeadline,
                    stop: { model.stop() }
                )
                .padding(14)
            }
            Divider()
            PopoverRecentCard(runs: activity.recent, openHistory: openHistory)
                .padding(14)
        }
    }

    // MARK: Footer

    private var moreActions: some View {
        HStack(spacing: 10) {
            Button("Show window", action: openWindow)
                .buttonStyle(PopoverLinkButton())
                .help("Bring the main window back")
            Button("Report…", action: openReport)
                .buttonStyle(PopoverLinkButton())
                .help("Open the diagnostic report with Copy and Save")
            Button("Updates") { model.checkForUpdate(manual: true) }
                .buttonStyle(PopoverLinkButton())
                .help("Check for updates now")
            Spacer(minLength: 4)
            Button(copiedReport ? "Report copied" : "Copy report") { copyReport() }
                .buttonStyle(PopoverLinkButton())
                .help(DiagnosticReport.contents)
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Button("History", action: openHistory).buttonStyle(PopoverLinkButton())
            Button("Settings", action: openSettings).buttonStyle(PopoverLinkButton())
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }.buttonStyle(PopoverLinkButton())
        }
    }

    private func copyReport() {
        if ReportActions.copy(from: model) {
            copiedReport = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copiedReport = false
            }
        }
    }

    private func refreshDefaults() {
        let allowed = SettingsDefaults.driveConsent
        if allowed != driveAllowed { driveAllowed = allowed }
    }
}
