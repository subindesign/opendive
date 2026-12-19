import SwiftUI

/// POP-13: up to three finished runs, newest first — done/failed glyph, title,
/// duration and relative age — with "See all" opening History and the empty
/// state "Nothing yet. Ask for something above.".
struct PopoverRecentCard: View {
    let runs: [PopoverRunSummary]
    let openHistory: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PopoverSectionHeader(
                "Recent",
                trailing: AnyView(
                    Button("See all", action: openHistory)
                        .buttonStyle(PopoverLinkButton())
                        .help("Open History")))
            if runs.isEmpty {
                Text(PopoverCopy.emptyRecent)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 26)
                    .accessibilityLabel(PopoverCopy.emptyRecent)
            } else {
                ForEach(runs) { run in
                    row(run)
                }
            }
        }
    }

    private func row(_ run: PopoverRunSummary) -> some View {
        HStack(spacing: 8) {
            PopoverStepGlyph(state: run.landed ? .done : .failed)
            Text(run.title)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            Text(PopoverFormat.duration(run.duration))
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(.secondary)
            Text(PopoverFormat.ago(run.started))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
        .frame(height: 26)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(run.landed ? "Done" : "Failed"): \(run.title), \(PopoverFormat.duration(run.duration)) ago"
        )
    }
}
