import AppKit
import DisclosureCore
import HotkeyCore
import SwiftUI

/// First run: three steps (Agent, Permissions, Voice), then an optional
/// practice/finish page. `DisclosureCore.OnboardingFlow` holds the order and
/// the gates. 720 x 700, hidden title bar (the window lives in AppDelegate).
///
/// Gates: nothing is captured or sent before the disclosure is accepted for
/// everyone who would receive data, Skip never passes the disclosure or the
/// permissions page, and the consent page's "I understand" stores the
/// accepted recipient set (`opendive.consentRecipients`) through
/// `ConsentStore`. A first run that is closed or relaunched resumes on the
/// page it left (`OnboardingFlow.resume`, `opendive.onboardingResumeStep`).
struct OnboardingView: View {
    @EnvironmentObject var model: BrainModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(ConsentStore.onboardedKey) private var onboarded = false
    @AppStorage(ScreenStreamer.privateAppKey) private var privateApp = ""
    @State private var flow: OnboardingFlow
    @State private var consent: Disclosure.Consent = ConsentStore.load()
    @State private var captureMode: CaptureMode
    @State private var keyText = ""
    @State private var keySaved = false
    @State private var hotkeySymbol = HotkeySpec.current().symbol
    @State private var apps: [AppOption] = []
    @State private var practicePhase: OnboardingPracticePhase = .idle
    @StateObject private var chatGPT = ChatGPTPlanModel()
    private let finish: () -> Void
    /// Test/preview overrides for the Agent page (no CLI process runs).
    private let auditAccounts: [String: String]?
    private let auditReport: OnboardingFirstModelReport?

    init(
        flow: OnboardingFlow = OnboardingFlow(),
        finish: @escaping () -> Void = {},
        auditAccounts: [String: String]? = nil,
        auditReport: OnboardingFirstModelReport? = nil
    ) {
        _flow = State(initialValue: flow)
        _captureMode = State(initialValue: ConsentStore.storedCaptureMode())
        self.finish = finish
        self.auditAccounts = auditAccounts
        self.auditReport = auditReport
    }

    /// Compatibility initializer for callers that only render the first page
    /// (self-test screenshots): onboarding now lives in its own window and
    /// finishing stores `opendive.onboarded` itself; the binding is not read.
    init(onboarded _: Binding<Bool>, finish: @escaping () -> Void = {}) {
        _flow = State(initialValue: OnboardingFlow())
        _captureMode = State(initialValue: ConsentStore.storedCaptureMode())
        self.finish = finish
        self.auditAccounts = nil
        self.auditReport = nil
    }

    // MARK: - Current facts

    private var liveOn: Bool { model.liveRunning || model.alwaysListen }
    private var sttURL: String? { AppEnv.value("OPENDIVE_STT_URL") }
    private var recipients: [String] {
        ConsentStore.recipients(
            provider: model.provider, liveProvider: model.liveProvider, liveOn: liveOn,
            sttURL: sttURL)
    }
    private var voiceLocal: Bool {
        !Disclosure.voiceLeavesMac(liveProvider: model.liveProvider, liveOn: liveOn, sttURL: sttURL)
    }
    private var memoryOn: Bool { ConsentStore.memoryOn() }
    private var granted: [Bool] { [model.accessibilityGranted, model.screenGranted, model.micGranted] }
    private var grantedCount: Int { granted.filter { $0 }.count }
    private var focus: [PermissionFocus] { PermissionFocus.rows(granted) }

    private var facts: OnboardingFlow.Facts {
        OnboardingFlow.Facts(
            consentCovered: consent.covers(recipients), permissionsGranted: grantedCount == 3)
    }

    private var disclosureText: String {
        Disclosure.firstRun(recipients: recipients, voiceLocal: voiceLocal, memoryOn: memoryOn)
    }

    /// "New since you last agreed: ..." when the set grew since the last
    /// acceptance; never before the first acceptance.
    private var newRecipientsLine: String? {
        guard consent.accepted != nil else { return nil }
        return Disclosure.newRecipientsLine(consent.unaccepted(recipients))
    }

    private var sharedAppName: String? {
        guard captureMode == .app, !privateApp.isEmpty else { return nil }
        if let running = apps.first(where: { $0.id == privateApp }) { return running.name }
        return NSWorkspace.shared.runningApplications
            .first { $0.bundleIdentifier == privateApp }?.localizedName ?? privateApp
    }

    /// The sending sentence for the consent page (idle form: "Shared with X
    /// when you ask..." / "Private: Safari only, shared with ...").
    private var sendingText: String {
        Disclosure.indicator(
            capture: captureMode, targetApp: captureMode == .app ? sharedAppName : nil,
            recipients: recipients, active: false, voiceLocal: voiceLocal)
    }

    // MARK: - Body

    var body: some View {
        ZStack {
            OnboardingStyle.surface
            pageView
                .id(flow.step)
                .transition(pageTransition)
        }
        .frame(width: 720, height: 700)
        .onAppear {
            apps = AppOption.running()
            model.refreshPermissions()
            if !onboarded { remember(flow.step) }
        }
        .onChange(of: flow.step) { _, step in
            if !onboarded { remember(step) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Back from System Settings: pick up a switch turned on there and
            // any app opened since the picker list was read.
            apps = AppOption.running()
            model.refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: HotkeySpec.didChangeNotification)) { _ in
            hotkeySymbol = HotkeySpec.current().symbol
        }
    }

    /// A first run resumes here after a relaunch (Run onboarding again starts over).
    private func remember(_ step: OnboardingStep) {
        UserDefaults.standard.set(step.key, forKey: ConsentStore.resumeStepKey)
    }

    private var pageTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity))
    }

    private var pageAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.5, dampingFraction: 0.88)
    }

    /// The sky band with art; the agent and voice pages carry the most and have none.
    private var heroHeight: CGFloat {
        switch flow.step {
        case .agent, .voice: return 0
        case .share: return 160
        case .permissions: return 132
        case .practice: return 168
        }
    }

    @ViewBuilder private var hero: some View {
        ZStack {
            OnboardingStyle.sky(colorScheme)
            switch flow.step {
            case .agent, .voice: EmptyView()
            case .share:
                ShareArt(
                    recipients: recipients,
                    privateApp: captureMode == .app ? (sharedAppName ?? "One app") : nil
                )
            case .permissions:
                OnboardingPermissionsArt(granted: granted)
            case .practice:
                OnboardingPracticeStage(phase: practicePhase)
            }
        }
    }

    private var pageView: some View {
        VStack(spacing: 0) {
            topBar.padding(.horizontal, 28).padding(.top, 22).padding(.bottom, 12)
            if heroHeight > 0 {
                hero.frame(height: heroHeight).frame(maxWidth: .infinity).clipped()
                    .accessibilityHidden(true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    stepBody.padding(.top, 14)
                }
                .padding(.horizontal, 40)
                .padding(.top, 14)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
            Rectangle().fill(OnboardingStyle.line).frame(height: 1).accessibilityHidden(true)
            footer.padding(.horizontal, 40).padding(.vertical, 14)
        }
    }

    // MARK: - Moves

    private func move(_ change: (inout OnboardingFlow) -> Bool) {
        var next = flow
        guard change(&next) else { return }
        if next.finished {
            complete()
            return
        }
        withAnimation(pageAnimation) { flow = next }
    }

    private func primary() {
        if flow.step == .share {
            // "I understand": store the accepted recipient set before moving on.
            consent = ConsentStore.accept(recipients)
        }
        move { $0.next(facts) }
    }

    private func complete() {
        onboarded = true
        UserDefaults.standard.removeObject(forKey: ConsentStore.resumeStepKey)
        finish()
    }

    private var primaryTitle: String {
        switch flow.step {
        case .share: return "I understand"
        case .practice: return "Done"
        default: return "Continue"
        }
    }

    private var primaryEnabled: Bool {
        switch flow.step {
        case .share: return !(captureMode == .app && privateApp.isEmpty)
        case .practice: return flow.canFinish(facts)
        default: return true
        }
    }

    private var primaryHint: String {
        switch flow.step {
        case .share: return "Agrees to what is sent and to whom, then goes on. Nothing is sent before this."
        case .practice: return "Finishes setup. You can change all of this in Settings."
        case .permissions: return "Goes to Voice"
        default: return "Goes to the next step"
        }
    }

    private var skipHint: String {
        if let target = flow.skipTarget(facts) {
            return "Keeps the defaults and goes to \(target.name)"
        }
        return "Keeps the defaults and finishes setup"
    }

    private var footerNote: String? {
        switch flow.step {
        case .permissions: return OnboardingPermissionsCopy.footerNote(grantedCount: grantedCount)
        case .practice where !flow.canFinish(facts): return "Agree to what is sent first"
        default: return nil
        }
    }

    // MARK: - Top bar (ONB-2)

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("OpenDive").font(.system(.title3, weight: .bold)).foregroundStyle(OnboardingStyle.ink)
                .accessibilityHidden(true)
            Spacer()
            HStack(spacing: 2) {
                ForEach(OnboardingTab.allCases, id: \.self) { tab in tabPill(tab) }
            }
            .padding(3)
            .background(Capsule().fill(OnboardingStyle.card))
            .overlay(Capsule().stroke(OnboardingStyle.line, lineWidth: 1))
            .accessibilityElement(children: .ignore)
            .onboardingLabel(flow.progressLabel)
        }
    }

    private func tabPill(_ tab: OnboardingTab) -> some View {
        let current = flow.step.tab == tab
        let done = flow.step.tab.map { tab.rawValue < $0.rawValue } ?? true
        return HStack(spacing: 5) {
            if done && !current {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
            } else {
                Text("\(tab.number)").font(.system(.callout, weight: .bold)).monospacedDigit()
            }
            Text(tab.name).font(.system(.callout, weight: current ? .semibold : .medium))
        }
        .foregroundStyle(current ? OnboardingStyle.actionText : OnboardingStyle.ink2)
        .padding(.horizontal, 12).frame(minHeight: 28)
        .background(Capsule().fill(current ? OnboardingStyle.action : Color.clear))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(copy.title)
                .font(.system(size: 28, weight: .bold)).tracking(-0.5)
                .foregroundStyle(OnboardingStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
                .onboardingLabel(copy.title)
                .accessibilityAddTraits(.isHeader)
            Text(copy.subtitle)
                .font(.system(size: 15))
                .foregroundStyle(OnboardingStyle.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private struct PageCopy {
        let title, subtitle: String
    }

    private var copy: PageCopy {
        switch flow.step {
        case .agent:
            // ONB-5 (signed-in accounts, key checks, picks) is Phase 2; this is
            // the honest Phase 1 agent page: model + key + destination line.
            return PageCopy(
                title: "Pick your agent",
                subtitle: "It plans every step. Use an account already on this Mac, or set one up.")
        case .share:
            return PageCopy(
                title: "What is sent, and to whom",
                subtitle: "Nothing leaves your Mac until you agree.")
        case .permissions:
            return grantedCount == 3
                ? PageCopy(
                    title: "All allowed",
                    subtitle: "OpenDive can see, hear and act. Nothing more to do here.")
                : PageCopy(
                    title: "Let OpenDive see, hear and act",
                    subtitle: "Allowed ones fold away. Each button opens the right page in System Settings.")
        case .voice:
            return PageCopy(
                title: "Talk to it",
                subtitle:
                    "Pick a speech model to keep your voice on this Mac. Answers appear written on screen.")
        case .practice:
            return PageCopy(
                title: "Try it safely",
                subtitle:
                    "Optional. A practice app, right here; nothing on your Mac is touched.")
        }
    }

    // MARK: - Footer (ONB-3)

    private var footer: some View {
        HStack(spacing: 14) {
            if flow.canGoBack {
                Button {
                    move { $0.back() }
                } label: {
                    Label("Back", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                }
                .buttonStyle(OnboardingTextButtonStyle())
                .keyboardShortcut(.cancelAction)
                .onboardingControl("Back", hint: "Goes to the previous step. Esc also goes back.")
            }
            Spacer()
            if let note = footerNote {
                Text(note)
                    .font(.system(.callout, weight: .medium))
                    .foregroundStyle(OnboardingStyle.ink2)
                    .onboardingLabel(note)
            }
            if flow.canSkip {
                Button("Skip") { move { $0.skip(facts) } }
                    .buttonStyle(OnboardingTextButtonStyle())
                    .onboardingControl("Skip", hint: skipHint)
            }
            Button(primaryTitle) { primary() }
                .buttonStyle(OnboardingPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!primaryEnabled)
                .onboardingControl(primaryTitle, hint: primaryHint + ". Return also does this.")
        }
    }

    // MARK: - Pages

    @ViewBuilder private var stepBody: some View {
        switch flow.step {
        case .agent:
            OnboardingAgentStepView(
                onProviderChanged: { _ in }, previewAccounts: auditAccounts, previewReport: auditReport)
        case .share: shareStep
        case .permissions: OnboardingPermissionsStepView(onGrantedCountChanged: { _ in })
        case .voice: OnboardingVoiceStepView()
        case .practice:
            OnboardingPracticeStepView(
                consentGiven: flow.maySend(facts),
                openShortcut: OpenShortcutState.shared.working?.symbol,
                openShortcutNote: OpenShortcutState.shared.problem,
                phase: $practicePhase)
        }
    }

    // MARK: 1a. Agent (Phase 1 subset: model, key, data destination line)

    private var agentStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            // ONB-13: the destination line, from the same Disclosure model as
            // the consent page.
            Text(Disclosure.dataLine(recipients: recipients))
                .font(.system(.body, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text("Current: \(model.provider)")
                .font(.caption)
                .foregroundColor(.secondary)
                .textSelection(.enabled)
            TextField("vendor:model", text: $model.provider)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .onboardingControl(
                    "Agent model", hint: "The provider and model spec, e.g. openai:gpt-6-luna.")
            Text(
                "e.g. ollama-cloud:deepseek-v4.1-flash:1214, openai:gpt-6-luna, ollama:llama3.2 — or keep the default if ~/.opendive/.env already has its key."
            )
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Text("API key").font(.callout).bold()
            HStack(spacing: 8) {
                SecureField(
                    "API key for \(Keychain.accountName(forProvider: model.provider))", text: $keyText
                )
                .textFieldStyle(.roundedBorder)
                .onboardingControl(
                    "API key", hint: "Pastes the key for this provider. It stays in your login Keychain."
                )
                Button("Save key") {
                    let account = Keychain.accountName(forProvider: model.provider)
                    if !keyText.isEmpty {
                        keySaved = Keychain.set(keyText, for: account)
                        keyText = ""
                    }
                }
                .onboardingControl(
                    "Save key", hint: "Saves the API key in your login Keychain.")
            }
            if keySaved {
                Text("Saved in Keychain.").font(.caption).foregroundColor(.green)
            }
            Text(
                "Kept in your login Keychain, never in a plain file. You can change this later in Settings (⌘,) > Model."
            )
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 2)
            ChatGPTPlanRow(plan: chatGPT)
        }
    }

    // MARK: 1b. What is sent, and to whom (ONB-16..21)

    private var captureModeBinding: Binding<CaptureMode> {
        Binding(
            get: { captureMode },
            set: { mode in
                captureMode = mode
                ConsentStore.setCaptureMode(mode)
            }
        )
    }

    private var shareStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            // ONB-18: the disclosure itself, word for word (`Disclosure.firstRun`),
            // with the orange left bar.
            Text(disclosureText)
                .font(.system(.title3, weight: .medium))
                .foregroundStyle(OnboardingStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .onboardingLabel(disclosureText)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14).fill(OnboardingStyle.card))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(OnboardingStyle.action)
                        .frame(width: 4)
                        .padding(.vertical, 14)
                        .accessibilityHidden(true)
                }
            Text(Disclosure.onDeviceSpeech)
                .font(.callout)
                .foregroundStyle(OnboardingStyle.ink2)
                .fixedSize(horizontal: false, vertical: true)
            // ONB-19: who is new since the last acceptance.
            if let new = newRecipientsLine {
                Label(new, systemImage: "exclamationmark.circle.fill")
                    .font(.system(.body, weight: .semibold))
                    .onboardingLabel(new)
            }
            HStack(spacing: 12) {
                Text("Share").font(.system(.callout, weight: .semibold)).foregroundStyle(
                    OnboardingStyle.ink2)
                Picker("Share", selection: captureModeBinding) {
                    Text("Whole screen").tag(CaptureMode.screen)
                    Text("Private mode: one app").tag(CaptureMode.app)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 320)
                .onboardingControl(
                    "What to share",
                    hint: "Chooses whether your whole screen or only one app's windows are sent.",
                    value: captureMode == .app ? "Private mode: one app" : "Whole screen")
            }
            if captureMode == .app {
                privateAppRow
                Text(sendingText + ".")
                    .font(.callout)
                    .foregroundStyle(OnboardingStyle.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(Disclosure.privateModeHint + " Turn it on here or later in Settings > Privacy.")
                    .font(.callout)
                    .foregroundStyle(OnboardingStyle.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var privateAppRow: some View {
        HStack(spacing: 10) {
            Text("App to share").font(.system(.callout, weight: .semibold)).foregroundStyle(
                OnboardingStyle.ink2)
            Picker("App to share", selection: $privateApp) {
                Text("Pick an app").tag("")
                ForEach(apps) { app in
                    Text(app.name).tag(app.id)
                }
                if !privateApp.isEmpty, !apps.contains(where: { $0.id == privateApp }) {
                    Text("\(privateApp) (not running)").tag(privateApp)
                }
            }
            .labelsHidden()
            .frame(width: 240)
            .onboardingControl(
                "App to share in Private mode",
                hint: "Only this app's windows are sent. The rest is blacked out.",
                value: privateApp.isEmpty ? "None picked" : (sharedAppName ?? privateApp))
            Button("Refresh") { apps = AppOption.running() }
                .font(.caption)
                .help("Re-read the list of running apps")
                .onboardingControl("Refresh app list", hint: "Re-reads the apps running now")
        }
    }

    // MARK: 2. Permissions (rows from the old onboarding; polish is Phase 3)

    private struct PermissionInfo {
        let icon, name, why, pane: String
    }

    private static let permissionRows = [
        PermissionInfo(
            icon: "hand.tap.fill", name: "Accessibility",
            why: "Press buttons and type for you. Stops the moment you touch the mouse.",
            pane: BrainModel.accessibilityPane),
        PermissionInfo(
            icon: "rectangle.dashed.badge.record", name: "Screen Recording",
            why: "See your screen, so it knows where to click.",
            pane: BrainModel.screenPane),
        PermissionInfo(
            icon: "mic.fill", name: "Microphone",
            why: "Hear you while you hold the talk key.",
            pane: BrainModel.microphonePane),
    ]

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Self.permissionRows.enumerated()), id: \.offset) { index, row in
                permissionRow(row, granted: granted[index], current: focus[index] == .current)
            }
            if grantedCount < 3 {
                Text(
                    "Not now? Continue, and turn them on later in Settings > Privacy. If macOS asks to quit and reopen, setup comes back here."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 6)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func permissionRow(_ p: PermissionInfo, granted: Bool, current: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: p.icon)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name).font(.system(.callout, weight: .semibold))
                Text(p.why).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if granted {
                Text("Allowed")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                    .accessibilityLabel(Text("\(p.name): allowed"))
            } else {
                Text(current ? "Next" : "Not yet")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(current ? Color.orange : Color.secondary)
                    .accessibilityLabel(Text("\(p.name): not allowed yet"))
                Button("Open Settings") {
                    if let url = URL(string: p.pane) { NSWorkspace.shared.open(url) }
                }
                .accessibilityLabel(Text("Open System Settings for \(p.name)"))
                .accessibilityHint(Text("Opens Privacy & Security > \(p.name). Turn on OpenDive there."))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(NSColor.controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    current ? Color.orange : Color.secondary.opacity(0.2),
                    lineWidth: current ? 2 : 1)
        )
    }

    // MARK: 3. Voice (Phase 1 shell; speech model list is Phase 3)

    private var voiceStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "keyboard").foregroundStyle(.secondary)
                Text("Hold \(hotkeySymbol) to talk, in any app.")
                    .font(.system(.body, weight: .semibold))
                Spacer()
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(NSColor.controlBackgroundColor)))
            Text(
                "Push to talk records on this Mac and is turned into text by the local speech-to-text server; if that is not running, Apple's speech recognition does it on this Mac. Speech model choices are in Settings > Voice. You can continue without picking one."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Text(
                "Answers are always written on screen. Spoken replies are off by default and can be turned on in Settings > Voice."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Final page (the flow's practice step; practice stage is Phase 3)

    private var practiceStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            summaryRow("Model", model.provider)
            summaryRow("Permissions", "\(grantedCount) of 3 allowed")
            summaryRow("Data", Disclosure.dataLine(recipients: recipients))
            summaryRow(
                "Consent",
                consent.covers(recipients)
                    ? (recipients.isEmpty
                        ? "Agreed: stays on this Mac"
                        : "Agreed: \(Disclosure.list(recipients))")
                    : "Not agreed yet")
            Text(
                "You can close this window at any time; the main window stays usable and everything here is also in Settings (⌘,)."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
            Text(value).font(.callout).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

/// One running app the private-mode picker can send.
private struct AppOption: Identifiable, Equatable {
    let id: String
    let name: String

    static func running() -> [AppOption] {
        let own = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var options: [AppOption] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                let bundle = app.bundleIdentifier, !bundle.isEmpty,
                app.processIdentifier != own,
                bundle != ownBundle
            else { continue }
            guard seen.insert(bundle).inserted else { continue }
            options.append(AppOption(id: bundle, name: app.localizedName ?? bundle))
        }
        return options.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}
