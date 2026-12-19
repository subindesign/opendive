import AVFoundation
import AppKit
import DisclosureCore
import SwiftUI

/// The macOS permission that lets OpenDive press and type in other apps.
/// macOS 27.3 moved it from Accessibility to "System & App Protection
/// Override" (Apple support article 149699); the name and one-line note come
/// from here.
enum OnboardingControlPermission {
    static let overrideName = "System & App Protection Override"

    static func movesToOverride(_ version: OperatingSystemVersion) -> Bool {
        version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
    }

    static func name(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion)
        -> String
    {
        movesToOverride(version) ? overrideName : "Accessibility"
    }

    static func note(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion)
        -> String?
    {
        guard movesToOverride(version) else { return nil }
        return "On this macOS, Accessibility for apps like OpenDive is called \(overrideName). "
            + "You can choose only the apps OpenDive may control (Ask First or At Any Time) "
            + "instead of Bypass System Protections."
    }

    /// ONB-26: a grant that is on in System Settings but does not hold for this
    /// copy of OpenDive (macOS keeps the entry of an older build after an update
    /// or a rebuild). Nil when the control permission is already allowed.
    static func staleGrantNote(
        accessibility: Bool,
        screenRecording: Bool = true,
        controlName: String = name()
    ) -> String? {
        var off: [String] = []
        if !accessibility { off.append(controlName) }
        if !screenRecording { off.append("Screen Recording") }
        guard !off.isEmpty else { return nil }
        return "Already on for OpenDive in System Settings? macOS can keep the entry of an older "
            + "copy after an update or a rebuild. In \(off.joined(separator: " and ")), select "
            + "OpenDive, remove it with -, add this copy with +, then quit and reopen OpenDive."
    }
}

/// Microphone authorization as the row's button reads it.
enum OnboardingMicState: Equatable {
    case authorized, notDetermined, denied, restricted

    init(_ status: AVAuthorizationStatus) {
        switch status {
        case .authorized: self = .authorized
        case .notDetermined: self = .notDetermined
        case .denied: self = .denied
        case .restricted: self = .restricted
        @unknown default: self = .denied
        }
    }
}

/// Which button a permission row shows: "Allow" (the macOS prompt),
/// "Open Settings", or nothing when it is already allowed.
enum OnboardingPermissionAction: Equatable {
    case allow, openSettings, none
}

enum OnboardingPermissionsCopy {
    /// Page title for the grant count ("All allowed" when 3/3).
    static func title(grantedCount: Int) -> String {
        grantedCount == 3 ? "All allowed" : "Let OpenDive see, hear and act"
    }

    /// Page subtitle for the grant count.
    static func subtitle(grantedCount: Int) -> String {
        grantedCount == 3
            ? "OpenDive can see, hear and act. Nothing more to do here."
            : "Allowed ones fold away. Each button opens the right page in System Settings."
    }

    static let notNowNote =
        "Not now? Continue, and turn them on later in Settings > Privacy. If macOS asks to quit and reopen, setup comes back here."

    static func footerNote(grantedCount: Int) -> String { "\(grantedCount) of 3 allowed" }

    /// Row button: the microphone asks once natively ("Allow") before it
    /// sends the user to System Settings.
    static func action(granted: Bool, isMicrophone: Bool, mic: OnboardingMicState) -> OnboardingPermissionAction
    {
        if granted { return .none }
        if isMicrophone && mic == .notDetermined { return .allow }
        return .openSettings
    }

    static func buttonTitle(_ action: OnboardingPermissionAction) -> String? {
        switch action {
        case .allow: return "Allow"
        case .openSettings: return "Open Settings"
        case .none: return nil
        }
    }

    static func micNote(_ mic: OnboardingMicState) -> String? {
        switch mic {
        case .denied: return "Turn on OpenDive in Privacy & Security > Microphone."
        case .restricted: return "Your Mac restricts microphone access."
        default: return nil
        }
    }
}

/// One permission row's fixed content.
struct OnboardingPermissionInfo: Identifiable {
    let id: Int
    let icon: String
    let name: String
    let why: String
    let pane: String

    /// Page order: Accessibility (or the override), Screen Recording, Microphone.
    static func all() -> [OnboardingPermissionInfo] {
        [
            OnboardingPermissionInfo(
                id: 0, icon: "hand.tap.fill", name: OnboardingControlPermission.name(),
                why: "Press buttons and type for you. Stops the moment you touch the mouse.",
                pane: BrainModel.accessibilityPane),
            OnboardingPermissionInfo(
                id: 1, icon: "rectangle.dashed.badge.record", name: "Screen Recording",
                why: "See your screen, so it knows where to click.",
                pane: BrainModel.screenPane),
            OnboardingPermissionInfo(
                id: 2, icon: "mic.fill", name: "Microphone",
                why: "Hear you while you hold the talk key.",
                pane: BrainModel.microphonePane),
        ]
    }
}

/// Step 2 (Permissions page body): the Act / See / Hear hero tiles, then the
/// three rows — allowed ones folded to a single green line, the first missing
/// one open with its primary button (`DisclosureCore.PermissionFocus`), the
/// rest waiting below — plus the microphone Allow/Open Settings rule, the
/// Accessibility note and the "n of 3 allowed" footer note. Self-contained:
/// the shell owns the title, the footer buttons and the window.
struct OnboardingPermissionsStepView: View {
    @EnvironmentObject var model: BrainModel
    /// Called whenever the grant count changes (the shell's footer note).
    var onGrantedCountChanged: ((Int) -> Void)? = nil

    @State private var mic: OnboardingMicState = OnboardingMicState(
        AVCaptureDevice.authorizationStatus(for: .audio))
    @State private var requesting = false

    private var grants: [Bool] { [model.accessibilityGranted, model.screenGranted, model.micGranted] }
    private var grantedCount: Int { grants.filter { $0 }.count }
    private var focus: [PermissionFocus] { PermissionFocus.rows(grants) }
    private let rows = OnboardingPermissionInfo.all()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 10) {
                ForEach(rows) { info in
                    if focus[info.id] == .done {
                        permissionDone(info)
                    } else {
                        permissionRow(info, current: focus[info.id] == .current)
                    }
                }
            }
            if grantedCount < 3 {
                Text(OnboardingPermissionsCopy.notNowNote)
                    .font(.callout)
                    .foregroundStyle(OnboardingStyle.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            model.refreshPermissions()
            mic = OnboardingMicState(AVCaptureDevice.authorizationStatus(for: .audio))
            onGrantedCountChanged?(grantedCount)
        }
        .onChange(of: grantedCount) { _, count in
            mic = OnboardingMicState(AVCaptureDevice.authorizationStatus(for: .audio))
            onGrantedCountChanged?(count)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            mic = OnboardingMicState(AVCaptureDevice.authorizationStatus(for: .audio))
            model.refreshPermissions()
        }
    }

    /// An allowed permission, folded to one line.
    private func permissionDone(_ p: OnboardingPermissionInfo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: p.icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(OnboardingStyle.ink2)
                .frame(width: 28)
                .accessibilityHidden(true)
            Text(p.name).font(.body.weight(.semibold)).foregroundStyle(OnboardingStyle.ink)
            Spacer()
            OnboardingStatusTag(on: true, onText: "Allowed")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12).fill(OnboardingStyle.card))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(OnboardingStyle.ok, lineWidth: 1.5))
        .accessibilityElement(children: .ignore)
        .onboardingLabel("\(p.name): allowed")
    }

    private func permissionRow(_ p: OnboardingPermissionInfo, current: Bool) -> some View {
        let isMic = p.id == 2
        let granted = grants[p.id]
        let action = OnboardingPermissionsCopy.action(granted: granted, isMicrophone: isMic, mic: mic)
        return HStack(spacing: 14) {
            Image(systemName: p.icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(OnboardingStyle.ink)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10).fill(OnboardingStyle.surface))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.name).font(.title3.weight(.semibold)).foregroundStyle(OnboardingStyle.ink)
                Text(p.why)
                    .font(.callout)
                    .foregroundStyle(OnboardingStyle.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                if isMic, let note = OnboardingPermissionsCopy.micNote(mic) {
                    Text(note).font(.callout.weight(.semibold)).foregroundStyle(OnboardingStyle.ink)
                }
                if p.id == 0, let note = OnboardingControlPermission.note() {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(OnboardingStyle.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if p.id == 0, !granted,
                    let stale = OnboardingControlPermission.staleGrantNote(accessibility: granted)
                {
                    Text(stale)
                        .font(.callout)
                        .foregroundStyle(OnboardingStyle.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            OnboardingStatusTag(
                on: false, onText: "Allowed", offText: current ? "Next" : "Not yet"
            )
            .accessibilityElement(children: .ignore)
            .onboardingLabel("\(p.name): not allowed yet")
            if let title = OnboardingPermissionsCopy.buttonTitle(action) {
                rowButton(title, action: action, pane: p.pane, isMic: isMic, current: current)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(current ? OnboardingStyle.cardOn : OnboardingStyle.card))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(
                    current ? OnboardingStyle.action : OnboardingStyle.line,
                    lineWidth: current ? 2 : 1))
    }

    @ViewBuilder
    private func rowButton(
        _ title: String, action: OnboardingPermissionAction, pane: String, isMic: Bool, current: Bool
    ) -> some View {
        let hint =
            action == .allow
            ? "macOS asks you once"
            : "Opens Privacy & Security > \(pane == BrainModel.accessibilityPane ? "Accessibility" : pane == BrainModel.microphonePane ? "Microphone" : "Screen Recording"). Turn on OpenDive there."
        if current {
            Button(title) { perform(action, pane: pane, isMic: isMic) }
                .buttonStyle(OnboardingPrimaryButtonStyle())
                .disabled(requesting)
                .onboardingControl(
                    title == "Allow" ? "Allow Microphone" : "Open System Settings",
                    hint: hint)
        } else {
            Button(title) { perform(action, pane: pane, isMic: isMic) }
                .buttonStyle(OnboardingSecondaryButtonStyle())
                .disabled(requesting)
                .onboardingControl(
                    title == "Allow" ? "Allow Microphone" : "Open System Settings",
                    hint: hint)
        }
    }

    private func perform(_ action: OnboardingPermissionAction, pane: String, isMic: Bool) {
        switch action {
        case .allow:
            guard isMic, !requesting else { return }
            requesting = true
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    requesting = false
                    mic = OnboardingMicState(AVCaptureDevice.authorizationStatus(for: .audio))
                    model.micGranted = granted
                    model.refreshPermissions()
                }
            }
        case .openSettings:
            if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
        case .none:
            break
        }
    }
}

/// The page's Act / See / Hear tiles: a dashed ring while missing, a green
/// check once granted; purely decorative.
struct OnboardingPermissionTiles: View {
    let granted: [Bool]

    private let tiles: [(icon: String, word: String)] = [
        ("hand.tap.fill", "Act"), ("eye.fill", "See"), ("ear.fill", "Hear"),
    ]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(tiles.indices, id: \.self) { index in
                let tile = tiles[index]
                let on = index < granted.count && granted[index]
                VStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .stroke(
                                on ? Color.green : Color.secondary.opacity(0.5),
                                style: StrokeStyle(lineWidth: 2, dash: on ? [] : [5, 4])
                            )
                            .frame(width: 54, height: 54)
                        Image(systemName: tile.icon)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(on ? Color.green : Color.secondary)
                    }
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle.dashed")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(on ? Color.green : Color.secondary)
                            .background(Circle().fill(Color(NSColor.windowBackgroundColor)))
                            .offset(x: 5, y: -5)
                    }
                    Text(tile.word).font(.callout.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            Text(
                "Act \(granted.indices.contains(0) && granted[0] ? "allowed" : "not allowed yet"), "
                    + "See \(granted.indices.contains(1) && granted[1] ? "allowed" : "not allowed yet"), "
                    + "Hear \(granted.indices.contains(2) && granted[2] ? "allowed" : "not allowed yet")"))
    }
}
