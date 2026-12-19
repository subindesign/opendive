import AppKit
import Combine
import Foundation
import SpeechCore

/// Event-derived state for the popover's Answer / Now / Recent cards (phase 4).
///
/// `BrainModel` stays the source of truth for the connection and the run; this
/// object only *observes* it: it chains onto `BrainModel.onEvent` (keeping the
/// overlay and mascot handlers that were there before) and subscribes to the
/// published `running`, `pendingConfirm`, `connection` and `status` values.
/// Nothing here starts input or talks to the brain.
final class PopoverActivity: ObservableObject {
    static let shared = PopoverActivity()

    /// The run in progress, if any ("Now" card).
    @Published private(set) var current: PopoverRun?
    /// Up to three finished runs, newest first ("Recent" card).
    @Published private(set) var recent: [PopoverRunSummary] = []
    /// The latest `say` / `done` text, or the last problem ("Answer" card).
    @Published private(set) var answer: PopoverAnswer?
    /// The moment the confirmation currently waiting on counts down to.
    @Published private(set) var waitingDeadline: Date?
    /// While `Date() < doneUntil` the header shows "Done" instead of "Ready".
    @Published private(set) var doneUntil: Date?

    /// Where `seedRecentIfNeeded` reads finished runs from; tests point this at
    /// a temp folder. Nil = `~/.opendive/runs`.
    var recentSeedDirectory: URL?

    private weak var model: BrainModel?
    private var subscriptions = Set<AnyCancellable>()
    private var attached: ObjectIdentifier?
    private var nextStepID = 1
    private var insertPending = false
    private var noteGeneration = 0
    private var seeded = false
    /// Bumped by every `attach`: older wrappers on `model.onEvent` only pass
    /// the event through, so re-attaching never handles an event twice.
    private var chainGeneration = 0

    private init() {}

    // MARK: - Attaching to the brain

    /// Start observing `model`. Safe to call more than once, and safe whether
    /// it runs before or after AppDelegate assigns `model.onEvent`: the event
    /// chain is re-installed around whatever handler is current, and only the
    /// newest wrapper handles events (the older ones pass them along to the
    /// overlay/mascot handler underneath).
    func attach(to model: BrainModel) {
        let id = ObjectIdentifier(model)
        if attached != id {
            subscriptions.removeAll()
            attached = id
            self.model = model
            seedRecentIfNeeded()

            model.$running
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak model] running in
                    guard let self, let model else { return }
                    self.runningChanged(running, model: model)
                }
                .store(in: &subscriptions)
            model.$pendingConfirm
                .receive(on: DispatchQueue.main)
                .sink { [weak self] request in self?.confirmChanged(request) }
                .store(in: &subscriptions)
            model.$connection
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak model] connection in
                    guard let self, let model else { return }
                    self.connectionChanged(connection, model: model)
                }
                .store(in: &subscriptions)
            model.$status
                .receive(on: DispatchQueue.main)
                .sink { [weak self] status in self?.statusChanged(status) }
                .store(in: &subscriptions)

            // Opened while a run (or a confirmation) is already in flight:
            // show its card now and fill in the steps as the next events arrive.
            if model.running { runningChanged(true, model: model) }
            if let request = model.pendingConfirm { confirmChanged(request) }
        }
        installEventChain(on: model)
    }

    /// Chain onto the handler that is already there (overlay + mascot) so this
    /// works without touching BrainModel or AppDelegate.
    private func installEventChain(on model: BrainModel) {
        chainGeneration += 1
        let generation = chainGeneration
        let previous = model.onEvent
        model.onEvent = { [weak self] type, payload in
            previous?(type, payload)
            guard let self, self.chainGeneration == generation else { return }
            self.handle(type, payload)
        }
    }

    private func seedRecentIfNeeded() {
        guard !seeded else { return }
        seeded = true
        guard recent.isEmpty, current == nil else { return }
        recent = PopoverRecentFiles.load(limit: 3, directory: recentSeedDirectory)
    }

    // MARK: - Answer actions (POP-11, ANS-1, ANS-2, DIAG-3, OV-9)

    func dismissAnswer() {
        noteGeneration += 1
        insertPending = false
        answer = nil
    }

    /// Copy the answer's exact text; shows "Copied" briefly (ANS-1).
    @discardableResult
    func copyAnswer(pasteboard: NSPasteboard = .general) -> Bool {
        guard let answer else { return false }
        pasteboard.clearContents()
        let ok = pasteboard.setString(answer.text, forType: .string)
        setNote(ok ? "Copied" : "Could not copy", clearAfter: 1.5)
        return ok
    }

    /// Copy the diagnostic report from the error card (DIAG-3).
    func copyReport(from model: BrainModel) {
        let ok = ReportActions.copy(from: model)
        setNote(ok ? "Report copied" : "Could not copy", clearAfter: 1.8)
    }

    /// OV-9: hide the popover, then send the answer as a typed line through
    /// the brain's normal path (gate + current mode). In dry-run / guide the
    /// brain only plans; errors show a note on the card.
    func insertAnswer(model: BrainModel, closePopover: @escaping () -> Void) {
        guard let answer, !answer.isProblem else { return }
        guard model.connection == .connected else {
            setNote("Not connected to the brain.", clearAfter: 2.5)
            return
        }
        guard !model.running else {
            setNote("A task is already running.", clearAfter: 2.5)
            return
        }
        guard let task = PopoverAnswerInsert.taskText(answer.text) else {
            setNote("Nothing to insert", clearAfter: 2.5)
            return
        }
        insertPending = true
        setNote("Inserting")
        closePopover()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak model] in
            guard let self else { return }
            guard let model, model.connection == .connected else {
                self.insertPending = false
                self.setNote("Not connected to the brain.", clearAfter: 2.5)
                return
            }
            model.run(taskText: task)
        }
    }

    private func showAnswer(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        noteGeneration += 1
        answer = PopoverAnswer(text: trimmed, isProblem: false, note: nil)
    }

    private func showProblem(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        noteGeneration += 1
        answer = PopoverAnswer(text: trimmed, isProblem: true, note: nil)
    }

    private func setNote(_ note: String?, clearAfter: TimeInterval? = nil) {
        guard var current = answer else { return }
        current.note = note
        answer = current
        noteGeneration += 1
        guard let clearAfter, let note else { return }
        let generation = noteGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + clearAfter) { [weak self] in
            guard let self, self.noteGeneration == generation, self.answer?.note == note else { return }
            if var current = self.answer {
                current.note = nil
                self.answer = current
            }
        }
    }

    // MARK: - BrainModel state

    private func runningChanged(_ running: Bool, model: BrainModel) {
        if running {
            if current == nil {
                current = PopoverRun(
                    id: UUID(), title: "Starting…", mode: model.mode, started: Date())
                waitingDeadline = nil
                doneUntil = nil
                nextStepID = 1
            }
            return
        }
        // `stop()`, a dropped socket or an error ends the run without a
        // `run.finished` event: close the Now card as a failed run.
        if current != nil { finish(stop: "stopped", model: model) }
    }

    private func confirmChanged(_ request: ConfirmRequest?) {
        guard let request else {
            // Answered (or timed out): the step stays waiting until its
            // outcome arrives, but no countdown is shown any more.
            if waitingDeadline != nil { waitingDeadline = nil }
            if let run = current, run.waitingDeadline != nil {
                var copy = run
                copy.waitingDeadline = nil
                current = copy
            }
            return
        }
        guard var run = current else { return }
        let now = Date()
        var index = run.steps.lastIndex {
            ($0.state == .active || $0.state == .todo) && $0.line == request.line
        }
        if index == nil { index = run.steps.lastIndex { $0.state == .active } }
        if index == nil {
            run.steps.append(
                PopoverStep(
                    id: nextStepID, line: request.line,
                    text: PopoverStepText.title(line: request.line),
                    state: .waiting, startedAt: now))
            nextStepID += 1
            index = run.steps.count - 1
        }
        if let i = index { run.steps[i].state = .waiting }
        let deadline = request.timeout.map { now.addingTimeInterval(Double($0)) }
        run.waitingDeadline = deadline
        waitingDeadline = deadline
        current = run
    }

    private func connectionChanged(_ connection: BrainConnection, model: BrainModel) {
        guard connection == .notReachable, current != nil else { return }
        let why = model.connectionReason ?? "the brain is not reachable"
        showProblem("Lost the connection to the brain: \(why)")
        finish(stop: "connection", model: model)
    }

    private func statusChanged(_ status: String) {
        guard status.hasPrefix("error") else { return }
        var message = status
        if let range = status.range(of: "error:") {
            message = String(status[range.upperBound...])
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        showProblem(trimmed.isEmpty ? "Something went wrong." : trimmed)
        if current != nil { finish(stop: "error", model: model) }
    }

    // MARK: - Brain events (chained)

    func handle(_ type: String, _ payload: [String: Any]) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.handle(type, payload) }
            return
        }
        switch type {
        case "start":
            eventStart(payload)
        case "command":
            eventCommand(payload)
        case "rejected":
            eventRejected(payload)
        case "outcome":
            eventOutcome(payload)
        case "end":
            let stop = (payload["stop"] as? String) ?? ""
            finish(stop: stop, model: model)
        default:
            break  // turn, frame, confirm (handled from pendingConfirm)
        }
    }

    private func eventStart(_ payload: [String: Any]) {
        let task = ((payload["task"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let live = (payload["live"] as? Bool) == true
        let now = Date()
        if var run = current {
            if !task.isEmpty { run.title = task }
            if run.mode.isEmpty { run.mode = live ? "live" : "dry-run" }
            current = run
        } else {
            current = PopoverRun(
                id: UUID(), title: task.isEmpty ? "Task" : task,
                mode: live ? "live" : "dry-run", started: now)
            nextStepID = 1
        }
        doneUntil = nil
    }

    private func eventCommand(_ payload: [String: Any]) {
        let line = (payload["line"] as? String) ?? ""
        let verb = payload["verb"] as? String
        guard !line.isEmpty else { return }
        let now = Date()
        if current == nil {
            current = PopoverRun(id: UUID(), title: "Task", mode: "dry-run", started: now)
            nextStepID = 1
        }
        guard var run = current else { return }
        // The brain runs one command at a time: a step still active when the
        // next line arrives has finished (a dry-run run sends no outcomes).
        for i in run.steps.indices where run.steps[i].state == .active {
            run.steps[i].state = .done
            run.steps[i].endedAt = now
        }
        run.steps.append(
            PopoverStep(
                id: nextStepID, line: line,
                text: PopoverStepText.title(line: line, verb: verb),
                state: .active, startedAt: now))
        nextStepID += 1
        current = run
        // `say "..."` and `done "..."` are the answer in words (POP-11).
        if let spoken = SpeechText.extract(from: line) { showAnswer(spoken) }
    }

    private func eventRejected(_ payload: [String: Any]) {
        let line = (payload["line"] as? String) ?? ""
        let code = (payload["code"] as? String) ?? ""
        let message = (payload["message"] as? String) ?? ""
        let note = message.isEmpty ? code : message
        guard var run = current else { return }
        let now = Date()
        if let i = run.steps.lastIndex(where: {
            $0.line == line && ($0.state == .active || $0.state == .waiting)
        }) {
            run.steps[i].state = .failed
            run.steps[i].endedAt = now
            run.steps[i].note = note
        } else {
            run.steps.append(
                PopoverStep(
                    id: nextStepID, line: line,
                    text: note.isEmpty ? "Rejected" : "Rejected: \(note)",
                    state: .failed, startedAt: now, endedAt: now, note: note))
            nextStepID += 1
        }
        if !run.isWaiting {
            run.waitingDeadline = nil
            waitingDeadline = nil
        }
        current = run
        if insertPending, PopoverStepText.verb(of: line) == "type" {
            insertPending = false
            setNote("Insert did not run", clearAfter: 2.5)
        }
    }

    private func eventOutcome(_ payload: [String: Any]) {
        let line = (payload["line"] as? String) ?? ""
        let ran = (payload["ran"] as? Bool) == true
        let note = (payload["note"] as? String) ?? ""
        guard var run = current else { return }
        let now = Date()
        let index =
            run.steps.lastIndex { $0.line == line && ($0.state == .waiting || $0.state == .active) }
            ?? run.steps.lastIndex { $0.state == .waiting || $0.state == .active }
        if let i = index {
            run.steps[i].state = ran ? .done : .failed
            run.steps[i].endedAt = now
            if !note.isEmpty { run.steps[i].note = note }
        }
        if insertPending, PopoverStepText.verb(of: line) == "type" {
            insertPending = false
            setNote(ran ? "Inserted" : "Insert did not run", clearAfter: 2.5)
        }
        if !run.isWaiting {
            run.waitingDeadline = nil
            waitingDeadline = nil
        }
        current = run
    }

    /// Close the Now card: settle the remaining steps, record the run in
    /// Recent, and finish an Insert's note.
    private func finish(stop: String, model: BrainModel?) {
        guard var run = current else { return }
        let now = Date()
        let landed = stop == "done"
        for i in run.steps.indices {
            switch run.steps[i].state {
            case .todo, .done, .failed:
                break
            case .active, .waiting:
                run.steps[i].state = landed ? .done : .failed
                run.steps[i].endedAt = now
                if !landed, run.steps[i].note == nil { run.steps[i].note = stop }
            }
        }
        let title = run.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = PopoverRunSummary(
            id: run.id.uuidString,
            title: title.isEmpty ? "Task" : title,
            landed: landed,
            duration: max(0, now.timeIntervalSince(run.started)),
            started: run.started)
        recent.insert(summary, at: 0)
        if recent.count > 3 { recent = Array(recent.prefix(3)) }
        current = nil
        waitingDeadline = nil
        if landed { doneUntil = now.addingTimeInterval(4) }
        if insertPending {
            insertPending = false
            let live = model?.isLive ?? false
            if !landed {
                setNote("Insert did not run", clearAfter: 3)
            } else if !live {
                setNote("Dry run: planned, nothing typed", clearAfter: 3)
            } else {
                setNote("Inserted", clearAfter: 3)
            }
        }
    }
}
