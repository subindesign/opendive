import SwiftUI

/// The six-clock colours: See / Send / Think / Act / App / Check, plus the
/// amber hold colour for time spent waiting on a confirmation.
enum ClockPalette {
    static let colors: [Color] = [
        Color.secondary,
        Color.secondary.opacity(0.45),
        Color.accentColor,
        Color.accentColor.opacity(0.55),
        Color.blue,
        Color.blue.opacity(0.45),
    ]
    static let wait = Color.orange
}

/// Amber diagonal stripes for time spent waiting on a confirmation.
struct Hatch: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .color(ClockPalette.wait.opacity(0.25)))
            var x: CGFloat = -size.height
            while x < size.width {
                var path = Path()
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                ctx.stroke(path, with: .color(ClockPalette.wait), lineWidth: 1.6)
                x += 4
            }
        }
    }
}

/// One action's stacked six-clock bar, scaled to the run's longest action.
/// Waited time is drawn as a hatch over the Act segment.
struct ClockBar: View {
    let action: HistoryAction
    let scale: Double
    var width: CGFloat = 230

    private var values: [Double] {
        [action.see, action.send, action.think, action.act, action.app, action.check]
    }

    var body: some View {
        HStack(spacing: 1) {
            ForEach(0..<6, id: \.self) { index in
                let w = barWidth(values[index])
                if w > 0 {
                    if index == 3, action.waitedMs > 0 {
                        let waitedWidth = min(w, barWidth(action.waitedMs))
                        HStack(spacing: 0) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(ClockPalette.colors[3])
                                .frame(width: max(1, w - waitedWidth))
                            Hatch()
                                .frame(width: waitedWidth)
                                .clipShape(RoundedRectangle(cornerRadius: 2))
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(ClockPalette.colors[index])
                            .frame(width: max(1.5, w))
                    }
                }
            }
        }
        .frame(width: width, height: 10, alignment: .leading)
    }

    private func barWidth(_ value: Double) -> CGFloat {
        let clamped = max(0, value / max(1, scale))
        return CGFloat(clamped) * width
    }
}

/// The clock-colour key plus the "Waited for you" hatch chip.
struct HistoryLegend: View {
    var body: some View {
        HStack(spacing: 12) {
            ForEach(0..<6, id: \.self) { index in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(ClockPalette.colors[index])
                        .frame(width: 8, height: 8)
                    Text(HistoryFormat.clockNames[index])
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            HStack(spacing: 4) {
                Hatch()
                    .frame(width: 8, height: 8)
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                Text("Waited for you")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .accessibilityHidden(true)
    }
}

/// One row in the History detail: number, canonical line, plain words, ok/x,
/// the stacked six-clock bar (hover shows each clock in ms), waited caption,
/// and the action's total seconds.
struct HistoryActionRow: View {
    let number: Int
    let action: HistoryAction
    let scale: Double

    private var values: [Double] {
        [action.see, action.send, action.think, action.act, action.app, action.check]
    }

    var body: some View {
        HStack(spacing: 10) {
            Text("\(number)")
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 16, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(action.line)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !action.text.isEmpty {
                    Text(action.text)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(width: 170, alignment: .leading)
            Image(systemName: action.ok ? "checkmark" : "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(action.ok ? .green : .red)
                .frame(width: 12)
                .help(action.ok ? "Succeeded" : "Did not run")
            VStack(alignment: .leading, spacing: 2) {
                ClockBar(action: action, scale: scale)
                if action.waitedMs > 0 {
                    Text(HistoryFormat.waitedText(action.waitedMs))
                        .font(.system(size: 9.5))
                        .foregroundColor(ClockPalette.wait)
                }
            }
            .help(HistoryFormat.tooltip(action))
            Spacer(minLength: 4)
            Text(HistoryFormat.actionTotalText(action.totalMs))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(.primary)
                .fixedSize()
                .frame(width: 58, alignment: .trailing)
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Action \(number), \(action.text), "
                + "\(String(format: "%.1f", action.totalMs / 1000)) seconds: "
                + "think \(Int(action.think)) milliseconds, act \(Int(action.act)) milliseconds")
    }
}
