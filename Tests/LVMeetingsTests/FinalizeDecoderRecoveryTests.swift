import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVMeetings

/// Scheduler whose ASR hits the TDT decoder budget (`decodeLimitExceeded`) on any span that
/// covers `poison` (meeting seconds) and is longer than `failAboveSeconds`, mirroring what the
/// real Parakeet export does on some synthetic 30 s units: a zero-duration symbol loop on one
/// encoder frame that disappears when the unit is cut differently (see
/// `ParakeetLongMeetingTests`). Every successful call returns one word 0.1 s into the span.
actor DecodeLoopScheduler: InferenceScheduling {
    let origin: HostTime
    let poison: [CaptureSourceID: Double]
    let failAboveSeconds: Double
    private(set) var spans: [(source: CaptureSourceID?, start: Double, seconds: Double, failed: Bool)] = []

    init(origin: HostTime, poison: [CaptureSourceID: Double], failAboveSeconds: Double) {
        self.origin = origin
        self.poison = poison
        self.failAboveSeconds = failAboveSeconds
    }

    /// Tracks are told apart by their (distinct) constant sample value.
    static func source(of audio: AudioSpan) -> CaptureSourceID? {
        guard let first = audio.samples.first else { return nil }
        return first > 0.15 ? .systemAudio : .microphone
    }

    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        let start = audio.start.seconds(since: origin)
        let seconds = audio.duration
        let source = Self.source(of: audio)
        let hit = source.flatMap { poison[$0] }.map { $0 >= start && $0 < start + seconds } ?? false
        let failed = hit && seconds > failAboveSeconds
        spans.append((source, start, seconds, failed))
        if failed { throw InferenceError.decodeLimitExceeded(window: 2) }
        return ASRResult(text: "w", words: [TimedWord(text: "w", start: 0.1, end: 0.3, confidence: 0.9)], meanConfidence: 0.9)
    }

    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        progress(1)
        return DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)
    }
    func cancel(_ job: JobID) async {}
    func prewarm(_ kinds: Set<ModelKind>) async {}
    nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> { AsyncStream { $0.finish() } }
    func shutdown() async {}
}

@Suite struct FinalizeDecoderRecoveryTests {
    static let seconds = 95.0
    static let micLevel: Float = 0.1
    static let systemLevel: Float = 0.2

    static func seededMeeting(previous: DerivedTranscript? = nil) async -> (MemoryMeetingStore, MeetingHeader) {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        let count = Int(seconds * CanonicalAudio.sampleRate)
        await store.seed(header: header, tracks: [
            .microphone: [Float](repeating: micLevel, count: count),
            .systemAudio: [Float](repeating: systemLevel, count: count),
        ], derived: previous)
        return (store, header)
    }

    static func finalizer(_ scheduler: DecodeLoopScheduler, _ store: MemoryMeetingStore) -> MeetingFinalizer {
        MeetingFinalizer(scheduler: scheduler, store: store, asrModel: MeetingFixtures.asrModel,
                         diarizerModel: MeetingFixtures.diarizerModel, echoSuppression: EchoSuppression(enabled: false))
    }

    /// Successful spans of one source, sorted, as (start, end) seconds.
    static func covered(_ spans: [(source: CaptureSourceID?, start: Double, seconds: Double, failed: Bool)], _ source: CaptureSourceID) -> [(Double, Double)] {
        spans.filter { $0.source == source && !$0.failed }.map { ($0.start, $0.start + $0.seconds) }.sorted { $0.0 < $1.0 }
    }

    @Test func aDecoderBudgetFailureInOneUnitIsRecoveredBySplittingThatUnit() async throws {
        let (store, header) = await Self.seededMeeting()
        // The 30 s unit holding 40 s loops at full length; its halves decode.
        let scheduler = DecodeLoopScheduler(origin: header.origin, poison: [.microphone: 40], failAboveSeconds: 20)
        let transcript = try await Self.finalizer(scheduler, store).finalize(header.id)

        let spans = await scheduler.spans
        #expect(spans.filter(\.failed).count == 1)
        // Every microphone sample was transcribed exactly once by a successful call.
        let mic = Self.covered(spans, .microphone)
        #expect(abs(mic.first!.0) < 1e-9)
        #expect(abs(mic.last!.1 - Self.seconds) < 1e-6)
        for (a, b) in zip(mic, mic.dropFirst()) { #expect(abs(a.1 - b.0) < 1e-9) }
        #expect(mic.allSatisfy { $0.1 - $0.0 <= 30 + 1e-9 })
        // One word per successful span, at that span's offset.
        let micWords = transcript.segments.filter { $0.source == .microphone }.flatMap(\.words)
        #expect(micWords.map(\.start).sorted() == mic.map { $0.0 + 0.1 })
        #expect(transcript.diarizerModel == MeetingFixtures.diarizerModel)
        #expect(await store.publishCount == 1)
        #expect(await store.tracks[header.id]?[.microphone]?.count == Int(Self.seconds * CanonicalAudio.sampleRate))
    }

    @Test func audioThatKeepsHittingTheBudgetDownToTheMinimumPieceIsSkippedAndTheRestPublishes() async throws {
        let (store, header) = await Self.seededMeeting()
        // Loops at every length on the system track around 70 s.
        let scheduler = DecodeLoopScheduler(origin: header.origin, poison: [.systemAudio: 70], failAboveSeconds: 0)
        let transcript = try await Self.finalizer(scheduler, store).finalize(header.id)

        let spans = await scheduler.spans
        let system = Self.covered(spans, .systemAudio)
        // The hole is the one piece holding 70 s, no longer than the minimum retry piece.
        var holes: [(Double, Double)] = []
        if abs(system.first!.0) > 1e-9 { holes.append((0, system.first!.0)) }
        for (a, b) in zip(system, system.dropFirst()) where b.0 - a.1 > 1e-9 { holes.append((a.1, b.0)) }
        if Self.seconds - system.last!.1 > 1e-6 { holes.append((system.last!.1, Self.seconds)) }
        #expect(holes.count == 1)
        if let hole = holes.first {
            #expect(hole.0 <= 70 && hole.1 > 70)
            #expect(hole.1 - hole.0 <= Double(MeetingFinalizer.minimumRetrySamples) / CanonicalAudio.sampleRate + 1e-9)
            // No segment spans the skipped audio.
            #expect(!transcript.segments.contains { $0.source == .systemAudio && $0.start < hole.0 && $0.end > hole.1 })
        }
        // The microphone track is untouched by the system track's trouble.
        #expect(Self.covered(spans, .microphone).count == 4)
        #expect(await store.publishCount == 1)
    }

    @Test func aTrackThatHitsTheBudgetEverywhereStillFailsTheStageAndKeepsThePreviousTranscript() async throws {
        let previous = DerivedTranscript(asrModel: MeetingFixtures.asrModel, diarizerModel: nil, segments: [], saturatedSources: [])
        let (store, header) = await Self.seededMeeting(previous: previous)
        let looping = AlwaysLoopingScheduler()
        let finalizer = MeetingFinalizer(scheduler: looping, store: store, echoSuppression: EchoSuppression(enabled: false))

        await #expect(throws: MeetingFinalizeError.stageFailed(
            .transcribe(.microphone, startSeconds: 0), reason: "speech decoder reached its safety limit"
        )) {
            try await finalizer.finalize(header.id)
        }
        #expect(await store.publishCount == 0)
        #expect(await store.derived[header.id] == previous)
        #expect(await store.tracks[header.id]?[.microphone]?.count == Int(Self.seconds * CanonicalAudio.sampleRate))
    }
}

/// Every ASR call hits the decoder budget.
actor AlwaysLoopingScheduler: InferenceScheduling {
    private(set) var calls = 0
    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        calls += 1
        throw InferenceError.decodeLimitExceeded(window: 0)
    }
    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)
    }
    func cancel(_ job: JobID) async {}
    func prewarm(_ kinds: Set<ModelKind>) async {}
    nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> { AsyncStream { $0.finish() } }
    func shutdown() async {}
}

@Suite struct ASRUnitSplitTests {
    /// The shortest unit the planner can emit is the remainder after a cut at the latest
    /// candidate frame centre (`hardEnd - 800`): 801 samples (50 ms) for a track one sample longer
    /// than 30 s. `ParakeetLongMeetingTests` decodes that size (and every window-plan edge) with
    /// the real model without throwing (below one 80 ms frame it is reported as silence).
    @Test func shortestTrailingUnitIsAboutFiftyMilliseconds() {
        let maxLen = 16_000 * 30
        var shortest = Int.max
        for extra in [1, 2, 160, 799, 800, 801, 1_279, 1_280, 1_281, 16_000] {
            // Loud everywhere except a silent last 100 ms before the hard cut.
            var samples = [Float](repeating: 0.5, count: maxLen + extra)
            for i in (maxLen - 1_600)..<maxLen { samples[i] = 0 }
            let units = ASRUnitPlanner.units(samples: samples)
            #expect(units.last?.upperBound == samples.count)
            shortest = min(shortest, units.map(\.count).min() ?? 0)
        }
        #expect(shortest == 801)
    }

    @Test func splitCutsAtTheQuietestPointInTheMiddleHalf() {
        var samples = [Float](repeating: 0.5, count: 16_000 * 20)
        for i in (16_000 * 12)..<(16_000 * 12 + 3_200) { samples[i] = 0 }
        let pieces = ASRUnitPlanner.split(samples: samples)
        #expect(pieces.count == 2)
        #expect(pieces.first?.lowerBound == 0 && pieces.last?.upperBound == samples.count)
        #expect(pieces[0].upperBound == pieces[1].lowerBound)
        #expect(pieces[0].upperBound >= 16_000 * 12 && pieces[0].upperBound <= 16_000 * 12 + 3_200)
    }

    @Test func splitStaysInsideTheMiddleHalfAndRejectsTinyInput() {
        let samples = [Float](repeating: 0.5, count: 16_000 * 8)
        let pieces = ASRUnitPlanner.split(samples: samples)
        #expect(pieces.count == 2)
        #expect(pieces[0].upperBound >= samples.count / 4 && pieces[0].upperBound <= samples.count * 3 / 4)
        #expect(ASRUnitPlanner.split(samples: [Float](repeating: 0.5, count: 1_000)).isEmpty)
        #expect(ASRUnitPlanner.split(samples: []).isEmpty)
    }
}
