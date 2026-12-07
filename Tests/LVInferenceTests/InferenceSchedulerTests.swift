import Foundation
import LVCore
import LVInference
import LVTestSupport
import Synchronization
import Testing

// MARK: - Test doubles

/// Thread-safe event log shared between the test and the worker thread.
final class EventLog: Sendable {
    private let spans = Mutex<[Int]>([])
    private let threads = Mutex<[String]>([])
    private let factoryThreads = Mutex<[String]>([])

    func recordSpan(_ count: Int) { spans.withLock { $0.append(count) } }
    func recordThread(_ name: String) { threads.withLock { $0.append(name) } }
    func recordFactory(_ name: String) { factoryThreads.withLock { $0.append(name) } }

    var spanCounts: [Int] { spans.withLock { $0 } }
    var threadNames: [String] { threads.withLock { $0 } }
    var factoryThreadNames: [String] { factoryThreads.withLock { $0 } }
}

/// Holds spans of exactly `blockedCount` samples until opened (or the job is cancelled).
final class Gate: Sendable {
    let blockedCount: Int
    private let isOpen = Atomic<Bool>(false)
    init(blocking count: Int) { blockedCount = count }
    func open() { isOpen.store(true, ordering: .releasing) }
    func blocks(_ count: Int) -> Bool { count == blockedCount && !isOpen.load(ordering: .acquiring) }
}

final class Counter: Sendable {
    private let value = Atomic<Int>(0)
    func increment() { _ = value.wrappingAdd(1, ordering: .relaxed) }
    var count: Int { value.load(ordering: .relaxed) }
}

/// ASR engine that records the thread and span of every call and can be held at a gate.
final class GatedASR: ASREngine, @unchecked Sendable {
    let descriptor = ModelDescriptor(kind: .asr, assetSetId: "test", componentId: "asr", revision: "gated")
    private(set) var isLoaded = false
    private let log: EventLog
    private let gate: Gate

    init(log: EventLog, gate: Gate) {
        self.log = log
        self.gate = gate
    }

    func load() throws {
        log.recordThread(Thread.current.name ?? "")
        isLoaded = true
    }

    func unload() { isLoaded = false }

    func transcribe(_ audio: AudioSpan, options: ASROptions, isCancelled: () -> Bool) throws -> ASRResult {
        log.recordThread(Thread.current.name ?? "")
        log.recordSpan(audio.samples.count)
        while gate.blocks(audio.samples.count) {
            if isCancelled() { throw InferenceError.cancelled }
            Thread.sleep(forTimeInterval: 0.001)
        }
        if isCancelled() { throw InferenceError.cancelled }
        return ASRResult(text: "n\(audio.samples.count)", words: [], meanConfidence: 1)
    }
}

struct WaitTimeout: Error {}

/// Polls `condition` until it holds or the timeout elapses.
func eventually(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("condition not met before timeout")
    throw WaitTimeout()
}

func span(_ count: Int) -> AudioSpan {
    AudioSpan(samples: [Float](repeating: 0.1, count: count), start: HostTime(nanos: 0))
}

func makeGated(maxQueue: Int = 16, blocking: Int = 1) -> (InferenceScheduler, EventLog, Gate, Counter) {
    let log = EventLog()
    let gate = Gate(blocking: blocking)
    let made = Counter()
    let factory = FakeEngineFactory(asr: {
        made.increment()
        log.recordFactory(Thread.current.name ?? "")
        return GatedASR(log: log, gate: gate)
    })
    return (InferenceScheduler(factory: factory, maxQueue: maxQueue), log, gate, made)
}

/// Diarizer that takes `chunks` steps of `stepSeconds`, reporting progress after each one.
final class SlowDiarizer: Diarizer, @unchecked Sendable {
    let descriptor = ModelDescriptor(kind: .diarizer, assetSetId: "test", componentId: "diarizer", revision: "slow")
    let maxSpeakers = 4
    private(set) var isLoaded = false
    let started = Atomic<Bool>(false)
    let finished = Atomic<Bool>(false)
    let chunks: Int
    let stepSeconds: Double
    init(chunks: Int, stepSeconds: Double) {
        self.chunks = chunks
        self.stepSeconds = stepSeconds
    }
    func load() throws { isLoaded = true }
    func unload() { isLoaded = false }
    func diarize(_ audio: AudioSpan, options: DiarizationOptions, progress: (Double) -> Void, isCancelled: () -> Bool) throws -> DiarizationResult {
        started.store(true, ordering: .releasing)
        for i in 0..<chunks {
            if isCancelled() { throw InferenceError.cancelled }
            Thread.sleep(forTimeInterval: stepSeconds)
            progress(Double(i + 1) / Double(chunks))
        }
        finished.store(true, ordering: .releasing)
        return DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)
    }
}

// MARK: - Tests

@Suite struct InferenceSchedulerTests {
    @Test func dictationRunsBeforeQueuedMeetingWorkAndFIFOWithinPriority() async throws {
        let (scheduler, log, gate, _) = makeGated()
        let blocker = Task { try await scheduler.transcribe(span(1), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().runningJob != nil }

        let meeting1 = Task { try await scheduler.transcribe(span(2), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().pendingJobs == 1 }
        let meeting2 = Task { try await scheduler.transcribe(span(3), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().pendingJobs == 2 }
        let dictation1 = Task { try await scheduler.transcribe(span(4), job: JobID(), priority: .dictation, options: ASROptions()) }
        try await eventually { scheduler.snapshot().pendingJobs == 3 }
        let dictation2 = Task { try await scheduler.transcribe(span(5), job: JobID(), priority: .dictation, options: ASROptions()) }
        try await eventually { scheduler.snapshot().pendingJobs == 4 }

        gate.open()
        let results = try await [blocker.value, meeting1.value, meeting2.value, dictation1.value, dictation2.value]
        #expect(results.map(\.text) == ["n1", "n2", "n3", "n4", "n5"])
        #expect(log.spanCounts == [1, 4, 5, 2, 3])
        await scheduler.shutdown()
    }

    @Test func enginesAreCreatedOnceAndOnlyOnTheWorkerThread() async throws {
        let (scheduler, log, _, made) = makeGated(blocking: -1)
        for n in 10..<13 {
            _ = try await scheduler.transcribe(span(n), job: JobID(), priority: .dictation, options: ASROptions())
        }
        #expect(made.count == 1)
        #expect(log.factoryThreadNames == [InferenceScheduler.threadName])
        #expect(!log.threadNames.isEmpty)
        #expect(log.threadNames.allSatisfy { $0 == InferenceScheduler.threadName })
        await scheduler.shutdown()
    }

    @Test func cancelBeforeStartRemovesTheJobWithoutRunningIt() async throws {
        let (scheduler, log, gate, _) = makeGated()
        let blocker = Task { try await scheduler.transcribe(span(1), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().runningJob != nil }

        let job = JobID()
        let queued = Task { try await scheduler.transcribe(span(2), job: job, priority: .dictation, options: ASROptions()) }
        try await eventually { scheduler.snapshot().pendingJobs == 1 }
        await scheduler.cancel(job)
        #expect(scheduler.snapshot().pendingJobs == 0)

        await #expect(throws: CancellationError.self) { try await queued.value }
        gate.open()
        _ = try await blocker.value
        #expect(log.spanCounts == [1])

        // The cancelled id is tombstoned: resubmitting under it is rejected without running.
        await #expect(throws: CancellationError.self) {
            try await scheduler.transcribe(span(3), job: job, priority: .dictation, options: ASROptions())
        }
        #expect(log.spanCounts == [1])
        await scheduler.shutdown()
    }

    @Test func cancelDuringRunStopsTheEngineAndThrowsCancellation() async throws {
        let (scheduler, log, _, _) = makeGated()
        let job = JobID()
        let running = Task { try await scheduler.transcribe(span(1), job: job, priority: .dictation, options: ASROptions()) }
        try await eventually { scheduler.snapshot().runningJob == job }
        await scheduler.cancel(job)
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(log.spanCounts == [1])

        // The worker is free again.
        let next = try await scheduler.transcribe(span(7), job: JobID(), priority: .dictation, options: ASROptions())
        #expect(next.text == "n7")
        await scheduler.shutdown()
    }

    @Test func taskCancellationCancelsQueuedAndRunningJobs() async throws {
        let (scheduler, log, gate, _) = makeGated()
        let running = Task { try await scheduler.transcribe(span(1), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().runningJob != nil }
        let queued = Task { try await scheduler.transcribe(span(2), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().pendingJobs == 1 }

        queued.cancel()
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(scheduler.snapshot().pendingJobs == 0)

        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
        gate.open()
        #expect(log.spanCounts == [1])
        await scheduler.shutdown()
    }

    @Test func queueIsBounded() async throws {
        let (scheduler, _, gate, _) = makeGated(maxQueue: 2)
        let blocker = Task { try await scheduler.transcribe(span(1), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().runningJob != nil }
        let a = Task { try await scheduler.transcribe(span(2), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().pendingJobs == 1 }
        let b = Task { try await scheduler.transcribe(span(3), job: JobID(), priority: .dictation, options: ASROptions()) }
        try await eventually { scheduler.snapshot().pendingJobs == 2 }

        await #expect(throws: InferenceError.queueFull) {
            try await scheduler.transcribe(span(4), job: JobID(), priority: .dictation, options: ASROptions())
        }
        gate.open()
        _ = try await [blocker.value, a.value, b.value]
        await scheduler.shutdown()
    }

    @Test func loadFailurePropagatesAndTheNextRequestRetries() async throws {
        let failure = ModelError.loadFailed(component: "asr", reason: "test")
        let engine = ScriptedASREngine(loadError: failure)
        let made = Counter()
        let factory = FakeEngineFactory(asr: {
            made.increment()
            return engine
        })
        let scheduler = InferenceScheduler(factory: factory)
        let updates = scheduler.statusUpdates()
        let sawFailure = Task { () -> SchedulerStatus? in
            for await status in updates {
                if case .failed = status { return status }
            }
            return nil
        }

        await #expect(throws: failure) {
            try await scheduler.transcribe(span(16_000), job: JobID(), priority: .dictation, options: ASROptions())
        }
        #expect(await sawFailure.value == SchedulerStatus.failed(.asr, failure))
        #expect(scheduler.currentStatus == .failed(.asr, failure))

        engine.loadError = nil
        let result = try await scheduler.transcribe(span(16_000), job: JobID(), priority: .dictation, options: ASROptions())
        #expect(result.text == "test")
        #expect(engine.loadCount == 2)
        // A failed load discards the engine; the retry asks the factory again (which re-verifies assets).
        #expect(made.count == 2)
        #expect(scheduler.currentStatus == .ready)
        await scheduler.shutdown()
    }

    @Test func factoryFailureIsRetriedOnTheNextRequest() async throws {
        let attempts = Counter()
        let factory = FakeEngineFactory(asr: {
            attempts.increment()
            if attempts.count == 1 { throw ModelError.notProvisioned(component: "asr") }
            return ScriptedASREngine()
        })
        let scheduler = InferenceScheduler(factory: factory)
        await #expect(throws: ModelError.notProvisioned(component: "asr")) {
            try await scheduler.transcribe(span(100), job: JobID(), priority: .dictation, options: ASROptions())
        }
        _ = try await scheduler.transcribe(span(100), job: JobID(), priority: .dictation, options: ASROptions())
        #expect(attempts.count == 2)
        await scheduler.shutdown()
    }

    @Test func prewarmLoadsWithoutAJob() async throws {
        let (scheduler, log, _, made) = makeGated(blocking: -1)
        #expect(scheduler.currentStatus == .cold)
        await scheduler.prewarm([.asr])
        #expect(made.count == 1)
        #expect(scheduler.currentStatus == .ready)
        #expect(log.threadNames == [InferenceScheduler.threadName]) // load() only
        await scheduler.shutdown()
    }

    @Test func deletesOnlyAfterUnloadingAndPrewarmsAfterReinstall() async throws {
        let engine = GatedASR(log: EventLog(), gate: Gate(blocking: -1))
        let available = Atomic(true)
        let factory = FakeEngineFactory(asr: {
            guard available.load(ordering: .acquiring) else { throw ModelError.notProvisioned(component: "asr") }
            return engine
        })
        let scheduler = InferenceScheduler(factory: factory)
        try await scheduler.prewarmModel(.asr)
        #expect(scheduler.currentStatus == .ready)
        try await scheduler.removeModel(.asr) {
            #expect(!engine.isLoaded)
            available.store(false, ordering: .releasing)
        }
        await #expect(throws: ModelError.notProvisioned(component: "asr")) { try await scheduler.prewarmModel(.asr) }
        available.store(true, ordering: .releasing)
        try await scheduler.prewarmModel(.asr)
        #expect(scheduler.currentStatus == .ready)
        await scheduler.shutdown()
    }

    @Test func diarizeRunsAtMeetingPriorityAndReportsProgress() async throws {
        let scheduler = InferenceScheduler(factory: FakeEngineFactory())
        let progress = Counter()
        let result = try await scheduler.diarize(span(100), job: JobID(), options: DiarizationOptions()) { _ in progress.increment() }
        #expect(result.speakerCount == 0)
        #expect(progress.count == 1)
        await scheduler.shutdown()
    }

    @Test func shutdownFailsQueuedJobsAndRejectsNewOnes() async throws {
        let (scheduler, _, _, _) = makeGated()
        let running = Task { try await scheduler.transcribe(span(1), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().runningJob != nil }
        let queued = Task { try await scheduler.transcribe(span(2), job: JobID(), priority: .meeting, options: ASROptions()) }
        try await eventually { scheduler.snapshot().pendingJobs == 1 }

        await scheduler.shutdown()
        await #expect(throws: InferenceError.schedulerShutDown) { try await queued.value }
        await #expect(throws: CancellationError.self) { try await running.value }
        await #expect(throws: InferenceError.schedulerShutDown) {
            try await scheduler.transcribe(span(3), job: JobID(), priority: .dictation, options: ASROptions())
        }
        #expect(scheduler.snapshot().isShutDown)
    }

    @Test func jobIdentityIsPreservedPerSubmission() async throws {
        let (scheduler, _, _, _) = makeGated(blocking: -1)
        async let a = scheduler.transcribe(span(21), job: JobID(), priority: .dictation, options: ASROptions())
        async let b = scheduler.transcribe(span(22), job: JobID(), priority: .meeting, options: ASROptions())
        async let c = scheduler.transcribe(span(23), job: JobID(), priority: .dictation, options: ASROptions())
        let results = try await [a, b, c]
        #expect(results.map(\.text) == ["n21", "n22", "n23"])
        await scheduler.shutdown()
    }

    // Regression (Neon review #5): dictation must not wait for a whole meeting diarization.
    @Test func dictationPreemptsLongDiarizationBetweenChunks() async throws {
        let diarizer = SlowDiarizer(chunks: 100, stepSeconds: 0.02)   // ~2 s total
        let scheduler = InferenceScheduler(factory: FakeEngineFactory(asr: { ScriptedASREngine() }, diarizer: { diarizer }))
        let meeting = Task {
            try await scheduler.diarize(span(100), job: JobID(), options: DiarizationOptions()) { _ in }
        }
        try await eventually { diarizer.started.load(ordering: .acquiring) }
        let result = try await scheduler.transcribe(span(16_000), job: JobID(), priority: .dictation, options: ASROptions())
        #expect(result.text == "test")
        let finishedEarly = diarizer.finished.load(ordering: .acquiring)
        #expect(finishedEarly == false)
        _ = try await meeting.value
        let finishedLate = diarizer.finished.load(ordering: .acquiring)
        #expect(finishedLate)
        await scheduler.shutdown()
    }
}
