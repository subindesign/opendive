import AppKit
import Combine
import HotkeyCore
import SwiftUI

extension BrainConnection {
    /// Dot colour for the connection chip (and the Settings > General row).
    var tint: Color {
        switch self {
        case .connected: return .green
        case .connecting: return .yellow
        case .notReachable: return .red
        case .idle: return .gray
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: BrainModel
    @State private var hotkeySymbol = HotkeySpec.current().symbol

    var body: some View {
        // First-run onboarding is its own 720 x 700 window (AppDelegate): this
        // window stays usable from the start and never overlays it.
        content
            .frame(width: 480, height: 600)
            .onReceive(NotificationCenter.default.publisher(for: HotkeySpec.didChangeNotification)) { _ in
                hotkeySymbol = HotkeySpec.current().symbol
            }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let update = model.update, update.available { updateBanner(update) }
            if let message = model.updateMessage {
                Text(message).font(.caption).foregroundColor(.secondary)
            }
            HStack(spacing: 8) {
                Text("OpenDive").font(.headline)
                if let privateApp = model.privateAppName {
                    Label("Private: \(privateApp)", systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundColor(.orange)
                        .help("Private mode: only \(privateApp) is captured and read")
                }
                Spacer()
                // The menu-bar item that carries Settings… can be hidden by
                // macOS 26, so the window carries its own way in.
                Button {
                    NotificationCenter.default.post(name: .opendiveOpenSettings, object: nil)
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                        .font(.caption)
                }
                .keyboardShortcut(",", modifiers: .command)
                .help("Settings (⌘,) — model, voice, safety, privacy, shortcuts")
            }

            TextField("What should it do?", text: $model.task)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.start() }

            // The mode is the one switch that decides whether it acts at all:
            // dry-run only shows the plan, background and drive post input.
            Picker("Mode", selection: $model.mode) {
                Text("Dry-run").tag("dry-run")
                Text("Guide").tag("guide")
                Text("Background").tag("background")
                Text("Drive").tag("drive")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help(SettingsView.modeExplanation(model.mode))
            Text(SettingsView.modeExplanation(model.mode))
                .font(.caption)
                .foregroundColor(model.isLive ? .green : .orange)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                permissionChip("Accessibility", model.accessibilityGranted, BrainModel.accessibilityPane)
                permissionChip("Screen Recording", model.screenGranted, BrainModel.screenPane)
                permissionChip("Microphone", model.micGranted, BrainModel.microphonePane)
                Spacer()
            }

            HStack(spacing: 12) {
                Spacer()
                Button(model.listening ? "Stop talking" : "Talk") { model.toggleTalk() }
                    .disabled(model.running)
                Button("Run") { model.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.running || model.task.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Stop") { model.stop() }
                    .disabled(!model.running)
                // Always-on voice + screen session (`opendive live`): its own
                // child process, independent of the task run, so never disabled
                // by `model.running`.
                Button(model.liveRunning ? "Stop live" : "Live") {
                    if model.liveRunning {
                        model.stopLive()
                    } else {
                        model.startLive()
                    }
                }
                .foregroundColor(model.liveRunning ? .red : nil)
                .help(
                    model.liveRunning
                        ? "Stop the live voice + screen session"
                        : "Start an always-on voice + screen session — needs the live provider + GEMINI_API_KEY/OPENAI_API_KEY and the Microphone"
                )
            }

            if let confirm = model.pendingConfirm {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Run \(confirm.line)?").font(.system(size: 12, weight: .semibold))
                    Text("\(confirm.code): \(confirm.reason)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    HStack {
                        Button("Yes, run it") { model.answer(true) }
                        Button("No") { model.answer(false) }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.yellow.opacity(0.18))
                .cornerRadius(6)
            }

            ScrollView {
                Text(model.log)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(NSColor.textBackgroundColor))
            .cornerRadius(6)

            HStack(spacing: 8) {
                connectionChip
                Text(model.status).font(.caption).foregroundColor(.secondary).lineLimit(1)
                Spacer()
                Text("hold \(hotkeySymbol) to talk")
                    .font(.caption).foregroundColor(.secondary)
                Button("Quit") { NSApp.terminate(nil) }
                    .font(.caption)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// "OpenDive <v> is available" with a Download button (the release page).
    private func updateBanner(_ update: UpdateCheck) -> some View {
        HStack(spacing: 8) {
            Text("OpenDive \(update.latest ?? "?") is available").font(.caption).bold()
            Spacer()
            Button("Download") {
                if let link = update.url, let url = URL(string: link) { NSWorkspace.shared.open(url) }
            }
            .font(.caption)
            Button("Dismiss") { model.update = nil }
                .font(.caption)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.15))
        .cornerRadius(6)
    }

    /// Green tick when the grant is in place; amber "grant" opens the pane.
    private func permissionChip(_ name: String, _ granted: Bool, _ pane: String) -> some View {
        Button {
            if !granted, let url = URL(string: pane) { NSWorkspace.shared.open(url) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                Text(granted ? name : "grant \(name)")
            }
            .font(.system(size: 11))
            .foregroundColor(granted ? .green : .orange)
        }
        .buttonStyle(.plain)
        .help(granted ? "\(name): granted" : "\(name): missing — click to open System Settings")
    }

    /// Brain connection state: green Connected, yellow Connecting…, red Not
    /// reachable (with Retry), grey Idle. The help text carries the reason a
    /// connection failed (e.g. auto-start off and no remote brain).
    private var connectionChip: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(model.connection.tint)
                .frame(width: 7, height: 7)
            Text(model.connection.label)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            if model.connection == .notReachable {
                Button("Retry") { model.retryConnection() }
                    .font(.system(size: 11))
                    .controlSize(.mini)
                    .help("Try to connect to the brain again")
            }
        }
        .help(model.connectionReason ?? "Brain: \(model.connection.label)")
    }
}
