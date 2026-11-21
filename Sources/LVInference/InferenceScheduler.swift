import Foundation
import LVCore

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
public actor InferenceScheduler: InferenceScheduling {
    public static let threadName = InferenceWorker.threadName

    private let worker: InferenceWorker

    public init(factory: any EngineFactory, maxQueue: Int = 16) {
        let worker = InferenceWorker(factory: factory, maxQueue: maxQueue)
        worker.start()
        self.worker = worker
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
        let worker = self.worker
        return try await worker.submit(job: job, priority: .meeting, kind: .diarizer) { host, isCancelled in
            try host.diarize(audio, options: options, progress: { fraction in
                progress(fraction)
                // Between Sortformer chunks: let queued dictation ASR run (different engine).
                worker.servicePreemptions(host: host, outerPriority: .meeting, busyKind: .diarizer)
            }, isCancelled: isCancelled)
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
        worker.requestStop()
        await worker.waitForExit()
        worker.status.finishAll()
    }
}
