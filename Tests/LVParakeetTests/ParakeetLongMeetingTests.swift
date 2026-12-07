import Foundation
import LVCore
import LVMeetings
import LVParakeet
import LVStorage
import LVTestSupport
import Testing

/// Real Core ML Parakeet on synthetic decoder stress inputs and a long offline meeting.
/// Skips unless `LV_MODELS_DIR` is set.
@Suite("Parakeet long-meeting units (synthetic)", .serialized)
struct ParakeetLongMeetingTests {
    static let sampleRate = 16_000

    static func transcribe(_ engine: ParakeetEngine, _ samples: [Float]) throws -> ASRResult {
        try engine.transcribe(AudioSpan(samples: samples, start: HostTime(nanos: 0)), options: ASROptions(allowLongForm: true), isCancelled: { false })
    }

    /// Short clips and lengths around the 15 s model window, overlaps and the old 30 s planner.
    static let edgeLengths: [Int] = [
        801, 1_279, 1_280, 1_281, 1_600, 2_559, 2_560, 2_561, 4_000, 8_000, 16_000,
        25_600, 25_601, 230_399, 230_400, 230_401, 231_680, 239_999, 240_000, 240_001,
        358_400, 358_401, 383_999, 384_000, 409_600, 409_601, 469_760, 469_761, 479_999, 480_000,
    ]

    @Test(.enabled(if: IntegrationEnvironment.hasModels))
    func everyWindowPlanEdgeLengthDecodesWithoutThrowing() throws {
        let engine = try IntegrationEnvironment.loadedEngine()
        let speech = SyntheticSpeech.conversation([.low, .high], seconds: 31, seed: 21).mix
        let noise = Signals.noise(seconds: 31, amplitude: 0.1)
        var failures: [String] = []
        for length in Self.edgeLengths {
            for (name, signal) in [("speech", speech), ("noise", noise)] {
                // The tail of the signal, so short units are non-silent.
                let samples = Array(signal[(signal.count - length)...])
                do {
                    _ = try Self.transcribe(engine, samples)
                } catch {
                    failures.append("\(name) \(length): \(error)")
                }
            }
        }
        #expect(failures.isEmpty, "\(failures)")
    }

    /// Dense, adversarial synthetic content in full 30 s units: white noise at several levels,
    /// clicks, a chirp, clipped square waves, speech-like babble of three overlapping talkers
    /// and near-full-scale speech-like audio. Records any decoder budget failure.
    @Test(.enabled(if: IntegrationEnvironment.hasModels))
    func denseSyntheticThirtySecondUnitsStayWithinTheDecoderBudget() throws {
        let engine = try IntegrationEnvironment.loadedEngine()
        let n = 30 * Self.sampleRate
        var signals: [(String, [Float])] = []
        for amplitude: Float in [0.02, 0.3, 0.9] {
            signals.append(("noise \(amplitude)", Signals.noise(seconds: 30, amplitude: amplitude, seed: UInt64(amplitude * 1000))))
        }
        signals.append(("clicks", (0..<n).map { $0 % 400 == 0 ? 0.9 : 0 }))
        signals.append(("chirp", (0..<n).map { i in
            let t = Double(i) / Double(Self.sampleRate)
            return 0.5 * Float(sin(2 * Double.pi * (100 * t + 120 * t * t)))
        }))
        signals.append(("square", (0..<n).map { ($0 / 20) % 2 == 0 ? 0.95 : -0.95 }))
        let babble = SyntheticSpeech.conversation([.low, .mid, .high], seconds: 30, seed: 4).perTalker
        signals.append(("babble", (0..<n).map { i in babble[0][i] + babble[1][i] + babble[2][i] }))
        signals.append(("loud speech", SyntheticSpeech.monologue(SyntheticSpeech.Talker(f0: 140, amplitude: 0.95, seed: 9), seconds: 30)))
        var failures: [String] = []
        for (name, samples) in signals {
            do {
                let result = try Self.transcribe(engine, samples)
                print("parakeet \(name): \(result.tokens.count) tokens")
            } catch {
                failures.append("\(name): \(error)")
            }
        }
        #expect(failures.isEmpty, "\(failures)")
    }

    /// Exercises the production offline path, including CAF reads, meeting seams and
    /// decoder-limit recovery. Opt-in with LV_LONG_TESTS=1.
    @Test(.enabled(if: IntegrationEnvironment.hasModels && ProcessInfo.processInfo.environment["LV_LONG_TESTS"] == "1"))
    func everyUnitOfA28Minute42SecondSyntheticTrackDecodesOrRecoversBySplitting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileMeetingStore(paths: AppPaths(root: root))
        let origin = HostTime(nanos: 0)
        let header = MeetingHeader(title: "Synthetic long meeting", origin: origin, sources: [.microphone], endedAt: Date())
        try await store.create(header)
        let writer = try await store.trackWriter(header.id, source: .microphone, origin: origin)
        let track = SyntheticSpeech.conversation([.low, .high], seconds: 28 * 60 + 42, seed: 11).mix
        try await writer.append(PCMChunk(samples: track, start: origin))
        _ = try await writer.close()

        let scheduler = LongMeetingScheduler()
        let clock = ContinuousClock()
        let start = clock.now
        let transcript = try await MeetingFinalizer(scheduler: scheduler, store: store).finalize(header.id)
        let spans = await scheduler.spans
        print("parakeet 28m42s offline: \(spans.count) calls, decoder limits at \(await scheduler.budgetFailures)s, \(clock.now - start)")
        #expect(spans.count >= 120)
        #expect(spans.allSatisfy { $0.count <= 16 * Self.sampleRate })
        #expect(spans.first?.lowerBound == 0)
        #expect(spans.map(\.upperBound).max() == track.count)
        #expect(await store.currentRunID(header.id) == transcript.runID)
    }
}

private actor LongMeetingScheduler: InferenceScheduling {
    private var engine: ParakeetEngine?
    private(set) var spans: [Range<Int>] = []
    private(set) var budgetFailures: [Int] = []

    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        let engine = try self.engine ?? IntegrationEnvironment.loadedEngine()
        self.engine = engine
        let start = Int((audio.start.seconds(since: HostTime(nanos: 0)) * CanonicalAudio.sampleRate).rounded())
        spans.append(start..<(start + audio.samples.count))
        do {
            return try engine.transcribe(audio, options: options, isCancelled: { Task.isCancelled })
        } catch let error as InferenceError {
            if case .decodeLimitExceeded = error { budgetFailures.append(start / CanonicalAudio.sampleRateInt) }
            throw error
        }
    }

    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        Issue.record("The microphone track does not use diarization")
        return DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)
    }

    func cancel(_ job: JobID) async {}
    func prewarm(_ kinds: Set<ModelKind>) async {}
    nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> { AsyncStream { $0.finish() } }
    func shutdown() async { engine?.unload(); engine = nil }
}
