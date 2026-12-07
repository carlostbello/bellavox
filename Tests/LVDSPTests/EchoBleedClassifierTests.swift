import Foundation
import Testing
import LVDSP

/// Deterministic synthetic signals for the echo classifier.
enum EchoSignals {
    static let rate = 16_000

    /// Uniform pseudo-noise in [-1, 1] (LCG, reproducible).
    static func noise(count: Int, seed: UInt64) -> [Float] {
        var s = seed
        return (0..<count).map { _ in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: s >> 11) % 2_000_001) / 1_000_000 - 1
        }
    }

    /// Speech-like signal: noise under a syllable envelope `floor + (1 - floor) * cos²`, active
    /// only inside `bursts` (seconds), silent (exact zeros) elsewhere.
    static func speech(seconds: Double, bursts: [ClosedRange<Double>], amplitude: Float, syllableHz: Double, envelopeFloor: Float, seed: UInt64) -> [Float] {
        let count = Int(seconds * Double(rate))
        let carrier = noise(count: count, seed: seed)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / Double(rate)
            guard bursts.contains(where: { $0.contains(t) }) else { continue }
            let c = Float(cos(Double.pi * syllableHz * t))
            let envelope = envelopeFloor + (1 - envelopeFloor) * c * c
            out[i] = amplitude * envelope * carrier[i]
        }
        return out
    }

    /// Room bleed: delay, gain and a feedback-comb reverberation tail.
    static func bleed(of system: [Float], delaySamples: Int, gain: Float, combGain: Float = 0, combDelay: Int = 160) -> [Float] {
        var out = [Float](repeating: 0, count: system.count)
        for i in 0..<system.count {
            let src = i - delaySamples
            var y: Float = src >= 0 ? gain * system[src] : 0
            if combGain > 0, i - combDelay >= 0 { y += combGain * out[i - combDelay] }
            out[i] = y
        }
        return out
    }

    static func add(_ a: [Float], _ b: [Float]) -> [Float] {
        precondition(a.count == b.count)
        return zip(a, b).map { $0 + $1 }
    }

    static func scaled(_ a: [Float], _ g: Float) -> [Float] { a.map { $0 * g } }
}

@Suite struct EchoFrameEnergyTests {
    @Test func sineAndSilenceLevels() {
        let sine = (0..<16_000).map { i in Float(0.5 * sin(2 * Double.pi * 1_000 * Double(i) / 16_000)) }
        let energies = EchoFrameEnergies.compute(samples: sine + [Float](repeating: 0, count: 3_200))
        #expect(energies.count == 60)
        // 0.5 amplitude sine: mean square 0.125 -> -9.03 dBFS.
        #expect(abs(energies.decibels[10] - (-9.03)) < 0.1)
        #expect(energies.decibels[55] == -100)
        #expect(energies[safe: -1] == -100)
        #expect(energies[safe: 10_000] == -100)
    }

    @Test func nonFiniteSamplesAreFloored() {
        let energies = EchoFrameEnergies.compute(samples: [Float](repeating: .nan, count: 640))
        #expect(energies.decibels == [-100, -100])
        let direct = EchoFrameEnergies(decibels: [.nan, -200, -20])
        #expect(direct.decibels == [-100, -100, -20])
    }

    @Test func jitterIsAbsorbedAndDiscontinuitiesReanchor() {
        let tone = [Float](repeating: 0.1, count: 3_200) // 200 ms, 10 frames
        // Second chunk claims to start 30 ms late: within the 40 ms tolerance -> contiguous.
        let jitter = EchoFrameEnergies.compute(chunks: [
            EchoAudioChunk(start: 0, samples: tone),
            EchoAudioChunk(start: 0.230, samples: tone),
        ])
        #expect(jitter.count == 20)
        #expect(jitter.decibels.allSatisfy { $0 > -21 })

        // 100 ms late: re-anchored, leaving five floor frames between the chunks.
        let gap = EchoFrameEnergies.compute(chunks: [
            EchoAudioChunk(start: 0.300, samples: tone),   // out of order on purpose
            EchoAudioChunk(start: 0, samples: tone),
        ])
        #expect(gap.count == 25)
        #expect(gap.decibels[10..<15].allSatisfy { $0 == -100 })
        #expect(gap.decibels[15] > -21)
    }

    @Test func percentileAndEnvelopeHelpers() {
        #expect(EchoBleedClassifier.percentile([], 0.5) == nil)
        #expect(EchoBleedClassifier.percentile([5, 1, 3, 2, 4], 0.0) == 1)
        #expect(EchoBleedClassifier.percentile([5, 1, 3, 2, 4], 0.5) == 3)
        #expect(EchoBleedClassifier.percentile([5, 1, 3, 2, 4], 1.0) == 5)

        let sys: [Float] = [-20, -100, -100, -100, -100]
        let env = EchoBleedClassifier.reverberantEnvelope(sys, tailFrames: 2, decayDBPerFrame: 1.5, floor: -100)
        #expect(env == [-20, -21.5, -23, -100, -100])
    }
}

@Suite struct EchoBleedClassifierTests {
    static let seconds = 30.0
    static let delayFrames = 3
    static let delaySamples = delayFrames * 320

    /// Far end talks 0–10 s and 20–30 s; it ends abruptly at 10 s on a syllable peak.
    static let system = EchoSignals.speech(seconds: seconds, bursts: [0...10, 20...30], amplitude: 0.3, syllableHz: 4, envelopeFloor: 0.25, seed: 1)
    /// Local talker alone 12–18 s, and double-talk over the far end 24–27 s.
    static let local = EchoSignals.speech(seconds: seconds, bursts: [12...18, 24...27], amplitude: 0.3, syllableHz: 5, envelopeFloor: 0.1, seed: 2)
    static let micNoise = EchoSignals.scaled(EchoSignals.noise(count: Int(seconds * 16_000), seed: 3), 0.0005)
    /// Delayed, attenuated, reverberant speaker bleed.
    static let roomBleed = EchoSignals.bleed(of: system, delaySamples: delaySamples, gain: 0.1, combGain: 0.8)
    static let microphone = EchoSignals.add(EchoSignals.add(roomBleed, local), micNoise)

    static func analysis(_ parameters: EchoBleedClassifier.Parameters = .default, mic: [Float] = microphone) -> EchoBleedAnalysis {
        EchoBleedAnalysis(
            microphone: .compute(samples: mic, parameters: parameters),
            system: .compute(samples: system, parameters: parameters),
            parameters: parameters
        )
    }

    @Test func estimatesAcousticLagOfPureBleed() {
        let dry = EchoSignals.add(EchoSignals.bleed(of: Self.system, delaySamples: Self.delaySamples, gain: 0.2), Self.micNoise)
        let mic = EchoFrameEnergies.compute(samples: dry).decibels
        let sys = EchoFrameEnergies.compute(samples: Self.system).decibels
        let estimate = EchoBleedClassifier.estimateLag(microphone: mic, system: sys, window: 0..<mic.count)
        #expect(estimate.lagFrames == Self.delayFrames)
        #expect(estimate.coupling > 0.9)
        #expect(estimate.activeFrames >= 25)

        // A microphone that leads the system track (negative lag) is found too.
        let leading = Array(dry[(5 * 320)...]) + [Float](repeating: 0, count: 5 * 320)
        let lead = EchoBleedClassifier.estimateLag(microphone: EchoFrameEnergies.compute(samples: leading).decibels, system: sys, window: 0..<mic.count)
        #expect(lead.lagFrames == -2)
    }

    @Test func lagSearchNeedsActiveSystemFrames() {
        let silent = [Float](repeating: -100, count: 2_000)
        let mic = [Float](repeating: -40, count: 2_000)
        #expect(EchoBleedClassifier.estimateLag(microphone: mic, system: silent, window: 0..<2_000) == .unknown)
    }

    @Test func delayedBleedAndDoubleTalkReplay() {
        let analysis = Self.analysis()
        #expect(!analysis.lagEstimates.isEmpty)
        let lag = analysis.lagEstimate(near: 250)
        #expect((Self.delayFrames - 1)...(Self.delayFrames + 2) ~= lag.lagFrames)

        // Pure bleed while the far end talks.
        let bleedA = analysis.classify(start: 2, end: 8)
        #expect(bleedA.label == .bleed)
        #expect(bleedA.reason == .explainedBySystem)
        #expect(bleedA.activeFrames > 100)
        let bleedB = analysis.classify(start: 20.5, end: 23.5)
        #expect(bleedB.label == .bleed)

        // Local talker while the far end is silent.
        let alone = analysis.classify(start: 12, end: 18)
        #expect(alone.label == .localSpeech)
        #expect(alone.reason == .localEnergy)

        // Double-talk: local speech over the far end survives.
        let doubleTalk = analysis.classify(start: 24, end: 27)
        #expect(doubleTalk.label == .localSpeech)
        #expect(doubleTalk.localFrames >= 5)
        #expect(doubleTalk.bleedGainDB < -5)
    }

    // Hex src/meeting/echo.rs: a Bluetooth-like delay and speech over a delayed copy.
    @Test func bluetoothLagIsBleedAndDoubleTalkIsLocal() {
        let far = EchoSignals.speech(seconds: 14, bursts: [1...5, 6...12], amplitude: 0.3,
                                     syllableHz: 4.2, envelopeFloor: 0.05, seed: 11)
        let echo = EchoSignals.bleed(of: far, delaySamples: 12_480, gain: 0.08)
        let local = EchoSignals.speech(seconds: 14, bursts: [7...10], amplitude: 0.28,
                                       syllableHz: 5.5, envelopeFloor: 0.1, seed: 29)
        let segments = [EchoSegment(start: 2, end: 5), EchoSegment(start: 7, end: 10)]
        let decisions = EchoBleedClassifier.classify(microphone: EchoSignals.add(echo, local), system: far, segments: segments)
        #expect(decisions[0].lagFrames == 39)
        #expect(decisions.map(\.label) == [.bleed, .localSpeech])
    }

    @Test func reverberantTailAfterRemoteSpeechIsBleed() {
        // 10.0–10.4 s: the far end just stopped; only the room's decaying tail remains.
        let withModel = Self.analysis().classify(start: 10.0, end: 10.4)
        #expect(withModel.label == .bleed)

        // Without the reverberation model the same tail looks like local energy.
        var noReverb = EchoBleedClassifier.Parameters()
        noReverb.reverbTailFrames = 0
        let withoutModel = Self.analysis(noReverb).classify(start: 10.0, end: 10.4)
        #expect(withoutModel.localFrames > withModel.localFrames)
        #expect(withoutModel.label == .localSpeech)
    }

    @Test func headphonesNeverSuppressLocalSpeech() {
        // No acoustic path: the microphone hears only the local talker, including while the far
        // end talks (24–27 s).
        let mic = EchoSignals.add(Self.local, Self.micNoise)
        let analysis = Self.analysis(mic: mic)
        let overlap = analysis.classify(start: 24, end: 27)
        #expect(overlap.label == .localSpeech)
        let alone = analysis.classify(start: 12, end: 18)
        #expect(alone.label == .localSpeech)
    }

    @Test func steadyToneGivesNoCouplingSoNothingIsSuppressed() {
        // Identical steady tones on both tracks: no envelope to align, so the model abstains.
        let tone = (0..<(16_000 * 5)).map { i in Float(0.5 * sin(2 * Double.pi * 220 * Double(i) / 16_000)) }
        let decision = EchoBleedClassifier.classify(microphone: tone, system: tone, segments: [EchoSegment(start: 0, end: 0.9)])[0]
        #expect(decision.label == .localSpeech)
        #expect(decision.reason == .lowCoupling)
        #expect(decision.coupling == 0)
    }

    @Test func noSystemActivityKeepsSegment() {
        let quietSystem = [Float](repeating: 0, count: 16_000 * 10)
        let mic = EchoSignals.speech(seconds: 10, bursts: [2...4], amplitude: 0.2, syllableHz: 5, envelopeFloor: 0.1, seed: 9)
        let decisions = EchoBleedClassifier.classify(microphone: mic, system: quietSystem, segments: [EchoSegment(start: 2, end: 4)])
        #expect(decisions.count == 1)
        #expect(decisions[0].label == .localSpeech)
        #expect(decisions[0].reason == .noSystemActivity)
    }

    @Test func outOfRangeAndDegenerateSegmentsAreKept() {
        let analysis = Self.analysis()
        #expect(analysis.classify(start: 100, end: 101).reason == .outOfRange)
        #expect(analysis.classify(start: 5, end: 5).label == .localSpeech)
        #expect(analysis.classify(start: .nan, end: 3).label == .localSpeech)
        #expect(analysis.classify(start: -2, end: -1).label == .localSpeech)
    }

    @Test func aShorterReferenceKeepsLaterLocalSpeech() {
        let shortSystem = Array(Self.system.prefix(16_000 * 12))
        let analysis = EchoBleedAnalysis(
            microphone: .compute(samples: Self.microphone),
            system: .compute(samples: shortSystem)
        )
        #expect(analysis.classify(start: 2, end: 8).label == .bleed)
        // The far end is missing after 12 s, so double-talk at 24 s is local by construction.
        #expect(analysis.classify(start: 24, end: 27).label == .localSpeech)
    }
}
