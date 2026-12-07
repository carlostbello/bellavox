import Foundation

/// Words decoded from one window, in seconds relative to the transcribed span, plus the
/// window's ownership interval in the same time base.
public struct SeamWindow: Sendable, Equatable {
    public let ownStart: Double
    public let ownEnd: Double
    public let words: [DecodedWord]
    public let overlapsPrevious: Bool

    public init(ownStart: Double, ownEnd: Double, words: [DecodedWord], overlapsPrevious: Bool = true) {
        self.ownStart = ownStart
        self.ownEnd = ownEnd
        self.words = words
        self.overlapsPrevious = overlapsPrevious
    }
}

/// Reference to `windows[window].words[word]`.
public struct WordRef: Sendable, Hashable {
    public let window: Int
    public let word: Int
    public init(window: Int, word: Int) {
        self.window = window
        self.word = word
    }
}

/// Merges overlapping window hypotheses into one word sequence.
///
/// 1. Ownership: a word belongs to the window whose ownership interval contains its midpoint
///    (the first window owns everything before its end, the last everything after its start).
/// 2. Seams: near each boundary `b`, words of the two neighbouring windows with equal normalized
///    text whose starts differ by at most `tolerance` are matched one-to-one (mutual nearest in
///    time, monotonic). A matched pair is one acoustic word and is kept exactly once, from the
///    window that owns the pair's mean midpoint. This removes a word duplicated by midpoint
///    jitter and recovers one dropped by it.
/// 3. Nothing else is deduplicated: genuine repeats ("very very") match their own counterparts
///    in the other window, so every occurrence survives.
public struct SeamMerger: Sendable, Equatable {
    public var tolerance: Double
    public var seamRadius: Double

    public init(tolerance: Double = 0.64, seamRadius: Double = 2.24) {
        self.tolerance = tolerance
        self.seamRadius = seamRadius
    }

    public func merge(_ windows: [SeamWindow]) -> [WordRef] {
        guard !windows.isEmpty else { return [] }
        let last = windows.count - 1

        var include: [[Bool]] = []
        include.reserveCapacity(windows.count)
        for k in windows.indices {
            let lower = k == 0 || !windows[k].overlapsPrevious ? -Double.infinity : windows[k].ownStart
            let upper = k == last || !windows[k + 1].overlapsPrevious ? Double.infinity : windows[k].ownEnd
            include.append(windows[k].words.map { $0.midpoint >= lower && $0.midpoint < upper })
        }

        if windows.count > 1 {
            for k in 0..<last where windows[k + 1].overlapsPrevious {
                let boundary = windows[k].ownEnd
                let left = windows[k].words
                let right = windows[k + 1].words
                let leftCandidates = left.indices.filter { abs(left[$0].midpoint - boundary) <= seamRadius }
                let rightCandidates = right.indices.filter { abs(right[$0].midpoint - boundary) <= seamRadius }
                for (i, j) in matches(left, leftCandidates, right, rightCandidates) {
                    let meanMidpoint = (left[i].midpoint + right[j].midpoint) / 2
                    let keepLeft = meanMidpoint < boundary
                    include[k][i] = keepLeft
                    include[k + 1][j] = !keepLeft
                }
            }
        }

        var refs: [WordRef] = []
        for k in windows.indices {
            for i in windows[k].words.indices where include[k][i] {
                refs.append(WordRef(window: k, word: i))
            }
        }
        refs.sort { a, b in
            let sa = windows[a.window].words[a.word].start
            let sb = windows[b.window].words[b.word].start
            if sa != sb { return sa < sb }
            if a.window != b.window { return a.window < b.window }
            return a.word < b.word
        }
        return refs
    }

    /// Convenience: the merged words themselves, with adjacent ends normalized.
    public func mergeWords(_ windows: [SeamWindow]) -> [DecodedWord] {
        var words = merge(windows).map { windows[$0.window].words[$0.word] }
        ParakeetVocabulary.normalizeEnds(&words)
        return words
    }

    // MARK: - Matching

    private func matches(_ left: [DecodedWord], _ leftCandidates: [Int], _ right: [DecodedWord], _ rightCandidates: [Int]) -> [(Int, Int)] {
        let leftKeys = Dictionary(uniqueKeysWithValues: leftCandidates.map { ($0, Self.normalize(left[$0].text)) })
        let rightKeys = Dictionary(uniqueKeysWithValues: rightCandidates.map { ($0, Self.normalize(right[$0].text)) })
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

    private func nearest(to time: Double, key: String, among candidates: [Int], keys: [Int: String], words: [DecodedWord], excluding used: Set<Int>, after minimumIndex: Int) -> Int? {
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

    /// Lowercased letters, digits and apostrophes only.
    static func normalize(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" })
    }
}
