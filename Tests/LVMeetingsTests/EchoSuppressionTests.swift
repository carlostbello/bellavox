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
    private func finalize(_ suppression: EchoSuppression) async throws -> DerivedTranscript {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        await store.seed(header: header, tracks: [.microphone: BleedMeeting.microphone, .systemAudio: BleedMeeting.system])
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

/// Capture double that supports mid-meeting mute.
actor MutableScriptedCapture: MeetingCapturing, MeetingMicrophoneMuting {
    private var continuation: AsyncStream<SourcedCaptureEvent>.Continuation?
    private(set) var muteCalls: [Bool] = []
    func start(sources: Set<CaptureSourceID>) async throws -> AsyncStream<SourcedCaptureEvent> {
        let (stream, continuation) = AsyncStream<SourcedCaptureEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func stop() async {
        continuation?.finish()
        continuation = nil
    }
    func setMicMuted(_ muted: Bool) async { muteCalls.append(muted) }
}

@Suite struct MeetingSessionMuteTests {
    @Test func forwardsMuteToCapableCapture() async throws {
        let capture = MutableScriptedCapture()
        let session = MeetingSession(store: MemoryMeetingStore(), capture: capture, clock: ManualClock())
        #expect(await session.setMicMuted(true) == false) // not recording yet
        try await session.start(title: "Sync")
        #expect(await session.setMicMuted(true))
        #expect(await session.micMuted)
        #expect(await session.setMicMuted(false))
        #expect(await capture.muteCalls == [true, false])
        _ = try await session.stop()
        #expect(await session.setMicMuted(true) == false)
    }

    @Test func mutedMicDoesNotTriggerTheSilenceWarning() async throws {
        let clock = ManualClock()
        let session = MeetingSession(store: MemoryMeetingStore(), capture: MutableScriptedCapture(), clock: clock)
        try await session.start(title: "Sync", sources: [.microphone])
        #expect(await session.setMicMuted(true))
        clock.advance(seconds: 60)
        let muted = await session.sourceLevels()
        #expect(muted.first?.silentSeconds == 0)
        #expect(muted.first?.looksDigitallySilent == false)
        #expect(await session.setMicMuted(false))
        clock.advance(seconds: 5)
        let unmuted = await session.sourceLevels()
        #expect(unmuted.first.map { abs($0.silentSeconds - 5) < 0.01 } == true)
        _ = try await session.stop()
    }

    @Test func captureWithoutMuteOrMicSourceReportsUnsupported() async throws {
        let plain = MeetingSession(store: MemoryMeetingStore(), capture: ScriptedMeetingCapture(events: []), clock: ManualClock())
        try await plain.start(title: "Sync")
        #expect(await plain.setMicMuted(true) == false)
        _ = try await plain.stop()

        let capture = MutableScriptedCapture()
        let systemOnly = MeetingSession(store: MemoryMeetingStore(), capture: capture, clock: ManualClock())
        try await systemOnly.start(title: "Sync", sources: [.systemAudio])
        #expect(await systemOnly.setMicMuted(true) == false)
        #expect(await capture.muteCalls.isEmpty)
        _ = try await systemOnly.stop()
    }
}
