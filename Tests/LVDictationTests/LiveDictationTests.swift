import LVCore
import LVTestSupport
import Testing
@testable import LVDictation

private let phrase = "over and out"

private func hypothesis(_ text: String = "Draft. Over and out.", confidence: Float = 0.95) -> ASRResult {
    let words = ["Over", "and", "out"].enumerated().map { index, word in
        let start = 0.8 + Double(index) * 0.2
        return TimedWord(text: word, start: start, end: start + 0.16, confidence: confidence)
    }
    return ASRResult(text: text, words: words, meanConfidence: confidence)
}

private func window(duration: Double, continuation: Bool = false) -> AudioSpan {
    let speech = Signals.sine(frequency: 220, seconds: 1.36)
    let tail = continuation ? Signals.sine(frequency: 220, seconds: duration - 1.36)
                            : Signals.silence(seconds: duration - 1.36)
    return AudioSpan(samples: speech + tail, start: HostTime(nanos: 1_000_000_000))
}

private actor LiveRecorder: DictationRecording {
    var deadline: HostTime?
    func setDeadline(_ time: HostTime?) { deadline = time }
    func recordingDeadline(_ job: JobID) async -> HostTime? { deadline }
    private var reads = 0
    private(set) var immediateEnd: HostTime?
    private(set) var normalFinish = false
    private(set) var cancelled = false

    func prewarm() async throws {}
    func idle() async {}
    func begin(_ job: JobID, pressedAt: HostTime) async throws {}
    func setMuted(_ muted: Bool, at: HostTime, job: JobID) async {}
    func recentAudio(_ job: JobID, maximumSamples: Int) async -> AudioSpan? {
        reads += 1
        return window(duration: reads == 1 ? 2 : 2.6)
    }
    func finish(_ job: JobID, releasedAt: HostTime) async throws -> AudioSpan {
        normalFinish = true
        return window(duration: 2.6)
    }
    func finishImmediately(_ job: JobID, at end: HostTime) async throws -> AudioSpan {
        immediateEnd = end
        return window(duration: 2.6)
    }
    func cancel(_ job: JobID) async { cancelled = true }
    nonisolated func currentLevel() -> Float { 0 }
}

private struct LiveScheduler: InferenceScheduling {
    let final = FakeScheduler(asrResult: .init(text: "complete final", words: [], meanConfidence: 0.9))

    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        if priority == .preview { return hypothesis() }
        return try await final.transcribe(audio, job: job, priority: priority, options: options)
    }
    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        try await final.diarize(audio, job: job, options: options, progress: progress)
    }
    func cancel(_ job: JobID) async { await final.cancel(job) }
    func prewarm(_ kinds: Set<ModelKind>) async {}
    func statusUpdates() -> AsyncStream<SchedulerStatus> { final.statusUpdates() }
    func shutdown() async {}
}

@Suite struct LiveDictationTests {
    @Test func durationLimitFinishesOnceAndNeverStopsTheNextRecording() async throws {
        let recorder = LiveRecorder()
        let scheduler = LiveScheduler()
        let clock = ManualClock()
        let coordinator = DictationCoordinator(
            recorder: recorder, scheduler: scheduler, rules: UppercaseRules(),
            cleaner: StubCleaner(outcome: .unchanged(.disabled)), delivery: FakeDelivery(), history: MemoryHistoryStore(),
            targetProbe: { nil }, settings: { AppSettings() }, dictionary: { [] }, clock: clock,
            autoPasteAllowed: { false }
        )
        await recorder.setDeadline(clock.now())
        await coordinator.toggleManual()
        for _ in 0..<100 where await coordinator.state.isRecording {
            try await Task.sleep(for: .milliseconds(10))
        }
        await coordinator.awaitPendingWork()
        #expect(await scheduler.final.transcribed.count == 1)
        await recorder.setDeadline(clock.now().adding(seconds: 0.05))
        await coordinator.toggleManual()
        await coordinator.cancelManual()
        await recorder.setDeadline(nil)
        await coordinator.toggleManual()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await coordinator.state.isRecording)
        await coordinator.cancelManual()
        #expect(await scheduler.final.transcribed.count == 1)
    }

    @Test func requiresARepeatedTimedSuffixWithQuietAfterIt() {
        var detector = SpokenStop()
        #expect(detector.observe(hypothesis(), in: window(duration: 2), phrase: phrase) == nil)
        #expect(detector.observe(hypothesis(), in: window(duration: 2.6), phrase: phrase)?.end == window(duration: 2).start.adding(seconds: 1.36))
    }

    @Test func continuedSpeechWeakWordsAndNonSuffixesDoNotStop() {
        var speaking = SpokenStop()
        _ = speaking.observe(hypothesis(), in: window(duration: 2), phrase: phrase)
        #expect(speaking.observe(hypothesis(), in: window(duration: 2.6, continuation: true), phrase: phrase) == nil)
        for result in [hypothesis("Over and out is the phrase."), hypothesis(confidence: 0.4)] {
            var detector = SpokenStop()
            _ = detector.observe(result, in: window(duration: 2), phrase: phrase)
            #expect(detector.observe(result, in: window(duration: 2.6), phrase: phrase) == nil)
        }
    }

    @Test(arguments: [false, true])
    func previewDoesNotDeliverAndSpokenStopRunsOnlyTheFinalPipeline(shouldCancel: Bool) async throws {
        let recorder = LiveRecorder()
        let scheduler = LiveScheduler()
        let delivery = FakeDelivery()
        let history = MemoryHistoryStore()
        let clock = ManualClock(start: window(duration: 2.6).contiguousEnd)
        var appSettings = AppSettings()
        appSettings.desktopLabs[.liveDictation] = true
        appSettings.desktopLabs[.spokenStop] = true
        let settings = appSettings
        let coordinator = DictationCoordinator(
            recorder: recorder, scheduler: scheduler, rules: UppercaseRules(),
            cleaner: StubCleaner(outcome: .unchanged(.disabled)), delivery: delivery, history: history,
            targetProbe: { nil }, settings: { settings }, dictionary: { [] }, clock: clock,
            autoPasteAllowed: { false }
        )
        await coordinator.toggleManual()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var sawPreview = false
        while !sawPreview, ContinuousClock.now < deadline {
            var iterator = await coordinator.presentationUpdates().makeAsyncIterator()
            sawPreview = await iterator.next()?.preview == "Draft."
            if !sawPreview {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(sawPreview)
        #expect(await delivery.copied.isEmpty)
        #expect(await history.entries.isEmpty)
        if shouldCancel {
            await coordinator.cancelManual()
            #expect(await recorder.cancelled)
            #expect(await recorder.immediateEnd == nil)
            #expect(await scheduler.final.transcribed.isEmpty)
            #expect(await delivery.copied.isEmpty)
        } else {
            while await recorder.immediateEnd == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            await coordinator.awaitPendingWork()
            #expect(await recorder.immediateEnd == window(duration: 2.6).contiguousEnd)
            #expect(await !recorder.normalFinish)
            #expect(await scheduler.final.transcribed.count == 1)
            #expect(await delivery.copied == ["COMPLETE FINAL"])
        }
        let latest = await coordinator.presentationUpdates()
        var iterator = latest.makeAsyncIterator()
        let terminal = await iterator.next()
        #expect(terminal?.state.isRecording == false)
        #expect(terminal?.preview == nil)
    }
}
