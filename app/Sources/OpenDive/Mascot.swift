import AppKit
import SwiftUI

/// What the Listening pill shows: a caption and the character's mood.
final class MascotState: ObservableObject {
    @Published var caption: String = "Listening"
    @Published var mood: MascotMood = .listening
}

/// The always-listening pill at the top of the screen: the Dive character, a
/// caption and a stop button. Idle it says "Listening"; while the session
/// works it says "Working…" (or the text of a `say`) and the character puts
/// on its focused working face — then it settles back to "Listening".
struct MascotView: View {
    @ObservedObject var state: MascotState
    var reduceMotion: Bool = false
    let onStop: () -> Void

    var body: some View {
        VStack(spacing: -1) {
            // The Maltipoo sprite sits above the pill, paws resting on its top edge.
            MascotFramesView(mood: state.mood, reduceMotion: reduceMotion)
                .frame(width: 112, height: 105)
            HStack(spacing: 8) {
                Text(state.caption)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(DiveCharacter.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 280, alignment: .leading)
                Button(action: onStop) {
                    ZStack {
                        Circle()
                            .fill(DiveCharacter.ink)
                            .frame(width: 22, height: 22)
                        RoundedRectangle(cornerRadius: 2.5)
                            .fill(Color.white)
                            .frame(width: 8, height: 8)
                    }
                }
                .buttonStyle(.plain)
                .help("Stop listening (Esc×2 also stops)")
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(0.86)))
            .overlay(Capsule().stroke(Color.white.opacity(0.85), lineWidth: 0.65))
            .shadow(color: .black.opacity(0.16), radius: 4, y: -1)
        }
        .fixedSize()
    }
}

/// The floating Listening panel: top-centre of the main screen (just under
/// the menu bar), above other windows on every Space; clickable (the stop
/// button needs the clicks), non-activating so pressing it never brings the
/// app forward.
final class MascotController {
    private let model: BrainModel
    private let state = MascotState()
    private var panel: NSPanel?
    private var visible = false
    private var settle: DispatchWorkItem?

    init(model: BrainModel) {
        self.model = model
    }

    func show(caption: String = "Listening") {
        if panel == nil { build(caption: caption) }
        state.mood = .listening
        state.caption = caption
        guard let panel else { return }
        if !visible {
            visible = true
            panel.orderFrontRegardless()
            AppLog.log("mascot show")
        }
        place()
    }

    func hide() {
        settle?.cancel()
        guard visible else { return }
        visible = false
        panel?.orderOut(nil)
        AppLog.log("mascot hide")
    }

    /// Live UI events (the same `onEvent` vocabulary the overlay handles):
    /// a command makes the pill say "Working…", a `say` shows its text, and a
    /// quiet moment later it settles back to "Listening".
    func handle(_ type: String, _ dict: [String: Any]) {
        guard visible else { return }
        switch type {
        case "command":
            set(mood: .working, caption: "Working…")
            settleLater(after: 2.5)
        case "say":
            let text = (dict["text"] as? String) ?? ""
            if !text.isEmpty {
                set(mood: .working, caption: text)
                settleLater(after: 3.0)
            }
        case "outcome":
            settleLater(after: 1.2)
        case "rejected":
            set(mood: .working, caption: "Hmm…")
            settleLater(after: 1.5)
        case "transcript":
            settle?.cancel()
            set(mood: .listening, caption: "Listening")
        case "start":
            set(mood: .working, caption: "Thinking…")
            settleLater(after: 3.0)
        case "end":
            settle?.cancel()
            set(mood: .listening, caption: "Listening")
        default:
            break
        }
    }

    private func set(mood: MascotMood, caption: String) {
        guard state.caption != caption || state.mood != mood else { return }
        state.mood = mood
        state.caption = caption
        AppLog.log("mascot caption: \(caption)")
        place()
    }

    /// After `seconds` of quiet the pill goes back to its listening face.
    private func settleLater(after seconds: TimeInterval) {
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.visible else { return }
            self.set(mood: .listening, caption: "Listening")
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func build(caption: String) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let view = MascotView(
            state: state,
            reduceMotion: reduceMotion,
            onStop: { [weak self] in self?.model.alwaysListen = false }
        )
        state.caption = caption
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 176, height: 40)
        let p = OverlayPanel(
            contentRect: host.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.ignoresMouseEvents = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.contentView = host
        panel = p
    }

    /// Top-centre, just below the menu bar (visibleFrame already excludes it),
    /// sized to the caption (the pill grows with a `say` text).
    private func place() {
        guard let panel, let host = panel.contentView as? NSHostingView<MascotView> else { return }
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let width = min(max(fit.width, 150), 420)
        let height = max(fit.height, 36)
        guard let screen = NSScreen.main else { return }
        let frame = screen.visibleFrame
        panel.setFrame(
            NSRect(
                x: frame.midX - width / 2, y: frame.maxY - height - 6, width: width,
                height: height),
            display: true)
    }
}
