import SwiftUI

/// Sidebar glyph: an active run (amber dots), done (green check) or failed
/// (red x).
struct RunGlyph: View {
    let state: String

    private var symbol: String {
        switch state {
        case "active": return "ellipsis.circle"
        case "done": return "checkmark.circle.fill"
        default: return "xmark.circle.fill"
        }
    }

    private var tint: Color {
        switch state {
        case "active": return .orange
        case "done": return .green
        default: return .red
        }
    }

    private var label: String {
        switch state {
        case "active": return "Active"
        case "done": return "Done"
        default: return "Failed"
        }
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13))
            .foregroundColor(tint)
            .frame(width: 16)
            .accessibilityLabel(label)
    }
}

/// One sidebar row: glyph, title, start time, duration.
struct HistoryRowView: View {
    let run: HistoryRun

    var body: some View {
        HStack(spacing: 8) {
            RunGlyph(state: run.state)
            VStack(alignment: .leading, spacing: 1) {
                Text(run.title)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(run.timeText)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 4)
            Text(HistoryFormat.durationText(run.duration))
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(.secondary)
        }
        .frame(height: 34)
        .help(run.task.isEmpty ? "Untitled task" : run.task)
        .accessibilityElement(children: .combine)
    }
}
