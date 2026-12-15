import LVCore
import LVDSP

/// Additional evidence for copies that are too loud for the ordinary attenuation test.
/// Compare words on the common clock, independently of either decoder's sentence cuts.
struct AlignedEcho {
    private let words: [TimedWord]
    private let tokens: [String]

    init(_ references: [TranscriptSegment]) {
        words = references.flatMap(\.words).sorted { $0.start < $1.start }
        tokens = words.map { MeetingSeam.normalize($0.text) }
    }

    /// Return the corresponding system word range. Never skip a mic word or replace
    /// a different word. A long match can omit one internal reference word.
    private func match(_ sentence: TranscriptSegment, lag: Double) -> Range<Int>? {
        let mic = sentence.words
        let text = mic.map { MeetingSeam.normalize($0.text) }
        guard let first = mic.first, !text.contains("") else { return nil }
        let origin = first.start - lag
        var lo = 0, hi = words.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if words[mid].start < origin - 0.5 { lo = mid + 1 } else { hi = mid }
        }
        for start in lo..<words.count {
            guard words[start].start <= origin + 0.5 else { break }
            var cursor = start
            var skipped = false
            var count = 0
            for i in mic.indices {
                guard cursor < words.count else { break }
                if tokens[cursor] != text[i], !skipped, i > 0, mic.count >= 6 {
                    skipped = true
                    cursor += 1
                }
                guard cursor < words.count, tokens[cursor] == text[i],
                      abs(words[cursor].start + lag - mic[i].start) <= 0.65,
                      cursor == start || words[cursor].start - words[cursor - 1].end <= 0.7 else { break }
                cursor += 1
                count += 1
            }
            if count == mic.count, abs(words[cursor - 1].end + lag - sentence.end) <= 0.7 {
                return start..<cursor
            }
        }
        return nil
    }

    /// Each short fragment needs a contiguous chain to a longer, independently
    /// verified match. Isolated acknowledgements and breaks in evidence survive.
    func copies(in group: [TranscriptSegment], signals: [EchoBleedDecision],
                analysis: EchoBleedAnalysis, offset: Double) -> Set<String> {
        var drops: Set<String> = []
        var run: [TranscriptSegment] = []
        var next: Int?
        func flush() {
            if run.contains(where: { $0.words.count >= 4 }) { drops.formUnion(run.map(\.id)) }
            run.removeAll(keepingCapacity: true)
            next = nil
        }
        for (sentence, signal) in zip(group, signals) {
            let start = sentence.start - offset, end = sentence.end - offset
            let lag = Double(signal.lagFrames) * analysis.microphone.frameSeconds
            guard signal.reason == .explainedBySystem, signal.localFrames == 0,
                  let range = match(sentence, lag: lag),
                  analysis.tracksPlayback(start: start, end: end, lag: signal.lagFrames,
                                          fragment: sentence.words.count < 4) else {
                flush()
                continue
            }
            if next != range.lowerBound { flush() }
            run.append(sentence)
            next = range.upperBound
        }
        flush()
        return drops
    }
}
