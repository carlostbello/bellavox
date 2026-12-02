import Foundation
import LVCore

/// Word-to-speaker attribution over one diarized track (Astra §"Speaker turns and word alignment").
///
/// For a word interval W and slot s:
/// - mean activity = integral of the piecewise-constant frame probability over W, divided by |W|;
/// - coverage = |W ∩ turns(s)| / |W|.
/// Policy: label `.overlap` only when different slots are simultaneously active over >= 30 % of W.
/// A word divided between sequential turns with comparable coverage stays `.unknown`. Otherwise
/// the slot with the highest mean wins when its
/// coverage >= 50 %, mean >= 0.5 and its mean exceeds the runner-up by >= 0.15. Anything else is
/// `.unknown(source)`. Slots map to `SpeakerKey(source:, slot: s + 1)`.
/// These scores are not calibrated confidences.
public enum SpeakerAligner {
    public struct Thresholds: Sendable, Equatable {
        public var minCoverage: Double
        public var minMeanProbability: Double
        public var minMargin: Double
        public var overlapCoverage: Double
        public init(minCoverage: Double = 0.5, minMeanProbability: Double = 0.5, minMargin: Double = 0.15,
                    overlapCoverage: Double = 0.3) {
            self.minCoverage = minCoverage
            self.minMeanProbability = minMeanProbability
            self.minMargin = minMargin
            self.overlapCoverage = overlapCoverage
        }
    }

    public struct SlotScore: Sendable, Equatable {
        /// 0-based model slot.
        public let slot: Int
        public let meanProbability: Double
        public let coverage: Double
        public init(slot: Int, meanProbability: Double, coverage: Double) {
            self.slot = slot
            self.meanProbability = meanProbability
            self.coverage = coverage
        }
    }

    /// Duration used for zero-length words so they still sample the frame they fall in.
    static let minimumWordDuration = 1e-3

    /// One attribution per word, in input order.
    public static func attribute(words: [TimedWord], diarization: DiarizationResult, source: CaptureSourceID) -> [Attribution] {
        attribute(words: words, diarization: diarization, source: source, thresholds: Thresholds())
    }

    public static func attribute(words: [TimedWord], diarization: DiarizationResult, source: CaptureSourceID,
                                 thresholds: Thresholds) -> [Attribution] {
        // Slot count, sorted turns and their running max end are computed once per track, so
        // each word costs O(log turns + overlapping turns) instead of a scan of every turn.
        let index = Index(diarization)
        return words.map { word in
            let scores = index.scores(start: word.start, end: word.end)
            let candidates = scores.filter { $0.coverage >= thresholds.overlapCoverage }
            if candidates.count >= 2 {
                let slots = index.concurrentSlots(
                    among: Set(candidates.map(\.slot)), start: word.start, end: word.end,
                    minimumCoverage: thresholds.overlapCoverage
                )
                if slots.count >= 2 {
                    return .overlap(slots.sorted().map { SpeakerKey(source: source, slot: $0 + 1) })
                }
                return .unknown(source)
            }
            return decide(scores, source: source, thresholds: thresholds)
        }
    }

    /// Per-slot scores for the interval `[start, end)` in seconds relative to the diarized span.
    public static func scores(start: Double, end: Double, diarization: DiarizationResult) -> [SlotScore] {
        Index(diarization).scores(start: start, end: end)
    }

    /// Per-track lookup structure: slot count plus turns sorted by start with a prefix maximum of
    /// their ends, so the turns that can intersect a word are found by two binary searches.
    struct Index {
        let diarization: DiarizationResult
        let slots: Int
        /// Valid turns (speaker in `0..<slots`) sorted by start.
        let turns: [SpeakerTurn]
        /// `maxEnd[i]` = max end of `turns[0...i]` (non-decreasing).
        let maxEnd: [Double]

        init(_ diarization: DiarizationResult) {
            self.diarization = diarization
            let slotsFromFrames = diarization.frameProbabilities.map(\.count).max() ?? 0
            let slotsFromTurns = (diarization.turns.map(\.speaker).max() ?? -1) + 1
            let slots = max(slotsFromFrames, slotsFromTurns)
            self.slots = slots
            let sorted = diarization.turns
                .filter { $0.speaker >= 0 && $0.speaker < slots && $0.end > $0.start }
                .sorted { $0.start < $1.start }
            turns = sorted
            var running = -Double.infinity
            maxEnd = sorted.map { turn in
                running = max(running, turn.end)
                return running
            }
        }

        func scores(start: Double, end: Double) -> [SlotScore] {
            guard slots > 0, start.isFinite, end.isFinite, start >= 0 else { return [] }
            let wordStart = start
            let wordEnd = end > start ? end : start + minimumWordDuration
            let duration = wordEnd - wordStart

            var integrals = [Double](repeating: 0, count: slots)
            let period = diarization.framePeriod
            let frameCount = diarization.frameProbabilities.count
            if period > 0, frameCount > 0 {
                let first = max(0, Int((wordStart / period).rounded(.down)))
                let last = min(frameCount - 1, Int((wordEnd / period).rounded(.up)))
                if first <= last {
                    for f in first...last {
                        let overlap = intersection(wordStart, wordEnd, Double(f) * period, Double(f + 1) * period)
                        guard overlap > 0 else { continue }
                        let row = diarization.frameProbabilities[f]
                        for s in 0..<min(slots, row.count) {
                            integrals[s] += Double(row[s]) * overlap
                        }
                    }
                }
            }

            var covered = [Double](repeating: 0, count: slots)
            // Turns before `lo` all end at or before the word starts; turns from `hi` on start at
            // or after it ends. Only `lo..<hi` can intersect.
            for turn in intersectingTurns(start: wordStart, end: wordEnd) {
                covered[turn.speaker] += intersection(wordStart, wordEnd, turn.start, turn.end)
            }

            return (0..<slots).map { s in
                SlotScore(slot: s, meanProbability: integrals[s] / duration, coverage: min(1, covered[s] / duration))
            }
        }

        private func intersectingTurns(start: Double, end: Double) -> ArraySlice<SpeakerTurn> {
            let lo = Self.firstIndex(in: maxEnd) { $0 > start }
            let hi = Self.firstIndex(in: turns) { $0.start >= end }
            return turns[min(lo, hi)..<hi]
        }

        func concurrentSlots(among candidates: Set<Int>, start: Double, end: Double, minimumCoverage: Double) -> Set<Int> {
            let wordEnd = end > start ? end : start + minimumWordDuration
            let required = (wordEnd - start) * minimumCoverage
            let relevant = intersectingTurns(start: start, end: wordEnd).filter { candidates.contains($0.speaker) }
            var concurrent: Set<Int> = []
            for (i, left) in relevant.enumerated() {
                for right in relevant.dropFirst(i + 1) {
                    if right.start >= left.end { break }
                    guard left.speaker != right.speaker else { continue }
                    let shared = intersection(start, wordEnd, max(left.start, right.start), min(left.end, right.end))
                    if shared > 0, shared >= required {
                        concurrent.insert(left.speaker)
                        concurrent.insert(right.speaker)
                    }
                }
            }
            return concurrent
        }

        /// First index whose element satisfies the monotone `predicate` (false...false true...true).
        static func firstIndex<T>(in array: [T], where predicate: (T) -> Bool) -> Int {
            var low = 0
            var high = array.count
            while low < high {
                let mid = (low + high) / 2
                if predicate(array[mid]) { high = mid } else { low = mid + 1 }
            }
            return low
        }
    }

    static func decide(_ scores: [SlotScore], source: CaptureSourceID, thresholds: Thresholds) -> Attribution {
        guard !scores.isEmpty else { return .unknown(source) }
        let ranked = scores.sorted { a, b in
            if a.meanProbability != b.meanProbability { return a.meanProbability > b.meanProbability }
            return a.slot < b.slot
        }
        let best = ranked[0]
        let runnerUp = ranked.count > 1 ? ranked[1].meanProbability : 0
        if best.coverage >= thresholds.minCoverage,
           best.meanProbability >= thresholds.minMeanProbability,
           best.meanProbability - runnerUp >= thresholds.minMargin {
            return .speaker(SpeakerKey(source: source, slot: best.slot + 1))
        }
        return .unknown(source)
    }

    static func intersection(_ a0: Double, _ a1: Double, _ b0: Double, _ b1: Double) -> Double {
        max(0, min(a1, b1) - max(a0, b0))
    }

    /// Renumbers model slots so that slot 0 is the first to start a turn, slot 1 the next, and so on.
    /// Turns and frame-probability columns are permuted together; unused slots keep their relative order
    /// after the used ones.
    public static func renumberByFirstAppearance(_ result: DiarizationResult) -> DiarizationResult {
        let width = max(result.frameProbabilities.map(\.count).max() ?? 0, (result.turns.map(\.speaker).max() ?? -1) + 1)
        guard width > 0 else { return result }
        var order: [Int] = []
        let chronological = result.turns.sorted { ($0.start, $0.speaker) < ($1.start, $1.speaker) }
        for turn in chronological where turn.speaker >= 0 && turn.speaker < width && !order.contains(turn.speaker) {
            order.append(turn.speaker)
        }
        for s in 0..<width where !order.contains(s) { order.append(s) }
        var newIndex = [Int](repeating: 0, count: width)
        for (new, old) in order.enumerated() { newIndex[old] = new }

        let turns = result.turns.map { t in
            SpeakerTurn(speaker: t.speaker >= 0 && t.speaker < width ? newIndex[t.speaker] : t.speaker,
                        start: t.start, end: t.end, meanProbability: t.meanProbability)
        }
        let frames = result.frameProbabilities.map { row -> [Float] in
            var out = [Float](repeating: 0, count: row.count)
            for (old, value) in row.enumerated() {
                let new = newIndex[old]
                if new < out.count { out[new] = value }
            }
            return out
        }
        return DiarizationResult(turns: turns, frameProbabilities: frames, framePeriod: result.framePeriod,
                                 speakerCount: result.speakerCount, saturated: result.saturated)
    }
}
