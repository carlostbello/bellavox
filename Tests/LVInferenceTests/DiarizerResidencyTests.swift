import Foundation
import LVCore
import LVInference
import LVTestSupport
import Synchronization
import Testing

/// Diarizer that records loads/unloads across every instance the factory makes.
final class CountingDiarizer: Diarizer, Sendable {
    let descriptor = ModelDescriptor(kind: .diarizer, assetSetId: "test", componentId: "diarizer", revision: "counting")
    let maxSpeakers = 4
    private let loaded = Atomic<Bool>(false)
    private let stats: DiarizerStats
    init(stats: DiarizerStats) { self.stats = stats }
    var isLoaded: Bool { loaded.load(ordering: .acquiring) }
    func load() throws {
        loaded.store(true, ordering: .releasing)
        stats.loads.increment()
    }
    func unload() {
        if loaded.exchange(false, ordering: .acquiringAndReleasing) { stats.unloads.increment() }
    }
    func diarize(_ audio: AudioSpan, options: DiarizationOptions, progress: (Double) -> Void, isCancelled: () -> Bool) throws -> DiarizationResult {
        progress(1)
        return DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)
    }
}

final class DiarizerStats: Sendable {
    let loads = Counter()
    let unloads = Counter()
}

@Suite struct DiarizerResidencyTests {
    static func make(idle: Duration?) -> (InferenceScheduler, DiarizerStats) {
        let stats = DiarizerStats()
        let factory = FakeEngineFactory(asr: { ScriptedASREngine() }, diarizer: { CountingDiarizer(stats: stats) })
        return (InferenceScheduler(factory: factory, diarizerIdleTimeout: idle), stats)
    }

    @Test func explicitUnloadReleasesTheDiarizerAndTheNextUseReloads() async throws {
        let (scheduler, stats) = Self.make(idle: nil)
        _ = try await scheduler.diarize(span(100), job: JobID(), options: DiarizationOptions()) { _ in }
        #expect(await scheduler.isDiarizerResident())
        #expect(stats.loads.count == 1)

        await scheduler.unloadDiarizer()
        #expect(await scheduler.isDiarizerResident() == false)
        #expect(stats.unloads.count == 1)
        await scheduler.unloadDiarizer()                   // idempotent
        #expect(stats.unloads.count == 1)

        _ = try await scheduler.diarize(span(100), job: JobID(), options: DiarizationOptions()) { _ in }
        #expect(stats.loads.count == 2)
        await scheduler.shutdown()
    }

    @Test func unloadKeepsTheASREngineResidentForDictation() async throws {
        let (scheduler, _) = Self.make(idle: nil)
        _ = try await scheduler.transcribe(span(10), job: JobID(), priority: .dictation, options: ASROptions())
        _ = try await scheduler.diarize(span(100), job: JobID(), options: DiarizationOptions()) { _ in }
        await scheduler.unloadDiarizer()
        #expect(scheduler.currentStatus == .ready)         // ASR still loaded, not .cold
        await scheduler.shutdown()
    }

    @Test func idleDiarizerIsReleasedAfterTheTimeout() async throws {
        let (scheduler, stats) = Self.make(idle: .milliseconds(50))
        #expect(scheduler.diarizerIdleTimeout == .milliseconds(50))
        _ = try await scheduler.diarize(span(100), job: JobID(), options: DiarizationOptions()) { _ in }
        try await eventually { stats.unloads.count == 1 }
        #expect(await scheduler.isDiarizerResident() == false)
        await scheduler.shutdown()
    }

    @Test func renewedUseDefersTheIdleRelease() async throws {
        let (scheduler, stats) = Self.make(idle: .milliseconds(300))
        for _ in 0..<4 {
            _ = try await scheduler.diarize(span(100), job: JobID(), options: DiarizationOptions()) { _ in }
            try await Task.sleep(for: .milliseconds(100))  // each use re-arms the timer
        }
        #expect(stats.unloads.count == 0)
        #expect(stats.loads.count == 1)
        try await eventually { stats.unloads.count == 1 }
        await scheduler.shutdown()
    }

    @Test func defaultSchedulerReleasesTheDiarizerEventually() {
        let (scheduler, _) = Self.make(idle: InferenceScheduler.defaultDiarizerIdleTimeout)
        #expect(scheduler.diarizerIdleTimeout != nil)
        #expect(InferenceScheduler.defaultDiarizerIdleTimeout > .zero)
    }
}
