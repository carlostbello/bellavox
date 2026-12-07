import Foundation
import LVCore
import os

/// Single owner of every blocking native inference call.
///
/// - One dedicated `Thread` (named `InferenceScheduler.threadName`) creates the engines through
///   the factory, loads them on first use or prewarm, and runs every model call. Engines are not
///   `Sendable` and never leave that thread.
/// - Jobs queue by priority (dictation before meeting; FIFO within a priority). The queue is
///   bounded: a submission beyond `maxQueue` pending jobs throws `InferenceError.queueFull`.
/// - `cancel(_:)` or cancelling the calling task removes a queued job (it throws
///   `CancellationError` without touching an engine) or flags the running job, whose engine polls
///   the flag via `isCancelled`; a cancelled job always throws `CancellationError`, never a result.
///   A cancelled `JobID` is tombstoned so later submissions under it are rejected.
/// - A model load failure publishes `.failed(kind, error)` and the job throws that `ModelError`;
///   the next request retries the load.
/// - Diarizer residency: the diarizer is only needed by meetings, so it is released
///   `diarizerIdleTimeout` after the last diarization finishes (and on `unloadDiarizer()`),
///   instead of staying resident for a dictation-only session. The unload runs as a
///   meeting-priority job on the worker, so it never interrupts a diarization in progress and
///   never runs at a dictation preemption point.
public actor InferenceScheduler: InferenceScheduling {
    public static let threadName = InferenceWorker.threadName

    /// Default idle time before an unused diarizer is released.
    public static let defaultDiarizerIdleTimeout: Duration = .seconds(120)

    private let worker: InferenceWorker
    /// Nil disables automatic release (explicit `unloadDiarizer()` still works).
    public nonisolated let diarizerIdleTimeout: Duration?
    /// Diarizations submitted and not yet finished.
    private var activeDiarizations = 0
    /// Bumped on every diarization start; a pending idle unload from an older use is stale.
    private var diarizerUseGeneration: UInt64 = 0
    private var idleUnloadTask: Task<Void, Never>?

    public init(factory: any EngineFactory, maxQueue: Int = 16, diarizerIdleTimeout: Duration? = InferenceScheduler.defaultDiarizerIdleTimeout) {
        let worker = InferenceWorker(factory: factory, maxQueue: maxQueue)
        worker.start()
        self.worker = worker
        self.diarizerIdleTimeout = diarizerIdleTimeout
    }

    deinit {
        worker.requestStop()
    }

    public func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        try await worker.submit(job: job, priority: priority, kind: .asr) { host, isCancelled in
            try host.transcribe(audio, options: options, isCancelled: isCancelled)
        }
    }

    public func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        diarizerUseGeneration &+= 1
        activeDiarizations += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        defer {
            activeDiarizations -= 1
            scheduleDiarizerIdleUnload()
        }
        let worker = self.worker
        return try await worker.submit(job: job, priority: .meeting, kind: .diarizer) { host, isCancelled in
            try host.diarize(audio, options: options, progress: { fraction in
                progress(fraction)
                // Between Sortformer chunks: let queued dictation ASR run (different engine).
                worker.servicePreemptions(host: host, outerPriority: .meeting, busyKind: .diarizer)
            }, isCancelled: isCancelled)
        }
    }

    /// Releases the diarizer now if it is resident. Queued behind any running or pending
    /// meeting work, so it never unloads under a diarization.
    public func unloadDiarizer() async {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        _ = try? await worker.submit(job: JobID(), priority: .meeting, kind: .diarizer) { host, _ in
            host.unloadDiarizer()
        }
    }

    /// Whether the diarizer engine is resident, for diagnostics and tests. Answered by the worker
    /// thread after the jobs already queued ahead of it.
    public func isDiarizerResident() async -> Bool {
        (try? await worker.submit(job: JobID(), priority: .meeting, kind: .diarizer) { host, _ in
            host.isDiarizerLoaded
        }) ?? false
    }

    private func scheduleDiarizerIdleUnload() {
        guard let timeout = diarizerIdleTimeout, activeDiarizations == 0 else { return }
        let generation = diarizerUseGeneration
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.idleUnloadFired(generation: generation)
        }
    }

    private func idleUnloadFired(generation: UInt64) async {
        // A diarization started (or is running) since this timer was armed: it re-arms its own.
        guard generation == diarizerUseGeneration, activeDiarizations == 0 else { return }
        idleUnloadTask = nil
        LVLog.inference.info("diarizer idle; releasing")
        _ = try? await worker.submit(job: JobID(), priority: .meeting, kind: .diarizer) { host, _ in
            host.unloadDiarizer()
        }
    }

    public func cancel(_ job: JobID) async {
        worker.cancel(job: job)
    }

    /// Loads the requested engines ahead of use. Returns once the attempt finished; failures are
    /// reported through `statusUpdates()` (and again by the next real request).
    public func prewarm(_ kinds: Set<ModelKind>) async {
        guard !kinds.isEmpty else { return }
        _ = try? await worker.submit(job: JobID(), priority: .dictation, kind: nil) { host, _ in
            host.prewarm(kinds)
        }
    }

    /// Prepare one installed model and report its exact load result to setup and settings.
    public func prewarmModel(_ kind: ModelKind, reloading: Bool = false) async throws {
        try await worker.submit(job: JobID(), priority: .dictation, kind: kind) { host, _ in
            if reloading { host.unload(kind) }
            try host.prewarmModel(kind)
        }
        if kind == .diarizer { scheduleDiarizerIdleUnload() }
    }

    /// Hold the worker across unload and removal, so a queued job cannot reload in between.
    public func removeModel(_ kind: ModelKind, deleting: @escaping @Sendable () throws -> Void) async throws {
        try await worker.submit(job: JobID(), priority: .meeting, kind: kind) { host, _ in
            host.unload(kind)
            try deleting()
        }
    }

    public nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> {
        worker.status.subscribe()
    }

    /// Current status without subscribing.
    public nonisolated var currentStatus: SchedulerStatus {
        worker.status.current
    }

    /// Queue state, for diagnostics and tests.
    public nonisolated func snapshot() -> SchedulerSnapshot {
        worker.snapshot()
    }

    /// Fails queued jobs with `InferenceError.schedulerShutDown`, cancels the running job, waits
    /// for the worker thread to unload the engines and exit, then finishes every status stream.
    public func shutdown() async {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        worker.requestStop()
        await worker.waitForExit()
        worker.status.finishAll()
    }
}
