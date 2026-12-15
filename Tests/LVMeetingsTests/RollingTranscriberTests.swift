import Foundation
import LVCore
import LVDSP
import LVTestSupport
import Synchronization
import Testing
@testable import LVMeetings

/// "Perfect" streaming ASR double: returns the scripted words (absolute meeting seconds) that lie
/// inside each window, relative to the window. A word cut by the window's right edge comes back
/// truncated (half its letters, ending at the edge), like a real decoder seeing half a word.
actor ScriptedRollingScheduler: InferenceScheduling {
    struct Call: Sendable {
        let job: JobID
        let offset: Double
        let duration: Double
        let priority: InferencePriority
        let options: ASROptions
    }

    let origin: HostTime
    private var script: [TimedWord]
    private var failures: [any Error] = []
    private var persistentFailure: (any Error)?
    private var blockCalls = false
    private(set) var calls: [Call] = []
    private(set) var cancelled: [JobID] = []
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0
    private var blocked: [JobID: CheckedContinuation<Void, any Error>] = [:]

    init(origin: HostTime = MeetingFixtures.origin, script: [TimedWord] = []) {
        self.origin = origin
        self.script = script
    }

    func setPersistentFailure(_ error: (any Error)?) { persistentFailure = error }
    func setScript(_ words: [TimedWord]) { script = words }
    func enqueueFailure(_ error: any Error) { failures.append(error) }
    func setBlocking(_ block: Bool) { blockCalls = block }
    func releaseBlocked() {
        let waiting = blocked
        blocked = [:]
        for continuation in waiting.values { continuation.resume() }
    }

    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        let offset = audio.start.seconds(since: origin)
        calls.append(Call(job: job, offset: offset, duration: audio.duration, priority: priority, options: options))
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1 }
        if blockCalls {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                blocked[job] = continuation
            }
        }
        if cancelled.contains(job) { throw CancellationError() }
        if !failures.isEmpty { throw failures.removeFirst() }
        if let persistentFailure { throw persistentFailure }
        let words = Self.words(script, from: offset, to: offset + audio.duration)
        return ASRResult(text: words.map(\.text).joined(separator: " "), words: words, meanConfidence: 0.9)
    }

    static func words(_ script: [TimedWord], from start: Double, to end: Double) -> [TimedWord] {
        script.compactMap { word in
            guard word.start >= start - 1e-9, word.start < end else { return nil }
            if word.end <= end + 1e-9 {
                return TimedWord(text: word.text, start: word.start - start, end: word.end - start, confidence: word.confidence)
            }
            let partial = String(word.text.prefix(max(1, word.text.count / 2)))
            return TimedWord(text: partial, start: word.start - start, end: end - start, confidence: 0.4)
        }
    }

    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)
    }
    func cancel(_ job: JobID) async {
        cancelled.append(job)
        blocked.removeValue(forKey: job)?.resume(throwing: CancellationError())
    }
    func prewarm(_ kinds: Set<ModelKind>) async {}
    nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> { AsyncStream { $0.finish() } }
    func shutdown() async {}
}

final class UpdateLog: Sendable {
    private let updates = Mutex<[RollingTranscriber.Update]>([])
    func append(_ update: RollingTranscriber.Update) { updates.withLock { $0.append(update) } }
    var all: [RollingTranscriber.Update] { updates.withLock { $0 } }
}

enum RollingFixtures {
    static let sampleRate = 16_000.0

    static func sentence(_ text: String, _ from: Double, _ to: Double) -> [TimedWord] {
        let tokens = text.split(separator: " ").map(String.init)
        let step = (to - from) / Double(tokens.count)
        return tokens.enumerated().map { index, token in
            let start = from + Double(index) * step
            return TimedWord(text: token, start: start, end: start + step - 0.08, confidence: 0.9)
        }
    }

    static let sentences: [(String, Double, Double)] = [
        ("Good morning everyone.", 0.5, 2.0),
        ("Let's review the roadmap today.", 3.0, 5.2),
        ("First item is the release.", 6.0, 8.0),
        ("Second item is hiring.", 9.5, 11.0),
        ("Any questions?", 12.5, 13.4),
        ("Thanks all.", 15.0, 15.8),
    ]

    static let script: [TimedWord] = sentences.flatMap { sentence($0.0, $0.1, $0.2) }

    /// Noise where words are spoken, digital silence elsewhere.
    static func track(seconds: Double, words: [TimedWord] = script, seed: UInt64 = 7) -> [Float] {
        let count = Int(seconds * sampleRate)
        var samples = [Float](repeating: 0, count: count)
        var s = seed
        for word in words {
            let lower = max(0, Int(word.start * sampleRate))
            let upper = min(count, Int(word.end * sampleRate))
            guard upper > lower else { continue }
            for i in lower..<upper {
                s = s &* 6364136223846793005 &+ 1442695040888963407
                samples[i] = 0.1 * (Float(Int64(bitPattern: s >> 11) % 2_000_001) / 1_000_000 - 1)
            }
        }
        return samples
    }

    static func noise(seconds: Double) -> [Float] { Signals.noise(seconds: seconds, amplitude: 0.1) }

    static let fast = RollingTranscriber.Configuration(publishThrottleSeconds: 0)
}

@Suite struct RollingTranscriberTests {
    private func setUp(
        sources: [CaptureSourceID] = [.microphone],
        script: [TimedWord] = RollingFixtures.script,
        configuration: RollingTranscriber.Configuration = RollingFixtures.fast,
        notes: (@Sendable ([MeetingTranscriptLine]) async -> MeetingNotes?)? = nil,
        judge: (any MeetingTopicJudging)? = nil,
        log: UpdateLog? = nil
    ) async -> (MemoryMeetingStore, ScriptedRollingScheduler, RollingTranscriber, MeetingHeader) {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: sources)
        await store.seed(header: header, tracks: Dictionary(uniqueKeysWithValues: sources.map { ($0, [Float]()) }))
        let scheduler = ScriptedRollingScheduler(script: script)
        var onUpdate: (@Sendable (RollingTranscriber.Update) -> Void)?
        if let log { onUpdate = { log.append($0) } }
        let rolling = RollingTranscriber(
            store: store, scheduler: scheduler, asrModel: MeetingFixtures.asrModel,
            notesGenerator: notes, chapterJudge: judge, configuration: configuration,
            onUpdate: onUpdate
        )
        await rolling.prepare(meetingID: header.id, origin: header.origin, sources: sources)
        return (store, scheduler, rolling, header)
    }

    private static var expectedTexts: [String] { RollingFixtures.sentences.map(\.0) }

    @Test(arguments: [2.0, 24.0])
    func progressiveTailingPublishesEachClosedSentenceExactlyOnce(appendSeconds: Double) async throws {
        let (store, scheduler, rolling, header) = await setUp()
        let audio = RollingFixtures.track(seconds: 20) + Signals.silence(seconds: 4)
        var offset = 0
        let step = Int(appendSeconds * RollingFixtures.sampleRate)
        while offset < audio.count {
            let end = min(audio.count, offset + step)
            await store.append(Array(audio[offset..<end]), to: header.id, source: .microphone)
            offset = end
            await rolling.processOnce()
        }
        for _ in 0..<8 { await rolling.processOnce() }

        let final = try #require(await store.rolling[header.id])
        #expect(final.segments.map(\.text) == Self.expectedTexts)
        #expect(Set(final.segments.map(\.id)).count == final.segments.count)
        #expect(final.segments.allSatisfy { $0.attribution == DiarizationAlignment.microphone && $0.source == .microphone })
        #expect(final.coveredSeconds >= 15.8)
        #expect(final.asrModel == MeetingFixtures.asrModel)
        #expect(!final.isIncomplete)
        #expect(final.errorMessage == nil)
        for segment in final.segments {
            for (a, b) in zip(segment.words, segment.words.dropFirst()) {
                #expect(a.start <= b.start && a.end <= b.start)
            }
        }

        // No flicker: every published revision only appends whole sentences.
        let saves = await store.rollingSaves
        for (earlier, later) in zip(saves, saves.dropFirst()) {
            #expect(later.revision > earlier.revision)
            #expect(Array(later.segments.prefix(earlier.segments.count)) == earlier.segments)
        }
        for save in saves {
            #expect(save.segments.allSatisfy { Self.expectedTexts.contains($0.text) })
        }

        // Samples reach the chunker exactly once in bounded 20 ms-aligned reads.
        #expect(await store.fullReads == 0)
        for range in await store.rangedReads {
            #expect(range.count <= MeetingChunker.readBlock)
            #expect(range.lowerBound % MeetingChunker.frame == 0)
        }
        let calls = await scheduler.calls
        #expect(calls.allSatisfy { $0.priority == .meeting && $0.options.allowLongForm })
        #expect(calls.allSatisfy { $0.duration <= 16 + 1e-6 })
        #expect(await scheduler.maxInFlight == 1)
    }

    @Test func silentChunksSkipASRButAdvanceCoverage() async throws {
        let (store, scheduler, rolling, header) = await setUp()
        await store.append(Signals.silence(seconds: 14), to: header.id, source: .microphone)
        await rolling.processOnce()
        #expect(await scheduler.calls.isEmpty)
        let snapshot = try #require(await store.rolling[header.id])
        #expect(snapshot.segments.isEmpty)
        #expect(snapshot.coveredSeconds == 14)
        #expect(snapshot.coveredSecondsBySource[.microphone] == 14)
    }

    @Test func backlogBeyondLimitIsShedAndMarkedIncomplete() async throws {
        let (store, scheduler, rolling, header) = await setUp(script: [])
        await store.append(RollingFixtures.noise(seconds: 130), to: header.id, source: .microphone)
        await rolling.processOnce()
        let first = try #require(await scheduler.calls.first)
        // A fresh chunker starts at the catch-up point, with no overlap over the dropped audio.
        #expect(abs(first.offset - 115.6) < 0.01)
        let reads = await store.rangedReads
        #expect(reads.allSatisfy { $0.lowerBound >= Int(115.6 * RollingFixtures.sampleRate) })
        let snapshot = try #require(await store.rolling[header.id])
        #expect(snapshot.isIncomplete)
        #expect(snapshot.coveredSeconds >= 115.6)
    }

    @Test func atMostOneASRUnitInFlightAtMeetingPriority() async throws {
        let (store, scheduler, rolling, header) = await setUp(sources: [.microphone, .systemAudio], configuration: RollingTranscriber.Configuration(publishThrottleSeconds: 0, echoSuppression: .disabled))
        await store.append(RollingFixtures.track(seconds: 9), to: header.id, source: .microphone)
        await store.append(RollingFixtures.track(seconds: 9), to: header.id, source: .systemAudio)
        await scheduler.setBlocking(true)
        let pass = Task { await rolling.processOnce() }
        try await waitUntil { await scheduler.inFlight == 1 }
        // Overlapping passes never submit a second unit while one is in flight, so a dictation
        // job queued on the scheduler waits at most one bounded meeting unit.
        await rolling.processOnce()
        await rolling.processOnce()
        #expect(await scheduler.calls.count == 1)
        await scheduler.setBlocking(false)
        await scheduler.releaseBlocked()
        await pass.value
        let calls = await scheduler.calls
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.priority == .meeting && $0.options.allowLongForm })
        #expect(await scheduler.maxInFlight == 1)
    }

    @Test func stopWaitsForInFlightUnitAndDrainsAnUnclosedTail() async throws {
        let words = [MeetingFixtures.word("opening.", 5, 6.2), MeetingFixtures.word("last", 6.9, 7.1),
                     MeetingFixtures.word("word", 7.327, 7.345)]
        let (store, scheduler, rolling, header) = await setUp(script: words)
        await store.append(RollingFixtures.track(seconds: 7.35, words: words), to: header.id, source: .microphone)
        await scheduler.setBlocking(true)
        let pass = Task { await rolling.processOnce() }
        try await waitUntil { await scheduler.inFlight == 1 }
        async let finished = rolling.stop()
        await scheduler.setBlocking(false)
        await scheduler.releaseBlocked()
        await pass.value
        let snapshot = try #require(await finished)
        #expect(await scheduler.cancelled.isEmpty)
        #expect(snapshot.segments.map(\.text) == ["opening.", "last word"])
        #expect(snapshot.coveredSeconds == 7.35)
        #expect(snapshot.completeBySource == [.microphone: true])
        #expect(snapshot == (await store.rolling[header.id]))
    }

    @Test func pollingLoopPublishesAndStopsCleanly() async throws {
        let configuration = RollingTranscriber.Configuration(pollInterval: .milliseconds(10), publishThrottleSeconds: 0)
        let (store, _, rolling, header) = await setUp(configuration: configuration)
        await store.append(RollingFixtures.track(seconds: 20) + Signals.silence(seconds: 4), to: header.id, source: .microphone)
        await rolling.start(meetingID: header.id, origin: header.origin, sources: [.microphone])
        try await waitUntil { await store.rolling[header.id]?.segments.count == 6 }
        let snapshot = try #require(await rolling.stop())
        #expect(snapshot.segments.map(\.text) == Self.expectedTexts)
        let calls = await store.frameCountCalls
        try await Task.sleep(for: .milliseconds(60))
        #expect(await store.frameCountCalls == calls)
    }

    // MARK: Echo

    @Test func micBleedIsSuppressedAndLocalSpeechKept() async throws {
        let (store, _, rolling, header) = await setUp(sources: [.microphone, .systemAudio], script: MeetingFixtures.words)
        await store.append((BleedMeeting.microphone + Signals.silence(seconds: 8)), to: header.id, source: .microphone)
        await store.append((BleedMeeting.system + Signals.silence(seconds: 8)), to: header.id, source: .systemAudio)
        await rolling.processOnce()
        let snapshot = try #require(await store.rolling[header.id])
        // Same decision as the finalizer: the mic copy of "Hello there." is speaker bleed.
        #expect(snapshot.segments.map(\.id) == ["systemAudio-0", "microphone-3000", "systemAudio-3000"])
        #expect(snapshot.lastRewriteRevision == 0)
    }

    @Test func stalledSystemCaptureReleasesMicWithoutRetractingWhenItResumes() async throws {
        let (store, _, rolling, header) = await setUp(sources: [.microphone, .systemAudio], script: MeetingFixtures.words)
        await store.append((BleedMeeting.microphone + Signals.silence(seconds: 8)), to: header.id, source: .microphone)
        await rolling.processOnce()
        let first = try #require(await store.rolling[header.id])
        #expect(first.segments.map(\.id) == ["microphone-0", "microphone-3000"])
        #expect(first.rewriteHistory == [])

        await store.append((BleedMeeting.system + Signals.silence(seconds: 8)), to: header.id, source: .systemAudio)
        await rolling.processOnce()
        let second = try #require(await store.rolling[header.id])
        #expect(second.segments.map(\.id) == ["microphone-0", "systemAudio-0", "microphone-3000", "systemAudio-3000"])
        #expect(second.segments.filter { $0.source == .microphone } == first.segments)
        #expect(second.rewriteHistory == [RollingRewrite(revision: second.revision, fromSeconds: 0)])
    }

    @Test(arguments: [true, false])
    func experimentalLateReferenceReplacesPublishedCopyAndRecordsRewrite(systemTranscribed: Bool) async throws {
        var suppression = EchoSuppression()
        suppression.parameters.reconcileTranscriptEcho = true
        let config = RollingTranscriber.Configuration(publishThrottleSeconds: 0, echoSuppression: suppression)
        let script = RollingFixtures.sentence("Please open the window.", 0, 1.2)
            + RollingFixtures.sentence("How are you?", 3, 4)
        let (store, scheduler, rolling, header) = await setUp(sources: [.microphone, .systemAudio], script: script, configuration: config)
        let local = BleedMeeting.speech(3...4, amplitude: 0.3, syllableHz: 5, seed: 12)
        let microphone = zip(BleedMeeting.system, local).map { $0 * 0.1 + $1 }
        await store.append(microphone + Signals.silence(seconds: 8), to: header.id, source: .microphone)
        await rolling.processOnce()
        let first = try #require(await store.rolling[header.id])
        #expect(first.segments.map(\.id) == ["microphone-0", "microphone-3000"])

        if !systemTranscribed { await scheduler.setScript([]) }
        await store.append(BleedMeeting.system + Signals.silence(seconds: 8), to: header.id, source: .systemAudio)
        await rolling.processOnce()
        let second = try #require(await store.rolling[header.id])
        let expected = systemTranscribed ? ["systemAudio-0", "microphone-3000", "systemAudio-3000"] : ["microphone-3000"]
        #expect(second.segments.map(\.id) == expected)
        #expect(second.coveredSeconds >= first.coveredSeconds)
        #expect(second.rewriteHistory == [RollingRewrite(revision: second.revision, fromSeconds: 0)])
        await rolling.processOnce()
        #expect(await store.rolling[header.id] == second)
    }

    @Test func microphoneWaitsForAnAdvancingSystemTrack() async throws {
        let (store, _, rolling, header) = await setUp(sources: [.microphone, .systemAudio], script: MeetingFixtures.words)
        await store.append(BleedMeeting.system + Signals.silence(seconds: 4), to: header.id, source: .systemAudio)
        await store.append(BleedMeeting.microphone + Signals.silence(seconds: 8), to: header.id, source: .microphone)
        await rolling.processOnce()
        #expect(await store.rolling[header.id]?.segments.isEmpty == true)
        await store.append(Signals.silence(seconds: 4), to: header.id, source: .systemAudio)
        await rolling.processOnce()
        #expect(await store.rolling[header.id]?.segments.contains { $0.id == "microphone-0" } == false)
    }

    @Test func disabledEchoSuppressionPublishesMicImmediately() async throws {
        let configuration = RollingTranscriber.Configuration(publishThrottleSeconds: 0, echoSuppression: .disabled)
        let (store, _, rolling, header) = await setUp(sources: [.microphone, .systemAudio], script: MeetingFixtures.words, configuration: configuration)
        await store.append((BleedMeeting.microphone + Signals.silence(seconds: 8)), to: header.id, source: .microphone)
        await rolling.processOnce()
        let snapshot = try #require(await store.rolling[header.id])
        #expect(snapshot.segments.map(\.id) == ["microphone-0", "microphone-3000"])
    }

    // MARK: Failure isolation

    @Test func modelUnavailableSetsContentFreeErrorBacksOffAndRecovers() async throws {
        let (store, scheduler, rolling, header) = await setUp()
        await store.append(RollingFixtures.track(seconds: 9), to: header.id, source: .microphone)
        await scheduler.setPersistentFailure(ModelError.notProvisioned(component: "parakeet"))
        await rolling.processOnce()
        let paused = try #require(await store.rolling[header.id])
        #expect(paused.errorMessage == RollingTranscriber.Message.modelUnavailable)
        #expect(paused.segments.isEmpty)
        #expect(await scheduler.calls.count == 1)

        await scheduler.setPersistentFailure(nil)
        await rolling.processOnce() // back-off pass: no ASR
        #expect(await scheduler.calls.count == 1)
        await rolling.processOnce()
        let recovered = try #require(await store.rolling[header.id])
        #expect(recovered.errorMessage == nil)
        #expect(recovered.segments.map(\.text).first == "Good morning everyone.")
    }

    @Test func queueFullReportsCatchingUp() async throws {
        let (store, scheduler, rolling, header) = await setUp()
        await store.append(RollingFixtures.track(seconds: 9), to: header.id, source: .microphone)
        await scheduler.enqueueFailure(InferenceError.queueFull)
        await rolling.processOnce()
        #expect(await store.rolling[header.id]?.errorMessage == RollingTranscriber.Message.catchingUp)
    }

    @Test func undecodableWindowIsSkippedAndMarkedIncomplete() async throws {
        let (store, scheduler, rolling, header) = await setUp()
        await store.append(RollingFixtures.track(seconds: 9), to: header.id, source: .microphone)
        await scheduler.enqueueFailure(InferenceError.invalidModelOutput("shape"))
        await rolling.processOnce()
        let snapshot = try #require(await store.rolling[header.id])
        #expect(snapshot.isIncomplete)
        #expect(snapshot.errorMessage == nil)
        #expect(snapshot.coveredSeconds >= 6)
        let drained = await rolling.stop()
        #expect(drained?.completeBySource == [.microphone: false])
    }

    @Test func storeFailuresNeverThrowAndRetryLater() async throws {
        let (store, scheduler, rolling, header) = await setUp()
        await store.append(RollingFixtures.track(seconds: 9), to: header.id, source: .microphone)
        await store.setFrameCountError(StorageError.ioFailure("disk"))
        await rolling.processOnce()
        #expect(await scheduler.calls.isEmpty)
        #expect(await store.rolling[header.id]?.errorMessage == RollingTranscriber.Message.audioUnavailable)

        await store.setFrameCountError(nil)
        await store.setSaveRollingError(StorageError.ioFailure("disk full"))
        await rolling.processOnce()
        #expect(await store.rolling[header.id]?.segments.isEmpty == true)
        #expect(await rolling.latestTranscript?.errorMessage == RollingTranscriber.Message.audioUnavailable)

        await store.setSaveRollingError(nil)
        await rolling.processOnce()
        let snapshot = try #require(await store.rolling[header.id])
        #expect(snapshot.errorMessage == nil)
        #expect(snapshot.segments.first?.text == "Good morning everyone.")
    }

    @Test func rollingFailuresNeverAffectCapture() async throws {
        let store = MemoryMeetingStore()
        let chunk = PCMChunk(samples: [Float](repeating: 0.2, count: 1_600), start: MeetingFixtures.origin)
        let capture = ScriptedMeetingCapture(events: [
            SourcedCaptureEvent(source: .microphone, event: .audio(chunk)),
            SourcedCaptureEvent(source: .systemAudio, event: .audio(chunk)),
        ])
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: MeetingFixtures.origin))
        let id = try await session.start(title: "Live", sources: [.microphone, .systemAudio])

        await store.setFrameCountError(StorageError.ioFailure("disk"))
        let scheduler = ScriptedRollingScheduler()
        await scheduler.setPersistentFailure(ModelError.notProvisioned(component: "parakeet"))
        let rolling = RollingTranscriber(store: store, scheduler: scheduler, configuration: RollingFixtures.fast)
        await rolling.start(meetingID: id, origin: MeetingFixtures.origin, sources: [.microphone, .systemAudio])
        await rolling.processOnce()

        let summary = try await session.stop()
        _ = await rolling.stop()
        #expect(summary.issues.isEmpty)
        #expect(summary.tracks.count == 2)
        #expect(summary.header.sources == [.microphone, .systemAudio])
    }

    // MARK: Live intelligence

    struct TitleJudge: MeetingTopicJudging {
        func judge(_ window: MeetingTopicWindow) async -> MeetingTopicJudgement? {
            .newChapter(title: window.windowStart == 0 ? "Kickoff" : "Roadmap")
        }
    }

    actor NotesCounter {
        private(set) var calls = 0
        private(set) var lastLines: [MeetingTranscriptLine] = []
        func record(_ lines: [MeetingTranscriptLine]) {
            calls += 1
            lastLines = lines
        }
    }

    @Test func liveChaptersAndProvisionalTitleAreReportedOnce() async throws {
        let counter = NotesCounter()
        let log = UpdateLog()
        let configuration = RollingTranscriber.Configuration(publishThrottleSeconds: 0, provisionalTitleMinChars: 40, provisionalTitleMinSeconds: 8, chapterWindowSeconds: 6)
        let (store, _, rolling, header) = await setUp(
            configuration: configuration,
            notes: { lines in
                await counter.record(lines)
                return MeetingNotes(title: "Roadmap review", summary: "", isProvisional: true)
            },
            judge: TitleJudge(),
            log: log
        )
        let audio = RollingFixtures.track(seconds: 20) + Signals.silence(seconds: 4)
        var offset = 0
        while offset < audio.count {
            let end = min(audio.count, offset + 32_000)
            await store.append(Array(audio[offset..<end]), to: header.id, source: .microphone)
            offset = end
            await rolling.processOnce()
        }
        for _ in 0..<4 { await rolling.processOnce() }

        #expect(await counter.calls == 1)
        let lines = await counter.lastLines
        #expect(lines.first?.text.hasPrefix("Good morning everyone.") == true)
        #expect(lines.first?.speakerLabel == "You")
        #expect(lines.map(\.text).joined().count >= 40)
        let updates = log.all
        #expect(updates.allSatisfy { $0.meetingID == header.id })
        #expect(updates.compactMap(\.provisionalNotes).map(\.title) == ["Roadmap review"])
        let chapters = try #require(updates.compactMap(\.chapters).last)
        #expect(chapters.first?.title == "Kickoff")
        #expect(chapters.first?.startSeconds == 0)
        #expect(chapters.count >= 2)
        // Every publish was reported.
        #expect(updates.map(\.transcript.revision).max() == (await store.rollingSaves.last?.revision))
    }

    @Test func noIntelligenceHooksMeansNoChaptersOrNotes() async throws {
        let log = UpdateLog()
        let (store, _, rolling, header) = await setUp(log: log)
        await store.append(RollingFixtures.track(seconds: 20) + Signals.silence(seconds: 4), to: header.id, source: .microphone)
        for _ in 0..<6 { await rolling.processOnce() }
        #expect(!log.all.isEmpty)
        #expect(log.all.allSatisfy { $0.chapters == nil && $0.provisionalNotes == nil })
    }
}

/// Polls `condition` until it holds (fails the test after `timeout`).
func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        if ContinuousClock.now > deadline {
            Issue.record("condition not met before timeout")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}
