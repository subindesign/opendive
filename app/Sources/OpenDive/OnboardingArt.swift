import AppKit
import SwiftUI

/// Decorative art for the onboarding sky band (ONB-42). Hidden from VoiceOver:
/// every fact it shows is also in text.

private let paper = Color(nsColor: NSColor(rgb: 0xFFFFFF))
private let paperInk = Color(nsColor: NSColor(rgb: 0x15171C))
private let paperInk2 = Color(nsColor: NSColor(rgb: 0x50555F))
private let ok = Color(nsColor: NSColor(rgb: 0x137A50))

/// The permissions page's Act / See / Hear tiles on the sky: a dashed ring
/// while missing, a green check once granted. Purely decorative.
struct OnboardingPermissionsArt: View {
    let granted: [Bool]

    private let tiles: [(icon: String, word: String)] = [
        ("hand.tap.fill", "Act"), ("rectangle.dashed.badge.record", "See"), ("mic.fill", "Hear"),
    ]

    var body: some View {
        HStack(spacing: 26) {
            ForEach(tiles.indices, id: \.self) { index in
                let tile = tiles[index]
                let on = granted.indices.contains(index) && granted[index]
                VStack(spacing: 8) {
                    Image(systemName: tile.icon)
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(paperInk)
                        .frame(width: 72, height: 72)
                        .background(RoundedRectangle(cornerRadius: 18).fill(paper))
                        .overlay(alignment: .topTrailing) {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle.dashed")
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(on ? ok : paperInk2)
                                .background(Circle().fill(paper))
                                .offset(x: 7, y: -7)
                        }
                        .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
                    Text(tile.word)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(paperInk)
                        .padding(.horizontal, 9).frame(height: 22)
                        .background(Capsule().fill(paper.opacity(0.9)))
                }
            }
        }
        .environment(\.colorScheme, .light)
    }
}
