import Foundation
import LVCore

/// Chooses a different cut for an offline decoder-limit retry.
enum ASRUnitPlanner {
    /// Splits one unit in two at the quietest 100 ms frame whose centre lies in its middle half,
    /// for a retry with differently cut audio. The two ranges are contiguous and cover every
    /// sample. Returns `[]` when the input is too short to split (under four frames).
    static func split(samples: [Float], sampleRate: Double = CanonicalAudio.sampleRate) -> [Range<Int>] {
        let count = samples.count
        let frame = max(1, Int(0.1 * sampleRate))
        guard count >= 4 * frame else { return [] }
        let cut = quietestFrameStart(samples, from: count / 4 - frame / 2, to: count * 3 / 4 + frame / 2, frame: frame)
        guard cut > 0, cut < count else { return [] }
        return [0..<cut, cut..<count]
    }

    /// Start index of the lowest-energy `frame`-long window whose start lies in `[from, to - frame]`.
    private static func quietestFrameStart(_ samples: [Float], from: Int, to: Int, frame: Int) -> Int {
        let lo = max(0, from)
        let hi = min(samples.count, to)
        guard hi - lo > frame else { return hi }
        var best = hi
        var bestEnergy = Float.greatestFiniteMagnitude
        var index = lo
        while index + frame <= hi {
            var energy: Float = 0
            for i in index..<(index + frame) { energy += samples[i] * samples[i] }
            if energy < bestEnergy {
                bestEnergy = energy
                best = index + frame / 2
            }
            index += frame / 2
        }
        return best
    }
}
