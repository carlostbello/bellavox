import Foundation
import LVCore
import Synchronization

/// Per-submission cancellation flag, read by the engine's `isCancelled` closure on the worker
/// thread and set from any thread.
final class CancelFlag: Sendable {
    private let value = Atomic<Bool>(false)
    var isSet: Bool { value.load(ordering: .acquiring) }
    func set() { value.store(true, ordering: .releasing) }
}

/// One queued unit of work. Exactly one of `execute` or `fail` is ever called, because an entry
/// is removed from the queue under the lock before either runs.
struct PendingJob: Sendable {
    let token: UInt64
    let job: JobID
    let priority: InferencePriority
    /// The engine this job uses; nil when it may touch every engine (prewarm). Used to decide
    /// which queued jobs can safely run at a preemption point inside another engine's call.
    let kind: ModelKind?
    let flag: CancelFlag
    let execute: @Sendable (EngineHost, CancelFlag) -> Void
    let fail: @Sendable (any Error) -> Void
}

/// Point-in-time view of the scheduler queue, for diagnostics and tests.
public struct SchedulerSnapshot: Sendable, Equatable {
    public let pendingJobs: Int
    public let runningJob: JobID?
    public let isShutDown: Bool
    public init(pendingJobs: Int, runningJob: JobID?, isShutDown: Bool) {
        self.pendingJobs = pendingJobs
        self.runningJob = runningJob
        self.isShutDown = isShutDown
    }
}

/// The dedicated worker thread plus its priority queue. All mutable state is guarded by
/// `condition`; the `EngineHost` (and therefore every engine) lives only on the worker thread.
final class InferenceWorker: @unchecked Sendable {
    static let threadName = "app.localvoice.inference"
    private static let tombstoneLimit = 256

    let status = StatusBroadcaster()
    private let factory: any EngineFactory
    private let maxQueue: Int
    private let tokenCounter = Atomic<UInt64>(0)

    // Guarded by `condition`.
    private let condition = NSCondition()
    private var queue: [PendingJob] = []
    private var running: (token: UInt64, job: JobID, flag: CancelFlag)?
    /// Outer jobs suspended at a preemption point while a higher-priority job runs.
    private var suspended: [(token: UInt64, job: JobID, flag: CancelFlag)] = []
    private var tombstones: Set<JobID> = []
    private var tombstoneOrder: [JobID] = []
    private var stopping = false
    private var exited = false
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private var started = false

    init(factory: any EngineFactory, maxQueue: Int) {
        self.factory = factory
        self.maxQueue = max(1, maxQueue)
    }

    func start() {
        let shouldStart: Bool = condition.withLock {
            if started { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        let thread = Thread { [self] in
            self.runLoop()
        }
        thread.name = Self.threadName
        thread.qualityOfService = .userInitiated
        thread.stackSize = 8 << 20
        thread.start()
    }

    // MARK: - Submission (any thread)

    func submit<R: Sendable>(
        job: JobID,
        priority: InferencePriority,
        kind: ModelKind?,
        work: @escaping @Sendable (EngineHost, () -> Bool) throws -> R
    ) async throws -> R {
        let flag = CancelFlag()
        let token = tokenCounter.wrappingAdd(1, ordering: .relaxed).newValue
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<R, any Error>) in
                let pending = PendingJob(
                    token: token,
                    job: job,
                    priority: priority,
                    kind: kind,
                    flag: flag,
                    execute: { host, runFlag in
                        do {
                            let result = try work(host, { runFlag.isSet })
                            if runFlag.isSet {
                                continuation.resume(throwing: CancellationError())
                            } else {
                                continuation.resume(returning: result)
                            }
                        } catch {
                            // A cancelled job always reports cancellation, whatever the engine threw.
                            continuation.resume(throwing: runFlag.isSet ? CancellationError() : error)
                        }
                    },
                    fail: { error in
                        continuation.resume(throwing: error)
                    }
                )
                if let rejection = self.enqueue(pending) {
                    continuation.resume(throwing: rejection)
                }
            }
        } onCancel: {
            flag.set()
            self.cancel(token: token)
        }
    }

    /// Returns the error to throw if the job cannot be queued, or nil once it is queued.
    private func enqueue(_ pending: PendingJob) -> (any Error)? {
        condition.lock()
        defer { condition.unlock() }
        if stopping { return InferenceError.schedulerShutDown }
        if pending.flag.isSet || tombstones.contains(pending.job) { return CancellationError() }
        if queue.count >= maxQueue { return InferenceError.queueFull }
        queue.append(pending)
        condition.signal()
        return nil
    }

    // MARK: - Cancellation (any thread)

    /// Cancels every queued and running submission for `job` and tombstones the id so later
    /// submissions under it are rejected.
    func cancel(job: JobID) {
        let removed: [PendingJob] = condition.withLock {
            if !tombstones.contains(job) {
                tombstones.insert(job)
                tombstoneOrder.append(job)
                if tombstoneOrder.count > Self.tombstoneLimit {
                    tombstones.remove(tombstoneOrder.removeFirst())
                }
            }
            let matching = queue.filter { $0.job == job }
            queue.removeAll { $0.job == job }
            if let running, running.job == job { running.flag.set() }
            for outer in suspended where outer.job == job { outer.flag.set() }
            return matching
        }
        for pending in removed {
            pending.flag.set()
            pending.fail(CancellationError())
        }
    }

    /// Task-cancellation path for one submission.
    private func cancel(token: UInt64) {
        let removed: PendingJob? = condition.withLock {
            if let index = queue.firstIndex(where: { $0.token == token }) {
                return queue.remove(at: index)
            }
            return nil
        }
        removed?.fail(CancellationError())
    }

    // MARK: - Shutdown

    /// Rejects new work, fails queued work with `schedulerShutDown`, flags the running job as
    /// cancelled and lets the thread exit after it. Idempotent.
    func requestStop() {
        let drained: [PendingJob] = condition.withLock {
            stopping = true
            let all = queue
            queue.removeAll()
            running?.flag.set()
            for outer in suspended { outer.flag.set() }
            condition.broadcast()
            return all
        }
        for pending in drained { pending.fail(InferenceError.schedulerShutDown) }
    }

    func waitForExit() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyExited: Bool = condition.withLock {
                if exited { return true }
                exitWaiters.append(continuation)
                return false
            }
            if alreadyExited { continuation.resume() }
        }
    }

    func snapshot() -> SchedulerSnapshot {
        condition.withLock {
            SchedulerSnapshot(pendingJobs: queue.count, runningJob: running?.job, isShutDown: stopping)
        }
    }

    // MARK: - Preemption (worker thread only)

    /// Called by a long meeting-priority job at a safe point between model calls (the diarizer's
    /// per-chunk progress callback). Runs every queued higher-priority job that uses a different
    /// engine than `busyKind`, then returns so the outer job continues. This keeps dictation
    /// latency bounded by one diarizer chunk instead of a whole meeting track (plan §3 inv. 3).
    func servicePreemptions(host: EngineHost, outerPriority: InferencePriority, busyKind: ModelKind) {
        var ranAny = false
        while true {
            // One critical section: dequeue the inner job AND make it visible to cancel/shutdown
            // (as `running`, with the outer job in `suspended`) before releasing the lock, so a
            // cancel can never fall between the two (Neon re-review #5).
            let picked: (inner: PendingJob, outer: (token: UInt64, job: JobID, flag: CancelFlag)?)? = condition.withLock {
                if stopping { return nil }
                var best: Int?
                for index in queue.indices {
                    let candidate = queue[index]
                    guard candidate.priority > outerPriority, let kind = candidate.kind, kind != busyKind else { continue }
                    if let current = best {
                        if candidate.priority > queue[current].priority { best = index }
                    } else {
                        best = index
                    }
                }
                guard let index = best else { return nil }
                let inner = queue.remove(at: index)
                let saved = running
                if let saved { suspended.append(saved) }
                running = (inner.token, inner.job, inner.flag)
                return (inner, saved)
            }
            guard let picked else { break }
            let inner = picked.inner
            let outer = picked.outer
            ranAny = true
            if inner.flag.isSet {
                inner.fail(CancellationError())
            } else {
                host.currentPriority = inner.priority
                inner.execute(host, inner.flag)
                host.currentPriority = outerPriority
            }
            condition.withLock {
                if outer != nil { suspended.removeLast() }
                running = outer
            }
        }
        // The inner job's EngineHost call published `.ready`; the outer job is still running.
        if ranAny, !condition.withLock({ stopping }) {
            status.publish(.busy(busyKind, outerPriority))
        }
    }

    // MARK: - Worker thread

    private func runLoop() {
        let host = EngineHost(factory: factory, status: status)
        while let job = nextJob() {
            if job.flag.isSet {
                job.fail(CancellationError())
            } else {
                host.currentPriority = job.priority
                job.execute(host, job.flag)
            }
            condition.withLock { running = nil }
        }
        host.unloadAll()
        status.publish(.cold)
        let waiters: [CheckedContinuation<Void, Never>] = condition.withLock {
            exited = true
            let all = exitWaiters
            exitWaiters.removeAll()
            return all
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Blocks until a job is available (highest priority first, FIFO within a priority) or the
    /// worker is stopping. Marks the returned job as running.
    private func nextJob() -> PendingJob? {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if stopping { return nil }
            if let index = bestIndex() {
                let job = queue.remove(at: index)
                running = (job.token, job.job, job.flag)
                return job
            }
            condition.wait()
        }
    }

    private func bestIndex() -> Int? {
        var best: Int?
        for index in queue.indices {
            if let current = best {
                if queue[index].priority > queue[current].priority { best = index }
            } else {
                best = index
            }
        }
        return best
    }
}
