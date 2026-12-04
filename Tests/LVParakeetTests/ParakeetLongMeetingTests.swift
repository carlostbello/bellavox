import Foundation
import LVCore
import LVParakeet
import LVTestSupport
import Testing

/// Real Core ML Parakeet on fully synthetic audio shaped like a long meeting finalize: every
/// `ASRUnitPlanner` unit is ≤ 30 s and decoded with `allowLongForm: true`. Skips unless
/// `LV_MODELS_DIR` is set. No real recordings are used.
@Suite("Parakeet long-meeting units (synthetic)", .serialized)
struct ParakeetLongMeetingTests {
    static let sampleRate = 16_000

    static func transcribe(_ engine: ParakeetEngine, _ samples: [Float]) throws -> ASRResult {
        try engine.transcribe(AudioSpan(samples: samples, start: HostTime(nanos: 0)), options: ASROptions(allowLongForm: true), isCancelled: { false })
    }

    /// Unit lengths at every window-plan edge: below / at / above one 80 ms frame (the shortest
    /// trailing unit the planner can emit is ~801 samples), the single-window limit (14.4 s),
    /// the model input (15 s), ownership multiples plus one sample, and the 30 s unit maximum.
    static let edgeLengths: [Int] = [
        801, 1_279, 1_280, 1_281, 1_600, 2_559, 2_560, 2_561, 4_000, 8_000, 16_000,
        25_600, 25_601, 230_399, 230_400, 230_401, 231_680, 239_999, 240_000, 240_001,
        179_200 + 25_600 + 1, 358_400, 358_401, 358_400 + 1_280, 383_999, 384_000, 409_600, 409_601,
        479_999, 480_000,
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

    /// One whole synthetic 28 min 42 s track, cut into ≤ 30 s units by the same rule as
    /// `ASRUnitPlanner.units` (quietest 100 ms frame in the last 5 s), every unit decoded.
    ///
    /// On this host the real export hits `decodeLimitExceeded` on one unit (a zero-duration
    /// symbol loop on one encoder frame near the end of its last window), which used to fail a
    /// whole meeting finalize. The test applies `MeetingFinalizer`'s recovery rule (split at the
    /// quietest frame in the middle half, recurse, skip pieces ≤ 4 s) and requires that only
    /// that typed error ever occurs and that recovery leaves at most a few seconds untranscribed.
    /// Opt-in (`LV_LONG_TESTS=1`): about 30 s of model time.
    @Test(.enabled(if: IntegrationEnvironment.hasModels && ProcessInfo.processInfo.environment["LV_LONG_TESTS"] != nil))
    func everyUnitOfA28Minute42SecondSyntheticTrackDecodesOrRecoversBySplitting() throws {
        let engine = try IntegrationEnvironment.loadedEngine()
        let track = SyntheticSpeech.conversation([.low, .high], seconds: 28 * 60 + 42, seed: 11).mix
        let sr = Self.sampleRate
        let frame = sr / 10

        func quietest(_ from: Int, _ to: Int) -> Int {
            var best = to, bestEnergy = Float.greatestFiniteMagnitude
            var index = from
            while index + frame <= to {
                var energy: Float = 0
                for i in index..<(index + frame) { energy += track[i] * track[i] }
                if energy < bestEnergy { bestEnergy = energy; best = index + frame / 2 }
                index += frame / 2
            }
            return best
        }

        var unexpected: [String] = []
        var budgetFailures: [Int] = []
        var skippedSamples = 0
        func decode(_ range: Range<Int>) {
            do {
                _ = try Self.transcribe(engine, Array(track[range]))
            } catch InferenceError.decodeLimitExceeded {
                budgetFailures.append(range.lowerBound / sr)
                let n = range.count
                guard n > 4 * sr else { skippedSamples += n; return }
                let cut = quietest(range.lowerBound + n / 4 - frame / 2, range.lowerBound + n * 3 / 4 + frame / 2)
                decode(range.lowerBound..<cut)
                decode(cut..<range.upperBound)
            } catch {
                unexpected.append("\(range.lowerBound / sr)s: \(error)")
            }
        }

        var start = 0
        var units = 0
        let maxLen = 30 * sr, search = 5 * sr
        while start < track.count {
            let end = start + maxLen >= track.count ? track.count : max(quietest(start + maxLen - search, start + maxLen), start + 1)
            decode(start..<end)
            units += 1
            start = end
        }
        print("parakeet 28m42s: \(units) units, decoder-limit failures at \(budgetFailures) s, skipped \(Double(skippedSamples) / Double(sr)) s")
        #expect(unexpected.isEmpty, "\(unexpected)")
        #expect(skippedSamples <= 8 * sr)
    }
}
