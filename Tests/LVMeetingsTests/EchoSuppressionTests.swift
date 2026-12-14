import Foundation
import LVCore
import LVDSP
import LVTestSupport
import Testing
@testable import LVMeetings

/// Synthetic two-track meeting: the far end talks 0–1.2 s (and its words are bled into the
/// microphone 60 ms later through a reverberant room); the local talker speaks 3.0–4.0 s.
enum BleedMeeting {
    static let seconds = 6.0
    static let count = Int(seconds * 16_000)

    static func noise(seed: UInt64) -> [Float] {
        var s = seed
        return (0..<count).map { _ in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: s >> 11) % 2_000_001) / 1_000_000 - 1
        }
    }

    static func speech(_ range: ClosedRange<Double>, amplitude: Float, syllableHz: Double, seed: UInt64) -> [Float] {
        let carrier = noise(seed: seed)
        return (0..<count).map { i in
            let t = Double(i) / 16_000
            guard range.contains(t) else { return 0 }
            let c = Float(cos(Double.pi * syllableHz * t))
            return amplitude * (0.25 + 0.75 * c * c) * carrier[i]
        }
    }

    static let system = speech(0...1.2, amplitude: 0.3, syllableHz: 4, seed: 11)

    static var microphone: [Float] {
        let local = speech(3.0...4.0, amplitude: 0.3, syllableHz: 5, seed: 12)
        let hiss = noise(seed: 13).map { $0 * 0.0005 }
        var bleed = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var y: Float = i >= 960 ? 0.1 * system[i - 960] : 0
            if i >= 160 { y += 0.8 * bleed[i - 160] }
            bleed[i] = y
        }
        return (0..<count).map { bleed[$0] + local[$0] + hiss[$0] }
    }
}

@Suite struct EchoSuppressionTests {
    @Test func groupedPostMuteCopyUsesOrderedReferencesAndRescuesLocalSentence() {
        let system = (0..<1200).map { -Float(20 + ($0 * 37 % 23)) }
        var mic = system.enumerated().map { $0.offset < 1000 ? Float(-100) : $0.element - 15 }
        for frame in 1120..<1150 { mic[frame] = -10 }
        var parameters = EchoBleedClassifier.Parameters()
        parameters.reconcileTranscriptEcho = true
        let analysis = EchoBleedAnalysis(microphone: .init(decibels: mic), system: .init(decibels: system), parameters: parameters)
        func sentence(_ text: String, _ source: CaptureSourceID, _ start: Double, _ end: Double) -> TranscriptSegment {
            SegmentBuilder.build(words: RollingFixtures.sentence(text, start, end), attributions: [], source: source)[0]
        }
        let first = sentence("Please open.", .systemAudio, 20, 21)
        let second = sentence("The window.", .systemAudio, 21, 22)
        let reply = sentence("I said no.", .microphone, 22.2, 23)
        let reference = [first, second]
        for text in ["Please open the window.", "Please open the windows."] {
            let copy = sentence(text, .microphone, 20, 22)
            let result = SegmentBuilder.suppressingBleed(reference + [copy, reply], analysis: analysis)
            #expect(result.suppressed == [copy])
            #expect(result.kept == reference + [reply])
        }
        for text in ["Please close the window.", "Please open window the.", "Yes."] {
            let local = sentence(text, .microphone, 20, 22)
            #expect(SegmentBuilder.suppressingBleed(reference + [local], analysis: analysis).suppressed.isEmpty)
        }
        let delayed = sentence("The window.", .systemAudio, 21.8, 22)
        let copy = sentence("Please open the window.", .microphone, 20, 22)
        #expect(SegmentBuilder.suppressingBleed([first, delayed, copy], analysis: analysis).suppressed.isEmpty)
        let split = [sentence("Please open.", .microphone, 20, 21), sentence("The windows.", .microphone, 21, 22)]
        #expect(SegmentBuilder.suppressingBleed(reference + split, analysis: analysis).suppressed == split)
    }

    @Test func postMuteCopyRequiresBothSignalAndMatchingSentence() {
        let system = (0..<1100).map { -Float(20 + ($0 * 37 % 23)) }
        let microphone = system.enumerated().map { $0.offset < 1000 ? Float(-100) : $0.element - 15 }
        let baseline = EchoBleedAnalysis(microphone: .init(decibels: microphone), system: .init(decibels: system))
        var parameters = EchoBleedClassifier.Parameters()
        parameters.suppressPostMuteCopies = true
        let analysis = EchoBleedAnalysis(microphone: baseline.microphone, system: baseline.system, parameters: parameters)
        func sentence(_ text: String, _ source: CaptureSourceID, at start: Double = 20) -> TranscriptSegment {
            SegmentBuilder.build(words: RollingFixtures.sentence(text, start, start + 2), attributions: [], source: source)[0]
        }
        let text = "Please open the window."
        let mic = sentence(text, .microphone)
        let reference = sentence(text, .systemAudio)
        #expect(!baseline.classify(start: mic.start, end: mic.end).isBleed)
        #expect(SegmentBuilder.suppressingBleed([mic, reference], analysis: baseline).kept == [mic, reference])
        #expect(SegmentBuilder.suppressingBleed([mic, reference], analysis: analysis).kept == [reference])
        func drops(_ candidate: TranscriptSegment, _ references: [TranscriptSegment], covered: Double = 22) -> Bool {
            EchoSuppression.isBleed(candidate, analysis: analysis, offset: 0, covered: covered, references: references)
        }
        #expect(drops(mic, [reference]))
        let longer = sentence("Now please open the window.", .systemAudio)
        #expect(drops(mic, [longer]))
        #expect(!drops(sentence("Please open window the.", .microphone), [longer]))
        #expect(!drops(sentence("Please open the window now.", .microphone), [reference]))
        #expect(!drops(reference, [reference]))
        #expect(!drops(mic, []))
        #expect(!drops(mic, [mic]))
        #expect(!drops(mic, [sentence(text, .systemAudio, at: 16)]))
        #expect(!drops(mic, [reference], covered: 21))
        #expect(!drops(sentence("Please close the window.", .microphone), [reference]))
        #expect(!drops(sentence("Yes.", .microphone), [sentence("Yes.", .systemAudio)]))
        #expect(!drops(sentence("Open the window.", .microphone), [reference]))
        #expect(!drops(sentence("The window.", .microphone), [reference]))
        #expect(!drops(sentence("Please open the windows.", .microphone), [reference]))
        #expect(!drops(sentence("Please open the window.", .microphone), [sentence(text, .systemAudio, at: 19)]))
        var interrupted = microphone
        interrupted[1040] = -12
        let mixed = EchoBleedAnalysis(microphone: .init(decibels: interrupted), system: .init(decibels: system))
        #expect(mixed.copyLagAfterSilence(start: 20, end: 22) == nil)
    }

    private func finalize(_ suppression: EchoSuppression, microphone: [Float] = BleedMeeting.microphone) async throws -> DerivedTranscript {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        await store.seed(header: header, tracks: [.microphone: microphone, .systemAudio: BleedMeeting.system])
        // Both tracks "hear" the same words: "Hello there." (0–0.9 s) and "How are you?" (3–4 s).
        let scheduler = FakeScheduler(asrResult: ASRResult(text: "", words: MeetingFixtures.words, meanConfidence: 0.9))
        let finalizer = MeetingFinalizer(scheduler: scheduler, store: store, attribute: MeetingFixtures.splitAttributor, echoSuppression: suppression)
        return try await finalizer.finalize(header.id)
    }

    @Test func finalizeDropsMicrophoneBleedButKeepsLocalSpeech() async throws {
        let transcript = try await finalize(EchoSuppression())
        // The mic copy of the far end's "Hello there." is bleed; the mic's "How are you?" is local.
        #expect(transcript.segments.map(\.id) == ["systemAudio-0", "microphone-3000", "systemAudio-3000"])
    }

    @Test func disabledSuppressionKeepsEverySegment() async throws {
        let transcript = try await finalize(.disabled)
        #expect(transcript.segments.map(\.id) == ["microphone-0", "systemAudio-0", "microphone-3000", "systemAudio-3000"])
    }

    @Test func speakerphoneReplayRetainsLoudLocalSpeechDuringRemoteSpeech() async throws {
        // Repeat the baseline replay with independently generated local speech over the remote
        // utterance. The production finalizer must keep the mic segment when it has local evidence.
        let local = BleedMeeting.speech(0.25...0.80, amplitude: 0.35, syllableHz: 7, seed: 15)
        let microphone = zip(BleedMeeting.microphone, local).map(+)
        let transcript = try await finalize(EchoSuppression(), microphone: microphone)
        #expect(transcript.segments.map(\.id) == ["microphone-0", "systemAudio-0", "microphone-3000", "systemAudio-3000"])
    }

    @Test func singleTrackMeetingsAreUntouched() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone])
        await store.seed(header: header, tracks: [.microphone: BleedMeeting.microphone])
        let scheduler = FakeScheduler(asrResult: ASRResult(text: "", words: MeetingFixtures.words, meanConfidence: 0.9))
        let finalizer = MeetingFinalizer(scheduler: scheduler, store: store, attribute: MeetingFixtures.splitAttributor)
        let transcript = try await finalizer.finalize(header.id)
        #expect(transcript.segments.map(\.id) == ["microphone-0", "microphone-3000"])
    }

    @Test func filterOnlyEverDropsMicrophoneSegments() {
        let analysis = EchoBleedAnalysis(
            microphone: .compute(samples: BleedMeeting.microphone),
            system: .compute(samples: BleedMeeting.system)
        )
        let words = [MeetingFixtures.word("hi", 0.1, 0.8)]
        let mic = SegmentBuilder.build(words: words, attributions: [], source: .microphone)
        let sys = SegmentBuilder.build(words: words, attributions: [], source: .systemAudio)
        let result = SegmentBuilder.suppressingBleed(sys + mic, analysis: analysis)
        #expect(result.kept.map(\.id) == ["systemAudio-100"])
        #expect(result.suppressed.map(\.id) == ["microphone-100"])
        #expect(EchoSuppression().enabled)
        #expect(!EchoSuppression.disabled.enabled)
    }
}

/// Capture double that supports mid-meeting mute (and zeroes nothing itself: tests check that
/// the session does not zero-fill on its behalf).
actor MutableScriptedCapture: MeetingCapturing, MeetingMicrophoneMuting {
    private var continuation: AsyncStream<SourcedCaptureEvent>.Continuation?
    private(set) var muteCalls: [Bool] = []
    func start(sources: Set<CaptureSourceID>) async throws -> AsyncStream<SourcedCaptureEvent> {
        let (stream, continuation) = AsyncStream<SourcedCaptureEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func send(_ event: SourcedCaptureEvent) { continuation?.yield(event) }
    func stop() async {
        continuation?.finish()
        continuation = nil
    }
    func setMicMuted(_ muted: Bool) async { muteCalls.append(muted) }
}

@Suite struct MeetingSessionMuteTests {
    @Test func forwardsMuteToCapableCaptureAndAwaitsIt() async throws {
        let capture = MutableScriptedCapture()
        let session = MeetingSession(store: MemoryMeetingStore(), capture: capture, clock: ManualClock())
        #expect(await session.setMicrophoneMuted(true) == false) // not recording yet
        #expect(await capture.muteCalls.isEmpty)
        try await session.start(title: "Sync")
        #expect(await session.setMicrophoneMuted(true))
        // Awaited, not fired-and-forgotten: the capture has switched before the call returns.
        #expect(await capture.muteCalls == [true])
        #expect(await session.micMuted)
        #expect(await session.setMicrophoneMuted(false) == false)
        #expect(await capture.muteCalls == [true, false])
        #expect(await session.micMuted == false)
        _ = try await session.stop()
        #expect(await session.setMicrophoneMuted(true) == false)
        #expect(await capture.muteCalls == [true, false])
    }

    @Test func displayMeterReadsEachSourceAndClearsOnMuteAndStop() async throws {
        let origin = MeetingFixtures.origin
        let capture = MutableScriptedCapture()
        let session = MeetingSession(store: MemoryMeetingStore(), capture: capture, clock: ManualClock(start: origin))
        try await session.start(title: "Meter")
        let mic = PCMChunk(samples: [0, -0.3, 0.1], start: origin)
        let system = PCMChunk(samples: [0, 0.7, -0.1], start: origin)
        await capture.send(SourcedCaptureEvent(source: .microphone, event: .audio(mic)))
        await capture.send(SourcedCaptureEvent(source: .systemAudio, event: .audio(system)))
        try await waitUntil { session.meterPeak(for: .systemAudio) == 0.7 }
        #expect(session.meterPeak(for: .microphone) == 0.3)
        #expect(await session.setMicrophoneMuted(true))
        #expect(session.meterPeak(for: .microphone) == 0)
        #expect(session.meterPeak(for: .systemAudio) == 0.7)
        _ = try await session.stop()
        #expect(session.meterPeak(for: .systemAudio) == 0)
    }

    @Test func captureThatMutesItselfIsNotZeroFilledTwice() async throws {
        let origin = MeetingFixtures.origin
        let store = MemoryMeetingStore()
        let capture = MutableScriptedCapture()
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: origin))
        try await session.start(title: "Sync", sources: [.microphone])
        #expect(await session.setMicrophoneMuted(true))
        // This double does not zero samples, so anything non-zero proves the session left the
        // chunk to the capture's own (sample-accurate) gate.
        let tone = Signals.sine(frequency: 220, seconds: 0.1)
        await capture.send(SourcedCaptureEvent(source: .microphone, event: .audio(PCMChunk(samples: tone, start: origin))))
        _ = try await session.stop()
        let writer = try #require(await store.writers[.microphone])
        #expect(await writer.chunks.first?.samples == tone)
    }

    @Test func mutedMicDoesNotTriggerTheSilenceWarning() async throws {
        let clock = ManualClock()
        let session = MeetingSession(store: MemoryMeetingStore(), capture: MutableScriptedCapture(), clock: clock)
        try await session.start(title: "Sync", sources: [.microphone])
        #expect(await session.setMicrophoneMuted(true))
        clock.advance(seconds: 60)
        let muted = await session.sourceLevels()
        #expect(muted.first?.silentSeconds == 0)
        #expect(muted.first?.looksDigitallySilent == false)
        #expect(await session.setMicrophoneMuted(false) == false)
        clock.advance(seconds: 5)
        let unmuted = await session.sourceLevels()
        #expect(unmuted.first.map { abs($0.silentSeconds - 5) < 0.01 } == true)
        _ = try await session.stop()
    }

    @Test func plainCaptureIsMutedBySessionButSystemOnlyMeetingCannotMute() async throws {
        // No capture-level mute: the session zero-fills instead (see MeetingMicMuteTests).
        let plain = MeetingSession(store: MemoryMeetingStore(), capture: ScriptedMeetingCapture(events: []), clock: ManualClock())
        try await plain.start(title: "Sync")
        #expect(await plain.setMicrophoneMuted(true))
        _ = try await plain.stop()

        let capture = MutableScriptedCapture()
        let systemOnly = MeetingSession(store: MemoryMeetingStore(), capture: capture, clock: ManualClock())
        try await systemOnly.start(title: "Sync", sources: [.systemAudio])
        #expect(await systemOnly.setMicrophoneMuted(true) == false)
        #expect(await capture.muteCalls.isEmpty)
        _ = try await systemOnly.stop()
    }
}
