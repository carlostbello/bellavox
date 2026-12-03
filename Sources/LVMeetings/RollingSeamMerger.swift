import Foundation
import LVCore

/// Words decoded from one rolling ASR window, in absolute meeting seconds, plus the window's
/// ownership interval `[ownStart, ownEnd)` in the same time base.
public struct RollingSeamWindow: Sendable, Equatable {
    public let ownStart: Double
    public let ownEnd: Double
    public let words: [TimedWord]

    public init(ownStart: Double, ownEnd: Double, words: [TimedWord]) {
        self.ownStart = ownStart
        self.ownEnd = ownEnd
        self.words = words
    }
}

/// Merges overlapping rolling-window hypotheses into one word sequence and splits it into
/// settled sentences and an unsettled tail. Pure value; no clock, no I/O.
///
/// Same semantics as `LVParakeet.SeamMerger`, but directly on `TimedWord` (meeting time) so
/// `LVMeetings` does not depend on the engine module:
///
/// 1. Ownership: a word belongs to the window whose `[ownStart, ownEnd)` contains its midpoint
///    (the first window owns everything before its end, the last everything after its start).
/// 2. Seams: near each boundary, words of the two neighbouring windows with equal normalized text
///    whose starts differ by at most `tolerance` (640 ms) and whose midpoints lie within
///    `seamRadius` (2.24 s) of the boundary are matched one-to-one (mutual nearest, monotonic).
///    A matched pair is one acoustic word and is kept once, from the window owning the pair's
///    mean midpoint. That removes a word duplicated by midpoint jitter and recovers one dropped
///    by it.
/// 3. Nothing else is deduplicated: genuine repeats ("very very") match their own counterparts,
///    so every occurrence survives.
///
/// The merged words are sorted by start and made monotonic: starts never decrease and each end
/// is clipped to the next start (never below its own start).
public struct RollingSeamMerger: Sendable, Equatable {
    public var tolerance: Double
    public var seamRadius: Double

    public init(tolerance: Double = 0.64, seamRadius: Double = 2.24) {
        self.tolerance = tolerance
        self.seamRadius = seamRadius
    }

    public func merge(_ windows: [RollingSeamWindow]) -> [TimedWord] {
        guard !windows.isEmpty else { return [] }
        let cleaned = windows.map { window in
            RollingSeamWindow(ownStart: window.ownStart, ownEnd: window.ownEnd, words: window.words.compactMap(Self.clean))
        }
        let last = cleaned.count - 1

        var include: [[Bool]] = []
        include.reserveCapacity(cleaned.count)
        for k in cleaned.indices {
            let lower = k == 0 ? -Double.infinity : cleaned[k].ownStart
            let upper = k == last ? Double.infinity : cleaned[k].ownEnd
            include.append(cleaned[k].words.map { Self.midpoint($0) >= lower && Self.midpoint($0) < upper })
        }

        if cleaned.count > 1 {
            for k in 0..<last {
                let boundary = cleaned[k].ownEnd
                let left = cleaned[k].words
                let right = cleaned[k + 1].words
                let leftCandidates = left.indices.filter { abs(Self.midpoint(left[$0]) - boundary) <= seamRadius }
                let rightCandidates = right.indices.filter { abs(Self.midpoint(right[$0]) - boundary) <= seamRadius }
                for (i, j) in matches(left, leftCandidates, right, rightCandidates) {
                    let mean = (Self.midpoint(left[i]) + Self.midpoint(right[j])) / 2
                    let keepLeft = mean < boundary
                    include[k][i] = keepLeft
                    include[k + 1][j] = !keepLeft
                }
            }
        }

        var refs: [(window: Int, index: Int)] = []
        for k in cleaned.indices {
            for i in cleaned[k].words.indices where include[k][i] { refs.append((k, i)) }
        }
        refs.sort { a, b in
            let sa = cleaned[a.window].words[a.index].start
            let sb = cleaned[b.window].words[b.index].start
            if sa != sb { return sa < sb }
            if a.window != b.window { return a.window < b.window }
            return a.index < b.index
        }
        var words = refs.map { cleaned[$0.window].words[$0.index] }
        Self.makeMonotonic(&words)
        return words
    }

    // MARK: - Settled split

    /// Splits `words` (sorted, monotonic) into closed sentences that are settled and the
    /// unsettled tail.
    ///
    /// A sentence closes after a word that ends in `.`, `?`, `!` or `…` (closing quotes and
    /// brackets ignored), when the pause to the next word is at least `minPauseSeconds`, when the
    /// sentence would exceed `maxSegmentSeconds`, or (for the last word) when the watermark lies
    /// at least `minPauseSeconds` past its end (no later word was decoded in covered audio).
    /// A closed sentence is settled only when its last word ends at or before
    /// `settledWatermark`. Sentences are emitted strictly in order: the first sentence that is
    /// not settled, and everything after it, stays in `tail`. Words are never split.
    public static func splitSettled(
        words: [TimedWord],
        settledWatermark: Double,
        minPauseSeconds: Double = 0.6,
        maxSegmentSeconds: Double = 30
    ) -> (settled: [[TimedWord]], tail: [TimedWord]) {
        guard !words.isEmpty else { return ([], []) }
        var settled: [[TimedWord]] = []
        var sentenceStart = 0
        var index = 0
        while index < words.count {
            let word = words[index]
            let next = index + 1 < words.count ? words[index + 1] : nil
            let closes: Bool
            if let next {
                let pause = next.start - word.end
                let tooLong = next.end - words[sentenceStart].start > maxSegmentSeconds
                closes = SegmentBuilder.endsSentence(word.text) || pause >= minPauseSeconds || tooLong
            } else {
                closes = SegmentBuilder.endsSentence(word.text)
                    || settledWatermark - word.end >= minPauseSeconds
                    || word.end - words[sentenceStart].start >= maxSegmentSeconds
            }
            if closes {
                guard word.end <= settledWatermark else { break }
                settled.append(Array(words[sentenceStart...index]))
                sentenceStart = index + 1
            }
            index += 1
        }
        return (settled, Array(words[sentenceStart...]))
    }

    // MARK: - Helpers

    /// Lowercased letters, digits and apostrophes only.
    public static func normalize(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" })
    }

    /// Sorts nothing; clamps starts to be non-decreasing and clips each end to the next start
    /// (never below its own start).
    public static func makeMonotonic(_ words: inout [TimedWord]) {
        guard !words.isEmpty else { return }
        for i in 1..<words.count where words[i].start < words[i - 1].start {
            words[i].start = words[i - 1].start
            words[i].end = max(words[i].end, words[i].start)
        }
        for i in 0..<(words.count - 1) where words[i].end > words[i + 1].start {
            words[i].end = max(words[i].start, words[i + 1].start)
        }
    }

    static func midpoint(_ word: TimedWord) -> Double { (word.start + word.end) / 2 }

    /// Drops empty or non-finite words; trims text and fixes an end before its start.
    static func clean(_ word: TimedWord) -> TimedWord? {
        let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, word.start.isFinite, word.end.isFinite else { return nil }
        var cleaned = word
        cleaned.text = text
        cleaned.end = max(word.start, word.end)
        return cleaned
    }

    private func matches(_ left: [TimedWord], _ leftCandidates: [Int], _ right: [TimedWord], _ rightCandidates: [Int]) -> [(Int, Int)] {
        var leftKeys: [Int: String] = [:]
        for i in leftCandidates { leftKeys[i] = Self.normalize(left[i].text) }
        var rightKeys: [Int: String] = [:]
        for j in rightCandidates { rightKeys[j] = Self.normalize(right[j].text) }
        var usedLeft = Set<Int>()
        var usedRight = Set<Int>()
        var lastRight = -1
        var pairs: [(Int, Int)] = []
        for i in leftCandidates {
            guard let key = leftKeys[i], !key.isEmpty else { continue }
            guard let j = nearest(to: left[i].start, key: key, among: rightCandidates, keys: rightKeys, words: right, excluding: usedRight, after: lastRight) else { continue }
            guard let back = nearest(to: right[j].start, key: key, among: leftCandidates, keys: leftKeys, words: left, excluding: usedLeft, after: -1), back == i else { continue }
            pairs.append((i, j))
            usedLeft.insert(i)
            usedRight.insert(j)
            lastRight = j
        }
        return pairs
    }

    private func nearest(to time: Double, key: String, among candidates: [Int], keys: [Int: String], words: [TimedWord], excluding used: Set<Int>, after minimumIndex: Int) -> Int? {
        var best: Int?
        var bestDistance = Double.infinity
        for index in candidates where index > minimumIndex && !used.contains(index) && keys[index] == key {
            let distance = abs(words[index].start - time)
            if distance <= tolerance && distance < bestDistance {
                best = index
                bestDistance = distance
            }
        }
        return best
    }
}
