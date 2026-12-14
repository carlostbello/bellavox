import Foundation
import LVCore
import Synchronization

// Test doubles shared by every test target. They prove orchestration logic only: they say nothing
// about Core ML, AppKit, TCC, audio devices or real model accuracy (docs/test-plan.md §1).

public final class ManualClock: HostClock {
    private let value: Mutex<UInt64>
    public init(start: HostTime = HostTime(nanos: 1_000_000_000)) { value = Mutex(start.nanos) }
    public func now() -> HostTime { HostTime(nanos: value.withLock { $0 }) }
    public func advance(seconds: Double) { value.withLock { $0 &+= UInt64(seconds * 1e9) } }
}

public enum Signals {
    public static func sine(frequency: Double, seconds: Double, amplitude: Float = 0.5, sampleRate: Double = CanonicalAudio.sampleRate) -> [Float] {
        let n = Int(seconds * sampleRate)
        return (0..<n).map { i in amplitude * Float(sin(2 * Double.pi * frequency * Double(i) / sampleRate)) }
    }
    public static func silence(seconds: Double, sampleRate: Double = CanonicalAudio.sampleRate) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * sampleRate))
    }
    /// Deterministic pseudo-noise (LCG) so tests are reproducible.
    public static func noise(seconds: Double, amplitude: Float = 0.1, seed: UInt64 = 42) -> [Float] {
        var s = seed
        return (0..<Int(seconds * CanonicalAudio.sampleRate)).map { _ in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return amplitude * (Float(Int64(bitPattern: s >> 11) % 2_000_001) / 1_000_000 - 1)
        }
    }
}

/// ASR engine returning scripted results; records every span it was given.
public final class ScriptedASREngine: ASREngine, @unchecked Sendable {
    public let descriptor = ModelDescriptor(kind: .asr, assetSetId: "test", componentId: "asr", revision: "fake")
    public private(set) var isLoaded = false
    public var results: [ASRResult]
    public var delayPerCall: TimeInterval
    public var loadError: ModelError?
    public private(set) var receivedSpans: [AudioSpan] = []
    public private(set) var loadCount = 0

    public init(results: [ASRResult] = [], delayPerCall: TimeInterval = 0, loadError: ModelError? = nil) {
        self.results = results
        self.delayPerCall = delayPerCall
        self.loadError = loadError
    }

    public func load() throws {
        loadCount += 1
        if let loadError { throw loadError }
        isLoaded = true
    }
    public func unload() { isLoaded = false }

    public func transcribe(_ audio: AudioSpan, options: ASROptions, isCancelled: () -> Bool) throws -> ASRResult {
        receivedSpans.append(audio)
        let steps = max(1, Int(delayPerCall / 0.005))
        for _ in 0..<steps {
            if isCancelled() { throw InferenceError.cancelled }
            if delayPerCall > 0 { Thread.sleep(forTimeInterval: delayPerCall / Double(steps)) }
        }
        if isCancelled() { throw InferenceError.cancelled }
        if results.isEmpty { return ASRResult(text: "test", words: [TimedWord(text: "test", start: 0, end: 0.4, confidence: 0.9)], meanConfidence: 0.9) }
        return results.count > 1 ? results.removeFirst() : results[0]
    }
}

public final class ScriptedDiarizer: Diarizer, @unchecked Sendable {
    public let descriptor = ModelDescriptor(kind: .diarizer, assetSetId: "test", componentId: "diarizer", revision: "fake")
    public let maxSpeakers = 4
    public private(set) var isLoaded = false
    public var result: DiarizationResult
    public init(result: DiarizationResult = DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)) {
        self.result = result
    }
    public func load() throws { isLoaded = true }
    public func unload() { isLoaded = false }
    public func diarize(_ audio: AudioSpan, options: DiarizationOptions, progress: (Double) -> Void, isCancelled: () -> Bool) throws -> DiarizationResult {
        if isCancelled() { throw InferenceError.cancelled }
        progress(1)
        return result
    }
}

public struct FakeEngineFactory: EngineFactory, @unchecked Sendable {
    public let asr: @Sendable () throws -> any ASREngine
    public let diarizer: @Sendable () throws -> any Diarizer
    public init(asr: @escaping @Sendable () throws -> any ASREngine = { ScriptedASREngine() },
                diarizer: @escaping @Sendable () throws -> any Diarizer = { ScriptedDiarizer() }) {
        self.asr = asr
        self.diarizer = diarizer
    }
    public func makeASR() throws -> any ASREngine { try asr() }
    public func makeDiarizer() throws -> any Diarizer { try diarizer() }
}

/// Scheduler double for coordinator tests: immediate scripted results, records jobs and cancels.
public actor FakeScheduler: InferenceScheduling {
    public var asrResult: ASRResult
    public var diarizationResult: DiarizationResult
    public var delayNanoseconds: UInt64
    public var failure: (any Error)?
    public private(set) var transcribed: [(JobID, AudioSpan)] = []
    public private(set) var cancelled: Set<JobID> = []

    public init(asrResult: ASRResult = ASRResult(text: "hello world", words: [], meanConfidence: 0.9),
                diarizationResult: DiarizationResult = DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false),
                delayNanoseconds: UInt64 = 0) {
        self.asrResult = asrResult
        self.diarizationResult = diarizationResult
        self.delayNanoseconds = delayNanoseconds
    }

    public func setASRResult(_ r: ASRResult) { asrResult = r }
    public func setDelay(_ ns: UInt64) { delayNanoseconds = ns }
    public func setFailure(_ e: (any Error)?) { failure = e }

    public func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        transcribed.append((job, audio))
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        if cancelled.contains(job) { throw InferenceError.cancelled }
        if let failure { throw failure }
        return asrResult
    }
    public func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        if cancelled.contains(job) { throw InferenceError.cancelled }
        progress(1)
        return diarizationResult
    }
    public func cancel(_ job: JobID) async { cancelled.insert(job) }
    public func prewarm(_ kinds: Set<ModelKind>) async {}
    public nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> {
        AsyncStream { $0.yield(.ready); $0.finish() }
    }
    public func shutdown() async {}
}

/// Delivery double: records deliveries; outcome is scripted.
public actor FakeDelivery: TextDelivering {
    public private(set) var correctionEligibility: [Bool] = []
    public func deliver(_ text: String, job: JobID, to target: DeliveryTarget,
                        allowCorrectionLearning: Bool,
                        isCurrent: @escaping @Sendable () async -> Bool,
                        onPastePosted: @escaping @Sendable () async -> Void) async -> DeliveryOutcome {
        correctionEligibility.append(allowCorrectionLearning)
        let result = await deliver(text, job: job, to: target, isCurrent: isCurrent)
        if result == .pasted { await onPastePosted() }
        return result
    }

    public var outcome: DeliveryOutcome
    public private(set) var delivered: [(JobID, String)] = []
    public private(set) var copied: [String] = []
    public init(outcome: DeliveryOutcome = .pasted, copySucceeds: Bool = true) {
        self.outcome = outcome
        self.copySucceeds = copySucceeds
    }
    public func setOutcome(_ o: DeliveryOutcome) { outcome = o }
    public func deliver(_ text: String, job: JobID, to target: DeliveryTarget, isCurrent: @escaping @Sendable () async -> Bool) async -> DeliveryOutcome {
        guard await isCurrent() else { return .cancelled }
        delivered.append((job, text))
        return outcome
    }
    /// Copy mode: whether `copyForRecovery` reports success.
    public var copySucceeds = true
    public func setCopySucceeds(_ value: Bool) { copySucceeds = value }
    @discardableResult
    public func copyForRecovery(_ text: String) async -> Bool { copied.append(text); return copySucceeds }
    public func pasteLast(_ text: String) async -> DeliveryOutcome { delivered.append((JobID(), text)); return outcome }
}

/// In-memory history store.
public actor MemoryHistoryStore: HistoryStoring {
    public private(set) var entries: [DictationEntry] = []
    public init() {}
    public func append(_ entry: DictationEntry) async throws { entries.append(entry) }
    public func last() async throws -> DictationEntry? { entries.last }
    public func recent(limit: Int) async throws -> [DictationEntry] { Array(entries.suffix(limit).reversed()) }
    public func delete(_ id: UUID) async throws { entries.removeAll { $0.id == id } }
    public func purge(olderThan: Date) async throws { entries.removeAll { $0.createdAt < olderThan } }
    public func deleteAll() async throws { entries.removeAll() }
}

/// Recording double for dictation tests. Returns the samples it was configured with.
public actor FakeDictationRecorder: DictationRecording {
    public var samples: [Float]
    public private(set) var begun: [JobID] = []
    public private(set) var cancelledJobs: [JobID] = []
    public private(set) var muteEvents: [(Bool, HostTime)] = []
    public init(samples: [Float] = Signals.sine(frequency: 220, seconds: 1)) { self.samples = samples }
    public func prewarm() async throws {}
    public func idle() async {}
    public func begin(_ job: JobID, pressedAt: HostTime) async throws { begun.append(job) }
    public func setMuted(_ muted: Bool, at: HostTime, job: JobID) async { muteEvents.append((muted, at)) }
    public func finish(_ job: JobID, releasedAt: HostTime) async throws -> AudioSpan {
        guard begun.last == job else { throw CaptureError.jobMismatch }
        return AudioSpan(samples: samples, start: HostTime(nanos: 0))
    }
    public func cancel(_ job: JobID) async { cancelledJobs.append(job) }
    public nonisolated func currentLevel() -> Float { 0 }
}
