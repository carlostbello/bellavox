import Foundation

/// ASR engine. Deliberately NOT `Sendable`: instances are created by an `EngineFactory` and
/// used only on the scheduler's dedicated thread, so concurrent use of one model is impossible.
public protocol ASREngine: AnyObject {
    var descriptor: ModelDescriptor { get }
    var isLoaded: Bool { get }
    func load() throws
    func unload()
    /// Blocking. Must poll `isCancelled` between model calls and throw `InferenceError.cancelled`.
    func transcribe(_ audio: AudioSpan, options: ASROptions, isCancelled: () -> Bool) throws -> ASRResult
}

/// Diarizer engine. Same confinement rule as `ASREngine`.
public protocol Diarizer: AnyObject {
    var descriptor: ModelDescriptor { get }
    var maxSpeakers: Int { get }
    var isLoaded: Bool { get }
    func load() throws
    func unload()
    func diarize(_ audio: AudioSpan, options: DiarizationOptions, progress: (Double) -> Void, isCancelled: () -> Bool) throws -> DiarizationResult
}

/// Constructs engines on the scheduler thread. Factories hold only verified asset locations.
public protocol EngineFactory: Sendable {
    func makeASR() throws -> any ASREngine
    func makeDiarizer() throws -> any Diarizer
}

public enum InferencePriority: Int, Sendable, Comparable {
    case preview = -1
    case meeting = 0
    case dictation = 1
    public static func < (a: InferencePriority, b: InferencePriority) -> Bool { a.rawValue < b.rawValue }
}

public enum SchedulerStatus: Sendable, Equatable {
    case cold
    case loading(ModelKind)
    case ready
    case busy(ModelKind, InferencePriority)
    case failed(ModelKind, ModelError)
}

/// Single owner of all blocking native inference calls.
public protocol InferenceScheduling: Sendable {
    /// Throws `CancellationError` or `InferenceError.cancelled` when the job is cancelled.
    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult
    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult
    func cancel(_ job: JobID) async
    func prewarm(_ kinds: Set<ModelKind>) async
    func statusUpdates() -> AsyncStream<SchedulerStatus>
    func shutdown() async
    /// Releases the diarizer engine if it is resident and idle; the next diarization reloads it.
    func unloadDiarizer() async
}

extension InferenceScheduling {
    /// Default: nothing to release (test doubles and schedulers without a resident diarizer).
    public func unloadDiarizer() async {}
}
