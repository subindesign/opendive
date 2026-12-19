import SwiftUI

/// OpenDive's character: **Dive**, a soft cream pebble with rosy cheeks, a
/// little smile and a diver's mask pushed up on its forehead. Drawn in
/// SwiftUI so the same shapes animate in the Listening pill and scale to the
/// app icon.
///
/// Animation: the body breathes, the eyes blink, sonar rings pulse out while
/// it listens, and little bubbles rise (it is a diver). Everything stops for
/// Reduce Motion.
/// What the character is doing: listening (sonar rings, relaxed smile) or
/// working (mask down, focused eyes, a little "o" mouth — no sonar).
enum MascotMood {
    case listening
    case working
}

struct DiveCharacter: View {
    var size: CGFloat = 44
    var listening: Bool = true
    var showGoggles: Bool = true
    var reduceMotion: Bool = false
    var mood: MascotMood = .listening

    @State private var breathe = false
    @State private var pulse = false
    @State private var blink = false
    @State private var bubbles = false

    // Brand palette (docs/assets/brand/README.md)
    static let creamTop = Color(red: 1.00, green: 0.96, blue: 0.89)
    static let creamMid = Color(red: 0.98, green: 0.88, blue: 0.74)
    static let creamLow = Color(red: 0.93, green: 0.78, blue: 0.62)
    static let ink = Color(red: 0.17, green: 0.14, blue: 0.13)
    static let blush = Color(red: 0.96, green: 0.64, blue: 0.55)
    static let teal = Color(red: 0.09, green: 0.38, blue: 0.36)
    static let brass = Color(red: 0.91, green: 0.66, blue: 0.28)

    var body: some View {
        ZStack {
            if listening && mood == .listening && !reduceMotion { sonar }
            bubblesView
            bodyShape
                .fill(
                    LinearGradient(
                        colors: [DiveCharacter.creamTop, DiveCharacter.creamMid, DiveCharacter.creamLow],
                        startPoint: .top, endPoint: .bottom)
                )
                .overlay(bodyShape.stroke(DiveCharacter.ink.opacity(0.10), lineWidth: size * 0.015))
                .overlay(
                    // top-left sheen
                    Ellipse()
                        .fill(Color.white.opacity(0.35))
                        .frame(width: size * 0.34, height: size * 0.18)
                        .blur(radius: size * 0.04)
                        .offset(x: -size * 0.16, y: -size * 0.24)
                )
                .scaleEffect(x: breathe ? 1.02 : 0.985, y: breathe ? 1.03 : 0.975, anchor: .bottom)
                .shadow(color: Color.black.opacity(0.16), radius: size * 0.08, y: size * 0.04)

            if showGoggles { goggles }
            face
        }
        .frame(width: size, height: size)
        .onAppear(perform: start)
    }

    // MARK: layers

    private var bodyShape: some Shape {
        RoundedRectangle(cornerRadius: size * 0.42, style: .continuous)
    }

    private var sonar: some View {
        ZStack {
            ForEach(0..<2, id: \.self) { index in
                Circle()
                    .stroke(DiveCharacter.teal.opacity(0.45), lineWidth: size * 0.03)
                    .scaleEffect(pulse ? 1.45 : 0.75)
                    .opacity(pulse ? 0 : 0.9)
                    .animation(
                        .easeOut(duration: 1.8).repeatForever(autoreverses: false)
                            .delay(Double(index) * 0.9),
                        value: pulse)
            }
        }
    }

    private var bubblesView: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.white.opacity(0.7))
                    .frame(width: size * (0.07 + 0.02 * CGFloat(index)))
                    .offset(
                        x: size * (0.30 + 0.10 * CGFloat(index % 2)),
                        y: bubbles ? -size * 0.62 : size * 0.30)
                    .opacity(bubbles ? 0 : 0.8)
                    .animation(
                        .easeOut(duration: 2.4).repeatForever(autoreverses: false)
                            .delay(Double(index) * 0.8),
                        value: bubbles)
            }
        }
    }

    private var face: some View {
        VStack(spacing: size * 0.045) {
            HStack(spacing: size * 0.20) {
                eye
                eye
            }
            .padding(.top, size * 0.10)

            if mood == .working {
                // a small focused "o" mouth
                Circle()
                    .stroke(DiveCharacter.ink, lineWidth: size * 0.045)
                    .frame(width: size * 0.115, height: size * 0.115)
            } else {
                // the smile: a small arc
                SmileShape()
                    .stroke(
                        DiveCharacter.ink,
                        style: StrokeStyle(lineWidth: size * 0.05, lineCap: .round)
                    )
                    .frame(width: size * 0.20, height: size * 0.10)
            }
        }
        .overlay(
            HStack(spacing: size * 0.42) {
                cheek
                cheek
            }
            .offset(y: size * 0.16)
        )
    }

    private var eye: some View {
        ZStack(alignment: .topTrailing) {
            Capsule()
                .fill(DiveCharacter.ink)
                .frame(width: size * 0.115, height: size * 0.155)
                .scaleEffect(
                    x: 1, y: blink ? 0.12 : (mood == .working ? 0.74 : 1), anchor: .center
                )
                .animation(.easeInOut(duration: 0.09), value: blink)
            Circle()
                .fill(Color.white)
                .frame(width: size * 0.045, height: size * 0.045)
                .offset(x: size * 0.012, y: size * 0.035)
                .opacity(blink ? 0 : 0.95)
        }
    }

    private var cheek: some View {
        Ellipse()
            .fill(DiveCharacter.blush.opacity(0.6))
            .frame(width: size * 0.17, height: size * 0.11)
            .blur(radius: size * 0.03)
    }

    private var goggles: some View {
        // A diver's mask pushed up on the forehead: brass rim, teal glass.
        ZStack {
            Capsule()
                .fill(DiveCharacter.teal.opacity(0.85))
                .frame(width: size * 0.52, height: size * 0.22)
                .overlay(Capsule().stroke(DiveCharacter.brass, lineWidth: size * 0.045))
                .overlay(
                    Capsule()
                        .fill(Color.white.opacity(0.35))
                        .frame(width: size * 0.22, height: size * 0.05)
                        .offset(x: -size * 0.09, y: -size * 0.035)
                )
        }
        .offset(y: -size * 0.30)
        .rotationEffect(.degrees(-4))
    }

    // MARK: animation

    private func start() {
        guard !reduceMotion else { return }
        withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { breathe = true }
        pulse = true
        bubbles = true
        scheduleBlink()
    }

    private func scheduleBlink() {
        Task { @MainActor in
            while true {
                try? await Task.sleep(nanoseconds: 2_600_000_000)
                blink = true
                try? await Task.sleep(nanoseconds: 130_000_000)
                blink = false
                // an occasional double blink
                try? await Task.sleep(nanoseconds: 320_000_000)
                if Bool.random() {
                    blink = true
                    try? await Task.sleep(nanoseconds: 110_000_000)
                    blink = false
                }
            }
        }
    }
}

/// A little upward smile: a downward-bowed arc.
struct SmileShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: rect.midX, y: rect.maxY * 1.5))
        return path
    }
}
