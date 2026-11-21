import Foundation
import LVCore

/// Converts independent per-slot probabilities into speaker turns.
///
/// Per slot: hysteresis (activate at `p >= onset`, deactivate at `p < offset`), then bridge inactive
/// gaps `<= minGapSeconds`, then drop active islands `< minTurnSeconds`. Slots are independent, so
/// overlapping speech yields overlapping turns. Times are half-open `[start, end)` on the frame grid.
/// `SpeakerTurn.speaker` is the 0-based model slot.
public enum TurnBuilder {
    /// Small tolerance so that, e.g., 2 x 0.08 s compares equal to 0.16 s.
    static let epsilon = 1e-9

    public static func build(probabilities: [[Float]], framePeriod: Double, options: DiarizationOptions) -> [SpeakerTurn] {
        guard framePeriod > 0, !probabilities.isEmpty else { return [] }
        let slots = probabilities.map(\.count).max() ?? 0
        var turns: [SpeakerTurn] = []
        for slot in 0..<slots {
            let column = probabilities.map { slot < $0.count ? $0[slot] : 0 }
            for range in activeRanges(column, framePeriod: framePeriod, options: options) {
                var sum: Float = 0
                for f in range { sum += column[f] }
                let mean = range.isEmpty ? 0 : sum / Float(range.count)
                turns.append(SpeakerTurn(speaker: slot,
                                         start: Double(range.lowerBound) * framePeriod,
                                         end: Double(range.upperBound) * framePeriod,
                                         meanProbability: mean))
            }
        }
        turns.sort { a, b in
            if a.start != b.start { return a.start < b.start }
            return a.speaker < b.speaker
        }
        return turns
    }

    /// Active frame ranges for one slot after hysteresis, bridging and island removal.
    public static func activeRanges(_ column: [Float], framePeriod: Double, options: DiarizationOptions) -> [Range<Int>] {
        var raw: [Range<Int>] = []
        var active = false
        var start = 0
        for (f, p) in column.enumerated() {
            if !active {
                if p >= options.onsetThreshold {
                    active = true
                    start = f
                }
            } else if p < options.offsetThreshold {
                raw.append(start..<f)
                active = false
            }
        }
        if active { raw.append(start..<column.count) }

        var bridged: [Range<Int>] = []
        for r in raw {
            if let last = bridged.last,
               Double(r.lowerBound - last.upperBound) * framePeriod <= options.minGapSeconds + epsilon {
                bridged[bridged.count - 1] = last.lowerBound..<r.upperBound
            } else {
                bridged.append(r)
            }
        }
        return bridged.filter { Double($0.count) * framePeriod >= options.minTurnSeconds - epsilon }
    }
}
