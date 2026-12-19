import AppKit
import SwiftUI

/// Decorative hero for the consent page: a screen card pointing at the
/// recipient pill(s), or a single-app chip when private mode is chosen.
/// Purely decorative (`accessibilityHidden`); follows light and dark.
struct ShareArt: View {
    let recipients: [String]
    let privateApp: String?

    var body: some View {
        HStack(spacing: 22) {
            ZStack {
                if privateApp != nil {
                    // Every other window is blacked out before anything is sent.
                    RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.55))
                        .frame(width: 150, height: 96).offset(x: -46, y: -18)
                    RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.55))
                        .frame(width: 120, height: 80).offset(x: 62, y: 26)
                }
                MiniWindow(width: 190, height: 112) {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08))
                            .frame(width: 56, height: 72)
                        lines([96, 80, 104, 60])
                    }
                    .padding(10)
                }
                Text(privateApp.map { "Only \($0)" } ?? "Your screen")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9).frame(height: 22)
                    .background(Capsule().fill(Color(NSColor.controlBackgroundColor)))
                    .overlay(Capsule().stroke(Color.secondary.opacity(0.35)))
                    .offset(y: 64)
            }
            HStack(spacing: 6) {
                ForEach(0..<5) { _ in
                    Circle().fill(Color.secondary.opacity(0.6)).frame(width: 5, height: 5)
                }
                Image(systemName: "arrowtriangle.right.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                if recipients.isEmpty {
                    SkyChip(text: "This Mac only", icon: "desktopcomputer", on: true)
                } else {
                    ForEach(recipients.prefix(3), id: \.self) { name in
                        SkyChip(text: name, icon: "building.2.fill")
                    }
                    if recipients.count > 3 {
                        Text("+\(recipients.count - 3) more")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func lines(_ widths: [CGFloat]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(widths.indices, id: \.self) { i in
                Capsule().fill(Color.primary.opacity(0.1)).frame(width: widths[i], height: 5)
            }
        }
    }
}

/// White chip on the hero band, with an optional selected ring and check.
private struct SkyChip: View {
    let text: String
    var icon: String?
    var on = false

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
            }
            Text(text).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            if on {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.orange)
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 13).frame(height: 32)
        .background(Capsule().fill(Color(NSColor.controlBackgroundColor)))
        .overlay(Capsule().stroke(on ? Color.orange : Color.secondary.opacity(0.3), lineWidth: on ? 2 : 1))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 3)
        .fixedSize()
    }
}

/// A small app window in the hero illustration.
private struct MiniWindow<Content: View>: View {
    var width: CGFloat
    var height: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                ForEach([0xFF5F57, 0xFEBC2E, 0x28C840] as [UInt32], id: \.self) { hex in
                    Circle().fill(Color(hex: hex)).frame(width: 8, height: 8)
                }
            }
            .padding(.leading, 10).padding(.top, 9)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: width, height: height)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(NSColor.windowBackgroundColor)))
        .shadow(color: .black.opacity(0.14), radius: 14, y: 8)
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1)
    }
}
