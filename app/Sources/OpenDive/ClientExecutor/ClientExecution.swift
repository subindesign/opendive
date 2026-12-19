import Foundation

/// The session's native client executor for one mode: protocol v1's
/// `computer.execute` → `Executor.execute(plan:mapping:)` → the outcome that
/// becomes `command.result {id, ran, note}`.
///
/// Plans run on a private serial queue, so a `wait` (a `sleep` event) in a
/// plan never blocks the main run loop the input tap and the WebSocket
/// receive loop live on. A stop (the kill switch, `stop.request`, the app's
/// Stop) latches for the rest of the run: further plans are refused without
/// posting, the in-flight plan aborts at its next step (`Executor.shouldStop`)
/// and any held key or mouse button is let go — until the next `run.started`
/// calls `reset()`.
public final class ClientExecution: @unchecked Sendable {
    public let mode: InputMode
    /// The executor plans post through. Its `mode` should be `mode`.
    public let executor: Executor
    private let queue = DispatchQueue(label: "ai.opendive.client.execute")
    private let lock = NSLock()
    private var stopped = false
    private var active = 0

    public init(mode: InputMode, executor: Executor? = nil, clock: SessionClock = SessionClock()) {
        self.mode = mode
        let chosen = executor ?? Executor(mode: mode, clock: clock)
        self.executor = chosen
        chosen.shouldStop = { [weak self] in self?.stoppedForRun ?? true }
    }

    /// background and drive post input; dry-run and guide never do.
    public var posting: Bool { mode == .background || mode == .drive }

    /// A plan is being posted right now (the input tap's `agentBusy` in Drive).
    public var busy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active > 0
    }

    /// True after a stop in this run: every plan is refused until `reset()`.
    public var stoppedForRun: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// The note a refused `command.result` carries; nil = this session may post.
    public func refusal() -> String? {
        guard posting else { return CommandResultNote.notLive }
        if stoppedForRun { return CommandResultNote.stopped }
        return nil
    }

    /// A new run begins (`run.started`): the last run's stop is forgotten.
    public func reset() {
        lock.lock()
        stopped = false
        lock.unlock()
    }

    /// Post one plan, or refuse it without posting (not acting, or stopped).
    /// Blocking for the length of the plan (`wait` sleeps): `submit` calls it
    /// on the work queue, tests call it directly.
    public func execute(_ request: ExecuteRequest, mapping: Mapping?) -> ExecOutcome {
        lock.lock()
        let why: String?
        if !posting {
            why = CommandResultNote.notLive
        } else if stopped {
            why = CommandResultNote.stopped
        } else {
            why = nil
            active += 1
        }
        lock.unlock()
        if let why { return ExecOutcome(ok: false, error: why, via: "none") }
        defer {
            lock.lock()
            active -= 1
            lock.unlock()
        }
        return executor.execute(plan: request.events, mapping: mapping)
    }

    /// A `computer.execute` from the brain: run off the main thread and hand
    /// the `command.result` data (`{id, ran, note}`) back on the main queue.
    public func submit(
        _ request: ExecuteRequest, mapping: Mapping?, reply: @escaping ([String: Any]) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let result = request.result(self.execute(request, mapping: mapping))
            DispatchQueue.main.async { reply(result) }
        }
    }

    /// Stop (kill switch / Stop / `stop.request`): refuse further plans this
    /// run and let go of any held key or mouse button. The stop latch aborts
    /// an in-flight plan's interruptible `wait` within a slice, and when no
    /// plan is posting the release runs right here instead of queueing.
    public func stop() {
        lock.lock()
        stopped = true
        let busy = active > 0
        lock.unlock()
        if busy {
            // The executor is only ever touched on its queue: the latch makes
            // the posting plan abort (and release held input itself) promptly.
            queue.async { [weak self] in self?.executor.releaseAll() }
        } else {
            executor.releaseAll()
        }
    }

    /// Let go of held input without latching a stop (end of run, closed socket).
    public func release() {
        queue.async { [weak self] in
            guard let self else { return }
            self.executor.releaseAll()
        }
    }

    /// Quit path: latch the stop, let go of held input, and wait until the
    /// release actually happened — the process is about to exit, so a queued
    /// block would never run. The latch aborts an in-flight `wait` within a
    /// slice, then the release runs on the executor's queue (or right here
    /// when nothing is posting).
    public func releaseSynchronously() {
        lock.lock()
        stopped = true
        let busy = active > 0
        lock.unlock()
        if busy {
            queue.sync { [executor] in executor.releaseAll() }
        } else {
            executor.releaseAll()
        }
    }
}
