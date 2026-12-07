import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVMeetings

@Suite struct SegmentBuilderTests {
    let mic = CaptureSourceID.microphone

    @Test func choosesSpeakerByWordDurationWithoutSplittingSentences() {
        let source = CaptureSourceID.systemAudio
        let a = Attribution.speaker(SpeakerKey(source: source, slot: 0))
        let b = Attribution.speaker(SpeakerKey(source: source, slot: 1))
        let words = [
            MeetingFixtures.word("So", 0, 0.2), MeetingFixtures.word("we", 0.3, 0.5),
            MeetingFixtures.word("definitely", 0.6, 1.4),
            MeetingFixtures.word("agreed.", 1.4, 1.7),
            MeetingFixtures.word("Next", 1.7, 1.9), MeetingFixtures.word("item", 4, 4.3),
        ]
        let segments = SegmentBuilder.build(
            words: words, attributions: [a, a, b, .unknown(source), b, .unknown(source)], source: source
        )
        #expect(segments.map(\.text) == ["So we definitely agreed.", "Next", "item"])
        #expect(segments.map(\.id) == ["systemAudio-0", "systemAudio-1700", "systemAudio-4000"])
        #expect(segments.map(\.attribution) == [b, b, .unknown(source)])
    }

    @Test func splitsAtCaptureGap() {
        let words = [MeetingFixtures.word("before", 0.0, 0.5), MeetingFixtures.word("after", 1.0, 1.4)]
        let segments = SegmentBuilder.build(words: words, attributions: [], source: mic, gaps: [TimeRange(start: 0.6, end: 0.9)])
        #expect(segments.count == 2)
        #expect(segments.allSatisfy { $0.attribution == DiarizationAlignment.microphone })
    }

    @Test func dropsEmptyAndNonFiniteWordsAndDeduplicatesIDs() {
        let words = [
            MeetingFixtures.word("one.", 1.0, 1.0), MeetingFixtures.word("two", 1.0, 1.2),
            MeetingFixtures.word("  ", 2.0, 2.1), MeetingFixtures.word("bad", .nan, 3.0),
        ]
        let segments = SegmentBuilder.build(words: words, attributions: [], source: mic)
        #expect(segments.map(\.id) == ["microphone-1000", "microphone-1000~1"])
    }

    @Test func mergeOrdersByStartThenSource() {
        let sys = SegmentBuilder.build(words: [MeetingFixtures.word("hi", 1.0, 1.2)], attributions: [], source: .systemAudio)
        let micSegs = SegmentBuilder.build(words: [MeetingFixtures.word("hey", 1.0, 1.1), MeetingFixtures.word("later", 5, 5.2)], attributions: [], source: mic)
        #expect(SegmentBuilder.merge(sys + micSegs).map(\.id) == ["microphone-1000", "systemAudio-1000", "microphone-5000"])
    }
}

@Suite struct MeetingFinalizerTests {
    @Test func finalizesSingleTrackAndPublishes() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone])
        await store.seed(header: header, tracks: [.microphone: Signals.sine(frequency: 220, seconds: 5)])
        let scheduler = FakeScheduler(asrResult: ASRResult(text: "", words: MeetingFixtures.words, meanConfidence: 0.9))
        let finalizer = MeetingFinalizer(scheduler: scheduler, store: store, asrModel: MeetingFixtures.asrModel, diarizerModel: MeetingFixtures.diarizerModel, attribute: MeetingFixtures.splitAttributor)

        let transcript = try await finalizer.finalize(header.id)
        #expect(transcript.segments.map(\.text) == ["Hello there.", "How are you?"])
        #expect(transcript.segments.map(\.id) == ["microphone-0", "microphone-3000"])
        #expect(transcript.segments.allSatisfy { $0.attribution == DiarizationAlignment.microphone })
        #expect(transcript.diarizerModel == nil)
        #expect(await store.publishCount == 1)
        #expect(await store.derived[header.id] == transcript)
    }

    @Test func mergesTracksAndReportsSaturation() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        let samples = Signals.sine(frequency: 220, seconds: 5)
        await store.seed(header: header, tracks: [.microphone: samples, .systemAudio: samples])
        let scheduler = FakeScheduler(
            asrResult: ASRResult(text: "", words: MeetingFixtures.words, meanConfidence: 0.9),
            diarizationResult: DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 4, saturated: true)
        )
        let finalizer = MeetingFinalizer(scheduler: scheduler, store: store, attribute: MeetingFixtures.splitAttributor, echoSuppression: .disabled)
        let transcript = try await finalizer.finalize(header.id)
        #expect(transcript.segments.map(\.id) == ["microphone-0", "systemAudio-0", "microphone-3000", "systemAudio-3000"])
        #expect(transcript.saturatedSources == [.systemAudio])
    }

    @Test func diarizerMissingFallsBackToUnattributedTranscript() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        let samples = Signals.sine(frequency: 220, seconds: 2)
        await store.seed(header: header, tracks: [.microphone: samples, .systemAudio: samples])
        let scheduler = MissingDiarizerScheduler()
        let finalizer = MeetingFinalizer(
            scheduler: scheduler, store: store, asrModel: MeetingFixtures.asrModel,
            diarizerModel: MeetingFixtures.diarizerModel, attribute: MeetingFixtures.splitAttributor,
            echoSuppression: .disabled
        )

        let transcript = try await finalizer.finalize(header.id)
        // ASR still ran for every track and the transcript was published.
        #expect(await scheduler.transcribeCalls == 2)
        #expect(await store.publishCount == 1)
        #expect(await store.derived[header.id] == transcript)
        #expect(transcript.segments.map(\.text) == ["hello", "hello"])
        #expect(Set(transcript.segments.map(\.attribution)) == [DiarizationAlignment.microphone, .unknown(.systemAudio)])
        // Never claim a diarizer that did not run; no speaker slots, so no saturation.
        #expect(transcript.diarizerModel == nil)
        #expect(transcript.asrModel == MeetingFixtures.asrModel)
        #expect(transcript.saturatedSources.isEmpty)
        // Known missing after the first track: not retried for the second.
        #expect(await scheduler.diarizeCalls == 1)
        #expect(await store.tracks[header.id]?[.microphone]?.count == samples.count)
    }

    @Test(arguments: [
        ModelError.loadFailed(component: "sortformer-v2", reason: "engine load error"),
        ModelError.hashMismatch(component: "sortformer-v2", path: "SortformerNvidiaHigh_v2.mlmodelc/weights/weight.bin"),
        ModelError.sizeMismatch(component: "sortformer-v2", path: "SortformerNvidiaHigh_v2.mlmodelc/weights/weight.bin", expected: 10, actual: 3),
        ModelError.unexpectedFile(component: "sortformer-v2", path: "SortformerNvidiaHigh_v2.mlmodelc/extra.bin"),
        ModelError.notProvisioned(component: "sortformer-v2"),
    ])
    func corruptOrUnloadableDiarizerFallsBackToUnattributedTranscript(failure: ModelError) async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.systemAudio])
        await store.seed(header: header, tracks: [.systemAudio: Signals.sine(frequency: 220, seconds: 2)])
        let scheduler = MissingDiarizerScheduler(diarizerError: failure)
        let finalizer = MeetingFinalizer(
            scheduler: scheduler, store: store, asrModel: MeetingFixtures.asrModel,
            diarizerModel: MeetingFixtures.diarizerModel, attribute: MeetingFixtures.splitAttributor
        )

        let transcript = try await finalizer.finalize(header.id)
        #expect(await scheduler.transcribeCalls == 1)
        #expect(await store.publishCount == 1)
        #expect(transcript.segments.map(\.text) == ["hello"])
        #expect(transcript.segments.map(\.attribution) == [.unknown(.systemAudio)])
        #expect(transcript.diarizerModel == nil)
    }

    @Test func nonModelDiarizerFailuresStillFailTheRun() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.systemAudio])
        await store.seed(header: header, tracks: [.systemAudio: Signals.sine(frequency: 220, seconds: 2)])
        let scheduler = MissingDiarizerScheduler(diarizerError: CancellationError())
        let finalizer = MeetingFinalizer(scheduler: scheduler, store: store, attribute: MeetingFixtures.splitAttributor)

        await #expect(throws: CancellationError.self) {
            try await finalizer.finalize(header.id)
        }
        #expect(await store.publishCount == 0)
        #expect(await scheduler.transcribeCalls == 0) // fails fast, before any ASR
    }

    @Test func transcriptionFailureIdentifiesTheStageWithoutPublishingOrExposingDetails() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone])
        let samples = Signals.sine(frequency: 220, seconds: 2)
        await store.seed(header: header, tracks: [.microphone: samples])
        let scheduler = FakeScheduler()
        await scheduler.setFailure(InferenceError.invalidModelOutput("private diagnostic"))
        let finalizer = MeetingFinalizer(scheduler: scheduler, store: store)

        await #expect(throws: MeetingFinalizeError.stageFailed(
            .transcribe(.microphone, startSeconds: 0), reason: "the model could not produce a valid result"
        )) {
            try await finalizer.finalize(header.id)
        }
        #expect(await store.publishCount == 0)
        #expect(await store.tracks[header.id]?[.microphone]?.count == samples.count)
    }

    @Test func asrReadsBoundedWindowsInsteadOfHoldingTheTrack() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone])
        let samples = Signals.sine(frequency: 220, seconds: 70) // > 2 ASR units
        await store.seed(header: header, tracks: [.microphone: samples])
        let scheduler = FakeScheduler(asrResult: ASRResult(text: "", words: [MeetingFixtures.word("hi", 0, 0.2)], meanConfidence: 0.9))
        let finalizer = MeetingFinalizer(scheduler: scheduler, store: store, attribute: MeetingFixtures.splitAttributor)

        try await finalizer.finalize(header.id)
        let ranges = await store.rangedReads
        #expect(await store.fullReads == 0)
        #expect(ranges.first?.lowerBound == 0 && ranges.last?.upperBound == samples.count)
        #expect(ranges.allSatisfy { $0.count <= CanonicalAudio.sampleRateInt })
        for (left, right) in zip(ranges, ranges.dropFirst()) {
            #expect(left.upperBound == right.lowerBound)
        }
        let transcribed = await scheduler.transcribed.map(\.1)
        #expect(transcribed.count > 2)
        #expect(transcribed.allSatisfy { $0.duration <= 16 })
        #expect(transcribed.last.map { $0.start.seconds(since: header.origin) + $0.duration } == 70)

    }

    @Test func cancellationKeepsPreviousDerived() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone])
        let previous = DerivedTranscript(asrModel: MeetingFixtures.asrModel, diarizerModel: MeetingFixtures.diarizerModel, segments: [], saturatedSources: [])
        await store.seed(header: header, tracks: [.microphone: Signals.sine(frequency: 220, seconds: 2)], derived: previous)
        let scheduler = FakeScheduler(delayNanoseconds: 2_000_000_000)
        let finalizer = MeetingFinalizer(scheduler: scheduler, store: store, attribute: MeetingFixtures.splitAttributor)
        let id = header.id
        let job = JobID()

        let task = Task { try await finalizer.finalize(id, job: job) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await finalizer.cancel(job)
        let result = await task.result
        #expect(throws: (any Error).self) { try result.get() }
        #expect(await store.publishCount == 0)
        #expect(await store.derived[id] == previous)
    }

    @Test func missingAudioDoesNotReplaceThePreviousRun() async {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone])
        let previous = DerivedTranscript(asrModel: MeetingFixtures.asrModel, diarizerModel: nil, segments: [], saturatedSources: [])
        await store.seed(header: header, tracks: [:], derived: previous)
        await #expect(throws: MeetingFinalizeError.noTracks) {
            try await MeetingFinalizer(scheduler: FakeScheduler(), store: store).finalize(header.id)
        }
        #expect(await store.derived[header.id] == previous)
    }

    @Test func noTracksIsAnError() async {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [])
        await store.seed(header: header, tracks: [:])
        let finalizer = MeetingFinalizer(scheduler: FakeScheduler(), store: store, attribute: MeetingFixtures.splitAttributor)
        await #expect(throws: MeetingFinalizeError.noTracks) { try await finalizer.finalize(header.id) }
    }
}

@Suite struct MeetingSessionTests {
    @Test func recordsTracksGapsAndFallsBackToMicOnly() async throws {
        let origin = MeetingFixtures.origin
        let gap = TimelineGap(start: origin.adding(seconds: 1), end: origin.adding(seconds: 2), reason: .deviceChanged)
        let events = [
            SourcedCaptureEvent(source: .microphone, event: .audio(PCMChunk(samples: Signals.sine(frequency: 220, seconds: 0.5), start: origin))),
            SourcedCaptureEvent(source: .systemAudio, event: .failed(.systemAudioPermissionDenied)),
            SourcedCaptureEvent(source: .microphone, event: .gap(gap)),
            SourcedCaptureEvent(source: .systemAudio, event: .audio(PCMChunk(samples: [0.1], start: origin))),
            SourcedCaptureEvent(source: .microphone, event: .audio(PCMChunk(samples: Signals.sine(frequency: 220, seconds: 0.5), start: origin.adding(seconds: 2)))),
        ]
        let store = MemoryMeetingStore()
        let capture = ScriptedMeetingCapture(events: events)
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: origin))

        let id = try await session.start(title: "Standup")
        #expect(await capture.requested == [.microphone, .systemAudio])
        let summary = try await session.stop()

        #expect(summary.header.id == id)
        #expect(summary.header.sources == [.microphone])
        #expect(summary.header.gaps[.microphone] == [gap])
        #expect(summary.header.endedAt != nil)
        #expect(summary.issues == [.captureFailed(.systemAudio, .systemAudioPermissionDenied)])
        #expect(summary.systemAudioUnavailable)
        #expect(await store.headers[id]?.sources == [.microphone])

        let mic = try #require(await store.writers[.microphone])
        #expect(await mic.chunks.count == 2)
        #expect(await mic.gaps == [gap])
        #expect(await mic.closed)
        let system = try #require(await store.writers[.systemAudio])
        #expect(await system.chunks.isEmpty)
        #expect(await system.closed)
        #expect(await session.state == .idle)
    }

    @Test func overflowGapsPersistTheHeaderAtMostOncePerInterval() async throws {
        let origin = MeetingFixtures.origin
        func overflow(_ i: Int) -> SourcedCaptureEvent {
            SourcedCaptureEvent(source: .microphone, event: .gap(TimelineGap(
                start: origin.adding(seconds: Double(i)), end: origin.adding(seconds: Double(i) + 0.5), reason: .overflow)))
        }
        let deviceGap = TimelineGap(start: origin.adding(seconds: 20), end: origin.adding(seconds: 21), reason: .deviceChanged)
        let store = MemoryMeetingStore()
        let capture = ScriptedMeetingCapture(events: (0..<10).map(overflow))
        let clock = ManualClock(start: origin)
        let session = MeetingSession(store: store, capture: capture, clock: clock)
        let id = try await session.start(title: "Slow disk", sources: [.microphone])

        // Wait for the burst: ten overflow gaps at one instant -> a single header write.
        let writer = try #require(await store.writers[.microphone])
        try await Self.waitUntil { await writer.gaps.count == 10 }
        #expect(await store.headerUpdates == 1)

        // Within the interval: still throttled. A non-overflow gap always persists.
        clock.advance(seconds: 2)
        await capture.send([overflow(10), SourcedCaptureEvent(source: .microphone, event: .gap(deviceGap))])
        try await Self.waitUntil { await writer.gaps.count == 12 }
        #expect(await store.headerUpdates == 2)
        #expect(await store.headers[id]?.gaps[.microphone]?.count == 12)

        // The interval restarts at the last write; after it, the next overflow persists again.
        clock.advance(seconds: 4)
        await capture.send([overflow(11)])
        try await Self.waitUntil { await writer.gaps.count == 13 }
        #expect(await store.headerUpdates == 2)
        clock.advance(seconds: 1.5)
        await capture.send([overflow(12)])
        try await Self.waitUntil { await writer.gaps.count == 14 }
        #expect(await store.headerUpdates == 3)

        // Stop always writes the final header with every gap.
        let summary = try await session.stop()
        #expect(await store.headerUpdates == 4)
        #expect(summary.header.gaps[.microphone]?.count == 14)
        #expect(await store.headers[id]?.gaps[.microphone]?.count == 14)
    }

    static func waitUntil(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("condition not met before timeout")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func systemHandoffsAreStoredAsMeetingSampleOffsets() async throws {
        let origin = MeetingFixtures.origin
        let handoff = origin.adding(seconds: 3.95)
        let events = [
            SourcedCaptureEvent(source: .systemAudio, event: .audio(PCMChunk(samples: [0.1], start: origin))),
            SourcedCaptureEvent(source: .systemAudio, event: .remoteFloorHandoff(handoff)),
            SourcedCaptureEvent(source: .systemAudio, event: .remoteFloorHandoff(handoff)),
            SourcedCaptureEvent(source: .microphone, event: .remoteFloorHandoff(origin.adding(seconds: 5))),
        ]
        let store = MemoryMeetingStore()
        let session = MeetingSession(store: store, capture: ScriptedMeetingCapture(events: events), clock: ManualClock(start: origin))
        let id = try await session.start(title: "Floor test")
        let stopped = try await session.stop()
        #expect(stopped.header.systemFloorHandoffs == [63_200])
        #expect(await store.headers[id]?.systemFloorHandoffs == [63_200])
    }

    @Test func doubleStartIsRejected() async throws {
        let session = MeetingSession(store: MemoryMeetingStore(), capture: ScriptedMeetingCapture(events: []))
        try await session.start(title: "A", sources: [.microphone])
        await #expect(throws: MeetingSessionError.alreadyRecording) { try await session.start(title: "B") }
        try await session.stop()
        await #expect(throws: MeetingSessionError.notRecording) { try await session.stop() }
    }

    @Test func captureStartFailureClosesWriters() async {
        let store = MemoryMeetingStore()
        let session = MeetingSession(store: store, capture: ScriptedMeetingCapture(events: [], startError: .noInputDevice))
        await #expect(throws: CaptureError.noInputDevice) { try await session.start(title: "A", sources: [.microphone]) }
        #expect(await store.writers[.microphone]?.closed == true)
        #expect(await session.state == .idle)
    }
}
