import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// "Diagnostic report" window: the text a person can paste into an issue,
/// with Copy and Save. Everything in it is built by `DiagnosticReport`.
///
/// `ShareView` remains only as
/// a compatibility alias for call sites outside this file (`AppDelegate`'s
/// status-menu "Diagnostic Report…" window); the consent screen is
/// `ConsentView` (CON-1).
struct DiagnosticReportWindow: View {
    @EnvironmentObject var model: BrainModel
    @State private var report = ""
    @State private var copied = false
    @State private var savedNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Diagnostic report").font(.headline)
            Text(DiagnosticReport.contents)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(report)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(NSColor.textBackgroundColor))
            .cornerRadius(6)
            HStack(spacing: 10) {
                Button("Copy report") { copy() }
                Button("Save…") { save() }
                Spacer()
                if copied {
                    Text("Copied").font(.caption).foregroundColor(.green)
                }
                if let savedNote {
                    Text(savedNote).font(.caption).foregroundColor(.secondary)
                }
                Button("Close") { NSApp.keyWindow?.performClose(nil) }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 460)
        .onAppear {
            if report.isEmpty { report = DiagnosticReport.collect(from: model) }
        }
    }

    private func copy() {
        if report.isEmpty { report = DiagnosticReport.collect(from: model) }
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(report, forType: .string)
        copied = true
        savedNote = nil
    }

    private func save() {
        if report.isEmpty { report = DiagnosticReport.collect(from: model) }
        let panel = NSSavePanel()
        panel.title = "Save Diagnostic Report"
        panel.nameFieldStringValue = "OpenDive-report.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try report.write(to: url, atomically: true, encoding: .utf8)
            savedNote = "Saved to \(url.lastPathComponent)"
            copied = false
        } catch {
            savedNote = "Could not save: \(error.localizedDescription)"
        }
    }
}

/// Compatibility alias until every caller uses `DiagnosticReportWindow`
/// (`AppDelegate` still names `ShareView()`); remove once it does.

/// Quick "Copy report" from the popover or Settings: no window, the report
/// lands on the pasteboard.
enum ReportActions {
    @discardableResult
    static func copy(from model: BrainModel) -> Bool {
        let text = DiagnosticReport.collect(from: model)
        let board = NSPasteboard.general
        board.clearContents()
        let ok = board.setString(text, forType: .string)
        if ok { AppLog.log("diagnostic report copied") }
        return ok
    }
}
