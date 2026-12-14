import Foundation
import LVCore
import LVTestSupport
import Synchronization
import Testing
@testable import LVDictation

/// Uppercases: makes "rules ran" visible without depending on LVText.
struct UppercaseRules: TextRuleApplying {
    func apply(_ raw: String, context: RuleContext) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}

actor StubCleaner: TextCleaning {
    let outcome: CleanupOutcome
    private(set) var calls: [String] = []
    init(outcome: CleanupOutcome) { self.outcome = outcome }
    func availability() async -> CleanupAvailability { .available }
    func clean(_ text: String, context: RuleContext, deadline: ContinuousClock.Instant) async -> CleanupOutcome {
        calls.append(text)
        return outcome
    }
}

/// Counts `onPipelineEnded` callbacks (the hotkey monitor's "leave finalizing" signal).
final class SessionEndCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

private final class CueLog: DictationFeedback {
    private let log = Mutex<[DictationCue]>([])
    var cues: [DictationCue] { log.withLock { $0 } }

    func play(_ cue: DictationCue, job: JobID?) { log.withLock { $0.append(cue) } }

    func playCaptureCue(_ cue: DictationCue, job: JobID, provisional: Bool,
                        willPlay: @escaping @Sendable (Range<HostTime>) -> Void) {}

    func retractStart(for job: JobID) {}
}

struct Harness {
    let recorder: FakeDictationRecorder
    let sessionEnds = SessionEndCounter()
    let clipboardReads = SessionEndCounter()
    let activeCaptures = CaptureJobs()
    let scheduler: FakeScheduler
    let delivery: FakeDelivery
    let history = MemoryHistoryStore()
    let cleaner: StubCleaner
    let clock = ManualClock()
    let coordinator: DictationCoordinator

    static let target = DeliveryTarget(pid: 4242, bundleID: "com.example.notes", launchDate: nil)

    init(
        asr: ASRResult = ASRResult(text: "hello world", words: [], meanConfidence: 0.9),
        delayMilliseconds: UInt64 = 0,
        deliveryOutcome: DeliveryOutcome = .pasted,
        cleanupEnabled: Bool = false,
        historyRetentionDays: Int = AppSettings().historyRetentionDays,
        cleanupOutcome: CleanupOutcome = .unchanged(.disabled),
        target: DeliveryTarget? = Harness.target,
        modelAvailable: Bool = true,
        output: DictationOutputSettings = DictationOutputSettings(),
        style: DictationStyle? = nil,
        rules: any TextRuleApplying = UppercaseRules(),
        clipboard: String? = nil,
        autoPaste: @escaping @Sendable () async -> Bool = { true },
        copySucceeds: Bool = true,
        samples: [Float] = Signals.sine(frequency: 220, seconds: 1),
        feedback: (any DictationFeedback)? = nil
    ) {
        recorder = FakeDictationRecorder(samples: samples)
        scheduler = FakeScheduler(asrResult: asr, delayNanoseconds: delayMilliseconds * 1_000_000)
        delivery = FakeDelivery(outcome: deliveryOutcome, copySucceeds: copySucceeds)
        cleaner = StubCleaner(outcome: cleanupOutcome)
        let probeTarget = target
        var resolvedOutput = output
        if let style { resolvedOutput.defaultStyle = style }
        let finalOutput = resolvedOutput
        coordinator = DictationCoordinator(
            recorder: recorder,
            scheduler: scheduler,
            rules: rules,
            cleaner: cleaner,
            delivery: delivery,
            history: history,
            targetProbe: { probeTarget },
            settings: {
                AppSettings(appleIntelligenceCleanup: cleanupEnabled, historyRetentionDays: historyRetentionDays, output: finalOutput)
            },
            dictionary: { [] },
            clock: clock,
            modelAvailable: { modelAvailable },
            onPipelineEnded: { [sessionEnds] in sessionEnds.increment() },
            captureBoundary: { [activeCaptures] job, _, starting in
                activeCaptures.jobs.withLock { jobs in
                    if starting { jobs.insert(job) } else { jobs.remove(job) }
                }
            },
            configuration: .init(transientStateDuration: .seconds(60), heldStateDuration: .seconds(60), recorderIdleDelay: .seconds(60)),
            clipboardText: { [clipboardReads] in
                clipboardReads.increment()
                return clipboard
            },
            autoPasteAllowed: autoPaste,
            feedback: feedback
        )
    }

    func at(_ seconds: Double) -> HostTime { HostTime(nanos: UInt64(seconds * 1e9)) }

    func dictate(start: Double = 1, stop: Double = 2) async {
        await coordinator.handle(.start(at: at(start)))
        await coordinator.handle(.stop(at: at(stop)))
    }
}

final class CaptureJobs: Sendable {
    let jobs = Mutex<Set<JobID>>([])
}

@Suite struct DictationCoordinatorTests {
    @Test func dictationExclusionEndsOnCancelFinishAndUnavailableModel() async {
        let harness = Harness()
        await harness.coordinator.toggleManual()
        #expect(harness.activeCaptures.jobs.withLock { $0.count } == 1)
        await harness.coordinator.cancelManual()
        #expect(harness.activeCaptures.jobs.withLock { $0.isEmpty })
        await harness.dictate()
        await harness.coordinator.awaitPendingWork()
        #expect(harness.activeCaptures.jobs.withLock { $0.isEmpty })
        let missing = Harness(modelAvailable: false)
        await missing.coordinator.toggleManual()
        #expect(missing.activeCaptures.jobs.withLock { $0.isEmpty })
    }

    @Test func onlyExplicitCancellationPlaysTheCancelCue() async {
        let feedback = CueLog()
        let h = Harness(feedback: feedback)
        await h.coordinator.handle(.start(at: h.at(1)))
        await h.coordinator.handle(.cancel(at: h.at(1.01), discard: true))
        #expect(feedback.cues.isEmpty)

        await h.coordinator.handle(.start(at: h.at(2)))
        await h.coordinator.handle(.cancel(at: h.at(3), discard: false))
        #expect(feedback.cues == [.cancel])

        await h.coordinator.toggleManual()
        await h.coordinator.cancelManual()
        #expect(feedback.cues == [.cancel, .cancel])
    }

    @Test func quietSpeechReachesTheSchedulerAndGetsOneAndAHalfSecondsOfInput() async throws {
        let room = Signals.sine(frequency: 200, seconds: 0.3, amplitude: 0.000_15)
        let speech = Signals.sine(frequency: 240, seconds: 0.3, amplitude: 0.001_4)
        let capture = room + speech + room
        let h = Harness(samples: capture)
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        let input = try #require(await h.scheduler.transcribed.first?.1.samples)
        #expect(input.count == 24_000)
        #expect(input.prefix(capture.count).elementsEqual(capture))
        #expect(input.dropFirst(capture.count).allSatisfy { $0 == 0 })
    }

    @Test func roomNoiseDoesNotReachTheScheduler() async {
        let room = Signals.sine(frequency: 200, seconds: 1, amplitude: 0.001)
        let h = Harness(samples: room)
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.scheduler.transcribed.isEmpty)
        #expect(await h.coordinator.state == .noSpeech)
    }

    @Test func happyPathPastesRulesOutputAndRecordsHistory() async throws {
        let h = Harness()
        var updates = await h.coordinator.stateUpdates().makeAsyncIterator()
        #expect(await updates.next() == .idle)
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        var completedStates: [DictationState] = []
        while let next = await updates.next(), next != .idle { completedStates.append(next) }
        #expect(completedStates.suffix(2) == [.delivering, .delivered])

        let delivered = await h.delivery.delivered
        #expect(delivered.map { $0.1 } == ["HELLO WORLD"])
        let begun = await h.recorder.begun
        #expect(delivered.first?.0 == begun.first)
        #expect(await h.coordinator.state == .idle)
        let entries = await h.history.entries
        #expect(entries.count == 1)
        #expect(entries.first?.finalText == "HELLO WORLD")
        #expect(entries.first?.rawText == "hello world")
        #expect(entries.first?.outcome == "pasted")
        #expect(await h.coordinator.lastResult?.finalText == "HELLO WORLD")
        let transcribed = await h.scheduler.transcribed
        #expect(transcribed.count == 1)
    }

    @Test func cancelDuringTranscribeNeverPastes() async {
        let h = Harness(delayMilliseconds: 300)
        await h.dictate()
        #expect(await h.coordinator.state == .transcribing)
        await h.coordinator.handle(.cancel(at: h.at(2.1), discard: false))
        await h.coordinator.awaitPendingWork()

        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.history.entries.isEmpty)
        #expect(await h.coordinator.lastResult == nil)
        let job = await h.recorder.begun.first
        let cancelledAtScheduler = await h.scheduler.cancelled
        #expect(job.map { cancelledAtScheduler.contains($0) } == true)
        #expect(await h.recorder.cancelledJobs == [job].compactMap { $0 })
        #expect(await h.coordinator.state == .idle)
    }

    @Test func cancelWhileRecordingDiscardsAudio() async {
        let h = Harness()
        await h.coordinator.handle(.start(at: h.at(1)))
        await h.coordinator.handle(.cancel(at: h.at(1.1), discard: true))
        await h.coordinator.handle(.stop(at: h.at(1.2)))
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.scheduler.transcribed.isEmpty)
        #expect(await h.recorder.cancelledJobs.count == 1)
    }

    @Test func rapidRepeatOnlyLatestPastes() async {
        let h = Harness(delayMilliseconds: 150)
        await h.dictate(start: 1, stop: 2)
        await h.dictate(start: 2.1, stop: 3)
        await h.coordinator.awaitPendingWork()

        let begun = await h.recorder.begun
        #expect(begun.count == 2)
        let delivered = await h.delivery.delivered
        #expect(delivered.count == 1)
        #expect(delivered.first?.0 == begun.last)
        let outcomes = await h.history.entries.map(\.outcome).sorted()
        #expect(outcomes == ["pasted", "superseded"])
        #expect(await h.coordinator.lastResult?.job == begun.last)
    }

    @Test func supersededResultIsKeptForPasteLast() async {
        let h = Harness(delayMilliseconds: 150)
        await h.dictate(start: 1, stop: 2)
        await h.coordinator.handle(.start(at: h.at(2.1)))
        await h.coordinator.handle(.cancel(at: h.at(2.2), discard: true))
        await h.coordinator.awaitPendingWork()

        #expect(await h.delivery.delivered.isEmpty)
        let first = await h.recorder.begun.first
        #expect(await h.coordinator.lastResult?.job == first)
        let outcome = await h.coordinator.pasteLast()
        #expect(outcome == .pasted)
        #expect(await h.delivery.delivered.map { $0.1 } == ["HELLO WORLD"])
    }

    @Test func silenceNeverPastes() async {
        let h = Harness(asr: .silence)
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.history.entries.isEmpty)
        #expect(await h.coordinator.state == .noSpeech)
    }

    @Test func whitespaceOnlyTranscriptIsNoSpeech() async {
        let h = Harness(asr: ASRResult(text: "   ", words: [], meanConfidence: 0.2))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.coordinator.state == .noSpeech)
    }

    @Test func heldDeliveryKeepsPasteLastAndCopyLast() async {
        let h = Harness(deliveryOutcome: .held(.focusChanged))
        await h.dictate()
        await h.coordinator.awaitPendingWork()

        #expect(await h.coordinator.state == .held(.focusChanged))
        #expect(await h.history.entries.first?.outcome == "held.focusChanged")
        #expect(await h.coordinator.hasRecoverableResult())

        await h.delivery.setOutcome(.pasted)
        #expect(await h.coordinator.pasteLast() == .pasted)
        #expect(await h.delivery.delivered.map { $0.1 } == ["HELLO WORLD", "HELLO WORLD"])
        #expect(await h.coordinator.copyLast())
        #expect(await h.delivery.copied == ["HELLO WORLD"])
    }

    @Test func missingTargetHoldsWithoutDelivering() async {
        let h = Harness(target: nil)
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.coordinator.state == .held(.targetGone))
        #expect(await h.coordinator.lastResult?.finalText == "HELLO WORLD")
    }

    @Test func cleanupTimeoutFallsBackToDeterministicText() async {
        let h = Harness(cleanupEnabled: true, cleanupOutcome: .unchanged(.timeout))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.map { $0.1 } == ["HELLO WORLD"])
        #expect(await h.cleaner.calls == ["HELLO WORLD"])
        #expect(await h.history.entries.first?.cleanupApplied == false)
    }

    @Test func cleanupResultIsDeliveredWhenCleaned() async {
        let h = Harness(cleanupEnabled: true, cleanupOutcome: .cleaned("Hello, world."))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.map { $0.1 } == ["Hello, world."])
        #expect(await h.history.entries.first?.cleanupApplied == true)
        #expect(await h.history.entries.first?.rawText == "hello world")
    }

    @Test func cleanupDisabledIsNeverCalled() async {
        let h = Harness(cleanupEnabled: false, cleanupOutcome: .cleaned("nope"))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.cleaner.calls.isEmpty)
        #expect(await h.delivery.delivered.map { $0.1 } == ["HELLO WORLD"])
    }

    @Test func transcriptionErrorNeverPastes() async {
        let h = Harness()
        await h.scheduler.setFailure(InferenceError.invalidModelOutput("bad shape"))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.coordinator.state == .failed("inference.invalidModelOutput"))
    }

    @Test func missingModelDuringTranscribe() async {
        let h = Harness()
        await h.scheduler.setFailure(ModelError.notProvisioned(component: "asr"))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.coordinator.state == .modelMissing)
    }

    @Test func missingModelPreflightDoesNotRecord() async {
        let h = Harness(modelAvailable: false)
        await h.coordinator.handle(.start(at: h.at(1)))
        #expect(await h.recorder.begun.isEmpty)
        #expect(await h.coordinator.state == .modelMissing)
    }

    @Test func handsFreeAndMuteForwardToRecorder() async {
        let h = Harness()
        await h.coordinator.handle(.start(at: h.at(1)))
        await h.coordinator.handle(.continueHandsFree)
        #expect(await h.coordinator.state == .recording(mode: .handsFree, muted: false))
        await h.coordinator.handle(.mute(true, at: h.at(1.5)))
        #expect(await h.coordinator.state == .recording(mode: .handsFree, muted: true))
        await h.coordinator.handle(.mute(false, at: h.at(1.8)))
        let events = await h.recorder.muteEvents
        #expect(events.map { $0.0 } == [true, false])
        #expect(events.map { $0.1 } == [h.at(1.5), h.at(1.8)])
        await h.coordinator.handle(.stop(at: h.at(2)))
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.count == 1)
    }

    @Test func stateStreamPublishesTransitions() async {
        let h = Harness()
        let stream = await h.coordinator.stateUpdates()
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first == .idle)
        await h.coordinator.handle(.start(at: h.at(1)))
        let second = await iterator.next()
        #expect(second == .recording(mode: .pushToTalk, muted: false))
        await h.coordinator.handle(.stop(at: h.at(2)))
        let third = await iterator.next()
        #expect(third == .transcribing)
    }

    @Test func manualToggleRecordsHandsFreeUntilStopped() async {
        let h = Harness()
        await h.coordinator.toggleManual()
        #expect(await h.coordinator.state == .recording(mode: .handsFree, muted: false))
        await h.coordinator.toggleManual()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.count == 1)
    }

    @Test func pasteLastWithNothingRecordedIsNil() async {
        let h = Harness()
        #expect(await h.coordinator.pasteLast() == nil)
        #expect(await h.coordinator.copyLast() == false)
    }

    // Regression (Neon review #2): the hotkey monitor swallows Escape while finalizing until the
    // coordinator reports the session ended. Every terminal outcome must report it exactly once.
    @Test(arguments: [DeliveryOutcome.pasted, .held(.focusChanged)])
    func sessionEndReportedAfterDelivery(outcome: DeliveryOutcome) async {
        let h = Harness(deliveryOutcome: outcome)
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(h.sessionEnds.count == 1)
    }

    @Test func sessionEndReportedAfterSilence() async {
        let h = Harness(asr: .silence)
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(h.sessionEnds.count == 1)
    }

    @Test func sessionEndReportedAfterTranscriptionError() async {
        let h = Harness()
        await h.scheduler.setFailure(InferenceError.invalidModelOutput("x"))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(h.sessionEnds.count == 1)
    }

    @Test func supersededJobDoesNotEndTheNewSession() async {
        let h = Harness(delayMilliseconds: 200)
        await h.dictate(start: 1, stop: 2)
        await h.coordinator.handle(.start(at: h.at(3)))   // rapid repeat: still recording
        await h.coordinator.awaitPendingWork()
        #expect(h.sessionEnds.count == 0)
        await h.coordinator.handle(.stop(at: h.at(4)))
        await h.coordinator.awaitPendingWork()
        #expect(h.sessionEnds.count == 1)
    }

    // MARK: UX parity

    @Test func historyRecordsTargetApp() async {
        let h = Harness()
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.history.entries.first?.targetBundleID == "com.example.notes")
    }

    @Test func historyOffKeepsTheArchiveAndSkipsNewDictations() async throws {
        let h = Harness(historyRetentionDays: DictationRetention.off)
        let entry = DictationEntry(rawText: "old", finalText: "old", cleanupApplied: false, outcome: "pasted", durationSeconds: 1)
        try await h.history.append(entry)
        #expect(!(await h.coordinator.hasRecoverableResult()))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.history.entries == [entry])
        #expect(await h.coordinator.hasRecoverableResult())
        try await h.coordinator.clearHistory()
        #expect(await h.history.entries.isEmpty)
        #expect(!(await h.coordinator.hasRecoverableResult()))
    }

    @Test func cleanupRunsOnlyForPolishedStyle() async {
        for style in [DictationStyle.casual, .notes, .verbatim] {
            let h = Harness(cleanupEnabled: true, cleanupOutcome: .cleaned("Cleaned."), style: style)
            await h.dictate()
            await h.coordinator.awaitPendingWork()
            #expect(await h.cleaner.calls.isEmpty)
            #expect(await h.delivery.delivered.map { $0.1 } == ["HELLO WORLD"])
        }
        let polished = Harness(cleanupEnabled: true, cleanupOutcome: .cleaned("Cleaned."), style: .polished)
        await polished.dictate()
        await polished.coordinator.awaitPendingWork()
        #expect(await polished.delivery.delivered.map { $0.1 } == ["Cleaned."])
    }

    @Test func pickerPasteAndCopyUseGuardedDelivery() async {
        let h = Harness(deliveryOutcome: .held(.secureInput))
        let outcome = await h.coordinator.paste("earlier text")
        #expect(outcome == .held(.secureInput))
        #expect(await h.delivery.delivered.map { $0.1 } == ["earlier text"])
        #expect(await h.coordinator.state == .held(.secureInput))
        await h.coordinator.copy("copied text")
        #expect(await h.delivery.copied == ["copied text"])
        #expect(await h.coordinator.paste("") == nil)
    }

    @Test func uiSignalIntentsDoNotTouchDictation() async {
        let h = Harness()
        await h.coordinator.handle(.start(at: h.at(1)))
        await h.coordinator.handle(.cancelArmed(at: h.at(2)))
        await h.coordinator.handle(.pasteLastShortcut(.pressed(at: h.at(2))))
        #expect(await h.coordinator.state == .recording(mode: .pushToTalk, muted: false))
        await h.coordinator.handle(.stop(at: h.at(3)))
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.count == 1)
    }

    @Test func rapidRepeatStartsScreenReadEvenWhilePreviousScreenReadIsStillExiting() async {
        let firstStarted = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let secondFinished = DispatchSemaphore(value: 0)
        let callCount = Mutex(0)
        actor CapturingScheduler: InferenceScheduling {
            var screenTerms: [[String]] = []
            func prewarm(_ kinds: Set<ModelKind>) async {}
            func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
                screenTerms.append(options.screenTerms)
                return ASRResult(text: "hello world", words: [], meanConfidence: 0.9)
            }
            func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
                DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)
            }
            func cancel(_ job: JobID) async {}
            func shutdown() async {}
            nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> { AsyncStream { $0.finish() } }
        }
        let scheduler = CapturingScheduler()
        let recorder = FakeDictationRecorder(samples: Signals.sine(frequency: 220, seconds: 1))
        let coordinator = DictationCoordinator(
            recorder: recorder,
            scheduler: scheduler,
            rules: UppercaseRules(),
            cleaner: StubCleaner(outcome: .unchanged(.disabled)),
            delivery: FakeDelivery(outcome: .pasted),
            history: MemoryHistoryStore(),
            targetProbe: { Harness.target },
            settings: { AppSettings() },
            dictionary: { [] },
            clock: ManualClock(),
            readScreenVocabulary: { _, _ in
                let call = callCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    firstStarted.signal()
                    _ = releaseFirst.wait(timeout: .now() + .seconds(2))
                    return ["FirstTerm"]
                }
                secondFinished.signal()
                return ["SecondTerm"]
            }
        )

        // Start job 1 and wait until its detached screen read is running, then cancel job 1
        // so its task is cancelled but still blocked before its defer runs.
        await coordinator.handle(.start(at: HostTime(nanos: 1_000_000_000)))
        let started = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: firstStarted.wait(timeout: .now() + .seconds(2))) }
        }
        #expect(started == .success)
        await coordinator.handle(.cancel(at: HostTime(nanos: 1_500_000_000), discard: false))

        // Immediately start job 2 while job 1's screen read is still blocked.
        await coordinator.handle(.start(at: HostTime(nanos: 2_000_000_000)))
        let finished = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: secondFinished.wait(timeout: .now() + .seconds(2))) }
        }
        #expect(finished == .success)
        // Release job 1's screen read now so its defer runs while job 2 is active.
        releaseFirst.signal()
        try? await Task.sleep(for: .milliseconds(20))
        await coordinator.handle(.stop(at: HostTime(nanos: 3_000_000_000)))
        await coordinator.awaitPendingWork()

        #expect(callCount.withLock { $0 } == 2)
        #expect(await scheduler.screenTerms == [["SecondTerm"]])
    }
}

/// Echoes the context into the text so tests can see what the coordinator passed.
struct ContextEchoRules: TextRuleApplying {
    func apply(_ raw: String, context: RuleContext) -> String {
        raw + (context.clipboardText.map { " [clip:\($0)]" } ?? "")
    }
    func finalize(_ text: String, context: RuleContext) -> String {
        text + " |signed"
    }
}

@Suite struct DictationOutputPipelineTests {
    static let rule = AppOutputRule(bundleIdentifier: Harness.target.bundleID, skipAICleanup: true)

    @Test func finalizeRunsAfterCleanupAndIsRecorded() async {
        let h = Harness(cleanupEnabled: true, cleanupOutcome: .cleaned("Cleaned."), rules: ContextEchoRules())
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.cleaner.calls == ["hello world"])
        #expect(await h.delivery.delivered.map { $0.1 } == ["Cleaned. |signed"])
        #expect(await h.history.entries.first?.finalText == "Cleaned. |signed")
    }

    @Test func appRuleSkipsAICleanup() async {
        let h = Harness(cleanupEnabled: true, cleanupOutcome: .cleaned("Cleaned."), output: DictationOutputSettings(appRules: [Self.rule]))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.cleaner.calls.isEmpty)
        #expect(await h.delivery.delivered.map { $0.1 } == ["HELLO WORLD"])
    }

    @Test func verbatimStyleSkipsAICleanup() async {
        let h = Harness(cleanupEnabled: true, cleanupOutcome: .cleaned("Cleaned."), output: DictationOutputSettings(defaultStyle: .verbatim))
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.cleaner.calls.isEmpty)
    }

    @Test func clipboardIsReadOnlyWhenPhraseSpoken() async {
        let quiet = Harness(rules: ContextEchoRules(), clipboard: "secret")
        await quiet.dictate()
        await quiet.coordinator.awaitPendingWork()
        #expect(quiet.clipboardReads.count == 0)
        #expect(await quiet.delivery.correctionEligibility == [true])
        #expect(await quiet.delivery.delivered.map { $0.1 } == ["hello world |signed"])

        let asr = ASRResult(text: "link is paste clipboard", words: [], meanConfidence: 0.9)
        let spoken = Harness(asr: asr, cleanupEnabled: true, cleanupOutcome: .cleaned("Cleaned."), rules: ContextEchoRules(), clipboard: "X")
        await spoken.dictate()
        await spoken.coordinator.awaitPendingWork()
        #expect(spoken.clipboardReads.count == 1)
        #expect(await spoken.delivery.correctionEligibility == [false])
        // Clipboard text is never sent through model cleanup.
        #expect(await spoken.cleaner.calls.isEmpty)
        #expect(await spoken.delivery.delivered.map { $0.1 } == ["link is paste clipboard [clip:X] |signed"])
    }
}
