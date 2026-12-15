import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVMeetings

/// Hex src/meeting/transcript.rs: finalized tracks are reused independently.
@Suite struct MeetingFinalizeReuseTests {
    @Test func completeDraftPreservesTextWordsAndBoundsThroughRefinalize() async throws {
        let store = MemoryMeetingStore()
        var header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        header.endedAt = Date()
        let samples = RollingFixtures.track(seconds: 24)
        await store.seed(header: header, tracks: [.microphone: samples, .systemAudio: samples])
        let liveASR = ScriptedRollingScheduler(script: RollingFixtures.script)
        let rolling = RollingTranscriber(
            store: store, scheduler: liveASR, asrModel: MeetingFixtures.asrModel,
            configuration: RollingTranscriber.Configuration(echoSuppression: .disabled)
        )
        await rolling.prepare(meetingID: header.id, origin: header.origin, sources: header.sources)
        await rolling.processOnce()
        let draft = try #require(await rolling.stop())
        #expect(draft.completeBySource == [.microphone: true, .systemAudio: true])
        #expect(!draft.segments.isEmpty)
        let scheduler = ReuseScheduler()
        let finalizer = MeetingFinalizer(scheduler: scheduler, store: store, attribute: { words, _, source in
            words.map { _ in .speaker(SpeakerKey(source: source, slot: 4)) }
        })
        let first = try await finalizer.finalize(header.id)
        let second = try await finalizer.finalize(header.id)
        #expect(await scheduler.asrCalls == 0)
        #expect(await scheduler.diarizations == 2)
        #expect(first.asrModel == MeetingFixtures.asrModel)
        #expect(first.segments == second.segments)
        #expect(first.segments.map(\.id) == draft.segments.map(\.id))
        for (live, final) in zip(draft.segments, first.segments) {
            #expect(live.text == final.text && live.start == final.start && live.end == final.end && live.words == final.words)
            if final.source == .microphone {
                #expect(live == final)
            } else {
                #expect(final.attribution == .speaker(SpeakerKey(source: .systemAudio, slot: 4)))
            }
        }
    }

    @Test(arguments: [false, true])
    func recoversIncompleteTrackAndRejectsStaleCoverage(reuseFlag: Bool) async throws {
        let store = MemoryMeetingStore()
        var header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        header.endedAt = Date()
        let samples = Signals.sine(frequency: 220, seconds: 5)
        await store.seed(header: header, tracks: [.microphone: samples, .systemAudio: samples])
        let previous = SegmentBuilder.build(words: MeetingFixtures.words, attributions: [], source: .microphone)
        try await store.saveRolling(RollingTranscript(
            coveredSecondsBySource: [.microphone: 5, .systemAudio: 2],
            segments: previous, isIncomplete: !reuseFlag,
            completeBySource: [.microphone: true, .systemAudio: reuseFlag]
        ), for: header.id)
        let scheduler = ReuseScheduler()
        let output = try await MeetingFinalizer(scheduler: scheduler, store: store).finalize(header.id)
        #expect(await scheduler.asrCalls == 1)
        #expect(output.segments.filter { $0.source == .microphone } == previous)
        #expect(output.segments.filter { $0.source == .systemAudio }.map(\.text) == ["Recovered."])
    }

    @Test func disablingExperimentsRebuildsOnlyTheMicFromRawAudio() async throws {
        let store = MemoryMeetingStore()
        var header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        header.endedAt = Date()
        let samples = Signals.sine(frequency: 220, seconds: 5)
        await store.seed(header: header, tracks: [.microphone: samples, .systemAudio: samples])
        try await store.saveRolling(RollingTranscript(
            coveredSecondsBySource: [.microphone: 5, .systemAudio: 5],
            completeBySource: [.microphone: true, .systemAudio: true], experimentalMic: true
        ), for: header.id)
        let scheduler = ReuseScheduler()
        let output = try await MeetingFinalizer(scheduler: scheduler, store: store, echoSuppression: .disabled).finalize(header.id)
        #expect(await scheduler.asrCalls == 1)
        #expect(output.segments.map(\.source) == [.microphone])
    }

    @Test func oldAndInterruptedDraftsUseOfflineChunking() async throws {
        let samples = RollingFixtures.track(seconds: 24)
        for completeBySource in [nil, [CaptureSourceID.microphone: false]] {
            let store = MemoryMeetingStore()
            let header = MeetingFixtures.header(sources: [.microphone])
            await store.seed(header: header, tracks: [.microphone: samples])
            try await store.saveRolling(RollingTranscript(
                coveredSecondsBySource: [.microphone: 24], completeBySource: completeBySource
            ), for: header.id)

            let recovery = MeetingRecovery()
            #expect(await recovery.recoverableMeetings(in: store).map(\.id) == [header.id])
            _ = try await recovery.prepareForFinalize(header, in: store)

            let scheduler = ScriptedRollingScheduler(script: RollingFixtures.script)
            let finalizer = MeetingFinalizer(scheduler: scheduler, store: store)
            let final = try await finalizer.finalize(header.id)
            let calls = await scheduler.calls
            #expect(calls.count >= 2)
            #expect(calls.allSatisfy { $0.duration <= 16 })
            #expect(final.segments.map(\.text) == RollingFixtures.sentences.map { $0.0 })
        }
    }
}

private actor ReuseScheduler: InferenceScheduling {
    private(set) var asrCalls = 0
    private(set) var diarizations = 0

    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        asrCalls += 1
        return ASRResult(text: "Recovered.", words: [MeetingFixtures.word("Recovered.", 0, 0.4)], meanConfidence: 1)
    }

    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        diarizations += 1
        return DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)
    }

    func cancel(_ job: JobID) async {}
    func prewarm(_ kinds: Set<ModelKind>) async {}
    nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> { AsyncStream { $0.finish() } }
    func shutdown() async {}
}
