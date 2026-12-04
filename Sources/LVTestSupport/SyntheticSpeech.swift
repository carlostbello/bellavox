import Foundation
import LVCore

/// Deterministic, fully synthetic "speech-like" audio for long-meeting stress tests. It is not
/// speech and carries no words: voiced syllables are a wavetable of harmonics shaped by two
/// vowel-like formants, gliding pitch, raised-cosine envelopes, syllable and word gaps and
/// longer pauses between utterances, over an optional noise floor. Generation is one table
/// lookup per sample, so a 30-minute track is cheap even in debug builds.
public enum SyntheticSpeech {
    public struct Talker: Sendable, Equatable {
        /// Mean fundamental frequency in Hz.
        public var f0: Double
        public var amplitude: Float
        public var seed: UInt64
        public init(f0: Double, amplitude: Float = 0.25, seed: UInt64) {
            self.f0 = f0
            self.amplitude = amplitude
            self.seed = seed
        }
        public static let low = Talker(f0: 110, seed: 1)
        public static let mid = Talker(f0: 165, seed: 2)
        public static let high = Talker(f0: 220, seed: 3)
    }

    private static let tableSize = 2_048
    /// (F1, F2) pairs roughly like /a/, /i/, /u/, /e/, /o/.
    private static let vowels: [(Double, Double)] = [(750, 1_200), (300, 2_300), (320, 800), (500, 1_900), (500, 900)]

    /// Single-period wavetables, one per vowel, for a talker with fundamental `f0`.
    private static func tables(f0: Double, sampleRate: Double) -> [[Float]] {
        vowels.map { formants in
            let harmonics = max(1, Int(min(4_000, sampleRate / 2 - 200) / f0))
            var table = [Float](repeating: 0, count: tableSize)
            var peak: Float = 0
            for i in 0..<tableSize {
                let phase = 2 * Double.pi * Double(i) / Double(tableSize)
                var value = 0.0
                for k in 1...harmonics {
                    let frequency = Double(k) * f0
                    let w1 = exp(-pow((frequency - formants.0) / 120, 2))
                    let w2 = 0.7 * exp(-pow((frequency - formants.1) / 180, 2))
                    let weight = (0.15 + w1 + w2) / Double(k).squareRoot()
                    value += weight * sin(Double(k) * phase)
                }
                table[i] = Float(value)
                peak = max(peak, abs(table[i]))
            }
            return peak > 0 ? table.map { $0 / peak } : table
        }
    }

    private struct LCG {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        mutating func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * next() }
    }

    /// One talker speaking utterances (1–8 s) separated by pauses (0.3–2 s), filling `seconds`.
    public static func monologue(_ talker: Talker, seconds: Double, noiseFloor: Float = 0.002, sampleRate: Double = CanonicalAudio.sampleRate) -> [Float] {
        let count = Int(seconds * sampleRate)
        var out = [Float](repeating: 0, count: count)
        render(talker, into: &out, activity: [0..<count], noiseFloor: noiseFloor, sampleRate: sampleRate)
        return out
    }

    /// A conversation: each turn (2–20 s) goes to one of `talkers` in a deterministic random
    /// order; between turns there is 0.2–1.5 s of floor noise. Returns one buffer per talker
    /// (each silent outside its own turns, apart from the floor) so tracks can be built from
    /// any mix, plus the combined signal.
    public static func conversation(_ talkers: [Talker], seconds: Double, seed: UInt64 = 7, noiseFloor: Float = 0.002, sampleRate: Double = CanonicalAudio.sampleRate) -> (perTalker: [[Float]], mix: [Float]) {
        let count = Int(seconds * sampleRate)
        var rng = LCG(state: seed)
        var turns = [[Range<Int>]](repeating: [], count: talkers.count)
        var cursor = 0
        while cursor < count {
            let who = Int(rng.next() * Double(talkers.count)) % max(1, talkers.count)
            let length = Int(rng.range(2, 20) * sampleRate)
            let end = min(count, cursor + length)
            turns[who].append(cursor..<end)
            cursor = end + Int(rng.range(0.2, 1.5) * sampleRate)
        }
        var per: [[Float]] = []
        var mix = [Float](repeating: 0, count: count)
        for (index, talker) in talkers.enumerated() {
            var buffer = [Float](repeating: 0, count: count)
            render(talker, into: &buffer, activity: turns[index], noiseFloor: 0, sampleRate: sampleRate)
            for i in 0..<count { mix[i] += buffer[i] }
            per.append(buffer)
        }
        if noiseFloor > 0 { addNoise(&mix, amplitude: noiseFloor, seed: seed ^ 0x5eed) }
        return (per, mix)
    }

    /// Adds deterministic uniform noise in `[-amplitude, amplitude]`.
    public static func addNoise(_ samples: inout [Float], amplitude: Float, seed: UInt64) {
        var s = seed
        for i in samples.indices {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            samples[i] += amplitude * (Float(s >> 40) / Float(1 << 24) * 2 - 1)
        }
    }

    private static func render(_ talker: Talker, into out: inout [Float], activity: [Range<Int>], noiseFloor: Float, sampleRate: Double) {
        let tables = tables(f0: talker.f0, sampleRate: sampleRate)
        var rng = LCG(state: talker.seed &* 0x9E3779B97F4A7C15 &+ 1)
        let size = Double(tableSize)
        for span in activity {
            var t = span.lowerBound
            while t < span.upperBound {
                // One utterance of words; each word 1–4 syllables.
                let utteranceEnd = min(span.upperBound, t + Int(rng.range(1, 8) * sampleRate))
                while t < utteranceEnd {
                    let syllables = 1 + Int(rng.next() * 4)
                    for _ in 0..<syllables where t < utteranceEnd {
                        let length = min(utteranceEnd - t, Int(rng.range(0.12, 0.32) * sampleRate))
                        let table = tables[Int(rng.next() * Double(tables.count)) % tables.count]
                        let startF0 = talker.f0 * rng.range(0.85, 1.15)
                        let endF0 = talker.f0 * rng.range(0.85, 1.15)
                        let gain = talker.amplitude * Float(rng.range(0.6, 1.0))
                        var phase = rng.next() * size
                        for i in 0..<length {
                            let x = Double(i) / Double(max(1, length - 1))
                            let f0 = startF0 + (endF0 - startF0) * x
                            phase += f0 / sampleRate * size
                            if phase >= size { phase -= size }
                            let envelope = Float(0.5 - 0.5 * cos(2 * Double.pi * x))
                            out[t + i] += gain * envelope * table[Int(phase) & (tableSize - 1)]
                        }
                        t += length + Int(rng.range(0.03, 0.08) * sampleRate)
                    }
                    t += Int(rng.range(0.08, 0.25) * sampleRate)
                }
                t = utteranceEnd + Int(rng.range(0.3, 2.0) * sampleRate)
            }
        }
        if noiseFloor > 0 { addNoise(&out, amplitude: noiseFloor, seed: talker.seed ^ 0xF100) }
    }
}
