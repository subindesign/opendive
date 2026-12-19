import AppKit
import SwiftUI

/// OV-6: a self-contained "Directory" backdrop for overlay demos and
/// screenshots — a sample search window drawn by the app itself, so a capture
/// never includes the user's own windows or data. Used by `OverlayDemo`
/// (`OpenDive --overlay-demo`) and by the onboarding/overlay previews.
struct DemoStageView: View {
    @ObservedObject var card: DemoCard

    private let ink = Color(red: 0.08, green: 0.09, blue: 0.11)
    private let muted = Color(red: 0.35, green: 0.38, blue: 0.43)

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.80, green: 0.88, blue: 0.97), Color(red: 0.95, green: 0.97, blue: 1.0)],
                startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 11, height: 11)
                    Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 11, height: 11)
                    Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.25)).frame(width: 11, height: 11)
                    Spacer()
                }
                Text("Directory")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(ink)
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(muted)
                        Text(card.query.isEmpty ? "Search" : card.query)
                            .font(.system(size: 13))
                            .foregroundStyle(card.query.isEmpty ? muted : ink)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .frame(width: 220, height: 26)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.white))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(Color.black.opacity(card.query.isEmpty ? 0.12 : 0.35), lineWidth: card.query.isEmpty ? 0.5 : 1.5))
                    Text("Search")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ink)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color(red: 0.95, green: 0.95, blue: 0.96)))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.black.opacity(0.12), lineWidth: 0.5))
                }
                Text(card.result)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(muted)
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    row("Jev Lindqvist", "Designer · Sydney")
                    row("Jev Marlow", "Engineer · Melbourne")
                    row("Jevons, Ada", "Founder · Auckland")
                }
                Spacer()
            }
            .padding(16)
            .frame(width: 360, height: 190)
            .background(
                RoundedRectangle(cornerRadius: 12).fill(Color.white)
                    .shadow(color: Color(white: 0, opacity: 0.18), radius: 20, y: 12)
            )
            .environment(\.colorScheme, .light)
            .offset(x: -60, y: -20)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Demo stage: a sample Directory search window")
    }

    private func row(_ name: String, _ detail: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(Color(red: 0.80, green: 0.88, blue: 0.97)).frame(width: 14, height: 14)
            Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(ink)
            Text(detail).font(.system(size: 11)).foregroundStyle(muted)
            Spacer()
        }
    }
}

/// The stage's tiny state: the query shown in the field and the result line.
final class DemoCard: ObservableObject {
    @Published var query = ""
    @Published var result = "No search yet"
    init() {}
}

/// `OpenDive --overlay-demo [--state idle|listening|thinking|working|paused|error|done|all]`
/// `[--state a,b] [--seconds N]`: shows the Directory stage full screen and
/// walks the real `OverlayController` through the states on top of it. Each
/// state is logged as `overlay demo: <state>` so a script can `screencapture`
/// it the way `scripts/overlay_tour.sh` does for the tour. Exits 0 when the
/// last state has been shown.
enum OverlayDemo {
    static var keep: [AnyObject] = []
    static let allStates = ["idle", "listening", "thinking", "working", "paused", "error", "done"]

    static func run(argv: [String]) {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let seconds = Double(option("--seconds", in: argv) ?? "") ?? 1.6
        let only = option("--state", in: argv)
        let chosen =
            only.map { $0 == "all" ? allStates : $0.split(separator: ",").map(String.init) } ?? allStates
        let card = DemoCard()
        let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let stage = NSWindow(
            contentRect: screen, styleMask: [.borderless], backing: .buffered, defer: false)
        stage.level = .floating
        stage.isOpaque = true
        stage.backgroundColor = .white
        stage.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: DemoStageView(card: card))
        host.frame = NSRect(origin: .zero, size: screen.size)
        stage.contentView = host
        stage.setFrame(screen, display: true)
        stage.orderFrontRegardless()
        keep.append(stage)
        let overlay = OverlayController()
        keep.append(overlay)
        var index = 0
        func nextState() {
            guard index < chosen.count else {
                AppLog.log("overlay demo: finished")
                exit(0)
            }
            let state = chosen[index]
            index += 1
            apply(state, card: card, overlay: overlay, screenSize: screen.size)
            AppLog.log("overlay demo: \(state)")
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { nextState() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { nextState() }
        app.run()
    }

    /// Puts one overlay state on the stage. Public overlay entry points only
    /// (`handle`, `idle`, `listening`, `setLevel`, `paused`, `fail`).
    static func apply(_ state: String, card: DemoCard, overlay: OverlayController, screenSize: CGSize) {
        overlay.handle("frame", ["width": Double(screenSize.width), "height": Double(screenSize.height)])
        switch state {
        case "idle":
            card.query = ""
            card.result = "No search yet"
            overlay.idle()
        case "listening":
            card.query = ""
            card.result = "No search yet"
            overlay.listening(transcript: "search for Jev")
            overlay.setLevel(0.6)
        case "thinking":
            card.query = ""
            card.result = "No search yet"
            overlay.handle("start", ["task": "Search for Jev", "live": false])
        case "working":
            card.query = "Jev"
            card.result = "Results for: Jev"
            overlay.handle("command", ["line": "click 712 116"])
        case "paused":
            overlay.paused()
        case "error":
            overlay.fail("Can't find Search")
        case "done":
            overlay.handle("say", ["text": "Found one result: Jev Lindqvist"])
            overlay.handle("end", ["stop": "done", "turns": 3, "commands": 4])
        default:
            break
        }
    }

    static func option(_ flag: String, in argv: [String]) -> String? {
        guard let i = argv.firstIndex(of: flag), i + 1 < argv.count else { return nil }
        return argv[i + 1]
    }
}
