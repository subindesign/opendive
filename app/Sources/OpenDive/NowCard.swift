import SwiftUI

/// POP-12: the run in progress — title, elapsed mm:ss, Stop, and one row per
/// step with a status glyph, "in N s" while a confirmation counts down, and
/// the step's time once it ends.
struct PopoverNowCard: View {
    let run: PopoverRun
    let waitingDeadline: Date?
    let stop: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            VStack(alignment: .leading, spacing: 8) {
                PopoverSectionHeader("Now")
                PopoverCard {
                    VStack(alignment: .leading, spacing: 0) {
                        header(now: context.date)
                            .padding(.bottom, 8)
                        if run.steps.isEmpty {
                            Text(run.isWaiting ? "Waiting for you" : "Starting…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .frame(height: 24)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            ZStack(alignment: .topLeading) {
                                Rectangle()
                                    .fill(Color.primary.opacity(0.14))
                                    .frame(width: 1)
                                    .padding(.leading, 7.5)
                                    .padding(.vertical, 8)
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(run.steps) { step in
                                        stepRow(step, now: context.date)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func header(now: Date) -> some View {
        HStack(spacing: 8) {
            Text(run.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            Text(PopoverFormat.elapsed(now.timeIntervalSince(run.started)))
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Elapsed time")
            Button(action: stop) {
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(PopoverStyle.failed)
                        .frame(width: 7, height: 7)
                    Text("Stop")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
                .overlay(Capsule().stroke(Color.primary.opacity(0.18), lineWidth: 0.5))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop task")
            .help("Stop the running task")
        }
    }

    private func stepRow(_ step: PopoverStep, now: Date) -> some View {
        HStack(spacing: 8) {
            PopoverStepGlyph(state: step.state, time: now.timeIntervalSinceReferenceDate)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
            Text(step.text)
                .font(
                    .system(
                        size: 12,
                        weight: step.state == .active || step.state == .waiting
                            ? .semibold : .regular)
                )
                .foregroundStyle(step.state == .todo ? Color.secondary : Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(step.note ?? step.line)
            Spacer(minLength: 4)
            trailing(step, now: now)
        }
        .frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityValue(
            "\(step.state.rawValue), \(PopoverFormat.stepTime(step.duration ?? 0)) seconds")
    }

    @ViewBuilder
    private func trailing(_ step: PopoverStep, now: Date) -> some View {
        if step.state == .waiting {
            if let deadline = waitingDeadline ?? run.waitingDeadline {
                Text("in \(PopoverFormat.countdown(until: deadline, now: now)) s")
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(PopoverStyle.waiting)
            } else {
                Text("waiting")
                    .font(.system(size: 11))
                    .foregroundStyle(PopoverStyle.waiting)
            }
        } else if let duration = step.duration {
            Text(PopoverFormat.stepTime(duration))
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}
