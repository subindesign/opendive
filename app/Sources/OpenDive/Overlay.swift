import AppKit
import Combine
import SwiftUI

/// The seven companion states (their raw values stay the compatible strings
/// read from `CompanionState.status`).
enum CompanionStatus: String, Equatable, CaseIterable {
    case idle
    case listening
    case thinking
    case working
    case paused
    case error
    case done

    /// The word on the label pill under the companion.
    var word: String {
        switch self {
        case .idle: return "Idle"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .working: return "Working"
        case .paused: return "Paused"
        case .error: return "Error"
        case .done: return "Done"
        }
    }

    /// The state's colour: the dot on the label pill and the companion mark.
    var tint: Color {
        switch self {
        case .listening: return Color(red: 1.0, green: 0.3, blue: 0.25)
        case .thinking: return Color(red: 0.45, green: 0.65, blue: 1.0)
        case .working: return Color(red: 1.0, green: 0.55, blue: 0.15)
        case .paused: return Color(red: 1.0, green: 0.78, blue: 0.25)
        case .error: return Color(red: 1.0, green: 0.32, blue: 0.28)
        case .done: return Color(red: 0.3, green: 0.85, blue: 0.5)
        case .idle: return .gray
        }
    }
}

/// What the cursor companion shows while you talk and while the agent works.
final class CompanionState: ObservableObject {
    /// "idle" | "listening" | "thinking" | "working" | "paused" | "error" | "done"
    @Published var status: String = CompanionStatus.idle.rawValue
    @Published var caption: String = ""
    @Published var detail: String = ""
    /// Normalised microphone level 0...1 while listening: ring scale/opacity.
    @Published var level: Float = 0
    /// System Reduce Motion: every state renders statically (no motion).
    @Published var reduceMotion: Bool =
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    /// System Increase Contrast: stronger surfaces and strokes everywhere.
    @Published var increaseContrast: Bool =
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    /// Incremented on every failure so the pill shakes exactly once per error.
    @Published var errorTick: Int = 0

    var phase: CompanionStatus { CompanionStatus(rawValue: status) ?? .idle }
}

struct CompanionView: View {
    @ObservedObject var state: CompanionState

    @State private var shakePhase: CGFloat = 0
    @State private var settleScale: CGFloat = 1

    private var contrast: Bool { state.increaseContrast }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            indicator
            VStack(alignment: .leading, spacing: 3) {
                captionView
                if !state.detail.isEmpty {
                    Text(state.detail)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.white.opacity(contrast ? 0.9 : 0.6))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(width: OverlayLayout.companionSize.width, height: OverlayLayout.companionSize.height, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 13)
                .fill(Color.black.opacity(contrast ? 0.95 : 0.84))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .stroke(
                    Color.white.opacity(contrast ? 0.55 : 0.14),
                    lineWidth: contrast ? 1.2 : 0.5)
        )
        .modifier(ShakeEffect(animatableData: state.reduceMotion ? 0 : shakePhase))
        .onChange(of: state.errorTick) { _, _ in
            guard !state.reduceMotion else { return }
            shakePhase = 0
            withAnimation(.linear(duration: 0.42)) { shakePhase = 1 }
        }
        .onChange(of: state.status) { _, newStatus in
            guard newStatus == CompanionStatus.done.rawValue, !state.reduceMotion else { return }
            settleScale = 1.45
            withAnimation(.spring(response: 0.35, dampingFraction: 0.55)) { settleScale = 1 }
        }
    }

    // MARK: indicator (dot / check mark / listening rings)

    private var indicator: some View {
        ZStack {
            if state.phase == .listening {
                ListeningRings(level: state.level, reduceMotion: state.reduceMotion)
                    .frame(width: 12, height: 12)
            }
            statusMark
        }
        .frame(width: 10, height: 16, alignment: .center)
        .padding(.top, 3)
    }

    @ViewBuilder private var statusMark: some View {
        switch state.phase {
        case .done:
            Text("✓")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(statusColor)
                .scaleEffect(state.reduceMotion ? 1 : settleScale)
        case .idle:
            BreathingDot(color: statusColor, animate: !state.reduceMotion)
        default:
            Circle().fill(statusColor).frame(width: 8, height: 8)
        }
    }

    // MARK: caption (text stays primary; motion is only decoration)

    @ViewBuilder private var captionView: some View {
        if state.phase == .thinking && !state.reduceMotion {
            ShimmerText(text: captionText)
        } else if state.caption.isEmpty {
            Text(state.status)
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(contrast ? 0.9 : 0.65))
        } else {
            Text(captionText)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var captionText: String {
        state.caption.isEmpty ? state.status : state.caption
    }

    private var statusColor: Color {
        state.phase.tint
    }
}

/// One horizontal shake: animatableData 0 → 1 runs a few swings.
struct ShakeEffect: GeometryEffect {
    var amount: CGFloat = 6
    var swings: CGFloat = 3
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let dx = amount * sin(animatableData * .pi * 2 * swings)
        return ProjectionTransform(CGAffineTransform(translationX: dx, y: 0))
    }
}

/// Idle: a gentle breathe (scale/opacity); static under Reduce Motion.
struct BreathingDot: View {
    let color: Color
    let animate: Bool

    @ViewBuilder var body: some View {
        if animate {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let breath = CGFloat(0.5 + 0.5 * sin(t * 2.0))
                Circle()
                    .fill(color.opacity(0.55 + 0.45 * Double(breath)))
                    .frame(width: 8, height: 8)
                    .scaleEffect(1 + 0.22 * breath)
            }
        } else {
            Circle().fill(color).frame(width: 8, height: 8)
        }
    }
}

/// Listening: rings around the dot driven by the mic level; a slow fallback
/// pulse runs when no level arrives. Static under Reduce Motion.
struct ListeningRings: View {
    let level: Float
    let reduceMotion: Bool

    @ViewBuilder var body: some View {
        if reduceMotion {
            rings(primary: 0.45, secondary: 0.45)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                if level <= 0.001 {
                    let a = Float(0.5 + 0.5 * sin(t * 3.0))
                    let b = Float(0.5 + 0.5 * sin(t * 3.0 - 1.2))
                    rings(primary: a * 0.75, secondary: b * 0.75)
                } else {
                    rings(primary: level, secondary: max(0, level - 0.15))
                }
            }
        }
    }

    private func rings(primary: Float, secondary: Float) -> some View {
        let color = CompanionStatus.listening.tint
        return ZStack {
            Circle()
                .stroke(color.opacity(0.22 + 0.6 * Double(primary)), lineWidth: 1.5)
                .frame(width: 12, height: 12)
                .scaleEffect(1 + CGFloat(primary) * 1.5)
            Circle()
                .stroke(color.opacity(0.12 + 0.45 * Double(secondary)), lineWidth: 1.2)
                .frame(width: 12, height: 12)
                .scaleEffect(1.4 + CGFloat(secondary) * 1.6)
        }
    }
}

/// Thinking: a shimmer sweep across the caption text.
struct ShimmerText: View {
    let text: String

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let phase = CGFloat(t.truncatingRemainder(dividingBy: 1.6) / 1.6)
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity(0.55), location: max(0, phase - 0.2)),
                            .init(color: .white, location: phase),
                            .init(color: .white.opacity(0.55), location: min(1, phase + 0.2)),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A ring drawn on screen where the agent is about to act.
struct RingView: View {
    let label: String

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle()
                    .stroke(Color(red: 1.0, green: 0.45, blue: 0.15), lineWidth: 3)
                    .frame(width: 44, height: 44)
                Circle()
                    .fill(Color(red: 1.0, green: 0.45, blue: 0.15))
                    .frame(width: 6, height: 6)
            }
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.78)))
        }
        .frame(width: 72, height: 76)
    }
}

/// A borderless panel that can become the key window, so its buttons take clicks.
final class OverlayPanel: NSPanel {
    /// Called on Esc / cancel while the responder chain reaches this panel.
    var onEscape: (() -> Void)?
    /// While a confirmation is pending Return must never approve it.
    var blocksReturn: Bool = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        switch ConfirmKeys.action(keyCode: event.keyCode) {
        case .cancel:
            if let onEscape {
                onEscape()
                return
            }
        case .block where blocksReturn:
            return
        case .block, .pass:
            break
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            switch ConfirmKeys.action(keyCode: event.keyCode) {
            case .cancel:
                if let onEscape {
                    onEscape()
                    return true
                }
            case .block where blocksReturn:
                return true
            case .block, .pass:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if let onEscape {
            onEscape()
        } else {
            super.cancelOperation(sender)
        }
    }
}

/// Working: the short fading trail from the pill to the current target ring.
final class TrailState: ObservableObject {
    @Published var start: CGPoint = .zero
    @Published var end: CGPoint = .zero
    @Published var opacity: Double = 0
}

struct TrailView: View {
    @ObservedObject var trail: TrailState

    var body: some View {
        Canvas { context, _ in
            guard trail.opacity > 0 else { return }
            var path = Path()
            path.move(to: trail.start)
            path.addLine(to: trail.end)
            let orange = Color(red: 1.0, green: 0.55, blue: 0.15)
            let gradient = Gradient(colors: [
                orange.opacity(0.75 * trail.opacity),
                orange.opacity(0.0),
            ])
            context.stroke(
                path,
                with: .linearGradient(
                    gradient, startPoint: trail.start, endPoint: trail.end),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 5])
            )
        }
        .allowsHitTesting(false)
    }
}

/// Owns the floating panels: the companion (with its label pill and the
/// confirmation pill attached under it), the action rings, the ink layer, the
/// answer card and the companion-side speech bubble.
final class OverlayController {
    let state = CompanionState()
    let confirmState = ConfirmState()

    private var panel: OverlayPanel?
    private var timer: Timer?
    private var hideWork: DispatchWorkItem?
    private var rings: [NSPanel] = []
    private var confirmTimer: Timer?
    private var confirmCountdown: OverlayCountdown?
    private var confirmAnswered = false
    private var keyMonitor: Any?
    private var escapeMonitor: Any?
    private var inkWindow: NSPanel?
    private var inkView = InkView()
    private var inkItems: [InkItem] = []
    private var inkClip: [CGRect]?
    private let trail = TrailState()
    private var trailPanel: NSPanel?
    private var lastTarget: CGPoint?
    private var accessibilityObserver: NSObjectProtocol?
    private let answerCard = AnswerCardController()

    /// The companion-side speech bubble (say / done / live transcript).
    /// OverlayController owns one; AppDelegate may assign its shared
    /// `SpeechBubbleController` so live chunks and run replies share a bubble.
    var bubble: SpeechBubbleController? = SpeechBubbleController() {
        didSet { wireBubble() }
    }

    private func wireBubble() {
        bubble?.companionFrame = { [weak self] in self?.companionFrame }
    }

    /// Wired by AppDelegate: the answer to a confirm pill.
    var onAnswer: ((Bool) -> Void)?
    /// Wired by AppDelegate: the Stop button on the label pill.
    var onStop: (() -> Void)?
    private var scale = CGSize(width: 1, height: 1)  // image px -> screen points
    private var shown = false
    /// True once the panel has been placed at the pointer at least once.
    private var positioned = false

    init() {
        let screen = NSScreen.main?.frame.size ?? .zero
        if screen.width > 0 {
            // Until a frame event says otherwise, assume the default 1280 px capture.
            let factor = screen.width / 1280.0
            scale = CGSize(width: factor, height: factor)
        }
        let host = FirstMouseHostingView(
            rootView: CompanionPanelView(
                state: state,
                confirm: confirmState,
                onStop: { [weak self] in self?.stopPressed() },
                onCancel: { [weak self] in self?.answer(false) },
                onNow: { [weak self] in self?.acceptNow() }))
        host.frame = NSRect(origin: .zero, size: OverlayLayout.panelSize)
        let p = OverlayPanel(
            contentRect: host.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentView = host
        p.onEscape = { [weak self] in self?.escapePressed() }
        p.orderOut(nil)
        panel = p
        wireBubble()
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshAccessibility()
        }
        // Esc anywhere (other apps too) clears ink / dismisses the answer /
        // cancels the confirmation. Passive: the key is not swallowed, so the
        // Esc×2 kill switch still hears every press.
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) {
            [weak self] event in
            guard event.keyCode == ConfirmKeys.escapeKeyCode else { return }
            DispatchQueue.main.async { self?.escapePressed() }
        }
    }

    deinit {
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
        }
        removeKeyMonitor()
    }

    private func refreshAccessibility() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if reduce != state.reduceMotion {
            state.reduceMotion = reduce
            if reduce { clearTrail() }
        }
        if contrast != state.increaseContrast {
            state.increaseContrast = contrast
        }
    }

    /// True while an utterance or run is in progress (listening/thinking/working).
    var isActive: Bool {
        switch state.phase {
        case .listening, .thinking, .working: return true
        default: return false
        }
    }

    /// The companion panel's frame in screen coordinates (for the bubble).
    var companionFrame: NSRect? {
        guard shown, let panel else { return nil }
        return panel.frame
    }

    // MARK: visibility

    private func show() {
        AppLog.log("overlay show (was shown=\(shown)) status=\(state.status)")
        hideWork?.cancel()
        hideWork = nil
        if !shown {
            shown = true
            panel?.orderFrontRegardless()
        }
        if timer == nil {
            let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                self?.followCursor()
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        followCursor()
    }

    func hide() {
        AppLog.log("overlay hide (shown=\(shown))")
        hideWork?.cancel()
        hideWork = nil
        shown = false
        timer?.invalidate()
        timer = nil
        clearTrail()
        hideConfirm()
        bubble?.clear()
        panel?.ignoresMouseEvents = true
        panel?.orderOut(nil)
    }

    private func hideAfter(_ seconds: Double) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// The panel follows the pointer except while working (so the Stop pill
    /// can be reached) and while a confirmation is pending (the pill must
    /// hold still to be clicked).
    private var stationary: Bool {
        state.phase == .working || confirmState.request != nil
    }

    private func followCursor() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.main?.frame ?? .zero
        if !stationary || !positioned {
            positioned = true
            let size = panel.frame.size
            var origin = NSPoint(x: mouse.x + 20, y: mouse.y - size.height - 20)
            if origin.x + size.width > screen.maxX - 8 { origin.x = mouse.x - size.width - 20 }
            if origin.y < screen.minY + 8 { origin.y = mouse.y + 20 }
            panel.setFrameOrigin(origin)
        }
        updateClickThrough(mouse: mouse)
        guard trail.opacity > 0 else { return }
        if state.reduceMotion {
            clearTrail()
            return
        }
        // Keep the trail attached to the companion as it follows the pointer,
        // and fade it out over ~0.9 s.
        trail.start = viewPoint(companionCentre(of: panel.frame))
        let next = max(0, trail.opacity - 1.0 / (0.9 * 30.0))
        trail.opacity = next
        if next <= 0 { trailPanel?.orderOut(nil) }
    }

    /// Click-through everywhere except the pill under the companion — and
    /// click-through everywhere, the pill included, while the executor is
    /// posting: a click it posts must never answer its own confirmation pill.
    private func updateClickThrough(mouse: CGPoint) {
        guard let panel else { return }
        let local = CGPoint(x: mouse.x - panel.frame.minX, y: mouse.y - panel.frame.minY)
        let hot = OverlayLayout.acceptsClicks(
            shown: shown,
            confirm: confirmState.request != nil,
            local: local,
            posting: InjectedInput.shared.posting)
        if panel.ignoresMouseEvents == hot { panel.ignoresMouseEvents = !hot }
        if confirmState.request != nil {
            if confirmState.hovering != hot { confirmState.hovering = hot }
        } else if confirmState.hovering {
            confirmState.hovering = false
        }
    }

    private func companionCentre(of frame: NSRect) -> CGPoint {
        CGPoint(x: frame.midX, y: frame.maxY - OverlayLayout.companionSize.height / 2)
    }

    // MARK: states

    /// Idle: the pill is shown with nothing running — gentle breathe, still
    /// follows the cursor.
    func idle() {
        state.status = CompanionStatus.idle.rawValue
        state.caption = "Idle"
        state.detail = ""
        state.level = 0
        lastTarget = nil
        clearTrail()
        show()
    }

    /// Listening: the mic is recording; `setLevel` drives the rings.
    func listening(transcript: String, detail: String = "release to send") {
        state.status = CompanionStatus.listening.rawValue
        state.caption = transcript.isEmpty ? "Listening…" : transcript
        state.detail = detail
        state.level = 0
        clearTrail()
        if transcript.isEmpty {
            bubble?.clear()
        } else {
            bubble?.showTranscript(transcript)
        }
        show()
    }

    /// Normalised mic level 0...1 from VoiceCapture's audio callback.
    func setLevel(_ value: Float) {
        state.level = min(1, max(0, value))
    }

    /// Thinking: a task was sent and no command has arrived yet.
    func thinking(detail: String = "") {
        state.status = CompanionStatus.thinking.rawValue
        state.caption = "Thinking…"
        state.detail = detail
        state.level = 0
        lastTarget = nil
        clearTrail()
        show()
    }

    /// Working: commands are arriving (plus a short trail to the target ring).
    func working(caption: String, detail: String) {
        state.status = CompanionStatus.working.rawValue
        state.caption = caption
        state.detail = detail
        state.level = 0
        show()
    }

    /// Paused: a stop was requested / the run was interrupted — amber, still.
    func paused() {
        state.status = CompanionStatus.paused.rawValue
        state.caption = "Paused"
        state.detail = ""
        state.level = 0
        hideConfirm()
        clearTrail()
        show()
    }

    /// Error: one shake and the message, red; hides itself after a few seconds.
    func fail(_ text: String) {
        state.status = CompanionStatus.error.rawValue
        state.caption = text
        state.detail = ""
        state.level = 0
        state.errorTick &+= 1
        clearTrail()
        show()
        hideAfter(3.0)
    }

    /// The Stop button on the label pill was clicked.
    private func stopPressed() {
        AppLog.log("overlay stop pressed")
        onStop?()
    }

    // MARK: working trail (pill → target ring / last command point)

    private func viewPoint(_ point: CGPoint) -> CGPoint {
        let screen = NSScreen.main?.frame ?? .zero
        return CGPoint(x: point.x - screen.minX, y: screen.maxY - point.y)
    }

    private func showTrail(to target: CGPoint?) {
        guard let target, !state.reduceMotion else {
            clearTrail()
            return
        }
        guard let panel else { return }
        let screen = NSScreen.main?.frame ?? .zero
        if trailPanel == nil {
            let p = NSPanel(
                contentRect: screen,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: TrailView(trail: trail))
            host.frame = NSRect(origin: .zero, size: screen.size)
            p.contentView = host
            trailPanel = p
        }
        trailPanel?.setFrame(screen, display: true)
        trail.start = viewPoint(companionCentre(of: panel.frame))
        trail.end = viewPoint(target)
        trail.opacity = 1.0
        trailPanel?.orderFrontRegardless()
        panel.orderFrontRegardless()  // the pill stays above its trail
    }

    private func clearTrail() {
        trail.opacity = 0
        trailPanel?.orderOut(nil)
    }

    // MARK: brain events

    func handle(_ type: String, _ dict: [String: Any]) {
        if type != "command" && type != "outcome" && type != "turn" { AppLog.log("overlay event: \(type)") }
        switch type {
        case "start":
            let task = dict["task"] as? String ?? ""
            let live = (dict["live"] as? Bool) == true
            clearInk()
            dismissAnswer()
            bubble?.clear()
            let mode = live ? "live" : "dry-run"
            thinking(detail: task.isEmpty ? mode : "\(task) · \(mode)")
        case "transcript":
            // Live mode: what the realtime model heard the user say — the
            // same listening pill push-to-talk shows for its partials.
            listening(transcript: dict["text"] as? String ?? "", detail: "live · heard")
        case "say":
            let text = dict["text"] as? String ?? ""
            state.caption = text
            state.detail = "say"
            bubble?.showSay(text)
            if AnswerText.looksRich(text) { showAnswer(text) }
            show()
        case "answer":
            let text = dict["text"] as? String ?? ""
            showAnswer(text, error: (dict["error"] as? Bool) == true)
        case "frame":
            if let w = dict["width"] as? Double, let h = dict["height"] as? Double, w > 0, h > 0 {
                let screen = NSScreen.main?.frame.size ?? .zero
                scale = CGSize(width: screen.width / w, height: screen.height / h)
            }
        case "command":
            let line = dict["line"] as? String ?? ""
            state.status = CompanionStatus.working.rawValue
            state.detail = line
            if let text = quotedText(line, verb: "say") ?? quotedText(line, verb: "done") {
                state.caption = text
                bubble?.showSay(text)
                if quotedText(line, verb: "say") != nil, AnswerText.looksRich(text) {
                    showAnswer(text)
                }
            } else if state.caption.isEmpty || state.caption == "Thinking…" {
                state.caption = "Working…"
            }
            if let point = showRing(for: line) { lastTarget = point }
            handleInk(line)
            show()
            showTrail(to: lastTarget)
        case "draw":
            // The live model's draw tool → the same ink layer the planner's
            // draw commands use. Accepts either structured shape fields or a
            // `lines` array of draw lines.
            if let lines = dict["lines"] as? [String] {
                for line in lines { handleInk(line) }
                show()
            } else if let line = drawLine(from: dict) {
                handleInk(line)
                show()
            }
        case "rejected":
            state.detail = "✗ \(dict["code"] ?? "") — \(dict["message"] ?? "")"
        case "confirm":
            state.detail = "confirm: \(dict["line"] ?? "")"
            showConfirm(
                line: dict["line"] as? String ?? "",
                code: dict["code"] as? String ?? "",
                reason: dict["reason"] as? String ?? "",
                timeout: confirmTimeout(from: dict)
            )
        case "outcome":
            hideConfirm()
            if (dict["ran"] as? Bool) == true {
                state.detail = "✓ ran \(dict["line"] ?? "")"
            } else {
                state.detail = "✗ \(dict["note"] ?? "")"
            }
        case "end":
            hideConfirm()
            if state.caption.isEmpty || state.caption == "Thinking…"
                || state.caption == "Paused" || state.caption == "Idle"
                || state.status == CompanionStatus.error.rawValue
            {
                state.caption = "Done"
            }
            state.status = CompanionStatus.done.rawValue
            state.detail =
                "stop \(dict["stop"] ?? "") · \(dict["turns"] ?? 0) turns · \(dict["commands"] ?? 0) commands"
            state.level = 0
            lastTarget = nil
            clearTrail()
            show()
            hideAfter(3.0)
        default:
            break
        }
    }

    private func confirmTimeout(from dict: [String: Any]) -> Int? {
        guard let number = dict["timeout_s"] as? NSNumber else { return nil }
        return Int(number.doubleValue.rounded())
    }

    /// The live model's `draw` tool event → a canonical draw line.
    private func drawLine(from dict: [String: Any]) -> String? {
        let shape = (dict["shape"] as? String ?? "").lowercased()
        func int(_ key: String) -> Int? { (dict[key] as? NSNumber)?.intValue }
        func quote(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\"", with: "'") + "\""
        }
        let x = int("x") ?? 0
        let y = int("y") ?? 0
        let text = (dict["label"] as? String) ?? (dict["text"] as? String) ?? ""
        let label = text.isEmpty ? "" : " " + quote(text)
        switch shape {
        case "circle":
            return "circle \(x) \(y) \(int("r") ?? 24)" + label
        case "box", "highlight", "ellipse":
            return "\(shape) \(x) \(y) \(int("w") ?? 120) \(int("h") ?? 48)" + label
        case "line":
            return "line \(x) \(y) \(int("x2") ?? x) \(int("y2") ?? y)"
        case "arrow":
            return "arrow \(x) \(y) \(int("x2") ?? x) \(int("y2") ?? y)" + label
        case "step":
            return "step \(int("k") ?? int("n") ?? 1) \(x) \(y)" + label
        case "label", "card", "text":
            guard !text.isEmpty else { return nil }
            return "\(shape) \(x) \(y) \(quote(text))"
        case "answer":
            guard !text.isEmpty else { return nil }
            return "answer \(quote(text))"
        case "erase":
            if let id = dict["id"] as? String, !id.isEmpty { return "erase @\(id)" }
            return "erase \(x) \(y) \(int("w") ?? 0) \(int("h") ?? 0)"
        default:
            return nil
        }
    }

    // MARK: ink (draw lines: the 15 shapes + clear)

    private func handleInk(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "clear" {
            clearInk()
            return
        }
        guard let item = parseInk(trimmed) else { return }
        switch item.kind {
        case .eraseID(let id):
            inkItems.removeAll { $0.id == id }
            refreshInk()
            return
        case .eraseRect(let x, let y, let w, let h):
            let rect = CGRect(x: x, y: y, width: w, height: h)
            inkItems.removeAll { InkGeometry.touches($0, eraseRect: rect) }
            refreshInk()
            return
        case .answer(_, _, let text):
            showAnswer(text)
            return
        default:
            break
        }
        inkItems.append(item)
        inkClip = targetWindowClip()
        refreshInk()
    }

    private func refreshInk() {
        inkView.scale = scale
        inkView.clip = inkClip
        inkView.items = inkItems
        if inkItems.isEmpty {
            inkWindow?.orderOut(nil)
        } else {
            showInk()
        }
    }

    private func clearInk() {
        inkItems.removeAll()
        inkView.items = []
        inkWindow?.orderOut(nil)
    }

    private func showInk() {
        if inkWindow == nil {
            let screen = NSScreen.main?.frame ?? .zero
            let panel = NSPanel(
                contentRect: screen,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .statusBar
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.contentView = inkView
            inkWindow = panel
        }
        inkWindow?.setFrame(NSScreen.main?.frame ?? .zero, display: true)
        inkWindow?.orderFrontRegardless()
    }

    /// Rects of the frontmost other app's on-screen windows (view points):
    /// shapes are clipped to them, labels stay unclipped.
    private func targetWindowClip() -> [CGRect]? {
        guard
            let list = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let own = ProcessInfo.processInfo.processIdentifier
        let screen = NSScreen.main?.frame ?? .zero
        var target: pid_t?
        var rects: [CGRect] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner != own,
                ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0,
                let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                let r = CGRect(dictionaryRepresentation: bounds),
                r.width > 1, r.height > 1
            else { continue }
            if target == nil { target = owner }
            guard owner == target else { continue }
            let view = InkGeometry.viewRect(window: r, screen: screen)
            if !view.isEmpty { rects.append(view) }
        }
        return rects.isEmpty ? nil : rects
    }

    // MARK: answer card

    /// Show the on-screen answer card (markdown blocks, Copy, dismiss).
    func showAnswer(_ text: String, error: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        AppLog.log("overlay answer (\(error ? "error" : "answer")): \(trimmed.count) chars")
        answerCard.show(trimmed, error: error, near: NSEvent.mouseLocation)
    }

    /// Dismiss the answer card (x, a click on the card, Esc).
    func dismissAnswer() {
        answerCard.dismiss()
    }

    // MARK: confirmation pill

    private func showConfirm(line: String, code: String, reason: String, timeout: Int?) {
        hideConfirm()
        confirmAnswered = false
        let request = OverlayConfirm(line: line, code: code, reason: reason, timeout: timeout)
        confirmState.request = request
        confirmState.hovering = false
        confirmCountdown = timeout.map { OverlayCountdown(seconds: $0) }
        confirmState.total = confirmCountdown?.total ?? 0
        confirmState.remaining = confirmCountdown?.remaining ?? 0
        panel?.blocksReturn = true
        installKeyMonitor()
        startConfirmTimer()
        if !shown { show() } else { followCursor() }
        if let timeout, timeout <= 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.confirmState.request != nil, !self.confirmAnswered else { return }
                self.answer(false)
            }
        }
    }

    private func startConfirmTimer() {
        confirmTimer?.invalidate()
        confirmTimer = nil
        guard confirmCountdown != nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tickConfirm() }
        RunLoop.main.add(t, forMode: .common)
        confirmTimer = t
    }

    private func tickConfirm() {
        guard var countdown = confirmCountdown, confirmState.request != nil, !confirmAnswered else {
            return
        }
        let expired = countdown.advance(by: 0.1)
        confirmCountdown = countdown
        confirmState.remaining = countdown.remaining
        if expired { answer(false) }
    }

    /// The pill's Now / Yes: refused while the executor is posting, so a
    /// click or key it posted can never approve its own confirmation.
    private func acceptNow() {
        guard ConfirmGate.allows(posting: InjectedInput.shared.posting) else {
            AppLog.log("confirm pill Now refused while the executor is posting")
            return
        }
        answer(true)
    }

    /// Answers a confirmation once (timeout and click cannot double-answer).
    /// Accepting is refused while the executor is posting; cancelling (No /
    /// Esc / timeout) always goes through.
    private func answer(_ yes: Bool) {
        guard !confirmAnswered, confirmState.request != nil else { return }
        guard ConfirmGate.allowsAnswer(accept: yes, posting: InjectedInput.shared.posting) else {
            AppLog.log("confirm pill accept refused while the executor is posting")
            return
        }
        confirmAnswered = true
        AppLog.log("confirm pill answered: \(yes)")
        hideConfirm()
        onAnswer?(yes)
    }

    private func hideConfirm() {
        confirmTimer?.invalidate()
        confirmTimer = nil
        confirmCountdown = nil
        removeKeyMonitor()
        confirmState.request = nil
        confirmState.hovering = false
        confirmState.remaining = 0
        confirmState.total = 0
        panel?.blocksReturn = false
        if let panel {
            updateClickThrough(mouse: NSEvent.mouseLocation)
            _ = panel
        }
    }

    /// Esc: cancel a pending confirmation, dismiss the answer, clear the ink.
    func escapePressed() {
        if confirmState.request != nil {
            answer(false)
        }
        dismissAnswer()
        clearInk()
        bubble?.clear()
    }

    // MARK: keyboard

    /// While a confirmation is pending: Esc cancels, Return/Enter are
    /// swallowed so neither can approve it.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.confirmState.request != nil else { return event }
            switch ConfirmKeys.action(keyCode: event.keyCode) {
            case .cancel:
                self.answer(false)
                return nil
            case .block:
                return nil
            case .pass:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func quotedText(_ line: String, verb: String) -> String? {
        let prefix = verb + " \""
        guard line.hasPrefix(prefix), line.hasSuffix("\"") else { return nil }
        return String(line.dropFirst(prefix.count).dropLast())
    }

    // MARK: action rings

    @discardableResult
    private func showRing(for line: String) -> CGPoint? {
        let parts = line.split(separator: " ").map(String.init)
        guard parts.count >= 3, parts[0] == "click" || parts[0] == "move" || parts[0] == "double",
              let x = Double(parts[1]), let y = Double(parts[2])
        else { return nil }
        let screen = NSScreen.main?.frame ?? .zero
        let px = x * scale.width
        let py = screen.height - y * scale.height
        let size = CGSize(width: 72, height: 76)
        let frame = NSRect(
            x: px - size.width / 2, y: py - size.height / 2 + 8,
            width: size.width, height: size.height
        )
        let p = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView: RingView(label: parts[0]))
        p.orderFrontRegardless()
        rings.append(p)
        if rings.count > 8 {
            rings.removeFirst().orderOut(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak p] in
            p?.orderOut(nil)
        }
        return CGPoint(x: px, y: py)
    }
}
