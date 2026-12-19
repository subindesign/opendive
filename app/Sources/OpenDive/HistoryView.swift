import AppKit
import SwiftUI

extension Notification.Name {
    /// Posted by History's "Replay in Dry-run": the app should bring its
    /// progress view (the popover) to the front.
    static let opendiveHistoryReplay = Notification.Name("opendive.historyReplay")
}

/// History (⌘Y): tasks grouped by day with a search field, and a detail view
/// with the task header, brain notes, the six-clock legend, one row per
/// action with its stacked clock bar and wait hatch, Replay in Dry-run and
/// Copy log. Local brains read `~/.opendive/runs/run-*.jsonl` (up to 200
/// runs); remote brains ask the brain over `history.list` (summaries only).
struct HistoryView: View {
    @EnvironmentObject var model: BrainModel
    @State private var runs: [HistoryRun] = []
    @State private var selectedId: String?
    @State private var query = ""
    @State private var errorMessage: String?
    @State private var loading = false
    @State private var loaded = false
    @State private var copied = false

    private var visibleRuns: [HistoryRun] { HistoryFormat.filter(runs, matching: query) }

    private var groups: [(title: String, runs: [HistoryRun])] {
        HistoryFormat.groups(visibleRuns)
    }

    private var selectedRun: HistoryRun? {
        HistoryFormat.detailRun(from: runs, matching: query, selection: selectedId)
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .frame(width: 780, height: 520)
        .onAppear {
            if !loaded {
                loaded = true
                refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
            note in
            guard let window = note.object as? NSWindow,
                window.title.contains("History")
            else { return }
            if loaded { refresh() }
        }
    }

    // MARK: sidebar

    private var sidebar: some View {
        List(selection: $selectedId) {
            ForEach(groups, id: \.title) { group in
                Section(group.title) {
                    ForEach(group.runs) { run in
                        HistoryRowView(run: run).tag(run.id)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $query, placement: .sidebar, prompt: "Search tasks")
        .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 280)
    }

    // MARK: detail

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage {
                errorBanner(errorMessage)
            }
            if let run = selectedRun {
                runDetail(run)
            } else {
                Text(
                    HistoryFormat.emptyMessage(
                        runs: runs, query: query, loading: loading)
                )
                .font(.callout)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(message).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundColor(.orange)
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .cornerRadius(6)
        .padding([.horizontal, .top], 12)
    }

    private func runDetail(_ run: HistoryRun) -> some View {
        let scale = max(1.0, run.actions.map(\.totalMs).max() ?? 1.0)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(run.title)
                        .font(.title2)
                        .fontWeight(.semibold)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Text(HistoryFormat.meta(run))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if !run.notes.isEmpty {
                    Text(run.notes.joined(separator: " "))
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
                }
                HistoryLegend()
                if run.actions.isEmpty {
                    Text(
                        run.isLocal
                            ? "No actions recorded for this run."
                            : "Per-action timings are only available for local runs."
                    )
                    .font(.caption)
                    .foregroundColor(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(run.actions.enumerated()), id: \.element.id) { index, action in
                            HistoryActionRow(number: index + 1, action: action, scale: scale)
                            if index < run.actions.count - 1 { Divider() }
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button("Replay in Dry-run") { replay(run) }
                        .disabled(
                            model.connection == .notReachable || model.running || run.task.isEmpty
                        )
                        .help(replayHelp(run))
                    Button("Copy log") { copyLog(run) }
                        .disabled(run.actions.isEmpty)
                        .help("Copy each action's line and total seconds")
                    if copied {
                        Text("Copied").font(.caption).foregroundColor(.green)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func replayHelp(_ run: HistoryRun) -> String {
        if run.task.isEmpty { return "This run has no task text to replay." }
        if model.running { return "A task is already running." }
        if model.connection == .notReachable { return "The brain is not reachable." }
        return "Ask this task again in dry-run; it is never remembered"
    }

    // MARK: actions

    /// Re-ask the task in dry-run: the mode is forced to dry-run, the task is
    /// sent again (the app's memory recording must skip replays), and the
    /// progress is brought forward (the popover listens for this notification).
    private func replay(_ run: HistoryRun) {
        guard !run.task.isEmpty else { return }
        model.mode = "dry-run"
        model.task = run.task
        NotificationCenter.default.post(name: .opendiveHistoryReplay, object: nil)
        model.run(taskText: run.task)
        copied = false
        NSApp.activate(ignoringOtherApps: true)
    }

    private func copyLog(_ run: HistoryRun) {
        let text = HistoryFormat.copyLog(run)
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            copied = false
        }
    }

    // MARK: loading

    private func refresh() {
        errorMessage = nil
        if model.isRemoteBrain {
            loading = true
            model.requestHistory(limit: 100) { result in
                loading = false
                switch result {
                case .success(let rows):
                    runs = HistoryStore.remoteRuns(rows)
                    syncSelection()
                case .failure(let message):
                    errorMessage = message
                }
            }
        } else {
            loading = false
            runs = HistoryStore.loadLocal()
            syncSelection()
        }
    }

    private func syncSelection() {
        if let selectedId, runs.contains(where: { $0.id == selectedId }) { return }
        selectedId = HistoryFormat.detailRun(from: runs, matching: query, selection: nil)?.id
    }
}
