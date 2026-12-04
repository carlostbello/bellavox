import Foundation
import LVCore

/// Splits a long track into bounded ASR scheduler units so dictation is never starved by a
/// meeting finalize (plan §3 invariant 3). Each unit is at most `maxSeconds`; a unit that must be
/// cut ends at the quietest 100 ms frame inside its last `searchSeconds`, so cuts land in pauses
/// rather than mid-word. Units are contiguous and cover every sample exactly once.
public enum ASRUnitPlanner {
    public static func units(samples: [Float], maxSeconds: Double = 30, searchSeconds: Double = 5, sampleRate: Double = CanonicalAudio.sampleRate) -> [Range<Int>] {
        let count = samples.count
        guard count > 0 else { return [] }
        let maxLen = max(1, Int(maxSeconds * sampleRate))
        let search = min(max(1, Int(searchSeconds * sampleRate)), maxLen / 2)
        let frame = max(1, Int(0.1 * sampleRate))
        var result: [Range<Int>] = []
        var start = 0
        while start < count {
            let hardEnd = start + maxLen
            if hardEnd >= count {
                result.append(start..<count)
                break
            }
            let cut = quietestFrameStart(samples, from: hardEnd - search, to: hardEnd, frame: frame)
            let end = max(cut, start + 1)
            result.append(start..<end)
            start = end
        }
        return result
    }

    /// Splits one unit in two at the quietest 100 ms frame whose centre lies in its middle half,
    /// for a retry with differently cut audio. The two ranges are contiguous and cover every
    /// sample. Returns `[]` when the input is too short to split (under four frames).
    public static func split(samples: [Float], sampleRate: Double = CanonicalAudio.sampleRate) -> [Range<Int>] {
        let count = samples.count
        let frame = max(1, Int(0.1 * sampleRate))
        guard count >= 4 * frame else { return [] }
        let cut = quietestFrameStart(samples, from: count / 4 - frame / 2, to: count * 3 / 4 + frame / 2, frame: frame)
        guard cut > 0, cut < count else { return [] }
        return [0..<cut, cut..<count]
    }

    /// Start index of the lowest-energy `frame`-long window whose start lies in `[from, to - frame]`.
    static func quietestFrameStart(_ samples: [Float], from: Int, to: Int, frame: Int) -> Int {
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
